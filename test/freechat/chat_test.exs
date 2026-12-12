defmodule Freechat.ChatTest do
  use Freechat.DataCase, async: false

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.Chat.Mentions
  alias FreechatWeb.Presence

  defp create_user!(username) do
    {:ok, user} =
      Accounts.register_user(%{
        username: username,
        display_name: String.capitalize(username),
        password: "supersecretpassword"
      })

    user
  end

  describe "default rooms, channels, and permissions" do
    test "creates default rooms, public/private channels, discoverable rooms, and invites" do
      [general, random] = Chat.ensure_default_rooms!()
      assert general.name == "general"
      assert random.name == "random"

      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      alice_rooms = Chat.list_sidebar_rooms(alice_scope)
      assert Enum.map(alice_rooms, & &1.label) == ["#general", "#random"]

      # Create public channel
      Chat.subscribe_user(bob_scope)

      assert {:ok, elixir_room} =
               Chat.create_channel(alice_scope, %{
                 name: "#Elixir-Dev",
                 topic: "BEAM talk",
                 kind: :public
               })

      assert elixir_room.name == "elixir-dev"
      assert_received {:public_room_created, ^elixir_room}

      assert Enum.any?(Chat.list_discoverable_public_rooms(bob_scope), &(&1.id == elixir_room.id))
      assert {:error, :unauthorized} = Chat.list_messages(bob_scope, elixir_room.id)

      assert {:ok, _} = Chat.join_public_room(bob_scope, "elixir-dev")
      refute Enum.any?(Chat.list_discoverable_public_rooms(bob_scope), &(&1.id == elixir_room.id))

      # Private channel requires invite
      assert {:ok, secret_room} =
               Chat.create_channel(alice_scope, %{
                 name: "secret",
                 kind: :private
               })

      refute Enum.any?(Chat.list_discoverable_public_rooms(bob_scope), &(&1.id == secret_room.id))
      assert {:error, :private_room} = Chat.join_public_room(bob_scope, "secret")
      assert {:error, :unauthorized} = Chat.list_messages(bob_scope, secret_room.id)

      assert {:ok, ^secret_room, ^bob} = Chat.invite_to_room(alice_scope, secret_room.id, "@bob")
      assert_received {:room_added, ^secret_room}
      assert {:ok, []} = Chat.list_messages(bob_scope, secret_room.id)
    end
  end

  describe "1:1 DMs, messages, unread tracking, and topics" do
    test "idempotent DMs, message origin tags, unread status, and PubSub broadcasts" do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      assert {:error, :cannot_dm_self} = Chat.get_or_create_dm(alice_scope, "alice")
      assert {:error, :user_not_found} = Chat.get_or_create_dm(alice_scope, "nobody")

      assert {:ok, dm1} = Chat.get_or_create_dm(alice_scope, "bob")
      assert {:ok, dm2} = Chat.get_or_create_dm(bob_scope, "@alice")
      assert dm1.id == dm2.id

      assert Enum.find(Chat.list_sidebar_rooms(alice_scope), &(&1.id == dm1.id)).label == "@bob"
      assert Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == dm1.id)).label == "@alice"

      Chat.subscribe_user(bob_scope, dm1.id)

      assert {:ok, msg1} = Chat.send_message(alice_scope, dm1.id, "hello from ssh", :ssh)
      assert msg1.origin == :ssh
      assert_received {:new_message, ^msg1}
      assert_received {:room_activity, _, _}

      # Bob has unread message until marked read
      bob_dm_entry = Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == dm1.id))
      assert bob_dm_entry.unread?

      assert :ok = Chat.mark_room_read(bob_scope, dm1.id)
      bob_dm_entry_after = Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == dm1.id))
      refute bob_dm_entry_after.unread?

      assert {:ok, msg2} = Chat.send_message(bob_scope, dm1.id, "reply from web", :web)
      assert {:ok, [^msg1, ^msg2]} = Chat.list_messages(alice_scope, dm1.id)

      assert {:ok, updated_room} = Chat.update_room_topic(alice_scope, dm1.id, "Direct sync")
      assert updated_room.topic == "Direct sync"
      assert_received {:room_updated, ^updated_room}
    end
  end

  describe "FTS5 search, pagination, edits/deletes, mentions, typing, members, and leave" do
    test "indexes, updates, and removes messages in FTS5 respecting room membership" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, secret} = Chat.create_channel(alice_scope, %{name: "vault", kind: :private})
      {:ok, pub_msg} = Chat.send_message(alice_scope, general.id, "beam cluster deployment", :web)
      {:ok, priv_msg} = Chat.send_message(alice_scope, secret.id, "secret beam token", :ssh)

      # Bob sees public room match but never Alice's private channel match
      bob_hits = Chat.search_messages(bob_scope, "beam")
      assert Enum.map(bob_hits, & &1.message.id) == [pub_msg.id]

      # Punctuation/operator queries are safely sanitized
      assert Chat.search_messages(alice_scope, "NOT (OR) : *") == []
      assert length(Chat.search_messages(alice_scope, "beam")) == 2

      # Edit updates FTS5 index; delete removes from FTS5 index
      {:ok, edited} = Chat.edit_message(alice_scope, priv_msg.id, "rotated vault key")
      assert edited.edited_at != nil
      assert Chat.search_messages(alice_scope, "token") == []
      assert [%{message: %{id: priv_msg_id}}] = Chat.search_messages(alice_scope, "rotated")
      assert priv_msg_id == priv_msg.id

      {:ok, _} = Chat.delete_message(alice_scope, priv_msg.id)
      assert Chat.search_messages(alice_scope, "rotated") == []
    end

    test "supports cursor pagination, edit/delete permissions, mentions, typing, members, and leaving" do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      carol = create_user!("carol")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      carol_scope = Scope.for_user(carol)

      # Mentions extraction & unread mention count
      assert Mentions.extract_usernames("Hey @Bob and @alice, check @bob!") == ["bob", "alice"]
      assert Mentions.mentions_user?("ping @BOB", "bob")
      refute Mentions.mentions_user?("email user@bob.com", "bob")

      {:ok, _} = Chat.send_message(alice_scope, random.id, "hello @bob please check", :web)
      bob_random = Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == random.id))
      assert bob_random.mention_count == 1
      :ok = Chat.mark_room_read(bob_scope, random.id)

      assert Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == random.id)).mention_count ==
               0

      # Cursor pagination across 7 messages with page size 3
      sent =
        for i <- 1..7 do
          {:ok, msg} = Chat.send_message(alice_scope, general.id, "msg-#{i}", :web)
          msg
        end

      {:ok, page1} = Chat.list_messages_page(alice_scope, general.id, limit: 3)
      assert page1.has_more?
      assert Enum.map(page1.messages, & &1.body) == ["msg-5", "msg-6", "msg-7"]

      {:ok, page2} =
        Chat.list_messages_page(alice_scope, general.id,
          limit: 3,
          before_id: hd(page1.messages).id
        )

      assert page2.has_more?
      assert Enum.map(page2.messages, & &1.body) == ["msg-2", "msg-3", "msg-4"]

      {:ok, page3} =
        Chat.list_messages_page(alice_scope, general.id,
          limit: 3,
          before_id: hd(page2.messages).id
        )

      refute page3.has_more?
      assert Enum.map(page3.messages, & &1.body) == ["msg-1"]

      # Edit & delete permissions: non-author cannot edit; channel owner can delete another's message
      {:ok, team_room} = Chat.create_channel(alice_scope, %{name: "team", kind: :public})
      {:ok, _} = Chat.join_public_room(bob_scope, "team")
      {:ok, _} = Chat.join_public_room(carol_scope, "team")
      {:ok, bob_msg} = Chat.send_message(bob_scope, team_room.id, "bob message", :web)

      assert {:error, :forbidden} = Chat.edit_message(alice_scope, bob_msg.id, "tampered")
      assert {:error, :forbidden} = Chat.delete_message(carol_scope, bob_msg.id)
      assert {:ok, _} = Chat.delete_message(alice_scope, bob_msg.id)

      # Typing indicator broadcasts without DB writes
      Chat.subscribe_user(bob_scope, general.id)
      :ok = Chat.broadcast_typing(alice_scope, general.id)
      assert_received {:user_typing, %{room_id: _, username: "alice"}}

      # Members list & leaving channel promotes next owner
      assert {:error, :cannot_leave_general} = Chat.leave_room(alice_scope, general.id)
      {:ok, dm} = Chat.get_or_create_dm(alice_scope, "bob")
      assert {:error, :cannot_leave_dm} = Chat.leave_room(alice_scope, dm.id)

      {:ok, members} = Chat.list_room_members(alice_scope, team_room.id)

      assert Enum.map(members, &{&1.user.username, &1.role}) == [
               {"alice", :owner},
               {"bob", :member},
               {"carol", :member}
             ]

      assert :ok = Chat.leave_room(alice_scope, team_room.id)
      {:ok, after_leave} = Chat.list_room_members(bob_scope, team_room.id)
      assert Enum.any?(after_leave, &(&1.user.username == "bob" and &1.role == :owner))
      assert length(sent) == 7
    end
  end

  describe "Presence aggregation" do
    test "aggregates web and ssh transports per user" do
      alice = create_user!("alice")
      bob = create_user!("bob")

      pid1 = spawn(fn -> Process.sleep(200) end)
      pid2 = spawn(fn -> Process.sleep(200) end)
      pid3 = spawn(fn -> Process.sleep(200) end)

      {:ok, _} = Presence.track_session(pid1, alice, :web)
      {:ok, _} = Presence.track_session(pid2, alice, :ssh)
      {:ok, _} = Presence.track_session(pid3, bob, :ssh)

      online = Presence.list_online_users()
      assert Enum.map(online, & &1.username) == ["alice", "bob"]

      alice_entry = Enum.find(online, &(&1.username == "alice"))
      assert alice_entry.transports == [:ssh, :web]

      bob_entry = Enum.find(online, &(&1.username == "bob"))
      assert bob_entry.transports == [:ssh]
    end
  end
end
