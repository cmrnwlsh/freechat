defmodule Freechat.SSH.KeyCallback do
  @moduledoc """
  OTP `:ssh_server_key_api` callback delegating host keys to `:ssh_file`
  and authenticating client OpenSSH public keys via `Freechat.Accounts`.
  """

  @behaviour :ssh_server_key_api

  alias Freechat.Accounts
  alias Freechat.Accounts.User
  alias Freechat.RateLimiter

  @max_subject_bytes 64

  @impl :ssh_server_key_api
  def host_key(algorithm, daemon_options) do
    :ssh_file.host_key(algorithm, daemon_options)
  end

  @impl :ssh_server_key_api
  def is_auth_key(public_key, ssh_user, _daemon_options) do
    case decode_ssh_chars(ssh_user) do
      {:ok, username} ->
        subject = username |> User.normalize_username() |> rate_limit_subject()

        case RateLimiter.check_rates([{:ssh_pubkey, subject}, {:ssh_pubkey_global, :global}]) do
          :ok -> Accounts.authenticate_ssh_public_key(username, public_key)
          {:error, :rate_limited} -> false
        end

      :error ->
        _ = RateLimiter.check_rate(:ssh_pubkey_global, :global)
        false
    end
  end

  defp decode_ssh_chars(input) when is_list(input) or is_binary(input) do
    case :unicode.characters_to_binary(input) do
      bin when is_binary(bin) ->
        if String.valid?(bin), do: {:ok, bin}, else: :error

      _ ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  defp decode_ssh_chars(_), do: :error

  defp rate_limit_subject(key) when byte_size(key) <= @max_subject_bytes, do: key

  defp rate_limit_subject(key) do
    ":sha256:" <> Base.encode16(:crypto.hash(:sha256, key), case: :lower)
  end
end
