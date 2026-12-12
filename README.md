# Freechat

An open-source, real-time chat application built with **Elixir**, **Phoenix LiveView**, **SQLite (`ecto_sqlite3`)**, and **[`ex_ratatui`](https://ex-ratatui.hexdocs.pm/)** — serving both a responsive web frontend and a live **SSH Terminal UI (TUI)** (`ssh <username>@<host> -p 2222`) over the exact same channels, direct messages, and presence state.

Designed to run effortlessly on a **single node** (zero external database or broker dependencies) and scale horizontally across a **multi-node BEAM cluster** via `:erpc` write/read routing or LiteFS read replicas.

## Key Features (Planned v1)

- **Dual Interface, Unified State**: Real-time 3-column chat experience on Phoenix LiveView (Web) and `ExRatatui.SSH.Daemon` (SSH TUI) powered by shared contexts and `Phoenix.PubSub`.
- **Single Account Across Web & SSH**: Username/password registration and login, plus SSH public key management in Web `/settings` (`user_ssh_keys`) with SSH password authentication fallback.
- **Channels, DMs & Presence**: Public channels (`#general`, `#random`, plus discovery/creation), private invite-only channels, idempotent 1:1 DMs, cross-transport unread tracking (`last_read_at`), and live `Phoenix.Presence` showing `web` / `ssh` status badges.
- **SQLite That Scales**:
  - `single` mode: local SQLite WAL mode with zero external dependencies.
  - `rpc` mode: one primary DB node + stateless worker nodes routing DB operations over Distributed Erlang `:erpc`.
  - `litefs` mode: local SQLite read replicas per node with primary lease write forwarding.

## Project Status

This repository currently contains the repository scaffolding and the full technical blueprint for bootstrapping v1.

👉 **Read the full blueprint:** [`docs/IMPLEMENTATION_PLAN.md`](docs/IMPLEMENTATION_PLAN.md)

## License

Freechat is released under the [MIT License](LICENSE).
