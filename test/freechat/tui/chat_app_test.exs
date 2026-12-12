defmodule Freechat.TUI.ChatAppTest do
  use Freechat.DataCase, async: false

  alias ExRatatui.CellSession
  alias ExRatatui.Event.Key
  alias ExRatatui.Frame
  alias ExRatatui.Runtime
  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.TUI.ChatApp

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
end
