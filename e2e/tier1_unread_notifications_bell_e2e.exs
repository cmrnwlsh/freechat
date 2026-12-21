Code.require_file("support/e2e_case.exs", __DIR__)

defmodule Freechat.E2E.Tier1UnreadNotificationsBellTest do
  @moduledoc """
  Tier 1 (Feature Coverage) opaque-box E2E tests for:
  - FA-03: Unread Counts, Browser `<title>`, Sidebar Badges, Dead-Render Guard & `"New messages"` Divider (Web + SSH)
  - FA-04: Notifications, Web `browser_notify`, SSH Terminal Bell (`\\a`) & OSC 0 Window Titles (Headless + Live OTP `:ssh`)
  """

  use Freechat.E2ECase, async: false

  alias Freechat.Accounts
  alias Freechat.Chat

  # ===========================================================================
  # FA-03: Unread Counts, <title>, Sidebar Badges & "New messages" Divider
  # ===========================================================================

  describe "FA-03: Unread Counts, Title, Watermark & Divider" do
    test "FA-03.1: list_sidebar_rooms/1 reports exact integer unread_count and list_messages_page/3 returns prior last_read_at watermark" do
      [general, random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, old_msg} = Chat.send_message(bob_scope, random.id, "Already seen", :web)
      monotonic_tick()
      :ok = Chat.mark_room_read(alice_scope, random.id)
      monotonic_tick()

      {:ok, u1} = Chat.send_message(bob_scope, random.id, "Unread one", :web)
      monotonic_tick()
      {:ok, u2} = Chat.send_message(bob_scope, random.id, "Unread two", :web)
      monotonic_tick()
      {:ok, u3} = Chat.send_message(bob_scope, random.id, "Unread three", :web)

      general_entry = find_sidebar_entry(alice_scope, general.id)
      random_entry = find_sidebar_entry(alice_scope, random.id)

      assert general_entry.unread_count == 0
      assert random_entry.unread_count == 3
      assert random_entry.unread? == true

      assert {:ok, %{messages: msgs, has_more?: false, last_read_at: watermark}} =
               Chat.list_messages_page(alice_scope, random.id)

      assert %DateTime{} = watermark
      assert length(msgs) == 4
      assert DateTime.compare(old_msg.inserted_at, watermark) in [:lt, :eq]

      for unread_msg <- [u1, u2, u3] do
        assert DateTime.compare(unread_msg.inserted_at, watermark) == :gt
      end

      # Calling mark_room_read clears unread_count to 0
      :ok = Chat.mark_room_read(alice_scope, random.id)
      assert find_sidebar_entry(alice_scope, random.id).unread_count == 0
    end

    test "FA-03.2: Dead HTTP GET never marks room read; connected LiveView mount renders \"New messages\" divider and marks read",
         %{conn: conn} do
      [_general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, _seen} = Chat.send_message(bob_scope, random.id, "Prior read message", :web)
      monotonic_tick()
      :ok = Chat.mark_room_read(alice_scope, random.id)
      monotonic_tick()

      {:ok, _u1} = Chat.send_message(bob_scope, random.id, "Unread message alpha", :web)
      monotonic_tick()
      {:ok, _u2} = Chat.send_message(bob_scope, random.id, "Unread message beta", :web)

      # Step 1: Dead HTTP GET alone must NOT clear unread_count
      dead_resp = conn |> log_in_user(alice) |> get("/rooms/#{random.id}")
      dead_html = html_response(dead_resp, 200)
      assert dead_html =~ "random"
      assert dead_html =~ " · Freechat"
      assert find_sidebar_entry(alice_scope, random.id).unread_count == 2

      # Step 2: Connected LiveView mount renders "New messages" divider, attaches TabVisibility, and marks read
      {:ok, _lv, connected_html} =
        build_conn() |> log_in_user(alice) |> live("/rooms/#{random.id}")

      assert connected_html =~ "New messages"
      assert connected_html =~ "Prior read message"
      assert connected_html =~ "Unread message alpha"
      assert connected_html =~ ~s(phx-hook="TabVisibility")

      assert wait_until(fn ->
               find_sidebar_entry(alice_scope, random.id).unread_count == 0
             end)
    end

    test "FA-03.3: Web LiveView updates page_title with \"(N) #room\" and numeric sidebar unread badges in real time",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      :ok = Chat.mark_room_read(alice_scope, general.id)
      :ok = Chat.mark_room_read(alice_scope, random.id)
      monotonic_tick()

      {:ok, alice_lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      # Bob sends 2 messages in inactive room #random
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Random ping 1", :web)
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Random ping 2", :web)

      assert wait_until(fn ->
               page_title(alice_lv) =~ "(2) #general"
             end)

      sidebar_html =
        alice_lv
        |> render()
        |> Floki.parse_document!()
        |> Floki.find("#sidebar-room-#{random.id}")
        |> Floki.text()

      assert sidebar_html =~ "2"

      # Bob also sends 1 DM -> total unread across rooms becomes 3
      dm = create_dm!(bob_scope, alice.username)
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, dm.id, "Direct ping", :web)

      assert wait_until(fn ->
               page_title(alice_lv) =~ "(3) #general"
             end)

      # Switching into #random clears its 2 unread messages (leaving 1 in DM) and shows "New messages"
      alice_lv |> element("#sidebar-room-#{random.id} a") |> render_click()

      assert wait_until(fn ->
               page_title(alice_lv) =~ "(1) #random"
             end)

      assert render(alice_lv) =~ "New messages"
      assert render(alice_lv) =~ "Random ping 1"
    end

    test "FA-03.4: Web \"New messages\" divider remains intact while live stream appends arrive",
         %{conn: conn} do
      [_general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, _seen} = Chat.send_message(bob_scope, random.id, "Old baseline", :web)
      monotonic_tick()
      :ok = Chat.mark_room_read(alice_scope, random.id)
      monotonic_tick()
      {:ok, _u1} = Chat.send_message(bob_scope, random.id, "Unread before open", :web)

      {:ok, alice_lv, html} = conn |> log_in_user(alice) |> live("/rooms/#{random.id}")
      assert html =~ "Old baseline"
      assert html =~ "New messages"
      assert html =~ "Unread before open"

      # Live message arrives after opening the room
      monotonic_tick()
      {:ok, _live} = Chat.send_message(bob_scope, random.id, "Live appended message", :web)

      rendered =
        wait_until(fn ->
          h = render(alice_lv)
          if h =~ "Live appended message", do: h
        end)

      assert rendered =~ "Old baseline"
      assert rendered =~ "New messages"
      assert rendered =~ "Unread before open"
      assert rendered =~ "Live appended message"

      timeline_html =
        case rendered |> Floki.parse_document!() |> Floki.find("#messages-timeline") do
          [node | _] -> Floki.raw_html(node)
          [] -> rendered
        end

      [{old_pos, _} | _] = :binary.matches(timeline_html, "Old baseline")
      [{divider_pos, _} | _] = :binary.matches(timeline_html, "New messages")
      [{unread_pos, _} | _] = :binary.matches(timeline_html, "Unread before open")
      [{live_pos, _} | _] = :binary.matches(timeline_html, "Live appended message")

      assert old_pos < divider_pos
      assert divider_pos < unread_pos
      assert unread_pos < live_pos
    end

    test "FA-03.5: SSH TUI shows numeric unread sidebar badges and \"New messages\" divider when switching to unread room" do
      [_general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, _seen} = Chat.send_message(bob_scope, random.id, "Read earlier in random", :web)
      monotonic_tick()
      :ok = Chat.mark_room_read(alice_scope, random.id)
      monotonic_tick()
      {:ok, _u1} = Chat.send_message(bob_scope, random.id, "Unread SSH msg one", :web)
      monotonic_tick()
      {:ok, _u2} = Chat.send_message(bob_scope, random.id, "Unread SSH msg two", :web)

      alice_tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)

      # Rooms sidebar renders #random with numeric unread count 2 (isolated to Rooms pane column)
      initial_screen = TuiSshHelpers.screen_text(alice_tui)

      random_sidebar_cell =
        initial_screen
        |> String.split("\n")
        |> Enum.find_value(fn line ->
          line
          |> String.split(["│", "┃", "║"])
          |> Enum.find(&String.contains?(&1, "random"))
        end)

      assert random_sidebar_cell != nil

      assert random_sidebar_cell =~ "2",
             "Expected numeric unread badge 2 in #random Rooms sidebar column, got: #{inspect(random_sidebar_cell)}"

      # Switching into #random renders "New messages" divider and clears unread count
      TuiSshHelpers.submit_line(alice_tui, "/join #random")
      TuiSshHelpers.sync_tui(alice_tui)

      switched_screen = TuiSshHelpers.screen_text(alice_tui)
      assert switched_screen =~ "New messages"
      assert switched_screen =~ "Read earlier in random"
      assert switched_screen =~ "Unread SSH msg one"
      assert find_sidebar_entry(alice_scope, random.id).unread_count == 0
    end

    test "FA-03.6: Dead HTTP GET of ChatLive root renders <title> with \" · Freechat\" data-suffix",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))

      resp = conn |> log_in_user(alice) |> get("/rooms/#{general.id}")
      html = html_response(resp, 200)
      doc = Floki.parse_document!(html)

      assert html =~ ~s(data-suffix=" · Freechat")

      title_text =
        doc
        |> Floki.find("title")
        |> Floki.text()
        |> String.replace(~r/\s+/, " ")
        |> String.trim()

      assert title_text == "#general · Freechat"
    end
  end

  # ===========================================================================
  # FA-04: Notifications, Browser Notify, SSH Bell & OSC 0 Window Titles
  # ===========================================================================

  describe "FA-04: Notifications, Browser Notify, SSH Bell & OSC 0" do
    test "FA-04.1: Chat.send_message/5 broadcasts {:user_notification, payload} on @mention, reply, and DM" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(alice.id))
      flush_mailbox()

      general_id = general.id
      bob_username = bob.username

      # 1. @mention notification
      {:ok, mention_msg} =
        Chat.send_message(bob_scope, general.id, "Hey @#{alice.username} take a look", :web)

      mention_id = mention_msg.id

      assert_receive {:user_notification,
                      %{
                        room_id: ^general_id,
                        message_id: ^mention_id,
                        sender_username: ^bob_username,
                        reason: :mention
                      }},
                     1_000

      # 2. Reply notification
      {:ok, parent} = Chat.send_message(alice_scope, general.id, "Alice parent thread", :web)
      flush_mailbox()

      {:ok, reply_msg} =
        Chat.send_message(bob_scope, general.id, "Direct reply without mention", :web,
          reply_to_id: parent.id
        )

      reply_id = reply_msg.id

      assert_receive {:user_notification,
                      %{
                        room_id: ^general_id,
                        message_id: ^reply_id,
                        sender_username: ^bob_username,
                        reason: :reply
                      }},
                     1_000

      # 3. DM notification
      dm = create_dm!(bob_scope, alice.username)
      flush_mailbox()
      {:ok, dm_msg} = Chat.send_message(bob_scope, dm.id, "Private DM ping", :web)
      dm_id = dm.id
      dm_msg_id = dm_msg.id

      assert_receive {:user_notification,
                      %{
                        room_id: ^dm_id,
                        room_kind: :dm,
                        message_id: ^dm_msg_id,
                        sender_username: ^bob_username,
                        reason: :dm
                      }},
                     1_000
    end

    test "FA-04.2: Web ChatLive exposes opt-in notification bell toggle and pushes \"browser_notify\" on inactive @mention, reply, and DM",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_parent_in_random} =
        Chat.send_message(alice_scope, random.id, "Alice note in random", :web)

      {:ok, alice_lv, html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      # Verify an opt-in browser notification toggle control is rendered in the UI
      doc = Floki.parse_document!(html)

      has_notify_toggle? =
        doc
        |> Floki.find("button, [phx-hook]")
        |> Enum.any?(fn node ->
          raw = Floki.raw_html(node)
          Regex.match?(~r/(notif|bell|browser_notify)/i, raw)
        end)

      assert has_notify_toggle?,
             "Expected ChatLive to render a browser notification opt-in bell toggle control"

      # 1. @mention in inactive #random pushes "browser_notify"
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Ping @#{alice.username}", :web)
      assert_push_event(alice_lv, "browser_notify", mention_payload, 1_000)
      assert WebHelpers.payload_get(mention_payload, :room_id) == random.id

      payload_strings =
        mention_payload
        |> Map.values()
        |> Enum.filter(&is_binary/1)

      assert Enum.any?(
               payload_strings,
               &(String.contains?(&1, bob.username) or String.contains?(&1, bob.display_name))
             ),
             "Expected browser_notify payload to reference sender #{inspect(bob.username)}/#{inspect(bob.display_name)}, got: #{inspect(mention_payload)}"

      # 2. Reply to Alice in inactive #random pushes "browser_notify"
      {:ok, _} =
        Chat.send_message(bob_scope, random.id, "Replying to your random note", :web,
          reply_to_id: alice_parent_in_random.id
        )

      assert_push_event(alice_lv, "browser_notify", reply_payload, 1_000)
      assert WebHelpers.payload_get(reply_payload, :room_id) == random.id

      # 3. DM from Bob while Alice is in #general pushes "browser_notify"
      dm = create_dm!(bob_scope, alice.username)
      {:ok, _} = Chat.send_message(bob_scope, dm.id, "Urgent DM", :web)
      assert_push_event(alice_lv, "browser_notify", dm_payload, 1_000)
      assert WebHelpers.payload_get(dm_payload, :room_id) == dm.id
    end

    test "FA-04.3: SSH TUI /bell [all|off|mentions|on] persists ssh_bell_mode to DB and reflects state in UI" do
      ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))

      assert Map.get(Accounts.get_user!(alice.id), :ssh_bell_mode) == :mentions

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)

      TuiSshHelpers.submit_line(tui, "/bell all")
      TuiSshHelpers.sync_tui(tui)
      assert Map.get(Accounts.get_user!(alice.id), :ssh_bell_mode) == :all
      assert TuiSshHelpers.screen_text(tui) =~ ~r/bell/i

      TuiSshHelpers.submit_line(tui, "/bell off")
      TuiSshHelpers.sync_tui(tui)
      assert Map.get(Accounts.get_user!(alice.id), :ssh_bell_mode) == :off

      TuiSshHelpers.submit_line(tui, "/bell mentions")
      TuiSshHelpers.sync_tui(tui)
      assert Map.get(Accounts.get_user!(alice.id), :ssh_bell_mode) == :mentions
    end

    test "FA-04.4: SSH TUI triggers bell_fn per ssh_bell_mode and emits osc_title_fn updates on unread changes" do
      [_general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      :ok = Chat.mark_room_read(alice_scope, random.id)
      monotonic_tick()

      test_pid = self()

      tui =
        TuiSshHelpers.start_headless_tui(
          user: alice,
          width: 110,
          height: 30,
          bell_fn: fn ->
            send(test_pid, :tui_bell)
            :ok
          end,
          osc_title_fn: fn title ->
            send(test_pid, {:tui_osc_title, title})
            :ok
          end
        )

      flush_mailbox()

      # Default :mentions mode -> plain message in #random updates OSC title but does NOT ring bell
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Regular chatter", :web)
      TuiSshHelpers.sync_tui(tui)

      assert_receive {:tui_osc_title, title1}, 1_000
      assert title1 =~ "(1)"
      assert title1 =~ "#general"
      refute_receive :tui_bell, 150

      # @mention in #random DOES ring bell in :mentions mode and updates OSC title
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Hey @#{alice.username} alert", :web)
      TuiSshHelpers.sync_tui(tui)

      assert_receive :tui_bell, 1_000
      assert_receive {:tui_osc_title, title2}, 1_000
      assert title2 =~ "(2)"

      # Switch to :all mode on a fresh TUI (avoids bell rate-limit window from prior ring)
      TuiSshHelpers.stop_tui(tui)
      {:ok, updated_alice} = Accounts.update_ssh_bell_mode(alice_scope, :all)

      tui_all =
        TuiSshHelpers.start_headless_tui(
          user: updated_alice,
          width: 110,
          height: 30,
          bell_fn: fn ->
            send(test_pid, :tui_bell_all)
            :ok
          end
        )

      flush_mailbox()
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Plain message rings in all mode", :web)
      TuiSshHelpers.sync_tui(tui_all)

      assert_receive :tui_bell_all, 1_000
    end

    test "FA-04.5: Live OTP SSH session emits real OSC 0 title (\\e]0;...\\a) and standalone bell (\\a) over the wire" do
      [_general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      daemon = TuiSshHelpers.start_ephemeral_ssh_daemon()
      {_key, client_dir} = TuiSshHelpers.register_ephemeral_ssh_key!(alice_scope, daemon.tmp_dir)

      ssh =
        TuiSshHelpers.connect_ssh_session(daemon.port, alice.username,
          client_dir: client_dir,
          width: 100,
          height: 30
        )

      {:ok, _initial} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes -> TuiSshHelpers.strip_ansi(bytes) =~ "Freechat" end,
          3_000
        )

      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 150, 500)

      # Bob mentions Alice in #random -> triggers BOTH OSC 0 title update AND standalone \a bell
      monotonic_tick()

      {:ok, _} =
        Chat.send_message(bob_scope, random.id, "Hey @#{alice.username} live wire bell", :web)

      {:ok, wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes ->
            titles = TuiSshHelpers.extract_osc0_titles(bytes)

            Enum.any?(titles, &(&1 =~ "(1)" and &1 =~ "#general")) and
              TuiSshHelpers.count_standalone_bells(bytes) >= 1
          end,
          3_000
        )

      titles = TuiSshHelpers.extract_osc0_titles(wire)
      assert Enum.any?(titles, &(&1 =~ "(1)" and &1 =~ "#general"))
      assert TuiSshHelpers.count_standalone_bells(wire) >= 1
    end

    test "FA-04.6: Live OTP SSH session with /bell off still updates OSC 0 title without emitting standalone bells" do
      [_general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      daemon = TuiSshHelpers.start_ephemeral_ssh_daemon()
      {_key, client_dir} = TuiSshHelpers.register_ephemeral_ssh_key!(alice_scope, daemon.tmp_dir)

      ssh =
        TuiSshHelpers.connect_ssh_session(daemon.port, alice.username,
          client_dir: client_dir,
          width: 100,
          height: 30
        )

      {:ok, _initial} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes -> TuiSshHelpers.strip_ansi(bytes) =~ "Freechat" end,
          3_000
        )

      :ok = TuiSshHelpers.send_ssh_input(ssh, "/bell off\r")

      wait_until(fn ->
        Map.get(Accounts.get_user!(alice.id), :ssh_bell_mode) == :off
      end)

      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 200, 600)

      monotonic_tick()

      {:ok, _} =
        Chat.send_message(bob_scope, random.id, "Hey @#{alice.username} silent test", :web)

      {:ok, wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes ->
            bytes
            |> TuiSshHelpers.extract_osc0_titles()
            |> Enum.any?(&(&1 =~ "(1)"))
          end,
          3_000
        )

      extra = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 150, 300)
      full_wire = wire <> extra

      assert Enum.any?(TuiSshHelpers.extract_osc0_titles(full_wire), &(&1 =~ "(1)"))
      assert TuiSshHelpers.count_standalone_bells(full_wire) == 0
    end
  end
end
