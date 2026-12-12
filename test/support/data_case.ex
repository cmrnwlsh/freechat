defmodule Freechat.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring access to the application's data layer.

  SQLite allows a single writer at a time, so data tests default to `async: false`
  and run inside `Ecto.Adapters.SQL.Sandbox`.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      alias Freechat.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Freechat.DataCase
    end
  end

  setup tags do
    Freechat.DataCase.setup_sandbox(tags)
    :ok
  end

  @doc """
  Sets up the SQLite sandbox based on the test tags.
  """
  def setup_sandbox(tags) do
    Freechat.RateLimiter.reset!()
    pid = Sandbox.start_owner!(Freechat.Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)
  end

  @doc """
  A helper that transforms changeset errors into a map of messages.
  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
