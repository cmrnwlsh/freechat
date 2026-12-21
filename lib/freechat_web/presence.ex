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
  @spec track_session(pid(), User.t() | map(), :web | :ssh) :: {:ok, binary()} | {:error, term()}
  def track_session(pid, %{id: user_id, username: _} = user, transport)
      when is_pid(pid) and transport in [:web, :ssh] do
    track(pid, @topic, user_id, session_meta(user, transport))
  end

  @doc """
  Updates an already-tracked session's live Presence metadata after a profile change.
  """
  @spec update_session(pid(), User.t() | map(), :web | :ssh) :: {:ok, binary()} | {:error, term()}
  def update_session(pid, %{id: user_id, username: _} = user, transport)
      when is_pid(pid) and transport in [:web, :ssh] do
    update(pid, @topic, user_id, fn existing ->
      meta = session_meta(user, transport)
      existing_profile_at = Map.get(existing, :profile_updated_at, 0)

      if meta.profile_updated_at > 0 and meta.profile_updated_at < existing_profile_at do
        existing
      else
        existing
        |> Map.merge(meta)
        |> Map.put(:online_at, Map.get(existing, :online_at, meta.online_at))
      end
    end)
  end

  @doc """
  Lists currently online users with aggregated transports (`[:ssh, :web]`) and cluster nodes.
  """
  @spec list_online_users() :: [map()]
  def list_online_users do
    @topic
    |> list()
    |> Enum.map(fn {user_id, %{metas: metas}} ->
      latest = latest_meta(metas)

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
        username: Map.get(latest, :username, "unknown"),
        display_name: Map.get(latest, :display_name),
        status: Map.get(latest, :status),
        transports: transports,
        nodes: nodes
      }
    end)
    |> Enum.sort_by(& &1.username)
  end

  defp session_meta(user, transport) do
    %{
      username: user.username,
      display_name: Map.get(user, :display_name),
      status: Map.get(user, :status),
      transport: transport,
      node: Atom.to_string(node()),
      online_at: System.system_time(:second),
      profile_updated_at: profile_updated_at_us(user),
      updated_at: System.system_time(:microsecond),
      updated_seq: System.unique_integer([:monotonic, :positive])
    }
  end

  defp profile_updated_at_us(%{updated_at: %DateTime{} = dt}),
    do: DateTime.to_unix(dt, :microsecond)

  defp profile_updated_at_us(_user), do: 0

  defp latest_meta([]), do: %{}

  defp latest_meta(metas) do
    Enum.max_by(metas, fn meta ->
      {
        Map.get(meta, :profile_updated_at, 0),
        Map.get(meta, :updated_at, Map.get(meta, :online_at, 0)),
        Map.get(meta, :updated_seq, 0)
      }
    end)
  end
end
