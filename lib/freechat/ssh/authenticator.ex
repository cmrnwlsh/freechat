defmodule Freechat.SSH.Authenticator do
  @moduledoc """
  Password authentication (`pwdfun/2`) callback for OTP `:ssh.daemon/2`.
  """

  alias Freechat.Accounts
  alias Freechat.RateLimiter

  @doc """
  Verifies SSH username/password credentials against `Freechat.Accounts`.
  """
  @spec verify_password(charlist(), charlist()) :: boolean()
  def verify_password(user_chars, pass_chars)
      when is_list(user_chars) and is_list(pass_chars) do
    username = List.to_string(user_chars)
    password = List.to_string(pass_chars)
    key = String.downcase(String.trim(username))

    with :ok <- RateLimiter.check_rate(:ssh_auth, key),
         %Accounts.User{} <- Accounts.get_user_by_username_and_password(username, password) do
      true
    else
      _ -> false
    end
  end

  def verify_password(_, _), do: false
end
