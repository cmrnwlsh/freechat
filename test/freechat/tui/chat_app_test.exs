defmodule Freechat.TUI.ChatAppTest do
  use Freechat.DataCase, async: false

  alias ExRatatui.CellSession
  alias ExRatatui.Event.{Key, Paste, Resize}
  alias ExRatatui.Frame
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Runtime
  alias ExRatatui.Session
  alias ExRatatui.Widgets.Image, as: ImageWidget
  alias ExRatatui.Widgets.{Paragraph, Popup, WidgetList}
  alias Freechat.Accounts
  alias Freechat.Accounts.{Scope, User}
  alias Freechat.Chat
  alias Freechat.Chat.Emojis

  alias Freechat.TUI.{
    Autocomplete,
    ChatApp,
    ImageCache,
    MessageTags,
    Renderer,
    TextWrap,
    Timeline
  }

  alias FreechatWeb.Presence

  @logo_path Path.expand("../../../deps/ex_ratatui/assets/logo.png", __DIR__)

  defp create_user!(username) do
    {:ok, user} =
      Accounts.register_user(%{
        username: username,
        display_name: String.capitalize(username),
        password: "supersecretpassword"
      })

    user
  end

  defp inject_text(pid, text) do
    text
    |> String.graphemes()
    |> Enum.each(fn ch ->
      :ok = Runtime.inject_event(pid, %Key{code: ch, kind: "press", modifiers: []})
    end)
  end

  defp inject_enter(pid) do
    :ok = Runtime.inject_event(pid, %Key{code: "enter", kind: "press", modifiers: []})
  end

  defp render_to_string(state, width, height) do
    session = CellSession.new(width, height)
    widgets = ChatApp.render(state, %Frame{width: width, height: height})
    :ok = CellSession.draw(session, widgets)
    snap = CellSession.take_cells(session)
    :ok = CellSession.close(session)

    snap.cells
    |> Enum.chunk_every(snap.width)
    |> Enum.map_join("\n", fn row -> Enum.map_join(row, "", & &1.symbol) end)
  end

  test "sends ssh messages, handles slash commands including edit/delete/search/members/leave, and renders 3-column TUI" do
    [general, _random] = Chat.ensure_default_rooms!()
    alice = create_user!("alice")
    bob = create_user!("bob")
    alice_scope = Scope.for_user(alice)
    bob_scope = Scope.for_user(bob)

    # Seed > 50 messages to verify /older pagination
    for i <- 1..52 do
      {:ok, _} = Chat.send_message(bob_scope, general.id, "seed-#{i}", :web)
    end

    {:ok, tui_pid} = ChatApp.start_link(name: nil, test_mode: {100, 30}, ssh_user: alice.username)

    on_exit(fn ->
      if Process.alive?(tui_pid) do
        try do
          GenServer.stop(tui_pid)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    snap = Runtime.snapshot(tui_pid)
    assert snap.mod == ChatApp
    assert snap.dimensions == {100, 30}

    # Verify /older loads seed-1 and seed-2 into TUI state
    inject_text(tui_pid, "/older")
    inject_enter(tui_pid)
    :sys.get_state(tui_pid)

    # Send, edit, search, and delete a message in #general
    inject_text(tui_pid, "hello from tui")
    inject_enter(tui_pid)

    inject_text(tui_pid, "/edit edited tui message")
    inject_enter(tui_pid)

    {:ok, msgs} = Chat.list_messages(alice_scope, general.id, limit: 10)
    assert Enum.any?(msgs, &(&1.body == "edited tui message" and &1.edited_at != nil))

    inject_text(tui_pid, "/search edited")
    inject_enter(tui_pid)
    :ok = Runtime.inject_event(tui_pid, %Key{code: "esc", kind: "press", modifiers: []})

    inject_text(tui_pid, "/delete")
    inject_enter(tui_pid)
    {:ok, msgs_after_del} = Chat.list_messages(alice_scope, general.id, limit: 10)
    refute Enum.any?(msgs_after_del, &(&1.body == "edited tui message"))

    # Create a private channel via /private, invite @bob, check /members, and /leave
    inject_text(tui_pid, "/private #ops Secret ops")
    inject_enter(tui_pid)
    inject_text(tui_pid, "/invite @bob")
    inject_enter(tui_pid)
    inject_text(tui_pid, "/members")
    inject_enter(tui_pid)
    :ok = Runtime.inject_event(tui_pid, %Key{code: "esc", kind: "press", modifiers: []})
    inject_text(tui_pid, "ops ping")
    inject_enter(tui_pid)

    bob_rooms = Chat.list_sidebar_rooms(bob_scope)
    ops_entry = Enum.find(bob_rooms, &(&1.name == "ops"))
    assert ops_entry != nil
    assert ops_entry.unread?

    inject_text(tui_pid, "/leave")
    inject_enter(tui_pid)
    refute Enum.any?(Chat.list_sidebar_rooms(alice_scope), &(&1.name == "ops"))

    # Open DM via /dm @bob and render buffer via CellSession
    inject_text(tui_pid, "/dm @bob")
    inject_enter(tui_pid)
    inject_text(tui_pid, "dm via ssh")
    inject_enter(tui_pid)

    {:ok, dm_room} = Chat.get_or_create_dm(bob_scope, "alice")
    {:ok, dm_msgs} = Chat.list_messages(bob_scope, dm_room.id)
    assert Enum.any?(dm_msgs, &(&1.body == "dm via ssh" and &1.origin == :ssh))

    # Receive live web message + edit over PubSub
    {:ok, web_msg} = Chat.send_message(bob_scope, dm_room.id, "reply from web", :web)
    {:ok, _} = Chat.edit_message(bob_scope, web_msg.id, "edited web reply")
    :sys.get_state(tui_pid)

    # Switch focus across panes with Tab / BackTab
    :ok = Runtime.inject_event(tui_pid, %Key{code: "tab", kind: "press", modifiers: []})
    :ok = Runtime.inject_event(tui_pid, %Key{code: "down", kind: "press", modifiers: []})
    :ok = Runtime.inject_event(tui_pid, %Key{code: "tab", kind: "press", modifiers: []})
    :ok = Runtime.inject_event(tui_pid, %Key{code: "back_tab", kind: "press", modifiers: []})

    # Verify clean quit via Ctrl+Q
    ref = Process.monitor(tui_pid)
    :ok = Runtime.inject_event(tui_pid, %Key{code: "q", kind: "press", modifiers: ["ctrl"]})
    assert_receive {:DOWN, ^ref, :process, ^tui_pid, :normal}, 1_000

    # Verify rendered CellSession buffer contains expected UI sections
    {:ok, mounted_state} = ChatApp.mount(ssh_user: alice.username)
    screen = render_to_string(mounted_state, 100, 30)
    assert screen =~ "Freechat SSH TUI"
    assert screen =~ "@alice"
    assert screen =~ "#general"
    assert screen =~ "Online"

    narrow_screen = render_to_string(mounted_state, 70, 24)
    refute narrow_screen =~ "Online ["
  end

  test "renders SlashCommands autocomplete, F1/Markdown Popup overlays, and Scrollbar" do
    [general, _random] = Chat.ensure_default_rooms!()
    alice = create_user!("alice")
    alice_scope = Scope.for_user(alice)

    for i <- 1..30 do
      {:ok, _} =
        Chat.send_message(alice_scope, general.id, "line-#{i} `code` **bold** @alice", :web)
    end

    {:ok, state} = ChatApp.mount(ssh_user: alice.username)

    widgets = ChatApp.render(state, %Frame{width: 100, height: 20})

    assert Enum.any?(widgets, fn {widget, _rect} ->
             match?(%ExRatatui.Widgets.Scrollbar{}, widget)
           end)

    assert render_to_string(state, 100, 20) =~ "line-30"

    # Slash command autocomplete appears on "/", moves with Down, completes on Tab
    {:noreply, state} = ChatApp.handle_event(%Key{code: "/", kind: "press", modifiers: []}, state)
    ac_screen = render_to_string(state, 100, 30)
    assert ac_screen =~ "/help"
    assert ac_screen =~ "/join"

    {:noreply, state} =
      ChatApp.handle_event(%Key{code: "down", kind: "press", modifiers: []}, state)

    assert state.autocomplete_idx == 1

    {:noreply, state} =
      ChatApp.handle_event(%Key{code: "tab", kind: "press", modifiers: []}, state)

    assert state.input_value == "/join "

    # Esc dismisses autocomplete popup
    :ok = ExRatatui.text_input_set_value(state.input, "/")
    state = %{state | input_value: "/", autocomplete_idx: 0, autocomplete_dismissed: false}
    assert render_to_string(state, 100, 30) =~ "Commands"

    {:noreply, state} =
      ChatApp.handle_event(%Key{code: "esc", kind: "press", modifiers: []}, state)

    assert state.autocomplete_dismissed
    refute render_to_string(state, 100, 30) =~ "Commands"

    # F1 opens Popup + Markdown help overlay; Esc closes it
    :ok = ExRatatui.text_input_set_value(state.input, "")
    state = %{state | input_value: "", autocomplete_dismissed: false}

    {:noreply, state} =
      ChatApp.handle_event(%Key{code: "f1", kind: "press", modifiers: []}, state)

    assert state.popup.title == "Freechat SSH Help"

    help_widgets = ChatApp.render(state, %Frame{width: 100, height: 30})

    assert Enum.any?(help_widgets, fn {widget, _rect} ->
             match?(%ExRatatui.Widgets.Popup{}, widget)
           end)

    help_screen = render_to_string(state, 100, 30)
    assert help_screen =~ "Keyboard Shortcuts"
    assert help_screen =~ "Esc to close"

    {:noreply, state} =
      ChatApp.handle_event(%Key{code: "esc", kind: "press", modifiers: []}, state)

    assert state.popup == nil

    # /search and /members render Markdown popups and dismiss cleanly with q / Enter
    {:ok, _} = Chat.send_message(alice_scope, general.id, "searchable_token_xyz", :ssh)
    :ok = ExRatatui.text_input_set_value(state.input, "/search searchable_token_xyz")
    state = %{state | input_value: "/search searchable_token_xyz"}

    {:noreply, state} =
      ChatApp.handle_event(%Key{code: "enter", kind: "press", modifiers: []}, state)

    assert state.popup.title == "Search: searchable_token_xyz"
    assert state.popup.markdown =~ "searchable_token_xyz"
    {:noreply, state} = ChatApp.handle_event(%Key{code: "q", kind: "press", modifiers: []}, state)
    assert state.popup == nil

    :ok = ExRatatui.text_input_set_value(state.input, "/members")
    state = %{state | input_value: "/members"}

    {:noreply, state} =
      ChatApp.handle_event(%Key{code: "enter", kind: "press", modifiers: []}, state)

    assert state.popup.title == "Room Members (1)"
    assert state.popup.markdown =~ "@alice"

    {:noreply, state} =
      ChatApp.handle_event(%Key{code: "enter", kind: "press", modifiers: []}, state)

    assert state.popup == nil
  end

  defp submit_command(state, command_text) do
    :ok = ExRatatui.text_input_set_value(state.input, command_text)

    state = %{
      state
      | input_value: command_text,
        autocomplete_idx: 0,
        autocomplete_dismissed: false
    }

    {:noreply, next_state} =
      ChatApp.handle_event(%Key{code: "enter", kind: "press", modifiers: []}, state)

    next_state
  end

  defp send_key(state, code, modifiers \\ []) do
    {:noreply, next_state} =
      ChatApp.handle_event(%Key{code: code, kind: "press", modifiers: modifiers}, state)

    next_state
  end

  defp draw_session_ansi(state, width, height, protocol) do
    session = Session.new(width, height)
    :ok = Session.set_image_protocol(session, protocol)
    :ok = Session.set_image_font_size(session, {10, 20})
    widgets = ChatApp.render(state, %Frame{width: width, height: height})
    :ok = Session.draw(session, widgets)
    ansi = Session.take_output(session)
    :ok = Session.close(session)
    {ansi, widgets}
  end

  defp wait_for_image_loaded(state, att_id) do
    gen = state.image_cache.generation
    assert_receive {:image_cache_result, ^att_id, ^gen, {:ok, %ImageWidget{} = img}}, 5_000

    {:noreply, loaded} =
      ChatApp.handle_info({:image_cache_result, att_id, gen, {:ok, img}}, state)

    loaded
  end

  defp render_text(state, width, height) do
    session = CellSession.new(width, height)
    widgets = ChatApp.render(state, %Frame{width: width, height: height})
    :ok = CellSession.draw(session, widgets)
    snap = CellSession.take_cells(session)
    :ok = CellSession.close(session)

    snap.cells
    |> Enum.chunk_every(snap.width)
    |> Enum.map_join("\n", &collapse_wide_row/1)
  end

  defp collapse_wide_row(cells), do: do_collapse_wide(cells, [])

  defp do_collapse_wide([], acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp do_collapse_wide([%{symbol: sym}, %{symbol: " "} | rest], acc) do
    if TextWrap.grapheme_width(sym) == 2 do
      do_collapse_wide(rest, [sym | acc])
    else
      do_collapse_wide([%{symbol: " "} | rest], [sym | acc])
    end
  end

  defp do_collapse_wide([%{symbol: sym} | rest], acc) do
    do_collapse_wide(rest, [sym | acc])
  end

  describe "F22: reactions, threaded replies, strict #N commands, and :timeline pane" do
    test "assigns stable #N tags, handles /react, /reply, strict /edit & /delete, and :timeline shortcuts" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("f22_alice")
      bob = create_user!("f22_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, bob_msg} = Chat.send_message(bob_scope, general.id, "bob original message", :web)

      {:ok, alice_msg} =
        Chat.send_message(alice_scope, general.id, "alice original message", :ssh)

      {:ok, state} = ChatApp.mount(ssh_user: alice.username)
      assert MessageTags.tag_for(state.message_tags, bob_msg.id) == 1
      assert MessageTags.tag_for(state.message_tags, alice_msg.id) == 2

      # /react with #1 shortcode and invalid tags never fall back to latest
      state = submit_command(state, "/react #1 :+1:")
      assert state.notice == "Reaction added."
      screen = render_text(state, 100, 30)
      assert screen =~ "#1"
      assert screen =~ "[👍 1]"

      state = submit_command(state, "/react #0 👍")
      assert state.notice =~ "Invalid message tag #0"
      state = submit_command(state, "/react #999 👍")
      assert state.notice =~ "Message #999 not found"

      # Live PubSub {:reactions_updated, ...} syncs reaction pills
      {:ok, bob_reacted, :added} = Chat.toggle_reaction(bob_scope, bob_msg.id, "🔥")

      {:noreply, state} =
        ChatApp.handle_info(
          {:reactions_updated,
           %{room_id: general.id, message_id: bob_msg.id, message: bob_reacted}},
          state
        )

      assert render_text(state, 100, 30) =~ "[🔥 1]"

      # Interactive /reply #1 shows reply banner, Esc cancels, re-entering sends threaded reply
      state = submit_command(state, "/reply #1")
      assert state.reply_to.id == bob_msg.id
      assert state.reply_to.tag == 1
      assert render_to_string(state, 100, 30) =~ "Replying to #1 @f22_bob"

      state = send_key(state, "esc")
      assert state.reply_to == nil

      state = submit_command(state, "/reply #1")
      state = submit_command(state, "threaded reply body")
      assert state.reply_to == nil
      reply_msg = List.last(state.messages)
      assert reply_msg.reply_to_id == bob_msg.id
      assert render_to_string(state, 100, 30) =~ "↳"

      # Immediate /reply #2 sends right away without entering interactive mode
      state = submit_command(state, "/reply #2 immediate reply")
      assert List.last(state.messages).reply_to_id == alice_msg.id

      # Deleting parent updates child replies via {:message_updated, ...} to deleted quote state
      {:ok, _deleted} = Chat.delete_message(bob_scope, bob_msg.id)
      {:ok, updated_reply} = Chat.get_message(alice_scope, reply_msg.id)

      {:noreply, state} =
        ChatApp.handle_info({:message_deleted, %{id: bob_msg.id, room_id: general.id}}, state)

      {:noreply, state} = ChatApp.handle_info({:message_updated, updated_reply}, state)

      assert MessageTags.id_for(state.message_tags, 1) == nil
      assert MessageTags.tag_for(state.message_tags, alice_msg.id) == 2
      assert render_to_string(state, 100, 30) =~ "Original message deleted"

      # Strict /edit #0 never edits latest own message; /edit #2 targets alice_msg
      state = submit_command(state, "/edit #0 nope")
      assert state.notice =~ "Invalid message tag #0"
      state = submit_command(state, "/edit #2 edited via tag")
      assert Enum.any?(state.messages, &(&1.id == alice_msg.id and &1.body == "edited via tag"))

      # Strict /delete #N on another user's message rejects with permission notice & never deletes own
      {:ok, bob_msg2} = Chat.send_message(bob_scope, general.id, "bob protected", :web)
      {:noreply, state} = ChatApp.handle_info({:new_message, bob_msg2}, state)
      bob_tag = MessageTags.tag_for(state.message_tags, bob_msg2.id)

      own_count_before = Enum.count(state.messages, &(&1.user_id == alice.id))
      state = submit_command(state, "/delete ##{bob_tag}")
      assert state.notice =~ "permission"
      assert Enum.count(state.messages, &(&1.user_id == alice.id)) == own_count_before

      # 4-pane focus cycle (:composer -> :rooms -> :timeline -> :users -> :composer) and :timeline keys
      state = send_key(state, "tab")
      assert state.focus == :rooms
      state = send_key(state, "tab")
      assert state.focus == :timeline
      assert state.selected_message_idx == length(state.messages) - 1

      # Quick reactions e and 2 in :timeline pane
      state = send_key(state, "e")
      assert state.notice == "Reaction added."
      second_emoji = Enum.at(Emojis.quick_reactions(), 1)
      state = send_key(state, "2")
      assert state.notice == "Reaction added."
      selected_msg = Enum.at(state.messages, state.selected_message_idx)
      assert Enum.any?(selected_msg.reaction_summaries, &(&1.emoji == second_emoji))

      # k moves up to previous message; r enters reply mode and focuses :composer
      prev_idx = state.selected_message_idx
      state = send_key(state, "k")
      assert state.selected_message_idx == prev_idx - 1
      state = send_key(state, "r")
      assert state.focus == :composer
      assert state.reply_to.id == Enum.at(state.messages, prev_idx - 1).id
      state = send_key(state, "esc")

      # Tab/BackTab traverse :users and back to :timeline, Esc exits :timeline
      state = state |> send_key("tab") |> send_key("tab") |> send_key("tab")
      assert state.focus == :users
      state = send_key(state, "back_tab")
      assert state.focus == :timeline
      state = send_key(state, "esc")
      assert state.focus == :composer
    end

    test "renders captionless image reply quote as [image] and auto-loads /older on k at top" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("f22_older_alice")
      bob = create_user!("f22_older_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      png = File.read!(@logo_path)

      for i <- 1..52 do
        {:ok, _} = Chat.send_message(bob_scope, general.id, "hist-#{i}", :web)
      end

      {:ok, img_msg} =
        Chat.send_message(bob_scope, general.id, "", :web,
          attachments: [%{filename: "cap.png", data: png}]
        )

      {:ok, _reply_to_img} =
        Chat.send_message(alice_scope, general.id, "nice pic", :ssh, reply_to_id: img_msg.id)

      {:ok, state} = ChatApp.mount(ssh_user: alice.username)
      assert render_to_string(state, 100, 30) =~ "[image]"

      existing_tag = MessageTags.tag_for(state.message_tags, img_msg.id)
      state = %{state | focus: :timeline, selected_message_idx: 0}
      state = send_key(state, "k")

      assert length(state.messages) == 54
      assert MessageTags.tag_for(state.message_tags, img_msg.id) == existing_tag
    end
  end

  describe "F23: unread divider, numeric badges, bell, OSC 0, multiline/wide-char, and non-yanking scroll" do
    test "shows unread divider from prior last_read_at, numeric sidebar badges, multiline/CJK, and non-yanking scroll" do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("f23_alice")
      bob = create_user!("f23_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      :ok = Chat.ensure_user_default_memberships(alice_scope)
      {:ok, _old} = Chat.send_message(bob_scope, general.id, "earlier message", :web)
      :ok = Chat.mark_room_read(alice_scope, general.id)
      Process.sleep(5)

      {:ok, _unread_gen} =
        Chat.send_message(bob_scope, general.id, "unread line 1\r\nline 2\t你好 👍", :web)

      {:ok, _unread_rand} = Chat.send_message(bob_scope, random.id, "ping in random", :web)

      {:ok, state} = ChatApp.mount(ssh_user: alice.username)
      assert state.unread_divider_active?

      # Active room marked read AFTER mount; inactive #random shows numeric unread badge (1)
      general_entry = Enum.find(state.rooms, &(&1.id == general.id))
      random_entry = Enum.find(state.rooms, &(&1.id == random.id))
      assert general_entry.unread_count == 0
      assert random_entry.unread_count == 1

      screen = render_text(state, 100, 30)
      assert screen =~ "New messages"
      assert screen =~ "#random (1)"
      assert screen =~ "unread line 1"
      assert screen =~ "line 2"
      assert screen =~ "你好"
      assert screen =~ "👍"

      # Switching back to #general with zero unread does NOT spawn a divider on new messages
      state = state |> send_key("tab") |> send_key("down") |> send_key("enter")
      assert state.active_room_id == random.id
      assert state.unread_divider_active?

      state = state |> send_key("tab") |> send_key("up") |> send_key("enter")
      assert state.active_room_id == general.id
      refute state.unread_divider_active?
      refute render_to_string(state, 100, 30) =~ "New messages"

      # Non-yanking scroll when reading history
      state = %{state | scroll_back: 10}

      {:ok, live_msg} =
        Chat.send_message(bob_scope, general.id, "arrived while scrolled up", :web)

      {:noreply, state} = ChatApp.handle_info({:new_message, live_msg}, state)

      assert state.scroll_back > 10
      assert state.unread_below_count == 1
      assert render_to_string(state, 100, 30) =~ "1 new message(s) below"

      # Scrolling down to bottom clears unread_below_count
      state = %{state | scroll_back: 3}
      state = send_key(state, "page_down")
      assert state.scroll_back == 0
      assert state.unread_below_count == 0
    end

    test "persists /bell modes, enforces self-exclusion, prevents double-ringing, rate-limits, and emits OSC 0" do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("f23_bell_alice")
      bob = create_user!("f23_bell_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      test_pid = self()

      {:ok, state} =
        ChatApp.mount(
          ssh_user: alice.username,
          bell_fn: fn ->
            send(test_pid, :bell_rang)
            :ok
          end,
          osc_title_fn: fn title ->
            send(test_pid, {:osc_title, title})
            :ok
          end,
          bell_cooldown_ms: 0
        )

      assert_received {:osc_title, "#general · Freechat"}

      # /bell persistence & header indicator
      state = submit_command(state, "/bell off")
      assert state.bell_mode == :off
      assert Accounts.get_user!(alice.id).ssh_bell_mode == :off
      assert render_to_string(state, 120, 30) =~ "bell:off"

      state = submit_command(state, "/bell on")
      assert state.bell_mode == :mentions
      assert Accounts.get_user!(alice.id).ssh_bell_mode == :mentions

      state = submit_command(state, "/bell all")
      assert state.bell_mode == :all
      assert Accounts.get_user!(alice.id).ssh_bell_mode == :all
      assert render_to_string(state, 120, 30) =~ "bell:all"

      # Self messages NEVER ring bell (active room, user_notification, or inactive room activity)
      {:ok, self_active} = Chat.send_message(alice_scope, general.id, "my own msg", :web)
      {:noreply, state} = ChatApp.handle_info({:new_message, self_active}, state)

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification,
           %{room_id: general.id, message_id: self_active.id, sender_id: alice.id}},
          state
        )

      {:ok, self_rand} = Chat.send_message(alice_scope, random.id, "my random msg", :web)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, self_rand.inserted_at}, state)

      refute_received :bell_rang

      # Active room mention in :all mode fires :new_message + :room_activity + :user_notification -> EXACTLY 1 bell
      {:ok, mention_active} =
        Chat.send_message(bob_scope, general.id, "hey @f23_bell_alice", :web)

      {:noreply, state} = ChatApp.handle_info({:new_message, mention_active}, state)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, general.id, mention_active.inserted_at}, state)

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification,
           %{room_id: general.id, message_id: mention_active.id, sender_id: bob.id}},
          state
        )

      assert_received :bell_rang
      refute_received :bell_rang

      # Inactive room mention in :all mode fires :room_activity + :user_notification -> EXACTLY 1 bell + OSC 0 count
      {:ok, mention_rand} = Chat.send_message(bob_scope, random.id, "ping @f23_bell_alice", :web)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, mention_rand.inserted_at}, state)

      {:noreply, _state} =
        ChatApp.handle_info(
          {:user_notification,
           %{room_id: random.id, message_id: mention_rand.id, sender_id: bob.id}},
          state
        )

      assert_received :bell_rang
      refute_received :bell_rang
      assert_received {:osc_title, "(1) #general · Freechat"}

      # Cooldown rate limiting suppresses back-to-back bells within bell_cooldown_ms
      {:ok, rl_state} =
        ChatApp.mount(
          ssh_user: alice.username,
          bell_fn: fn ->
            send(test_pid, :rl_bell)
            :ok
          end,
          bell_cooldown_ms: 1_500
        )

      {:noreply, rl_state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: general.id, message_id: "m1", sender_id: bob.id}},
          rl_state
        )

      {:noreply, _rl_state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: general.id, message_id: "m2", sender_id: bob.id}},
          rl_state
        )

      assert_received :rl_bell
      refute_received :rl_bell
    end
  end

  describe "F24: profile sync (/nick, /status) and @mention autocomplete" do
    test "updates profile, syncs live Presence and /members, and completes @mentions preserving surrounding text" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("f24_alice")
      bob = create_user!("f24_bob")
      bob_scope = Scope.for_user(bob)

      {:ok, _} = Chat.send_message(bob_scope, general.id, "hello from bob", :web)
      {:ok, _} = Presence.track_session(self(), bob, :web)

      {:ok, state} = ChatApp.mount(ssh_user: alice.username)

      # /nick and /status persist, update Online sidebar and /members popup
      state = submit_command(state, "/nick Captain Alice")
      state = submit_command(state, "/status In a meeting")
      assert Accounts.get_user!(alice.id).display_name == "Captain Alice"
      assert Accounts.get_user!(alice.id).status == "In a meeting"

      screen = render_to_string(state, 100, 30)
      assert screen =~ "Captain Alice"
      assert screen =~ "In a meeting"

      state = submit_command(state, "/members")
      assert state.popup.markdown =~ "Captain Alice"
      assert state.popup.markdown =~ "In a meeting"
      state = send_key(state, "esc")

      # Live {:user_profile_updated, updated_bob} updates cached user state idempotently
      {:ok, updated_bob} =
        Accounts.update_user_profile(bob_scope, %{display_name: "Bob Prime", status: "Shipping"})

      {:noreply, state} = ChatApp.handle_info({:user_profile_updated, updated_bob}, state)
      {:noreply, state} = ChatApp.handle_info({:user_profile_updated, updated_bob}, state)
      assert render_to_string(state, 100, 30) =~ "Bob Prime"
      assert render_to_string(state, 100, 30) =~ "Shipping"

      # Clear nick & status
      state = submit_command(state, "/nick clear")
      state = submit_command(state, "/status clear")
      assert Accounts.get_user!(alice.id).display_name == nil
      assert Accounts.get_user!(alice.id).status == nil

      # @mention autocomplete popup, navigation, mid-string Enter completion preserving trailing text
      :ok = ExRatatui.text_input_set_value(state.input, "hey @f24_b please review")
      for _ <- 1..14, do: :ok = ExRatatui.text_input_handle_key(state.input, "left")
      state = %{state | input_value: "hey @f24_b please review", autocomplete_dismissed: false}

      assert render_to_string(state, 100, 30) =~ "Mentions"
      state = send_key(state, "enter")
      assert state.input_value == "hey @f24_bob please review"
      assert ExRatatui.text_input_cursor(state.input) == 13
      assert Autocomplete.match(state) == :none
      refute render_to_string(state, 100, 30) =~ "Mentions"

      # Next Enter immediately sends the completed mid-string message
      state = send_key(state, "enter")
      assert state.input_value == ""
      assert List.last(state.messages).body == "hey @f24_bob please review"

      # Esc dismisses mention autocomplete
      :ok = ExRatatui.text_input_set_value(state.input, "@")
      state = %{state | input_value: "@", autocomplete_dismissed: false}
      assert render_to_string(state, 100, 30) =~ "Mentions"
      state = send_key(state, "esc")
      assert state.autocomplete_dismissed
      refute render_to_string(state, 100, 30) =~ "Mentions"

      # {:room_members_updated, room_id} reloads candidates and Down + Tab completes second candidate
      carol = create_user!("f24_carol")
      {:ok, _} = Chat.send_message(Scope.for_user(carol), general.id, "carol joined", :web)
      {:noreply, state} = ChatApp.handle_info({:room_members_updated, general.id}, state)
      assert Enum.any?(state.room_members, &(&1.user.username == "f24_carol"))

      :ok = ExRatatui.text_input_set_value(state.input, "@f24_")
      state = %{state | input_value: "@f24_", autocomplete_idx: 0, autocomplete_dismissed: false}
      state = state |> send_key("down") |> send_key("tab")
      assert state.input_value == "@f24_carol "
    end
  end

  describe "F25: inline & lightbox image rendering, /imgproto, and clipping/overlay escape guards" do
    test "renders inline & lightbox images cleanly with zero leaked graphics escapes when clipped or overlaid" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("f25_alice")
      bob = create_user!("f25_bob")
      bob_scope = Scope.for_user(bob)
      png = File.read!(@logo_path)
      test_pid = self()

      for i <- 1..15 do
        {:ok, _} = Chat.send_message(bob_scope, general.id, "filler-top-#{i}", :web)
      end

      {:ok, img_msg} =
        Chat.send_message(bob_scope, general.id, "photo drop", :web,
          attachments: [%{filename: "logo.png", data: png}]
        )

      [att] = img_msg.attachments

      for i <- 1..4 do
        {:ok, _} = Chat.send_message(bob_scope, general.id, "filler-bottom-#{i}", :web)
      end

      {:ok, state} =
        ChatApp.mount(
          ssh_user: alice.username,
          initial_image_protocol: :kitty,
          set_image_protocol_fn: fn proto ->
            send(test_pid, {:proto_set, proto})
            :ok
          end
        )

      state = wait_for_image_loaded(state, att.id)

      # 1. Unclipped :kitty with no overlay emits Kitty APC escape (\e_G)
      {kitty_unclipped, widgets} = draw_session_ansi(state, 100, 30, :kitty)
      assert kitty_unclipped =~ "\e_G"

      assert Enum.any?(widgets, fn
               {%WidgetList{items: items}, _} ->
                 Enum.any?(items, &match?({%ImageWidget{}, _}, &1))

               _ ->
                 false
             end)

      # 2. Top-clipped AND bottom-clipped across :kitty, :sixel, and :iterm2 emit ZERO graphics escapes
      #    and preserve identical slot height via same-height Paragraph placeholder
      {%WidgetList{items: unclipped_items}, _} =
        Enum.find(widgets, &match?({%WidgetList{}, _}, &1))

      {_, expected_slot_h} = Enum.find(unclipped_items, &match?({%ImageWidget{}, _}, &1))

      for {proto, escape_marker} <- [
            {:kitty, "\e_G"},
            {:sixel, "\eP"},
            {:iterm2, "\e]1337;File="}
          ],
          scroll_back <- [0, 13] do
        clipped_state = %{state | image_protocol_mode: proto, scroll_back: scroll_back}
        {clipped_ansi, clipped_widgets} = draw_session_ansi(clipped_state, 100, 22, proto)
        refute clipped_ansi =~ escape_marker, "leaked #{proto} escape while clipped!"

        {%WidgetList{items: clipped_items}, _} =
          Enum.find(clipped_widgets, &match?({%WidgetList{}, _}, &1))

        assert Enum.any?(clipped_items, &match?({%Paragraph{}, ^expected_slot_h}, &1))
      end

      # 3. Any overlay open (F1 help, / autocomplete, @ autocomplete) emits ZERO graphics escapes
      help_state = send_key(state, "f1")
      {help_ansi, _} = draw_session_ansi(help_state, 100, 30, :kitty)
      refute help_ansi =~ "\e_G"

      :ok = ExRatatui.text_input_set_value(state.input, "/")
      slash_state = %{state | input_value: "/", autocomplete_dismissed: false}
      {slash_ansi, _} = draw_session_ansi(slash_state, 100, 30, :kitty)
      refute slash_ansi =~ "\e_G"

      :ok = ExRatatui.text_input_set_value(state.input, "@")
      mention_state = %{state | input_value: "@", autocomplete_dismissed: false}
      {mention_ansi, _} = draw_session_ansi(mention_state, 100, 30, :sixel)
      refute mention_ansi =~ "\eP"

      # 4. /view #N and :timeline v/d keys: lightbox Popup + Esc + delete close + non-image notice
      img_tag = MessageTags.tag_for(state.message_tags, img_msg.id)
      lightbox_state = submit_command(state, "/view ##{img_tag}")
      assert lightbox_state.popup.kind == :image

      {lb_ansi, lb_widgets} = draw_session_ansi(lightbox_state, 100, 30, :kitty)
      assert lb_ansi =~ "\e_G"

      assert Enum.any?(lb_widgets, fn
               {%Popup{content: %ImageWidget{}}, _} -> true
               _ -> false
             end)

      # Inline timeline slot is replaced by placeholder while lightbox is open
      assert Enum.any?(lb_widgets, fn
               {%WidgetList{items: items}, _} ->
                 not Enum.any?(items, &match?({%ImageWidget{}, _}, &1))

               _ ->
                 false
             end)

      # Tiny < 12x6 terminal renders clean Paragraph fallback inside lightbox Popup
      tiny_widgets = ChatApp.render(lightbox_state, %Frame{width: 10, height: 5})

      assert Enum.any?(tiny_widgets, fn
               {%Popup{content: %Paragraph{}}, _} -> true
               _ -> false
             end)

      # Deleting viewed image message closes lightbox automatically
      {:noreply, after_del} =
        ChatApp.handle_info(
          {:message_deleted, %{id: img_msg.id, room_id: general.id}},
          lightbox_state
        )

      assert after_del.popup == nil

      # :timeline v opens lightbox on image message and shows clear notice on non-image message
      img_idx = Enum.find_index(state.messages, &(&1.id == img_msg.id))
      tl_img = %{state | focus: :timeline, selected_message_idx: img_idx} |> send_key("v")
      assert tl_img.popup.kind == :image
      tl_non_img = %{state | focus: :timeline, selected_message_idx: 0} |> send_key("v")
      assert tl_non_img.popup == nil
      assert tl_non_img.notice =~ "no image attachment"

      # :timeline d respects permissions (rejects deleting Bob's message)
      tl_forbid = %{state | focus: :timeline, selected_message_idx: 0} |> send_key("d")
      assert tl_forbid.notice =~ "permission"

      # 5. /imgproto show, invalid, halfblocks, off, and auto (concrete :kitty)
      shown = submit_command(state, "/imgproto")
      assert shown.notice =~ "effective: kitty"
      invalid = submit_command(state, "/imgproto ascii")
      assert invalid.notice =~ "Invalid image protocol"

      hb_state = submit_command(state, "/imgproto halfblocks")
      assert_received {:proto_set, :halfblocks}
      {hb_ansi, _} = draw_session_ansi(hb_state, 100, 30, :halfblocks)
      assert hb_ansi =~ "▀" or hb_ansi =~ "▄"
      refute hb_ansi =~ "\e_G"

      off_state = submit_command(hb_state, "/imgproto off")
      assert_received {:proto_set, :off}
      {off_ansi, off_widgets} = draw_session_ansi(off_state, 100, 30, :kitty)
      refute off_ansi =~ "\e_G"

      refute Enum.any?(off_widgets, fn
               {%WidgetList{items: items}, _} ->
                 Enum.any?(items, &match?({%ImageWidget{}, _}, &1))

               _ ->
                 false
             end)

      auto_state = submit_command(off_state, "/imgproto auto")
      assert_received {:proto_set, :kitty}
      assert ChatApp.effective_image_protocol(auto_state) == :kitty
    end
  end

  describe "M5B Iteration 2 regressions: mid-string @mention, :all bell, and TUI polish" do
    test "mid-string @mention closes Mentions, allows Tab cycling & Enter send (ASCII/emoji/ZWJ/multi)" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("r2_m_alice")
      bob = create_user!("r2_m_bob")
      bob_scope = Scope.for_user(bob)

      {:ok, _} = Chat.send_message(bob_scope, general.id, "hi from bob", :web)
      {:ok, state} = ChatApp.mount(ssh_user: alice.username)

      # 1. Emoji mid-string: Tab completes, closes Mentions, next Tab cycles focus, Enter sends
      emoji_text = "hi 🚀 @r2_m_b world"
      :ok = ExRatatui.text_input_set_value(state.input, emoji_text)
      for _ <- 1..6, do: :ok = ExRatatui.text_input_handle_key(state.input, "left")

      state = %{
        state
        | input_value: emoji_text,
          autocomplete_idx: 0,
          autocomplete_dismissed: false
      }

      assert render_to_string(state, 100, 30) =~ "Mentions"
      state = send_key(state, "tab")
      assert state.input_value == "hi 🚀 @r2_m_bob world"
      assert Autocomplete.match(state) == :none
      refute render_to_string(state, 100, 30) =~ "Mentions"

      # Next Tab cycles focus (not trapped in autocomplete!)
      state = send_key(state, "tab")
      assert state.focus == :rooms
      state = send_key(state, "back_tab")
      assert state.focus == :composer

      # Enter submits immediately
      state = send_key(state, "enter")
      assert state.input_value == ""
      assert List.last(state.messages).body == "hi 🚀 @r2_m_bob world"

      # 2. ZWJ emoji mid-string ("hi 👨‍👩‍👧‍👦 @r2_m_b world")
      zwj_text = "hi 👨‍👩‍👧‍👦 @r2_m_b world"
      :ok = ExRatatui.text_input_set_value(state.input, zwj_text)
      for _ <- 1..6, do: :ok = ExRatatui.text_input_handle_key(state.input, "left")

      state = %{
        state
        | input_value: zwj_text,
          autocomplete_idx: 0,
          autocomplete_dismissed: false
      }

      state = send_key(state, "enter")
      assert state.input_value == "hi 👨‍👩‍👧‍👦 @r2_m_bob world"
      assert Autocomplete.match(state) == :none
      refute render_to_string(state, 100, 30) =~ "Mentions"

      state = send_key(state, "enter")
      assert List.last(state.messages).body == "hi 👨‍👩‍👧‍👦 @r2_m_bob world"

      # 3. Multi-mention mid-string ("hi @r2_m_al @r2_m_bob world")
      multi_text = "hi @r2_m_al @r2_m_bob world"
      :ok = ExRatatui.text_input_set_value(state.input, multi_text)
      for _ <- 1..16, do: :ok = ExRatatui.text_input_handle_key(state.input, "left")

      state = %{
        state
        | input_value: multi_text,
          autocomplete_idx: 0,
          autocomplete_dismissed: false
      }

      state = send_key(state, "tab")
      assert state.input_value == "hi @r2_m_alice @r2_m_bob world"
      assert Autocomplete.match(state) == :none
      state = send_key(state, "enter")
      assert List.last(state.messages).body == "hi @r2_m_alice @r2_m_bob world"

      # 4. Single trailing space (steps_left == 0 edge case)
      trail_text = "hi @r2_m_b "
      :ok = ExRatatui.text_input_set_value(state.input, trail_text)
      :ok = ExRatatui.text_input_handle_key(state.input, "left")

      state = %{
        state
        | input_value: trail_text,
          autocomplete_idx: 0,
          autocomplete_dismissed: false
      }

      state = send_key(state, "tab")
      assert state.input_value == "hi @r2_m_bob "

      assert ExRatatui.text_input_cursor(state.input) ==
               length(String.to_charlist("hi @r2_m_bob "))

      assert Autocomplete.match(state) == :none
      state = send_key(state, "enter")
      assert List.last(state.messages).body == "hi @r2_m_bob"
    end

    test ":all bell handles active/inactive reverse delivery and exact activity_bell_ts Cases A-E" do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("r2_bell_alice")
      bob = create_user!("r2_bell_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      test_pid = self()

      {:ok, state} =
        ChatApp.mount(
          ssh_user: alice.username,
          bell_fn: fn ->
            send(test_pid, :r2_bell)
            :ok
          end,
          osc_title_fn: fn title ->
            send(test_pid, {:r2_osc, title})
            :ok
          end,
          bell_cooldown_ms: 0
        )

      assert_received {:r2_osc, "#general · Freechat"}
      state = submit_command(state, "/bell all")

      # Active Order B: :user_notification -> :new_message -> :room_activity => 1 bell
      {:ok, act_b} = Chat.send_message(bob_scope, general.id, "hey @r2_bell_alice order B", :web)

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: general.id, message_id: act_b.id, sender_id: bob.id}},
          state
        )

      {:noreply, state} = ChatApp.handle_info({:new_message, act_b}, state)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, general.id, act_b.inserted_at}, state)

      assert_received :r2_bell
      refute_received :r2_bell

      # Active interleaved reverse delivery (2 messages) uses bounded belled_message_ids
      {:ok, act_i1} = Chat.send_message(bob_scope, general.id, "hey @r2_bell_alice i1", :web)
      {:ok, act_i2} = Chat.send_message(bob_scope, general.id, "hey @r2_bell_alice i2", :web)

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: general.id, message_id: act_i1.id, sender_id: bob.id}},
          state
        )

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: general.id, message_id: act_i2.id, sender_id: bob.id}},
          state
        )

      {:noreply, state} = ChatApp.handle_info({:new_message, act_i1}, state)
      {:noreply, state} = ChatApp.handle_info({:new_message, act_i2}, state)

      assert_received :r2_bell
      assert_received :r2_bell
      refute_received :r2_bell

      # Inactive Case A: Normal order (:room_activity -> :user_notification) => 1 bell
      {:ok, case_a} = Chat.send_message(bob_scope, random.id, "ping @r2_bell_alice case A", :web)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, case_a.inserted_at}, state)

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: random.id, message_id: case_a.id, sender_id: bob.id}},
          state
        )

      assert_received :r2_bell
      refute_received :r2_bell
      assert_received {:r2_osc, "(1) #general · Freechat"}

      # Reset #random unread before Case B
      :ok = Chat.mark_room_read(alice_scope, random.id)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, case_a.inserted_at}, state)

      assert_received {:r2_osc, "#general · Freechat"}
      refute_received :r2_bell

      # Inactive Case B: Reverse order (:user_notification -> :room_activity) => 1 bell
      {:ok, case_b} = Chat.send_message(bob_scope, random.id, "ping @r2_bell_alice case B", :web)

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: random.id, message_id: case_b.id, sender_id: bob.id}},
          state
        )

      assert_received :r2_bell
      assert_received {:r2_osc, "(1) #general · Freechat"}

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, case_b.inserted_at}, state)

      refute_received :r2_bell

      # Reset #random unread before Case C
      :ok = Chat.mark_room_read(alice_scope, random.id)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, case_b.inserted_at}, state)

      assert_received {:r2_osc, "#general · Freechat"}

      # Inactive Case C: Normal m0 -> mention m1 where another tab marks #random read => BOTH ring 1
      {:ok, c_m0} = Chat.send_message(bob_scope, random.id, "normal msg case C", :web)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, c_m0.inserted_at}, state)

      assert_received :r2_bell
      assert_received {:r2_osc, "(1) #general · Freechat"}
      Process.sleep(2)

      {:ok, c_m1} = Chat.send_message(bob_scope, random.id, "urgent @r2_bell_alice case C", :web)
      :ok = Chat.mark_room_read(alice_scope, random.id)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, c_m1.inserted_at}, state)

      refute_received :r2_bell

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: random.id, message_id: c_m1.id, sender_id: bob.id}},
          state
        )

      assert_received :r2_bell
      refute_received :r2_bell

      # Inactive Case C2: Normal m0 -> mention m1 + mark_room_read, with :user_notification before :room_activity
      {:ok, c2_m0} = Chat.send_message(bob_scope, random.id, "normal msg case C2", :web)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, c2_m0.inserted_at}, state)

      assert_received :r2_bell
      Process.sleep(2)

      {:ok, c2_m1} =
        Chat.send_message(bob_scope, random.id, "urgent @r2_bell_alice case C2", :web)

      :ok = Chat.mark_room_read(alice_scope, random.id)

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: random.id, message_id: c2_m1.id, sender_id: bob.id}},
          state
        )

      assert_received :r2_bell

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, c2_m1.inserted_at}, state)

      refute_received :r2_bell

      # Inactive Case D: Normal m0 -> switch to #random and back -> later mention m1 => m1 rings 1
      {:ok, d_m0} = Chat.send_message(bob_scope, random.id, "normal msg case D", :web)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, d_m0.inserted_at}, state)

      assert_received :r2_bell
      assert Map.has_key?(state.activity_bell_ts, random.id)

      # Switch to #random (clears activity_bell_ts[random]) and back to #general
      state = state |> send_key("tab") |> send_key("down") |> send_key("enter")
      assert state.active_room_id == random.id
      refute Map.has_key?(state.activity_bell_ts, random.id)

      state = state |> send_key("tab") |> send_key("up") |> send_key("enter")
      assert state.active_room_id == general.id

      {:ok, d_m1} = Chat.send_message(bob_scope, random.id, "urgent @r2_bell_alice case D", :web)
      :ok = Chat.mark_room_read(alice_scope, random.id)

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: random.id, message_id: d_m1.id, sender_id: bob.id}},
          state
        )

      assert_received :r2_bell
      refute_received :r2_bell

      # Inactive Case E: Normal m0 then mention m1 where m1 :user_notification precedes :room_activity
      {:ok, e_m0} = Chat.send_message(bob_scope, random.id, "normal msg case E", :web)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, e_m0.inserted_at}, state)

      assert_received :r2_bell
      Process.sleep(2)

      {:ok, e_m1} = Chat.send_message(bob_scope, random.id, "ping @r2_bell_alice case E", :web)

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_notification, %{room_id: random.id, message_id: e_m1.id, sender_id: bob.id}},
          state
        )

      assert_received :r2_bell

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, e_m1.inserted_at}, state)

      refute_received :r2_bell

      # Switching bell mode, profile bell change, and room removal clear activity_bell_ts
      {:ok, extra_m} = Chat.send_message(bob_scope, random.id, "another normal msg", :web)

      {:noreply, state} =
        ChatApp.handle_info({:room_activity, random.id, extra_m.inserted_at}, state)

      assert_received :r2_bell
      assert Map.has_key?(state.activity_bell_ts, random.id)

      {:noreply, after_rem} = ChatApp.handle_info({:room_removed, random.id}, state)
      refute Map.has_key?(after_rem.activity_bell_ts, random.id)

      state = submit_command(state, "/bell off")
      assert state.activity_bell_ts == %{}

      # Profile update changing bell mode also clears activity_bell_ts
      state = %{state | bell_mode: :all, activity_bell_ts: %{random.id => extra_m.inserted_at}}

      {:noreply, state} =
        ChatApp.handle_info(
          {:user_profile_updated, %{state.user | ssh_bell_mode: :mentions}},
          state
        )

      assert state.bell_mode == :mentions
      assert state.activity_bell_ts == %{}

      # Bounded belled_message_ids (<= 32)
      state = %{state | bell_mode: :all}

      state =
        Enum.reduce(1..40, state, fn i, acc ->
          {:noreply, next_acc} =
            ChatApp.handle_info(
              {:user_notification,
               %{room_id: general.id, message_id: "mid-#{i}", sender_id: bob.id}},
              acc
            )

          next_acc
        end)

      assert length(state.belled_message_ids) == 32
      assert hd(state.belled_message_ids) == "mid-40"
    end

    test "focus :timeline scrolls into view, PageUp clamps & preserves /older, and load_older shifts selection" do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("r2_pol_alice")
      bob = create_user!("r2_pol_bob")
      bob_scope = Scope.for_user(bob)

      # 1. Short room (max_scroll == 0, has_more_messages == false): PageUp clamps to 0
      {:ok, _} = Chat.send_message(bob_scope, random.id, "short-1", :web)
      {:ok, _} = Chat.send_message(bob_scope, random.id, "short-2", :web)

      {:ok, state} = ChatApp.mount(ssh_user: alice.username, width: 100, height: 30)
      state = state |> send_key("tab") |> send_key("down") |> send_key("enter")
      assert state.active_room_id == random.id

      state = state |> send_key("page_up") |> send_key("page_up")
      assert state.scroll_back == 0

      {:ok, short_3} = Chat.send_message(bob_scope, random.id, "short-3", :web)
      {:noreply, state} = ChatApp.handle_info({:new_message, short_3}, state)
      assert state.scroll_back == 0
      assert state.unread_below_count == 0
      refute render_to_string(state, 100, 30) =~ "new message(s) below"

      # 2. Seed 55 messages in #general for :timeline focus, PageUp /older, & selection shift
      for i <- 1..55 do
        {:ok, _} = Chat.send_message(bob_scope, general.id, "msg-#{i}", :web)
      end

      {:ok, gen_state} = ChatApp.mount(ssh_user: alice.username, width: 100, height: 22)
      assert gen_state.has_more_messages

      # Focus :timeline while scrolled up scrolls selected bottom message into view immediately
      scrolled = %{gen_state | scroll_back: 25}
      focused = scrolled |> send_key("tab") |> send_key("tab")
      assert focused.focus == :timeline
      assert focused.selected_message_idx == length(focused.messages) - 1
      assert focused.scroll_back == 0
      assert render_to_string(focused, 100, 22) =~ "▸ "

      # PageUp while focused in :timeline triggering load_older preserves selected message
      target_msg = Enum.at(focused.messages, 5)

      near_top = %{
        focused
        | selected_message_idx: 5,
          scroll_back: Timeline.max_scroll(focused, %Rect{x: 0, y: 0, width: 50, height: 15})
      }

      after_pu = send_key(near_top, "page_up")
      assert length(after_pu.messages) == 55
      assert Enum.at(after_pu.messages, after_pu.selected_message_idx).id == target_msg.id

      # Tall viewport (max_scroll == 0) with has_more_messages == true STILL loads older on PageUp
      {:ok, tall_state} = ChatApp.mount(ssh_user: alice.username, width: 100, height: 80)
      assert tall_state.has_more_messages
      tall_after = send_key(tall_state, "page_up")
      assert length(tall_after.messages) == 55

      # load_older_messages handles {:error, _} gracefully without crashing
      broken = %{gen_state | active_room_id: Ecto.UUID.generate(), has_more_messages: true}
      res = submit_command(broken, "/older")
      assert res.notice =~ "Could not load older messages"
    end

    test "closes lightbox on room switch/clear, retries :miss lightbox, and omits %Image{} on rect.height <= 2" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("r2_img_alice")
      alice_scope = Scope.for_user(alice)
      png = File.read!(@logo_path)

      {:ok, ops} = Chat.create_channel(alice_scope, %{name: "r2ops", kind: :private})

      {:ok, img_msg} =
        Chat.send_message(alice_scope, ops.id, "ops image", :web,
          attachments: [%{filename: "ops.png", data: png}]
        )

      [att] = img_msg.attachments

      {:ok, state} = ChatApp.mount(ssh_user: alice.username, initial_image_protocol: :kitty)
      ops_idx = Enum.find_index(state.rooms, &(&1.id == ops.id))
      state = %{state | focus: :rooms, selected_room_idx: ops_idx} |> send_key("enter")
      assert state.active_room_id == ops.id
      loaded = wait_for_image_loaded(state, att.id)

      # Polish 6: Timeline omits %ImageWidget{} when rect.height <= 2 across all protocols
      for proto <- [:halfblocks, :kitty, :sixel, :iterm2], h <- [0, 1, 2] do
        st = %{loaded | image_protocol_mode: proto}
        widgets = Timeline.render_widgets(st, %Rect{x: 0, y: 0, width: 80, height: h})

        refute Enum.any?(widgets, fn
                 {%WidgetList{items: items}, _} ->
                   Enum.any?(items, &match?({%ImageWidget{}, _}, &1))

                 _ ->
                   false
               end),
               "emitted %ImageWidget{} at rect.height=#{h} proto=#{proto}"
      end

      # Sanity check: normal height emits %ImageWidget{}
      normal_widgets =
        Timeline.render_widgets(
          %{loaded | image_protocol_mode: :halfblocks},
          %Rect{x: 0, y: 0, width: 80, height: 14}
        )

      assert Enum.any?(normal_widgets, fn
               {%WidgetList{items: items}, _} ->
                 Enum.any?(items, &match?({%ImageWidget{}, _}, &1))

               _ ->
                 false
             end)

      # Polish 3a: {:room_removed, ops.id} closes open :image lightbox on switch_room
      lightbox = submit_command(loaded, "/view #1")
      assert lightbox.popup.kind == :image

      :ok = Chat.leave_room(alice_scope, ops.id)
      {:noreply, after_removed} = ChatApp.handle_info({:room_removed, ops.id}, lightbox)
      assert after_removed.active_room_id == general.id
      assert after_removed.popup == nil

      # Polish 4: Saturated in_flight leaves /view :miss; slot free auto-retries to {:ok, %ImageWidget{}}
      {:ok, img_gen} =
        Chat.send_message(alice_scope, general.id, "gen image", :web,
          attachments: [%{filename: "gen.png", data: png}]
        )

      [gen_att] = img_gen.attachments
      {:noreply, gen_state} = ChatApp.handle_info({:new_message, img_gen}, after_removed)
      gen_state = wait_for_image_loaded(gen_state, gen_att.id)

      gen = gen_state.image_cache.generation + 1
      saturated_in_flight = MapSet.new(Enum.map(1..8, &"busy-#{&1}"))

      saturated_cache = %{
        gen_state.image_cache
        | generation: gen,
          entries: %{},
          access: %{},
          errors: %{},
          in_flight: saturated_in_flight
      }

      gen_tag = MessageTags.tag_for(gen_state.message_tags, img_gen.id)

      sat_state =
        %{gen_state | image_cache: saturated_cache}
        |> submit_command("/view ##{gen_tag}")

      assert sat_state.popup.kind == :image
      assert ImageCache.lookup(sat_state.image_cache, gen_att.id) == :miss

      {:noreply, retried} =
        ChatApp.handle_info({:image_cache_result, "busy-1", gen, {:error, :not_found}}, sat_state)

      assert ImageCache.lookup(retried.image_cache, gen_att.id) == :loading
      upgraded = wait_for_image_loaded(retried, gen_att.id)
      assert {:ok, %ImageWidget{}} = ImageCache.lookup(upgraded.image_cache, gen_att.id)

      # Polish 3b: {:room_removed, general.id} with 0 remaining rooms invokes clear_active_room
      empty_scope = Scope.for_user(%{alice | id: Ecto.UUID.generate()})

      {:noreply, cleared} =
        ChatApp.handle_info(
          {:room_removed, general.id},
          %{
            upgraded
            | scope: empty_scope,
              active_room_id: general.id,
              activity_bell_ts: %{general.id => img_gen.inserted_at}
          }
        )

      assert cleared.active_room_id == nil
      assert cleared.popup == nil
      assert cleared.activity_bell_ts == %{}
    end
  end

  describe "M6.2 TUI regressions: narrow focus cycling, top-edge scroll stability, and scroll clamping" do
    test "narrow < 80 skips hidden :users on Tab/Shift+Tab and resize resets :users focus to :composer" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("m62_focus_alice")
      bob = create_user!("m62_focus_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, _} = Chat.send_message(bob_scope, general.id, "hello narrow focus", :web)
      {:ok, _} = Presence.track_session(self(), bob, :web)

      refute Renderer.users_pane_visible?(70)
      refute Renderer.users_pane_visible?(79)
      assert Renderer.users_pane_visible?(80)
      assert Renderer.users_pane_visible?(100)
      refute Renderer.users_pane_visible?(nil)

      # Narrow 70x24: Tab cycles :composer -> :rooms -> :timeline -> :composer
      {:ok, narrow} = ChatApp.mount(ssh_user: alice.username, width: 70, height: 24)
      assert narrow.focus == :composer
      refute render_to_string(narrow, 70, 24) =~ "Online ["

      narrow = send_key(narrow, "tab")
      assert narrow.focus == :rooms
      narrow = send_key(narrow, "tab")
      assert narrow.focus == :timeline
      narrow = send_key(narrow, "tab")
      assert narrow.focus == :composer

      # Narrow 70x24: Shift+Tab (back_tab) cycles :composer -> :timeline -> :rooms -> :composer
      narrow = send_key(narrow, "back_tab")
      assert narrow.focus == :timeline
      narrow = send_key(narrow, "back_tab")
      assert narrow.focus == :rooms
      narrow = send_key(narrow, "back_tab")
      assert narrow.focus == :composer

      # Wide 100x30 includes :users; resizing to 70x24 resets focus to :composer so Enter cannot open a DM
      {:ok, wide} = ChatApp.mount(ssh_user: alice.username, width: 100, height: 30)
      bob_idx = Enum.find_index(wide.online_users, &(&1.user_id == bob.id))
      assert is_integer(bob_idx)

      wide = wide |> send_key("tab") |> send_key("tab") |> send_key("tab")
      assert wide.focus == :users
      wide = %{wide | selected_user_idx: bob_idx}

      # Exact 80-col boundary keeps :users focused
      {:noreply, at_80} = ChatApp.handle_event(%Resize{width: 80, height: 24}, wide)
      assert at_80.focus == :users

      # Narrowing to 70x24 via %Resize{} resets focus to :composer and Enter does not open a DM
      {:noreply, narrowed} = ChatApp.handle_event(%Resize{width: 70, height: 24}, at_80)
      assert narrowed.focus == :composer

      after_enter = send_key(narrowed, "enter")
      assert after_enter.active_room_id == general.id
      refute Enum.any?(Chat.list_sidebar_rooms(alice_scope), &(&1.kind == :dm))

      # {:ex_ratatui_resize, 79, 24} also clears hidden :users focus
      {:noreply, narrowed_79} = ChatApp.handle_info({:ex_ratatui_resize, 79, 24}, at_80)
      assert narrowed_79.focus == :composer
    end

    test "scrolled-up unread_below_count 0 -> 1 with notice == nil keeps top visible line anchored with 0-row shift" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("m62_scroll_alice")
      bob = create_user!("m62_scroll_bob")
      bob_scope = Scope.for_user(bob)

      for i <- 1..30 do
        label = String.pad_leading("#{i}", 2, "0")
        {:ok, _} = Chat.send_message(bob_scope, general.id, "msg-#{label}", :web)
      end

      {:ok, state} = ChatApp.mount(ssh_user: alice.username, width: 100, height: 24)

      # Sending a message clears notice to nil cleanly via normal composer flow
      state = submit_command(state, "alice clears notice")
      assert state.notice == nil
      assert state.typing_users == %{}

      # Scroll all the way to the top so msg-01 is anchored on the top timeline row
      scrolled = Enum.reduce(1..8, state, fn _, acc -> send_key(acc, "page_up") end)
      assert scrolled.scroll_back > 0
      assert scrolled.unread_below_count == 0

      before_screen = render_to_string(scrolled, 100, 24)
      before_row = find_screen_row(before_screen, "msg-01")
      assert is_integer(before_row)
      refute before_screen =~ "new message(s) below"

      # First live peer message flips unread_below_count 0 -> 1 and allocates the 1-row status banner
      {:ok, peer_1} = Chat.send_message(bob_scope, general.id, "peer-live-1", :web)
      {:noreply, after_1} = ChatApp.handle_info({:new_message, peer_1}, scrolled)
      assert after_1.unread_below_count == 1

      screen_1 = render_to_string(after_1, 100, 24)
      assert screen_1 =~ "1 new message(s) below"
      assert find_screen_row(screen_1, "msg-01") == before_row

      # Second live peer message keeps banner at 1 row (height_shift == 0) with 0-row top-edge drift
      {:ok, peer_2} = Chat.send_message(bob_scope, general.id, "peer-live-2", :web)
      {:noreply, after_2} = ChatApp.handle_info({:new_message, peer_2}, after_1)
      assert after_2.unread_below_count == 2

      screen_2 = render_to_string(after_2, 100, 24)
      assert screen_2 =~ "2 new message(s) below"
      assert find_screen_row(screen_2, "msg-01") == before_row

      # Typing-banner -> unread-banner transition (height_shift == 0) also preserves exact top row
      {:noreply, with_typing} =
        ChatApp.handle_info(
          {:user_typing, %{room_id: general.id, user_id: bob.id, username: bob.username}},
          scrolled
        )

      scrolled_typing = send_key(with_typing, "page_up")
      typing_screen = render_to_string(scrolled_typing, 100, 24)
      assert typing_screen =~ "@#{bob.username} typing..."
      assert find_screen_row(typing_screen, "msg-01") == before_row

      {:ok, peer_3} = Chat.send_message(bob_scope, general.id, "peer-after-typing", :web)
      {:noreply, after_typing} = ChatApp.handle_info({:new_message, peer_3}, scrolled_typing)
      assert after_typing.typing_users == %{}
      assert after_typing.unread_below_count == 1

      after_typing_screen = render_to_string(after_typing, 100, 24)
      assert after_typing_screen =~ "1 new message(s) below"
      assert find_screen_row(after_typing_screen, "msg-01") == before_row
    end

    test "viewport resize taller and message deletion clamp stale scroll_back and clear unread_below_count" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("m62_clamp_alice")
      bob = create_user!("m62_clamp_bob")
      bob_scope = Scope.for_user(bob)

      seeded =
        for i <- 1..20 do
          label = String.pad_leading("#{i}", 2, "0")
          {:ok, msg} = Chat.send_message(bob_scope, general.id, "clamp-#{label}", :web)
          msg
        end

      {:ok, state} = ChatApp.mount(ssh_user: alice.username, width: 100, height: 14)
      scrolled = Enum.reduce(1..8, state, fn _, acc -> send_key(acc, "page_up") end)
      assert scrolled.scroll_back > 0

      {:ok, extra} = Chat.send_message(bob_scope, general.id, "clamp-21", :web)
      {:noreply, scrolled} = ChatApp.handle_info({:new_message, extra}, scrolled)
      assert scrolled.unread_below_count == 1
      assert scrolled.scroll_back > 0
      assert render_to_string(scrolled, 100, 14) =~ "1 new message(s) below"

      # Partial resize taller (100x14 -> 100x24) clamps scroll_back to smaller positive max_scroll
      {:noreply, medium} = ChatApp.handle_event(%Resize{width: 100, height: 24}, scrolled)
      medium_max = Timeline.max_scroll(medium, Renderer.timeline_rect_for_frame(medium, 100, 24))
      assert medium_max > 0
      assert medium.scroll_back == medium_max
      assert medium.scroll_back < scrolled.scroll_back
      assert medium.unread_below_count == 1

      # Full resize taller (100x14 -> 100x60) where all messages fit clamps scroll_back to 0 & clears unread_below
      {:noreply, taller} = ChatApp.handle_event(%Resize{width: 100, height: 60}, scrolled)
      assert taller.viewport_height == 60
      assert taller.scroll_back == 0
      assert taller.unread_below_count == 0
      refute render_to_string(taller, 100, 60) =~ "new message(s) below"

      # Deleting 3 messages while scrolled up clamps scroll_back down to new positive max_scroll
      {first_three, remaining} = Enum.split(seeded, 3)

      after_partial_del =
        Enum.reduce(first_three, scrolled, fn msg, acc ->
          {:noreply, next_acc} =
            ChatApp.handle_info({:message_deleted, %{id: msg.id, room_id: general.id}}, acc)

          next_acc
        end)

      partial_max =
        Timeline.max_scroll(
          after_partial_del,
          Renderer.timeline_rect_for_frame(after_partial_del, 100, 14)
        )

      assert partial_max > 0
      assert after_partial_del.scroll_back == partial_max
      assert after_partial_del.scroll_back < scrolled.scroll_back
      assert after_partial_del.unread_below_count == 1

      # Deleting enough messages so everything fits clamps scroll_back to 0 & clears unread_below_count
      after_most_del =
        remaining
        |> Enum.take(15)
        |> Enum.reduce(after_partial_del, fn msg, acc ->
          {:noreply, next_acc} =
            ChatApp.handle_info({:message_deleted, %{id: msg.id, room_id: general.id}}, acc)

          next_acc
        end)

      assert after_most_del.scroll_back == 0
      assert after_most_del.unread_below_count == 0
      refute render_to_string(after_most_del, 100, 14) =~ "new message(s) below"
    end
  end

  describe "M6.3 TUI regressions: private-room @mention scoping, deleted-image cache eviction, and task teardown" do
    test "private-room @mention autocomplete excludes globally online outsiders and departed members" do
      Chat.ensure_default_rooms!()
      alice = create_user!("m63_priv_alice")
      bob = create_user!("m63_priv_bob")
      charlie = create_user!("m63_priv_charlie")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, secret_room} =
        Chat.create_channel(alice_scope, %{
          name: "m63-secret",
          kind: :private,
          topic: "Invite only"
        })

      # Simulate Bob and uninvited outsider Charlie both logged into Web #general
      {:ok, _} = Presence.track_session(self(), bob, :web)
      {:ok, _} = Presence.track_session(self(), charlie, :web)

      {:ok, state} = ChatApp.mount(ssh_user: alice.username)
      secret_idx = Enum.find_index(state.rooms, &(&1.id == secret_room.id))
      state = %{state | focus: :rooms, selected_room_idx: secret_idx} |> send_key("enter")
      assert state.active_room_id == secret_room.id
      assert state.focus == :composer

      # Both Bob and Charlie are globally online in state.online_users
      assert Enum.any?(state.online_users, &(&1.user_id == bob.id))
      assert Enum.any?(state.online_users, &(&1.user_id == charlie.id))

      # Neither uninvited outsider appears in @mention autocomplete inside secret_room
      assert Autocomplete.match(%{state | input_value: "@m63_priv_b"}) == :none
      assert Autocomplete.match(%{state | input_value: "@m63_priv_c"}) == :none

      # Invite Bob -> {:room_members_updated, secret_room.id} -> @bob matches with online?: true
      {:ok, _room, _user} = Chat.invite_to_room(alice_scope, secret_room.id, bob.username)
      {:noreply, state} = ChatApp.handle_info({:room_members_updated, secret_room.id}, state)

      assert {:mention, _ctx, [bob_cand]} =
               Autocomplete.match(%{state | input_value: "@m63_priv_b"})

      assert bob_cand.username == bob.username
      assert bob_cand.online? == true
      assert Autocomplete.match(%{state | input_value: "@m63_priv_c"}) == :none

      # Bob leaves secret_room while remaining globally online -> @bob immediately disappears
      :ok = Chat.leave_room(bob_scope, secret_room.id)
      {:noreply, state} = ChatApp.handle_info({:room_members_updated, secret_room.id}, state)

      assert Enum.any?(state.online_users, &(&1.user_id == bob.id))
      assert Autocomplete.match(%{state | input_value: "@m63_priv_b"}) == :none
      assert Autocomplete.match(%{state | input_value: "@m63_priv_c"}) == :none
    end

    test "message deletion evicts cached image handles and drops late in-flight results without evicting live LRU entries" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("m63_img_alice")
      bob = create_user!("m63_img_bob")
      bob_scope = Scope.for_user(bob)
      png = File.read!(@logo_path)

      {:ok, del_msg} =
        Chat.send_message(bob_scope, general.id, "will be deleted", :web,
          attachments: [%{filename: "delete_me.png", data: png}]
        )

      {:ok, live_msg} =
        Chat.send_message(bob_scope, general.id, "stays live", :web,
          attachments: [%{filename: "stay_live.png", data: png}]
        )

      [del_att] = del_msg.attachments
      [live_att] = live_msg.attachments

      {:ok, state} = ChatApp.mount(ssh_user: alice.username)
      state = state |> wait_for_image_loaded(del_att.id) |> wait_for_image_loaded(live_att.id)

      assert {:ok, %ImageWidget{} = decoded_img} =
               ImageCache.lookup(state.image_cache, del_att.id)

      assert {:ok, %ImageWidget{}} = ImageCache.lookup(state.image_cache, live_att.id)
      assert ImageCache.size(state.image_cache) == 2

      # Deleting del_msg immediately evicts del_att from ImageCache while preserving live_att
      {:noreply, after_del} =
        ChatApp.handle_info({:message_deleted, %{id: del_msg.id, room_id: general.id}}, state)

      assert ImageCache.lookup(after_del.image_cache, del_att.id) == :miss
      assert ImageCache.size(after_del.image_cache) == 1
      assert {:ok, %ImageWidget{}} = ImageCache.lookup(after_del.image_cache, live_att.id)

      # Saturate cache to 8 live LRU entries and mark del_att as if a decode had been in flight
      gen = after_del.image_cache.generation

      full_cache =
        Enum.reduce(1..7, after_del.image_cache, fn i, acc ->
          ImageCache.put_result(acc, "live-lru-#{i}", gen, {:ok, decoded_img})
        end)

      full_cache = %{full_cache | in_flight: MapSet.put(full_cache.in_flight, del_att.id)}
      assert ImageCache.size(full_cache) == 8

      # Late {:image_cache_result, del_att.id, gen, {:ok, img}} is dropped without caching or evicting live LRU entries
      {:noreply, after_late} =
        ChatApp.handle_info(
          {:image_cache_result, del_att.id, gen, {:ok, decoded_img}},
          %{after_del | image_cache: full_cache}
        )

      assert ImageCache.lookup(after_late.image_cache, del_att.id) == :miss
      refute MapSet.member?(after_late.image_cache.in_flight, del_att.id)
      assert ImageCache.size(after_late.image_cache) == 8
      assert {:ok, %ImageWidget{}} = ImageCache.lookup(after_late.image_cache, live_att.id)

      for i <- 1..7 do
        assert {:ok, %ImageWidget{}} = ImageCache.lookup(after_late.image_cache, "live-lru-#{i}")
      end
    end

    test "ChatApp.terminate/2 cleanly cancels in-flight ImageCache tasks and handles non-map states safely" do
      Chat.ensure_default_rooms!()
      alice = create_user!("m63_term_alice")
      test_pid = self()

      blocking_fetch = fn _scope, id ->
        send(test_pid, {:term_worker_started, id, self()})

        receive do
          :never -> {:ok, <<>>}
        end
      end

      {:ok, state} = ChatApp.mount(ssh_user: alice.username)

      cache =
        ImageCache.request(state.image_cache, "term-att-1", state.scope, fetch_fn: blocking_fetch)

      assert_receive {:term_worker_started, "term-att-1", worker_pid}, 2_000
      outer_pid = Map.fetch!(cache.in_flight_pids, "term-att-1")
      assert Process.alive?(outer_pid)
      assert Process.alive?(worker_pid)

      assert :ok == ChatApp.terminate(:normal, %{state | image_cache: cache})
      refute Process.alive?(outer_pid)
      refute Process.alive?(worker_pid)

      # Defensive guards for non-map / partial states
      assert :ok == ChatApp.terminate(:normal, nil)
      assert :ok == ChatApp.terminate(:shutdown, %{})

      # Real ExRatatui.Server lifecycle invokes ChatApp.terminate/2 cleanly on GenServer.stop/1
      {:ok, tui_pid} =
        ChatApp.start_link(name: nil, test_mode: {100, 30}, ssh_user: alice.username)

      :sys.replace_state(tui_pid, fn server_state ->
        updated_cache =
          ImageCache.request(server_state.user_state.image_cache, "srv-term-1", state.scope,
            caller: tui_pid,
            fetch_fn: blocking_fetch
          )

        %{server_state | user_state: %{server_state.user_state | image_cache: updated_cache}}
      end)

      assert_receive {:term_worker_started, "srv-term-1", srv_worker_pid}, 2_000
      srv_outer_pid = :sys.get_state(tui_pid).user_state.image_cache.in_flight_pids["srv-term-1"]
      assert Process.alive?(srv_outer_pid)
      assert Process.alive?(srv_worker_pid)

      ref = Process.monitor(tui_pid)
      assert :ok == GenServer.stop(tui_pid)
      assert_receive {:DOWN, ^ref, :process, ^tui_pid, :normal}, 1_000
      refute Process.alive?(srv_outer_pid)
      refute Process.alive?(srv_worker_pid)
    end
  end

  describe "M6.4 TUI regressions: exact-match @mention Enter submission" do
    test "submits exact @username on first Enter while keeping partial, display-name, and Tab completion" do
      [general, _random] = Chat.ensure_default_rooms!()
      sender = create_user!("m64_sender")
      alice = create_user!("m64_alice")
      alice_two = create_user!("m64_alice_2")

      {:ok, bob} =
        Accounts.register_user(%{
          username: "m64_bob",
          display_name: "Robert Ops",
          password: "supersecretpassword"
        })

      # Make alice_two online while alice stays offline to verify exact-match priority over online prefix
      {:ok, _} = Presence.track_session(self(), alice_two, :web)

      for peer <- [alice, alice_two, bob] do
        {:ok, _} =
          Chat.send_message(Scope.for_user(peer), general.id, "hi from #{peer.username}", :web)
      end

      {:ok, state} = ChatApp.mount(ssh_user: sender.username)
      initial_count = length(state.messages)

      type_chars = fn st, text ->
        text
        |> String.graphemes()
        |> Enum.reduce(st, fn ch, acc -> send_key(acc, ch) end)
      end

      # (a) Exact username at end of message submits immediately on first Enter and clears input_value
      state =
        state
        |> type_chars.("Ready to cut release @#{alice.username}")
        |> send_key("enter")

      assert state.input_value == ""
      assert ExRatatui.text_input_get_value(state.input) == ""
      assert length(state.messages) == initial_count + 1
      assert List.last(state.messages).body == "Ready to cut release @#{alice.username}"

      # Case-insensitive exact username also submits immediately on first Enter
      upper_handle = String.upcase(alice.username)

      state =
        state
        |> type_chars.("Ready to cut release @#{upper_handle}")
        |> send_key("enter")

      assert state.input_value == ""
      assert length(state.messages) == initial_count + 2
      assert List.last(state.messages).body == "Ready to cut release @#{upper_handle}"

      # (b) Partial prefix + Enter still completes without sending
      state =
        state
        |> type_chars.("hey @m64_b")
        |> send_key("enter")

      assert state.input_value == "hey @#{bob.username} "
      assert length(state.messages) == initial_count + 2

      # Clear composer for next check
      :ok = ExRatatui.text_input_set_value(state.input, "")
      state = %{state | input_value: "", autocomplete_idx: 0, autocomplete_dismissed: false}

      # (c) Display-name query (partial and exact display-name token) + Enter still completes to @username
      state =
        state
        |> type_chars.("hey @rob")
        |> send_key("enter")

      assert state.input_value == "hey @#{bob.username} "
      assert length(state.messages) == initial_count + 2

      :ok = ExRatatui.text_input_set_value(state.input, "")
      state = %{state | input_value: "", autocomplete_idx: 0, autocomplete_dismissed: false}

      state =
        state
        |> type_chars.("hey @robert")
        |> send_key("enter")

      assert state.input_value == "hey @#{bob.username} "
      assert length(state.messages) == initial_count + 2

      # (d) Ambiguous exact prefix (offline m64_alice vs online m64_alice_2):
      #     - Direct Enter sends @m64_alice
      #     - Down + Enter completes @m64_alice_2 (without sending)
      #     - Direct Tab completes @m64_alice  (without sending)
      :ok = ExRatatui.text_input_set_value(state.input, "")
      state = %{state | input_value: "", autocomplete_idx: 0, autocomplete_dismissed: false}

      state =
        state
        |> type_chars.("ping @#{alice.username}")
        |> send_key("enter")

      assert state.input_value == ""
      assert length(state.messages) == initial_count + 3
      assert List.last(state.messages).body == "ping @#{alice.username}"

      state =
        state
        |> type_chars.("ping @#{alice.username}")
        |> send_key("down")
        |> send_key("enter")

      assert state.input_value == "ping @#{alice_two.username} "
      assert length(state.messages) == initial_count + 3

      :ok = ExRatatui.text_input_set_value(state.input, "")
      state = %{state | input_value: "", autocomplete_idx: 0, autocomplete_dismissed: false}

      state =
        state
        |> type_chars.("ping @#{alice.username}")
        |> send_key("tab")

      assert state.input_value == "ping @#{alice.username} "
      assert length(state.messages) == initial_count + 3
    end
  end

  describe "Tier-5 TUI hardening (T5-S4, T5-S5, T5-S6, T5-S7, T5-S8, T5-S9, T5-S11, T5-S12)" do
    test "handles :ssh_font_size, row-shrinking scroll clamps, unread_below_ids sync, and selection shift on delete (T5-S4, T5-S5)" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_s5_alice")
      bob = create_user!("t5_s5_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      seeded =
        for i <- 1..15 do
          {:ok, m} = Chat.send_message(alice_scope, general.id, "line-#{i}", :web)
          m
        end

      {:ok, multi} =
        Chat.send_message(alice_scope, general.id, "m1\nm2\nm3\nm4\nm5\nm6", :web)

      {:ok, reacted, :added} = Chat.toggle_reaction(bob_scope, multi.id, "👍")

      {:ok, state} = ChatApp.mount(ssh_user: alice.username, width: 100, height: 14)

      # T5-S4: {:ssh_font_size, {16, 32}} updates font_size and clamps scroll_back
      {:noreply, state} = ChatApp.handle_info({:ssh_font_size, {16, 32}}, state)
      assert state.font_size == {16, 32}

      # Scroll up to max_scroll
      max_s = Timeline.max_scroll(state, Renderer.timeline_rect_for_frame(state, 100, 14))
      assert max_s > 0
      state = %{state | scroll_back: max_s}

      # 1. Removing last reaction shrinks timeline by 1 row and clamps scroll_back <= new max
      {:ok, un_reacted, :removed} = Chat.toggle_reaction(bob_scope, multi.id, "👍")

      {:noreply, state} =
        ChatApp.handle_info(
          {:reactions_updated, %{room_id: general.id, message: un_reacted}},
          state
        )

      new_max_after_react =
        Timeline.max_scroll(state, Renderer.timeline_rect_for_frame(state, 100, 14))

      assert state.scroll_back <= new_max_after_react

      # 2. Editing 6-line message to 1 line shrinks timeline and clamps scroll_back <= new max
      state = %{state | scroll_back: new_max_after_react}
      {:ok, shortened} = Chat.edit_message(alice_scope, multi.id, "short")
      {:noreply, state} = ChatApp.handle_info({:message_updated, shortened}, state)

      new_max_after_edit =
        Timeline.max_scroll(state, Renderer.timeline_rect_for_frame(state, 100, 14))

      assert state.scroll_back <= new_max_after_edit

      # 3. :clear_typing clamps scroll_back after typing banner disappears
      state = %{
        state
        | typing_users: %{
            bob.id => %{username: bob.username, at: System.monotonic_time(:millisecond) - 10_000}
          },
          notice: nil,
          scroll_back: new_max_after_edit + 1
      }

      {:noreply, state} = ChatApp.handle_info({:clear_typing, bob.id}, state)

      new_max_after_typing =
        Timeline.max_scroll(state, Renderer.timeline_rect_for_frame(state, 100, 14))

      assert state.scroll_back <= new_max_after_typing

      # 4. unread_below_ids decrements on unread-below delete, preserves on older delete above
      {:ok, unread_msg} = Chat.send_message(bob_scope, general.id, "below-msg", :web)
      state = %{state | scroll_back: max(new_max_after_typing, 1)}
      {:noreply, state} = ChatApp.handle_info({:new_message, unread_msg}, state)
      assert state.unread_below_count == 1

      older_msg = hd(seeded)

      {:noreply, state} =
        ChatApp.handle_info({:message_deleted, %{id: older_msg.id, room_id: general.id}}, state)

      assert state.unread_below_count == 1

      {:noreply, state} =
        ChatApp.handle_info({:message_deleted, %{id: unread_msg.id, room_id: general.id}}, state)

      assert state.unread_below_count == 0

      # 5. Deleting a message BEFORE selected_message_idx shifts index down by 1 keeping same message selected
      state = %{state | focus: :timeline, selected_message_idx: 3}
      selected_before = Enum.at(state.messages, 3)
      first_remaining = hd(state.messages)

      {:noreply, state} =
        ChatApp.handle_info(
          {:message_deleted, %{id: first_remaining.id, room_id: general.id}},
          state
        )

      assert state.selected_message_idx == 2
      assert Enum.at(state.messages, state.selected_message_idx).id == selected_before.id
      assert reacted.id == multi.id
    end

    test "rejects stale/malformed :user_profile_updated and deduplicates identical echoes (T5-S6)" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_s6_alice")
      bob = create_user!("t5_s6_bob")
      bob_scope = Scope.for_user(bob)
      {:ok, _} = Chat.send_message(bob_scope, general.id, "hello from bob", :web)

      {:ok, state} = ChatApp.mount(ssh_user: alice.username)

      # Malformed %User{id: nil, username: nil} is ignored safely
      {:noreply, state} =
        ChatApp.handle_info({:user_profile_updated, %User{id: nil, username: nil}}, state)

      assert state.user.username == alice.username

      # Update self via /nick -> fresh display name applied
      state = submit_command(state, "/nick Fresh Alice")
      assert state.user.display_name == "Fresh Alice"
      fresh_alice = state.user

      # Duplicate identical PubSub echo short-circuits cleanly
      {:noreply, after_dup} = ChatApp.handle_info({:user_profile_updated, fresh_alice}, state)
      assert after_dup == state

      # Stale older self update is ignored
      stale_alice = %{
        fresh_alice
        | display_name: "Stale Alice",
          updated_at: DateTime.add(fresh_alice.updated_at, -30, :second)
      }

      {:noreply, after_stale} = ChatApp.handle_info({:user_profile_updated, stale_alice}, state)
      assert after_stale.user.display_name == "Fresh Alice"

      # Peer update applies fresh, then ignores stale older peer update
      {:ok, fresh_bob} = Accounts.update_user_profile(bob_scope, %{display_name: "Fresh Bob"})
      {:noreply, state} = ChatApp.handle_info({:user_profile_updated, fresh_bob}, state)
      assert Enum.find(state.messages, &(&1.user_id == bob.id)).user.display_name == "Fresh Bob"

      stale_bob = %{
        fresh_bob
        | display_name: "Stale Bob",
          updated_at: DateTime.add(fresh_bob.updated_at, -30, :second)
      }

      {:noreply, state} = ChatApp.handle_info({:user_profile_updated, stale_bob}, state)
      assert Enum.find(state.messages, &(&1.user_id == bob.id)).user.display_name == "Fresh Bob"
    end

    test "sanitizes bracketed Paste & Key controls, drops invalid UTF-8, and enforces 4000-char composer cap (T5-S7)" do
      Chat.ensure_default_rooms!()
      alice = create_user!("t5_s7_alice")
      {:ok, state} = ChatApp.mount(ssh_user: alice.username)

      # Bracketed paste strips C0/ESC/DEL/C1/bidi and collapses CR/LF/TAB to spaces
      {:noreply, state} =
        ChatApp.handle_event(
          %Paste{content: "hello\r\nworld\t\e[31m\x00\a\u009B\u202Eok"},
          state
        )

      assert state.input_value == "hello world [31mok"

      # Invalid UTF-8 and nil pastes are no-ops without crash
      {:noreply, state} = ChatApp.handle_event(%Paste{content: <<0xFF, 0xFE>>}, state)
      {:noreply, state} = ChatApp.handle_event(%Paste{content: nil}, state)
      assert state.input_value == "hello world [31mok"

      # Adversarial single-codepoint Key controls are rejected
      for bad_key <- ["\e", "\x00", "\a", "\u009B", "\u202E", <<0xFF>>] do
        state = send_key(state, bad_key)
        assert state.input_value == "hello world [31mok"
      end

      # Oversized paste and subsequent keystrokes are capped at 4,000 characters
      :ok = ExRatatui.text_input_set_value(state.input, "")
      state = %{state | input_value: ""}

      {:noreply, state} =
        ChatApp.handle_event(%Paste{content: String.duplicate("x", 10_000)}, state)

      assert String.length(state.input_value) == 4_000

      state = send_key(state, "z")
      assert String.length(state.input_value) == 4_000
      refute String.ends_with?(state.input_value, "z")
    end

    test "truncates long private room labels with ellipsis so unread & mention badges remain visible at narrow widths (T5-S8)" do
      Chat.ensure_default_rooms!()
      alice = create_user!("t5_s8_alice")
      bob = create_user!("t5_s8_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, priv} =
        Chat.create_channel(alice_scope, %{name: "engineering-deployments-prod", kind: :private})

      {:ok, _, _} = Chat.invite_to_room(alice_scope, priv.id, bob.username)
      {:ok, _} = Chat.send_message(bob_scope, priv.id, "alert @#{alice.username} deploy", :web)

      {:ok, state} = ChatApp.mount(ssh_user: alice.username, width: 72, height: 24)

      for width <- [72, 100] do
        screen = render_text(state, width, 24)
        assert screen =~ "…"
        assert screen =~ "(1)"
        assert screen =~ "@1"
      end
    end

    test "drains bounded pending_image_ids overflow queue on burst without LRU thrash loop on /view #1 (T5-S9)" do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_s9_alice")
      bob = create_user!("t5_s9_bob")
      bob_scope = Scope.for_user(bob)
      png = File.read!(@logo_path)

      # Seed 8 initial image messages -> fills all 8 in-flight slots
      {:ok, state} = ChatApp.mount(ssh_user: alice.username, initial_image_protocol: :halfblocks)

      {state, seeded_att_ids} =
        Enum.reduce(1..8, {state, []}, fn i, {acc, ids} ->
          {:ok, m} =
            Chat.send_message(bob_scope, general.id, "img-#{i}", :web,
              attachments: [%{filename: "p#{i}.png", data: png}]
            )

          {:noreply, next_acc} = ChatApp.handle_info({:new_message, m}, acc)
          [att] = m.attachments
          {next_acc, ids ++ [att.id]}
        end)

      # Force all 8 into in_flight to simulate slow fetches, then burst 9th & 10th image messages
      full_cache = %{
        state.image_cache
        | entries: %{},
          access: %{},
          in_flight: MapSet.new(seeded_att_ids),
          in_flight_pids: %{}
      }

      state = %{state | image_cache: full_cache, pending_image_ids: []}

      {:ok, m9} =
        Chat.send_message(bob_scope, general.id, "img-9", :web,
          attachments: [%{filename: "p9.png", data: png}]
        )

      {:ok, m10} =
        Chat.send_message(bob_scope, general.id, "img-10", :web,
          attachments: [%{filename: "p10.png", data: png}]
        )

      [att9] = m9.attachments
      [att10] = m10.attachments

      {:noreply, state} = ChatApp.handle_info({:new_message, m9}, state)
      {:noreply, state} = ChatApp.handle_info({:new_message, m10}, state)
      assert att9.id in state.pending_image_ids
      assert att10.id in state.pending_image_ids

      # Completing 2 in-flight slots drains att10 and att9 out of pending_image_ids into in_flight
      {:ok, sample_img} = ExRatatui.Image.new(png)
      gen = state.image_cache.generation
      [done1, done2 | _] = seeded_att_ids

      {:noreply, state} =
        ChatApp.handle_info({:image_cache_result, done1, gen, {:ok, sample_img}}, state)

      {:noreply, state} =
        ChatApp.handle_info({:image_cache_result, done2, gen, {:ok, sample_img}}, state)

      assert state.pending_image_ids == []
      assert ImageCache.lookup(state.image_cache, att9.id) == :loading
      assert ImageCache.lookup(state.image_cache, att10.id) == :loading

      # Complete att9 and att10 -> cached {:ok, %ImageWidget{}}
      {:noreply, state} =
        ChatApp.handle_info({:image_cache_result, att9.id, gen, {:ok, sample_img}}, state)

      {:noreply, state} =
        ChatApp.handle_info({:image_cache_result, att10.id, gen, {:ok, sample_img}}, state)

      assert {:ok, %ImageWidget{}} = ImageCache.lookup(state.image_cache, att9.id)
      assert {:ok, %ImageWidget{}} = ImageCache.lookup(state.image_cache, att10.id)

      # Anti-thrash check: with 8 newest cached and pending_image_ids == [], /view #1 completes with 0 in_flight
      _ = ImageCache.cancel_in_flight(state.image_cache)

      state = %{
        state
        | image_cache: %{state.image_cache | in_flight: MapSet.new(), in_flight_pids: %{}}
      }

      state = submit_command(state, "/view #1")
      [att1_id | _] = seeded_att_ids

      {:noreply, state} =
        ChatApp.handle_info(
          {:image_cache_result, att1_id, state.image_cache.generation, {:ok, sample_img}},
          state
        )

      assert MapSet.size(state.image_cache.in_flight) == 0
      assert state.pending_image_ids == []

      # Close lightbox, then verify /imgproto off and room switch clear pending_image_ids
      state = send_key(state, "esc")
      assert is_nil(state.popup)

      state = %{state | pending_image_ids: [att9.id]}
      state = submit_command(state, "/imgproto off")
      assert state.pending_image_ids == []

      state = %{state | pending_image_ids: [att9.id]}
      state = state |> send_key("tab") |> send_key("down") |> send_key("enter")
      assert state.active_room_id == random.id
      assert state.pending_image_ids == []
      :ok = ChatApp.terminate(:normal, state)
    end

    test "preserves 0-row visual drift when tall inline image slots shrink on live peer message (T5-S11)" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_s11_alice")
      bob = create_user!("t5_s11_bob")
      bob_scope = Scope.for_user(bob)
      tall_png = File.read!(@logo_path)

      for i <- 1..3 do
        {:ok, _} =
          Chat.send_message(bob_scope, general.id, "img-caption-#{i}", :web,
            attachments: [%{filename: "tall_#{i}.png", data: tall_png}]
          )
      end

      for i <- 1..6 do
        {:ok, _} = Chat.send_message(bob_scope, general.id, "tail-text-#{i}", :web)
      end

      {:ok, state} =
        ChatApp.mount(
          ssh_user: alice.username,
          width: 100,
          height: 18,
          initial_image_protocol: :halfblocks
        )

      state = %{state | notice: nil}
      max_s = Timeline.max_scroll(state, Renderer.timeline_rect_for_frame(state, 100, 18))
      assert max_s > 8
      scrolled = %{state | scroll_back: 10}

      before_screen = render_text(scrolled, 100, 18)
      before_row = find_screen_row(before_screen, "img-caption-3")
      assert is_integer(before_row)

      {:ok, live_msg} = Chat.send_message(bob_scope, general.id, "live arrival", :web)
      {:noreply, after_live} = ChatApp.handle_info({:new_message, live_msg}, scrolled)

      after_screen = render_text(after_live, 100, 18)
      after_row = find_screen_row(after_screen, "img-caption-3")
      assert after_row == before_row
      :ok = ChatApp.terminate(:normal, after_live)
    end

    test "handles {:room_unread_updated, _} silently, refreshes child reply quotes on parent edit, and sanitizes /search popup (T5-S12)" do
      [general, random] = Chat.ensure_default_rooms!()
      alice = create_user!("t5_s12_alice")
      bob = create_user!("t5_s12_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)
      parent_pid = self()

      {:ok, _} = Chat.send_message(bob_scope, random.id, "unread in random", :web)

      {:ok, parent_msg} = Chat.send_message(alice_scope, general.id, "ORIGINAL_PARENT_TEXT", :web)

      {:ok, _child_msg} =
        Chat.send_message(bob_scope, general.id, "replying to parent", :web,
          reply_to_id: parent_msg.id
        )

      {:ok, _evil_msg} =
        Chat.send_message(
          bob_scope,
          general.id,
          "searchprobe \e]0;PWN\a\u009B31m\n# FAKE_H1",
          :web
        )

      {:ok, state} =
        ChatApp.mount(
          ssh_user: alice.username,
          bell_cooldown_ms: 0,
          bell_fn: fn -> send(parent_pid, :t5_s12_bell) end,
          osc_title_fn: fn title -> send(parent_pid, {:t5_s12_osc, title}) end
        )

      assert_received {:t5_s12_osc, "(1) #general · Freechat"}

      # (a) {:room_unread_updated, random.id} clears unread badge, OSC prefix, and activity_bell_ts with ZERO bell
      state = %{state | bell_mode: :all, activity_bell_ts: %{random.id => DateTime.utc_now()}}
      :ok = Chat.mark_room_read(alice_scope, random.id)
      {:noreply, state} = ChatApp.handle_info({:room_unread_updated, random.id}, state)

      assert Enum.find(state.rooms, &(&1.id == random.id)).unread_count == 0
      refute Map.has_key?(state.activity_bell_ts, random.id)
      assert_received {:t5_s12_osc, "#general · Freechat"}
      refute_received :t5_s12_bell

      # (b) Parent edit refreshes child reply quote both via local /edit and PubSub :message_updated
      assert render_text(state, 100, 30) =~ "ORIGINAL_PARENT_TEXT"
      state = submit_command(state, "/edit #1 EDITED_LOCAL_PARENT")
      screen_after_local = render_text(state, 100, 30)
      assert screen_after_local =~ "EDITED_LOCAL_PARENT"
      refute screen_after_local =~ "ORIGINAL_PARENT_TEXT"

      {:ok, edited_remote} = Chat.edit_message(alice_scope, parent_msg.id, "EDITED_PUBSUB_PARENT")
      {:noreply, state} = ChatApp.handle_info({:message_updated, edited_remote}, state)
      screen_after_pubsub = render_text(state, 100, 30)
      assert screen_after_pubsub =~ "EDITED_PUBSUB_PARENT"
      refute screen_after_pubsub =~ "EDITED_LOCAL_PARENT"

      # (c) /search sanitizes control sequences and injected Markdown headings
      state = submit_command(state, "/search searchprobe")
      assert is_map(state.popup)
      refute state.popup.markdown =~ "\e"
      refute state.popup.markdown =~ <<7>>
      refute state.popup.markdown =~ "\u009B"
      refute state.popup.markdown =~ "\n# FAKE_H1"
      refute state.notice =~ "\e"
      refute state.notice =~ "\n"
    end

    test "handles crashed ImageCache decode task :DOWN by releasing slot and draining pending_image_ids" do
      [general, _random] = Chat.ensure_default_rooms!()
      alice = create_user!("down_alice")
      bob = create_user!("down_bob")
      bob_scope = Scope.for_user(bob)
      png = File.read!(@logo_path)
      test_pid = self()

      {:ok, m1} =
        Chat.send_message(bob_scope, general.id, "img-1", :web,
          attachments: [%{filename: "d1.png", data: png}]
        )

      {:ok, m2} =
        Chat.send_message(bob_scope, general.id, "img-2", :web,
          attachments: [%{filename: "d2.png", data: png}]
        )

      [att1] = m1.attachments
      [att2] = m2.attachments

      {:ok, state} = ChatApp.mount(ssh_user: alice.username, initial_image_protocol: :halfblocks)
      :ok = ChatApp.terminate(:normal, state)

      blocking_fetch = fn _scope, id ->
        send(test_pid, {:chat_app_worker_started, id, self()})

        receive do
          :never -> {:ok, <<>>}
        end
      end

      # Unrelated :DOWN is a safe no-op
      assert {:noreply, ^state} =
               ChatApp.handle_info({:DOWN, make_ref(), :process, self(), :normal}, state)

      # Case 1: crashed task for an attachment still in the room stores error and drains pending queue
      cache =
        ImageCache.new(max_entries: 1)
        |> ImageCache.request(att1.id, state.scope, fetch_fn: blocking_fetch)

      assert_receive {:chat_app_worker_started, id1, _}, 2_000
      assert id1 == att1.id
      outer1 = Map.fetch!(cache.in_flight_pids, att1.id)

      state = %{state | image_cache: cache, pending_image_ids: [att2.id]}

      Process.exit(outer1, :kill)
      assert_receive {:DOWN, ref1, :process, ^outer1, :killed}, 2_000

      {:noreply, state} = ChatApp.handle_info({:DOWN, ref1, :process, outer1, :killed}, state)
      assert ImageCache.lookup(state.image_cache, att1.id) == {:error, {:exit, :killed}}
      assert ImageCache.lookup(state.image_cache, att2.id) == :loading
      assert state.pending_image_ids == []

      # Clean up the drained att2 task (it uses the real DB fetch/decode)
      :ok = ChatApp.terminate(:normal, state)

      # Case 2: crashed task for an attachment no longer in the room is deleted without caching an error
      gone_id = "gone-att-id"

      gone_cache =
        ImageCache.new(max_entries: 1)
        |> ImageCache.request(gone_id, state.scope, fetch_fn: blocking_fetch)

      assert_receive {:chat_app_worker_started, ^gone_id, _}, 2_000
      gone_outer = Map.fetch!(gone_cache.in_flight_pids, gone_id)
      state = %{state | image_cache: gone_cache, pending_image_ids: []}

      Process.exit(gone_outer, :kill)
      assert_receive {:DOWN, ref_gone, :process, ^gone_outer, :killed}, 2_000

      {:noreply, state} =
        ChatApp.handle_info({:DOWN, ref_gone, :process, gone_outer, :killed}, state)

      assert ImageCache.lookup(state.image_cache, gone_id) == :miss
      assert MapSet.size(state.image_cache.in_flight) == 0
      assert state.image_cache.in_flight_monitors == %{}
      :ok = ChatApp.terminate(:normal, state)
    end

    test "scrubbed dual-topic public_user broadcast preserves bell_mode and private fields" do
      Chat.ensure_default_rooms!()
      alice = create_user!("tui_dual_topic_alice")
      alice_scope = Scope.for_user(alice)
      {:ok, alice} = Accounts.update_ssh_bell_mode(alice_scope, :all)
      orig_hash = alice.hashed_password
      assert is_binary(orig_hash)

      {:ok, state} = ChatApp.mount(ssh_user: alice.username)
      assert state.bell_mode == :all

      scrubbed = %{
        alice
        | display_name: "Alice Public",
          hashed_password: nil,
          ssh_password_enabled: false,
          ssh_bell_mode: :off
      }

      {:noreply, updated} = ChatApp.handle_info({:user_profile_updated, scrubbed}, state)
      assert updated.user.display_name == "Alice Public"
      assert updated.user.hashed_password == orig_hash
      assert updated.user.ssh_password_enabled == alice.ssh_password_enabled
      assert updated.user.ssh_bell_mode == :all
      assert updated.bell_mode == :all
    end
  end

  defp find_screen_row(screen, needle) do
    screen
    |> String.split("\n")
    |> Enum.find_index(&(&1 =~ needle))
  end
end
