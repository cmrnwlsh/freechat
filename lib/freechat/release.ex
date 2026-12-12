defmodule Freechat.Release do
  @moduledoc """
  Release tasks for running database migrations without Mix.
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

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    Application.load(@app)
  end
end
