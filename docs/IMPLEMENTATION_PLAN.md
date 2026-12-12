# Freechat — Implementation Plan

> **Blueprint Status:** Ready for implementation. This document captures all confirmed design decisions, verified library versions, OTP 28 / `ex_ratatui` API details, SQLite schema definitions, multi-node cluster routing design, and verification steps so implementation can proceed cleanly from any session.

---

## 1. Goal & Confirmed Decisions

Bootstrap **Freechat** as an open-source (MIT-licensed) real-time chat application built with **Elixir 1.19 / OTP 28**, **Phoenix 1.8 + LiveView**, **SQLite (`ecto_sqlite3`)**, and **`ex_ratatui` (`~> 0.21`)** serving an interactive SSH TUI (`ExRatatui.SSH.Daemon`).

Users share a single identity, channel list, direct messages, unread state, and real-time presence across both the **Web LiveView UI** and the **SSH TUI** (`ssh <username>@<host> -p 2222`).

### Confirmed User Decisions

1. **Multi-node SQLite scaling**: `ecto_sqlite3` + `Freechat.DB` BEAM cluster router supporting:
   - `:single` *(default)* — local SQLite in WAL mode, zero external setup.
   - `:rpc` — one primary node owns the SQLite file (`FREECHAT_DB_ROLE=primary`); stateless worker nodes (`FREECHAT_DB_ROLE=worker`) serve Web + SSH sessions and forward context DB operations via `:erpc.call/5` using explicit `{mod, fun, args}` tuples.
   - `:litefs` — every node reads from its local LiteFS SQLite replica (`Freechat.Repo`), while writes inspect LiteFS's `.primary` lease file and forward mutations via `:erpc.call/5` to the active primary BEAM node.
2. **Identity & Auth**: Username + password accounts (`bcrypt_elixir`, no SMTP server required) + OpenSSH public key management in Web `/settings` stored in SQLite (`user_ssh_keys`), with SSH password login fallback (`pwdfun`).
3. **v1 Chat Scope**: Public & private channels, idempotent 1:1 DMs, cross-transport unread tracking (`last_read_at`), message origin tags (`:web | :ssh`), and cross-node `Phoenix.Presence` showing live `web` / `ssh` status badges.
4. **Open-Source & Ops Scaffolding**: MIT License, Git repository, local 2-node cluster script (`scripts/dev_cluster.sh`), `Dockerfile`, `docker-compose.yml`, and `litefs.yml`.

---

## 2. Architecture Overview

```mermaid
flowchart TD
    subgraph ClientLayer["Clients"]
        Browser["Web Browser (LiveView WebSocket)"]
        Terminal["Terminal Client (ssh user@host -p 2222)"]
    end

    subgraph NodeA["BEAM Node 1 (Primary Writer)"]
        LV1["FreechatWeb.ChatLive"]
        SSH1["ExRatatui.SSH.Daemon -> Freechat.TUI.ChatApp"]
        Core1["Freechat.Accounts & Freechat.Chat"]
        DB1["Freechat.DB Router"]
        Repo1["Freechat.Repo (SQLite WAL)"]
        PubSub1["Phoenix.PubSub + Presence (:pg)"]
    end

    subgraph NodeB["BEAM Node 2..N (Worker or LiteFS Replica)"]
        LV2["FreechatWeb.ChatLive"]
        SSH2["ExRatatui.SSH.Daemon -> Freechat.TUI.ChatApp"]
        Core2["Freechat.Accounts & Freechat.Chat"]
        DB2["Freechat.DB Router"]
        Repo2["Optional Local LiteFS Read Replica"]
        PubSub2["Phoenix.PubSub + Presence (:pg)"]
    end

    Browser --> LV1
    Browser --> LV2
    Terminal --> SSH1
    Terminal --> SSH2

    LV1 --> Core1 --> DB1 --> Repo1
    SSH1 --> Core1

    LV2 --> Core2 --> DB2
    SSH2 --> Core2
    DB2 -- "Writes (and RPC-mode reads) via :erpc MFA" --> DB1
    DB2 -. "LiteFS-mode local reads" .-> Repo2
    Repo1 -. "LiteFS replication (optional)" .-> Repo2

    PubSub1 <-->|"Distributed Erlang Cluster"| PubSub2
```

### ASCII Overview

```text
Browser (LiveView WS) ──┐                   ┌── Browser (LiveView WS)
Terminal (SSH :2222)  ──┼──► BEAM Node 1 ◄──┼──► BEAM Node 2..N ◄── Terminal (SSH)
                        │   (Primary DB)    │   (Worker / LiteFS)
                        │        │          │          │
                        │  SQLite (WAL) ◄───┴── :erpc MFA writes
                        └────────┴── PubSub + Presence (:pg)
```

---

## 3. Target Stack & Verified Versions

Local environment verified: **Elixir 1.19.5**, **Erlang/OTP 28 (erts-16.1.2)**, **SQLite 3.54.1**, **gcc/make/curl/git/docker** (Node.js/npm are **not** installed, so use Phoenix's standalone `tailwind` and `esbuild` Mix packages).

- `extra_applications`: `[:logger, :runtime_tools, :ssh, :public_key]`
- **Core Hex dependencies (`mix.exs`)**:
  - `{:phoenix, "~> 1.8.0"}` (latest 1.8.x)
  - `{:phoenix_ecto, "~> 4.6"}`
  - `{:ecto_sql, "~> 3.12"}`
  - `{:ecto_sqlite3, "~> 0.27"}`
  - `{:phoenix_html, "~> 4.2"}`
  - `{:phoenix_live_reload, "~> 1.5", only: :dev}`
  - `{:phoenix_live_view, "~> 1.0"}` (resolves to 1.2.x)
  - `{:floki, ">= 0.36.0", only: :test}`
  - `{:esbuild, "~> 0.9", runtime: Mix.env() == :dev}`
  - `{:tailwind, "~> 0.3", runtime: Mix.env() == :dev}`
  - `{:heroicons, github: "tailwindlabs/heroicons", tag: "v2.1.5", sparse: "optimized", app: false, compile: false, depth: 1}`
  - `{:telemetry_metrics, "~> 1.0"}`
  - `{:telemetry_poller, "~> 1.0"}`
  - `{:jason, "~> 1.4"}`
  - `{:dns_cluster, "~> 0.2.0"}`
  - `{:bandit, "~> 1.6"}`
  - `{:bcrypt_elixir, "~> 3.2"}`
  - `{:ex_ratatui, "~> 0.21"}` *(uses `rustler_precompiled` — downloads precompiled NIF binaries; no local Rust build step required)*

---

## 4. SQLite & Cluster Router Design (`Freechat.DB` & `Freechat.Cluster`)

### SQLite Pragmas (`Freechat.Repo`)

Configure `Ecto.Adapters.SQLite3` in `config/config.exs` / `config/dev.exs` / `config/runtime.exs` with:
- `journal_mode: :wal`
- `synchronous: :normal`
- `temp_store: :memory`
- `cache_size: -64000`
- `busy_timeout: 5000`
- `foreign_keys: :on`

### Cluster Node Discovery (`lib/freechat/cluster/connector.ex`)
- Support both `DNSCluster` (`DNS_CLUSTER_QUERY`) for cloud/container DNS discovery and `Freechat.Cluster.Connector` (`CLUSTER_NODES`, e.g., `node1@127.0.0.1,node2@127.0.0.1`) for local or static multi-node setups, periodically reconnecting any disconnected peer nodes.

### Cluster-Aware DB Router (`lib/freechat/db.ex`)
- **Critical invariant**: Always route via explicit `{module, function, args}` (`MFA`) tuples to `:erpc.call(target_node, mod, fun, args, 10_000)`—never serialize anonymous closures across Erlang nodes.
- All database logic lives in `Freechat.Accounts.Queries` and `Freechat.Chat.Queries` and is called exclusively through `Freechat.DB.read/3` and `Freechat.DB.write/3`.

```elixir
defmodule Freechat.DB do
  @moduledoc """
  Routes database reads and writes according to cluster mode (:single, :rpc, :litefs).
  Always uses explicit {mod, fun, args} calls for :erpc cluster safety.
  """

  def read(mod, fun, args \\ []) do
    case mode() do
      :single -> apply(mod, fun, args)
      :litefs -> apply(mod, fun, args)
      :rpc -> rpc_or_local(primary_node(), mod, fun, args)
    end
  end

  def write(mod, fun, args \\ []) do
    case mode() do
      :single -> apply(mod, fun, args)
      :rpc -> rpc_or_local(primary_node(), mod, fun, args)
      :litefs -> rpc_or_local(litefs_primary_node(), mod, fun, args)
    end
  end

  def local_repo? do
    case {mode(), db_role()} do
      {:single, _} -> true
      {:litefs, _} -> true
      {:rpc, :primary} -> true
      {:rpc, :worker} -> false
    end
  end
end
```

- **LiteFS `.primary` resolution**: In `:litefs` mode, read `Path.join(litefs_dir, ".primary")` (trimmed hostname). If the file is missing/empty or matches the local node's short hostname, run locally; otherwise match the hostname prefix against `[node() | Node.list()]` and dispatch via `:erpc.call/5`.

### Supervision Tree (`lib/freechat/application.ex`)
1. `FreechatWeb.Telemetry`
2. Conditionally (when `Freechat.DB.local_repo?()` is `true`):
   - `Freechat.Repo`
   - Boot task / `Ecto.Migrator` (in releases) + `Freechat.Chat.ensure_default_rooms!/0` (when writable primary/single)
3. `{DNSCluster, query: ...}` & `Freechat.Cluster.Connector`
4. `{Phoenix.PubSub, name: Freechat.PubSub}`
5. `FreechatWeb.Presence`
6. `Freechat.SSH.Supervisor` (supervises `ExRatatui.SSH.Daemon` when enabled)
7. `FreechatWeb.Endpoint`

---

## 5. Database Schemas (SQLite + `binary_id` UUIDs)

> **Phoenix 1.8 Note**: Phoenix 1.8 `mix phx.gen.auth` defaults to email magic-link authentication. For Freechat, implement direct **username + password** auth (no SMTP requirement) while adopting Phoenix 1.8's **`%Freechat.Accounts.Scope{user: user}`** convention across both Web and SSH contexts.

### Migration 1: `users`, `users_tokens`, `user_ssh_keys`

- **`users`** (`binary_id` PK):
  - `username` (`:string`, `null: false`, unique index, normalized lowercase `~r/^[a-z0-9][a-z0-9_-]{1,23}$/`)
  - `display_name` (`:string`)
  - `hashed_password` (`:string`, `null: false`)
  - `timestamps(type: :utc_datetime_usec)`
- **`users_tokens`** (`binary_id` PK):
  - `user_id` (`references(:users, type: :binary_id, on_delete: :delete_all)`, `null: false`)
  - `token` (`:binary`, `null: false`, index on `[:context, :token]`)
  - `context` (`:string`, `null: false`)
  - `timestamps(type: :utc_datetime_usec, updated_at: false)`
- **`user_ssh_keys`** (`binary_id` PK):
  - `user_id` (`references(:users, type: :binary_id, on_delete: :delete_all)`, `null: false`)
  - `title` (`:string`, `null: false`)
  - `public_key` (`:text`, `null: false`)
  - `fingerprint` (`:string`, `null: false`, unique index)
  - `last_used_at` (`:utc_datetime_usec`)
  - `timestamps(type: :utc_datetime_usec)`

#### OTP 28 SSH Key Parsing & Fingerprinting (`UserSSHKey`)
- **Important OTP 28 API detail**: `public_key:ssh_decode/2` was removed in OTP 28. Always use **`:ssh_file.decode(String.trim(raw_key), :auth_keys)`**.
- Decode returns `[{decoded_pubkey, _attrs}]`; reject empty/multi-key/invalid strings with changeset error.
- Compute canonical fingerprint via `:ssh.hostkey_fingerprint(:sha256, decoded_pubkey)` (or `to_string/1`) and store it in `fingerprint`.
- On SSH login, `Freechat.Accounts.authenticate_ssh_public_key/2` loads the user's keys, decodes each stored key via `:ssh_file.decode/2` (or compares canonical fingerprint via `:ssh.hostkey_fingerprint(:sha256, incoming_pubkey)`), matches securely, and updates `last_used_at`.

### Migration 2: `rooms`, `room_memberships`, `messages`

- **`rooms`** (`binary_id` PK):
  - `name` (`:string`, `null: false`) — channel slug `^[a-z0-9][a-z0-9_-]{1,31}$` for channels, `"dm"` or display label for DMs
  - `topic` (`:string`)
  - `kind` (`:string`, `null: false`) — `Ecto.Enum` values `[:public, :private, :dm]`
  - `dm_key` (`:string`, unique index) — sorted `"#{min(uid_a, uid_b)}:#{max(uid_a, uid_b)}"` for idempotent 1:1 DMs
  - `created_by_id` (`references(:users, type: :binary_id, on_delete: :nilify_all)`)
  - Unique index on `[:name]` where `kind IN ('public', 'private')` (or partial unique index in SQLite)
  - `timestamps(type: :utc_datetime_usec)`
- **`room_memberships`** (`binary_id` PK):
  - `room_id` (`references(:rooms, type: :binary_id, on_delete: :delete_all)`, `null: false`)
  - `user_id` (`references(:users, type: :binary_id, on_delete: :delete_all)`, `null: false`)
  - `role` (`:string`, `null: false`, default: `"member"`) — `Ecto.Enum` values `[:owner, :member]`
  - `last_read_at` (`:utc_datetime_usec`)
  - Unique index on `[:room_id, :user_id]`
  - `timestamps(type: :utc_datetime_usec)`
- **`messages`** (`binary_id` PK):
  - `room_id` (`references(:rooms, type: :binary_id, on_delete: :delete_all)`, `null: false`)
  - `user_id` (`references(:users, type: :binary_id, on_delete: :delete_all)`, `null: false`)
  - `body` (`:text`, `null: false`, length `1..4000`)
  - `origin` (`:string`, `null: false`, default: `"web"`) — `Ecto.Enum` values `[:web, :ssh]`
  - Index on `[:room_id, :inserted_at]`
  - `timestamps(type: :utc_datetime_usec)`

---

## 6. Shared Contexts, PubSub & Presence Contract

Both `FreechatWeb.ChatLive` and `Freechat.TUI.ChatApp` use the exact same context functions (`Freechat.Accounts`, `Freechat.Chat`), `Phoenix.PubSub`, and `FreechatWeb.Presence`:

### `Freechat.Chat` Public Context API
- `ensure_default_rooms!/0` — idempotently ensures `#general` and `#random` (`kind: :public`) exist.
- `list_sidebar_rooms(scope)` — returns joined channels & DMs annotated with peer user (for DMs), `latest_message_at`, and `unread?` (`latest_message_at != nil && (last_read_at == nil || latest_message_at > last_read_at)`).
- `list_discoverable_public_rooms(scope)` — `:public` rooms user has not joined yet.
- `create_channel(scope, attrs)` — creates `:public` or `:private` room + `:owner` membership; broadcasts `{:public_room_created, room}` on `"rooms:public"` when `:public`.
- `join_public_room(scope, room_id_or_name)` — creates membership if `:public`; broadcasts `{:room_added, room}` on `"user:#{user.id}:rooms"`.
- `invite_to_room(scope, room_id, target_username)` — requires requester membership; adds target membership and broadcasts `{:room_added, room}` on `"user:#{target.id}:rooms"`.
- `get_or_create_dm(scope, target_username)` — atomically finds/creates `:dm` room by `dm_key` + memberships for both users; broadcasts `{:room_added, room}` to both `"user:#{id}:rooms"` topics.
- `update_room_topic(scope, room_id, topic)` — updates topic (authorized member) and broadcasts `{:room_updated, room}` on `"room:#{room_id}"`.
- `list_messages(scope, room_id, opts \\ [limit: 100])` — enforces membership authorization, returns chronological messages with preloaded `:user`.
- `send_message(scope, room_id, body, origin)` — enforces membership, inserts message + updates sender's `last_read_at` via `Freechat.DB.write`, broadcasts `{:new_message, message}` on `"room:#{room_id}"` and `{:room_activity, room_id, message.inserted_at}` to every member's `"user:#{uid}:rooms"`.
- `mark_room_read(scope, room_id)` — updates `last_read_at` via `Freechat.DB.write`.

### Shared PubSub & Presence Topics
- `"room:<room_id>"` -> `{:new_message, message}` | `{:room_updated, room}`
- `"user:<user_id>:rooms"` -> `{:room_added, room}` | `{:room_activity, room_id, inserted_at}`
- `"rooms:public"` -> `{:public_room_created, room}`
- `"presence:global"` via `FreechatWeb.Presence`:
  - `track_session(pid, user, transport)` tracks metadata `%{username: user.username, display_name: user.display_name, transport: transport, node: Atom.to_string(node()), online_at: System.system_time(:second)}`
  - `list_online_users()` aggregates active transports per `user_id` (e.g., `[:web]`, `[:ssh]`, `[:ssh, :web]`).

---

## 7. `ExRatatui` SSH Server & TUI Interface (`Freechat.SSH` & `Freechat.TUI`)

### Verified `ExRatatui` (`~> 0.21`) & OTP 28 Details
- `ExRatatui.SSH.Daemon` wraps OTP `:ssh.daemon/2` and spawns an isolated `ExRatatui.App` runtime per connected SSH client.
- **Important option rule**: `ExRatatui.SSH.Daemon` raises if **both** `auto_host_key: true` and `system_dir` are set. Only pass `auto_host_key: true` when `system_dir` is `nil`.
- Unrecognized options pass straight through to `:ssh.daemon/2`:
  - `key_cb: {Freechat.SSH.KeyCallback, []}`
  - `pwdfun: fn user_chars, pass_chars -> ... end` (arity-2 receives charlists `User, Password`, returns `boolean()`).
- Authenticated username is injected into `Freechat.TUI.ChatApp.mount(opts)` as `opts[:ssh_user]` (convert safely with `to_string/1`).

### `lib/freechat/ssh/key_callback.ex`
- `@behaviour :ssh_server_key_api`
- `host_key(algorithm, daemon_options)` -> delegates to `:ssh_file.host_key(algorithm, daemon_options)` so `auto_host_key: true` / `system_dir` works natively.
- `is_auth_key(public_key, ssh_user, _daemon_options)` -> `Freechat.Accounts.authenticate_ssh_public_key(to_string(ssh_user), public_key)`.

### `lib/freechat/ssh/supervisor.ex`
- Conditionally starts `ExRatatui.SSH.Daemon` when `Application.get_env(:freechat, :ssh)[:enabled]` is true.
- Configures `mod: Freechat.TUI.ChatApp`, `port`, `auto_host_key` / `system_dir`, `key_cb`, and `pwdfun`.

### `lib/freechat/tui/chat_app.ex` (`use ExRatatui.App`)
- **`mount(opts)`**:
  - Loads user via `Freechat.Accounts.get_user_by_username(to_string(opts[:ssh_user]))` and builds `%Scope{}`.
  - Initializes stateful NIF editor via `ExRatatui.text_input_new()` (must be called once in `mount/1`, never in `render/2`).
  - Tracks `:ssh` presence via `FreechatWeb.Presence.track_session(self(), user, :ssh)`.
  - Subscribes to `"presence:global"`, `"user:#{user.id}:rooms"`, `"rooms:public"`, and active `"room:#{room.id}"`.
- **`render(state, frame)`**:
  - Uses `ExRatatui.Layout.split/3` on `%ExRatatui.Layout.Rect{x: 0, y: 0, width: frame.width, height: frame.height}`:
    - Top header bar (`{:length, 3}`): `@username`, active BEAM node (`node()`), current room + topic, keybinding hints.
    - Main body (`{:min, 5}`):
      - Left pane (`{:length, 26}`): `ExRatatui.Widgets.List` showing Channels (`#general`, `🔒 #team`) and DMs (`@alice`) with `●` unread badges.
      - Center pane (`{:min, 20}`): Vertical split of Message timeline (`ExRatatui.Widgets.Paragraph` with timestamps, `<user·web>` / `<user·ssh>` tags, scroll offset) + bottom Composer (`%ExRatatui.Widgets.TextInput{state: state.input}`).
      - Right pane (`{:length, 22}`, automatically hidden when `frame.width < 80`): `ExRatatui.Widgets.List` of online users (`● alice [web,ssh]`).
- **`handle_event/2`**:
  - `Tab` / `BackTab`: cycles focus between `:composer`, `:rooms`, `:users`.
  - `:rooms` focus: `j`/`k` or `Up`/`Down` moves selection; `Enter` switches room, swaps `"room:..."` subscription, marks read, and focuses `:composer`.
  - `:users` focus: `j`/`k` or `Up`/`Down` moves selection; `Enter` opens/creates 1:1 DM with selected user.
  - `:composer` focus:
    - `PageUp` / `PageDown`: scrolls message viewport.
    - `Enter`: reads `ExRatatui.text_input_get_value(state.input)`, clears via `ExRatatui.text_input_set_value(state.input, "")`, and either sends a message (`origin: :ssh`) or executes slash commands:
      - `/join #room`
      - `/create #room [topic]`
      - `/private #room [topic]`
      - `/invite @user`
      - `/dm @user`
      - `/topic <text>`
      - `/rooms` (lists discoverable public rooms in system notice)
      - `/help`
      - `/quit`
    - All other keys forward to `ExRatatui.text_input_handle_key(state.input, key.code)`.
  - `Ctrl+Q` / `Ctrl+C`: `{:stop, state}`.
- **`handle_info/2`**:
  - Handles `{:new_message, msg}`, `{:room_activity, room_id, ts}`, `{:room_added, room}`, `{:room_updated, room}`, `{:public_room_created, room}`, and `%Phoenix.Socket.Broadcast{event: "presence_diff"}`.

---

## 8. Phoenix LiveView Web Interface (`FreechatWeb`)

- **`FreechatWeb.UserAuth` & `UserSessionController`**: Cookie-based session auth + LiveView `on_mount` hooks (`:mount_current_scope`, `:require_authenticated`, `:redirect_if_authenticated`) populating `socket.assigns.current_scope`.
- **Auth & Settings LiveViews**:
  - `/register` (`UserRegistrationLive`): username, optional display name, password.
  - `/login` (`UserLoginLive`): username + password.
  - `/settings` (`UserSettingsLive`):
    - SSH quickstart command card (`ssh <username>@<host> -p 2222`).
    - SSH Public Keys CRUD (title, `SHA256:...` fingerprint, last-used timestamp, delete button, add OpenSSH key form).
    - Password update form.
- **Main Workspace (`/` -> `FreechatWeb.ChatLive`)**:
  - 3-column responsive layout:
    - Left sidebar: Channels (`#` public, lock icon for private) with `+ New Channel` & `Browse Public` modals/drawers, Direct Messages with `+ New DM`, unread `●` indicators, active BEAM node pill, and Settings/Logout links.
    - Center timeline: Active room header (editable topic, Invite Member button for channels), LiveView `stream` of messages with sender name, timestamp, `web` / `ssh` origin badge, and message composer form.
    - Right sidebar: Live `FreechatWeb.Presence` user list with `web` / `ssh` badges and one-click DM launch.

---

## 9. Multi-Node Dev & Deployment Files

- **`scripts/dev_cluster.sh`**: Starts two local BEAM nodes with shared cookie:
  - `node1@127.0.0.1`: `FREECHAT_CLUSTER_MODE=rpc`, `FREECHAT_DB_ROLE=primary`, `PORT=4000`, `SSH_PORT=2222`
  - `node2@127.0.0.1`: `FREECHAT_CLUSTER_MODE=rpc`, `FREECHAT_DB_ROLE=worker`, `FREECHAT_PRIMARY_NODE=node1@127.0.0.1`, `PORT=4001`, `SSH_PORT=2223`
- **`Dockerfile`**: Multi-stage Elixir release image (`elixir:1.19` builder -> slim Debian runtime with `libstdc++6`, `openssl`, `libncurses6`, `sqlite3`, `ca-certificates`).
- **`docker-compose.yml`**: 2-node cluster (`freechat-primary` on `:4000`/`:2222` + `freechat-worker` on `:4001`/`:2223`).
- **`litefs.yml`**: Reference LiteFS configuration for multi-region/multi-node local-read deployments.

---

## 10. Step-by-Step Implementation Checklist (for Execution Session)

1. **Bootstrap Phoenix + SQLite Project**
   - Generate/write `mix.exs`, `config/{config,dev,test,runtime}.exs`, `lib/freechat/repo.ex`, `lib/freechat/application.ex`, `assets/` (Tailwind + esbuild).
   - Run `mix deps.get && mix assets.setup && mix compile`.
2. **Cluster & DB Router Layer**
   - Implement `Freechat.Cluster.Connector` and `Freechat.DB`.
   - Write `test/freechat/db_test.exs`.
3. **Accounts, Scope & SSH Keys**
   - Create `users`, `users_tokens`, `user_ssh_keys` migration and schemas (`Scope`, `User`, `UserToken`, `UserSSHKey`).
   - Implement `Freechat.Accounts` + `Freechat.Accounts.Queries`.
   - Write `test/freechat/accounts_test.exs` (including OTP 28 `:ssh_file.decode/2` and `authenticate_ssh_public_key/2`).
4. **Chat Domain, PubSub & Presence**
   - Create `rooms`, `room_memberships`, `messages` migration and schemas (`Room`, `RoomMembership`, `Message`).
   - Implement `Freechat.Chat`, `Freechat.Chat.Queries`, and `FreechatWeb.Presence`.
   - Write `test/freechat/chat_test.exs`.
5. **`ExRatatui` SSH Daemon & TUI App**
   - Implement `Freechat.SSH.KeyCallback`, `Freechat.SSH.Supervisor`, and `Freechat.TUI.ChatApp`.
   - Write `test/freechat/tui/chat_app_test.exs` and `test/freechat/ssh/integration_test.exs` (`ExRatatui.SSH.Daemon` on `port: 0` tested with `:ssh.connect/3`).
6. **Phoenix LiveView Web UI**
   - Implement `FreechatWeb.UserAuth`, `UserSessionController`, `UserRegistrationLive`, `UserLoginLive`, `UserSettingsLive`, and `ChatLive` + router.
   - Write `test/freechat_web/live/user_settings_live_test.exs` and `test/freechat_web/live/chat_live_test.exs`.
7. **Cluster Tooling, Containerization & Full Verification**
   - Add `scripts/dev_cluster.sh`, `Dockerfile`, `docker-compose.yml`, `litefs.yml`, and update `README.md` with quickstart & usage instructions.
   - Run full verification:
     - `mix test`
     - `mix compile --warnings-as-errors`
     - `mix format --check-formatted`
   - Perform manual dual-client verification (Web Browser + `ssh <user>@localhost -p 2222` on single node and 2-node `./scripts/dev_cluster.sh`).
