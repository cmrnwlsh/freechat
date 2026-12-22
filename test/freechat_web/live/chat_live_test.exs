defmodule FreechatWeb.ChatLiveTest do
  use FreechatWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.Chat.Emojis
  alias Freechat.Chat.Message
  alias Freechat.Chat.RoomMembership
  alias Freechat.Repo
  alias FreechatWeb.ChatLive.Uploads
  alias FreechatWeb.Presence

  @png_3x2_b64 "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP8zwAFTDAGAwATKQED8NgHhAAAAABJRU5ErkJggg=="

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

  defp valid_png, do: Base.decode64!(@png_3x2_b64, ignore: :whitespace)
  defp valid_jpeg, do: Base.decode64!(@jpeg_sof0_3x2_b64, ignore: :whitespace)
  defp valid_gif, do: Base.decode64!(@gif89a_9x4_b64, ignore: :whitespace)
  defp valid_webp, do: Base.decode64!(@webp_vp8_3x2_b64, ignore: :whitespace)

  defp png_dimension_bomb do
    <<137, 80, 78, 71, 13, 10, 26, 10, 13::32-big, "IHDR", 4097::32-big, 1::32-big, 8, 2, 0, 0, 0,
      0::32>>
  end

  defp extract_mention_candidates(html) do
    [json] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#message-form textarea")
      |> LazyHTML.attribute("data-mention-candidates")

    Jason.decode!(json)
  end

  defp extract_upload_ref(html, filename) do
    [ref] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(
        "#upload-preview-strip button[phx-click='cancel_upload'][aria-label='Remove #{filename}']"
      )
      |> LazyHTML.attribute("phx-value-ref")

    ref
  end

  defp channel_event_msg(topic, ref, type, event, value) do
    %Phoenix.Socket.Message{
      topic: topic,
      event: "event",
      ref: ref,
      payload: %{"type" => type, "event" => event, "value" => value}
    }
  end

  defp channel_submit_msg(topic, ref, body) do
    encoded = Plug.Conn.Query.encode(%{"message" => %{"body" => body}})
    channel_event_msg(topic, ref, "form", "send_message", encoded)
  end

  defp channel_patch_msg(topic, ref, url) do
    %Phoenix.Socket.Message{
      topic: topic,
      event: "live_patch",
      ref: ref,
      payload: %{"url" => url}
    }
  end

  defp send_queued_while_suspended(lv, msgs) do
    on_exit(fn ->
      if Process.alive?(lv.pid), do: :sys.resume(lv.pid)
    end)

    :ok = :sys.suspend(lv.pid)
    Enum.each(msgs, &send(lv.pid, &1))
    :ok = :sys.resume(lv.pid)
    :sys.get_state(lv.pid)
  end

  defp await_mailbox_len(pid, expected_len, deadline_ms) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} when len >= expected_len ->
        :ok

      _ ->
        if System.monotonic_time(:millisecond) < deadline_ms do
          :erlang.yield()
          await_mailbox_len(pid, expected_len, deadline_ms)
        else
          :timeout
        end
    end
  end

  defp create_user!(username) do
    {:ok, user} =
      Accounts.register_user(%{
        username: username,
        display_name: String.capitalize(username),
        password: "supersecretpassword"
      })

    user
  end

  defp backdate_last_read!(user_id, room_id, seconds_ago \\ 120) do
    past = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)

    from(rm in RoomMembership, where: rm.user_id == ^user_id and rm.room_id == ^room_id)
    |> Repo.update_all(set: [last_read_at: past])
  end

  defp sidebar_entry!(scope, room_id) do
    scope
    |> Chat.list_sidebar_rooms()
    |> Enum.find(&(&1.id == room_id))
  end

  test "renders 3-column chat UI, sends/edits/deletes messages, searches via FTS5, and paginates",
       %{conn: conn} do
    [_general, random] = Chat.ensure_default_rooms!()
    alice = create_user!("alice")
    bob = create_user!("bob")
    bob_scope = Scope.for_user(bob)

    # Bob mentions Alice in #random before Alice connects
    {:ok, _} = Chat.send_message(bob_scope, random.id, "hey @alice look at this", :ssh)

    {:ok, lv, html} =
      conn
      |> log_in_user(alice)
      |> live(~p"/")

    assert html =~ "#general"
    assert html =~ "random"
    assert html =~ "@1"
    assert html =~ "@alice"
    assert html =~ "web"

    # Send message via web form, then edit it
    lv
    |> form("#message-form", message: %{body: "hello from liveview"})
    |> render_submit()

    assert render(lv) =~ "hello from liveview"

    [general | _] = Chat.list_sidebar_rooms(Scope.for_user(alice))
    {:ok, [sent_msg]} = Chat.list_messages(Scope.for_user(alice), general.id)

    lv |> element("#edit-msg-#{sent_msg.id}") |> render_click()

    lv
    |> form("#edit-message-form", edit: %{body: "edited from liveview"})
    |> render_submit()

    rendered_after_edit = render(lv)
    assert rendered_after_edit =~ "edited from liveview"
    assert rendered_after_edit =~ "(edited)"

    # Simulate Bob typing and sending an SSH message into #general
    :ok = Chat.broadcast_typing(bob_scope, general.id)
    assert render(lv) =~ "@bob is typing..."

    {:ok, _ssh_msg} = Chat.send_message(bob_scope, general.id, "hi from ssh client", :ssh)
    rendered = render(lv)
    assert rendered =~ "hi from ssh client"
    assert rendered =~ "ssh"

    # Search messages via FTS5 modal
    lv |> element("#open-search-btn") |> render_click()
    lv |> form("#search-messages-form", search: %{query: "edited"}) |> render_submit()
    assert render(lv) =~ "#general"
    lv |> element("#chat-modal button[phx-click=close_modal]") |> render_click()
  end

  test "supports channel creation, members modal, leaving channel, pagination, and deletes", %{
    conn: conn
  } do
    [general, _random] = Chat.ensure_default_rooms!()
    alice = create_user!("alice")
    bob = create_user!("bob")
    alice_scope = Scope.for_user(alice)
    bob_scope = Scope.for_user(bob)

    # Create > 50 messages to verify pagination button
    for i <- 1..55 do
      {:ok, _} = Chat.send_message(alice_scope, general.id, "hist-#{i}", :web)
    end

    {:ok, lv, html} =
      conn
      |> log_in_user(alice)
      |> live(~p"/")

    assert html =~ "Load older messages"
    refute html =~ ">hist-1<"
    lv |> element("#load-older-btn") |> render_click()
    assert render(lv) =~ "hist-1"

    # Search modal & jump to room
    lv |> element("#open-search-btn") |> render_click()
    lv |> form("#search-messages-form", search: %{query: "hist-55"}) |> render_submit()
    search_html = render(lv)
    assert search_html =~ "hist-55"
    lv |> element("#search-results button") |> render_click()

    # Create a private channel via modal
    lv |> element("#new-channel-btn") |> render_click()

    lv
    |> form("#new-channel-form",
      channel: %{name: "vip-room", topic: "Private planning", kind: "private"}
    )
    |> render_submit()

    assert render(lv) =~ "vip-room"
    assert render(lv) =~ "private"

    # Invite Bob, inspect Members modal, send + delete a message, and leave vip-room
    lv |> element("#invite-member-btn") |> render_click()
    lv |> form("#invite-member-form", invite: %{username: "bob"}) |> render_submit()
    assert render(lv) =~ "Invited @bob"

    lv |> element("#open-members-btn") |> render_click()
    members_html = render(lv)
    assert members_html =~ "@alice"
    assert members_html =~ "@bob"
    assert members_html =~ "owner"
    lv |> element("#chat-modal button[phx-click=close_modal]") |> render_click()

    lv |> form("#message-form", message: %{body: "temp message"}) |> render_submit()
    vip_entry = Enum.find(Chat.list_sidebar_rooms(alice_scope), &(&1.name == "vip-room"))
    {:ok, [temp_msg]} = Chat.list_messages(alice_scope, vip_entry.id)
    lv |> element("#delete-msg-#{temp_msg.id}") |> render_click()
    assert has_element?(lv, "#confirm-delete-msg-#{temp_msg.id}")
    assert render(lv) =~ "temp message"
    lv |> element("#confirm-delete-msg-#{temp_msg.id}") |> render_click()
    refute render(lv) =~ "temp message"

    lv |> element("#leave-room-btn") |> render_click()
    assert render(lv) =~ "#general"
    assert Enum.any?(Chat.list_sidebar_rooms(bob_scope), &(&1.name == "vip-room"))
  end

  test "formats Markdown/mentions safely and toggles mobile nav and users drawers", %{conn: conn} do
    Chat.ensure_default_rooms!()
    alice = create_user!("alice")

    {:ok, lv, html} =
      conn
      |> log_in_user(alice)
      |> live(~p"/")

    assert html =~ ~s(phx-hook="GlobalShortcuts")

    lv
    |> form("#message-form",
      message: %{body: "Hello **team** and `alice` @alice <script>alert(1)</script>"}
    )
    |> render_submit()

    rendered = render(lv)
    assert rendered =~ ~s(whitespace-pre-wrap break-words">Hello <strong)
    assert rendered =~ ~s(<strong class="font-semibold text-white">team</strong>)

    assert rendered =~
             ~s(<code class="rounded bg-zinc-800/90 px-1.5 py-0.5 font-mono text-xs text-emerald-300">alice</code>)

    assert rendered =~ "@alice"
    assert rendered =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute rendered =~ "<script>alert(1)</script>"

    # Open & close mobile nav drawer
    refute has_element?(lv, "#mobile-drawer-backdrop")
    lv |> element("#mobile-nav-btn") |> render_click()
    assert has_element?(lv, "#mobile-drawer-backdrop")
    lv |> element("#close-nav-drawer-btn") |> render_click()
    refute has_element?(lv, "#mobile-drawer-backdrop")

    # Open & close mobile users drawer via backdrop / Escape close_overlays
    lv |> element("#mobile-users-btn") |> render_click()
    assert has_element?(lv, "#mobile-drawer-backdrop")
    lv |> element("#mobile-drawer-backdrop") |> render_click()
    refute has_element?(lv, "#mobile-drawer-backdrop")
  end

  test "pins chat workspace and composer footer to the mobile viewport", %{conn: conn} do
    Chat.ensure_default_rooms!()
    alice = create_user!("alice")

    {:ok, lv, html} =
      conn
      |> log_in_user(alice)
      |> live(~p"/")

    assert has_element?(lv, "#chat-workspace.fixed.inset-0")
    refute html =~ "h-screen"

    assert has_element?(
             lv,
             "#messages-scroll-container.min-h-0.overflow-y-auto.overscroll-contain"
           )

    assert has_element?(lv, "footer.shrink-0.pb-safe")
    assert has_element?(lv, "#message-form textarea.min-w-0")
  end

  describe "F11: component decomposition and pinned DOM contracts" do
    test "renders extracted ChatComponents and MessageComponents with all pinned IDs and hooks",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)
      {:ok, msg} = Chat.send_message(alice_scope, general.id, "component check", :web)

      {:ok, lv, html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      assert has_element?(lv, "#chat-workspace[phx-hook='GlobalShortcuts']")
      assert has_element?(lv, "#tab-visibility-tracker[phx-hook='TabVisibility']")
      assert has_element?(lv, "#browser-notifications-btn[phx-hook='BrowserNotifications']")
      assert has_element?(lv, "#messages-scroll-container[phx-hook='ChatScroll']")
      assert has_element?(lv, "#messages-timeline[phx-update='stream']")
      assert has_element?(lv, "#messages-#{msg.id}")
      assert has_element?(lv, "#react-btn-#{msg.id}")
      assert has_element?(lv, "#reply-msg-#{msg.id}")
      assert has_element?(lv, "#edit-msg-#{msg.id}")
      assert has_element?(lv, "#delete-msg-#{msg.id}")
      assert has_element?(lv, "#message-form textarea.min-w-0")
      assert has_element?(lv, "#sidebar-room-#{general.id}")
      assert has_element?(lv, "#presence-user-#{alice.id}")
      refute html =~ "opacity-0"
    end
  end

  describe "F12: message reactions UI" do
    test "toggles grouped emoji pills, highlights own reactions, shows voter tooltips, and uses picker",
         %{conn: conn} do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      bob_scope = Scope.for_user(bob)

      {:ok, msg} = Chat.send_message(bob_scope, general.id, "react to this", :web)
      {:ok, other_msg} = Chat.send_message(bob_scope, random.id, "other room msg", :web)

      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      # Open quick-reaction picker and verify palette from Emojis.quick_reactions/0
      refute has_element?(lv, "#reaction-picker-#{msg.id}")
      lv |> element("#react-btn-#{msg.id}") |> render_click()
      assert has_element?(lv, "#reaction-picker-#{msg.id}")

      picker_html = render(lv)

      for emoji <- Emojis.quick_reactions() do
        assert picker_html =~ emoji
      end

      # Pick thumbs-up from picker -> adds reaction and closes picker
      lv
      |> element("#reaction-picker-#{msg.id} button[phx-value-emoji='👍']")
      |> render_click()

      refute has_element?(lv, "#reaction-picker-#{msg.id}")

      assert has_element?(
               lv,
               "#messages-#{msg.id} button[data-role='reaction-pill'][data-emoji='👍'][data-reacted='true']",
               "1"
             )

      assert render(lv) =~ ~s(title="@alice")

      # Bob reacts via PubSub -> live updates to count 2 with both voters
      {:ok, _updated, :added} = Chat.toggle_reaction(bob_scope, msg.id, "👍")
      rendered = render(lv)

      assert has_element?(
               lv,
               "#messages-#{msg.id} button[data-role='reaction-pill'][data-emoji='👍'][data-reacted='true']",
               "2"
             )

      assert rendered =~ ~s(title="@alice, @bob")

      # Alice clicks pill to toggle off -> count drops to 1 and own highlight removed
      lv
      |> element("#messages-#{msg.id} button[data-role='reaction-pill'][data-emoji='👍']")
      |> render_click()

      assert has_element?(
               lv,
               "#messages-#{msg.id} button[data-role='reaction-pill'][data-emoji='👍'][data-reacted='false']",
               "1"
             )

      assert render(lv) =~ ~s(title="@bob")

      # Opening picker and dismissing via Esc (close_overlays) or toggle closes cleanly
      lv |> element("#react-btn-#{msg.id}") |> render_click()
      assert has_element?(lv, "#reaction-picker-#{msg.id}")
      render_hook(lv, "close_overlays", %{})
      refute has_element?(lv, "#reaction-picker-#{msg.id}")

      lv |> element("#react-btn-#{msg.id}") |> render_click()
      assert has_element?(lv, "#reaction-picker-#{msg.id}")
      lv |> element("#react-btn-#{msg.id}") |> render_click()
      refute has_element?(lv, "#reaction-picker-#{msg.id}")

      # Cross-room IDOR: cannot toggle reaction on a message in #random while viewing #general
      render_hook(lv, "toggle_reaction", %{"id" => other_msg.id, "emoji" => "👍"})
      {:ok, reloaded_other} = Chat.get_message(bob_scope, other_msg.id)
      assert reloaded_other.reaction_summaries == []
    end

    test "preserves 'New messages' divider across live reaction updates and surfaces reaction cap error",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      bob_scope = Scope.for_user(bob)

      backdate_last_read!(alice.id, general.id)
      {:ok, msg1} = Chat.send_message(bob_scope, general.id, "unread message", :web)

      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      assert has_element?(lv, "#messages-#{msg1.id} #unread-divider-#{msg1.id}", "New messages")

      {:ok, _updated, :added} = Chat.toggle_reaction(bob_scope, msg1.id, "fire")
      _ = render(lv)

      assert has_element?(
               lv,
               "#messages-#{msg1.id} button[data-role='reaction-pill'][data-emoji='🔥']",
               "1"
             )

      assert has_element?(lv, "#messages-#{msg1.id} #unread-divider-#{msg1.id}", "New messages")

      # Fill remaining 19 distinct emojis so msg1 hits the 20-emoji cap, then attempt a 21st
      extra_emojis = [
        "👍",
        "❤️",
        "😂",
        "🎉",
        "👀",
        "🚀",
        "💯",
        "✅",
        "🤔",
        "👏",
        "😎",
        "🥳",
        "🙏",
        "⚡",
        "🌟",
        "💡",
        "🎯",
        "🫶",
        "✨"
      ]

      for emoji <- extra_emojis do
        {:ok, _, :added} = Chat.toggle_reaction(bob_scope, msg1.id, emoji)
      end

      render_hook(lv, "toggle_reaction", %{"id" => msg1.id, "emoji" => "🍕"})
      assert render(lv) =~ "Maximum number of unique reactions reached"
    end
  end

  describe "F13: threaded/quoted replies UI" do
    test "allows non-author members to reply with banner, cancel/Esc/room-switch reset, and quote bar",
         %{conn: conn} do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, parent} = Chat.send_message(bob_scope, general.id, "parent message body", :web)
      {:ok, foreign} = Chat.send_message(bob_scope, random.id, "random room message", :web)

      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      # Non-author sees Reply button and can open/cancel banner
      assert has_element?(lv, "#reply-msg-#{parent.id}")
      lv |> element("#reply-msg-#{parent.id}") |> render_click()
      assert has_element?(lv, "#reply-banner", "parent message body")
      lv |> element("#cancel-reply-btn") |> render_click()
      refute has_element?(lv, "#reply-banner")

      # Esc (close_overlays) clears reply banner
      lv |> element("#reply-msg-#{parent.id}") |> render_click()
      assert has_element?(lv, "#reply-banner")
      render_hook(lv, "close_overlays", %{})
      refute has_element?(lv, "#reply-banner")

      # Cross-room start_reply IDOR is ignored
      render_hook(lv, "start_reply", %{"id" => foreign.id})
      refute has_element?(lv, "#reply-banner")

      # Switching rooms clears reply banner
      lv |> element("#reply-msg-#{parent.id}") |> render_click()
      assert has_element?(lv, "#reply-banner")
      lv |> element("#sidebar-room-#{random.id} a") |> render_click()
      refute has_element?(lv, "#reply-banner")

      # Switch back to #general, start reply, and submit threaded message
      lv |> element("#sidebar-room-#{general.id} a") |> render_click()
      lv |> element("#reply-msg-#{parent.id}") |> render_click()

      lv
      |> form("#message-form", message: %{body: "my threaded reply"})
      |> render_submit()

      refute has_element?(lv, "#reply-banner")

      {:ok, messages} = Chat.list_messages(alice_scope, general.id)
      reply = Enum.find(messages, &(&1.body == "my threaded reply"))
      assert reply.reply_to_id == parent.id

      assert has_element?(
               lv,
               "#messages-#{reply.id} button[data-role='reply-quote'][data-jump-target='messages-#{parent.id}']",
               "parent message body"
             )
    end

    test "renders captionless-image reply fallback and live-updates quote bar when parent is deleted",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, img_msg} =
        Chat.send_message(bob_scope, general.id, "", :web,
          attachments: [%{filename: "diagram.png", data: valid_png()}]
        )

      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      lv |> element("#reply-msg-#{img_msg.id}") |> render_click()
      assert has_element?(lv, "#reply-banner", "[Image] diagram.png")

      lv
      |> form("#message-form", message: %{body: "nice diagram"})
      |> render_submit()

      {:ok, messages} = Chat.list_messages(alice_scope, general.id)
      reply = Enum.find(messages, &(&1.body == "nice diagram"))

      assert has_element?(
               lv,
               "#messages-#{reply.id} button[data-role='reply-quote'][data-jump-target='messages-#{img_msg.id}']",
               "[Image]"
             )

      # Deleting parent message live-updates child reply quote bar to deleted state
      {:ok, _deleted} = Chat.delete_message(bob_scope, img_msg.id)
      _ = render(lv)

      refute has_element?(lv, "#messages-#{img_msg.id}")

      assert has_element?(
               lv,
               "#messages-#{reply.id} [data-role='reply-quote-deleted']",
               "Original message deleted"
             )

      refute has_element?(
               lv,
               "#messages-#{reply.id} button[data-jump-target='messages-#{img_msg.id}']"
             )
    end

    test "supports replying and editing paginated older messages and clears banner if parent deleted",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, oldest_bob} = Chat.send_message(bob_scope, general.id, "oldest-bob", :web)
      {:ok, oldest_alice} = Chat.send_message(alice_scope, general.id, "oldest-alice", :web)

      for i <- 1..52 do
        {:ok, _} = Chat.send_message(alice_scope, general.id, "filler-#{i}", :web)
      end

      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      lv |> element("#load-older-btn") |> render_click()
      assert has_element?(lv, "#messages-#{oldest_bob.id}")

      # Edit paginated older own message via Chat.get_message/2
      lv |> element("#edit-msg-#{oldest_alice.id}") |> render_click()
      lv |> form("#edit-message-form", edit: %{body: "oldest-alice-edited"}) |> render_submit()
      assert has_element?(lv, "#messages-#{oldest_alice.id}", "oldest-alice-edited")

      # Reply to paginated older message
      lv |> element("#reply-msg-#{oldest_bob.id}") |> render_click()
      assert has_element?(lv, "#reply-banner", "oldest-bob")
      lv |> form("#message-form", message: %{body: "reply to oldest"}) |> render_submit()
      assert render(lv) =~ "reply to oldest"

      # If parent is deleted while reply banner is active, banner clears cleanly via PubSub
      lv |> element("#reply-msg-#{oldest_bob.id}") |> render_click()
      assert has_element?(lv, "#reply-banner")
      {:ok, _} = Chat.delete_message(bob_scope, oldest_bob.id)
      _ = render(lv)
      refute has_element?(lv, "#reply-banner")

      # If parent disappears right before submit (race), :invalid_reply_target clears banner & preserves draft
      {:ok, doomed} = Chat.send_message(bob_scope, general.id, "about to vanish", :web)
      _ = render(lv)
      lv |> element("#reply-msg-#{doomed.id}") |> render_click()
      assert has_element?(lv, "#reply-banner", "about to vanish")

      from(m in Message, where: m.id == ^doomed.id) |> Repo.delete_all()

      lv |> form("#message-form", message: %{body: "preserved reply draft"}) |> render_submit()
      refute has_element?(lv, "#reply-banner")
      rendered = render(lv)
      assert rendered =~ "The message you were replying to was deleted."
      assert has_element?(lv, "#message-form textarea", "preserved reply draft")
    end
  end

  describe "F14: unread title, sidebar badges, TabVisibility, and New messages divider" do
    test "updates dynamic page title and numeric sidebar unread badges across rooms", %{
      conn: conn
    } do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      bob_scope = Scope.for_user(bob)

      backdate_last_read!(alice.id, random.id)
      {:ok, _} = Chat.send_message(bob_scope, random.id, "first random msg", :web)
      {:ok, _} = Chat.send_message(bob_scope, random.id, "ping @alice in random", :web)

      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      assert page_title(lv) == "(2) #general · Freechat"
      assert has_element?(lv, "#sidebar-room-#{random.id} [data-role='unread-badge']", "2")
      assert has_element?(lv, "#sidebar-room-#{random.id}", "@1")

      # Switching to #random marks it read and clears title prefix + badge
      lv |> element("#sidebar-room-#{random.id} a") |> render_click()
      assert page_title(lv) == "#random"
      refute has_element?(lv, "#sidebar-room-#{random.id} [data-role='unread-badge']")

      # Switching back to #general stays clean
      lv |> element("#sidebar-room-#{general.id} a") |> render_click()
      assert page_title(lv) == "#general"
    end

    test "does not clear last_read_at or unread_count on HTTP dead render before LiveView connects",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      backdate_last_read!(alice.id, general.id)
      {:ok, m1} = Chat.send_message(bob_scope, general.id, "unread before dead render", :web)

      before_entry = sidebar_entry!(alice_scope, general.id)
      assert before_entry.unread_count == 1

      authed_conn = log_in_user(conn, alice)
      dead_conn = get(authed_conn, ~p"/")
      assert html_response(dead_conn, 200) =~ "#general"

      after_dead = sidebar_entry!(alice_scope, general.id)
      assert after_dead.unread_count == 1
      assert after_dead.last_read_at == before_entry.last_read_at

      {:ok, lv, _html} = live(authed_conn, ~p"/")
      assert has_element?(lv, "#messages-#{m1.id} #unread-divider-#{m1.id}", "New messages")
      assert sidebar_entry!(alice_scope, general.id).unread_count == 0
    end

    test "protects unread state when tab is hidden on connect or after toggle, and marks read on return",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      backdate_last_read!(alice.id, general.id)
      {:ok, initial_unread} = Chat.send_message(bob_scope, general.id, "while unopened", :web)

      # Connecting in a background tab preserves unread count until tab becomes visible
      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> put_connect_params(%{"tab_visible" => false})
        |> live(~p"/")

      assert page_title(lv) == "(1) #general · Freechat"
      assert sidebar_entry!(alice_scope, general.id).unread_count == 1

      assert has_element?(
               lv,
               "#messages-#{initial_unread.id} #unread-divider-#{initial_unread.id}",
               "New messages"
             )

      render_hook(lv, "tab_visibility", %{"visible" => true})
      assert page_title(lv) == "#general"
      assert sidebar_entry!(alice_scope, general.id).unread_count == 0

      assert has_element?(
               lv,
               "#messages-#{initial_unread.id} #unread-divider-#{initial_unread.id}"
             )

      # Sending a message dismisses the unread divider cleanly
      lv |> form("#message-form", message: %{body: "acknowledged"}) |> render_submit()
      refute has_element?(lv, "#unread-divider-#{initial_unread.id}")

      # Now hide tab again and receive two incoming messages
      render_hook(lv, "tab_visibility", %{"visible" => false})
      {:ok, m1} = Chat.send_message(bob_scope, general.id, "hidden one", :web)
      {:ok, m2} = Chat.send_message(bob_scope, general.id, "hidden two", :web)
      _ = render(lv)

      assert page_title(lv) == "(2) #general"
      assert sidebar_entry!(alice_scope, general.id).unread_count == 2
      assert has_element?(lv, "#messages-#{m1.id} #unread-divider-#{m1.id}", "New messages")
      refute has_element?(lv, "#unread-divider-#{m2.id}")

      # Returning visible marks room read while keeping divider anchored on m1 until user replies
      render_hook(lv, "tab_visibility", %{"visible" => true})
      assert page_title(lv) == "#general"
      assert sidebar_entry!(alice_scope, general.id).unread_count == 0
      assert has_element?(lv, "#messages-#{m1.id} #unread-divider-#{m1.id}", "New messages")

      lv |> form("#message-form", message: %{body: "caught up"}) |> render_submit()
      refute has_element?(lv, "#unread-divider-#{m1.id}")
    end

    test "never renders 'New messages' divider when 0 unread or only own messages exist", %{
      conn: conn
    } do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)

      backdate_last_read!(alice.id, general.id)
      {:ok, _own} = Chat.send_message(alice_scope, general.id, "my own message", :web)

      {:ok, lv, html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      refute html =~ "New messages"

      render_hook(lv, "tab_visibility", %{"visible" => false})
      {:ok, _ssh_own} = Chat.send_message(alice_scope, general.id, "my ssh message", :ssh)
      refute render(lv) =~ "New messages"
    end
  end

  describe "F15: browser notifications and jump_to_room" do
    test "pushes browser_notify on DM, mention, and reply only when inactive or hidden and not self",
         %{conn: conn} do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, alice_random_msg} =
        Chat.send_message(alice_scope, random.id, "question in random", :web)

      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      assert has_element?(lv, "#browser-notifications-btn[phx-hook='BrowserNotifications']")

      # 1. Active room + visible tab -> suppressed
      {:ok, _} = Chat.send_message(bob_scope, general.id, "hey @alice right here", :web)
      _ = render(lv)
      refute_push_event(lv, "browser_notify", %{})

      # 2. Inactive room @mention -> pushed
      {:ok, _} = Chat.send_message(bob_scope, random.id, "hey @alice over in random", :web)
      random_id = random.id

      assert_push_event(lv, "browser_notify", %{
        room_id: ^random_id,
        reason: :mention,
        sender_username: "bob"
      })

      # 3. Inactive room DM -> pushed
      {:ok, dm_room} = Chat.get_or_create_dm(bob_scope, alice.username)
      {:ok, _} = Chat.send_message(bob_scope, dm_room.id, "secret dm", :web)
      dm_id = dm_room.id

      assert_push_event(lv, "browser_notify", %{
        room_id: ^dm_id,
        reason: :dm,
        room_kind: :dm
      })

      # 4. Inactive room reply (without explicit @mention) -> pushed
      {:ok, _} =
        Chat.send_message(bob_scope, random.id, "answering your thread", :web,
          reply_to_id: alice_random_msg.id
        )

      assert_push_event(lv, "browser_notify", %{
        room_id: ^random_id,
        reason: :reply,
        sender_username: "bob"
      })

      # 5. Active room + hidden tab -> pushed
      render_hook(lv, "tab_visibility", %{"visible" => false})
      {:ok, _} = Chat.send_message(bob_scope, general.id, "ping @alice while hidden", :web)
      general_id = general.id

      assert_push_event(lv, "browser_notify", %{
        room_id: ^general_id,
        reason: :mention
      })

      # 6. Own message (both real and synthetic notification) -> suppressed
      {:ok, _} = Chat.send_message(alice_scope, random.id, "note to @alice", :ssh)

      send(
        lv.pid,
        {:user_notification,
         %{
           room_id: random.id,
           room_kind: :public,
           room_label: "#random",
           message_id: alice_random_msg.id,
           sender_id: alice.id,
           sender_username: alice.username,
           sender_display_name: alice.display_name,
           body_preview: "self ping",
           reason: :mention
         }}
      )

      _ = render(lv)
      refute_push_event(lv, "browser_notify", %{})
    end

    test "jump_to_room navigates member rooms (room_id and room-id) and ignores unauthorized or malformed IDs",
         %{conn: conn} do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      bob_scope = Scope.for_user(bob)

      {:ok, secret_club} =
        Chat.create_channel(bob_scope, %{name: "secret-club", topic: "VIP", kind: "private"})

      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      render_hook(lv, "jump_to_room", %{"room_id" => random.id})
      assert_patch(lv, ~p"/rooms/#{random.id}")

      render_hook(lv, "jump_to_room", %{"room-id" => general.id})
      assert_patch(lv, ~p"/rooms/#{general.id}")

      for bad_payload <- [
            %{"room_id" => secret_club.id},
            %{"room-id" => secret_club.id},
            %{"room_id" => "not-a-uuid"},
            %{"room_id" => "../settings"},
            %{"room_id" => nil},
            %{"room_id" => %{"nested" => "map"}},
            %{}
          ] do
        render_hook(lv, "jump_to_room", bad_payload)
        assert Process.alive?(lv.pid)
        assert page_title(lv) =~ "#general"
      end
    end
  end

  describe "F16: live profile, status display/sync, and room members sync" do
    test "displays display_name and status across sidebar footer, presence, and Members modal and syncs live",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, alice} =
        Accounts.update_user_profile(alice_scope, %{
          display_name: "Alice Initial",
          status: "Coffee break"
        })

      {:ok, bob} =
        Accounts.update_user_profile(bob_scope, %{
          display_name: "Bob Builder",
          status: "On call"
        })

      alice_scope = Scope.for_user(alice)
      {:ok, bob_msg} = Chat.send_message(bob_scope, general.id, "profile thread", :web)

      {:ok, lv_alice, _html} = conn |> log_in_user(alice) |> live(~p"/")
      {:ok, lv_bob, _html} = build_conn() |> log_in_user(bob) |> live(~p"/")
      _ = render(lv_alice)
      _ = render(lv_bob)

      # Verify initial display_name and status in sidebar footer, presence sidebar, and Members modal
      assert has_element?(lv_alice, "#sidebar-user-footer", "Alice Initial")
      assert has_element?(lv_alice, "#sidebar-user-footer", "Coffee break")
      assert has_element?(lv_alice, "#presence-user-#{alice.id}", "Alice Initial")
      assert has_element?(lv_alice, "#presence-user-#{alice.id}", "Coffee break")
      assert has_element?(lv_alice, "#presence-user-#{bob.id}", "Bob Builder")
      assert has_element?(lv_alice, "#presence-user-#{bob.id}", "On call")

      lv_bob |> element("#open-members-btn") |> render_click()
      assert has_element?(lv_bob, "#chat-modal", "Alice Initial")
      assert has_element?(lv_bob, "#chat-modal", "Coffee break")

      # Alice starts drafting a message and replying so we verify transient state preservation
      lv_alice |> element("#reply-msg-#{bob_msg.id}") |> render_click()

      lv_alice
      |> form("#message-form", message: %{body: "draft text"})
      |> render_change()

      # Update Alice's profile -> syncs live to Alice, Bob, and Presence metadata
      {:ok, updated_alice} =
        Accounts.update_user_profile(alice_scope, %{
          display_name: "Alice Prime",
          status: "Shipping M3"
        })

      _ = render(lv_alice)
      bob_html = render(lv_bob)

      assert has_element?(lv_alice, "#sidebar-user-footer", "Alice Prime")
      assert has_element?(lv_alice, "#sidebar-user-footer", "Shipping M3")
      assert has_element?(lv_alice, "#presence-user-#{alice.id}", "Alice Prime")
      assert has_element?(lv_alice, "#presence-user-#{alice.id}", "Shipping M3")
      assert has_element?(lv_alice, "#reply-banner", "profile thread")
      assert has_element?(lv_alice, "#message-form textarea", "draft text")

      assert has_element?(lv_bob, "#presence-user-#{alice.id}", "Alice Prime")
      assert has_element?(lv_bob, "#presence-user-#{alice.id}", "Shipping M3")
      assert bob_html =~ "Alice Prime"
      assert bob_html =~ "Shipping M3"

      alice_presence = Enum.find(Presence.list_online_users(), &(&1.user_id == alice.id))
      assert alice_presence.display_name == "Alice Prime"
      assert alice_presence.status == "Shipping M3"

      # Stale out-of-order profile update is rejected for both self and other users
      stale_alice = %{
        updated_alice
        | display_name: "Stale Alice",
          status: "Stale Status",
          updated_at: DateTime.add(updated_alice.updated_at, -30, :second)
      }

      send(lv_alice.pid, {:user_profile_updated, stale_alice})
      send(lv_bob.pid, {:user_profile_updated, stale_alice})

      refute render(lv_alice) =~ "Stale Alice"
      refute render(lv_bob) =~ "Stale Alice"
      assert has_element?(lv_alice, "#sidebar-user-footer", "Alice Prime")
      assert has_element?(lv_bob, "#chat-modal", "Alice Prime")
    end

    test "live-syncs Members modal on {:room_members_updated, room_id}", %{conn: conn} do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, team} =
        Chat.create_channel(alice_scope, %{name: "team", topic: "Sync test", kind: "public"})

      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/rooms/#{team.id}")

      lv |> element("#open-members-btn") |> render_click()
      assert has_element?(lv, "#chat-modal", "@alice")
      refute has_element?(lv, "#chat-modal", "@bob")

      {:ok, _joined} = Chat.join_public_room(bob_scope, team.id)
      _ = render(lv)
      assert has_element?(lv, "#chat-modal", "@bob")
    end

    test "refreshes message stream on owner promotion via {:room_members_updated, room_id} while preserving UI state",
         %{conn: conn} do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, team} =
        Chat.create_channel(alice_scope, %{name: "owner-promo", topic: "Promo", kind: "public"})

      {:ok, _joined} = Chat.join_public_room(bob_scope, team.id)
      backdate_last_read!(bob.id, team.id)
      {:ok, alice_msg} = Chat.send_message(alice_scope, team.id, "alice owned message", :web)

      {:ok, lv_bob, _html} = conn |> log_in_user(bob) |> live(~p"/rooms/#{team.id}")

      refute has_element?(lv_bob, "#delete-msg-#{alice_msg.id}")

      assert has_element?(
               lv_bob,
               "#messages-#{alice_msg.id} #unread-divider-#{alice_msg.id}",
               "New messages"
             )

      lv_bob |> element("#reply-msg-#{alice_msg.id}") |> render_click()

      lv_bob
      |> form("#message-form", message: %{body: "preserved promo draft"})
      |> render_change()

      lv_bob |> element("#open-members-btn") |> render_click()
      assert has_element?(lv_bob, "#chat-modal", "@alice")

      # Alice leaves -> Bob is promoted to :owner and stream refreshes in place
      :ok = Chat.leave_room(alice_scope, team.id)
      _ = render(lv_bob)

      assert has_element?(lv_bob, "#delete-msg-#{alice_msg.id}")

      assert has_element?(
               lv_bob,
               "#messages-#{alice_msg.id} #unread-divider-#{alice_msg.id}",
               "New messages"
             )

      assert has_element?(lv_bob, "#reply-banner", "alice owned message")
      assert has_element?(lv_bob, "#message-form textarea", "preserved promo draft")
      assert has_element?(lv_bob, "#chat-modal", "@bob")
      assert has_element?(lv_bob, "#chat-modal", "owner")
      refute has_element?(lv_bob, "#chat-modal", "@alice")

      # Newly promoted owner can immediately delete Alice's pre-existing message via two-step confirm
      lv_bob |> element("#chat-modal button[phx-click=close_modal]") |> render_click()
      lv_bob |> element("#delete-msg-#{alice_msg.id}") |> render_click()
      assert has_element?(lv_bob, "#confirm-delete-msg-#{alice_msg.id}")
      assert has_element?(lv_bob, "#messages-#{alice_msg.id}")
      lv_bob |> element("#confirm-delete-msg-#{alice_msg.id}") |> render_click()
      refute has_element?(lv_bob, "#messages-#{alice_msg.id}")
    end

    test "rejects stale -1us profile update for former-member message author in reply banner and presence",
         %{conn: conn} do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, club} =
        Chat.create_channel(alice_scope, %{name: "club", topic: "Private", kind: "private"})

      {:ok, _, _} = Chat.invite_to_room(alice_scope, club.id, bob.username)

      {:ok, bob_v2} =
        Accounts.update_user_profile(bob_scope, %{
          display_name: "Bob Fresh",
          status: "Fresh Status"
        })

      bob_v2_scope = Scope.for_user(bob_v2)
      {:ok, bob_msg} = Chat.send_message(bob_v2_scope, club.id, "goodbye from bob", :web)
      :ok = Chat.leave_room(bob_v2_scope, club.id)

      {:ok, _lv_bob, _html} = build_conn() |> log_in_user(bob_v2) |> live(~p"/")
      {:ok, lv_alice, _html} = conn |> log_in_user(alice) |> live(~p"/rooms/#{club.id}")

      lv_alice |> element("#reply-msg-#{bob_msg.id}") |> render_click()
      assert has_element?(lv_alice, "#reply-banner", "Bob Fresh")
      assert has_element?(lv_alice, "#presence-user-#{bob.id}", "Bob Fresh")
      assert has_element?(lv_alice, "#presence-user-#{bob.id}", "Fresh Status")

      stale_bob = %{
        bob_v2
        | display_name: "Stale Former Member",
          status: "Stale Former Status",
          updated_at: DateTime.add(bob_v2.updated_at, -1, :microsecond)
      }

      send(lv_alice.pid, {:user_profile_updated, stale_bob})
      _ = render(lv_alice)

      refute has_element?(lv_alice, "#reply-banner", "Stale Former Member")
      refute has_element?(lv_alice, "#presence-user-#{bob.id}", "Stale Former Member")
      refute has_element?(lv_alice, "#presence-user-#{bob.id}", "Stale Former Status")
      assert has_element?(lv_alice, "#reply-banner", "Bob Fresh")
      assert has_element?(lv_alice, "#presence-user-#{bob.id}", "Bob Fresh")

      # Genuinely newer profile update is still accepted across both surfaces
      {:ok, bob_v3} =
        Accounts.update_user_profile(bob_v2_scope, %{
          display_name: "Bob Newer",
          status: "Newer Status"
        })

      send(lv_alice.pid, {:user_profile_updated, bob_v3})
      _ = render(lv_alice)

      assert has_element?(lv_alice, "#reply-banner", "Bob Newer")
      assert has_element?(lv_alice, "#presence-user-#{bob.id}", "Bob Newer")
      assert has_element?(lv_alice, "#presence-user-#{bob.id}", "Newer Status")
    end
  end

  describe "security and malformed-payload resilience" do
    test "survives malformed, non-binary, and nested-map payloads on all LiveView events", %{
      conn: conn
    } do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")

      {:ok, lv, _html} =
        conn
        |> log_in_user(alice)
        |> live(~p"/")

      bad_events = [
        {"toggle_reaction", %{}},
        {"toggle_reaction", %{"id" => nil, "emoji" => "👍"}},
        {"toggle_reaction", %{"id" => %{"a" => "b"}, "emoji" => %{"c" => "d"}}},
        {"toggle_reaction", %{"message-id" => 123, "emoji" => ["👍"]}},
        {"toggle_reaction_picker", %{"id" => %{"a" => "b"}}},
        {"toggle_reaction_picker", %{}},
        {"start_reply", %{"id" => nil}},
        {"start_reply", %{"id" => ["x"]}},
        {"start_reply", %{"id" => %{"a" => "b"}}},
        {"cancel_reply", %{"unexpected" => [1, 2]}},
        {"tab_visibility", %{"visible" => "true"}},
        {"tab_visibility", %{"visible" => 1}},
        {"tab_visibility", %{"visible" => %{"a" => 1}}},
        {"tab_visibility", %{}},
        {"jump_to_room", %{"room_id" => %{"a" => "b"}}},
        {"jump_to_room", %{"room-id" => ["x"]}},
        {"send_message", %{"message" => %{"body" => %{"a" => "b"}}}},
        {"send_message", %{}},
        {"typing", %{"message" => %{"body" => 123}}},
        {"start_edit_message", %{"id" => %{"a" => "b"}}},
        {"save_edit_message", %{"edit" => %{"body" => %{"a" => "b"}}}},
        {"delete_message", %{"id" => ["x"]}},
        {"open_modal", %{"modal" => %{"a" => "b"}}},
        {"toggle_drawer", %{"drawer" => 123}},
        {"search_messages", %{"search" => %{"query" => %{"a" => 1}}}},
        {"close_overlays", %{"extra" => "ignored"}}
      ]

      for {event, payload} <- bad_events do
        render_hook(lv, event, payload)
        assert Process.alive?(lv.pid)
      end

      lv |> form("#message-form", message: %{body: "still alive"}) |> render_submit()
      assert render(lv) =~ "still alive"
    end

    test "handles load_older_messages gracefully when room membership is revoked concurrently", %{
      conn: conn
    } do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)

      {:ok, team} =
        Chat.create_channel(alice_scope, %{name: "race-team", topic: "Race", kind: "public"})

      for i <- 1..52 do
        {:ok, _} = Chat.send_message(alice_scope, team.id, "race-msg-#{i}", :web)
      end

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/rooms/#{team.id}")
      assert has_element?(lv, "#load-older-btn")

      # Simulate membership revoked from another session before {:room_removed, ...} arrives
      from(rm in RoomMembership, where: rm.user_id == ^alice.id and rm.room_id == ^team.id)
      |> Repo.delete_all()

      render_hook(lv, "load_older_messages", %{})
      assert Process.alive?(lv.pid)
      assert_patch(lv, ~p"/")

      rendered = render(lv)
      assert rendered =~ "Room not found or access denied."
      assert rendered =~ "#general"
      refute has_element?(lv, "#load-older-btn")

      # Also handle empty-rooms fallback cleanly without crashing or looping
      bob = create_user!("bob")
      bob_scope = Scope.for_user(bob)
      {:ok, solo} = Chat.create_channel(bob_scope, %{name: "solo-race", kind: "public"})

      for i <- 1..52 do
        {:ok, _} = Chat.send_message(bob_scope, solo.id, "solo-msg-#{i}", :web)
      end

      {:ok, lv_bob, _html} = build_conn() |> log_in_user(bob) |> live(~p"/rooms/#{solo.id}")
      assert has_element?(lv_bob, "#load-older-btn")

      from(rm in RoomMembership, where: rm.user_id == ^bob.id)
      |> Repo.delete_all()

      render_hook(lv_bob, "load_older_messages", %{})
      assert Process.alive?(lv_bob.pid)
      assert render(lv_bob) =~ "Room not found or access denied."
      refute has_element?(lv_bob, "#load-older-btn")
    end

    test "rejects invalid UTF-8 bytes cleanly across search, composer, edit, and modal events", %{
      conn: conn
    } do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)
      {:ok, msg} = Chat.send_message(alice_scope, general.id, "original clean body", :web)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")
      lv |> element("#edit-msg-#{msg.id}") |> render_click()

      invalid_utf8 = <<0xFF, 0xFE, 0x80>>

      invalid_events = [
        {"search_messages", %{"search" => %{"query" => invalid_utf8}}},
        {"send_message", %{"message" => %{"body" => invalid_utf8}}},
        {"typing", %{"message" => %{"body" => invalid_utf8}}},
        {"save_edit_message", %{"edit" => %{"body" => invalid_utf8}}},
        {"create_channel",
         %{"channel" => %{"name" => invalid_utf8, "topic" => invalid_utf8, "kind" => "public"}}},
        {"invite_member", %{"invite" => %{"username" => invalid_utf8}}},
        {"update_topic", %{"topic" => %{"topic" => invalid_utf8}}},
        {"start_dm", %{"dm" => %{"username" => invalid_utf8}}},
        {"start_dm_user", %{"username" => invalid_utf8}},
        {"toggle_reaction", %{"id" => msg.id, "emoji" => invalid_utf8}},
        {"jump_to_room", %{"room_id" => invalid_utf8}}
      ]

      for {event, payload} <- invalid_events do
        render_hook(lv, event, payload)
        assert Process.alive?(lv.pid)
        assert {:ok, _encoded} = Jason.encode(render(lv))
      end

      {:ok, reloaded} = Chat.get_message(alice_scope, msg.id)
      assert reloaded.body == "original clean body"

      lv |> form("#message-form", message: %{body: "valid utf8 still works"}) |> render_submit()
      assert render(lv) =~ "valid utf8 still works"
    end

    test "ignores malformed PubSub message payloads safely via handle_info struct guards", %{
      conn: conn
    } do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")

      for malformed <- [
            {:new_message, %{}},
            {:new_message, :unexpected},
            {:message_updated, %{}},
            {:reactions_updated, %{}},
            {:reactions_updated, %{room_id: general.id, message: %{}}},
            {:message_deleted, %{}},
            {:message_deleted, %{id: 123, room_id: general.id}},
            {:room_members_updated, %{invalid: true}}
          ] do
        send(lv.pid, malformed)
      end

      _ = render(lv)
      assert Process.alive?(lv.pid)

      lv |> form("#message-form", message: %{body: "survived malformed info"}) |> render_submit()
      assert render(lv) =~ "survived malformed info"
    end
  end

  describe "Iteration 3 hardening: empty-room unsub, handle_info guards, and monotonic version completeness" do
    test "C1-R2-1: leaving sole remaining room, room_removed, and unauthorized patch clear active room and prevent PubSub leaks",
         %{conn: conn} do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      charlie = create_user!("charlie")
      dave = create_user!("dave")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      charlie_scope = Scope.for_user(charlie)
      dave_scope = Scope.for_user(dave)

      # 1. Real #leave-room-btn click when leaving sole remaining private room
      {:ok, only_room} =
        Chat.create_channel(alice_scope, %{name: "sole-private", kind: "private"})

      {:ok, _, _} = Chat.invite_to_room(alice_scope, only_room.id, bob.username)
      {:ok, before_msg} = Chat.send_message(bob_scope, only_room.id, "BEFORE_LEAVE_MSG", :web)

      {:ok, lv_alice, _html} = conn |> log_in_user(alice) |> live(~p"/rooms/#{only_room.id}")
      assert has_element?(lv_alice, "#messages-#{before_msg.id}", "BEFORE_LEAVE_MSG")

      from(rm in RoomMembership, where: rm.user_id == ^alice.id and rm.room_id != ^only_room.id)
      |> Repo.delete_all()

      lv_alice |> element("#leave-room-btn") |> render_click()
      assert Process.alive?(lv_alice.pid)
      refute has_element?(lv_alice, "#messages-#{before_msg.id}")
      refute render(lv_alice) =~ "BEFORE_LEAVE_MSG"

      refute Enum.any?(
               Registry.lookup(Freechat.PubSub, Chat.room_topic(only_room.id)),
               fn {pid, _} -> pid == lv_alice.pid end
             )

      {:ok, _} = Chat.send_message(bob_scope, only_room.id, "POST_LEAVE_SECRET", :web)
      refute render(lv_alice) =~ "POST_LEAVE_SECRET"

      # 2. {:room_removed, room_id} when rooms == []
      {:ok, revoked_only} =
        Chat.create_channel(charlie_scope, %{name: "revoked-only", kind: "private"})

      {:ok, _, _} = Chat.invite_to_room(charlie_scope, revoked_only.id, bob.username)
      {:ok, _} = Chat.send_message(bob_scope, revoked_only.id, "BEFORE_REVOKE_MSG", :web)

      {:ok, lv_charlie, _html} =
        build_conn() |> log_in_user(charlie) |> live(~p"/rooms/#{revoked_only.id}")

      assert render(lv_charlie) =~ "BEFORE_REVOKE_MSG"

      from(rm in RoomMembership, where: rm.user_id == ^charlie.id) |> Repo.delete_all()
      send(lv_charlie.pid, {:room_removed, revoked_only.id})
      refute render(lv_charlie) =~ "BEFORE_REVOKE_MSG"

      refute Enum.any?(
               Registry.lookup(Freechat.PubSub, Chat.room_topic(revoked_only.id)),
               fn {pid, _} -> pid == lv_charlie.pid end
             )

      {:ok, _} = Chat.send_message(bob_scope, revoked_only.id, "POST_REVOKE_SECRET", :web)
      refute render(lv_charlie) =~ "POST_REVOKE_SECRET"

      # 3. Unauthorized room patch hitting handle_params :empty when rooms == []
      {:ok, dave_only} = Chat.create_channel(dave_scope, %{name: "dave-only", kind: "private"})
      {:ok, _, _} = Chat.invite_to_room(dave_scope, dave_only.id, bob.username)
      {:ok, _} = Chat.send_message(bob_scope, dave_only.id, "DAVE_OLD_MSG", :web)
      {:ok, bob_secret} = Chat.create_channel(bob_scope, %{name: "bob-secret", kind: "private"})

      {:ok, lv_dave, _html} =
        build_conn() |> log_in_user(dave) |> live(~p"/rooms/#{dave_only.id}")

      assert render(lv_dave) =~ "DAVE_OLD_MSG"

      from(rm in RoomMembership, where: rm.user_id == ^dave.id) |> Repo.delete_all()
      render_patch(lv_dave, ~p"/rooms/#{bob_secret.id}")
      refute render(lv_dave) =~ "DAVE_OLD_MSG"

      refute Enum.any?(
               Registry.lookup(Freechat.PubSub, Chat.room_topic(dave_only.id)),
               fn {pid, _} -> pid == lv_dave.pid end
             )

      {:ok, _} = Chat.send_message(bob_scope, dave_only.id, "DAVE_POST_PATCH_SECRET", :web)
      refute render(lv_dave) =~ "DAVE_POST_PATCH_SECRET"
    end

    test "C1-R2-2: rejects wrong-type user_notification and nil-ID PubSub messages including when active_room_id is nil",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")

      {:ok, lv_alice, _html} = conn |> log_in_user(alice) |> live(~p"/")

      # Wrong-type :user_notification payloads must NOT push browser_notify
      for bad_notify <- [
            {:user_notification, %{sender_id: nil, room_id: nil}},
            {:user_notification, %{sender_id: 123, room_id: 456}},
            {:user_notification, %{sender_id: "other", room_id: {:bad_tuple}}}
          ] do
        send(lv_alice.pid, bad_notify)
      end

      _ = render(lv_alice)
      refute_push_event(lv_alice, "browser_notify", %{})
      assert Process.alive?(lv_alice.pid)

      # Other wrong-type / nil-ID PubSub payloads fall through cleanly
      for bad_msg <- [
            {:new_message, %Message{id: "fake-no-ts", room_id: general.id, inserted_at: nil}},
            {:reactions_updated, %{room_id: general.id, message: %Message{id: nil}}},
            {:message_updated, %Message{id: nil, room_id: general.id}},
            {:room_removed, nil},
            {:room_removed, 123},
            {:room_activity, nil, nil},
            {:room_added, %{id: "not-a-room-struct"}},
            {:room_updated, :bad},
            {:public_room_created, nil},
            {:user_profile_updated, %Freechat.Accounts.User{id: nil, username: nil}},
            {:clear_typing, nil}
          ] do
        send(lv_alice.pid, bad_msg)
      end

      _ = render(lv_alice)
      assert Process.alive?(lv_alice.pid)

      # With active_room_id == nil (rooms == []), nil-room_id Message payloads must NOT match nil == nil or crash
      {:ok, lv_bob, _html} = build_conn() |> log_in_user(bob) |> live(~p"/")
      from(rm in RoomMembership, where: rm.user_id == ^bob.id) |> Repo.delete_all()
      send(lv_bob.pid, {:room_removed, general.id})
      _ = render(lv_bob)

      for nil_room_payload <- [
            {:new_message, %Message{room_id: nil}},
            {:reactions_updated, %{room_id: nil, message: %Message{room_id: nil}}},
            {:message_updated, %Message{room_id: nil}},
            {:room_removed, nil}
          ] do
        send(lv_bob.pid, nil_room_payload)
      end

      _ = render(lv_bob)
      assert Process.alive?(lv_bob.pid)
    end

    test "C2-2A: rejects delayed stale self profile update after DB reload advances tracked version",
         %{conn: conn} do
      [_general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")

      {:ok, lv_alice, _html} = conn |> log_in_user(alice) |> live(~p"/")
      assert has_element?(lv_alice, "#sidebar-user-footer", "Alice")

      t2 = DateTime.add(alice.updated_at, 10, :second)
      t_stale_mid = DateTime.add(alice.updated_at, 5, :second)

      from(u in Freechat.Accounts.User, where: u.id == ^alice.id)
      |> Repo.update_all(set: [display_name: "Alice DB V2", status: "Status V2", updated_at: t2])

      # Switching rooms + opening Members loads fresh Alice at t2 into @user_profile_versions
      lv_alice |> element("#sidebar-room-#{random.id} a") |> render_click()
      lv_alice |> element("#open-members-btn") |> render_click()
      assert has_element?(lv_alice, "#chat-modal", "Alice DB V2")

      stale_self = %{
        alice
        | display_name: "Alice STALE Mid",
          status: "Stale Mid",
          updated_at: t_stale_mid
      }

      send(lv_alice.pid, {:user_profile_updated, stale_self})
      _ = render(lv_alice)

      refute has_element?(lv_alice, "#sidebar-user-footer", "Alice STALE Mid")
      refute has_element?(lv_alice, "#presence-user-#{alice.id}", "Alice STALE Mid")
      alice_presence = Enum.find(Presence.list_online_users(), &(&1.user_id == alice.id))
      refute alice_presence.display_name == "Alice STALE Mid"

      # Delivering the true t2 broadcast still propagates cleanly
      fresh_self = %{alice | display_name: "Alice DB V2", status: "Status V2", updated_at: t2}
      send(lv_alice.pid, {:user_profile_updated, fresh_self})
      _ = render(lv_alice)

      assert has_element?(lv_alice, "#sidebar-user-footer", "Alice DB V2")
      assert has_element?(lv_alice, "#presence-user-#{alice.id}", "Alice DB V2")
      updated_presence = Enum.find(Presence.list_online_users(), &(&1.user_id == alice.id))
      assert updated_presence.display_name == "Alice DB V2"
      assert updated_presence.status == "Status V2"
    end

    test "C2-2B & C2-2C: rejects stale peer profile updates after room_activity DM refresh and react-btn refresh",
         %{conn: conn} do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, club} = Chat.create_channel(alice_scope, %{name: "ver-club", kind: "private"})
      {:ok, _, _} = Chat.invite_to_room(alice_scope, club.id, bob.username)
      {:ok, bob_msg} = Chat.send_message(bob_scope, club.id, "msg before leaving", :web)
      :ok = Chat.leave_room(bob_scope, club.id)
      {:ok, dm} = Chat.get_or_create_dm(alice_scope, bob.username)

      {:ok, _lv_bob, _html} = build_conn() |> log_in_user(bob) |> live(~p"/")
      {:ok, lv_alice, _html} = conn |> log_in_user(alice) |> live(~p"/rooms/#{club.id}")

      # C2-2B: {:room_activity, dm.id, _} refreshes DM peer_user via assign_rooms_and_title/2
      t2 = DateTime.add(bob.updated_at, 10, :second)
      t_stale_dm = DateTime.add(bob.updated_at, 5, :second)

      from(u in Freechat.Accounts.User, where: u.id == ^bob.id)
      |> Repo.update_all(set: [display_name: "Bob DM Fresh V2", updated_at: t2])

      {:ok, _} = Chat.send_message(bob_scope, dm.id, "ping in dm", :web)
      _ = render(lv_alice)
      assert has_element?(lv_alice, "#sidebar-room-#{dm.id}", "Bob DM Fresh V2")

      stale_bob_dm = %{bob | display_name: "Bob STALE DM", updated_at: t_stale_dm}
      send(lv_alice.pid, {:user_profile_updated, stale_bob_dm})
      _ = render(lv_alice)

      refute has_element?(lv_alice, "#presence-user-#{bob.id}", "Bob STALE DM")
      assert has_element?(lv_alice, "#sidebar-room-#{dm.id}", "Bob DM Fresh V2")

      # C2-2C: #react-btn-* refreshes stream message via refresh_stream_message/3
      t3 = DateTime.add(t2, 10, :second)
      t_stale_picker = DateTime.add(t2, 5, :second)

      from(u in Freechat.Accounts.User, where: u.id == ^bob.id)
      |> Repo.update_all(set: [display_name: "Bob Picker Fresh V3", updated_at: t3])

      lv_alice |> element("#react-btn-#{bob_msg.id}") |> render_click()
      assert has_element?(lv_alice, "#messages-#{bob_msg.id}", "Bob Picker Fresh V3")

      stale_bob_picker = %{bob | display_name: "Bob Picker STALE", updated_at: t_stale_picker}
      send(lv_alice.pid, {:user_profile_updated, stale_bob_picker})
      _ = render(lv_alice)

      refute has_element?(lv_alice, "#presence-user-#{bob.id}", "Bob Picker STALE")

      # Genuinely newer peer profile update still propagates cleanly
      t4 = DateTime.add(t3, 5, :second)
      newer_bob = %{bob | display_name: "Bob Final V4", status: "Ready", updated_at: t4}
      send(lv_alice.pid, {:user_profile_updated, newer_bob})
      _ = render(lv_alice)

      assert has_element?(lv_alice, "#presence-user-#{bob.id}", "Bob Final V4")
      assert has_element?(lv_alice, "#presence-user-#{bob.id}", "Ready")
      assert has_element?(lv_alice, "#sidebar-room-#{dm.id}", "Bob Final V4")
    end
  end

  describe "F17: touch-friendly message actions and two-step delete confirmation" do
    test "renders scoopahdoopah and 24-char usernames with zero opacity-0, separated header/actions, and >=36px touch targets",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      scoop = create_user!("scoopahdoopah")
      long_name = String.duplicate("A", 40)

      {:ok, long_user} =
        Accounts.register_user(%{
          username: "scoopahdoopah_android_24",
          display_name: long_name,
          password: "supersecretpassword"
        })

      {:ok, scoop_msg} =
        Chat.send_message(Scope.for_user(scoop), general.id, "android tap target check", :web)

      {:ok, long_msg} =
        Chat.send_message(Scope.for_user(long_user), general.id, "max-length handle check", :web)

      {:ok, lv, html} = conn |> log_in_user(scoop) |> live(~p"/")
      refute html =~ "opacity-0"

      # Header contains truncated name/username spans and ZERO action buttons (cannot wrap between header & body)
      for msg <- [scoop_msg, long_msg] do
        assert has_element?(lv, "#messages-#{msg.id} [data-role='message-header']")

        assert has_element?(
                 lv,
                 "#messages-#{msg.id} [data-role='message-header'] span.truncate.max-w-full"
               )

        refute has_element?(
                 lv,
                 "#messages-#{msg.id} [data-role='message-header'] #edit-msg-#{msg.id}"
               )

        refute has_element?(
                 lv,
                 "#messages-#{msg.id} [data-role='message-header'] #delete-msg-#{msg.id}"
               )

        assert has_element?(lv, "#messages-#{msg.id} [data-role='message-actions']")
      end

      # All touch targets on own message are >= 36px (min-h-9 min-w-9)
      assert has_element?(lv, "#react-btn-#{scoop_msg.id}.min-h-9.min-w-9")
      assert has_element?(lv, "#reply-msg-#{scoop_msg.id}.min-h-9.min-w-9")
      assert has_element?(lv, "#edit-msg-#{scoop_msg.id}.min-h-9.min-w-9")
      assert has_element?(lv, "#delete-msg-#{scoop_msg.id}.min-h-9.min-w-9")

      # Reaction picker emoji buttons are also >= 36px
      lv |> element("#react-btn-#{scoop_msg.id}") |> render_click()
      assert has_element?(lv, "#reaction-picker-#{scoop_msg.id} button.min-h-9.min-w-9")
      refute render(lv) =~ "opacity-0"

      # Delete confirmation renders below actions with >= 36px cancel & confirm buttons
      lv |> element("#delete-msg-#{scoop_msg.id}") |> render_click()
      assert has_element?(lv, "#delete-msg-#{scoop_msg.id}")
      assert has_element?(lv, "#delete-confirm-#{scoop_msg.id}[data-role='delete-confirm']")
      assert has_element?(lv, "#cancel-delete-msg-#{scoop_msg.id}.min-h-9.min-w-9")
      assert has_element?(lv, "#confirm-delete-msg-#{scoop_msg.id}.min-h-9.min-w-9")
      refute render(lv) =~ "opacity-0"
    end

    test "enforces two-step delete confirmation, double-tap safety, unread-divider preservation, and all state-clear transitions",
         %{conn: conn} do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, msg1} = Chat.send_message(alice_scope, general.id, "first removable message", :web)
      {:ok, msg2} = Chat.send_message(alice_scope, general.id, "second removable message", :web)
      backdate_last_read!(alice.id, general.id)
      {:ok, bob_unread} = Chat.send_message(bob_scope, general.id, "bob unread anchor", :web)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")
      assert has_element?(lv, "#messages-#{bob_unread.id} #unread-divider-#{bob_unread.id}")

      # Single click & double-tap on #delete-msg-* NEVER delete the message
      lv |> element("#delete-msg-#{msg1.id}") |> render_click()
      assert has_element?(lv, "#delete-confirm-#{msg1.id}")
      assert has_element?(lv, "#messages-#{msg1.id}", "first removable message")
      assert {:ok, _} = Chat.get_message(alice_scope, msg1.id)
      assert has_element?(lv, "#messages-#{bob_unread.id} #unread-divider-#{bob_unread.id}")

      lv |> element("#delete-msg-#{msg1.id}") |> render_click()
      assert has_element?(lv, "#delete-confirm-#{msg1.id}")
      assert {:ok, _} = Chat.get_message(alice_scope, msg1.id)

      # Legacy raw delete_message event is a strict no-op (cannot bypass confirmation)
      render_hook(lv, "delete_message", %{"id" => msg1.id})
      assert {:ok, _} = Chat.get_message(alice_scope, msg1.id)

      # Forged direct confirm_delete_message for non-confirming msg2 is rejected
      render_hook(lv, "confirm_delete_message", %{"id" => msg2.id})
      assert {:ok, _} = Chat.get_message(alice_scope, msg2.id)

      # Cancel clears confirmation, and forged confirm afterwards is rejected
      lv |> element("#cancel-delete-msg-#{msg1.id}") |> render_click()
      refute has_element?(lv, "#delete-confirm-#{msg1.id}")
      render_hook(lv, "confirm_delete_message", %{"id" => msg1.id})
      assert {:ok, _} = Chat.get_message(alice_scope, msg1.id)

      # Switching confirm from msg1 -> msg2 clears msg1's confirm bar and shows msg2's
      lv |> element("#delete-msg-#{msg1.id}") |> render_click()
      assert has_element?(lv, "#delete-confirm-#{msg1.id}")
      lv |> element("#delete-msg-#{msg2.id}") |> render_click()
      refute has_element?(lv, "#delete-confirm-#{msg1.id}")
      assert has_element?(lv, "#delete-confirm-#{msg2.id}")

      # Esc (close_overlays) clears confirmation
      render_hook(lv, "close_overlays", %{})
      refute has_element?(lv, "#delete-confirm-#{msg2.id}")

      # Starting edit, reply, reaction picker, modal, and sending message each clear active confirm
      lv |> element("#delete-msg-#{msg1.id}") |> render_click()
      lv |> element("#edit-msg-#{msg1.id}") |> render_click()
      refute has_element?(lv, "#delete-confirm-#{msg1.id}")
      lv |> element("#cancel-edit-btn") |> render_click()

      lv |> element("#delete-msg-#{msg1.id}") |> render_click()
      lv |> element("#reply-msg-#{msg1.id}") |> render_click()
      refute has_element?(lv, "#delete-confirm-#{msg1.id}")
      lv |> element("#cancel-reply-btn") |> render_click()

      lv |> element("#delete-msg-#{msg1.id}") |> render_click()
      lv |> element("#react-btn-#{msg1.id}") |> render_click()
      refute has_element?(lv, "#delete-confirm-#{msg1.id}")
      assert has_element?(lv, "#reaction-picker-#{msg1.id}")
      lv |> element("#react-btn-#{msg1.id}") |> render_click()

      lv |> element("#delete-msg-#{msg1.id}") |> render_click()
      lv |> element("#open-members-btn") |> render_click()
      refute has_element?(lv, "#delete-confirm-#{msg1.id}")
      lv |> element("#chat-modal button[phx-click=close_modal]") |> render_click()

      lv |> element("#delete-msg-#{msg1.id}") |> render_click()
      lv |> form("#message-form", message: %{body: "clears confirm on send"}) |> render_submit()
      refute has_element?(lv, "#delete-confirm-#{msg1.id}")

      # Switching rooms clears confirmation
      lv |> element("#delete-msg-#{msg1.id}") |> render_click()
      assert has_element?(lv, "#delete-confirm-#{msg1.id}")
      lv |> element("#sidebar-room-#{random.id} a") |> render_click()
      lv |> element("#sidebar-room-#{general.id} a") |> render_click()
      refute has_element?(lv, "#delete-confirm-#{msg1.id}")

      # Concurrent deletion before confirm arrives handles :not_found cleanly without crash
      lv |> element("#delete-msg-#{msg2.id}") |> render_click()
      assert has_element?(lv, "#delete-confirm-#{msg2.id}")
      from(m in Message, where: m.id == ^msg2.id) |> Repo.delete_all()
      lv |> element("#confirm-delete-msg-#{msg2.id}") |> render_click()
      assert Process.alive?(lv.pid)
      refute has_element?(lv, "#messages-#{msg2.id}")
      refute has_element?(lv, "#delete-confirm-#{msg2.id}")

      # Genuine two-step confirmation deletes msg1
      lv |> element("#delete-msg-#{msg1.id}") |> render_click()
      lv |> element("#confirm-delete-msg-#{msg1.id}") |> render_click()
      refute has_element?(lv, "#messages-#{msg1.id}")
      assert {:error, :not_found} = Chat.get_message(alice_scope, msg1.id)
    end

    test "supports two-step delete on paginated older messages and enforces authorization, cross-room IDOR, and malformed payload guards",
         %{conn: conn} do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, old_alice} = Chat.send_message(alice_scope, general.id, "paginated old alice", :web)
      {:ok, bob_msg} = Chat.send_message(bob_scope, general.id, "bob protected message", :web)
      {:ok, alice_random} = Chat.send_message(alice_scope, random.id, "alice in random", :web)

      for i <- 1..52 do
        {:ok, _} = Chat.send_message(alice_scope, general.id, "pad-#{i}", :web)
      end

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")

      # Non-author regular member cannot delete Bob's message (UI + forged events)
      refute has_element?(lv, "#delete-msg-#{bob_msg.id}")
      render_hook(lv, "request_delete_message", %{"id" => bob_msg.id})
      refute has_element?(lv, "#delete-confirm-#{bob_msg.id}")
      render_hook(lv, "confirm_delete_message", %{"id" => bob_msg.id})
      assert {:ok, _} = Chat.get_message(bob_scope, bob_msg.id)

      # Cross-room forged delete targeting own message in #random while viewing #general is rejected
      render_hook(lv, "request_delete_message", %{"id" => alice_random.id})
      render_hook(lv, "confirm_delete_message", %{"id" => alice_random.id})
      assert {:ok, _} = Chat.get_message(alice_scope, alice_random.id)

      # Paginated older message supports full two-step delete
      lv |> element("#load-older-btn") |> render_click()
      assert has_element?(lv, "#messages-#{old_alice.id}")
      lv |> element("#delete-msg-#{old_alice.id}") |> render_click()
      assert has_element?(lv, "#confirm-delete-msg-#{old_alice.id}")
      lv |> element("#confirm-delete-msg-#{old_alice.id}") |> render_click()
      refute has_element?(lv, "#messages-#{old_alice.id}")
      assert {:error, :not_found} = Chat.get_message(alice_scope, old_alice.id)

      # Malformed & invalid UTF-8 payloads keep LiveView alive
      invalid_utf8 = <<0xFF, 0xFE>>

      for {event, payload} <- [
            {"request_delete_message", %{}},
            {"request_delete_message", %{"id" => 123}},
            {"request_delete_message", %{"id" => %{"a" => "b"}}},
            {"request_delete_message", %{"id" => invalid_utf8}},
            {"cancel_delete_message", %{"id" => ["bad"]}},
            {"confirm_delete_message", %{}},
            {"confirm_delete_message", %{"id" => ["bad"]}},
            {"confirm_delete_message", %{"id" => invalid_utf8}}
          ] do
        render_hook(lv, event, payload)
        assert Process.alive?(lv.pid)
        assert {:ok, _} = Jason.encode(render(lv))
      end
    end

    test "recovers cleanly on concurrent membership revocation during delete confirm without breaking owner demotion or cross-room IDOR",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      # Sub-case A: concurrent membership revocation before #confirm-delete-msg-* click
      {:ok, vip} = Chat.create_channel(alice_scope, %{name: "vip-revoke", kind: "private"})
      {:ok, _, _} = Chat.invite_to_room(alice_scope, vip.id, bob.username)
      {:ok, bob_msg} = Chat.send_message(bob_scope, vip.id, "bob vip message", :web)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/rooms/#{vip.id}")
      lv |> element("#delete-msg-#{bob_msg.id}") |> render_click()
      assert has_element?(lv, "#delete-confirm-#{bob_msg.id}")

      from(rm in RoomMembership, where: rm.user_id == ^alice.id and rm.room_id == ^vip.id)
      |> Repo.delete_all()

      lv |> element("#confirm-delete-msg-#{bob_msg.id}") |> render_click()
      assert Process.alive?(lv.pid)
      assert_patch(lv, ~p"/")
      refute has_element?(lv, "#delete-confirm-#{bob_msg.id}")
      assert has_element?(lv, "#flash-error", "Room not found or access denied.")
      assert {:ok, _} = Chat.get_message(bob_scope, bob_msg.id)
      assert render(lv) =~ "#general"

      # Sub-case B1: concurrent membership revocation before #cancel-delete-msg-* click
      {:ok, vip2} = Chat.create_channel(alice_scope, %{name: "vip-cancel", kind: "private"})

      {:ok, alice_img_msg} =
        Chat.send_message(alice_scope, vip2.id, "alice vip image", :web,
          attachments: [%{filename: "vip.png", data: valid_png()}]
        )

      [vip_att] = alice_img_msg.attachments

      {:ok, lv2, _html} = build_conn() |> log_in_user(alice) |> live(~p"/rooms/#{vip2.id}")
      lv2 |> element("#delete-msg-#{alice_img_msg.id}") |> render_click()
      assert has_element?(lv2, "#delete-confirm-#{alice_img_msg.id}")

      from(rm in RoomMembership, where: rm.user_id == ^alice.id and rm.room_id == ^vip2.id)
      |> Repo.delete_all()

      lv2 |> element("#cancel-delete-msg-#{alice_img_msg.id}") |> render_click()
      assert Process.alive?(lv2.pid)
      assert_patch(lv2, ~p"/")
      refute has_element?(lv2, "#delete-confirm-#{alice_img_msg.id}")
      assert has_element?(lv2, "#flash-error", "Room not found or access denied.")

      # Sub-case B2: concurrent membership revocation before open_lightbox click
      {:ok, vip3} = Chat.create_channel(alice_scope, %{name: "vip-lightbox", kind: "private"})

      {:ok, vip3_msg} =
        Chat.send_message(alice_scope, vip3.id, "vip3 image", :web,
          attachments: [%{filename: "vip3.png", data: valid_png()}]
        )

      [vip3_att] = vip3_msg.attachments

      {:ok, lv3, _html} = build_conn() |> log_in_user(alice) |> live(~p"/rooms/#{vip3.id}")

      from(rm in RoomMembership, where: rm.user_id == ^alice.id and rm.room_id == ^vip3.id)
      |> Repo.delete_all()

      lv3 |> element("#attachment-thumb-#{vip3_att.id}") |> render_click()
      assert Process.alive?(lv3.pid)
      assert_patch(lv3, ~p"/")
      refute has_element?(lv3, "#image-lightbox")
      assert has_element?(lv3, "#flash-error", "Room not found or access denied.")

      # Keep vip_att referenced to verify cross-room/revoked attachment isn't opened either
      refute vip_att.id == vip3_att.id

      # Sub-case B3: valid open_modal clears overlays, and concurrent revocation before open_modal "search" recovers
      {:ok, vip4} = Chat.create_channel(alice_scope, %{name: "vip-modal-search", kind: "private"})
      {:ok, _, _} = Chat.invite_to_room(alice_scope, vip4.id, bob.username)
      {:ok, vip4_msg} = Chat.send_message(bob_scope, vip4.id, "bob modal search msg", :web)

      {:ok, lv4, _html} = build_conn() |> log_in_user(alice) |> live(~p"/rooms/#{vip4.id}")

      # Normal open_modal while member still clears both delete-confirm and reaction-picker cleanly
      lv4 |> element("#delete-msg-#{vip4_msg.id}") |> render_click()
      assert has_element?(lv4, "#delete-confirm-#{vip4_msg.id}")
      render_hook(lv4, "open_modal", %{"modal" => "search"})
      assert has_element?(lv4, "#chat-modal")
      refute has_element?(lv4, "#delete-confirm-#{vip4_msg.id}")
      refute has_element?(lv4, "#flash-error")
      lv4 |> element("#chat-modal button[phx-click=close_modal]") |> render_click()

      lv4 |> element("#react-btn-#{vip4_msg.id}") |> render_click()
      assert has_element?(lv4, "#reaction-picker-#{vip4_msg.id}")
      render_hook(lv4, "open_modal", %{"modal" => "search"})
      assert has_element?(lv4, "#chat-modal")
      refute has_element?(lv4, "#reaction-picker-#{vip4_msg.id}")
      refute has_element?(lv4, "#flash-error")
      lv4 |> element("#chat-modal button[phx-click=close_modal]") |> render_click()

      # Now revoke membership while #delete-confirm-* is open and trigger open_modal "search"
      lv4 |> element("#delete-msg-#{vip4_msg.id}") |> render_click()
      assert has_element?(lv4, "#delete-confirm-#{vip4_msg.id}")

      from(rm in RoomMembership, where: rm.user_id == ^alice.id and rm.room_id == ^vip4.id)
      |> Repo.delete_all()

      render_hook(lv4, "open_modal", %{"modal" => "search"})
      assert Process.alive?(lv4.pid)
      assert_patch(lv4, ~p"/")
      refute has_element?(lv4, "#delete-confirm-#{vip4_msg.id}")
      refute has_element?(lv4, "#chat-modal")
      assert has_element?(lv4, "#flash-error", "Room not found or access denied.")
      assert {:ok, _} = Chat.get_message(bob_scope, vip4_msg.id)
      assert render(lv4) =~ "#general"

      # Sub-case B4: concurrent revocation with #reaction-picker-* open before open_modal "search" recovers
      {:ok, vip5} = Chat.create_channel(alice_scope, %{name: "vip-modal-picker", kind: "private"})
      {:ok, _, _} = Chat.invite_to_room(alice_scope, vip5.id, bob.username)
      {:ok, vip5_msg} = Chat.send_message(bob_scope, vip5.id, "bob picker modal msg", :web)

      {:ok, lv5, _html} = build_conn() |> log_in_user(alice) |> live(~p"/rooms/#{vip5.id}")
      lv5 |> element("#react-btn-#{vip5_msg.id}") |> render_click()
      assert has_element?(lv5, "#reaction-picker-#{vip5_msg.id}")

      from(rm in RoomMembership, where: rm.user_id == ^alice.id and rm.room_id == ^vip5.id)
      |> Repo.delete_all()

      render_hook(lv5, "open_modal", %{"modal" => "search"})
      assert Process.alive?(lv5.pid)
      assert_patch(lv5, ~p"/")
      refute has_element?(lv5, "#reaction-picker-#{vip5_msg.id}")
      refute has_element?(lv5, "#chat-modal")
      assert has_element?(lv5, "#flash-error", "Room not found or access denied.")

      # Sub-case B5: concurrent revocation before open_modal "members" recovers both with and without confirm banner
      {:ok, vip6} =
        Chat.create_channel(alice_scope, %{name: "vip-members-confirm", kind: "private"})

      {:ok, _, _} = Chat.invite_to_room(alice_scope, vip6.id, bob.username)
      {:ok, vip6_msg} = Chat.send_message(bob_scope, vip6.id, "bob members confirm msg", :web)

      {:ok, lv6, _html} = build_conn() |> log_in_user(alice) |> live(~p"/rooms/#{vip6.id}")
      lv6 |> element("#delete-msg-#{vip6_msg.id}") |> render_click()
      assert has_element?(lv6, "#delete-confirm-#{vip6_msg.id}")

      from(rm in RoomMembership, where: rm.user_id == ^alice.id and rm.room_id == ^vip6.id)
      |> Repo.delete_all()

      lv6 |> element("#open-members-btn") |> render_click()
      assert Process.alive?(lv6.pid)
      assert_patch(lv6, ~p"/")
      refute has_element?(lv6, "#delete-confirm-#{vip6_msg.id}")
      refute has_element?(lv6, "#chat-modal")
      assert has_element?(lv6, "#flash-error", "Room not found or access denied.")

      {:ok, vip7} =
        Chat.create_channel(alice_scope, %{name: "vip-members-plain", kind: "private"})

      {:ok, lv7, _html} = build_conn() |> log_in_user(alice) |> live(~p"/rooms/#{vip7.id}")

      from(rm in RoomMembership, where: rm.user_id == ^alice.id and rm.room_id == ^vip7.id)
      |> Repo.delete_all()

      lv7 |> element("#open-members-btn") |> render_click()
      assert Process.alive?(lv7.pid)
      assert_patch(lv7, ~p"/")
      refute has_element?(lv7, "#chat-modal")
      assert has_element?(lv7, "#flash-error", "Room not found or access denied.")

      # Sub-case C: owner demotion to :member while confirming must stay in room with error flash
      {:ok, demote_room} =
        Chat.create_channel(alice_scope, %{name: "vip-demote", kind: "private"})

      {:ok, _, _} = Chat.invite_to_room(alice_scope, demote_room.id, bob.username)
      {:ok, bob_msg2} = Chat.send_message(bob_scope, demote_room.id, "bob demote msg", :web)

      {:ok, lv_demote, _html} =
        build_conn() |> log_in_user(alice) |> live(~p"/rooms/#{demote_room.id}")

      lv_demote |> element("#delete-msg-#{bob_msg2.id}") |> render_click()
      assert has_element?(lv_demote, "#delete-confirm-#{bob_msg2.id}")

      from(rm in RoomMembership,
        where: rm.user_id == ^alice.id and rm.room_id == ^demote_room.id
      )
      |> Repo.update_all(set: [role: :member])

      lv_demote |> element("#confirm-delete-msg-#{bob_msg2.id}") |> render_click()
      assert Process.alive?(lv_demote.pid)
      refute has_element?(lv_demote, "#delete-confirm-#{bob_msg2.id}")
      assert has_element?(lv_demote, "#flash-error", "Could not delete message.")
      refute render(lv_demote) =~ "Room not found or access denied."
      assert has_element?(lv_demote, "#messages-#{bob_msg2.id}")
      assert {:ok, _} = Chat.get_message(bob_scope, bob_msg2.id)

      # Sub-case D: cross-room private IDOR while valid member of #general must NOT kick user out
      {:ok, bob_secret} =
        Chat.create_channel(bob_scope, %{name: "bob-idor-secret", kind: "private"})

      {:ok, secret_msg} =
        Chat.send_message(bob_scope, bob_secret.id, "bob secret", :web,
          attachments: [%{filename: "secret.png", data: valid_png()}]
        )

      [secret_att] = secret_msg.attachments
      {:ok, lv_idor, _html} = build_conn() |> log_in_user(alice) |> live(~p"/")

      for {event, payload} <- [
            {"request_delete_message", %{"id" => secret_msg.id}},
            {"open_lightbox", %{"message-id" => secret_msg.id, "attachment-id" => secret_att.id}},
            {"start_edit_message", %{"id" => secret_msg.id}},
            {"start_reply", %{"id" => secret_msg.id}},
            {"toggle_reaction_picker", %{"id" => secret_msg.id}},
            {"toggle_reaction", %{"id" => secret_msg.id, "emoji" => "👍"}}
          ] do
        render_hook(lv_idor, event, payload)
        assert Process.alive?(lv_idor.pid)
        refute has_element?(lv_idor, "#flash-error")
        assert has_element?(lv_idor, "#messages-scroll-container[data-room-id='#{general.id}']")
      end
    end
  end

  describe "F18: auto-growing textarea composer and ChatScroll polish" do
    test "renders textarea composer, edit textarea, ChatScroll attributes, jump-to-bottom pill, multiline messages, and data-reset-seq",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, doomed} = Chat.send_message(bob_scope, general.id, "doomed parent", :web)
      {:ok, lv, html} = conn |> log_in_user(alice) |> live(~p"/")

      refute html =~ "opacity-0"
      assert has_element?(lv, "#chat-composer.shrink-0.pb-safe")

      assert has_element?(
               lv,
               "#message-form textarea.min-w-0[phx-hook='Composer'][rows='1'][enterkeyhint='send'][phx-debounce='250'][data-reset-seq='0']"
             )

      assert has_element?(lv, "#mention-autocomplete[phx-update='ignore'][hidden]")
      assert has_element?(lv, "#jump-to-bottom-btn[phx-update='ignore'][hidden]")

      assert has_element?(
               lv,
               "#messages-scroll-container[phx-hook='ChatScroll'][data-room-id='#{general.id}'][data-oldest-id='#{doomed.id}']"
             )

      assert has_element?(lv, "#attach-image-btn.min-h-9.min-w-9")

      # Multiline message preserves newlines and formats mentions on later lines; increments data-reset-seq
      lv
      |> form("#message-form", message: %{body: "line one\nline two\n@bob"})
      |> render_submit()

      assert has_element?(lv, "#message-form textarea[data-reset-seq='1']")

      {:ok, messages} = Chat.list_messages(alice_scope, general.id)
      multiline = Enum.find(messages, &(&1.user_id == alice.id))
      assert multiline.body == "line one\nline two\n@bob"
      rendered = render(lv)
      assert rendered =~ "line one\nline two\n"
      assert rendered =~ "@bob"

      # Edit form uses auto-growing Composer textarea and preserves multiline edits
      lv |> element("#edit-msg-#{multiline.id}") |> render_click()

      assert has_element?(
               lv,
               "#edit-message-form textarea.min-w-0[phx-hook='Composer'][data-composer-mode='edit']"
             )

      assert has_element?(lv, "#cancel-edit-btn.min-h-9.min-w-9")

      lv
      |> form("#edit-message-form", edit: %{body: "edited first\nedited second"})
      |> render_submit()

      {:ok, edited} = Chat.get_message(alice_scope, multiline.id)
      assert edited.body == "edited first\nedited second"
      assert render(lv) =~ "edited first\nedited second"

      # Failed send (:invalid_reply_target) does NOT increment data-reset-seq and preserves draft
      lv |> element("#reply-msg-#{doomed.id}") |> render_click()
      from(m in Message, where: m.id == ^doomed.id) |> Repo.delete_all()

      lv
      |> form("#message-form", message: %{body: "keep this multiline\ndraft"})
      |> render_submit()

      assert has_element?(lv, "#message-form textarea[data-reset-seq='1']")
      assert render(lv) =~ "keep this multiline\ndraft</textarea>"
    end
  end

  describe "F19: web @username mention autocomplete candidates" do
    test "serializes room-scoped online-first candidates and syncs live across membership, presence, profile, and room changes",
         %{conn: conn} do
      Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      charlie = create_user!("charlie")
      zara = create_user!("zara")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      zara_scope = Scope.for_user(zara)

      {:ok, bob} =
        Accounts.update_user_profile(bob_scope, %{display_name: "Bob Online", status: "Available"})

      {:ok, zara} =
        Accounts.update_user_profile(zara_scope, %{display_name: "Zara Offline", status: "AFK"})

      {:ok, _lv_bob, _html} = build_conn() |> log_in_user(bob) |> live(~p"/")
      {:ok, lv_alice, html} = conn |> log_in_user(alice) |> live(~p"/")

      # Online users first, then offline alphabetical; excludes self; only public display keys
      candidates = extract_mention_candidates(html)
      assert Enum.map(candidates, & &1["username"]) == ["bob", "charlie", "zara"]
      assert Enum.map(candidates, & &1["online"]) == [true, false, false]

      assert Enum.all?(candidates, fn c ->
               Map.keys(c) |> Enum.sort() == ["display_name", "online", "status", "username"]
             end)

      # Private room scopes candidates strictly to room members (excludes non-members)
      {:ok, secret} =
        Chat.create_channel(alice_scope, %{name: "mention-vip", kind: "private"})

      {:ok, _, _} = Chat.invite_to_room(alice_scope, secret.id, zara.username)
      lv_alice |> element("#sidebar-room-#{secret.id} a") |> render_click()

      vip_candidates = extract_mention_candidates(render(lv_alice))
      assert Enum.map(vip_candidates, & &1["username"]) == ["zara"]
      assert Enum.map(vip_candidates, & &1["online"]) == [false]

      # Inviting Charlie live-syncs via {:room_members_updated, room_id}
      {:ok, _, _} = Chat.invite_to_room(alice_scope, secret.id, charlie.username)
      after_invite = extract_mention_candidates(render(lv_alice))
      assert Enum.map(after_invite, & &1["username"]) == ["charlie", "zara"]

      # Zara connects -> presence_diff flips Zara online and moves Zara ahead of offline Charlie
      {:ok, _lv_zara, _html} = build_conn() |> log_in_user(zara) |> live(~p"/")
      after_presence = extract_mention_candidates(render(lv_alice))
      assert Enum.map(after_presence, & &1["username"]) == ["zara", "charlie"]
      assert Enum.map(after_presence, & &1["online"]) == [true, false]

      # Profile update live-syncs display_name & status, while stale updates are rejected
      {:ok, zara_v2} =
        Accounts.update_user_profile(Scope.for_user(zara), %{
          display_name: "Zara Fresh",
          status: "Shipping F19"
        })

      after_profile = extract_mention_candidates(render(lv_alice))
      zara_entry = Enum.find(after_profile, &(&1["username"] == "zara"))
      assert zara_entry["display_name"] == "Zara Fresh"
      assert zara_entry["status"] == "Shipping F19"

      stale_zara = %{
        zara_v2
        | display_name: "Zara Stale",
          status: "Stale",
          updated_at: DateTime.add(zara_v2.updated_at, -15, :second)
      }

      send(lv_alice.pid, {:user_profile_updated, stale_zara})
      after_stale = extract_mention_candidates(render(lv_alice))
      assert Enum.find(after_stale, &(&1["username"] == "zara"))["display_name"] == "Zara Fresh"

      # Leaving sole remaining room clears active room and composer cleanly
      from(rm in RoomMembership, where: rm.user_id == ^alice.id and rm.room_id != ^secret.id)
      |> Repo.delete_all()

      lv_alice |> element("#leave-room-btn") |> render_click()
      refute has_element?(lv_alice, "#message-form")
    end
  end

  describe "F20: web image uploads, inline thumbnails, and full-screen lightbox" do
    test "uploads PNG, JPEG, GIF, and WebP captionlessly, renders inline thumbnails, and supports full lightbox lifecycle and IDOR guards",
         %{conn: conn} do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, secret_bob} =
        Chat.create_channel(bob_scope, %{name: "bob-private-img", kind: "private"})

      {:ok, secret_msg} =
        Chat.send_message(bob_scope, secret_bob.id, "secret img", :web,
          attachments: [%{filename: "secret.png", data: valid_png()}]
        )

      [secret_att] = secret_msg.attachments

      {:ok, random_msg} =
        Chat.send_message(bob_scope, random.id, "random img", :web,
          attachments: [%{filename: "random.png", data: valid_png()}]
        )

      [random_att] = random_msg.attachments

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")
      assert has_element?(lv, "section[phx-drop-target]")

      upload =
        file_input(lv, "#message-form", :images, [
          %{name: "pic.png", content: valid_png(), type: "image/png"},
          %{name: "photo.jpg", content: valid_jpeg(), type: "image/jpeg"},
          %{name: "anim.gif", content: valid_gif(), type: "image/gif"},
          %{name: "snap.webp", content: valid_webp(), type: "image/webp"}
        ])

      for name <- ["pic.png", "photo.jpg", "anim.gif", "snap.webp"] do
        chunk_html = render_upload(upload, name)
        assert chunk_html =~ "100%"
      end

      assert has_element?(lv, "#upload-preview-strip")
      assert has_element?(lv, "#upload-preview-strip button.min-h-9.min-w-9")
      refute render(lv) =~ "opacity-0"

      # Captionless submit sends all 4 images cleanly
      lv |> form("#message-form", message: %{body: ""}) |> render_submit()
      rendered = render(lv)
      refute has_element?(lv, "#upload-preview-strip")
      refute rendered =~ "opacity-0"

      {:ok, [img_msg]} = Chat.list_messages(alice_scope, general.id)
      assert img_msg.body == ""
      assert length(img_msg.attachments) == 4

      assert Enum.map(img_msg.attachments, & &1.filename) == [
               "pic.png",
               "photo.jpg",
               "anim.gif",
               "snap.webp"
             ]

      for att <- img_msg.attachments do
        assert has_element?(
                 lv,
                 "#messages-#{img_msg.id} #attachment-thumb-#{att.id} img[src='/attachments/#{att.id}'][loading='lazy'][width='#{att.width}'][height='#{att.height}']"
               )
      end

      # Captionless image message has no empty body div and retains touch-friendly actions
      refute has_element?(lv, "#messages-#{img_msg.id} div.whitespace-pre-wrap")
      assert has_element?(lv, "#reply-msg-#{img_msg.id}.min-h-9.min-w-9")

      [first_att | _] = img_msg.attachments

      # Open Lightbox and verify metadata, download link, >=36px controls, and zero opacity-0
      lv |> element("#attachment-thumb-#{first_att.id}") |> render_click()
      assert has_element?(lv, "#image-lightbox[role='dialog'][aria-modal='true']")
      assert has_element?(lv, "#lightbox-image[src='/attachments/#{first_att.id}']")
      assert has_element?(lv, "#lightbox-filename", "pic.png")
      assert has_element?(lv, "#lightbox-meta", "3×2")

      assert has_element?(
               lv,
               "#lightbox-download-link[href='/attachments/#{first_att.id}'][download].min-h-9.min-w-9"
             )

      assert has_element?(lv, "#close-lightbox-btn.min-h-9.min-w-9")
      refute render(lv) =~ "opacity-0"

      # Dismiss via close button
      lv |> element("#close-lightbox-btn") |> render_click()
      refute has_element?(lv, "#image-lightbox")

      # Dismiss via backdrop click
      lv |> element("#attachment-thumb-#{first_att.id}") |> render_click()
      assert has_element?(lv, "#image-lightbox")
      lv |> element("#image-lightbox-backdrop") |> render_click()
      refute has_element?(lv, "#image-lightbox")

      # Dismiss via Esc (close_overlays)
      lv |> element("#attachment-thumb-#{first_att.id}") |> render_click()
      assert has_element?(lv, "#image-lightbox")
      render_hook(lv, "close_overlays", %{})
      refute has_element?(lv, "#image-lightbox")

      # Dismiss via room switch
      lv |> element("#attachment-thumb-#{first_att.id}") |> render_click()
      assert has_element?(lv, "#image-lightbox")
      lv |> element("#sidebar-room-#{random.id} a") |> render_click()
      refute has_element?(lv, "#image-lightbox")

      # Switch back, open lightbox on Bob's message, and verify parent deletion closes lightbox live
      {:ok, bob_img_msg} =
        Chat.send_message(bob_scope, general.id, "watch this vanish", :web,
          attachments: [%{filename: "bob.png", data: valid_png()}]
        )

      [bob_att] = bob_img_msg.attachments
      lv |> element("#sidebar-room-#{general.id} a") |> render_click()
      lv |> element("#attachment-thumb-#{bob_att.id}") |> render_click()
      assert has_element?(lv, "#image-lightbox")
      {:ok, _} = Chat.delete_message(bob_scope, bob_img_msg.id)
      _ = render(lv)
      refute has_element?(lv, "#image-lightbox")

      # Lightbox IDOR & malformed payload protection
      for bad_payload <- [
            %{"message-id" => secret_msg.id, "attachment-id" => secret_att.id},
            %{"message-id" => random_msg.id, "attachment-id" => random_att.id},
            %{"message-id" => img_msg.id, "attachment-id" => random_att.id},
            %{"message-id" => 123, "attachment-id" => "abc"},
            %{"message-id" => <<0xFF>>, "attachment-id" => first_att.id},
            %{}
          ] do
        render_hook(lv, "open_lightbox", bad_payload)
        assert Process.alive?(lv.pid)
        refute has_element?(lv, "#image-lightbox")
      end
    end

    test "enforces preflight errors (.svg, >5MB, 5 files), 50% in-progress guard, server ImageValidator rejections, and :image_upload rate limit",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")

      # 1. Preflight rejection: .svg (:not_accepted)
      svg_upload =
        file_input(lv, "#message-form", :images, [
          %{name: "evil.svg", content: "<svg></svg>", type: "image/svg+xml"}
        ])

      assert {:error, [[_ref, :not_accepted]]} = render_upload(svg_upload, "evil.svg")
      assert render(lv) =~ "Unsupported file type"

      # Clear errored entry cleanly
      lv |> element("#upload-preview-strip button[phx-click='cancel_upload']") |> render_click()
      refute has_element?(lv, "#upload-preview-strip")

      # 2. Preflight rejection: >5MB (:too_large)
      big_upload =
        file_input(lv, "#message-form", :images, [
          %{name: "huge.png", content: :binary.copy(<<0>>, 5_000_001), type: "image/png"}
        ])

      assert {:error, [[_ref, :too_large]]} = render_upload(big_upload, "huge.png")
      assert render(lv) =~ "File is too large"
      lv |> element("#upload-preview-strip button[phx-click='cancel_upload']") |> render_click()

      # 3. Preflight rejection: 5 files (:too_many_files) + blocked submit preserves draft
      five_upload =
        file_input(
          lv,
          "#message-form",
          :images,
          for(i <- 1..5, do: %{name: "p#{i}.png", content: valid_png(), type: "image/png"})
        )

      change_html = lv |> form("#message-form") |> render_change(five_upload)
      assert change_html =~ "up to 4 images"
      assert {:error, :not_allowed} = render_upload(five_upload, "p5.png")

      lv |> form("#message-form", message: %{body: "blocked five draft"}) |> render_submit()
      assert Process.alive?(lv.pid)
      assert has_element?(lv, "#message-form textarea", "blocked five draft")

      # Start fresh LiveView for remaining tests to avoid residual 5-entry state
      {:ok, lv2, _html} = build_conn() |> log_in_user(alice) |> live(~p"/")

      # 4. In-progress 50% submit guard (zero ArgumentError crash)
      partial =
        file_input(lv2, "#message-form", :images, [
          %{name: "slow.jpg", content: valid_jpeg(), type: "image/jpeg"}
        ])

      assert render_upload(partial, "slow.jpg", 50) =~ "50%"
      lv2 |> form("#message-form", message: %{body: "too early draft"}) |> render_submit()
      assert Process.alive?(lv2.pid)
      assert render(lv2) =~ "still uploading"
      assert has_element?(lv2, "#message-form textarea", "too early draft")

      assert render_upload(partial, "slow.jpg", 50) =~ "100%"
      lv2 |> form("#message-form", message: %{body: "now ready caption"}) |> render_submit()
      assert render(lv2) =~ "now ready caption"
      refute has_element?(lv2, "#flash-error")

      # 5. Server-side disguised SVG (fake.png) rejected by ImageValidator and discarded
      disguised_svg =
        file_input(lv2, "#message-form", :images, [
          %{name: "fake.png", content: "<svg onload=alert(1)></svg>", type: "image/png"}
        ])

      assert render_upload(disguised_svg, "fake.png") =~ "100%"
      lv2 |> form("#message-form", message: %{body: "svg draft"}) |> render_submit()
      assert render(lv2) =~ "Unsupported image format"
      assert has_element?(lv2, "#message-form textarea", "svg draft")
      refute has_element?(lv2, "#upload-preview-strip")

      # 6. Server-side corrupt PNG rejected and discarded
      corrupt_png =
        file_input(lv2, "#message-form", :images, [
          %{
            name: "broken.png",
            content: <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0>>,
            type: "image/png"
          }
        ])

      assert render_upload(corrupt_png, "broken.png") =~ "100%"
      lv2 |> form("#message-form", message: %{body: "corrupt draft"}) |> render_submit()
      assert render(lv2) =~ "not a valid or readable image"
      assert has_element?(lv2, "#message-form textarea", "corrupt draft")

      # 7. Server-side 4097x1 PNG dimension bomb rejected and discarded
      bomb_png =
        file_input(lv2, "#message-form", :images, [
          %{name: "bomb.png", content: png_dimension_bomb(), type: "image/png"}
        ])

      assert render_upload(bomb_png, "bomb.png") =~ "100%"
      lv2 |> form("#message-form", message: %{body: "bomb draft"}) |> render_submit()
      assert render(lv2) =~ "dimensions are too large"
      assert has_element?(lv2, "#message-form textarea", "bomb draft")

      # Only the single valid slow.jpg message was persisted so far
      {:ok, msgs} = Chat.list_messages(alice_scope, general.id)
      assert length(msgs) == 1

      # 8. :image_upload rate limit preserves draft & postponed image
      original_limits = Application.get_env(:freechat, :rate_limits)

      on_exit(fn ->
        Application.put_env(:freechat, :rate_limits, original_limits)
        Freechat.RateLimiter.reset!()
      end)

      Application.put_env(
        :freechat,
        :rate_limits,
        Keyword.put(original_limits, :image_upload, {1, 3_600_000})
      )

      Freechat.RateLimiter.reset!()

      u1 =
        file_input(lv2, "#message-form", :images, [
          %{name: "first.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(u1, "first.png") =~ "100%"
      lv2 |> form("#message-form", message: %{body: "rate limit ok"}) |> render_submit()
      assert render(lv2) =~ "rate limit ok"
      refute has_element?(lv2, "#flash-error")

      u2 =
        file_input(lv2, "#message-form", :images, [
          %{name: "second.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(u2, "second.png") =~ "100%"
      lv2 |> form("#message-form", message: %{body: "rate limited draft"}) |> render_submit()
      assert has_element?(lv2, "#flash-error", "uploading images too fast")
      assert has_element?(lv2, "#message-form textarea", "rate limited draft")
      assert has_element?(lv2, "#upload-preview-strip")

      {:ok, msgs_after} = Chat.list_messages(alice_scope, general.id)
      assert length(msgs_after) == 2
    end

    test "handles safe cancel_upload (valid, double-cancel, malformed, UTF-8), typing target isolation, and room-switch upload cleanup",
         %{conn: conn} do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      bob = create_user!("bob")
      alice_scope = Scope.for_user(alice)

      {:ok, lv_bob, _html} = build_conn() |> log_in_user(bob) |> live(~p"/")
      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")

      # Selecting a file does NOT broadcast typing indicator to peers
      upload =
        file_input(lv, "#message-form", :images, [
          %{name: "cancel_me.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(upload, "cancel_me.png") =~ "100%"
      assert has_element?(lv, "#upload-preview-strip")
      refute render(lv_bob) =~ "@alice is typing..."

      # Extract ref for double-cancel test, click cancel button, then replay cancel + malformed payloads
      [ref] =
        render(lv)
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#upload-preview-strip button[phx-click='cancel_upload']")
        |> LazyHTML.attribute("phx-value-ref")

      lv |> element("#cancel-upload-#{ref}") |> render_click()
      refute has_element?(lv, "#upload-preview-strip")

      for bad_payload <- [
            %{"ref" => ref},
            %{"ref" => "nonexistent-ref"},
            %{"ref" => <<0xFF, 0xFE>>},
            %{"ref" => 123},
            %{"ref" => %{"nested" => true}},
            %{}
          ] do
        render_hook(lv, "cancel_upload", bad_payload)
        assert Process.alive?(lv.pid)
      end

      # Upload in #general, switch to #random -> pending upload cancels and does NOT leak to #random
      leak_upload =
        file_input(lv, "#message-form", :images, [
          %{name: "no_leak.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(leak_upload, "no_leak.png") =~ "100%"
      assert has_element?(lv, "#upload-preview-strip")

      lv |> element("#sidebar-room-#{random.id} a") |> render_click()
      refute has_element?(lv, "#upload-preview-strip")

      lv |> form("#message-form", message: %{body: "clean text in random"}) |> render_submit()
      {:ok, [random_msg]} = Chat.list_messages(alice_scope, random.id)
      assert random_msg.body == "clean text in random"
      assert random_msg.attachments == []
      {:ok, general_msgs} = Chat.list_messages(alice_scope, general.id)
      assert general_msgs == []
    end

    test "survives all 5 post-consume and post-cancel upload race vectors before UploadChannel :DOWN",
         %{conn: conn} do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")
      %{topic: topic, socket: %{host_uri: host_uri}} = :sys.get_state(lv.pid)

      # Vector 1A: deterministic double-submit before :DOWN (captionless + captioned)
      u1a =
        file_input(lv, "#message-form", :images, [
          %{name: "v1a.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(u1a, "v1a.png") =~ "100%"

      _state =
        send_queued_while_suspended(lv, [
          channel_submit_msg(topic, "v1a-1", ""),
          channel_submit_msg(topic, "v1a-2", "")
        ])

      assert Process.alive?(lv.pid)
      {:ok, [msg1a]} = Chat.list_messages(alice_scope, general.id)
      assert msg1a.body == ""
      assert length(msg1a.attachments) == 1
      assert hd(msg1a.attachments).filename == "v1a.png"

      # Vector 1B: natural concurrent Task.async double render_submit
      u1b =
        file_input(lv, "#message-form", :images, [
          %{name: "v1b.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(u1b, "v1b.png") =~ "100%"

      t1 =
        Task.async(fn -> lv |> form("#message-form", message: %{body: ""}) |> render_submit() end)

      t2 =
        Task.async(fn -> lv |> form("#message-form", message: %{body: ""}) |> render_submit() end)

      Task.await_many([t1, t2], 5_000)

      assert Process.alive?(lv.pid)
      refute has_element?(lv, "#upload-preview-strip")
      {:ok, msgs_after_1b} = Chat.list_messages(alice_scope, general.id)
      assert length(msgs_after_1b) == 2

      # Vector 2: submit followed immediately by cancel_upload(ref) before :DOWN
      u2 =
        file_input(lv, "#message-form", :images, [
          %{name: "v2.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(u2, "v2.png") =~ "100%"
      v2_ref = extract_upload_ref(render(lv), "v2.png")

      _state =
        send_queued_while_suspended(lv, [
          channel_submit_msg(topic, "v2-submit", "vector two"),
          channel_event_msg(topic, "v2-cancel", "click", "cancel_upload", %{"ref" => v2_ref})
        ])

      assert Process.alive?(lv.pid)
      {:ok, msgs_after_2} = Chat.list_messages(alice_scope, general.id)
      assert length(msgs_after_2) == 3
      assert List.last(msgs_after_2).body == "vector two"
      assert length(List.last(msgs_after_2).attachments) == 1

      # Vector 3A: submit followed immediately by live_patch to #random before :DOWN
      u3a =
        file_input(lv, "#message-form", :images, [
          %{name: "v3a.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(u3a, "v3a.png") =~ "100%"
      random_url = URI.merge(host_uri, ~p"/rooms/#{random.id}") |> to_string()

      state_3a =
        send_queued_while_suspended(lv, [
          channel_submit_msg(topic, "v3a-submit", "vector three patch"),
          channel_patch_msg(topic, "v3a-patch", random_url)
        ])

      assert Process.alive?(lv.pid)
      assert state_3a.socket.assigns.active_room_id == random.id
      {:ok, msgs_after_3a} = Chat.list_messages(alice_scope, general.id)
      assert length(msgs_after_3a) == 4
      {:ok, random_msgs} = Chat.list_messages(alice_scope, random.id)
      assert random_msgs == []
      render_patch(lv, ~p"/rooms/#{random.id}")
      refute has_element?(lv, "#upload-preview-strip")

      # Vector 3B: submit followed immediately by leave_room before :DOWN
      {:ok, temp_chan} = Chat.create_channel(alice_scope, %{name: "race-leave", kind: "public"})

      {:ok, lv_leave, _html} =
        build_conn() |> log_in_user(alice) |> live(~p"/rooms/#{temp_chan.id}")

      %{topic: leave_topic} = :sys.get_state(lv_leave.pid)

      u3b =
        file_input(lv_leave, "#message-form", :images, [
          %{name: "v3b.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(u3b, "v3b.png") =~ "100%"

      state_3b =
        send_queued_while_suspended(lv_leave, [
          channel_submit_msg(leave_topic, "v3b-submit", "bye race room"),
          channel_event_msg(leave_topic, "v3b-leave", "click", "leave_room", %{})
        ])

      assert Process.alive?(lv_leave.pid)
      assert state_3b.socket.assigns.active_room_id == general.id
      assert state_3b.socket.assigns.flash["info"] == "Left channel."
      refute Enum.any?(Chat.list_sidebar_rooms(alice_scope), &(&1.id == temp_chan.id))
      assert Repo.aggregate(from(m in Message, where: m.room_id == ^temp_chan.id), :count) == 1

      # Vector 4: ImageValidator rejection double-submit before :DOWN + clean recovery
      {:ok, lv4, _html} = build_conn() |> log_in_user(alice) |> live(~p"/")
      %{topic: topic4} = :sys.get_state(lv4.pid)

      u4 =
        file_input(lv4, "#message-form", :images, [
          %{name: "fake.png", content: "<svg></svg>", type: "image/png"}
        ])

      assert render_upload(u4, "fake.png") =~ "100%"

      state4 =
        send_queued_while_suspended(lv4, [
          channel_submit_msg(topic4, "v4-1", ""),
          channel_submit_msg(topic4, "v4-2", "")
        ])

      assert Process.alive?(lv4.pid)
      assert state4.socket.assigns.flash["error"] =~ "Unsupported image format"
      {:ok, msgs_after_4} = Chat.list_messages(alice_scope, general.id)
      assert length(msgs_after_4) == 4

      u4_recover =
        file_input(lv4, "#message-form", :images, [
          %{name: "recover4.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(u4_recover, "recover4.png") =~ "100%"
      lv4 |> form("#message-form", message: %{body: "recovered v4"}) |> render_submit()
      refute has_element?(lv4, "#flash-error")
      {:ok, msgs_after_4_rec} = Chat.list_messages(alice_scope, general.id)
      assert length(msgs_after_4_rec) == 5

      # Vector 5A: sibling cancel at 50% + immediate submit before :DOWN (no ArgumentError / no still-uploading)
      {:ok, lv5, _html} = build_conn() |> log_in_user(alice) |> live(~p"/")
      %{topic: topic5} = :sys.get_state(lv5.pid)

      u5_50 =
        file_input(lv5, "#message-form", :images, [
          %{name: "keep50.png", content: valid_png(), type: "image/png"},
          %{name: "drop50.jpg", content: valid_jpeg(), type: "image/jpeg"}
        ])

      assert render_upload(u5_50, "keep50.png") =~ "100%"
      assert render_upload(u5_50, "drop50.jpg", 50) =~ "50%"
      drop50_ref = extract_upload_ref(render(lv5), "drop50.jpg")

      state5_50 =
        send_queued_while_suspended(lv5, [
          channel_event_msg(topic5, "v5-cancel-50", "click", "cancel_upload", %{
            "ref" => drop50_ref
          }),
          channel_submit_msg(topic5, "v5-submit-50", "only keep50")
        ])

      assert Process.alive?(lv5.pid)
      refute Map.has_key?(state5_50.socket.assigns.flash, "error")
      {:ok, msgs_after_50} = Chat.list_messages(alice_scope, general.id)
      keep50_msg = List.last(msgs_after_50)
      assert keep50_msg.body == "only keep50"
      assert Enum.map(keep50_msg.attachments, & &1.filename) == ["keep50.png"]

      # Vector 5B: sibling cancel at 100% + immediate submit before :DOWN (zero :noproc)
      {:ok, lv5b, _html} = build_conn() |> log_in_user(alice) |> live(~p"/")
      %{topic: topic5b} = :sys.get_state(lv5b.pid)

      u5_100 =
        file_input(lv5b, "#message-form", :images, [
          %{name: "keep100.png", content: valid_png(), type: "image/png"},
          %{name: "drop100.jpg", content: valid_jpeg(), type: "image/jpeg"}
        ])

      assert render_upload(u5_100, "keep100.png") =~ "100%"
      assert render_upload(u5_100, "drop100.jpg") =~ "100%"
      drop100_ref = extract_upload_ref(render(lv5b), "drop100.jpg")

      state5_100 =
        send_queued_while_suspended(lv5b, [
          channel_event_msg(topic5b, "v5-cancel-100", "click", "cancel_upload", %{
            "ref" => drop100_ref
          }),
          channel_submit_msg(topic5b, "v5-submit-100", "only keep100")
        ])

      assert Process.alive?(lv5b.pid)
      refute Map.has_key?(state5_100.socket.assigns.flash, "error")
      {:ok, msgs_after_100} = Chat.list_messages(alice_scope, general.id)
      keep100_msg = List.last(msgs_after_100)
      assert keep100_msg.body == "only keep100"
      assert Enum.map(keep100_msg.attachments, & &1.filename) == ["keep100.png"]

      # Vector 5C: post-consume immediate follow-up upload queued before first entry's :DOWN
      {:ok, lv5c, _html} = build_conn() |> log_in_user(alice) |> live(~p"/")
      %{topic: topic5c} = :sys.get_state(lv5c.pid)

      u5_first =
        file_input(lv5c, "#message-form", :images, [
          %{name: "first5c.png", content: valid_png(), type: "image/png"}
        ])

      assert render_upload(u5_first, "first5c.png") =~ "100%"

      u5_next =
        file_input(lv5c, "#message-form", :images, [
          %{name: "second5c.jpg", content: valid_jpeg(), type: "image/jpeg"}
        ])

      on_exit(fn ->
        if Process.alive?(lv5c.pid), do: :sys.resume(lv5c.pid)
      end)

      :ok = :sys.suspend(lv5c.pid)
      {:message_queue_len, base_len} = Process.info(lv5c.pid, :message_queue_len)
      send(lv5c.pid, channel_submit_msg(topic5c, "v5c-submit-a", "msg first5c"))

      next_task = Task.async(fn -> render_upload(u5_next, "second5c.jpg") end)

      :ok =
        await_mailbox_len(
          lv5c.pid,
          base_len + 2,
          System.monotonic_time(:millisecond) + 2_000
        )

      :ok = :sys.resume(lv5c.pid)
      assert Task.await(next_task, 5_000) =~ "100%"

      lv5c |> form("#message-form", message: %{body: "msg second5c"}) |> render_submit()
      assert Process.alive?(lv5c.pid)
      refute has_element?(lv5c, "#upload-preview-strip")

      {:ok, final_msgs} = Chat.list_messages(alice_scope, general.id)
      last_two = Enum.take(final_msgs, -2)
      assert Enum.map(last_two, & &1.body) == ["msg first5c", "msg second5c"]

      assert Enum.map(last_two, fn msg -> Enum.map(msg.attachments, & &1.filename) end) == [
               ["first5c.png"],
               ["second5c.jpg"]
             ]
    end

    test "rejects 0-byte empty image files at preflight with friendly :empty error and recovers cleanly on cancel",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)

      assert FreechatWeb.ComposerComponents.upload_error_message(:empty, 5_000_000) ==
               "Image file is empty and cannot be uploaded."

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")

      empty_upload =
        file_input(lv, "#message-form", :images, [
          %{name: "empty.png", content: <<>>, type: "image/png"}
        ])

      change_html = lv |> form("#message-form") |> render_change(empty_upload)

      assert has_element?(
               lv,
               "[data-role='upload-entry-error']",
               "Image file is empty and cannot be uploaded."
             )

      assert change_html =~ "Image file is empty and cannot be uploaded."
      assert {:error, [[_ref, :empty]]} = render_upload(empty_upload, "empty.png")
      assert Process.alive?(lv.pid)

      # Blocked submit preserves draft and inserts 0 DB rows
      lv |> form("#message-form", message: %{body: "empty file draft"}) |> render_submit()
      assert Process.alive?(lv.pid)
      assert has_element?(lv, "#flash-error", "Image file is empty and cannot be uploaded.")
      assert has_element?(lv, "#message-form textarea", "empty file draft")
      assert {:ok, []} = Chat.list_messages(alice_scope, general.id)

      # Cancel clears preview strip cleanly
      lv |> element("#upload-preview-strip button[phx-click='cancel_upload']") |> render_click()
      refute has_element?(lv, "#upload-preview-strip")

      # Mixed batch [valid.png, empty.png]: valid reaches 100%, empty fails with :empty, cancelling empty lets valid submit
      mixed_upload =
        file_input(lv, "#message-form", :images, [
          %{name: "good.png", content: valid_png(), type: "image/png"},
          %{name: "zero.png", content: <<>>, type: "image/png"}
        ])

      assert render_upload(mixed_upload, "good.png") =~ "100%"

      assert has_element?(
               lv,
               "[data-role='upload-entry-error']",
               "Image file is empty and cannot be uploaded."
             )

      assert {:error, [:empty]} = render_upload(mixed_upload, "zero.png")

      zero_ref = extract_upload_ref(render(lv), "zero.png")
      lv |> element("#cancel-upload-#{zero_ref}") |> render_click()

      lv |> form("#message-form", message: %{body: "recovered after empty"}) |> render_submit()
      refute has_element?(lv, "#flash-error")
      refute has_element?(lv, "#upload-preview-strip")

      {:ok, [msg]} = Chat.list_messages(alice_scope, general.id)
      assert msg.body == "recovered after empty"
      assert Enum.map(msg.attachments, & &1.filename) == ["good.png"]
    end

    test "interpolates changeset error counts cleanly without raw %{count} placeholders and preserves postponed uploads on >4000-char caption",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("alice")
      alice_scope = Scope.for_user(alice)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")

      # Oversized 4001-char caption preserves postponed JPEG and interpolates max count
      cap_upload =
        file_input(lv, "#message-form", :images, [
          %{name: "cap.jpg", content: valid_jpeg(), type: "image/jpeg"}
        ])

      assert render_upload(cap_upload, "cap.jpg") =~ "100%"

      lv
      |> form("#message-form", message: %{body: String.duplicate("a", 4001)})
      |> render_submit()

      assert has_element?(lv, "#flash-error", "body: should be at most 4000 character(s)")
      refute render(lv) =~ "%{count}"
      assert has_element?(lv, "#upload-preview-strip")
      assert {:ok, []} = Chat.list_messages(alice_scope, general.id)

      # Retry with valid caption succeeds with postponed JPEG and clears error flash
      lv |> form("#message-form", message: %{body: "shortened caption"}) |> render_submit()
      refute has_element?(lv, "#flash-error")
      refute has_element?(lv, "#upload-preview-strip")

      {:ok, [msg]} = Chat.list_messages(alice_scope, general.id)
      assert msg.body == "shortened caption"
      assert Enum.map(msg.attachments, & &1.filename) == ["cap.jpg"]

      # Channel creation & topic modals also interpolate %{count} cleanly
      lv |> element("#new-channel-btn") |> render_click()

      lv
      |> form("#new-channel-form", channel: %{name: "a", topic: "", kind: "public"})
      |> render_submit()

      chan_err_html = render(lv)
      assert chan_err_html =~ "should be at least 2 character(s)"
      refute chan_err_html =~ "%{count}"

      lv
      |> form("#new-channel-form", channel: %{name: "topic-len", topic: "", kind: "public"})
      |> render_submit()

      lv |> element("#edit-topic-btn") |> render_click()

      lv
      |> form("#edit-topic-form", topic: %{topic: String.duplicate("t", 201)})
      |> render_submit()

      topic_err_html = render(lv)
      assert topic_err_html =~ "should be at most 200 character(s)"
      refute topic_err_html =~ "%{count}"
    end
  end

  describe "Tier-5 pagination, cross-tab unread sync, reply quotes, and role-change hardening" do
    test "survives unknown LiveView events and paginates older messages even after oldest cursor is deleted (T5-W3, T5-W6)",
         %{conn: conn} do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_cl_alice")
      alice_scope = Scope.for_user(alice)

      base_dt = DateTime.add(DateTime.utc_now(), -120, :second)

      msgs =
        for i <- 1..60 do
          {:ok, m} = Chat.send_message(alice_scope, general.id, "cl-hist-#{i}", :web)
          ts = DateTime.add(base_dt, i, :second)
          from(x in Message, where: x.id == ^m.id) |> Repo.update_all(set: [inserted_at: ts])
          %{m | inserted_at: ts}
        end

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")

      # T5-W3: unknown event is safely ignored
      _ = render_hook(lv, "unknown_t5_chat_event", %{"a" => 1})
      assert Process.alive?(lv.pid)

      assert has_element?(lv, "#load-older-btn")

      # Delete oldest loaded message (msg 11) before clicking Load older
      msg11 = Enum.at(msgs, 10)
      assert {:ok, _} = Chat.delete_message(alice_scope, msg11.id)
      _ = render(lv)

      lv |> element("#load-older-btn") |> render_click()
      html = render(lv)
      assert html =~ "cl-hist-1"
      assert html =~ "cl-hist-10"
      refute has_element?(lv, "#load-older-btn")
    end

    test "multi-tab unread badges and page titles live-sync on cross-tab read and remote unread deletion (T5-W7)" do
      [_general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_sync_alice")
      bob = create_user!("t5_sync_bob")
      bob_scope = Scope.for_user(bob)

      {:ok, lv_a, _html} = build_conn() |> log_in_user(alice) |> live(~p"/")
      {:ok, lv_b, _html} = build_conn() |> log_in_user(alice) |> live(~p"/")

      {:ok, m1} = Chat.send_message(bob_scope, random.id, "ping random 1", :web)
      assert has_element?(lv_a, "#sidebar-room-#{random.id} [data-role='unread-badge']", "1")
      assert page_title(lv_a) == "(1) #general"

      # Tab B opens #random -> Tab A's sidebar badge and title clear live without reload
      lv_b |> element("#sidebar-room-#{random.id} a") |> render_click()
      _ = render(lv_a)
      refute has_element?(lv_a, "#sidebar-room-#{random.id} [data-role='unread-badge']")
      assert page_title(lv_a) == "#general"

      # Tab B switches back to #general; Bob posts then deletes unread message in #random -> Tab A clears live
      lv_b
      |> element("#sidebar-room-#{hd(Chat.list_sidebar_rooms(Scope.for_user(alice))).id} a")
      |> render_click()

      {:ok, m2} = Chat.send_message(bob_scope, random.id, "ephemeral unread", :web)
      assert has_element?(lv_a, "#sidebar-room-#{random.id} [data-role='unread-badge']", "1")

      {:ok, _} = Chat.delete_message(bob_scope, m2.id)
      _ = render(lv_a)
      refute has_element?(lv_a, "#sidebar-room-#{random.id} [data-role='unread-badge']")
      assert page_title(lv_a) == "#general"
      assert m1.id != m2.id
    end

    test "renders image filename in reply quote, live-refreshes child reply quote on parent edit, and clears reaction picker on role promotion (T5-W10a, T5-W10d, T5-W10e)" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_rq_alice")
      bob = create_user!("t5_rq_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      # T5-W10a: reply to captionless image displays filename in reply quote
      {:ok, img_parent} =
        Chat.send_message(alice_scope, general.id, "", :web,
          attachments: [%{filename: "diagram.png", data: valid_png()}]
        )

      {:ok, img_reply} =
        Chat.send_message(bob_scope, general.id, "looks good", :web, reply_to_id: img_parent.id)

      # T5-W10d: parent edit refreshes child reply quote live
      {:ok, text_parent} =
        Chat.send_message(alice_scope, general.id, "original parent text", :web)

      {:ok, text_child} =
        Chat.send_message(bob_scope, general.id, "reply to parent", :web,
          reply_to_id: text_parent.id
        )

      {:ok, lv_bob, _html} = build_conn() |> log_in_user(bob) |> live(~p"/")

      assert has_element?(
               lv_bob,
               "#messages-#{img_reply.id} [data-role='reply-quote']",
               "[Image] diagram.png"
             )

      assert has_element?(
               lv_bob,
               "#messages-#{text_child.id} [data-role='reply-quote']",
               "original parent text"
             )

      {:ok, _} = Chat.edit_message(alice_scope, text_parent.id, "edited parent text")

      assert has_element?(
               lv_bob,
               "#messages-#{text_child.id} [data-role='reply-quote']",
               "edited parent text"
             )

      # T5-W10e: owner leave promoting Bob clears Bob's open reaction picker across stream reset
      {:ok, priv} = Chat.create_channel(alice_scope, %{name: "t5-role-priv", kind: :private})
      {:ok, _, _} = Chat.invite_to_room(alice_scope, priv.id, bob.username)
      {:ok, alice_msg} = Chat.send_message(alice_scope, priv.id, "owner msg", :web)

      lv_bob |> element("#sidebar-room-#{priv.id} a") |> render_click()
      lv_bob |> element("#react-btn-#{alice_msg.id}") |> render_click()
      assert has_element?(lv_bob, "#reaction-picker-#{alice_msg.id}")

      :ok = Chat.leave_room(alice_scope, priv.id)
      _ = render(lv_bob)
      refute has_element?(lv_bob, "#reaction-picker-#{alice_msg.id}")
      assert has_element?(lv_bob, "#delete-msg-#{alice_msg.id}")
    end
  end

  describe "ChatLive hardening: DM modal guards, active-room re-patch, and coalesced refreshes" do
    test "hides topic and invite buttons in DMs and rejects opening those modals", %{conn: conn} do
      Chat.ensure_default_rooms!()
      alice = create_user!("dm_guard_alice")
      bob = create_user!("dm_guard_bob")
      alice_scope = Scope.for_user(alice)
      {:ok, dm} = Chat.get_or_create_dm(alice_scope, bob.username)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/rooms/#{dm.id}")

      refute has_element?(lv, "#edit-topic-btn")
      refute has_element?(lv, "#invite-member-btn")

      render_hook(lv, "open_modal", %{"modal" => "edit_topic"})
      refute has_element?(lv, "#chat-modal")

      render_hook(lv, "open_modal", %{"modal" => "invite"})
      refute has_element?(lv, "#chat-modal")

      assert has_element?(lv, "#open-members-btn")
      lv |> element("#open-members-btn") |> render_click()
      assert has_element?(lv, "#chat-modal")
    end

    test "re-patching the already-active room preserves reply bar and composer state", %{
      conn: conn
    } do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("repatch_alice")
      alice_scope = Scope.for_user(alice)
      {:ok, msg} = Chat.send_message(alice_scope, general.id, "keep my reply target", :web)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/rooms/#{general.id}")

      lv |> element("#reply-msg-#{msg.id}") |> render_click()
      assert has_element?(lv, "#reply-banner")

      lv |> element("#sidebar-room-#{general.id} a") |> render_click()
      assert has_element?(lv, "#reply-banner")
    end

    test "coalesces bursts of queued sidebar refresh signals into one sidebar query", %{
      conn: conn
    } do
      [_general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("coalesce_alice")
      bob = create_user!("coalesce_bob")
      bob_scope = Scope.for_user(bob)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")
      lv_pid = lv.pid
      parent = self()
      handler_id = "sidebar-coalesce-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:freechat, :repo, :query],
          fn _event, _measurements, metadata, _config ->
            query = Map.get(metadata, :query, "")

            if self() == lv_pid and query =~ "room_memberships" and query =~ "rooms" do
              send(parent, :sidebar_query)
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      {:ok, _} = Chat.send_message(bob_scope, random.id, "unread burst message", :web)
      _ = render(lv)
      _ = drain_sidebar_query_count(0)

      :sys.suspend(lv_pid)

      try do
        now = DateTime.utc_now()

        for _ <- 1..8 do
          send(lv_pid, {:room_activity, random.id, now})
          send(lv_pid, {:room_unread_updated, random.id})
        end
      after
        :sys.resume(lv_pid)
      end

      _ = render(lv)
      assert has_element?(lv, "#sidebar-room-#{random.id} [data-role='unread-badge']", "1")

      query_count = drain_sidebar_query_count(0)
      assert query_count == 1
    end

    test "scrubbed dual-topic public_user broadcast preserves own private fields", %{conn: conn} do
      Chat.ensure_default_rooms!()
      alice = create_user!("dual_topic_alice")
      alice_scope = Scope.for_user(alice)
      {:ok, alice} = Accounts.update_ssh_bell_mode(alice_scope, :all)
      orig_hash = alice.hashed_password
      assert is_binary(orig_hash)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/")

      # Deliver scrubbed public_user matching the same updated_at as current_user
      scrubbed = %{
        alice
        | hashed_password: nil,
          ssh_password_enabled: false,
          ssh_bell_mode: :off
      }

      send(lv.pid, {:user_profile_updated, scrubbed})
      _ = render(lv)

      assigns = :sys.get_state(lv.pid).socket.assigns
      assert assigns.current_user.hashed_password == orig_hash
      assert assigns.current_user.ssh_password_enabled == alice.ssh_password_enabled
      assert assigns.current_user.ssh_bell_mode == :all
      assert assigns.current_scope.user.hashed_password == orig_hash
      assert assigns.current_scope.user.ssh_bell_mode == :all
    end

    test "room patch closes open modal, resets topic form, and formats DM members title", %{
      conn: conn
    } do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("modal_patch_alice")
      bob = create_user!("modal_patch_bob")
      alice_scope = Scope.for_user(alice)

      {:ok, _} = Chat.update_room_topic(alice_scope, general.id, "General Topic")
      {:ok, _} = Chat.update_room_topic(alice_scope, random.id, "Random Topic")
      {:ok, dm} = Chat.get_or_create_dm(alice_scope, bob.username)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/rooms/#{general.id}")

      lv |> element("#edit-topic-btn") |> render_click()
      assert has_element?(lv, "#chat-modal input[name='topic[topic]'][value='General Topic']")

      lv |> element("#sidebar-room-#{random.id} a") |> render_click()
      refute has_element?(lv, "#chat-modal")

      lv |> element("#edit-topic-btn") |> render_click()
      assert has_element?(lv, "#chat-modal input[name='topic[topic]'][value='Random Topic']")

      lv |> element("#sidebar-room-#{dm.id} a") |> render_click()
      refute has_element?(lv, "#chat-modal")

      lv |> element("#open-members-btn") |> render_click()
      assert has_element?(lv, "#chat-modal", "Direct Message Members")
      refute has_element?(lv, "#chat-modal", "#dm Members")
    end

    test "dead upload channel entry error does not block plain-text send", %{conn: conn} do
      [general | _] = Chat.ensure_default_rooms!()
      alice = create_user!("dead_upload_alice")

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live(~p"/rooms/#{general.id}")
      socket = :sys.get_state(lv.pid).socket

      dead_pid = spawn(fn -> :ok end)
      ref = Process.monitor(dead_pid)
      assert_receive {:DOWN, ^ref, :process, ^dead_pid, :normal}

      dead_entry = %{
        ref: "dead-entry-ref",
        uuid: "dead-entry-uuid",
        cancelled?: false,
        done?: false
      }

      upload = %{
        socket.assigns.uploads.images
        | entries: [dead_entry],
          errors: [{"dead-entry-ref", :too_large}],
          entry_refs_to_pids: %{"dead-entry-ref" => dead_pid}
      }

      patched_socket = %{
        socket
        | assigns: %{socket.assigns | uploads: %{socket.assigns.uploads | images: upload}}
      }

      assert {:sent, _next_socket, message} =
               Uploads.handle_send_submit(patched_socket, general.id, "plain text succeeds")

      assert message.body == "plain text succeeds"
    end
  end

  defp drain_sidebar_query_count(count) do
    receive do
      :sidebar_query -> drain_sidebar_query_count(count + 1)
    after
      0 -> count
    end
  end
end
