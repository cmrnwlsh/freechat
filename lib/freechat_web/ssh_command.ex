defmodule FreechatWeb.SSHCommand do
  @moduledoc """
  Formats user-facing SSH connection commands from endpoint host and SSH port
  configuration, omitting `-p` when using the standard SSH port `22` and
  including `-6` when `:ipv6_only` is enabled.
  """

  alias FreechatWeb.Endpoint

  @default_ssh_port 22

  @doc """
  Formats the SSH connection command for `username` using the configured
  endpoint host, public SSH port, and IPv6-only setting.
  """
  @spec format(String.t()) :: String.t()
  def format(username) when is_binary(username) do
    ssh_cfg = Application.get_env(:freechat, :ssh, [])
    port = Keyword.get(ssh_cfg, :public_port) || Keyword.get(ssh_cfg, :port, 2222)
    ipv6_only = Keyword.get(ssh_cfg, :ipv6_only, false)
    host = Endpoint.config(:url)[:host] || "localhost"
    format(username, host, port, ipv6_only: ipv6_only)
  end

  @doc """
  Formats an SSH connection command for `username`, `host`, and `port`,
  omitting `-p 22` for the default SSH port and prepending `-6` when
  `ipv6_only: true` is passed.
  """
  @spec format(String.t(), String.t(), non_neg_integer(), keyword()) :: String.t()
  def format(username, host, port, opts \\ [])

  def format(username, host, @default_ssh_port, opts)
      when is_binary(username) and is_binary(host) and is_list(opts) do
    "#{ssh_prefix(opts)} #{username}@#{host}"
  end

  def format(username, host, port, opts)
      when is_binary(username) and is_binary(host) and is_integer(port) and is_list(opts) do
    "#{ssh_prefix(opts)} #{username}@#{host} -p #{port}"
  end

  defp ssh_prefix(opts) do
    if Keyword.get(opts, :ipv6_only, false), do: "ssh -6", else: "ssh"
  end
end
