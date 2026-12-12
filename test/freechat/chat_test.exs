defmodule Freechat.ChatTest do
  use Freechat.DataCase, async: false

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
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
