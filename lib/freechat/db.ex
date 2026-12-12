# credo:disable-for-this-file Credo.Check.Refactor.Apply
defmodule Freechat.DB do
  @moduledoc """
  Routes database reads and writes according to cluster mode (`:single`, `:rpc`, `:litefs`).

  Always uses explicit `{module, function, args}` calls for `:erpc` cluster safety
  and never serializes closures across BEAM nodes.
  """

  @type cluster_mode :: :single | :rpc | :litefs
  @type db_role :: :primary | :worker

  @doc """
  Returns the configured cluster mode (`:single`, `:rpc`, or `:litefs`).
  """
  @spec mode() :: cluster_mode()
  def mode do
    config() |> Keyword.get(:mode, :single)
  end

  @doc """
  Returns the configured database role (`:primary` or `:worker`).
  """
  @spec db_role() :: db_role()
  def db_role do
    config() |> Keyword.get(:role, :primary)
  end

  @doc """
  Returns the configured primary BEAM node atom when running in `:rpc` mode.
  """
  @spec primary_node() :: atom() | nil
  def primary_node do
    config() |> Keyword.get(:primary_node)
  end

  @doc """
  Returns the directory containing LiteFS SQLite state and `.primary` lease file.
  """
  @spec litefs_dir() :: String.t()
  def litefs_dir do
    config() |> Keyword.get(:litefs_dir, "/litefs")
  end

  @doc """
  Returns the `:erpc.call/5` timeout in milliseconds.
  """
  @spec rpc_timeout() :: pos_integer()
  def rpc_timeout do
    config() |> Keyword.get(:rpc_timeout, 10_000)
  end

  @doc """
  Returns `true` if this BEAM node should supervise a local `Freechat.Repo`.
  """
  @spec local_repo?() :: boolean()
  def local_repo? do
    case {mode(), db_role()} do
      {:single, _} -> true
      {:litefs, _} -> true
      {:rpc, :primary} -> true
      {:rpc, :worker} -> false
    end
  end

  @doc """
  Returns `true` if this BEAM node currently owns writable SQLite access.
  """
  @spec writable_local_repo?() :: boolean()
  def writable_local_repo? do
    case {mode(), db_role()} do
      {:single, _} -> true
      {:rpc, :primary} -> true
      {:rpc, :worker} -> false
      {:litefs, _} -> litefs_primary_node() == node()
    end
  end

  @doc """
  Executes a read query `{mod, fun, args}` locally or on the primary node depending on mode.
  """
  @spec read(module(), atom(), list()) :: term()
  def read(mod, fun, args \\ []) when is_atom(mod) and is_atom(fun) and is_list(args) do
    case mode() do
      :single -> apply(mod, fun, args)
      :litefs -> apply(mod, fun, args)
      :rpc -> rpc_or_local(primary_node(), mod, fun, args)
    end
  end

  @doc """
  Executes a write query `{mod, fun, args}` on the authoritative primary node.
  """
  @spec write(module(), atom(), list()) :: term()
  def write(mod, fun, args \\ []) when is_atom(mod) and is_atom(fun) and is_list(args) do
    case mode() do
      :single -> apply(mod, fun, args)
      :rpc -> rpc_or_local(primary_node(), mod, fun, args)
      :litefs -> rpc_or_local(litefs_primary_node(), mod, fun, args)
    end
  end

  @doc """
  Resolves the active primary BEAM node in `:litefs` mode by inspecting `<litefs_dir>/.primary`.
  """
  @spec litefs_primary_node() :: atom()
  def litefs_primary_node do
    primary_file = Path.join(litefs_dir(), ".primary")

    case File.read(primary_file) do
      {:ok, raw} ->
        trimmed = String.trim(raw)

        if trimmed == "" do
          node()
        else
          match_cluster_node(trimmed) || primary_node() || node()
        end

      {:error, _reason} ->
        node()
    end
  end

  defp rpc_or_local(nil, mod, fun, args) do
    if local_repo?() do
      apply(mod, fun, args)
    else
      {:error, :primary_node_unconfigured}
    end
  end

  defp rpc_or_local(target, mod, fun, args) when target == node() do
    if local_repo?() do
      apply(mod, fun, args)
    else
      {:error, :no_local_repo}
    end
  end

  defp rpc_or_local(target, mod, fun, args) when is_atom(target) do
    rpc_fn = Keyword.get(config(), :rpc_fn, &:erpc.call/5)
    rpc_fn.(target, mod, fun, args, rpc_timeout())
  end

  defp match_cluster_node(target_name) do
    [node() | Node.list()]
    |> Enum.find(fn candidate ->
      candidate_str = Atom.to_string(candidate)
      [short_name | rest] = String.split(candidate_str, "@", parts: 2)
      host_name = List.first(rest)

      candidate_str == target_name or short_name == target_name or host_name == target_name
    end)
  end

  defp config do
    Application.get_env(:freechat, __MODULE__, [])
  end
end
