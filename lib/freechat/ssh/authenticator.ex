defmodule Freechat.SSH.Authenticator do
  @moduledoc """
  Password authentication (`pwdfun/4`) and failure logging (`failfun/3`)
  callbacks for OTP `:ssh.daemon/2`.
  """

  require Logger

  alias Freechat.Accounts
  alias Freechat.RateLimiter

  @default_max_auth_tries 3

  @doc """
  Verifies SSH username/password credentials against `Freechat.Accounts`,
  enforcing global, optional per-IP, per-username, and per-connection limits.
  """
  @spec verify_password(charlist(), charlist(), term(), term()) ::
          boolean() | :disconnect | {boolean(), non_neg_integer()}
  def verify_password(user_chars, pass_chars, peer_address, state)
      when is_list(user_chars) and is_list(pass_chars) do
    attempts = normalize_attempts(state)
    ssh_cfg = Application.get_env(:freechat, :ssh, [])
    max_tries = Keyword.get(ssh_cfg, :max_auth_tries, @default_max_auth_tries)

    if attempts >= max_tries do
      :disconnect
    else
      check_rate_and_authenticate(
        user_chars,
        pass_chars,
        peer_address,
        attempts,
        max_tries,
        ssh_cfg
      )
    end
  end

  def verify_password(_, _, _, _), do: :disconnect

  @doc """
  Convenience 2-arity wrapper for tests and `:ssh` `pwdfun/2` compatibility.
  """
  @spec verify_password(charlist(), charlist()) :: boolean()
  def verify_password(user_chars, pass_chars)
      when is_list(user_chars) and is_list(pass_chars) do
    case verify_password(user_chars, pass_chars, nil, :undefined) do
      true -> true
      {true, _} -> true
      _ -> false
    end
  end

  def verify_password(_, _), do: false

  @doc """
  Logs failed SSH authentication attempts for `:ssh.daemon/2` `:failfun`.
  """
  @spec log_auth_failure(term(), term(), term()) :: :ok
  def log_auth_failure(user, peer_address, reason) do
    safe_user = sanitize_username(user)
    peer_ip = format_peer_ip(peer_address)
    Logger.warning("SSH auth failed user=#{safe_user} ip=#{peer_ip} reason=#{inspect(reason)}")
    :ok
  end

  @doc """
  Formats an OTP `:ssh` peer address `{ip_tuple, port}` into an IP string.
  """
  @spec format_peer_ip(term()) :: String.t()
  def format_peer_ip({ip_tuple, _port}) when is_tuple(ip_tuple) do
    case :inet.ntoa(ip_tuple) do
      {:error, _} -> "unknown"
      chars -> List.to_string(chars)
    end
  end

  def format_peer_ip(_), do: "unknown"

  defp check_rate_and_authenticate(
         user_chars,
         pass_chars,
         peer_address,
         attempts,
         max_tries,
         ssh_cfg
       ) do
    username = List.to_string(user_chars)
    password = List.to_string(pass_chars)
    key = String.downcase(String.trim(username))

    with :ok <- RateLimiter.check_rate(:ssh_auth_global, :global),
         :ok <- check_ip_rate(peer_address, ssh_cfg),
         :ok <- RateLimiter.check_rate(:ssh_auth, key) do
      authenticate_user(username, password, attempts, max_tries)
    else
      {:error, :rate_limited} -> :disconnect
    end
  end

  defp authenticate_user(username, password, attempts, max_tries) do
    case Accounts.authenticate_ssh_password(username, password) do
      %Accounts.User{} ->
        {true, 0}

      nil ->
        next_attempts = attempts + 1
        if next_attempts >= max_tries, do: :disconnect, else: {false, next_attempts}
    end
  end

  defp check_ip_rate(nil, _ssh_cfg), do: :ok

  defp check_ip_rate(peer_address, ssh_cfg) do
    if Keyword.get(ssh_cfg, :rate_limit_by_ip, false) do
      RateLimiter.check_rate(:ssh_auth_ip, format_peer_ip(peer_address))
    else
      :ok
    end
  end

  defp normalize_attempts(n) when is_integer(n) and n >= 0, do: n
  defp normalize_attempts(_), do: 0

  defp sanitize_username(user) when is_list(user) do
    user |> to_string() |> sanitize_username()
  rescue
    _ -> "invalid"
  end

  defp sanitize_username(user) when is_binary(user) do
    user
    |> String.trim()
    |> String.replace(~r/[\r\n\t\s]+/, "_")
    |> String.slice(0, 40)
    |> case do
      "" -> "unknown"
      val -> val
    end
  end

  defp sanitize_username(_), do: "unknown"
end
