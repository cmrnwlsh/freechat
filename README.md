# Freechat

An open-source, real-time chat application built with **Elixir 1.19 / OTP 28**, **Phoenix 1.8 LiveView**, **SQLite (`ecto_sqlite3`)**, and **[`ex_ratatui`](https://ex-ratatui.hexdocs.pm/)** — serving both a responsive web frontend and a live **SSH Terminal UI (TUI)** (`ssh <username>@<host> -p 2222`) over the exact same channels, direct messages, and presence state.

Designed to run effortlessly on a **single node** (zero external database or broker dependencies) and scale horizontally across a **multi-node BEAM cluster** via `:erpc` write/read routing or LiteFS read replicas.

## Features (v1)

- **Dual Interface, Unified State**: Real-time 3-column chat experience on Phoenix LiveView (Web) and `ExRatatui.SSH.Daemon` (SSH TUI) powered by shared contexts (`Freechat.Accounts`, `Freechat.Chat`) and `Phoenix.PubSub`.
- **Single Account Across Web & SSH**: Username/password registration and login (`bcrypt_elixir`), plus SSH public key CRUD in Web `/settings` (`user_ssh_keys` via OTP 28 `:ssh_file.decode/2`) with SSH password authentication fallback.
- **Channels, DMs & Presence**: Public channels (`#general`, `#random`, plus discovery & creation), private invite-only channels, idempotent 1:1 DMs, cross-transport unread tracking (`last_read_at`), message origin tags (`web` / `ssh`), and live `Phoenix.Presence` showing `web` / `ssh` badges.
- **SQLite That Scales (`Freechat.DB`)**:
  - `single` mode: local SQLite WAL mode with zero external dependencies.
  - `rpc` mode: one primary node + stateless worker nodes routing DB operations over Distributed Erlang `:erpc` with explicit `{mod, fun, args}` tuples.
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

### SSH TUI Keybindings & Slash Commands

- `Tab` / `Shift+Tab`: cycle focus between **Composer**, **Rooms**, and **Online Users**
- `j`/`k` or `↑`/`↓` + `Enter`: switch channels/DMs (Rooms pane) or open a 1:1 DM (Online Users pane)
- `PageUp` / `PageDown`: scroll message history
- `Ctrl+Q` or `Ctrl+C`: disconnect cleanly
- Slash commands in Composer:
  - `/join #room`
  - `/create #room [topic]`
  - `/private #room [topic]`
  - `/invite @user`
  - `/dm @user`
  - `/topic <text>`
  - `/rooms`
  - `/help`
  - `/quit`

## 2-Node Local BEAM Cluster (`rpc` Mode)

Run a local primary DB node (`node1@127.0.0.1` on `:4000` / SSH `:2222`) paired with a stateless `:erpc` worker node (`node2@127.0.0.1` on `:4001` / SSH `:2223`):

```bash
./scripts/dev_cluster.sh
```

Or run an automated health + `:erpc` + SSH smoke test:

```bash
./scripts/dev_cluster.sh --smoke-test
```

## Docker & LiteFS

Run the 2-node cluster with Docker Compose:

```bash
docker compose up --build
```

For multi-region/multi-node local-read replicas using LiteFS, see the reference configuration in [`litefs.yml`](litefs.yml).

## Development & Branch Workflow

- `main`: production/release branch (updated via reviewed PRs from `dev`).
- `dev`: long-running integration branch; create feature branches off `dev`.
- CI (`.github/workflows/ci.yml`) runs `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix credo --strict`, and `mix test` on pushes and PRs to `dev` and `main`.

See [`docs/IMPLEMENTATION_PLAN.md`](docs/IMPLEMENTATION_PLAN.md) for the full architecture blueprint.

## License

Freechat is released under the [MIT License](LICENSE).
