defmodule Freechat.SSH.KeyCallback do
  @moduledoc """
  OTP `:ssh_server_key_api` callback delegating host keys to `:ssh_file`
  and authenticating client OpenSSH public keys via `Freechat.Accounts`.
  """

  @behaviour :ssh_server_key_api

  @impl :ssh_server_key_api
  def host_key(algorithm, daemon_options) do
    :ssh_file.host_key(algorithm, daemon_options)
  end

  @impl :ssh_server_key_api
  def is_auth_key(public_key, ssh_user, _daemon_options) do
    Freechat.Accounts.authenticate_ssh_public_key(to_string(ssh_user), public_key)
  end
end
