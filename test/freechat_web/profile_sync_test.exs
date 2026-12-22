defmodule FreechatWeb.ProfileSyncTest do
  use ExUnit.Case, async: true

  alias Freechat.Accounts.User
  alias Freechat.Chat.Message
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

  describe "pinned_user_ids/1" do
    test "pins online_users IDs so online users are never evicted during pruning" do
      base = ~U[2026-01-01 00:00:00Z]

      assigns = %{
        current_user: %User{id: "self"},
        rooms: [],
        room_members: [],
        online_users: [%{user_id: "online_old"}],
        replying_to: nil,
        editing_message: nil
      }

      pinned = ProfileSync.pinned_user_ids(assigns)
      assert MapSet.member?(pinned, "self")
      assert MapSet.member?(pinned, "online_old")

      versions = %{
        "online_old" => DateTime.add(base, 0, :second),
        "recent_1" => DateTime.add(base, 10, :second),
        "recent_2" => DateTime.add(base, 20, :second)
      }

      pruned = ProfileSync.prune_versions(versions, pinned, 2)
      assert Map.has_key?(pruned, "online_old")
      assert Map.has_key?(pruned, "recent_2")
      refute Map.has_key?(pruned, "recent_1")
    end
  end

  describe "patch_message_user/2" do
    test "patches both message.user and message.reply_to.user while ignoring stale timestamps" do
      t1 = ~U[2026-01-01 00:00:00Z]
      t2 = ~U[2026-01-01 00:01:00Z]
      t0 = ~U[2025-12-31 23:59:00Z]

      author_v1 = %User{id: "u1", display_name: "Old", updated_at: t1}
      author_v2 = %User{id: "u1", display_name: "New", updated_at: t2}
      author_stale = %User{id: "u1", display_name: "Stale", updated_at: t0}

      message = %Message{
        user: author_v1,
        reply_to: %Message{user: author_v1}
      }

      patched = ProfileSync.patch_message_user(message, author_v2)
      assert patched.user.display_name == "New"
      assert patched.reply_to.user.display_name == "New"

      unchanged = ProfileSync.patch_message_user(patched, author_stale)
      assert unchanged.user.display_name == "New"
      assert unchanged.reply_to.user.display_name == "New"
    end
  end

  describe "preserve_own_private_fields/2" do
    test "preserves private fields from scrubbed public payloads and allows full updates" do
      current = %User{
        id: "u1",
        display_name: "Alice",
        hashed_password: "secret-bcrypt-hash",
        ssh_password_enabled: false,
        ssh_bell_mode: :mentions
      }

      scrubbed = %User{
        id: "u1",
        display_name: "Alice Updated",
        hashed_password: nil,
        ssh_password_enabled: true,
        ssh_bell_mode: :off
      }

      preserved = ProfileSync.preserve_own_private_fields(scrubbed, current)
      assert preserved.display_name == "Alice Updated"
      assert preserved.hashed_password == "secret-bcrypt-hash"
      assert preserved.ssh_password_enabled == false
      assert preserved.ssh_bell_mode == :mentions

      full_update = %{scrubbed | hashed_password: "new-bcrypt-hash", ssh_bell_mode: :all}
      assert ProfileSync.preserve_own_private_fields(full_update, current) == full_update
    end
  end
end
