defmodule FreechatWeb.UserSessionController do
  @moduledoc """
  Handles browser session creation (login, post-registration, password update) and logout.
  """

  use FreechatWeb, :controller

  alias Freechat.Accounts
  alias Freechat.RateLimiter
  alias FreechatWeb.UserAuth

  def create(conn, %{"_action" => "registered"} = params) do
    create_session(conn, params, "Account created! Welcome to Freechat.", rate_limit?: false)
  end

  def create(conn, %{"_action" => "password_updated"} = params) do
    conn
    |> put_session(:user_return_to, ~p"/settings")
    |> create_session(params, "Password updated successfully.", rate_limit?: false)
  end

  def create(conn, params) do
    create_session(conn, params, "Welcome back!", rate_limit?: true)
  end

  def delete(conn, _params) do
    conn
    |> put_flash(:info, "Logged out successfully.")
    |> UserAuth.log_out_user()
  end

  defp create_session(conn, %{"user" => user_params}, info, opts) do
    username = Map.get(user_params, "username", "")
    password = Map.get(user_params, "password", "")
    limit_key = {client_ip(conn), String.downcase(String.trim(username))}

    with :ok <- maybe_check_login_rate(Keyword.get(opts, :rate_limit?, true), limit_key),
         user when not is_nil(user) <-
           Accounts.get_user_by_username_and_password(username, password) do
      conn
      |> put_flash(:info, info)
      |> UserAuth.log_in_user(user, user_params)
    else
      {:error, :rate_limited} ->
        conn
        |> put_flash(:error, "Too many login attempts. Please wait a minute and try again.")
        |> put_flash(:username, String.slice(username, 0, 40))
        |> redirect(to: ~p"/login")

      _ ->
        conn
        |> put_flash(:error, "Invalid username or password")
        |> put_flash(:username, String.slice(username, 0, 40))
        |> redirect(to: ~p"/login")
    end
  end

  defp maybe_check_login_rate(true, key), do: RateLimiter.check_rate(:web_login, key)
  defp maybe_check_login_rate(false, _key), do: :ok

  defp client_ip(conn) do
    conn.remote_ip |> :inet.ntoa() |> to_string()
  end
end
