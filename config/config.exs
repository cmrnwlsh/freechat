import Config

config :freechat,
  ecto_repos: [Freechat.Repo],
  generators: [timestamp_type: :utc_datetime_usec, binary_id: true]

config :freechat, Freechat.DB,
  mode: :single,
  role: :primary,
  primary_node: nil,
  litefs_dir: "/litefs",
  rpc_timeout: 10_000

config :freechat, Freechat.Cluster.Connector,
  nodes: [],
  interval_ms: 5_000

config :freechat, :ssh,
  enabled: true,
  port: 2222,
  public_port: 2222,
  ipv6_only: false,
  rate_limit_by_ip: false,
  max_sessions: 100,
  max_channels: 4,
  max_auth_tries: 3,
  hello_timeout_ms: 10_000,
  negotiation_timeout_ms: 30_000,
  max_initial_idle_time_ms: 30_000,
  idle_time_ms: 60_000,
  system_dir: nil,
  image_protocol: :auto,
  image_font_size: {10, 20}

config :freechat, :registration,
  enabled: true,
  invite_code: nil

config :freechat, :trust_proxy_headers, false
config :freechat, :fly_proxy, false
config :freechat, :max_image_upload_bytes, 5_000_000

config :freechat, :rate_limits,
  web_login: {10, 60_000},
  web_login_ip: {30, 60_000},
  web_register: {5, 60_000},
  web_password_update: {5, 60_000},
  ssh_auth: {10, 60_000},
  ssh_auth_ip: {20, 60_000},
  ssh_auth_global: {60, 60_000},
  ssh_pubkey: {60, 60_000},
  ssh_pubkey_global: {300, 60_000},
  chat_message: {25, 10_000},
  chat_reaction: {40, 10_000},
  image_upload: {10, 60_000}

config :freechat, FreechatWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: FreechatWeb.ErrorHTML, json: FreechatWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Freechat.PubSub,
  live_view: [signing_salt: "Fr3eCh4tLvS4lt01"]

config :phoenix_live_view,
  root_tag_attribute: "phx-r"

config :esbuild,
  version: "0.25.0",
  freechat: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

config :tailwind,
  version: "4.0.9",
  freechat: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

if to_string(:erlang.system_info(:system_architecture)) =~ "android" do
  config :tailwind, target: "linux-arm64-musl"

  termux_alpine_rootfs =
    "/data/data/com.termux/files/usr/var/lib/proot-distro/containers/alpine/rootfs"

  termux_tailwind_bin = Path.expand("../_build/tailwind-linux-arm64-musl-4.0.9", __DIR__)

  if File.dir?(termux_alpine_rootfs) and File.exists?(termux_tailwind_bin) do
    config :tailwind,
      path: Path.expand("../scripts/termux-tailwind.sh", __DIR__),
      version_check: false
  end
end

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :phoenix, :json_library, Jason

import_config "#{config_env()}.exs"
