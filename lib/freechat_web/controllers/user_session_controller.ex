defmodule FreechatWeb.UserSessionController do
  @moduledoc """
  Handles browser session creation (login, post-registration, password update) and logout.
  """

  use FreechatWeb, :controller

  alias Freechat.Accounts
  alias Freechat.RateLimiter
  alias FreechatWeb.ClientIP
  alias FreechatWeb.UserAuth

  def create(conn, %{"_action" => "registered"} = params) do
    create_session(conn, params, "Account created! Welcome to Freechat.")
  end

  def create(conn, %{"_action" => "password_updated"} = params) do
    conn
    |> put_session(:user_return_to, ~p"/settings")
    |> create_session(params, "Password updated successfully.")
  end

  def create(conn, params) do
    create_session(conn, params, "Welcome back!")
  end

  def delete(conn, _params) do
    conn
    |> put_flash(:info, "Logged out successfully.")
    |> UserAuth.log_out_user()
  end

  defp create_session(conn, %{"user" => user_params}, info) when is_map(user_params) do
    username = safe_string_param(user_params, "username")
    password = safe_string_param(user_params, "password")
    client_ip = ClientIP.from_conn(conn)
    user_key = {client_ip, String.downcase(String.trim(username))}

    with :ok <- RateLimiter.check_rate(:web_login_ip, client_ip),
         :ok <- RateLimiter.check_rate(:web_login, user_key),
         true <- valid_credentials_input?(user_params),
         user when not is_nil(user) <-
           Accounts.get_user_by_username_and_password(username, password) do
      conn
      |> put_flash(:info, info)
      |> UserAuth.log_in_user(user, user_params)
    else
      {:error, :rate_limited} ->
        redirect_login_error(
          conn,
          "Too many login attempts. Please wait a minute and try again.",
          username
        )

      _ ->
        redirect_login_error(conn, "Invalid username or password", username)
    end
  end

  defp create_session(conn, _params, _info) do
    client_ip = ClientIP.from_conn(conn)

    case RateLimiter.check_rate(:web_login_ip, client_ip) do
      :ok ->
        redirect_login_error(conn, "Invalid username or password", "")

      {:error, :rate_limited} ->
        redirect_login_error(
          conn,
          "Too many login attempts. Please wait a minute and try again.",
          ""
        )
    end
  end

  defp valid_credentials_input?(user_params) do
    valid_utf8_binary?(Map.get(user_params, "username", "")) and
      valid_utf8_binary?(Map.get(user_params, "password", ""))
  end

  defp valid_utf8_binary?(value) when is_binary(value), do: String.valid?(value)
  defp valid_utf8_binary?(_value), do: false

  defp safe_string_param(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) -> if String.valid?(value), do: value, else: ""
      _ -> ""
    end
  end

  defp redirect_login_error(conn, message, username) do
    conn
    |> put_flash(:error, message)
    |> put_flash(:username, String.slice(username, 0, 40))
    |> redirect(to: ~p"/login")
  end
end
