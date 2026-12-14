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
      pwdfun: &Freechat.SSH.Authenticator.verify_password/4,
      auth_methods: ~c"publickey,password",
      tcpip_tunnel_in: false,
      tcpip_tunnel_out: false,
      parallel_login: false,
      max_sessions: Keyword.get(ssh_cfg, :max_sessions, 100),
      max_channels: Keyword.get(ssh_cfg, :max_channels, 4),
      hello_timeout: Keyword.get(ssh_cfg, :hello_timeout_ms, 10_000),
      negotiation_timeout: Keyword.get(ssh_cfg, :negotiation_timeout_ms, 30_000),
      max_initial_idle_time: Keyword.get(ssh_cfg, :max_initial_idle_time_ms, 30_000),
      idle_time: Keyword.get(ssh_cfg, :idle_time_ms, 60_000),
      failfun: &Freechat.SSH.Authenticator.log_auth_failure/3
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
