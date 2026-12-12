defmodule Freechat.SSH.Authenticator do
  @moduledoc """
  Password authentication (`pwdfun/2`) callback for OTP `:ssh.daemon/2`.
  """

  alias Freechat.Accounts

  @doc """
  Verifies SSH username/password credentials against `Freechat.Accounts`.
  """
  @spec verify_password(charlist(), charlist()) :: boolean()
  def verify_password(user_chars, pass_chars)
      when is_list(user_chars) and is_list(pass_chars) do
    username = List.to_string(user_chars)
    password = List.to_string(pass_chars)
    not is_nil(Accounts.get_user_by_username_and_password(username, password))
  end

  def verify_password(_, _), do: false
end
