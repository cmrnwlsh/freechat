defmodule Freechat.Application do
  @moduledoc """
  OTP supervision tree for Freechat, dynamically adapting to `:single`, `:rpc`,
  and `:litefs` cluster modes.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children =
      [
        FreechatWeb.Telemetry
      ] ++
        repo_children() ++
        [
          {DNSCluster, query: Application.get_env(:freechat, :dns_cluster_query) || :ignore},
          Freechat.Cluster.Connector,
          {Phoenix.PubSub, name: Freechat.PubSub},
          FreechatWeb.Presence,
          Freechat.RateLimiter
        ] ++
        bootstrap_children() ++
        [
          Freechat.SSH.Supervisor,
          FreechatWeb.Endpoint
        ]

    opts = [strategy: :one_for_one, name: Freechat.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @impl true
  def config_change(changed, _new, removed) do
    FreechatWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp repo_children do
    if Freechat.DB.local_repo?() do
      [Freechat.Repo]
    else
      []
    end
  end

  defp bootstrap_children do
    bootstrap? = Application.get_env(:freechat, :bootstrap_default_rooms, true)

    if bootstrap? and Freechat.DB.writable_local_repo?() do
      [{Task, &bootstrap_node/0}]
    else
      []
    end
  end

  defp bootstrap_node do
    if System.get_env("RELEASE_NAME") do
      _ = Freechat.Release.migrate()
    end

    Freechat.Chat.ensure_default_rooms!()
  end
end
