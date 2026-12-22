defmodule FreechatWeb.ProfileSyncTest do
  use ExUnit.Case, async: true

  alias Freechat.Accounts.User
  alias FreechatWeb.ProfileSync

  describe "stale_user_update?/2" do
    test "compares updated_at timestamps accurately and ignores missing timestamps" do
      t1 = ~U[2026-01-01 00:00:00Z]
      t2 = ~U[2026-01-01 00:01:00Z]

      u1 = %User{id: "u1", updated_at: t1}
      u2 = %User{id: "u1", updated_at: t2}
      u_nil = %User{id: "u1", updated_at: nil}

      assert ProfileSync.stale_user_update?(u1, u2)
      refute ProfileSync.stale_user_update?(u2, u1)
      refute ProfileSync.stale_user_update?(u1, u1)
      refute ProfileSync.stale_user_update?(u_nil, u1)
      refute ProfileSync.stale_user_update?(u1, u_nil)
      refute ProfileSync.stale_user_update?(nil, u1)
    end
  end

  describe "prune_versions/3" do
    test "returns map unchanged when size is within max_entries" do
      versions = %{"u1" => ~U[2026-01-01 00:00:00Z], "u2" => ~U[2026-01-01 00:01:00Z]}
      assert ProfileSync.prune_versions(versions, MapSet.new(["u1"]), 5) == versions
    end

    test "keeps all pinned IDs even if older and evicts oldest unpinned entries" do
      base = ~U[2026-01-01 00:00:00Z]

      versions = %{
        "pinned_old" => DateTime.add(base, 0, :second),
        "old_1" => DateTime.add(base, 10, :second),
        "old_2" => DateTime.add(base, 20, :second),
        "recent_1" => DateTime.add(base, 30, :second),
        "recent_2" => DateTime.add(base, 40, :second)
      }

      pruned = ProfileSync.prune_versions(versions, MapSet.new(["pinned_old"]), 3)

      assert map_size(pruned) == 3
      assert Map.has_key?(pruned, "pinned_old")
      assert Map.has_key?(pruned, "recent_1")
      assert Map.has_key?(pruned, "recent_2")
      refute Map.has_key?(pruned, "old_1")
      refute Map.has_key?(pruned, "old_2")
    end

    test "retains all pinned IDs even when pinned count exceeds max_entries" do
      base = ~U[2026-01-01 00:00:00Z]

      versions = %{
        "p1" => DateTime.add(base, 1, :second),
        "p2" => DateTime.add(base, 2, :second),
        "p3" => DateTime.add(base, 3, :second),
        "u1" => DateTime.add(base, 100, :second)
      }

      pruned = ProfileSync.prune_versions(versions, MapSet.new(["p1", "p2", "p3"]), 2)

      assert Map.keys(pruned) |> Enum.sort() == ["p1", "p2", "p3"]
    end
  end
end
