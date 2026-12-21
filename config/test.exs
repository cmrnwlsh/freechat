import Config

config :bcrypt_elixir, :log_rounds, 4

config :freechat, Freechat.Repo,
  database: Path.expand("../freechat_test#{System.get_env("MIX_TEST_PARTITION")}.db", __DIR__),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 5,
  journal_mode: :wal,
  synchronous: :normal,
  temp_store: :memory,
  cache_size: -64_000,
  busy_timeout: 5_000,
  foreign_keys: :on

config :freechat, :ssh,
  enabled: false,
  port: 0,
  system_dir: nil

config :freechat, :bootstrap_default_rooms, false

config :freechat, :rate_limits,
  web_login: {10, 60_000},
  web_login_ip: {30, 60_000},
  web_register: {5, 60_000},
  web_password_update: {20, 60_000},
  ssh_auth: {10, 60_000},
  ssh_auth_ip: {20, 60_000},
  ssh_auth_global: {60, 60_000},
  ssh_pubkey: {200, 60_000},
  ssh_pubkey_global: {600, 60_000},
  chat_message: {200, 10_000},
  chat_reaction: {200, 10_000},
  image_upload: {100, 60_000}

config :freechat, FreechatWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base:
    "freechat_test_secret_key_base_only_used_during_mix_test_execution_1234567890abcdef",
  server: false

config :logger, level: :warning

config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  enable_expensive_runtime_checks: true
