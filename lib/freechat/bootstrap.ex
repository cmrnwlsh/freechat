defmodule Freechat.Bootstrap do
  @moduledoc """
  Synchronously prepares a writable local SQLite database during application boot.

  Runs pending migrations (when running as a release, or when `auto_migrate: true`)
  and ensures the default rooms exist. It is placed in the supervision tree after
  `Freechat.Repo` and before the SSH daemon and HTTP endpoint, so no traffic is
  accepted until the database is ready.
  """

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      type: :worker
    }
  end

  @doc """
  Runs the bootstrap synchronously and returns `:ignore` so no process is kept alive.
  """
  @spec start_link(keyword()) :: :ignore
  def start_link(opts \\ []) do
    :ok = run(opts)
    :ignore
  end

  @doc """
  Migrates (when enabled) and ensures default rooms exist.
  """
  @spec run(keyword()) :: :ok
  def run(opts \\ []) do
    auto_migrate? = Keyword.get(opts, :auto_migrate, not is_nil(System.get_env("RELEASE_NAME")))

    if auto_migrate? do
      _ = Freechat.Release.migrate()
    end

    _ = Freechat.Chat.ensure_default_rooms!()
    :ok
  end
end
