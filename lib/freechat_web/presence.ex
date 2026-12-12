defmodule FreechatWeb.Presence do
  @moduledoc """
  Tracks online user sessions across both Phoenix LiveView (`:web`) and
  ExRatatui SSH (`:ssh`) transports across the BEAM cluster.
  """

  use Phoenix.Presence,
    otp_app: :freechat,
    pubsub_server: Freechat.PubSub

  alias Freechat.Accounts.User

  @topic "presence:global"

  @doc """
  Returns the global presence PubSub topic.
  """
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc """
  Tracks an active user session process for the given transport (`:web` or `:ssh`).
  """
  @spec track_session(pid(), User.t(), :web | :ssh) :: {:ok, binary()} | {:error, term()}
  def track_session(pid, %User{} = user, transport) when transport in [:web, :ssh] do
    track(pid, @topic, user.id, %{
      username: user.username,
      display_name: user.display_name,
      transport: transport,
      node: Atom.to_string(node()),
      online_at: System.system_time(:second)
    })
  end

  @doc """
  Lists currently online users with aggregated transports (`[:ssh, :web]`) and cluster nodes.
  """
  @spec list_online_users() :: [map()]
  def list_online_users do
    @topic
    |> list()
    |> Enum.map(fn {user_id, %{metas: metas}} ->
      first = List.first(metas) || %{}

      transports =
        metas
        |> Enum.map(& &1.transport)
        |> Enum.uniq()
        |> Enum.sort()

      nodes =
        metas
        |> Enum.map(& &1.node)
        |> Enum.uniq()
        |> Enum.sort()

      %{
        user_id: user_id,
        username: Map.get(first, :username, "unknown"),
        display_name: Map.get(first, :display_name),
        transports: transports,
        nodes: nodes
      }
    end)
    |> Enum.sort_by(& &1.username)
  end
end
