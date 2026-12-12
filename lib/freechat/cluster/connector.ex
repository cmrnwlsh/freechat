defmodule Freechat.Cluster.Connector do
  @moduledoc """
  Periodically ensures Distributed Erlang connections to static peer nodes
  configured via `CLUSTER_NODES`.
  """

  use GenServer

  require Logger

  @default_interval_ms 5_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Triggers an immediate connection attempt to configured peer nodes.
  """
  @spec connect_now(GenServer.server()) :: [atom()]
  def connect_now(server \\ __MODULE__) do
    GenServer.call(server, :connect_now)
  end

  @impl true
  def init(opts) do
    cfg = Application.get_env(:freechat, __MODULE__, [])
    nodes = Keyword.get(opts, :nodes, Keyword.get(cfg, :nodes, []))

    interval_ms =
      Keyword.get(opts, :interval_ms, Keyword.get(cfg, :interval_ms, @default_interval_ms))

    state = %{
      nodes: normalize_nodes(nodes),
      interval_ms: interval_ms
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    _ = connect_peers(state.nodes)
    schedule_next(state.interval_ms)
    {:noreply, state}
  end

  @impl true
  def handle_call(:connect_now, _from, state) do
    connected = connect_peers(state.nodes)
    {:reply, connected, state}
  end

  @impl true
  def handle_info(:connect_peers, state) do
    _ = connect_peers(state.nodes)
    schedule_next(state.interval_ms)
    {:noreply, state}
  end

  defp schedule_next(interval_ms) when is_integer(interval_ms) and interval_ms > 0 do
    Process.send_after(self(), :connect_peers, interval_ms)
  end

  defp schedule_next(_interval_ms), do: :ok

  defp connect_peers([]), do: []

  defp connect_peers(nodes) do
    if Node.alive?() do
      existing = MapSet.new([node() | Node.list()])

      Enum.reduce(nodes, [], fn target, acc ->
        if MapSet.member?(existing, target) do
          acc
        else
          attempt_connect(target, acc)
        end
      end)
    else
      []
    end
  end

  defp attempt_connect(target, acc) do
    if Node.connect(target) do
      Logger.debug("Connected to Freechat cluster peer #{inspect(target)}")
      [target | acc]
    else
      acc
    end
  end

  defp normalize_nodes(nodes) when is_list(nodes) do
    nodes
    |> Enum.filter(&is_atom/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp normalize_nodes(_), do: []
end
