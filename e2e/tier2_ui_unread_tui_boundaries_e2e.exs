Code.require_file("support/e2e_case.exs", __DIR__)

defmodule Freechat.E2E.Tier2UiUnreadTuiBoundariesTest do
  @moduledoc """
  Tier 2 (Boundary, Corner Case & Security) opaque-box E2E tests for:
  - FA-03: Unread count, dead-render, multi-room title & room-leave boundaries (5 tests)
  - FA-04: Notification, browser_notify & SSH bell suppression/throttling boundaries (5 tests)
  - FA-05: Profile validation, sanitization & settings regression boundaries (5 tests)
  - FA-06: Mobile touch-safety, Android `scoopahdoopah` 24-char username & delete-confirmation boundaries (6 tests)
  - FA-07: Composer `<textarea>`, narrow `< 80` TUI, popup graphics guard & bounded image cache boundaries (5 tests)
  """

  use Freechat.E2ECase, async: false

  alias Freechat.Accounts
  alias Freechat.Chat

  # ===========================================================================
  # FA-03: Unread Count & Watermark Boundaries (5 tests)
  # ===========================================================================

  describe "FA-03: Unread Count & Watermark Boundaries" do
    test "T2-FA03.1: Repeated dead HTTP GET /rooms/:id requests never clear unread_count until connected live/2 mounts",
         %{conn: conn} do
      [_general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, _} = Chat.send_message(bob_scope, random.id, "Old baseline", :web)
      monotonic_tick()
      :ok = Chat.mark_room_read(alice_scope, random.id)
      monotonic_tick()

      for i <- 1..3 do
        {:ok, _} = Chat.send_message(bob_scope, random.id, "Unread ping #{i}", :web)
        monotonic_tick()
      end

      assert find_sidebar_entry(alice_scope, random.id).unread_count == 3

      # Three repeated dead HTTP GET requests must never mark the room read
      for _ <- 1..3 do
        resp = build_conn() |> log_in_user(alice) |> get("/rooms/#{random.id}")
        assert resp.status == 200
        assert find_sidebar_entry(alice_scope, random.id).unread_count == 3
      end

      # Connected LiveView mount renders "New messages" divider and clears unread_count to 0
      {:ok, _lv, connected_html} =
        conn |> log_in_user(alice) |> live("/rooms/#{random.id}")

      assert connected_html =~ "New messages"
      assert connected_html =~ "Unread ping 1"

      assert wait_until(fn ->
               find_sidebar_entry(alice_scope, random.id).unread_count == 0
             end)
    end

    test "T2-FA03.2: Already-read room with 0 unread messages does not render a spurious \"New messages\" divider in Web or SSH TUI",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, _} = Chat.send_message(bob_scope, general.id, "Already caught up message", :web)
      monotonic_tick()
      :ok = Chat.mark_room_read(alice_scope, general.id)

      assert find_sidebar_entry(alice_scope, general.id).unread_count == 0

      # Web ChatLive
      {:ok, _lv, html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      assert html =~ "Already caught up message"
      refute html =~ "New messages"

      # SSH TUI
      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)
      screen = TuiSshHelpers.screen_text(tui)
      assert screen =~ "Already caught up message"
      refute screen =~ "New messages"
    end

    test "T2-FA03.3: Sending own messages never increments sender's unread_count or <title> unread prefix",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      :ok = Chat.mark_room_read(alice_scope, general.id)
      :ok = Chat.mark_room_read(alice_scope, random.id)
      monotonic_tick()

      {:ok, alice_lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      # Send message in active room via Web composer
      alice_lv
      |> form("#message-form", message: %{body: "Alice active room note"})
      |> render_submit()

      # Send own message in background room #random
      monotonic_tick()
      {:ok, _} = Chat.send_message(alice_scope, random.id, "Alice background note", :web)

      # Give LiveView a render cycle to process PubSub activity
      _ = render(alice_lv)
      assert find_sidebar_entry(alice_scope, general.id).unread_count == 0
      assert find_sidebar_entry(alice_scope, random.id).unread_count == 0

      title = page_title(alice_lv)
      assert title =~ "#general"
      refute Regex.match?(~r/\(\d+\)/, title)
    end

    test "T2-FA03.4: Unread counts across multiple background rooms sum accurately in Web <title> and decrement cleanly on catch-up",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      ops_room =
        create_channel!(bob_scope, "ops-#{System.unique_integer([:positive])}", kind: :private)

      {:ok, _room, _alice} = Chat.invite_to_room(bob_scope, ops_room.id, alice.username)

      :ok = Chat.mark_room_read(alice_scope, general.id)
      :ok = Chat.mark_room_read(alice_scope, random.id)
      :ok = Chat.mark_room_read(alice_scope, ops_room.id)
      monotonic_tick()

      {:ok, alice_lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      # 3 unread in #random + 2 unread in private #ops => total 5
      for i <- 1..3 do
        {:ok, _} = Chat.send_message(bob_scope, random.id, "Random #{i}", :web)
        monotonic_tick()
      end

      for i <- 1..2 do
        {:ok, _} = Chat.send_message(bob_scope, ops_room.id, "Ops #{i}", :web)
        monotonic_tick()
      end

      assert wait_until(fn ->
               page_title(alice_lv) =~ "(5) #general"
             end)

      # Catch up #random (clears 3, leaving 2 in #ops)
      alice_lv |> element("#sidebar-room-#{random.id} a") |> render_click()

      assert wait_until(fn ->
               page_title(alice_lv) =~ "(2) #random"
             end)

      # Catch up #ops (clears remaining 2 -> unread prefix removed completely)
      alice_lv |> element("#sidebar-room-#{ops_room.id} a") |> render_click()

      assert wait_until(fn ->
               title = page_title(alice_lv)
               title =~ "##{ops_room.name}" and not Regex.match?(~r/\(\d+\)/, title)
             end)
    end

    test "T2-FA03.5: Leaving a room with unread messages updates sidebar and decrements total Web <title> unread count",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      temp_room =
        create_channel!(bob_scope, "temp-#{System.unique_integer([:positive])}", kind: :public)

      {:ok, _} = Chat.join_public_room(alice_scope, temp_room.id)

      :ok = Chat.mark_room_read(alice_scope, general.id)
      :ok = Chat.mark_room_read(alice_scope, random.id)
      :ok = Chat.mark_room_read(alice_scope, temp_room.id)
      monotonic_tick()

      {:ok, alice_lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      {:ok, _} = Chat.send_message(bob_scope, temp_room.id, "Temp msg 1", :web)
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, temp_room.id, "Temp msg 2", :web)
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Random msg 1", :web)

      assert wait_until(fn ->
               page_title(alice_lv) =~ "(3) #general"
             end)

      assert has_element?(alice_lv, "#sidebar-room-#{temp_room.id}")

      # Alice leaves temp_room -> disappears from sidebar and total unread drops from 3 to 1
      :ok = Chat.leave_room(alice_scope, temp_room.id)

      assert wait_until(fn ->
               not has_element?(alice_lv, "#sidebar-room-#{temp_room.id}") and
                 page_title(alice_lv) =~ "(1) #general"
             end)
    end
  end

  # ===========================================================================
  # FA-04: Notification & Bell Boundaries (5 tests)
  # ===========================================================================

  describe "FA-04: Notification & Bell Boundaries" do
    test "T2-FA04.1: Self-message, self-@mention, and self-reply never emit {:user_notification, ...}, browser_notify, or SSH bell_fn",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {:ok, alice_all} = Accounts.update_ssh_bell_mode(alice_scope, :all)

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(alice.id))

      {:ok, alice_lv, _} = conn |> log_in_user(alice_all) |> live("/rooms/#{general.id}")
      test_pid = self()

      alice_tui =
        TuiSshHelpers.start_headless_tui(
          user: alice_all,
          width: 110,
          height: 30,
          bell_fn: fn ->
            send(test_pid, :self_bell)
            :ok
          end
        )

      flush_mailbox()

      {:ok, self_parent} =
        Chat.send_message(alice_scope, random.id, "Self note in background", :web)

      monotonic_tick()

      {:ok, _} =
        Chat.send_message(alice_scope, random.id, "Reminder to @#{alice.username}", :web)

      monotonic_tick()

      {:ok, _} =
        Chat.send_message(alice_scope, random.id, "Replying to myself", :web,
          reply_to_id: self_parent.id
        )

      TuiSshHelpers.sync_tui(alice_tui)
      _ = render(alice_lv)

      refute_receive {:user_notification, _}, 200
      refute_push_event(alice_lv, "browser_notify", %{}, 200)
      refute_receive :self_bell, 200
    end

    test "T2-FA04.2: Ordinary channel message never notifies/rings in :mentions mode, while :all mode rings SSH bell_fn",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(alice.id))
      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      test_pid = self()

      tui =
        TuiSshHelpers.start_headless_tui(
          user: alice,
          width: 110,
          height: 30,
          bell_fn: fn ->
            send(test_pid, :ordinary_bell)
            :ok
          end
        )

      flush_mailbox()

      # Ordinary channel message (no @mention, no reply, not DM)
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Just regular chatter here", :web)
      TuiSshHelpers.sync_tui(tui)
      _ = render(alice_lv)

      refute_receive {:user_notification, _}, 200
      refute_push_event(alice_lv, "browser_notify", %{}, 200)
      refute_receive :ordinary_bell, 200

      # Switch SSH TUI to :all mode -> ordinary message DOES ring bell_fn
      TuiSshHelpers.submit_line(tui, "/bell all")
      TuiSshHelpers.sync_tui(tui)
      assert Map.get(Accounts.get_user!(alice.id), :ssh_bell_mode) == :all

      flush_mailbox()
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Chatter after bell all", :web)
      TuiSshHelpers.sync_tui(tui)

      assert_receive :ordinary_bell, 1_000
    end

    test "T2-FA04.3: ssh_bell_mode: :off suppresses DM, @mention, and reply bells in both headless TUI and live OTP :ssh wire" do
      [_general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_off} = Accounts.update_ssh_bell_mode(alice_scope, :off)

      {:ok, alice_parent} =
        Chat.send_message(alice_scope, random.id, "Alice thread in random", :web)

      dm = create_dm!(bob_scope, alice.username)

      # 1. Headless TUI with :off suppresses all bell_fn triggers
      test_pid = self()

      headless_tui =
        TuiSshHelpers.start_headless_tui(
          user: alice_off,
          width: 110,
          height: 30,
          bell_fn: fn ->
            send(test_pid, :unexpected_off_bell)
            :ok
          end
        )

      # 2. Live OTP :ssh session with :off suppresses standalone \a even while emitting OSC 0 titles
      daemon = TuiSshHelpers.start_ephemeral_ssh_daemon()
      {_key, client_dir} = TuiSshHelpers.register_ephemeral_ssh_key!(alice_scope, daemon.tmp_dir)

      ssh =
        TuiSshHelpers.connect_ssh_session(daemon.port, alice.username,
          client_dir: client_dir,
          width: 100,
          height: 30
        )

      {:ok, _init} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes -> TuiSshHelpers.strip_ansi(bytes) =~ "Freechat" end,
          3_000
        )

      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 150, 500)
      flush_mailbox()

      # Trigger all 3 notification types: @mention, reply, and DM
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Mention @#{alice.username}", :web)
      monotonic_tick()

      {:ok, _} =
        Chat.send_message(bob_scope, random.id, "Reply to Alice", :web,
          reply_to_id: alice_parent.id
        )

      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, dm.id, "Urgent DM while muted", :web)

      TuiSshHelpers.sync_tui(headless_tui)
      refute_receive :unexpected_off_bell, 250

      {:ok, wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes ->
            bytes
            |> TuiSshHelpers.extract_osc0_titles()
            |> Enum.any?(&(&1 =~ "(3)"))
          end,
          3_000
        )

      extra = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 150, 300)
      full_wire = wire <> extra

      assert Enum.any?(TuiSshHelpers.extract_osc0_titles(full_wire), &(&1 =~ "(3)"))
      assert TuiSshHelpers.count_standalone_bells(full_wire) == 0
    end

    test "T2-FA04.4: SSH bell throttles rapid bursts (10 back-to-back messages in :all mode rings >= 1 and < 10 times)" do
      [_general, random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_all} = Accounts.update_ssh_bell_mode(alice_scope, :all)
      {:ok, counter} = Agent.start_link(fn -> 0 end)
      on_exit(fn -> if Process.alive?(counter), do: Agent.stop(counter) end)

      tui =
        TuiSshHelpers.start_headless_tui(
          user: alice_all,
          width: 110,
          height: 30,
          bell_fn: fn ->
            if Process.alive?(counter), do: Agent.update(counter, &(&1 + 1))
            :ok
          end
        )

      for i <- 1..10 do
        {:ok, _} = Chat.send_message(bob_scope, random.id, "Burst message #{i}", :web)
      end

      TuiSshHelpers.sync_tui(tui)
      assert Process.alive?(tui.pid)

      wait_until(fn -> Agent.get(counter, & &1) >= 1 end, 1_500)
      Process.sleep(100)

      total_rings = Agent.get(counter, & &1)

      assert total_rings >= 1 and total_rings < 10,
             "Expected SSH bell throttling under 10-message burst (1 <= rings < 10), got #{total_rings}"
    end

    test "T2-FA04.5: Invalid /bell invalid_mode in SSH TUI leaves DB unchanged and shows notice without crashing" do
      ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))

      assert Map.get(Accounts.get_user!(alice.id), :ssh_bell_mode) == :mentions

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)
      before_screen = TuiSshHelpers.screen_text(tui)

      TuiSshHelpers.submit_line(tui, "/bell invalid_mode")
      TuiSshHelpers.sync_tui(tui)

      assert Process.alive?(tui.pid)
      assert Map.get(Accounts.get_user!(alice.id), :ssh_bell_mode) == :mentions
      after_screen = TuiSshHelpers.screen_text(tui)
      assert after_screen != before_screen
      refute after_screen =~ "Unknown or incomplete command"
      assert after_screen =~ ~r/(bell|usage|mentions|all|off)/i
    end
  end

  # ===========================================================================
  # FA-05: Profile Validation & Settings Boundaries (5 tests)
  # ===========================================================================

  describe "FA-05: Profile Validation & Settings Boundaries" do
    test "T2-FA05.1: Accounts.update_user_profile/2 rejects status > 80 chars, strips [\\r\\n\\t], and normalizes whitespace-only status to nil" do
      ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      # > 80 chars rejected
      too_long = String.duplicate("s", 81)
      assert {:error, cs} = Accounts.update_user_profile(alice_scope, %{status: too_long})
      assert errors_on(cs)[:status] != nil

      # Control chars \r, \n, \t stripped/collapsed cleanly
      assert {:ok, cleaned} =
               Accounts.update_user_profile(alice_scope, %{status: "Busy\r\n\tshipping"})

      status = Map.get(cleaned, :status)
      assert is_binary(status)
      assert status =~ "Busy"
      assert status =~ "shipping"
      refute String.contains?(status, "\r")
      refute String.contains?(status, "\n")
      refute String.contains?(status, "\t")

      # Whitespace-only status normalizes to nil
      assert {:ok, cleared} = Accounts.update_user_profile(alice_scope, %{status: "  \t\n  "})
      assert is_nil(Map.get(cleared, :status))
      assert is_nil(Map.get(Accounts.get_user!(alice.id), :status))
    end

    test "T2-FA05.2: Accounts.update_user_profile/2 rejects display_name > 40 chars, normalizes whitespace to nil, and update_ssh_bell_mode/2 rejects :loud" do
      ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      too_long_name = String.duplicate("A", 41)

      assert {:error, cs} =
               Accounts.update_user_profile(alice_scope, %{display_name: too_long_name})

      assert errors_on(cs)[:display_name] != nil

      assert {:ok, cleared} =
               Accounts.update_user_profile(alice_scope, %{display_name: "   \t\n "})

      assert is_nil(cleared.display_name)
      assert is_nil(Accounts.get_user!(alice.id).display_name)

      assert {:error, bell_cs} = Accounts.update_ssh_bell_mode(alice_scope, :loud)
      assert errors_on(bell_cs)[:ssh_bell_mode] != nil
      assert Map.get(Accounts.get_user!(alice.id), :ssh_bell_mode) == :mentions
    end

    test "T2-FA05.3: UserSettingsLive #profile_form rejects overlong display_name (45 chars) and status (90 chars) without persisting",
         %{conn: conn} do
      ensure_default_rooms!()

      {alice, _alice_scope} =
        create_user_with_scope!(unique_username("alice"), %{display_name: "Original Alice"})

      {:ok, lv, html} = conn |> log_in_user(alice) |> live("/settings")
      prefix = WebHelpers.detect_profile_form_prefix(html)

      bad_name = String.duplicate("N", 45)
      bad_status = String.duplicate("S", 90)

      rendered =
        lv
        |> form("#profile_form", %{
          prefix => %{
            "display_name" => bad_name,
            "status" => bad_status
          }
        })
        |> render_submit()

      profile_form_text =
        rendered
        |> Floki.parse_document!()
        |> Floki.find("#profile_form")
        |> Floki.text(sep: " ")

      assert Regex.match?(
               ~r/(should be at most|at most\s+(?:40|80)|too long|exceeds?\s+(?:the\s+)?maximum)/i,
               profile_form_text
             ),
             "Expected length validation error inside #profile_form, got: #{inspect(profile_form_text)}"

      reloaded = Accounts.get_user!(alice.id)
      assert reloaded.display_name == "Original Alice"
      assert is_nil(Map.get(reloaded, :status))
    end

    test "T2-FA05.4: SSH TUI /nick (> 40 chars) and /status (> 80 chars) reject invalid inputs cleanly, while /nick clear & /status clear reset to nil" do
      ensure_default_rooms!()

      {_alice, alice_scope} =
        create_user_with_scope!(unique_username("alice"), %{display_name: "Keep Nick"})

      {:ok, alice} = Accounts.update_user_profile(alice_scope, %{status: "Keep Status"})

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)

      TuiSshHelpers.submit_line(tui, "/nick " <> String.duplicate("X", 45))
      TuiSshHelpers.sync_tui(tui)
      assert Process.alive?(tui.pid)
      refute TuiSshHelpers.screen_text(tui) =~ "Unknown or incomplete command"
      assert Accounts.get_user!(alice.id).display_name == "Keep Nick"

      TuiSshHelpers.submit_line(tui, "/status " <> String.duplicate("Y", 85))
      TuiSshHelpers.sync_tui(tui)
      assert Process.alive?(tui.pid)
      refute TuiSshHelpers.screen_text(tui) =~ "Unknown or incomplete command"
      assert Map.get(Accounts.get_user!(alice.id), :status) == "Keep Status"

      TuiSshHelpers.submit_line(tui, "/nick clear")
      TuiSshHelpers.submit_line(tui, "/status clear")
      TuiSshHelpers.sync_tui(tui)

      reloaded = Accounts.get_user!(alice.id)
      assert is_nil(reloaded.display_name)
      assert is_nil(Map.get(reloaded, :status))
    end

    test "T2-FA05.5: UserSettingsLive SSH key, SSH password toggle, and password forms remain fully functional after profile updates",
         %{conn: conn} do
      ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, lv, html} = conn |> log_in_user(alice) |> live("/settings")
      prefix = WebHelpers.detect_profile_form_prefix(html)

      # 1. Update profile first
      lv
      |> form("#profile_form", %{
        prefix => %{
          "display_name" => "Alice Updated",
          "status" => "Testing settings",
          "ssh_bell_mode" => "off"
        }
      })
      |> render_submit()

      assert Accounts.get_user!(alice.id).display_name == "Alice Updated"

      # 2. Add SSH key via #ssh_key_form
      tmp_dir =
        Path.join(System.tmp_dir!(), "freechat_e2e_key_#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      {openssh_pub, _} = TuiSshHelpers.generate_ed25519_keypair(tmp_dir)

      lv
      |> form("#ssh_key_form", ssh_key: %{title: "Laptop Key", public_key: openssh_pub})
      |> render_submit()

      assert [%{title: "Laptop Key"}] = Accounts.list_user_ssh_keys(alice_scope)

      # 3. Toggle SSH password auth off via #toggle-ssh-password-btn
      lv |> element("#toggle-ssh-password-btn") |> render_click()
      refute Accounts.get_user!(alice.id).ssh_password_enabled

      # 4. Change password via #password_form
      lv
      |> form("#password_form",
        current_password: default_password(),
        user: %{password: "updatedpassword999"}
      )
      |> render_submit()

      assert Accounts.get_user_by_username_and_password(alice.username, "updatedpassword999") !=
               nil
    end
  end

  # ===========================================================================
  # FA-06: Mobile Touch & Android scoopahdoopah Regression Boundaries (6 tests)
  # ===========================================================================

  describe "FA-06: Mobile Touch & Android Boundaries" do
    test "T2-FA06.1: 24-char scoopahdoopah_android_24 and scoopahdoopah render zero invisible clickable actions or wrapped rows",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()

      long_username = "scoopahdoopah_android_24"
      assert String.length(long_username) == 24

      {android_user, android_scope} =
        create_user_with_scope!(long_username, %{display_name: "Scoopah Doopah Android"})

      {short_user, short_scope} =
        create_user_with_scope!("scoopahdoopah", %{display_name: "Scoopah Doopah"})

      {:ok, own_msg} =
        Chat.send_message(android_scope, general.id, "Long 24-char username own message", :web)

      monotonic_tick()

      {:ok, peer_msg} =
        Chat.send_message(short_scope, general.id, "Exact scoopahdoopah peer message", :web)

      # Inspect from 24-char username user's perspective (own + peer)
      {:ok, lv1, html1} = conn |> log_in_user(android_user) |> live("/rooms/#{general.id}")
      WebHelpers.assert_no_wrapped_invisible_action_row!(html1, own_msg.id)
      WebHelpers.assert_no_wrapped_invisible_action_row!(html1, peer_msg.id)

      opened1 = WebHelpers.ensure_message_actions_open(lv1, own_msg.id)
      WebHelpers.assert_no_clickable_invisible_actions!(opened1, own_msg.id)

      # Inspect from exact scoopahdoopah's perspective (own + peer)
      {:ok, lv2, html2} = build_conn() |> log_in_user(short_user) |> live("/rooms/#{general.id}")
      WebHelpers.assert_no_wrapped_invisible_action_row!(html2, peer_msg.id)
      WebHelpers.assert_no_wrapped_invisible_action_row!(html2, own_msg.id)

      opened2 = WebHelpers.ensure_message_actions_open(lv2, peer_msg.id)
      WebHelpers.assert_no_clickable_invisible_actions!(opened2, peer_msg.id)
    end

    test "T2-FA06.2: Triggering #delete-msg-* and clicking Cancel preserves message, existing reactions, and child replies intact",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!("scoopahdoopah", %{display_name: "Scoopah"})
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, parent} =
        Chat.send_message(alice_scope, general.id, "Message with reactions and reply", :web)

      {:ok, _, :added} = Chat.toggle_reaction(bob_scope, parent.id, "👍")

      {:ok, child} =
        Chat.send_message(bob_scope, general.id, "Child reply stays linked", :web,
          reply_to_id: parent.id
        )

      {:ok, lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      _ = WebHelpers.trigger_delete_button(lv, parent.id)
      after_cancel = WebHelpers.cancel_delete_button(lv, parent.id)

      refute WebHelpers.has_delete_confirmation?(after_cancel, parent.id)
      assert after_cancel =~ "Message with reactions and reply"
      assert after_cancel =~ "👍"

      assert {:ok, reloaded_parent} = Chat.get_message(alice_scope, parent.id)
      assert reloaded_parent.body == "Message with reactions and reply"
      assert Enum.any?(reloaded_parent.reaction_summaries, &(&1.emoji == "👍" and &1.count == 1))

      assert {:ok, reloaded_child} = Chat.get_message(bob_scope, child.id)
      assert reloaded_child.reply_to_id == parent.id
      assert reloaded_child.reply_to_deleted == false
    end

    test "T2-FA06.3: Accidental double-tap on #delete-msg-* itself (without clicking confirm) still does not delete the message",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!("scoopahdoopah", %{display_name: "Scoopah"})

      {:ok, msg} =
        Chat.send_message(alice_scope, general.id, "Double-tap must not delete me", :web)

      {:ok, lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      opened_html = WebHelpers.ensure_message_actions_open(lv, msg.id)
      del_action = extract_optional_click_event!(opened_html, "#delete-msg-#{msg.id}")

      # First tap opens delete confirmation
      _ = WebHelpers.trigger_delete_button(lv, msg.id)
      assert {:ok, _} = Chat.get_message(alice_scope, msg.id)

      # Second tap on #delete-msg-* (or duplicate delivery of its click event) MUST NOT delete
      cond do
        has_element?(lv, "#delete-msg-#{msg.id}") ->
          lv |> element("#delete-msg-#{msg.id}") |> render_click()

        match?({:ok, _, _}, del_action) ->
          {:ok, del_event, del_params} = del_action
          _ = render_hook(lv, del_event, del_params)

        true ->
          :ok
      end

      assert Process.alive?(lv.pid)
      assert render(lv) =~ "Double-tap must not delete me"

      assert {:ok, %{body: "Double-tap must not delete me"}} =
               Chat.get_message(alice_scope, msg.id)
    end

    test "T2-FA06.4: Non-author (non-owner) sees no #edit-msg-* or #delete-msg-* for Alice's message and unauthorized delete attempt leaves it intact",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "Only Alice may edit/delete", :web)

      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      {:ok, bob_lv, bob_html} = build_conn() |> log_in_user(bob) |> live("/rooms/#{general.id}")

      WebHelpers.assert_no_clickable_invisible_actions!(bob_html, msg.id)
      _ = WebHelpers.ensure_message_actions_open(bob_lv, msg.id)

      refute has_element?(bob_lv, "#edit-msg-#{msg.id}")
      refute has_element?(bob_lv, "#delete-msg-#{msg.id}")

      # Discover delete & confirm events from Alice and attempt unauthorized replay from Bob
      alice_actions_html = WebHelpers.ensure_message_actions_open(alice_lv, msg.id)
      del_action = extract_optional_click_event!(alice_actions_html, "#delete-msg-#{msg.id}")
      alice_confirm_html = WebHelpers.trigger_delete_button(alice_lv, msg.id)
      {confirm_event, confirm_params} = extract_confirm_click_event!(alice_confirm_html, msg.id)

      if match?({:ok, _, _}, del_action) do
        {:ok, del_event, del_params} = del_action
        _ = render_hook(bob_lv, del_event, del_params)
      end

      _ = render_hook(bob_lv, confirm_event, confirm_params)

      assert Process.alive?(bob_lv.pid)
      assert {:ok, %{body: "Only Alice may edit/delete"}} = Chat.get_message(alice_scope, msg.id)
    end

    test "T2-FA06.5: Confirming delete after another client already deleted the message cleans up gracefully without crashing ChatLive",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "Race condition message", :web)

      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      confirm_html = WebHelpers.trigger_delete_button(alice_lv, msg.id)
      {confirm_event, confirm_params} = extract_confirm_click_event!(confirm_html, msg.id)

      # Another client deletes the message while Alice's confirmation UI is open
      assert {:ok, _} = Chat.delete_message(alice_scope, msg.id)

      # Confirming either via still-visible button or stale wire event must NOT crash ChatLive
      if has_element?(alice_lv, "#confirm-delete-msg-#{msg.id}") do
        alice_lv |> element("#confirm-delete-msg-#{msg.id}") |> render_click()
      else
        _ = render_hook(alice_lv, confirm_event, confirm_params)
      end

      assert Process.alive?(alice_lv.pid)
      rendered = render(alice_lv)
      refute rendered =~ "Race condition message"
      refute has_element?(alice_lv, "#confirm-delete-msg-#{msg.id}")
      refute WebHelpers.has_delete_confirmation?(rendered, msg.id)
    end

    test "T2-FA06.6: Switching rooms or opening edit mode on another message clears/isolates pending delete confirmation",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, msg1} = Chat.send_message(alice_scope, general.id, "First message stays safe", :web)
      monotonic_tick()
      {:ok, msg2} = Chat.send_message(alice_scope, general.id, "Second message for edit", :web)

      {:ok, lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      # 1. Open delete confirmation on msg1, then open edit on msg2 -> neither is deleted
      _ = WebHelpers.trigger_delete_button(lv, msg1.id)
      _ = WebHelpers.trigger_edit_button(lv, msg2.id)

      assert has_element?(lv, "#edit-message-form")
      assert {:ok, %{body: "First message stays safe"}} = Chat.get_message(alice_scope, msg1.id)
      assert {:ok, %{body: "Second message for edit"}} = Chat.get_message(alice_scope, msg2.id)

      # Submit edit on msg2, then ensure delete confirmation is open on msg1 before room switch
      lv |> form("#edit-message-form", edit: %{body: "Second message edited"}) |> render_submit()

      if not WebHelpers.has_delete_confirmation?(render(lv), msg1.id) do
        _ = WebHelpers.trigger_delete_button(lv, msg1.id)
      end

      assert WebHelpers.has_delete_confirmation?(render(lv), msg1.id)

      # 2. Switch room to #random -> clears pending confirmation; switching back shows msg1 intact
      lv |> element("#sidebar-room-#{random.id} a") |> render_click()
      refute has_element?(lv, "#confirm-delete-msg-#{msg1.id}")
      refute WebHelpers.has_delete_confirmation?(render(lv), msg1.id)

      lv |> element("#sidebar-room-#{general.id} a") |> render_click()
      refute has_element?(lv, "#confirm-delete-msg-#{msg1.id}")
      refute WebHelpers.has_delete_confirmation?(render(lv), msg1.id)
      assert render(lv) =~ "First message stays safe"
      assert {:ok, %{body: "First message stays safe"}} = Chat.get_message(alice_scope, msg1.id)
    end
  end

  # ===========================================================================
  # FA-07: Composer, Multiline & Narrow/Graphics TUI Boundaries (5 tests)
  # ===========================================================================

  describe "FA-07: Composer, Multiline & Narrow/Graphics TUI Boundaries" do
    test "T2-FA07.1: Empty and whitespace-only submissions on Web #message-form <textarea> persist zero messages without crashing",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      assert has_element?(lv, "#message-form textarea")

      for blank <- ["", "   ", "   \n  \t "] do
        lv
        |> form("#message-form", message: %{body: blank})
        |> render_submit()

        assert Process.alive?(lv.pid)
      end

      assert {:ok, %{messages: []}} = Chat.list_messages_page(alice_scope, general.id)
    end

    test "T2-FA07.2: Overlong 5,000-char body submitted via Web #message-form <textarea> is rejected gracefully without persisting or crashing",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      assert has_element?(lv, "#message-form textarea")

      oversized_body = String.duplicate("x", 5_000)

      lv
      |> form("#message-form", message: %{body: oversized_body})
      |> render_submit()

      assert Process.alive?(lv.pid)
      assert {:ok, %{messages: []}} = Chat.list_messages_page(alice_scope, general.id)
    end

    test "T2-FA07.3: Narrow < 80 SSH TUI (70x24) with multiline messages, reactions, and > 25 messages renders Scrollbar cleanly and hides Online pane" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      for i <- 1..26 do
        label = String.pad_leading(Integer.to_string(i), 2, "0")

        {:ok, msg} =
          Chat.send_message(
            bob_scope,
            general.id,
            "narrow-#{label} top\nnarrow-#{label} sub",
            :web
          )

        if i == 26 do
          {:ok, _, :added} = Chat.toggle_reaction(alice_scope, msg.id, "👍")
        end
      end

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 105, height: 30)
      assert TuiSshHelpers.screen_text(tui) =~ "Online"

      # Resize down to narrow 70x24
      narrow_tui = TuiSshHelpers.resize_tui(tui, 70, 24)
      narrow_screen = TuiSshHelpers.screen_text(narrow_tui)

      assert Process.alive?(narrow_tui.pid)
      refute narrow_screen =~ "Online ["
      assert narrow_screen =~ "narrow-26"
      assert narrow_screen =~ "👍"

      assert Enum.any?(["█", "▐", "▌", "║", "▲", "▼"], &String.contains?(narrow_screen, &1)),
             "Expected visible Scrollbar glyph in narrow 70x24 timeline with > 25 messages"

      # Scrolling up via page_up reveals earlier history cleanly in narrow viewport
      scrolled_screen =
        Enum.reduce_while(1..40, narrow_screen, fn _step, _acc ->
          TuiSshHelpers.press_key(narrow_tui, "page_up")
          TuiSshHelpers.sync_tui(narrow_tui)
          s = TuiSshHelpers.screen_text(narrow_tui)

          if s =~ "narrow-01" do
            {:halt, s}
          else
            {:cont, s}
          end
        end)

      assert scrolled_screen =~ "narrow-01"
      refute scrolled_screen =~ "Online ["
    end

    test "T2-FA07.4: SSH TUI popup-open graphics guard suppresses inline Kitty escape sequences while /help popup is open and restores on Esc" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      png1 = ImageFixtures.valid_png(16, 16)

      {:ok, _msg1} =
        Chat.send_message(alice_scope, general.id, "Kitty popup guard image", :web,
          attachments: [%{filename: "popup_guard.png", data: png1}]
        )

      tui =
        TuiSshHelpers.start_session_tui(
          user: bob,
          width: 110,
          height: 32,
          initial_image_protocol: :kitty,
          initial_font_size: {10, 20}
        )

      # First confirm inline Kitty graphics are emitted when no popup is open
      assert wait_until(
               fn ->
                 out = TuiSshHelpers.session_output(tui)
                 TuiSshHelpers.has_kitty_graphics?(out)
               end,
               3_000
             ),
             "Expected initial inline Kitty graphics escape sequence before opening help popup"

      # Clear captured output and open help popup via F1 -> real help popup renders with zero Kitty graphics
      :ok = TuiSshHelpers.clear_session_output(tui)
      TuiSshHelpers.press_key(tui, "f1")
      TuiSshHelpers.sync_tui(tui)

      help_out = TuiSshHelpers.session_output(tui)
      assert Process.alive?(tui.pid)
      stripped_help = TuiSshHelpers.strip_ansi(help_out)

      assert stripped_help =~ "Freechat SSH Help" or stripped_help =~ "Keyboard Shortcuts",
             "Expected F1 help popup to render, got: #{inspect(String.slice(stripped_help, 0, 240))}"

      refute TuiSshHelpers.has_kitty_graphics?(help_out)

      # Send a brand-new PNG message while help popup stays open -> uncached handle MUST be suppressed
      :ok = TuiSshHelpers.clear_session_output(tui)
      png2 = ImageFixtures.valid_png(24, 24)

      {:ok, _msg2} =
        Chat.send_message(alice_scope, general.id, "Kitty image while help open", :web,
          attachments: [%{filename: "popup_blocked.png", data: png2}]
        )

      TuiSshHelpers.sync_tui(tui)
      Process.sleep(250)
      TuiSshHelpers.sync_tui(tui)

      during_popup_out = TuiSshHelpers.session_output(tui)
      assert Process.alive?(tui.pid)

      refute TuiSshHelpers.has_kitty_graphics?(during_popup_out),
             "Expected inline Kitty graphics for newly arrived image to be suppressed while help popup is open"

      # Press Esc to dismiss help popup -> suppressed new image now restores and emits Kitty graphics
      :ok = TuiSshHelpers.clear_session_output(tui)
      TuiSshHelpers.press_key(tui, "esc")
      TuiSshHelpers.sync_tui(tui)
      assert Process.alive?(tui.pid)

      assert wait_until(
               fn ->
                 TuiSshHelpers.has_kitty_graphics?(TuiSshHelpers.session_output(tui))
               end,
               3_000
             ),
             "Expected inline Kitty graphics to restore after dismissing help popup with Esc"
    end

    test "T2-FA07.5: SSH TUI /imgproto bogus shows notice safely and > 10 distinct images + room switching respect bounded LRU cache without crashing" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      put_rate_limit(:image_upload, {20, 60_000})

      # Seed 12 distinct images (exceeds bounded LRU cache cap of 8 handles)
      for i <- 1..12 do
        png = ImageFixtures.valid_png(8 + i, 8 + i)

        {:ok, _} =
          Chat.send_message(alice_scope, general.id, "LRU image #{i}", :web,
            attachments: [%{filename: "lru_#{i}.png", data: png}]
          )
      end

      tui =
        TuiSshHelpers.start_headless_tui(
          user: bob,
          width: 110,
          height: 32,
          initial_image_protocol: :halfblocks
        )

      # Wait for initial image render before testing /imgproto bogus so async decodes cannot mask notice change
      assert wait_until(
               fn ->
                 s = TuiSshHelpers.screen_text(tui)
                 s =~ "LRU image 12" and TuiSshHelpers.has_halfblocks?(s)
               end,
               3_000
             )

      # Invalid /imgproto bogus shows notice without crashing or breaking halfblocks rendering
      before_bogus = TuiSshHelpers.screen_text(tui)
      TuiSshHelpers.submit_line(tui, "/imgproto bogus")
      TuiSshHelpers.sync_tui(tui)

      assert Process.alive?(tui.pid)
      after_bogus = TuiSshHelpers.screen_text(tui)
      assert after_bogus != before_bogus
      refute after_bogus =~ "Unknown or incomplete command"

      assert Regex.match?(
               ~r/(imgproto|protocol|halfblocks|kitty|sixel|iterm2|off|usage|invalid)/i,
               after_bogus
             ),
             "Expected /imgproto bogus to display a protocol/usage notice"

      assert TuiSshHelpers.has_halfblocks?(after_bogus)

      # Switch rooms to trigger cache eviction & reload cleanly
      TuiSshHelpers.submit_line(tui, "/join #random")
      TuiSshHelpers.sync_tui(tui)
      assert Process.alive?(tui.pid)
      assert TuiSshHelpers.screen_text(tui) =~ "#random"

      TuiSshHelpers.submit_line(tui, "/join #general")
      TuiSshHelpers.sync_tui(tui)
      assert Process.alive?(tui.pid)

      assert wait_until(
               fn ->
                 s = TuiSshHelpers.screen_text(tui)
                 s =~ "LRU image 12" and TuiSshHelpers.has_halfblocks?(s)
               end,
               3_000
             )
    end
  end

  defp extract_optional_click_event!(html, selector) do
    doc = Floki.parse_document!(html)

    case Floki.find(doc, selector) do
      [node | _] -> parse_optional_node_click_event!(node, selector)
      [] -> flunk("Expected #{selector} to be rendered to discover wire event")
    end
  end

  defp extract_confirm_click_event!(html, message_id) do
    case WebHelpers.find_confirm_delete_button(html, message_id) do
      nil ->
        flunk(
          "Expected delete confirmation button after clicking #delete-msg-#{message_id} to discover wire event"
        )

      {_scope, btn} ->
        parse_node_click_event!(btn, "confirm delete button on #messages-#{message_id}")
    end
  end

  defp parse_node_click_event!(node, label) do
    case parse_optional_node_click_event!(node, label) do
      {:ok, event_name, params} ->
        {event_name, params}

      :client_only ->
        flunk("Expected a server push event in phx-click on #{label}, got client-only JS command")
    end
  end

  defp parse_optional_node_click_event!({_tag, attrs, _children}, label) do
    phx_click =
      case List.keyfind(attrs, "phx-click", 0) do
        {_, val} -> val
        nil -> flunk("Expected phx-click attribute on #{label}")
      end

    params =
      for {"phx-value-" <> key, val} <- attrs, into: %{} do
        {key, val}
      end

    case extract_event_name_from_phx_click(phx_click) do
      {:ok, event_name, extra_params} ->
        {:ok, event_name, Map.merge(params, extra_params)}

      :client_only ->
        :client_only

      :error ->
        flunk(
          "Could not extract server event name from phx-click=#{inspect(phx_click)} on #{label}"
        )
    end
  end

  defp extract_event_name_from_phx_click(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if String.starts_with?(trimmed, "[") do
      case JSON.decode(trimmed) do
        {:ok, commands} when is_list(commands) ->
          Enum.find_value(commands, :client_only, fn
            ["push", %{"event" => ev} = opts] when is_binary(ev) ->
              {:ok, ev, Map.get(opts, "value") || %{}}

            _ ->
              nil
          end)

        _ ->
          :error
      end
    else
      {:ok, trimmed, %{}}
    end
  end
end
