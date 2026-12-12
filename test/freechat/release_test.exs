defmodule Freechat.ReleaseTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Exqlite.Sqlite3
  alias Freechat.Chat
  alias Freechat.Release

  test "backup/2 writes a valid online SQLite snapshot via VACUUM INTO and avoids overwriting" do
    dest =
      Path.join(
        System.tmp_dir!(),
        "freechat_release_backup_#{System.unique_integer([:positive])}.db"
      )

    on_exit(fn -> File.rm_rf!(dest) end)

    Sandbox.unboxed_run(Freechat.Repo, fn ->
      Chat.ensure_default_rooms!()
      assert {:ok, ^dest} = Release.backup(dest)
      assert {:error, :destination_exists} = Release.backup(dest)
    end)

    assert File.exists?(dest)

    {:ok, db} = Sqlite3.open(dest)

    try do
      {:ok, stmt} = Sqlite3.prepare(db, "SELECT name FROM rooms ORDER BY name")
      {:ok, rows} = Sqlite3.fetch_all(db, stmt)
      :ok = Sqlite3.release(db, stmt)

      room_names = List.flatten(rows)
      assert "general" in room_names
      assert "random" in room_names
    after
      :ok = Sqlite3.close(db)
    end
  end

  test "Bootstrap.start_link/1 synchronously ensures default rooms and returns :ignore" do
    Sandbox.unboxed_run(Freechat.Repo, fn ->
      assert :ignore = Freechat.Bootstrap.start_link(auto_migrate: true)

      rooms = Freechat.Repo.all(Freechat.Chat.Room)
      names = Enum.map(rooms, & &1.name)
      assert "general" in names
      assert "random" in names
    end)
  end

  test "backup/2 returns :not_writable_repo when DB role is non-writable worker" do
    prev = Application.get_env(:freechat, Freechat.DB, [])
    Application.put_env(:freechat, Freechat.DB, mode: :rpc, role: :worker, primary_node: node())
    on_exit(fn -> Application.put_env(:freechat, Freechat.DB, prev) end)

    dest = Path.join(System.tmp_dir!(), "unused_worker_backup.db")
    assert {:error, :not_writable_repo} = Release.backup(dest)
    refute File.exists?(dest)
  end
end
