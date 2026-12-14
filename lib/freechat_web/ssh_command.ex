defmodule FreechatWeb.SSHCommand do
  @moduledoc """
  Formats user-facing SSH connection commands from endpoint host and SSH port
  configuration, omitting `-p` when using the standard SSH port `22`.
  """

  alias FreechatWeb.Endpoint

  @default_ssh_port 22

  @doc """
  Formats the SSH connection command for `username` using the configured
  endpoint host and public SSH port.
  """
  @spec format(String.t()) :: String.t()
  def format(username) when is_binary(username) do
    ssh_cfg = Application.get_env(:freechat, :ssh, [])
    port = Keyword.get(ssh_cfg, :public_port) || Keyword.get(ssh_cfg, :port, 2222)
    host = Endpoint.config(:url)[:host] || "localhost"
    format(username, host, port)
  end

  @doc """
  Formats an SSH connection command for `username`, `host`, and `port`,
  omitting `-p 22` for the default SSH port.
  """
  @spec format(String.t(), String.t(), non_neg_integer()) :: String.t()
  def format(username, host, @default_ssh_port)
      when is_binary(username) and is_binary(host) do
    "ssh #{username}@#{host}"
  end

  def format(username, host, port)
      when is_binary(username) and is_binary(host) and is_integer(port) do
    "ssh #{username}@#{host} -p #{port}"
  end
end
