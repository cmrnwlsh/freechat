defmodule Freechat.TUI.ChatAppProfileSyncTest do
  use ExUnit.Case, async: true

  alias Freechat.Accounts.{Scope, User}
  alias Freechat.Chat.Message
  alias Freechat.TUI.ChatApp.ProfileSync

  defp snap(dt, display_name \\ nil) do
    %{updated_at: dt, display_name: display_name, status: nil, ssh_bell_mode: :mentions}
  end

  defp base_state(overrides) do
    t1 = ~U[2026-01-01 00:00:00Z]

    self_user = %User{
      id: "self",
      username: "alice",
      display_name: "Alice",
      hashed_password: "secret-hash",
      ssh_password_enabled: false,
      ssh_bell_mode: :all,
      updated_at: t1
    }

    Map.merge(
      %{
        user: self_user,
        scope: Scope.for_user(self_user),
        rooms: [],
        active_room_id: nil,
        room_members: [],
        online_users: [],
        messages: [],
        reply_to: nil,
        bell_mode: :all,
        activity_bell_ts: %{},
        selected_room_idx: 0,
        last_osc_title: nil,
        osc_title_fn: fn _ -> :ok end,
        user_profile_versions: %{"self" => snap(t1, "Alice")}
      },
      overrides
    )
  end

  describe "prune_versions/3" do
    test "returns map unchanged when within max_entries" do
      base = ~U[2026-01-01 00:00:00Z]
      versions = %{"u1" => snap(base), "u2" => snap(DateTime.add(base, 10, :second))}
      assert ProfileSync.prune_versions(versions, MapSet.new(["u1"]), 5) == versions
    end

    test "retains all pinned IDs even when older and evicts oldest unpinned entries" do
      base = ~U[2026-01-01 00:00:00Z]

      versions = %{
        "pinned_old" => snap(base),
        "old_1" => snap(DateTime.add(base, 10, :second)),
        "old_2" => snap(DateTime.add(base, 20, :second)),
        "recent_1" => snap(DateTime.add(base, 30, :second)),
        "recent_2" => snap(DateTime.add(base, 40, :second))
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
        "p1" => snap(DateTime.add(base, 1, :second)),
        "p2" => snap(DateTime.add(base, 2, :second)),
        "p3" => snap(DateTime.add(base, 3, :second)),
        "u1" => snap(DateTime.add(base, 100, :second))
      }

      pruned = ProfileSync.prune_versions(versions, MapSet.new(["p1", "p2", "p3"]), 2)
      assert Enum.sort(Map.keys(pruned)) == ["p1", "p2", "p3"]
    end
  end

  describe "pinned_user_ids/1" do
    test "pins self, DM peers, room members, online users, message/reply authors, and reply_to" do
      state =
        base_state(%{
          rooms: [%{id: "dm1", peer_user: %User{id: "dm_peer"}}],
          room_members: [%{user: %User{id: "member_1"}}],
          online_users: [%{user_id: "online_1"}],
          messages: [
            %Message{
              user: %User{id: "author_1"},
              reply_to: %Message{user: %User{id: "parent_author_1"}}
            }
          ],
          reply_to: %{author_id: "composer_reply_1"}
        })

      pinned = ProfileSync.pinned_user_ids(state)

      for expected <- [
            "self",
            "dm_peer",
            "member_1",
            "online_1",
            "author_1",
            "parent_author_1",
            "composer_reply_1"
          ] do
        assert MapSet.member?(pinned, expected)
      end
    end
  end

  describe "preserve_own_private_fields/2" do
    test "preserves private fields on scrubbed public payload for matching user only" do
      current = %User{
        id: "u1",
        display_name: "Alice",
        hashed_password: "hash",
        ssh_password_enabled: false,
        ssh_bell_mode: :all
      }

      scrubbed = %User{
        id: "u1",
        display_name: "Alice New",
        hashed_password: nil,
        ssh_password_enabled: true,
        ssh_bell_mode: :off
      }

      preserved = ProfileSync.preserve_own_private_fields(scrubbed, current)
      assert preserved.display_name == "Alice New"
      assert preserved.hashed_password == "hash"
      assert preserved.ssh_password_enabled == false
      assert preserved.ssh_bell_mode == :all

      full = %{scrubbed | hashed_password: "new-hash", ssh_bell_mode: :mentions}
      assert ProfileSync.preserve_own_private_fields(full, current) == full

      other = %{scrubbed | id: "u2"}
      assert ProfileSync.preserve_own_private_fields(other, current) == other
    end
  end

  describe "bounding on seed_rooms/2 and record_applied/2" do
    test "prunes unpinned entries while keeping pinned self entry" do
      t0 = ~U[2026-01-01 00:00:00Z]
      t1 = DateTime.add(t0, 10, :second)
      t2 = DateTime.add(t0, 20, :second)
      t3 = DateTime.add(t0, 30, :second)

      state =
        base_state(%{
          user_profile_versions: %{
            "self" => snap(t0, "Alice"),
            "old_unpinned" => snap(t0, "Old")
          }
        })

      rooms = [
        %{id: "dm1", peer_user: %User{id: "u_mid", updated_at: t1}},
        %{id: "dm2", peer_user: %User{id: "u_new", updated_at: t2}}
      ]

      seeded = ProfileSync.seed_rooms(state, rooms, 2)
      assert Map.has_key?(seeded.user_profile_versions, "self")
      assert Map.has_key?(seeded.user_profile_versions, "u_new")
      refute Map.has_key?(seeded.user_profile_versions, "old_unpinned")

      applied = ProfileSync.record_applied(seeded, %User{id: "u_latest", updated_at: t3}, 2)
      assert map_size(applied.user_profile_versions) == 2
      assert Map.has_key?(applied.user_profile_versions, "self")
      assert Map.has_key?(applied.user_profile_versions, "u_latest")
    end
  end

  describe "apply_update/2" do
    test "deduplicates identical echoes and rejects stale updates" do
      t1 = ~U[2026-01-01 00:00:00Z]
      t2 = ~U[2026-01-01 00:01:00Z]
      t0 = ~U[2025-12-31 23:59:00Z]

      peer_v1 = %User{id: "bob", username: "bob", display_name: "Bob V1", updated_at: t1}
      peer_v2 = %User{id: "bob", username: "bob", display_name: "Bob V2", updated_at: t2}
      peer_stale = %User{id: "bob", username: "bob", display_name: "Bob Stale", updated_at: t0}

      state =
        base_state(%{
          messages: [%Message{id: "m1", user_id: "bob", user: peer_v1}],
          user_profile_versions: %{
            "self" => snap(t1, "Alice"),
            "bob" => snap(t1, "Bob V1")
          }
        })

      after_v2 = ProfileSync.apply_update(state, peer_v2)
      assert hd(after_v2.messages).user.display_name == "Bob V2"

      assert ProfileSync.apply_update(after_v2, peer_v2) == after_v2

      after_stale = ProfileSync.apply_update(after_v2, peer_stale)
      assert hd(after_stale.messages).user.display_name == "Bob V2"
    end
  end
end
