defmodule Freechat.SSH.Supervisor do
  @moduledoc """
  Supervises `Freechat.TUI.ImageTaskSupervisor` unconditionally and
  `ExRatatui.SSH.Daemon` (backed by `Freechat.SSH.Channel`) when SSH access is
  enabled.
  """

  use Supervisor

  alias ExRatatui.SSH.Daemon
  alias Freechat.SSH.{Authenticator, Channel, KeyCallback}
  alias Freechat.TUI.{ChatApp, ImageTaskSupervisor}

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    ssh_cfg = Application.get_env(:freechat, :ssh, [])

    max_image_decode_tasks = Keyword.get(ssh_cfg, :max_image_decode_tasks, 16)

    children =
      [{Task.Supervisor, name: ImageTaskSupervisor, max_children: max_image_decode_tasks}] ++
        if Keyword.get(ssh_cfg, :enabled, false) do
          [{Daemon, daemon_opts(ssh_cfg)}]
        else
          []
        end

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc """
  Builds `ExRatatui.SSH.Daemon` options ensuring `:auto_host_key` and `:system_dir`
  are never set simultaneously, and wiring `Freechat.SSH.Channel` through
  `:daemon_starter`.
  """
  @spec daemon_opts(keyword()) :: keyword()
  def daemon_opts(ssh_cfg) do
    base = [
      mod: Keyword.get(ssh_cfg, :mod, ChatApp),
      app_opts: Keyword.get(ssh_cfg, :app_opts, []),
      port: Keyword.get(ssh_cfg, :port, 2222),
      image_protocol: Keyword.get(ssh_cfg, :image_protocol, :auto),
      image_font_size: Keyword.get(ssh_cfg, :image_font_size, {10, 20}),
      daemon_starter: Keyword.get(ssh_cfg, :daemon_starter, &__MODULE__.start_ssh_daemon/2),
      key_cb: {KeyCallback, []},
      pwdfun: &Authenticator.verify_password/4,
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
      failfun: &Authenticator.log_auth_failure/3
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

  @doc """
  Starts OTP `:ssh.daemon/2` after rewriting `ExRatatui.SSH` channel handlers
  to `Freechat.SSH.Channel`.
  """
  @spec start_ssh_daemon(non_neg_integer(), keyword()) :: {:ok, term()} | {:error, term()}
  def start_ssh_daemon(port, opts) when is_integer(port) and is_list(opts) do
    :ssh.daemon(port, rewrite_channel_opts(opts))
  end

  @doc """
  Replaces `{ExRatatui.SSH, args}` with `{Freechat.SSH.Channel, args}` on both
  `:ssh_cli` and `:subsystems` daemon options while preserving all other options.
  """
  @spec rewrite_channel_opts(keyword()) :: keyword()
  def rewrite_channel_opts(opts) when is_list(opts) do
    opts
    |> maybe_update_keyword(:ssh_cli, &replace_channel_spec/1)
    |> maybe_update_keyword(:subsystems, &replace_subsystem_specs/1)
  end

  defp maybe_update_keyword(opts, key, fun) do
    if Keyword.has_key?(opts, key), do: Keyword.update!(opts, key, fun), else: opts
  end

  defp replace_subsystem_specs(subsystems) when is_list(subsystems) do
    Enum.map(subsystems, fn
      {name, spec} -> {name, replace_channel_spec(spec)}
      other -> other
    end)
  end

  defp replace_subsystem_specs(other), do: other

  defp replace_channel_spec({ExRatatui.SSH, args}), do: {Channel, args}
  defp replace_channel_spec(other), do: other
end
