defmodule Freechat.Release do
  @moduledoc """
  Release tasks for running database migrations and online SQLite backups without Mix.
  """

  @app :freechat

  @spec migrate() :: [any()]
  def migrate do
    load_app()

    if Freechat.DB.writable_local_repo?() do
      for repo <- repos() do
        {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
      end
    else
      []
    end
  end

  @spec rollback(module(), integer()) :: {:ok, any(), any()}
  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Creates a consistent, online SQLite snapshot at `destination_path` using `VACUUM INTO`.
  """
  @spec backup(Path.t(), module()) :: {:ok, Path.t()} | {:error, term()}
  def backup(destination_path, repo \\ Freechat.Repo) when is_binary(destination_path) do
    load_app()
    expanded = Path.expand(destination_path)

    cond do
      not Freechat.DB.writable_local_repo?() ->
        {:error, :not_writable_repo}

      File.exists?(expanded) ->
        {:error, :destination_exists}

      true ->
        File.mkdir_p!(Path.dirname(expanded))

        case Ecto.Migrator.with_repo(repo, fn started_repo ->
               Ecto.Adapters.SQL.query(started_repo, "VACUUM INTO ?1", [expanded])
             end) do
          {:ok, {:ok, _result}, _apps} -> {:ok, expanded}
          {:ok, {:error, reason}, _apps} -> {:error, reason}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    Application.load(@app)
  end
end
