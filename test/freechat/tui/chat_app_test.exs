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

  test "sends ssh messages, handles slash commands, and renders 3-column TUI layout" do
    Chat.ensure_default_rooms!()
    alice = create_user!("alice")
    bob = create_user!("bob")
    alice_scope = Scope.for_user(alice)
    bob_scope = Scope.for_user(bob)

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

    # Send a regular message in #general
    inject_text(tui_pid, "hello from tui")
    inject_enter(tui_pid)

    [general | _] = Chat.list_sidebar_rooms(alice_scope)
    {:ok, msgs} = Chat.list_messages(alice_scope, general.id)
    assert Enum.any?(msgs, &(&1.body == "hello from tui" and &1.origin == :ssh))

    # Create a private channel via /private and invite @bob
    inject_text(tui_pid, "/private #ops Secret ops")
    inject_enter(tui_pid)
    inject_text(tui_pid, "/invite @bob")
    inject_enter(tui_pid)
    inject_text(tui_pid, "ops ping")
    inject_enter(tui_pid)

    bob_rooms = Chat.list_sidebar_rooms(bob_scope)
    ops_entry = Enum.find(bob_rooms, &(&1.name == "ops"))
    assert ops_entry != nil
    assert ops_entry.unread?

    # Open DM via /dm @bob and render buffer via CellSession
    inject_text(tui_pid, "/dm @bob")
    inject_enter(tui_pid)
    inject_text(tui_pid, "dm via ssh")
    inject_enter(tui_pid)

    {:ok, dm_room} = Chat.get_or_create_dm(bob_scope, "alice")
    {:ok, dm_msgs} = Chat.list_messages(bob_scope, dm_room.id)
    assert Enum.any?(dm_msgs, &(&1.body == "dm via ssh" and &1.origin == :ssh))

    # Receive live web message over PubSub into active DM
    {:ok, _web_msg} = Chat.send_message(bob_scope, dm_room.id, "reply from web", :web)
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

    # Verify rendered CellSession buffer contains expected UI sections & messages
    {:ok, mounted_state} = ChatApp.mount(ssh_user: alice.username)
    screen = render_to_string(mounted_state, 100, 30)
    assert screen =~ "Freechat SSH TUI"
    assert screen =~ "@alice"
    assert screen =~ "#general"
    assert screen =~ "Online"

    narrow_screen = render_to_string(mounted_state, 70, 24)
    refute narrow_screen =~ "Online ["
  end
end
