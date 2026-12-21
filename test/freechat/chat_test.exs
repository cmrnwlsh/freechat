defmodule Freechat.ChatTest do
  use Freechat.DataCase, async: false

  import Ecto.Query

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat

  alias Freechat.Chat.{
    AttachmentBlob,
    Emojis,
    Mentions,
    Message,
    MessageAttachment,
    MessageReaction,
    Room,
    RoomMembership
  }

  alias Freechat.{RateLimiter, Repo, UUID}
  alias FreechatWeb.Presence

  @png_3x2_b64 """
  iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP8zwAFTDAGAwATKQED8NgHhAAAAABJRU5ErkJggg==
  """

  @jpeg_sof0_3x2_b64 """
  /9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIs
  IxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAACAAMBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcI
  CQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcY
  GRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKj
  pKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/ACv/2Q==
  """

  @gif89a_9x4_b64 """
  R0lGODlhCQAEAIEAAP8AAAAAAAAAAAAAACH5BAEAAAAALAAAAAAJAAQAAAgMAAEIHEiwoMGDCAMCADs=
  """

  @webp_vp8_3x2_b64 """
  UklGRjYAAABXRUJQVlA4ICoAAADwAQCdASoDAAIAAUAmJaACdLoB+AAETAAA/ttR//G7IVD7ef++9AbwMAA=
  """

  @bmp_4x3_b64 """
  Qk1aAAAAAAAAADYAAAAoAAAABAAAAAMAAAABABgAAAAAACQAAADEDgAAxA4AAAAAAAAAAAAAAAD/AAD/AAD/AAD/
  AAD/AAD/AAD/AAD/AAD/AAD/AAD/AAD/
  """

  @notification_keys [
    :body_preview,
    :message_id,
    :reason,
    :room_id,
    :room_kind,
    :room_label,
    :sender_display_name,
    :sender_id,
    :sender_username
  ]

  defp create_user!(username) do
    {:ok, user} =
      Accounts.register_user(%{
        username: username,
        display_name: String.capitalize(username),
        password: "supersecretpassword"
      })

    user
  end

  defp decode_b64(encoded), do: Base.decode64!(encoded, ignore: :whitespace)
  defp valid_png, do: decode_b64(@png_3x2_b64)
  defp valid_jpeg, do: decode_b64(@jpeg_sof0_3x2_b64)
  defp valid_gif, do: decode_b64(@gif89a_9x4_b64)
  defp valid_webp, do: decode_b64(@webp_vp8_3x2_b64)
  defp valid_bmp, do: decode_b64(@bmp_4x3_b64)

  defp png_bomb do
    <<137, 80, 78, 71, 13, 10, 26, 10, 13::32-big, "IHDR", 4097::32-big, 1::32-big, 8, 2, 0, 0, 0,
      0::32>>
  end

  defp put_rate_limit(bucket, limit_tuple), do: put_rate_limits([{bucket, limit_tuple}])

  defp put_rate_limits(overrides) when is_list(overrides) do
    previous = Application.get_env(:freechat, :rate_limits)
    updated = Keyword.merge(previous || [], overrides)
    Application.put_env(:freechat, :rate_limits, updated)
    RateLimiter.reset!()

    on_exit(fn ->
      restore_app_env(:rate_limits, previous)
      RateLimiter.reset!()
    end)
  end

  defp put_max_image_bytes(max_bytes) do
    previous = Application.get_env(:freechat, :max_image_upload_bytes)
    Application.put_env(:freechat, :max_image_upload_bytes, max_bytes)

    on_exit(fn ->
      restore_app_env(:max_image_upload_bytes, previous)
    end)
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:freechat, key)
  defp restore_app_env(key, value), do: Application.put_env(:freechat, key, value)

  defp codepoint_count(str), do: str |> String.to_charlist() |> length()

  defp valid_attachment_attrs(overrides) do
    Map.merge(
      %{
        message_id: Ecto.UUID.generate(),
        room_id: Ecto.UUID.generate(),
        user_id: Ecto.UUID.generate(),
        filename: "photo.png",
        content_type: "image/png",
        byte_size: 73,
        width: 3,
        height: 2,
        sha256: String.duplicate("a", 64)
      },
      overrides
    )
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

  describe "schemas: MessageReaction, MessageAttachment, AttachmentBlob, and Message" do
    test "MessageReaction normalizes shortcodes, rejects invalid emojis, and enforces uniqueness" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      {:ok, msg} = Chat.send_message(Scope.for_user(alice), general.id, "react to me", :web)

      for {input, expected} <- [
            {"👍", "👍"},
            {"  🔥  ", "🔥"},
            {":thumbsup:", "👍"},
            {"HEART", "❤️"},
            {"<3", "❤️"},
            {"+1", "👍"}
          ] do
        cs =
          MessageReaction.changeset(%MessageReaction{}, %{
            message_id: msg.id,
            user_id: alice.id,
            emoji: input
          })

        assert cs.valid?
        assert Ecto.Changeset.get_change(cs, :emoji) == expected
      end

      invalid_emojis = [
        "",
        "   ",
        nil,
        123,
        ":unknown:",
        "hello",
        "👍\n",
        "\e[31m🔥",
        "👍\u{E0020}",
        "👍\uFE0F\uFE0F",
        <<0xFF, 0xFE>>
      ]

      for bad <- invalid_emojis do
        cs =
          MessageReaction.changeset(%MessageReaction{}, %{
            message_id: msg.id,
            user_id: alice.id,
            emoji: bad
          })

        refute cs.valid?
        assert Keyword.has_key?(cs.errors, :emoji)
      end

      assert {:ok, inserted} =
               %MessageReaction{}
               |> MessageReaction.changeset(%{
                 message_id: msg.id,
                 user_id: alice.id,
                 emoji: ":thumbsup:"
               })
               |> Repo.insert()

      assert inserted.emoji == "👍"
      assert %DateTime{} = inserted.inserted_at

      # Duplicate via Unicode form violates unique constraint cleanly
      assert {:error, dup_cs} =
               %MessageReaction{}
               |> MessageReaction.changeset(%{
                 message_id: msg.id,
                 user_id: alice.id,
                 emoji: "👍"
               })
               |> Repo.insert()

      assert Keyword.has_key?(dup_cs.errors, :message_id)

      # Same user + different emoji and different user + same emoji succeed
      assert {:ok, _} =
               %MessageReaction{}
               |> MessageReaction.changeset(%{
                 message_id: msg.id,
                 user_id: alice.id,
                 emoji: "🔥"
               })
               |> Repo.insert()

      assert {:ok, _} =
               %MessageReaction{}
               |> MessageReaction.changeset(%{
                 message_id: msg.id,
                 user_id: bob.id,
                 emoji: "👍"
               })
               |> Repo.insert()
    end

    test "MessageAttachment.sanitize_filename/2 strips traversal, controls, bidi, and caps codepoints" do
      assert MessageAttachment.sanitize_filename("photo.png", "image/png") == "photo.png"

      assert MessageAttachment.sanitize_filename("Screenshot 2026-12-14 12:30.png", "image/png") ==
               "Screenshot 2026-12-14 12:30.png"

      assert MessageAttachment.sanitize_filename("café_写真.webp", "image/webp") == "café_写真.webp"

      assert MessageAttachment.sanitize_filename("../../etc/passwd.png", "image/png") ==
               "passwd.png"

      assert MessageAttachment.sanitize_filename(
               "C:\\Users\\alice\\..\\vacation.jpg",
               "image/jpeg"
             ) == "vacation.jpg"

      assert MessageAttachment.sanitize_filename("cat\u202Egnp.exe", "image/png") == "catgnp.exe"

      assert MessageAttachment.sanitize_filename(
               "a\"b'c;d<e>f\r\n\0\e\u200B\uFEFF.png",
               "image/png"
             ) ==
               "abcdef.png"

      # Invalid UTF-8, non-binaries, dot-only, and extension-only inputs use MIME fallbacks
      for {mime, fallback} <- [
            {"image/png", "image.png"},
            {"image/jpeg", "image.jpg"},
            {"image/gif", "image.gif"},
            {"image/webp", "image.webp"},
            {nil, "image"}
          ] do
        assert MessageAttachment.sanitize_filename(<<0xFF, 0xFE>>, mime) == fallback
        assert MessageAttachment.sanitize_filename(<<"photo", 0xFF, ".png">>, mime) == fallback
        assert MessageAttachment.sanitize_filename(nil, mime) == fallback
        assert MessageAttachment.sanitize_filename(123, mime) == fallback
        assert MessageAttachment.sanitize_filename("", mime) == fallback
        assert MessageAttachment.sanitize_filename("   ", mime) == fallback
        assert MessageAttachment.sanitize_filename("/", mime) == fallback
        assert MessageAttachment.sanitize_filename("..", mime) == fallback
        assert MessageAttachment.sanitize_filename(".png", mime) == fallback
        assert MessageAttachment.sanitize_filename("dir/\n", mime) == fallback
      end

      # Codepoint-bounded truncation preserves extension & grapheme boundaries
      long_ascii = String.duplicate("a", 150) <> ".png"
      sanitized_ascii = MessageAttachment.sanitize_filename(long_ascii, "image/png")
      assert sanitized_ascii == String.duplicate("a", 116) <> ".png"
      assert codepoint_count(sanitized_ascii) == 120

      huge_ext = "a." <> String.duplicate("b", 150)
      sanitized_ext = MessageAttachment.sanitize_filename(huge_ext, "image/png")
      assert codepoint_count(sanitized_ext) == 120

      emoji_name = String.duplicate("👍🏽", 80) <> ".png"
      sanitized_emoji = MessageAttachment.sanitize_filename(emoji_name, "image/png")
      assert String.ends_with?(sanitized_emoji, ".png")
      assert codepoint_count(sanitized_emoji) <= 120

      zalgo = "a" <> String.duplicate("\u0301", 200) <> ".png"
      assert MessageAttachment.sanitize_filename(zalgo, "image/png") == "image.png"
    end

    test "MessageAttachment and AttachmentBlob changesets validate metadata and binary data" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      {:ok, msg} = Chat.send_message(Scope.for_user(alice), general.id, "attach host", :web)

      valid_cs =
        MessageAttachment.changeset(
          %MessageAttachment{},
          valid_attachment_attrs(%{
            message_id: msg.id,
            room_id: general.id,
            user_id: alice.id,
            filename: "../../bad\"\r\n.png"
          })
        )

      assert valid_cs.valid?
      assert Ecto.Changeset.get_change(valid_cs, :filename) == "bad.png"
      assert {:ok, attachment} = Repo.insert(valid_cs)
      assert %Ecto.Association.NotLoaded{} = attachment.blob

      # Invalid attachment fields
      refute MessageAttachment.changeset(
               %MessageAttachment{},
               valid_attachment_attrs(%{filename: 123})
             ).valid?

      for bad_mime <- ["image/svg+xml", "image/bmp", "text/html", ""] do
        refute MessageAttachment.changeset(
                 %MessageAttachment{},
                 valid_attachment_attrs(%{content_type: bad_mime})
               ).valid?
      end

      for bad_override <- [
            %{byte_size: 0},
            %{byte_size: -1},
            %{width: 0},
            %{height: -5},
            %{sha256: String.duplicate("a", 63)},
            %{sha256: String.duplicate("A", 64)},
            %{sha256: String.duplicate("g", 64)},
            %{sha256: String.duplicate("a", 64) <> "\n"},
            %{sha256: <<0xFF, 0xFE>>}
          ] do
        refute MessageAttachment.changeset(
                 %MessageAttachment{},
                 valid_attachment_attrs(bad_override)
               ).valid?
      end

      # AttachmentBlob accepts arbitrary non-UTF-8 bytes & whitespace, rejects empty/invalid
      raw = <<0x89, 0x50, 0x4E, 0x47, 0xFF, 0x00>>

      assert {:ok, blob} =
               %AttachmentBlob{}
               |> AttachmentBlob.changeset(%{attachment_id: attachment.id, data: raw})
               |> Repo.insert()

      assert blob.data == raw
      assert %DateTime{} = blob.inserted_at

      # Duplicate attachment_id hits unique_constraint cleanly
      assert {:error, dup_blob_cs} =
               %AttachmentBlob{}
               |> AttachmentBlob.changeset(%{attachment_id: attachment.id, data: <<32, 32>>})
               |> Repo.insert()

      assert Keyword.has_key?(dup_blob_cs.errors, :attachment_id)

      # Whitespace-only binary is preserved (not trimmed)
      ws_cs =
        AttachmentBlob.changeset(%AttachmentBlob{}, %{
          attachment_id: Ecto.UUID.generate(),
          data: <<32, 32>>
        })

      assert ws_cs.valid?
      assert Ecto.Changeset.get_change(ws_cs, :data) == <<32, 32>>

      for bad_blob <- [
            %{attachment_id: nil, data: raw},
            %{attachment_id: "bad-uuid", data: raw},
            %{attachment_id: Ecto.UUID.generate(), data: nil},
            %{attachment_id: Ecto.UUID.generate(), data: <<>>},
            %{attachment_id: Ecto.UUID.generate(), data: 123},
            %{attachment_id: Ecto.UUID.generate(), data: <<1::1>>}
          ] do
        refute AttachmentBlob.changeset(%AttachmentBlob{}, bad_blob).valid?
      end
    end

    test "Message changeset/3 and edit_changeset/3 enforce body rules, UTF-8, and captionless attachments" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      base = %{room_id: general.id, user_id: alice.id, origin: :web}

      # Preserves internal newlines, trims outer whitespace, casts reply_to_id "" -> nil
      cs =
        Message.changeset(
          %Message{},
          Map.merge(base, %{
            body: "  line1\nline2  ",
            reply_to_id: "",
            reply_to_deleted: true,
            edited_at: DateTime.utc_now()
          })
        )

      assert cs.valid?
      assert Ecto.Changeset.get_change(cs, :body) == "line1\nline2"
      assert Ecto.Changeset.get_field(cs, :reply_to_id) == nil
      assert Ecto.Changeset.get_field(cs, :reply_to_deleted) == false
      assert Ecto.Changeset.get_field(cs, :edited_at) == nil

      # Text-only rejects blank, nil, >4000, non-string, invalid UTF-8, and non-boolean bypass
      for bad_body <- ["", "   \n\t", nil, String.duplicate("x", 4001), 123, <<"hi", 0xFF>>] do
        refute Message.changeset(%Message{}, Map.put(base, :body, bad_body)).valid?
      end

      refute Message.changeset(%Message{}, Map.put(base, :body, ""), has_attachments?: :bad).valid?

      refute Message.changeset(%Message{}, Map.merge(base, %{body: "ok", reply_to_id: "bad"})).valid?

      # Attachment-enabled normalizes "", whitespace, nil, omitted to "" (never nil) and persists with FTS5
      for attrs <- [
            Map.put(base, :body, ""),
            Map.put(base, :body, "  \n\t "),
            Map.put(base, :body, nil),
            base
          ] do
        att_cs = Message.changeset(%Message{}, attrs, has_attachments?: true)
        assert att_cs.valid?
        assert Ecto.Changeset.get_field(att_cs, :body) == ""
        assert {:ok, inserted} = Repo.insert(att_cs)
        assert inserted.body == ""
      end

      refute Message.changeset(%Message{}, Map.put(base, :body, <<"bad", 0xFF>>),
               has_attachments?: true
             ).valid?

      # edit_changeset/3 respects explicit has_attachments? and preloaded attachments fallback
      {:ok, msg} =
        %Message{}
        |> Message.changeset(Map.put(base, :body, "initial caption"), has_attachments?: true)
        |> Repo.insert()

      refute Message.edit_changeset(msg, %{body: ""}).valid?
      refute Message.edit_changeset(msg, %{body: "   "}).valid?
      refute Message.edit_changeset(msg, %{body: <<"bad", 0xFF>>}, has_attachments?: true).valid?

      clear_cs = Message.edit_changeset(msg, %{body: "   "}, has_attachments?: true)
      assert clear_cs.valid?
      assert Ecto.Changeset.get_field(clear_cs, :body) == ""
      assert {:ok, cleared} = Repo.update(clear_cs)
      assert cleared.body == ""
      assert cleared.edited_at != nil

      # Preloaded non-empty attachments fallback allows clearing caption even without explicit opt
      preloaded_msg = %{msg | attachments: [%MessageAttachment{id: Ecto.UUID.generate()}]}
      fallback_cs = Message.edit_changeset(preloaded_msg, %{body: ""})
      assert fallback_cs.valid?
      assert Ecto.Changeset.get_field(fallback_cs, :body) == ""
    end
  end

  describe "get_message/2" do
    test "returns hydrated message for member, :unauthorized for non-member, and :not_found for missing/invalid ID" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, parent} = Chat.send_message(alice_scope, general.id, "parent", :web)

      {:ok, child} =
        Chat.send_message(alice_scope, general.id, "with pic", :web,
          reply_to_id: parent.id,
          attachments: [%{filename: "pic.png", data: valid_png()}]
        )

      {:ok, _reacted, :added} = Chat.toggle_reaction(bob_scope, child.id, "👍")

      assert {:ok, fetched} = Chat.get_message(bob_scope, child.id)
      assert fetched.id == child.id
      assert fetched.user.username == "alice"
      assert fetched.reply_to.id == parent.id
      assert fetched.reply_to.user.username == "alice"
      assert [att] = fetched.attachments
      assert %Ecto.Association.NotLoaded{} = att.blob

      assert fetched.reaction_summaries == [
               %{emoji: "👍", count: 1, user_ids: [bob.id], usernames: ["bob"]}
             ]

      {:ok, vault} = Chat.create_channel(alice_scope, %{name: "vault", kind: :private})
      {:ok, secret_msg} = Chat.send_message(alice_scope, vault.id, "classified", :web)
      assert {:error, :unauthorized} = Chat.get_message(bob_scope, secret_msg.id)

      {:ok, unjoined_pub} = Chat.create_channel(alice_scope, %{name: "eng", kind: :public})
      {:ok, pub_msg} = Chat.send_message(alice_scope, unjoined_pub.id, "public post", :web)
      assert {:error, :unauthorized} = Chat.get_message(bob_scope, pub_msg.id)

      assert {:error, :not_found} = Chat.get_message(alice_scope, Ecto.UUID.generate())
      assert {:error, :not_found} = Chat.get_message(alice_scope, "not-a-uuid")
      assert {:error, :not_found} = Chat.get_message(alice_scope, "")
      assert {:error, :not_found} = Chat.get_message(alice_scope, nil)
    end
  end

  describe "message reactions (toggle_reaction/3 & reaction_summaries)" do
    test "adds, aggregates with shortcode normalization, removes, preserves stable order, and broadcasts" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      carol = create_user!("carol")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      carol_scope = Scope.for_user(carol)

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "ship it", :web)
      Chat.subscribe_user(bob_scope, general.id)

      general_id = general.id
      msg_id = msg.id

      assert {:ok, m1, :added} = Chat.toggle_reaction(alice_scope, msg.id, ":+1:")

      assert m1.reaction_summaries == [
               %{emoji: "👍", count: 1, user_ids: [alice.id], usernames: ["alice"]}
             ]

      assert_received {:reactions_updated,
                       %{room_id: ^general_id, message_id: ^msg_id, message: ^m1}}

      assert {:ok, m2, :added} = Chat.toggle_reaction(bob_scope, msg.id, "thumbsup")

      assert m2.reaction_summaries == [
               %{
                 emoji: "👍",
                 count: 2,
                 user_ids: [alice.id, bob.id],
                 usernames: ["alice", "bob"]
               }
             ]

      assert {:ok, m3, :removed} = Chat.toggle_reaction(alice_scope, msg.id, "👍")

      assert m3.reaction_summaries == [
               %{emoji: "👍", count: 1, user_ids: [bob.id], usernames: ["bob"]}
             ]

      assert {:ok, m4, :removed} = Chat.toggle_reaction(bob_scope, msg.id, "👍")
      assert m4.reaction_summaries == []

      # Stable first-reacted timestamp ordering across all read paths
      {:ok, _, :added} = Chat.toggle_reaction(alice_scope, msg.id, "🔥")
      {:ok, _, :added} = Chat.toggle_reaction(bob_scope, msg.id, ":TADA:")
      {:ok, _, :added} = Chat.toggle_reaction(carol_scope, msg.id, "🎉")
      {:ok, m_order, :added} = Chat.toggle_reaction(alice_scope, msg.id, ":rocket:")

      assert Enum.map(m_order.reaction_summaries, & &1.emoji) == ["🔥", "🎉", "🚀"]
      assert {:ok, fetched} = Chat.get_message(alice_scope, msg.id)
      assert fetched.reaction_summaries == m_order.reaction_summaries
      assert {:ok, %{messages: [page_msg]}} = Chat.list_messages_page(alice_scope, general.id)
      assert page_msg.reaction_summaries == m_order.reaction_summaries
      assert [%{message: searched_msg}] = Chat.search_messages(alice_scope, "ship")
      assert searched_msg.reaction_summaries == m_order.reaction_summaries
    end

    test "enforces 20 distinct emojis per message while allowing second users and removals" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "emoji cap test", :web)
      distinct = Emojis.shortcodes() |> Map.values() |> Enum.uniq()
      first_20 = Enum.take(distinct, 20)
      emoji_21 = Enum.at(distinct, 20)
      emoji_20 = List.last(first_20)
      emoji_1 = hd(first_20)

      for emoji <- first_20 do
        assert {:ok, _, :added} = Chat.toggle_reaction(alice_scope, msg.id, emoji)
      end

      assert {:error, :too_many_reactions} = Chat.toggle_reaction(alice_scope, msg.id, emoji_21)
      assert {:error, :too_many_reactions} = Chat.toggle_reaction(bob_scope, msg.id, emoji_21)

      # Second user reacting with an existing emoji among the 20 still succeeds
      assert {:ok, updated, :added} = Chat.toggle_reaction(bob_scope, msg.id, emoji_20)
      entry_20 = Enum.find(updated.reaction_summaries, &(&1.emoji == emoji_20))
      assert entry_20.count == 2

      # Removal always succeeds even at cap and frees a slot for emoji_21
      assert {:ok, _, :removed} = Chat.toggle_reaction(alice_scope, msg.id, emoji_1)
      assert {:ok, final_msg, :added} = Chat.toggle_reaction(alice_scope, msg.id, emoji_21)
      assert length(final_msg.reaction_summaries) == 20
      assert Enum.any?(final_msg.reaction_summaries, &(&1.emoji == emoji_21))
    end

    test "enforces :chat_reaction rate limit, auth, validation, and cascades on message delete" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, pub_msg} = Chat.send_message(alice_scope, general.id, "cascade test", :web)
      {:ok, vault} = Chat.create_channel(alice_scope, %{name: "vault", kind: :private})
      {:ok, secret_msg} = Chat.send_message(alice_scope, vault.id, "private msg", :web)

      Chat.subscribe_user(alice_scope, vault.id)
      assert {:error, :unauthorized} = Chat.toggle_reaction(bob_scope, secret_msg.id, "👍")
      refute_received {:reactions_updated, _}

      assert {:error, :not_found} = Chat.toggle_reaction(alice_scope, Ecto.UUID.generate(), "👍")
      assert {:error, :not_found} = Chat.toggle_reaction(alice_scope, "bad-uuid", "👍")

      for bad <- ["", "hello", "👍 🔥", "👍\n", 123, nil] do
        assert {:error, :invalid_emoji} = Chat.toggle_reaction(alice_scope, pub_msg.id, bad)
      end

      put_rate_limit(:chat_reaction, {2, 60_000})
      assert {:ok, _, :added} = Chat.toggle_reaction(alice_scope, pub_msg.id, "👍")
      assert {:ok, _, :added} = Chat.toggle_reaction(alice_scope, pub_msg.id, "🔥")
      assert {:error, :rate_limited} = Chat.toggle_reaction(alice_scope, pub_msg.id, "🚀")
      assert {:ok, _, :added} = Chat.toggle_reaction(bob_scope, pub_msg.id, "👍")

      # Deleting the reacted message cascades all MessageReaction rows in SQLite
      assert {:ok, %Message{}} = Chat.delete_message(alice_scope, pub_msg.id)
      assert Repo.all(from r in MessageReaction, where: r.message_id == ^pub_msg.id) == []
    end
  end

  describe "threaded/quoted replies & transactional delete" do
    test "hydrates same-room replies and blocks cross-room IDOR or invalid targets" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, parent} = Chat.send_message(alice_scope, general.id, "root post", :web)
      Chat.subscribe_user(bob_scope, general.id)

      assert {:ok, reply} =
               Chat.send_message(bob_scope, general.id, "reply body", :web,
                 reply_to_id: parent.id
               )

      assert reply.reply_to_id == parent.id
      assert reply.reply_to_deleted == false
      assert reply.reply_to.id == parent.id
      assert reply.reply_to.user.username == "alice"
      assert_received {:new_message, ^reply}

      assert {:ok, ^reply} = Chat.get_message(alice_scope, reply.id)
      assert {:ok, [^parent, ^reply]} = Chat.list_messages(alice_scope, general.id)

      # Cross-room IDOR guard: even member of both rooms cannot reply across rooms
      {:ok, secret} = Chat.create_channel(alice_scope, %{name: "secret", kind: :private})
      {:ok, secret_msg} = Chat.send_message(alice_scope, secret.id, "classified", :web)

      assert {:error, :invalid_reply_target} =
               Chat.send_message(alice_scope, general.id, "leak", :web,
                 reply_to_id: secret_msg.id
               )

      assert {:error, :invalid_reply_target} =
               Chat.send_message(bob_scope, general.id, "leak", :web, reply_to_id: secret_msg.id)

      for bad_target <- [Ecto.UUID.generate(), "bad-uuid", ""] do
        assert {:error, :invalid_reply_target} =
                 Chat.send_message(alice_scope, general.id, "bad", :web, reply_to_id: bad_target)
      end
    end

    test "transactionally marks child replies deleted, broadcasts child updates, and checks delete auth" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      carol = create_user!("carol")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      carol_scope = Scope.for_user(carol)

      {:ok, parent} = Chat.send_message(alice_scope, general.id, "original parent", :web)

      {:ok, child1} =
        Chat.send_message(bob_scope, general.id, "child one", :web,
          reply_to_id: parent.id,
          attachments: [%{filename: "c1.png", data: valid_png()}]
        )

      {:ok, _c1_reacted, :added} = Chat.toggle_reaction(carol_scope, child1.id, "🔥")

      {:ok, child2} =
        Chat.send_message(carol_scope, general.id, "child two", :web, reply_to_id: parent.id)

      # Delete auth checks
      {:ok, vault} = Chat.create_channel(alice_scope, %{name: "vault", kind: :private})
      {:ok, vault_msg} = Chat.send_message(alice_scope, vault.id, "secret", :web)
      assert {:error, :unauthorized} = Chat.delete_message(bob_scope, vault_msg.id)
      assert {:error, :forbidden} = Chat.delete_message(bob_scope, parent.id)
      assert {:error, :not_found} = Chat.delete_message(alice_scope, Ecto.UUID.generate())
      assert {:error, :not_found} = Chat.delete_message(alice_scope, "bad-uuid")

      Chat.subscribe_user(bob_scope, general.id)
      parent_id = parent.id
      general_id = general.id
      child1_id = child1.id
      child2_id = child2.id

      assert {:ok, %Message{id: ^parent_id, room_id: ^general_id}} =
               Chat.delete_message(alice_scope, parent.id)

      assert_received {:message_deleted, %{id: ^parent_id, room_id: ^general_id}}
      assert_received {:message_updated, %Message{id: ^child1_id} = updated_c1}
      assert_received {:message_updated, %Message{id: ^child2_id} = updated_c2}

      assert updated_c1.reply_to_deleted == true
      assert updated_c1.reply_to_id == nil
      assert updated_c1.reply_to == nil
      assert updated_c1.user.username == "bob"

      assert [%MessageAttachment{filename: "c1.png", blob: %Ecto.Association.NotLoaded{}}] =
               updated_c1.attachments

      assert updated_c1.reaction_summaries == [
               %{emoji: "🔥", count: 1, user_ids: [carol.id], usernames: ["carol"]}
             ]

      assert updated_c2.reply_to_deleted == true
      assert updated_c2.reply_to_id == nil
      assert updated_c2.reply_to == nil
      assert updated_c2.user.username == "carol"

      assert {:ok, ^updated_c1} = Chat.get_message(bob_scope, child1.id)
    end

    test "edit_message/3 preserves reply, attachments, reactions, and supports clearing image caption" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, parent} = Chat.send_message(bob_scope, general.id, "parent", :web)

      {:ok, img_msg} =
        Chat.send_message(alice_scope, general.id, "initial sunset", :web,
          reply_to_id: parent.id,
          attachments: [%{filename: "sunset.png", data: valid_png()}]
        )

      {:ok, _, :added} = Chat.toggle_reaction(bob_scope, img_msg.id, "❤️")

      Chat.subscribe_user(bob_scope, general.id)

      assert {:ok, edited} = Chat.edit_message(alice_scope, img_msg.id, "updated sunset")
      assert_received {:message_updated, ^edited}
      assert edited.edited_at != nil
      assert edited.reply_to.id == parent.id
      assert edited.reply_to.user.username == "bob"
      assert [%MessageAttachment{blob: %Ecto.Association.NotLoaded{}}] = edited.attachments
      assert [%{emoji: "❤️", count: 1}] = edited.reaction_summaries

      # Clearing caption on an image message succeeds and removes old caption from FTS5
      assert {:ok, cleared} = Chat.edit_message(alice_scope, img_msg.id, "")
      assert cleared.body == ""
      assert Chat.search_messages(alice_scope, "sunset") == []

      # Editing a text-only message to blank still fails
      assert {:error, %Ecto.Changeset{}} = Chat.edit_message(bob_scope, parent.id, "   ")
    end
  end

  describe "unread counts & list_messages_page/3 last_read_at watermark" do
    test "tracks exact unread_count excluding own messages, handles deletes and null last_read_at" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      assert Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == general.id)).unread_count ==
               0

      {:ok, m1} = Chat.send_message(alice_scope, general.id, "one", :web)
      {:ok, _m2} = Chat.send_message(alice_scope, general.id, "two", :web)
      {:ok, _m3} = Chat.send_message(alice_scope, general.id, "three", :web)

      bob_entry = Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == general.id))
      alice_entry = Enum.find(Chat.list_sidebar_rooms(alice_scope), &(&1.id == general.id))
      assert bob_entry.unread_count == 3
      assert bob_entry.unread? == true
      assert alice_entry.unread_count == 0
      assert alice_entry.unread? == false

      # Deleting an unread message decrements unread_count
      {:ok, _} = Chat.delete_message(alice_scope, m1.id)
      bob_after_del = Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == general.id))
      assert bob_after_del.unread_count == 2

      # mark_room_read resets to 0
      assert :ok = Chat.mark_room_read(bob_scope, general.id)
      bob_after_read = Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == general.id))
      assert bob_after_read.unread_count == 0
      assert bob_after_read.unread? == false

      # Null last_read_at counts all other-user messages (excluding Bob's own)
      {:ok, _bob_own} = Chat.send_message(bob_scope, general.id, "my own msg", :web)

      from(rm in RoomMembership, where: rm.room_id == ^general.id and rm.user_id == ^bob.id)
      |> Repo.update_all(set: [last_read_at: nil])

      bob_null_entry = Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == general.id))
      assert bob_null_entry.unread_count == 2
      assert bob_null_entry.unread? == true
      assert {:ok, %{last_read_at: nil}} = Chat.list_messages_page(bob_scope, general.id)
    end

    test "list_messages_page/3 returns prior last_read_at without advancing read state" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      :ok = Chat.mark_room_read(bob_scope, general.id)

      prior_read_at =
        Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == general.id)).last_read_at

      Process.sleep(2)

      {:ok, m1} = Chat.send_message(alice_scope, general.id, "unread 1", :web)
      {:ok, m2} = Chat.send_message(alice_scope, general.id, "unread 2", :web)

      assert {:ok, %{messages: [^m1, ^m2], has_more?: false, last_read_at: ^prior_read_at}} =
               Chat.list_messages_page(bob_scope, general.id, limit: 50)

      assert DateTime.compare(m1.inserted_at, prior_read_at) == :gt

      assert Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == general.id)).unread_count ==
               2

      :ok = Chat.mark_room_read(bob_scope, general.id)

      assert {:ok, %{last_read_at: updated_read_at}} =
               Chat.list_messages_page(bob_scope, general.id)

      assert DateTime.compare(updated_read_at, m2.inserted_at) in [:gt, :eq]
    end
  end

  describe "user notifications & room_members_updated broadcasts" do
    test "broadcasts {:user_notification, payload} for DM, mention, and reply with exact keys and precedence" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      carol = create_user!("carol")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      carol_scope = Scope.for_user(carol)

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(bob.id))
      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(alice.id))

      # DM notification (precedence :dm even with mention + reply)
      {:ok, dm} = Chat.get_or_create_dm(alice_scope, "bob")
      {:ok, bob_dm_msg} = Chat.send_message(bob_scope, dm.id, "hi alice", :web)

      assert_received {:user_notification,
                       %{reason: :dm, sender_username: "bob", room_label: "@bob"}}

      {:ok, dm_reply} =
        Chat.send_message(alice_scope, dm.id, "hey @bob!", :web, reply_to_id: bob_dm_msg.id)

      assert_received {:room_activity, _, _}
      assert_received {:user_notification, dm_payload}
      refute_received {:user_notification, _}

      assert Enum.sort(Map.keys(dm_payload)) == @notification_keys
      assert dm_payload.room_id == dm.id
      assert dm_payload.room_kind == :dm
      assert dm_payload.room_label == "@alice"
      assert dm_payload.message_id == dm_reply.id
      assert dm_payload.sender_id == alice.id
      assert dm_payload.sender_username == "alice"
      assert dm_payload.sender_display_name == "Alice"
      assert dm_payload.body_preview == "hey @bob!"
      assert dm_payload.reason == :dm

      # Channel @mention, reply, and precedence (:mention > :reply)
      {:ok, bob_chan_msg} = Chat.send_message(bob_scope, general.id, "hello room", :web)
      refute_received {:user_notification, _}

      {:ok, _reply_only} =
        Chat.send_message(alice_scope, general.id, "following up", :web,
          reply_to_id: bob_chan_msg.id
        )

      assert_received {:user_notification,
                       %{reason: :reply, room_label: "#general", room_kind: :public}}

      refute_received {:user_notification, _}

      {:ok, _mention_and_reply} =
        Chat.send_message(alice_scope, general.id, "ping @bob", :web,
          reply_to_id: bob_chan_msg.id
        )

      assert_received {:user_notification, %{reason: :mention, room_label: "#general"}}
      refute_received {:user_notification, _}

      # Self-mention and self-reply produce zero notifications
      {:ok, alice_msg} = Chat.send_message(alice_scope, general.id, "note to @alice", :web)

      {:ok, _self_reply} =
        Chat.send_message(alice_scope, general.id, "self reply @alice", :web,
          reply_to_id: alice_msg.id
        )

      refute_received {:user_notification, _}

      # Private room non-member isolation & bystander exclusion
      Phoenix.PubSub.unsubscribe(Freechat.PubSub, Chat.user_rooms_topic(bob.id))
      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(carol.id))

      {:ok, vault} = Chat.create_channel(alice_scope, %{name: "vault", kind: :private})
      {:ok, _} = Chat.send_message(alice_scope, vault.id, "hey @carol", :web)
      {:ok, _} = Chat.send_message(alice_scope, general.id, "hey @bob", :web)
      refute_received {:user_notification, _}
      assert carol_scope.user.id == carol.id
    end

    test "formats captionless single/multi-image and long body previews cleanly" do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      {:ok, dm} = Chat.get_or_create_dm(alice_scope, "bob")

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(bob.id))

      {:ok, _} =
        Chat.send_message(alice_scope, dm.id, "", :web,
          attachments: [%{filename: "shot.png", data: valid_png()}]
        )

      assert_received {:user_notification, %{body_preview: "[image] shot.png"}}

      {:ok, _} =
        Chat.send_message(alice_scope, dm.id, "", :web,
          attachments: [
            %{filename: "a.png", data: valid_png()},
            %{filename: "b.png", data: valid_png()}
          ]
        )

      assert_received {:user_notification, %{body_preview: "[2 images]"}}

      long_body = String.duplicate("word ", 40)
      {:ok, _} = Chat.send_message(alice_scope, dm.id, long_body, :web)
      assert_received {:user_notification, %{body_preview: truncated}}
      assert String.length(truncated) <= 120
      assert String.ends_with?(truncated, "...")
    end

    test "broadcasts {:room_members_updated, room_id} on join, invite, and leave" do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, eng} = Chat.create_channel(alice_scope, %{name: "eng", kind: :public})
      eng_id = eng.id
      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.room_topic(eng_id))

      assert {:ok, _} = Chat.join_public_room(bob_scope, "eng")
      assert_received {:room_members_updated, ^eng_id}

      assert :ok = Chat.leave_room(bob_scope, eng_id)
      assert_received {:room_members_updated, ^eng_id}

      assert {:ok, _} = Chat.join_public_room(bob_scope, eng_id)
      assert_received {:room_members_updated, ^eng_id}

      {:ok, vip} = Chat.create_channel(alice_scope, %{name: "vip", kind: :private})
      vip_id = vip.id
      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.room_topic(vip_id))

      assert {:ok, ^vip, ^bob} = Chat.invite_to_room(alice_scope, vip_id, "bob")
      assert_received {:room_members_updated, ^vip_id}

      assert :ok = Chat.leave_room(bob_scope, vip_id)
      assert_received {:room_members_updated, ^vip_id}
    end
  end

  describe "image attachments & get_attachment_with_blob/2" do
    test "uploads PNG, JPEG, GIF, and WebP (up to 4), sanitizes filenames, and supports captionless sends" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)

      uploads = [
        %{filename: "../../evil\"\r\n.png", data: valid_png()},
        %{filename: <<0xFF, 0xFE>>, data: valid_jpeg()},
        %{filename: "anim.gif", data: valid_gif()},
        %{filename: "photo.webp", data: valid_webp()}
      ]

      assert {:ok, msg} =
               Chat.send_message(alice_scope, general.id, "four formats", :web,
                 attachments: uploads
               )

      assert length(msg.attachments) == 4
      assert Enum.all?(msg.attachments, &match?(%Ecto.Association.NotLoaded{}, &1.blob))

      by_type = Map.new(msg.attachments, &{&1.content_type, &1})
      assert by_type["image/png"].filename == "evil.png"
      assert by_type["image/png"].width == 3
      assert by_type["image/png"].height == 2
      assert by_type["image/png"].byte_size == byte_size(valid_png())
      assert by_type["image/jpeg"].filename == "image.jpg"
      assert by_type["image/gif"].width == 9
      assert by_type["image/gif"].height == 4
      assert by_type["image/webp"].width == 3

      # Captionless image sends normalize "", whitespace, and nil body to ""
      for blank_body <- ["", "   \n\t", nil] do
        assert {:ok, cap_msg} =
                 Chat.send_message(alice_scope, general.id, blank_body, :web,
                   attachments: [%{filename: "cap.png", data: valid_png()}]
                 )

        assert cap_msg.body == ""
        assert length(cap_msg.attachments) == 1
      end

      # Blank body without attachments is still rejected
      assert {:error, %Ecto.Changeset{}} = Chat.send_message(alice_scope, general.id, "", :web)

      assert {:error, %Ecto.Changeset{}} =
               Chat.send_message(alice_scope, general.id, "   ", :web, attachments: [])
    end

    test "rejects invalid opts, >4 attachments, bad formats, bombs, oversized files atomically" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)
      png = valid_png()

      before_msgs = Repo.aggregate(Message, :count)
      before_atts = Repo.aggregate(MessageAttachment, :count)
      before_blobs = Repo.aggregate(AttachmentBlob, :count)

      assert {:error, :invalid_opts} =
               Chat.send_message(alice_scope, general.id, "hi", :web, [:bad])

      assert {:error, :invalid_opts} =
               Chat.send_message(alice_scope, general.id, "hi", :web, :bad)

      assert {:error, :invalid_attachment} =
               Chat.send_message(alice_scope, general.id, "hi", :web, attachments: "nope")

      assert {:error, :invalid_attachment} =
               Chat.send_message(alice_scope, general.id, "hi", :web,
                 attachments: [%{filename: 123, data: png}]
               )

      assert {:error, :too_many_attachments} =
               Chat.send_message(alice_scope, general.id, "hi", :web,
                 attachments: List.duplicate(%{filename: "a.png", data: png}, 5)
               )

      assert {:error, :unsupported_format} =
               Chat.send_message(alice_scope, general.id, "", :web,
                 attachments: [
                   %{filename: "a.svg", data: "<svg xmlns='http://www.w3.org/2000/svg'/>"}
                 ]
               )

      assert {:error, :unsupported_format} =
               Chat.send_message(alice_scope, general.id, "", :web,
                 attachments: [%{filename: "a.bmp", data: valid_bmp()}]
               )

      assert {:error, :dimensions_too_large} =
               Chat.send_message(alice_scope, general.id, "", :web,
                 attachments: [%{filename: "bomb.png", data: png_bomb()}]
               )

      assert {:error, :empty} =
               Chat.send_message(alice_scope, general.id, "", :web,
                 attachments: [%{filename: "empty.png", data: <<>>}]
               )

      # Mixed valid + invalid batch leaves zero rows in DB
      assert {:error, :unsupported_format} =
               Chat.send_message(alice_scope, general.id, "mixed", :web,
                 attachments: [
                   %{filename: "ok.png", data: png},
                   %{filename: "bad.svg", data: "<svg/>"}
                 ]
               )

      put_max_image_bytes(50)

      assert {:error, :too_large} =
               Chat.send_message(alice_scope, general.id, "", :web,
                 attachments: [%{filename: "big.png", data: png}]
               )

      assert Repo.aggregate(Message, :count) == before_msgs
      assert Repo.aggregate(MessageAttachment, :count) == before_atts
      assert Repo.aggregate(AttachmentBlob, :count) == before_blobs
    end

    test "enforces :image_upload rate limit before ImageValidator and isolates text messages" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      png = valid_png()

      put_rate_limit(:image_upload, {2, 60_000})

      assert {:ok, _} =
               Chat.send_message(alice_scope, general.id, "", :web,
                 attachments: [%{filename: "1.png", data: png}]
               )

      assert {:ok, _} =
               Chat.send_message(alice_scope, general.id, "", :web,
                 attachments: [%{filename: "2.png", data: png}]
               )

      # Even an invalid SVG hits :rate_limited because rate check runs before ImageValidator
      assert {:error, :rate_limited} =
               Chat.send_message(alice_scope, general.id, "", :web,
                 attachments: [%{filename: "bad.svg", data: "<svg/>"}]
               )

      # Plain text send by Alice and image upload by Bob both still succeed
      assert {:ok, _} = Chat.send_message(alice_scope, general.id, "text still works", :web)

      assert {:ok, _} =
               Chat.send_message(bob_scope, general.id, "", :web,
                 attachments: [%{filename: "bob.png", data: png}]
               )
    end

    test "get_attachment_with_blob/2 enforces room membership, isolates blobs from timeline, and cascades on delete" do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      png = valid_png()

      {:ok, vault} = Chat.create_channel(alice_scope, %{name: "vault", kind: :private})

      {:ok, img_msg} =
        Chat.send_message(alice_scope, vault.id, "", :web,
          attachments: [%{filename: "secret.png", data: png}]
        )

      [att] = img_msg.attachments

      assert {:ok, %MessageAttachment{} = loaded_att, ^png} =
               Chat.get_attachment_with_blob(alice_scope, att.id)

      assert loaded_att.id == att.id
      assert {:error, :unauthorized} = Chat.get_attachment_with_blob(bob_scope, att.id)

      assert {:error, :not_found} =
               Chat.get_attachment_with_blob(alice_scope, Ecto.UUID.generate())

      assert {:error, :not_found} = Chat.get_attachment_with_blob(alice_scope, "bad-uuid")
      assert {:error, :not_found} = Chat.get_attachment_with_blob(alice_scope, nil)

      # Timeline read never loads AttachmentBlob
      assert {:ok, %{messages: [page_msg]}} = Chat.list_messages_page(alice_scope, vault.id)
      assert [page_att] = page_msg.attachments
      assert %Ecto.Association.NotLoaded{} = page_att.blob
      refute Map.has_key?(page_att, :data)

      # Deleting message cascades both MessageAttachment and AttachmentBlob in SQLite
      assert {:ok, %Message{}} = Chat.delete_message(alice_scope, img_msg.id)
      assert {:error, :not_found} = Chat.get_attachment_with_blob(alice_scope, att.id)
      assert Repo.get(MessageAttachment, att.id) == nil
      assert Repo.get(AttachmentBlob, att.id) == nil
    end
  end

  describe "M1B hardening & edge-case regressions" do
    test "rejects improper attachment lists and non-binary body in Chat.send_message/5 without crashing" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)
      png = valid_png()
      valid_item = %{filename: "a.png", data: png}

      before_msgs = Repo.aggregate(Message, :count)
      before_atts = Repo.aggregate(MessageAttachment, :count)
      before_blobs = Repo.aggregate(AttachmentBlob, :count)

      # Improper lists of length 1..4 (including 4-item improper tail) return :invalid_attachment
      improper_lists = [
        [valid_item | :tail],
        [valid_item, valid_item | :tail],
        [valid_item, valid_item, valid_item | :tail],
        [valid_item, valid_item, valid_item, valid_item | :tail],
        [:bad | :tail]
      ]

      for bad_attachments <- improper_lists do
        assert {:error, :invalid_attachment} =
                 Chat.send_message(alice_scope, general.id, "hi", :web,
                   attachments: bad_attachments
                 )
      end

      # Non-binary body returns changeset error for both plain text and image sends
      assert {:error, %Ecto.Changeset{valid?: false}} =
               Chat.send_message(alice_scope, general.id, 123, :web)

      assert {:error, %Ecto.Changeset{valid?: false}} =
               Chat.send_message(alice_scope, general.id, 123, :web, attachments: [valid_item])

      assert Repo.aggregate(Message, :count) == before_msgs
      assert Repo.aggregate(MessageAttachment, :count) == before_atts
      assert Repo.aggregate(AttachmentBlob, :count) == before_blobs
    end

    test "Message.changeset/3 and Message.edit_changeset/3 reject improper and non-keyword opts safely" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      base = %{room_id: general.id, user_id: alice.id, origin: :web, body: ""}

      {:ok, msg} =
        %Message{}
        |> Message.changeset(Map.put(base, :body, "caption"), has_attachments?: true)
        |> Repo.insert()

      preloaded_msg = %{msg | attachments: [%MessageAttachment{id: Ecto.UUID.generate()}]}

      bad_opts_list = [
        [{:other, 1} | :tail],
        [:bad | :tail],
        [{:has_attachments?, true} | :tail],
        [:bad],
        :bad,
        %{}
      ]

      for bad_opts <- bad_opts_list do
        refute Message.changeset(%Message{}, base, bad_opts).valid?
        refute Message.edit_changeset(msg, %{body: ""}, bad_opts).valid?
        refute Message.edit_changeset(preloaded_msg, %{body: ""}, bad_opts).valid?
      end

      # Valid keyword list without :has_attachments? still checks preloaded attachments
      assert Message.edit_changeset(preloaded_msg, %{body: ""}, other: 1).valid?
      refute Message.edit_changeset(preloaded_msg, %{body: ""}, has_attachments?: false).valid?
    end

    test "Chat.send_message/5 preserves bidirectional cross-bucket rate-limit isolation with zero NIF decodes" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      png = valid_png()

      counter = :atomics.new(1, [])
      handler_id = "chat-test-nif-spy-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:ex_ratatui, :image, :decode, :start],
          fn _event, _measurements, _meta, atomics_ref ->
            :atomics.add(atomics_ref, 1, 1)
          end,
          counter
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      put_rate_limits(chat_message: {4, 60_000}, image_upload: {2, 60_000})

      # Direction 1: exhaust :image_upload; rejected uploads must NOT burn :chat_message or call NIF
      assert :ok = RateLimiter.check_rate(:image_upload, alice.id)
      assert :ok = RateLimiter.check_rate(:image_upload, alice.id)

      for _ <- 1..5 do
        assert {:error, :rate_limited} =
                 Chat.send_message(alice_scope, general.id, "", :web,
                   attachments: [%{filename: "a.png", data: png}]
                 )
      end

      assert :atomics.get(counter, 1) == 0

      for i <- 1..4 do
        assert {:ok, _} = Chat.send_message(alice_scope, general.id, "plain-#{i}", :web)
      end

      assert {:error, :rate_limited} = Chat.send_message(alice_scope, general.id, "plain-5", :web)

      # Direction 2: exhaust :chat_message; rejected uploads must NOT burn :image_upload or call NIF
      for i <- 1..4 do
        assert {:ok, _} = Chat.send_message(bob_scope, general.id, "bob-#{i}", :web)
      end

      for _ <- 1..3 do
        assert {:error, :rate_limited} =
                 Chat.send_message(bob_scope, general.id, "", :web,
                   attachments: [%{filename: "b.png", data: png}]
                 )
      end

      assert :atomics.get(counter, 1) == 0
      assert :ok = RateLimiter.check_rate(:image_upload, bob.id)
      assert :ok = RateLimiter.check_rate(:image_upload, bob.id)
      assert {:error, :rate_limited} = RateLimiter.check_rate(:image_upload, bob.id)

      # Sanity check: a permitted upload DOES invoke the Rust NIF decode path
      carol = create_user!("carol")

      assert {:ok, _} =
               Chat.send_message(Scope.for_user(carol), general.id, "", :web,
                 attachments: [%{filename: "live.png", data: png}]
               )

      assert :atomics.get(counter, 1) == 1
    end

    test "Chat.edit_message/3 handles non-binary, nil, and invalid UTF-8 inputs cleanly" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)

      {:ok, text_msg} = Chat.send_message(alice_scope, general.id, "plain text", :web)

      {:ok, img_msg} =
        Chat.send_message(alice_scope, general.id, "photo caption", :web,
          attachments: [%{filename: "pic.png", data: valid_png()}]
        )

      Chat.subscribe_user(alice_scope, general.id)

      # Text-only rejects 123, nil, and invalid UTF-8 without broadcasting
      for bad_body <- [123, nil, <<0xFF, 0xFE>>] do
        assert {:error, %Ecto.Changeset{valid?: false}} =
                 Chat.edit_message(alice_scope, text_msg.id, bad_body)
      end

      refute_received {:message_updated, _}

      # Attachment-bearing rejects 123 and invalid UTF-8 without broadcasting
      for bad_body <- [123, <<0xFF, 0xFE>>] do
        assert {:error, %Ecto.Changeset{valid?: false}} =
                 Chat.edit_message(alice_scope, img_msg.id, bad_body)
      end

      refute_received {:message_updated, _}

      # Attachment-bearing normalizes nil -> "" and broadcasts {:message_updated, msg}
      assert {:ok, %Message{body: ""} = cleared} = Chat.edit_message(alice_scope, img_msg.id, nil)
      assert cleared.id == img_msg.id
      assert cleared.edited_at != nil
      assert_received {:message_updated, ^cleared}
    end

    test "list_messages_page/3, list_messages/3, and search_messages/3 sanitize malformed opts and bound limit" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)

      # Bulk-insert 205 messages to prove 200 is permitted while >200 is clamped to 200
      base_time = DateTime.add(DateTime.utc_now(), -500, :second)

      rows =
        for i <- 1..205 do
          ts = DateTime.add(base_time, i, :second)

          %{
            id: Ecto.UUID.generate(),
            room_id: general.id,
            user_id: alice.id,
            body: "paged-token-#{i}",
            origin: :web,
            reply_to_deleted: false,
            inserted_at: ts,
            updated_at: ts
          }
        end

      Repo.insert_all(Message, rows)

      assert {:ok, %{messages: min_msgs, has_more?: true}} =
               Chat.list_messages_page(alice_scope, general.id, limit: 0)

      assert length(min_msgs) == 1

      assert {:ok, %{messages: neg_msgs}} =
               Chat.list_messages_page(alice_scope, general.id, limit: -5)

      assert length(neg_msgs) == 1

      for bad_limit <- [nil, "10", 1.5, :bad] do
        assert {:ok, %{messages: default_msgs, has_more?: true}} =
                 Chat.list_messages_page(alice_scope, general.id, limit: bad_limit)

        assert length(default_msgs) == 50
      end

      assert {:ok, %{messages: exact_200, has_more?: true}} =
               Chat.list_messages_page(alice_scope, general.id, limit: 200)

      assert length(exact_200) == 200

      assert {:ok, %{messages: capped, has_more?: true}} =
               Chat.list_messages_page(alice_scope, general.id, limit: 1_000_000)

      assert length(capped) == 200

      assert {:ok, list_capped} = Chat.list_messages(alice_scope, general.id, limit: 1_000_000)
      assert length(list_capped) == 200

      for bad_opts <- [:not_a_list, [:bad], [{:limit, 10} | :tail]] do
        assert {:ok, %{messages: msgs}} =
                 Chat.list_messages_page(alice_scope, general.id, bad_opts)

        assert length(msgs) == 50

        assert {:ok, list_msgs} = Chat.list_messages(alice_scope, general.id, bad_opts)
        assert length(list_msgs) == 50

        assert is_list(Chat.search_messages(alice_scope, "paged", bad_opts))
      end
    end

    test "leave_room/2 handles double-leave, invalid UUIDs, and post-leave send_message cleanly" do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, team} = Chat.create_channel(alice_scope, %{name: "leave-race", kind: :public})
      {:ok, _} = Chat.join_public_room(bob_scope, team.id)
      team_id = team.id

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.room_topic(team_id))

      assert :ok = Chat.leave_room(bob_scope, team_id)
      assert_received {:room_members_updated, ^team_id}

      assert {:error, :unauthorized} = Chat.leave_room(bob_scope, team_id)
      refute_received {:room_members_updated, ^team_id}

      assert {:error, :unauthorized} = Chat.send_message(bob_scope, team_id, "after leave", :web)
      assert {:error, :not_found} = Chat.leave_room(bob_scope, "not-a-uuid")
      assert {:error, :not_found} = Chat.leave_room(bob_scope, nil)
    end

    test "MessageAttachment.sanitize_filename/2 strips invisible/Tag/joiner-only stems while preserving ZWJ emoji" do
      invisible_inputs = [
        "\u200D",
        "\u200D.png",
        "\u200C.png",
        "\uFE0E.png",
        "\uFE0F.png",
        "\u2060",
        "\u00AD",
        "\u3164",
        "\u{E0041}\u{E0042}.png",
        "\u{E0041}.png"
      ]

      for raw <- invisible_inputs do
        assert MessageAttachment.sanitize_filename(raw, "image/png") == "image.png"
        assert MessageAttachment.sanitize_filename(raw, "image/webp") == "image.webp"
      end

      assert MessageAttachment.sanitize_filename(
               "a\u00ADb\u2060c\u3164d\u{E0041}.png",
               "image/png"
             ) ==
               "abcd.png"

      assert MessageAttachment.sanitize_filename("👨‍👩‍👧‍👦.png", "image/png") == "👨‍👩‍👧‍👦.png"
      assert MessageAttachment.sanitize_filename("❤️.png", "image/png") == "❤️.png"
    end

    test "collapses newlines/tabs in body_preview and rejects invalid UUIDs on reaction/attachment changesets" do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      {:ok, dm} = Chat.get_or_create_dm(alice_scope, "bob")

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(bob.id))

      assert {:ok, _} =
               Chat.send_message(alice_scope, dm.id, "line1\n\nline2\tline3", :web)

      assert_received {:user_notification, %{body_preview: "line1 line2 line3"}}

      # Invalid UUIDs on MessageReaction.changeset/2
      for bad_attrs <- [
            %{message_id: "bad-uuid", user_id: alice.id, emoji: "👍"},
            %{message_id: Ecto.UUID.generate(), user_id: "bad-uuid", emoji: "👍"}
          ] do
        refute MessageReaction.changeset(%MessageReaction{}, bad_attrs).valid?
      end

      # Invalid UUIDs on MessageAttachment.changeset/2
      for field <- [:message_id, :room_id, :user_id] do
        refute MessageAttachment.changeset(
                 %MessageAttachment{},
                 valid_attachment_attrs(%{field => "bad-uuid"})
               ).valid?
      end
    end

    test "edit_message/3 returns :not_found post-delete and :unauthorized post-leave with zero broadcasts" do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, team} = Chat.create_channel(alice_scope, %{name: "edit-guard", kind: :public})
      {:ok, _} = Chat.join_public_room(bob_scope, team.id)

      {:ok, bob_msg_deleted} = Chat.send_message(bob_scope, team.id, "before delete", :web)
      {:ok, bob_msg_left} = Chat.send_message(bob_scope, team.id, "before leave", :web)

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.room_topic(team.id))

      # Post-delete edit returns :not_found with zero {:message_updated, _} broadcasts
      deleted_id = bob_msg_deleted.id
      assert {:ok, %Message{id: ^deleted_id}} = Chat.delete_message(alice_scope, deleted_id)
      assert_received {:message_deleted, %{id: ^deleted_id}}

      assert {:error, :not_found} =
               Chat.edit_message(bob_scope, deleted_id, "edited after delete")

      for bad_id <- ["not-a-uuid", "", nil, 123, Ecto.UUID.generate()] do
        assert {:error, :not_found} = Chat.edit_message(bob_scope, bad_id, "nope")
      end

      refute_received {:message_updated, _}

      # Post-leave edit returns :unauthorized, emits zero broadcasts, and leaves body/edited_at untouched
      team_id = team.id
      assert :ok = Chat.leave_room(bob_scope, team_id)
      assert_received {:room_members_updated, ^team_id}

      assert {:error, :unauthorized} =
               Chat.edit_message(bob_scope, bob_msg_left.id, "edited after leave")

      refute_received {:message_updated, _}

      reloaded_after_leave = Repo.get!(Message, bob_msg_left.id)
      assert reloaded_after_leave.body == "before leave"
      assert reloaded_after_leave.edited_at == nil

      # Non-author owner edit returns :forbidden with zero broadcasts and untouched DB state
      assert {:error, :forbidden} =
               Chat.edit_message(alice_scope, bob_msg_left.id, "owner override")

      refute_received {:message_updated, _}

      reloaded_after_forbidden = Repo.get!(Message, bob_msg_left.id)
      assert reloaded_after_forbidden.body == "before leave"
      assert reloaded_after_forbidden.edited_at == nil
    end

    test "edit_message/3 atomically preserves hydrated attachments/reactions/reply_to and rolls back invalid edits" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, parent} = Chat.send_message(bob_scope, general.id, "parent post", :web)
      {:ok, text_msg} = Chat.send_message(alice_scope, general.id, "plain original", :web)

      {:ok, img_msg} =
        Chat.send_message(alice_scope, general.id, "initial caption", :web,
          reply_to_id: parent.id,
          attachments: [%{filename: "snap.png", data: valid_png()}]
        )

      {:ok, _, :added} = Chat.toggle_reaction(bob_scope, img_msg.id, "👍")
      {:ok, _, :added} = Chat.toggle_reaction(alice_scope, img_msg.id, "🔥")

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.room_topic(general.id))

      # Invalid edits roll back cleanly with zero broadcasts and untouched DB rows
      for bad_body <- [123, nil, "", "   ", <<0xFF, 0xFE>>] do
        assert {:error, %Ecto.Changeset{valid?: false}} =
                 Chat.edit_message(alice_scope, text_msg.id, bad_body)
      end

      for bad_body <- [123, <<0xFF, 0xFE>>, String.duplicate("x", 4001)] do
        assert {:error, %Ecto.Changeset{valid?: false}} =
                 Chat.edit_message(alice_scope, img_msg.id, bad_body)
      end

      refute_received {:message_updated, _}

      text_reloaded = Repo.get!(Message, text_msg.id)
      assert text_reloaded.body == "plain original"
      assert text_reloaded.edited_at == nil

      img_reloaded = Repo.get!(Message, img_msg.id)
      assert img_reloaded.body == "initial caption"
      assert img_reloaded.edited_at == nil

      # Valid caption update preserves full hydration (attachments blob: NotLoaded, reactions, reply_to)
      assert {:ok, %Message{body: "updated caption"} = edited} =
               Chat.edit_message(alice_scope, img_msg.id, "updated caption")

      assert_received {:message_updated, ^edited}
      assert edited.edited_at != nil
      assert edited.user.username == "alice"
      assert edited.reply_to.id == parent.id
      assert edited.reply_to.user.username == "bob"

      assert [%MessageAttachment{filename: "snap.png", blob: %Ecto.Association.NotLoaded{}}] =
               edited.attachments

      assert edited.reaction_summaries == [
               %{emoji: "👍", count: 1, user_ids: [bob.id], usernames: ["bob"]},
               %{emoji: "🔥", count: 1, user_ids: [alice.id], usernames: ["alice"]}
             ]

      # Clearing caption via nil preserves full hydration and stamps edited_at
      assert {:ok, %Message{body: ""} = cleared} = Chat.edit_message(alice_scope, img_msg.id, nil)
      assert_received {:message_updated, ^cleared}
      assert cleared.edited_at != nil
      assert cleared.reply_to.id == parent.id

      assert [%MessageAttachment{filename: "snap.png", blob: %Ecto.Association.NotLoaded{}}] =
               cleared.attachments

      assert cleared.reaction_summaries == edited.reaction_summaries

      persisted = Repo.get!(Message, img_msg.id)
      assert persisted.body == ""
      assert persisted.edited_at == cleared.edited_at
    end
  end

  describe "Tier-5 Chat hardening" do
    test "strict 36-byte UUID validation fixes 16-byte channel joining and rejects raw 16-byte IDs (T5-W4)" do
      Chat.ensure_default_rooms!()
      alice = create_user!("t5_u_alice")
      bob = create_user!("t5_u_bob")
      carol = create_user!("t5_u_carol")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      carol_scope = Scope.for_user(carol)

      assert {:ok, _} = UUID.cast(Ecto.UUID.generate())
      assert :error == UUID.cast("channel_16_chars")
      assert :error == UUID.cast("#channel_15chars")
      assert :error == UUID.cast(<<1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16>>)
      assert :error == UUID.cast(nil)

      {:ok, chan16} = Chat.create_channel(alice_scope, %{name: "channel_16_chars", kind: :public})
      {:ok, chan15} = Chat.create_channel(alice_scope, %{name: "channel_15chars", kind: :public})

      assert {:ok, joined16} = Chat.join_public_room(bob_scope, "channel_16_chars")
      assert joined16.id == chan16.id

      assert {:ok, joined15} = Chat.join_public_room(carol_scope, "#channel_15chars")
      assert joined15.id == chan15.id

      raw16 = "0123456789abcdef"
      assert {:error, :not_found} = Chat.get_member_room(alice_scope, raw16)
      assert {:error, :not_found} = Chat.get_message(alice_scope, raw16)
      assert {:error, :not_found} = Chat.delete_message(alice_scope, raw16)
      assert {:error, :not_found} = Chat.edit_message(alice_scope, raw16, "x")
      assert {:error, :not_found} = Chat.toggle_reaction(alice_scope, raw16, "👍")
      assert {:error, :not_found} = Chat.leave_room(alice_scope, raw16)
      assert {:error, :not_found} = Chat.get_attachment_with_blob(alice_scope, raw16)
      assert {:error, :not_found} = Chat.get_attachment_metadata(alice_scope, raw16)

      refute Message.changeset(%Message{}, %{
               room_id: raw16,
               user_id: alice.id,
               body: "hi",
               origin: :web
             }).valid?

      refute MessageReaction.changeset(%MessageReaction{}, %{
               message_id: raw16,
               user_id: alice.id,
               emoji: "👍"
             }).valid?

      refute MessageAttachment.changeset(
               %MessageAttachment{},
               valid_attachment_attrs(%{room_id: raw16})
             ).valid?

      refute AttachmentBlob.changeset(%AttachmentBlob{}, %{attachment_id: raw16, data: "x"}).valid?
    end

    test "list_messages_page/3 handles deleted before_id cursor via before_inserted_at without duplicating newest page (T5-W6)" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_page_alice")
      alice_scope = Scope.for_user(alice)

      base_dt = DateTime.add(DateTime.utc_now(), -120, :second)

      msgs =
        for i <- 1..60 do
          {:ok, m} = Chat.send_message(alice_scope, general.id, "t5-msg-#{i}", :web)
          ts = DateTime.add(base_dt, i, :second)
          from(x in Message, where: x.id == ^m.id) |> Repo.update_all(set: [inserted_at: ts])
          %{m | inserted_at: ts}
        end

      assert {:ok, %{messages: page1, has_more?: true}} =
               Chat.list_messages_page(alice_scope, general.id, limit: 50)

      oldest_p1 = hd(page1)
      assert oldest_p1.body == "t5-msg-11"

      # Delete cursor message m11 before requesting older page
      assert {:ok, _} = Chat.delete_message(alice_scope, oldest_p1.id)

      # With before_inserted_at fallback, returns m1..m10 cleanly with zero overlap
      assert {:ok, %{messages: page2, has_more?: false}} =
               Chat.list_messages_page(alice_scope, general.id,
                 limit: 50,
                 before_id: oldest_p1.id,
                 before_inserted_at: oldest_p1.inserted_at
               )

      assert Enum.map(page2, & &1.body) == Enum.map(1..10, &"t5-msg-#{&1}")

      assert MapSet.disjoint?(
               MapSet.new(Enum.map(page2, & &1.id)),
               MapSet.new(Enum.map(tl(page1), & &1.id))
             )

      # Without before_inserted_at, missing before_id returns empty (never falls through to newest 50)
      assert {:ok, %{messages: [], has_more?: false}} =
               Chat.list_messages_page(alice_scope, general.id,
                 limit: 50,
                 before_id: oldest_p1.id
               )

      assert length(msgs) == 60
    end

    test "mark_room_read/2 and delete_message/2 broadcast {:room_unread_updated, room_id} (T5-W7)" do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_read_alice")
      bob = create_user!("t5_read_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(alice.id))
      {:ok, m} = Chat.send_message(bob_scope, random.id, "unread in random", :web)

      random_id = random.id
      assert :ok = Chat.mark_room_read(alice_scope, random_id)
      assert_received {:room_unread_updated, ^random_id}

      assert {:ok, _} = Chat.delete_message(bob_scope, m.id)
      assert_received {:room_unread_updated, ^random_id}
      assert general.id != random_id
    end

    test "hydrates reply attachments, sets DM target last_read_at nil, deduplicates default joins, and broadcasts child edits (T5-W10a..d)" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_w10_alice")
      bob = create_user!("t5_w10_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      # T5-W10a: reply_to.attachments preloaded on captionless image reply
      {:ok, img_parent} =
        Chat.send_message(alice_scope, general.id, "", :web,
          attachments: [%{filename: "diagram.png", data: valid_png()}]
        )

      {:ok, img_reply} =
        Chat.send_message(bob_scope, general.id, "nice chart", :web, reply_to_id: img_parent.id)

      assert [%MessageAttachment{filename: "diagram.png"}] = img_reply.reply_to.attachments
      {:ok, loaded_reply} = Chat.get_message(alice_scope, img_reply.id)
      assert [%MessageAttachment{filename: "diagram.png"}] = loaded_reply.reply_to.attachments

      # T5-W10b: brand-new DM target has last_read_at == nil, unread 0 before msg, unread 1 even at same timestamp
      {:ok, dm} = Chat.get_or_create_dm(alice_scope, bob.username)
      bob_dm_membership = Repo.get_by!(RoomMembership, room_id: dm.id, user_id: bob.id)
      assert is_nil(bob_dm_membership.last_read_at)

      dm_before = Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == dm.id))
      assert dm_before.unread_count == 0

      {:ok, first_dm} = Chat.send_message(alice_scope, dm.id, "instant dm", :web)

      from(m in Message, where: m.id == ^first_dm.id)
      |> Repo.update_all(set: [inserted_at: bob_dm_membership.inserted_at])

      dm_after = Enum.find(Chat.list_sidebar_rooms(bob_scope), &(&1.id == dm.id))
      assert dm_after.unread_count == 1

      # T5-W10c: ensure_user_default_memberships broadcasts ONLY on newly inserted memberships
      from(rm in RoomMembership, where: rm.room_id == ^general.id and rm.user_id == ^bob.id)
      |> Repo.delete_all()

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.room_topic(general.id))
      general_id = general.id
      assert :ok = Chat.ensure_user_default_memberships(bob_scope)
      assert_received {:room_members_updated, ^general_id}

      assert :ok = Chat.ensure_user_default_memberships(bob_scope)
      refute_received {:room_members_updated, ^general_id}

      # T5-W10d: editing parent broadcasts {:message_updated, child} with refreshed reply_to.body
      {:ok, text_parent} =
        Chat.send_message(alice_scope, general.id, "original parent text", :web)

      {:ok, text_child} =
        Chat.send_message(bob_scope, general.id, "child reply", :web, reply_to_id: text_parent.id)

      child_id = text_child.id
      parent_id = text_parent.id

      assert {:ok, _edited} = Chat.edit_message(alice_scope, parent_id, "edited parent text")
      assert_received {:message_updated, %Message{id: ^parent_id, body: "edited parent text"}}

      assert_received {:message_updated,
                       %Message{
                         id: ^child_id,
                         reply_to: %Message{id: ^parent_id, body: "edited parent text"}
                       }}
    end

    test "search_messages/3 safely returns [] on invalid UTF-8 and Room rejects invalid UTF-8 topics (T5-W12, T5-W13)" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_fts_alice")
      alice_scope = Scope.for_user(alice)

      assert [] == Chat.search_messages(alice_scope, <<0xFF, 0xFE>>)
      assert [] == Chat.search_messages(alice_scope, <<"hello", 0xFF>>)

      chan_cs =
        Room.channel_changeset(%Room{}, %{
          name: "valid_chan",
          kind: :public,
          topic: <<0xFF, 0xFE>>
        })

      refute chan_cs.valid?
      assert "must be valid UTF-8" in errors_on(chan_cs).topic

      topic_cs = Room.topic_changeset(general, %{topic: <<0xFF, 0xFE>>})
      refute topic_cs.valid?
      assert "must be valid UTF-8" in errors_on(topic_cs).topic
    end
  end
end
