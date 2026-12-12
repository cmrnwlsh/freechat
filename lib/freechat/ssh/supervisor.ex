defmodule Freechat.SSH.Supervisor do
  @moduledoc """
  Supervises `ExRatatui.SSH.Daemon` when SSH access is enabled.
  """

  use Supervisor

  alias ExRatatui.SSH.Daemon

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    ssh_cfg = Application.get_env(:freechat, :ssh, [])

    children =
      if Keyword.get(ssh_cfg, :enabled, false) do
        [{Daemon, daemon_opts(ssh_cfg)}]
      else
        []
      end

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc """
  Builds `ExRatatui.SSH.Daemon` options ensuring `:auto_host_key` and `:system_dir`
  are never set simultaneously.
  """
  @spec daemon_opts(keyword()) :: keyword()
  def daemon_opts(ssh_cfg) do
    base = [
      mod: Freechat.TUI.ChatApp,
      port: Keyword.get(ssh_cfg, :port, 2222),
      key_cb: {Freechat.SSH.KeyCallback, []},
      pwdfun: &Freechat.SSH.Authenticator.verify_password/2
    ]

    case Keyword.get(ssh_cfg, :system_dir) do
      dir when is_binary(dir) and dir != "" ->
        Keyword.put(base, :system_dir, Daemon.ensure_host_key!(dir))

      dir when is_list(dir) and dir != [] ->
        Keyword.put(base, :system_dir, Daemon.ensure_host_key!(List.to_string(dir)))

      _ ->
        Keyword.put(base, :auto_host_key, true)
    end
  end
end
