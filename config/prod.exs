import Config

config :freechat, FreechatWeb.Endpoint,
  cache_static_manifest: "priv/static/cache_manifest.json",
  force_ssl: [
    hsts: true,
    rewrite_on: [:x_forwarded_proto],
    exclude: [paths: ["/healthz"], hosts: ["localhost", "127.0.0.1"]]
  ]

config :logger, level: :info
