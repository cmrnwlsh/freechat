defmodule FreechatWeb.UserAuth do
  @moduledoc """
  Authentication plugs, session helpers, and LiveView `on_mount` hooks
  populating `%Freechat.Accounts.Scope{}`.
  """

  use FreechatWeb, :verified_routes

  import Phoenix.Controller
  import Plug.Conn

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope

  @max_age 60 * 60 * 24 * 60
  @remember_me_cookie "_freechat_web_remember_me"
  @remember_me_options [sign: true, max_age: @max_age, same_site: "Lax"]

  @doc """
  Logs the user in, stores a session token, and redirects to the intended path.
  """
  @spec log_in_user(Plug.Conn.t(), Accounts.User.t(), map()) :: Plug.Conn.t()
  def log_in_user(conn, user, params \\ %{}) do
    revoke_previous_session(conn)
    token = Accounts.generate_user_session_token(user)
    user_return_to = get_session(conn, :user_return_to)

    conn
    |> renew_session()
    |> put_token_in_session(token)
    |> maybe_write_remember_me_cookie(token, params)
    |> redirect(to: user_return_to || signed_in_path(conn))
  end

  @doc """
  Logs the user out, revokes the session token, and disconnects LiveViews.
  """
  @spec log_out_user(Plug.Conn.t()) :: Plug.Conn.t()
  def log_out_user(conn) do
    user_token = get_session(conn, :user_token)
    user_token && Accounts.delete_user_session_token(user_token)

    if live_socket_id = get_session(conn, :live_socket_id) do
      FreechatWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
    |> renew_session()
    |> delete_resp_cookie(@remember_me_cookie)
    |> put_resp_header("clear-site-data", ~s("cache"))
    |> redirect(to: ~p"/login")
  end

  @doc """
  Authenticates the user by inspecting session or remember-me cookie and assigns `:current_scope`.
  """
  @spec fetch_current_scope(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def fetch_current_scope(conn, _opts) do
    case get_session(conn, :user_token) do
      token when is_binary(token) ->
        user = Accounts.get_user_by_session_token(token)
        assign(conn, :current_scope, Scope.for_user(user))

      _ ->
        fetch_scope_from_remember_me_cookie(conn)
    end
  end

  @doc """
  Plug redirecting authenticated users away from login/register routes.
  """
  @spec redirect_if_user_is_authenticated(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def redirect_if_user_is_authenticated(conn, _opts) do
    if conn.assigns[:current_scope] && conn.assigns[:current_scope].user do
      conn
      |> redirect(to: signed_in_path(conn))
      |> halt()
    else
      conn
    end
  end

  @doc """
  Plug enforcing an authenticated user on protected routes.
  """
  @spec require_authenticated_user(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def require_authenticated_user(conn, _opts) do
    if conn.assigns[:current_scope] && conn.assigns[:current_scope].user do
      conn
    else
      conn
      |> put_flash(:error, "Please log in to access Freechat.")
      |> maybe_store_return_to()
      |> redirect(to: ~p"/login")
      |> halt()
    end
  end

  @doc """
  Plug enforcing an authenticated user on media routes with a plain-text `401` response
  (no HTML redirect, flash write, or `:user_return_to` session mutation).
  """
  @spec require_authenticated_media(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def require_authenticated_media(conn, _opts) do
    if conn.assigns[:current_scope] && conn.assigns[:current_scope].user do
      conn
    else
      conn
      |> put_resp_content_type("text/plain")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(:unauthorized, "Unauthorized")
      |> halt()
    end
  end

  @doc """
  LiveView `on_mount` hooks for `:allow_ecto_sandbox`, `:mount_current_scope`,
  `:require_authenticated`, and `:redirect_if_authenticated`.
  """
  if Application.compile_env(:freechat, :sql_sandbox) do
    def on_mount(:allow_ecto_sandbox, _params, _session, socket) do
      metadata =
        if Phoenix.LiveView.connected?(socket) do
          Phoenix.LiveView.get_connect_info(socket, :user_agent)
        end

      if is_binary(metadata) do
        Phoenix.Ecto.SQL.Sandbox.allow(metadata, Ecto.Adapters.SQL.Sandbox)
      end

      {:cont, socket}
    end
  else
    def on_mount(:allow_ecto_sandbox, _params, _session, socket) do
      {:cont, socket}
    end
  end

  def on_mount(:mount_current_scope, _params, session, socket) do
    {:cont, mount_current_scope(socket, session)}
  end

  def on_mount(:require_authenticated, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if socket.assigns.current_scope.user do
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, "You must log in to access this page.")
        |> Phoenix.LiveView.redirect(to: ~p"/login")

      {:halt, socket}
    end
  end

  def on_mount(:redirect_if_authenticated, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if socket.assigns.current_scope.user do
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/")}
    else
      {:cont, socket}
    end
  end

  defp mount_current_scope(socket, session) do
    Phoenix.Component.assign_new(socket, :current_scope, fn ->
      user =
        if user_token = session["user_token"] do
          Accounts.get_user_by_session_token(user_token)
        end

      Scope.for_user(user)
    end)
  end

  defp revoke_previous_session(conn) do
    if prev_token = get_session(conn, :user_token) do
      Accounts.delete_user_session_token(prev_token)
    end

    if prev_live_socket_id = get_session(conn, :live_socket_id) do
      FreechatWeb.Endpoint.broadcast(prev_live_socket_id, "disconnect", %{})
    end

    :ok
  end

  defp maybe_write_remember_me_cookie(conn, token, %{"remember_me" => "true"}) do
    put_resp_cookie(conn, @remember_me_cookie, token, @remember_me_options)
  end

  defp maybe_write_remember_me_cookie(conn, _token, _params) do
    delete_resp_cookie(conn, @remember_me_cookie)
  end

  defp fetch_scope_from_remember_me_cookie(conn) do
    conn = fetch_cookies(conn, signed: [@remember_me_cookie])

    case conn.cookies[@remember_me_cookie] do
      token when is_binary(token) ->
        authenticate_remember_me_token(conn, token)

      _ ->
        conn
        |> maybe_clear_invalid_remember_me_cookie()
        |> assign(:current_scope, Scope.for_user(nil))
    end
  end

  defp authenticate_remember_me_token(conn, token) do
    case Accounts.get_user_by_session_token(token) do
      %Accounts.User{} = user ->
        conn
        |> put_token_in_session(token)
        |> assign(:current_scope, Scope.for_user(user))

      nil ->
        conn
        |> delete_resp_cookie(@remember_me_cookie)
        |> assign(:current_scope, Scope.for_user(nil))
    end
  end

  defp maybe_clear_invalid_remember_me_cookie(conn) do
    if Map.has_key?(conn.req_cookies, @remember_me_cookie) do
      delete_resp_cookie(conn, @remember_me_cookie)
    else
      conn
    end
  end

  defp renew_session(conn) do
    delete_csrf_token()

    conn
    |> configure_session(renew: true)
    |> clear_session()
  end

  defp put_token_in_session(conn, token) do
    conn
    |> put_session(:user_token, token)
    |> put_session(:live_socket_id, "users_sessions:#{Base.url_encode64(token)}")
  end

  defp maybe_store_return_to(%{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn

  defp signed_in_path(_conn), do: ~p"/"
end
