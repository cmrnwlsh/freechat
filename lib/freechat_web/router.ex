defmodule FreechatWeb.Router do
  use FreechatWeb, :router

  import FreechatWeb.UserAuth

  @secure_browser_headers %{
    "content-security-policy" =>
      "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; " <>
        "script-src 'self'; connect-src 'self' ws: wss:; frame-src 'self'; " <>
        "frame-ancestors 'none'; base-uri 'self'; form-action 'self'",
    "referrer-policy" => "strict-origin-when-cross-origin"
  }

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug FreechatWeb.ClientIP, :session
    plug :fetch_live_flash
    plug :put_root_layout, html: {FreechatWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers, @secure_browser_headers
    plug :fetch_current_scope
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :authenticated_media do
    plug :fetch_session
    plug :fetch_current_scope
    plug :require_authenticated_media
  end

  scope "/", FreechatWeb do
    pipe_through :api

    get "/healthz", HealthController, :index
  end

  scope "/", FreechatWeb do
    pipe_through :authenticated_media

    get "/attachments/:id", AttachmentController, :show
  end

  scope "/", FreechatWeb do
    pipe_through [:browser, :redirect_if_user_is_authenticated]

    live_session :redirect_if_authenticated,
      on_mount: [
        {FreechatWeb.UserAuth, :allow_ecto_sandbox},
        {FreechatWeb.UserAuth, :redirect_if_authenticated}
      ] do
      live "/register", UserRegistrationLive, :new
      live "/login", UserLoginLive, :new
    end
  end

  scope "/", FreechatWeb do
    pipe_through :browser

    post "/login", UserSessionController, :create
    delete "/logout", UserSessionController, :delete
  end

  scope "/", FreechatWeb do
    pipe_through [:browser, :require_authenticated_user]

    live_session :require_authenticated,
      on_mount: [
        {FreechatWeb.UserAuth, :allow_ecto_sandbox},
        {FreechatWeb.UserAuth, :require_authenticated}
      ] do
      live "/", ChatLive, :index
      live "/rooms/:room_id", ChatLive, :show
      live "/settings", UserSettingsLive, :edit
    end
  end
end
