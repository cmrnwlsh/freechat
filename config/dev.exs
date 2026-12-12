import Config

config :freechat, Freechat.Repo,
  database: Path.expand("../freechat_dev.db", __DIR__),
  pool_size: 5,
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  journal_mode: :wal,
  synchronous: :normal,
  temp_store: :memory,
  cache_size: -64_000,
  busy_timeout: 5_000,
  foreign_keys: :on

config :freechat, FreechatWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4000],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base:
    "freechat_dev_secret_key_base_please_do_not_use_this_in_production_change_it_1234567890",
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:freechat, ~w(--sourcemap=inline --watch)]},
    tailwind: {Tailwind, :install_and_run, [:freechat, ~w(--watch)]}
  ]

config :freechat, FreechatWeb.Endpoint,
  live_reload: [
    web_console_logger: true,
    patterns: [
      ~r"priv/static/(?!uploads/).*(js|css|png|jpeg|jpg|gif|svg)$",
      ~r"lib/freechat_web/(controllers|live|components)/.*(ex|heex)$"
    ]
  ]

config :freechat, dev_routes: true

config :logger, :default_formatter, format: "[$level] $message\n"

config :phoenix, :stacktrace_depth, 20
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  debug_heex_annotations: true,
  debug_attributes: true,
  enable_expensive_runtime_checks: true
