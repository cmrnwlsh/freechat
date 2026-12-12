defmodule FreechatWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :freechat

  @session_options [
    store: :cookie,
    key: "_freechat_key",
    signing_salt: "Fr3eCh4tSess1on",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [:peer_data, :x_headers, session: @session_options]],
    longpoll: [connect_info: [:peer_data, :x_headers, session: @session_options]]

  plug Plug.Static,
    at: "/",
    from: :freechat,
    gzip: not code_reloading?,
    only: FreechatWeb.static_paths(),
    raise_on_missing_only: code_reloading?

  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
    plug Phoenix.Ecto.CheckRepoStatus, otp_app: :freechat
  end

  plug FreechatWeb.ClientIP
  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug FreechatWeb.Router
end
