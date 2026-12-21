# Freechat

An open-source, real-time chat application built with **Elixir 1.19 / OTP 28**, **Phoenix 1.8 LiveView**, **SQLite (`ecto_sqlite3`)**, and **[`ex_ratatui`](https://ex-ratatui.hexdocs.pm/)** — serving both a responsive web frontend and a live **SSH Terminal UI (TUI)** (`ssh <username>@<host> -p 2222`) over the exact same channels, direct messages, and presence state.

Designed to run effortlessly on a **single node** (zero external database or broker dependencies) and scale horizontally across a **multi-node BEAM cluster** via `:erpc` write/read routing or LiteFS read replicas.

## Features

- **Dual Interface, Unified State**: Real-time 3-column chat experience on Phoenix LiveView (Web, with responsive mobile slide-over drawers) and `ExRatatui.SSH.Daemon` (SSH TUI) powered by shared contexts (`Freechat.Accounts`, `Freechat.Chat`), `Phoenix.PubSub`, and `FreechatWeb.Presence`.
- **Single Account Across Web & SSH**: Username/password registration and login (`bcrypt_elixir`), SSH public key management in Web `/settings` (`user_ssh_keys` via OTP 28 `:ssh_file.decode/2`), and ETS-backed rate limiting (`Freechat.RateLimiter`) across web login/registration, SSH auth, and chat bursts.
- **Daily-Driver Messaging & Search**:
  - SQLite **FTS5 full-text message search** across rooms you belong to (`Cmd/Ctrl+K` in Web, `/search <query>` in SSH).
  - Cursor-based message pagination (`Load older messages` in Web, `/older` and `PageUp`/`PageDown` with live `Scrollbar` in SSH).
  - Message editing and deletion (`(edited)` marker, channel-owner moderation, `/edit`, `/delete`) with touch-friendly action controls and two-step delete confirmation in Web (no invisible hover buttons on mobile).
  - **Emoji reactions & quoted replies** synced via `Phoenix.PubSub` across Web and SSH (`/react`, `/reply`), plus live **unread polish** (`(N)` unread `<title>` counts, `"New messages"` divider, optional browser notifications on `@mention`/DM, and SSH terminal bell `\a` modes via `/bell`).
  - **Profile settings**: Edit `display_name`, custom status, and SSH bell preference from Web `/settings` (or `/nick` and `/status` in SSH).
  - **Upgraded Web composer**: Auto-growing `<textarea>` (`Enter` to send, `Shift+Enter` for newline) and `@username` mention autocomplete.
  - `@username` mention highlighting, per-room mention unread count badges (`@N`), real-time typing indicators, room member roster (`/members`), and leaving channels with automatic owner promotion.
  - XSS-safe Markdown & mention formatting (`FreechatWeb.MessageFormatter`) in Web and styled inline spans in SSH.
- **Web + SSH Inline Image Sharing**: Upload validated images in Web (served via authenticated `/attachments/:id` with ETag/`304`, `nosniff`, and CSP sandboxing) with inline thumbnails and a full-screen lightbox in Web, plus inline terminal rendering in SSH via `ExRatatui` (`:auto`, `:kitty`, `:sixel`, `:iterm2`, `:halfblocks`, configurable with `SSH_IMAGE_PROTOCOL`, `/imgproto`, and `/view`).
- **Rich SSH TUI Widgets (`ExRatatui`)**: `SlashCommands` autocomplete popup on `/` (`Up`/`Down`/`Tab`/`Esc`), `@mention` autocomplete, `Scrollbar`, and centered `Popup` + `Markdown` modal overlays (`F1`, `/help`, `/members`, `/search`, `/view`).
- **SQLite That Scales (`Freechat.DB`)**:
  - `single` mode: local SQLite WAL mode with zero external dependencies.
  - `rpc` mode: one primary node + stateless worker nodes routing DB operations over Distributed Erlang `:erpc` with explicit `{mod, fun, args}` tuples (verified by automated OTP 28 `:peer` cluster tests).
  - `litefs` mode: local SQLite read replicas per node with `.primary` lease write forwarding.

## Quickstart (Single Node)

Prerequisites: **Erlang/OTP 28**, **Elixir 1.19+**, `sqlite3`, and `build-essential` (or run `bash scripts/setup_dev.sh`).

```bash
mix setup
mix phx.server
```

1. Open the web app at **http://localhost:4000** and register an account (`/register`).
2. Add your OpenSSH public key (optional) in **Settings** (`/settings`).
3. Connect from your terminal using either your SSH key or your account password:

```bash
ssh <username>@localhost -p 2222
```

### Shortcuts & SSH TUI Slash Commands

- **Web shortcuts**: `Enter` sends a message, `Shift+Enter` inserts a newline, `@` triggers mention autocomplete, `Cmd/Ctrl+K` opens full-text search, and `Escape` closes modals, lightboxes, and mobile drawers.
- **SSH TUI keybindings**:
  - `Tab` / `Shift+Tab`: cycle focus between **Composer**, **Rooms**, **Timeline**, and **Online Users** (or accept slash/mention autocomplete)
  - `j`/`k` or `↑`/`↓` + `Enter`: switch channels/DMs (Rooms pane), open a DM (Online Users pane), or select autocomplete command/mention
  - `PageUp` / `PageDown`: scroll message history
  - `F1`: open help overlay (`Esc`, `q`, or `Enter` to close overlays)
  - `Ctrl+Q` or `Ctrl+C`: disconnect cleanly
- **SSH slash commands**:
  - `/join #room`, `/create #room [topic]`, `/private #room [topic]`, `/invite @user`, `/leave`
  - `/dm @user`, `/topic <text>`, `/members`, `/rooms`
  - `/react <emoji>`, `/reply <text>`, `/view`, `/imgproto <mode>`
  - `/nick <name>`, `/status <text>`, `/bell <mode>`
  - `/search <query>`, `/older`, `/edit <text>`, `/delete`, `/help`, `/quit`

## 2-Node Local BEAM Cluster (`rpc` Mode)

Run a local primary DB node (`node1@127.0.0.1` on `:4000` / SSH `:2222`) paired with a stateless `:erpc` worker node (`node2@127.0.0.1` on `:4001` / SSH `:2223`):

```bash
./scripts/dev_cluster.sh
```

Or run an automated health + `:erpc` + SSH smoke test:

```bash
./scripts/dev_cluster.sh --smoke-test
```

## Docker, Online Backups & LiteFS

Run the 2-node healthchecked cluster with Docker Compose:

```bash
docker compose up -d --build --wait
```

Create an online, consistent SQLite snapshot on a running primary node using `VACUUM INTO`:

```bash
docker exec freechat-primary /app/bin/freechat rpc 'Freechat.Release.backup("/var/lib/freechat/backup.db")'
```

For multi-region/multi-node local-read replicas using LiteFS, see [`litefs.yml`](litefs.yml).

## Development & Release Workflow

- `main`: production/release branch (updated via reviewed PRs from `dev`). Pushes and version tags (`v*`) trigger `.github/workflows/release.yml` to build and publish images to GHCR (`ghcr.io/<owner>/<repo>`). Pushes to `main` additionally deploy the same image to the single-machine, auto-suspending demo at https://freechat.fly.dev (see [`fly.toml`](fly.toml)): SQLite and the SSH host keys live on one 1GB Fly volume. SSH is served on port 22 over Fly's free IPv6 address only, so connect with `ssh -6 <username>@freechat.fly.dev` if your client picks the IPv4 address first.
- **Hardening options**: Per-account key-only SSH mode can be toggled in `/settings` once a public key is added. Public deployments can gate signups via `ALLOW_REGISTRATION=false` or `INVITE_CODE=<secret>` and tune OTP `:ssh` limits with `SSH_MAX_SESSIONS`, `SSH_MAX_AUTH_TRIES`, and `SSH_RATE_LIMIT_BY_IP` (defaults to `false` on Fly's TCP proxy and `true` elsewhere). Terminal image rendering defaults to `SSH_IMAGE_PROTOCOL=auto` (`auto`, `kitty`, `sixel`, `iterm2`, `halfblocks`).
- `dev`: long-running integration branch; create feature branches off `dev`.
- CI (`.github/workflows/ci.yml`) runs `mix format --check-formatted` (including `e2e/**/*.exs`), `mix compile --warnings-as-errors`, `mix credo --strict`, `mix test` (including OTP 28 `:peer` cluster integration tests), and `mix test e2e/*_e2e.exs` on pushes and PRs to `dev` and `main`.

See [`docs/IMPLEMENTATION_PLAN.md`](docs/IMPLEMENTATION_PLAN.md) for the full architecture blueprint.

## License

Freechat is released under the [MIT License](LICENSE).
