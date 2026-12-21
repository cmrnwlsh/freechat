Code.require_file("support/e2e_case.exs", __DIR__)

defmodule Freechat.E2E.Tier1ProfileComposerTouchTest do
  @moduledoc """
  Tier 1 (Feature Coverage) opaque-box E2E tests for:
  - FA-05: Profile Settings (`display_name`, `status`, `ssh_bell_mode`) & Live Presence/UI Sync (Domain, `UserSettingsLive`, Web `ChatLive`, SSH `/nick` & `/status`)
  - FA-06: Touch-Friendly Message Actions, Android `scoopahdoopah` Invisible-Button Regression & Two-Step Delete Confirmation Guard
  - FA-07: Auto-Growing `<textarea>` Composer (`#message-form`, `#edit-message-form`), Multi-Line Rendering & `@username` Mention Autocomplete (Web + SSH)
  """

  use Freechat.E2ECase, async: false

  alias Freechat.Accounts
  alias Freechat.Chat
  alias FreechatWeb.Presence

  # ===========================================================================
  # FA-05: Profile Settings & Live Presence Sync
  # ===========================================================================

  describe "FA-05: Profile Settings & Live Presence Sync" do
    test "FA-05.1: Accounts.update_user_profile/2 persists display_name & status, broadcasts {:user_profile_updated, user}, and Presence.update_session/3 syncs live status" do
      ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      Phoenix.PubSub.subscribe(Freechat.PubSub, "users:profiles")
      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(alice.id))
      flush_mailbox()

      # Track session on an isolated process cleaned up on_exit so Presence stays clean
      tracker_pid = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> if Process.alive?(tracker_pid), do: Process.exit(tracker_pid, :kill) end)

      {:ok, _ref} = Presence.track_session(tracker_pid, alice, :web)

      assert {:ok, updated} =
               Accounts.update_user_profile(alice_scope, %{
                 display_name: "Alice Cooper",
                 status: "Shipping v2"
               })

      alice_id = alice.id
      assert %{id: ^alice_id, display_name: "Alice Cooper", status: "Shipping v2"} = updated

      # Both "users:profiles" and user:<id>:rooms topics must receive the profile update broadcast
      assert_receive {:user_profile_updated,
                      %{id: ^alice_id, display_name: "Alice Cooper", status: "Shipping v2"}},
                     1_000

      assert_receive {:user_profile_updated,
                      %{id: ^alice_id, display_name: "Alice Cooper", status: "Shipping v2"}},
                     1_000

      assert {:ok, _ref} = Presence.update_session(tracker_pid, updated, :web)

      online_entry =
        wait_until(fn ->
          Presence.list_online_users()
          |> Enum.find(fn entry ->
            entry.user_id == alice.id and Map.get(entry, :status) == "Shipping v2" and
              entry.display_name == "Alice Cooper"
          end)
        end)

      assert online_entry.display_name == "Alice Cooper"
      assert Map.get(online_entry, :status) == "Shipping v2"
    end

    test "FA-05.2: UserSettingsLive #profile_form edits display_name, status, and ssh_bell_mode and persists across reload",
         %{conn: conn} do
      ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, lv, html} = conn |> log_in_user(alice) |> live("/settings")
      prefix = WebHelpers.detect_profile_form_prefix(html)

      lv
      |> form("#profile_form", %{
        prefix => %{
          "display_name" => "Alice Wonder",
          "status" => "In deep focus",
          "ssh_bell_mode" => "all"
        }
      })
      |> render_submit()

      reloaded = Accounts.get_user!(alice.id)
      assert reloaded.display_name == "Alice Wonder"
      assert Map.get(reloaded, :status) == "In deep focus"
      assert Map.get(reloaded, :ssh_bell_mode) == :all

      # Remounting /settings shows persisted values
      {:ok, _lv2, html2} = build_conn() |> log_in_user(reloaded) |> live("/settings")
      assert html2 =~ "Alice Wonder"
      assert html2 =~ "In deep focus"
    end

    test "FA-05.3: Profile update live-syncs to ChatLive sidebar footer, online Presence sidebar, and Members modal",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      {:ok, bob_lv, _html} = build_conn() |> log_in_user(bob) |> live("/rooms/#{general.id}")

      assert {:ok, _updated} =
               Accounts.update_user_profile(alice_scope, %{
                 display_name: "Alice LiveSync",
                 status: "On call now"
               })

      # Alice's own left navigation sidebar footer updates without refresh
      assert wait_until(fn ->
               sidebar_text = left_sidebar_text(render(alice_lv))
               sidebar_text =~ "Alice LiveSync" and sidebar_text =~ "On call now"
             end)

      # Bob's online Presence sidebar updates live for Alice
      assert wait_until(fn ->
               doc = bob_lv |> render() |> Floki.parse_document!()
               text = doc |> Floki.find("#presence-user-#{alice.id}") |> Floki.text()
               text =~ "Alice LiveSync" and text =~ "On call now"
             end)

      # Bob opens Members modal and sees Alice's updated display_name and status inside #chat-modal
      bob_lv |> element("#open-members-btn") |> render_click()

      modal_text =
        bob_lv
        |> render()
        |> Floki.parse_document!()
        |> Floki.find("#chat-modal")
        |> Floki.text()

      assert modal_text =~ "Alice LiveSync"
      assert modal_text =~ "On call now"
    end

    test "FA-05.4: SSH TUI /nick and /status persist profile changes and appear in peer Online pane and /members" do
      ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      alice_tui = TuiSshHelpers.start_headless_tui(user: alice, width: 115, height: 30)
      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 115, height: 30)

      TuiSshHelpers.submit_line(alice_tui, "/nick Alice Terminal")
      TuiSshHelpers.submit_line(alice_tui, "/status On call")
      TuiSshHelpers.sync_tui(alice_tui)

      reloaded = Accounts.get_user!(alice.id)
      assert reloaded.display_name == "Alice Terminal"
      assert Map.get(reloaded, :status) == "On call"

      # Bob's Online pane updates with Alice's status/profile
      assert wait_until(fn ->
               screen = TuiSshHelpers.screen_text(bob_tui)
               screen =~ "On call" or screen =~ "Alice Terminal"
             end)

      # Bob runs /members popup and sees both display_name and status
      TuiSshHelpers.submit_line(bob_tui, "/members")
      TuiSshHelpers.sync_tui(bob_tui)

      members_screen = TuiSshHelpers.screen_text(bob_tui)
      assert members_screen =~ "Alice Terminal"
      assert members_screen =~ "On call"
    end

    test "FA-05.5: SSH TUI /nick clear and /status clear reset display_name and status to nil" do
      ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, alice} =
        Accounts.update_user_profile(alice_scope, %{
          display_name: "Temporary Name",
          status: "Temporary Status"
        })

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)

      TuiSshHelpers.submit_line(tui, "/status clear")
      TuiSshHelpers.submit_line(tui, "/nick clear")
      TuiSshHelpers.sync_tui(tui)

      reloaded = Accounts.get_user!(alice.id)
      assert is_nil(reloaded.display_name)
      assert is_nil(Map.get(reloaded, :status))
    end

    test "FA-05.6: UserSettingsLive preserves #ssh_key_form, #password_form, and #toggle-ssh-password-btn alongside #profile_form",
         %{conn: conn} do
      ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live("/settings")

      assert has_element?(lv, "#profile_form")
      assert has_element?(lv, "#ssh_key_form")
      assert has_element?(lv, "#password_form")
      assert has_element?(lv, "#toggle-ssh-password-btn")
    end
  end

  # ===========================================================================
  # FA-06: Touch-Friendly Message Actions & Android Delete-Confirmation Guard
  # ===========================================================================

  describe "FA-06: Touch-Friendly Actions, Android Regression & Delete Confirmation Guard" do
    test "FA-06.1: Android scoopahdoopah regression — message actions never render clickable invisible opacity-0 buttons or blank wrapped action rows",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()

      {user, scope} =
        create_user_with_scope!("scoopahdoopah", %{display_name: "Scoopah Doopah"})

      {:ok, msg} =
        Chat.send_message(
          scope,
          general.id,
          "Tapping blank space on Android must never delete this",
          :web
        )

      {:ok, lv, html} = conn |> log_in_user(user) |> live("/rooms/#{general.id}")

      # Initial render must have zero clickable bare opacity-0 wrappers and >= 1 visible action
      WebHelpers.assert_no_wrapped_invisible_action_row!(html, msg.id)

      # After opening message actions (if popover/menu), still zero unprotected opacity-0 buttons
      opened_html = WebHelpers.ensure_message_actions_open(lv, msg.id)
      WebHelpers.assert_no_clickable_invisible_actions!(opened_html, msg.id)
    end

    test "FA-06.2: Single tap on #delete-msg-<id> never deletes immediately; explicit confirmation is required",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {user, scope} = create_user_with_scope!("scoopahdoopah", %{display_name: "Scoopah"})

      {:ok, msg} =
        Chat.send_message(scope, general.id, "Protected against accidental Android tap", :web)

      {:ok, lv, _html} = conn |> log_in_user(user) |> live("/rooms/#{general.id}")

      # Step 1: First click on #delete-msg-<id> MUST NOT delete the message
      after_first_tap = WebHelpers.trigger_delete_button(lv, msg.id)
      assert after_first_tap =~ "Protected against accidental Android tap"
      assert {:ok, %{id: msg_id}} = Chat.get_message(scope, msg.id)
      assert msg_id == msg.id

      # Step 2: Explicit confirmation deletes the message from DB and LiveView DOM
      after_confirm = WebHelpers.confirm_delete_button(lv, msg.id)
      refute after_confirm =~ "Protected against accidental Android tap"
      assert {:error, :not_found} = Chat.get_message(scope, msg.id)
    end

    test "FA-06.3: Canceling delete confirmation preserves the message completely intact", %{
      conn: conn
    } do
      [general, _random] = ensure_default_rooms!()
      {user, scope} = create_user_with_scope!("scoopahdoopah", %{display_name: "Scoopah"})

      {:ok, msg} = Chat.send_message(scope, general.id, "Saved by canceling delete", :web)

      {:ok, lv, _html} = conn |> log_in_user(user) |> live("/rooms/#{general.id}")

      _ = WebHelpers.trigger_delete_button(lv, msg.id)
      assert {:ok, _} = Chat.get_message(scope, msg.id)

      after_cancel = WebHelpers.cancel_delete_button(lv, msg.id)
      assert after_cancel =~ "Saved by canceling delete"
      assert {:ok, %{body: "Saved by canceling delete"}} = Chat.get_message(scope, msg.id)
      refute has_element?(lv, "#confirm-delete-msg-#{msg.id}")
    end

    test "FA-06.4: Touch-friendly Edit action edits message cleanly via #edit-msg-<id> and #edit-message-form",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {user, scope} = create_user_with_scope!("scoopahdoopah", %{display_name: "Scoopah"})

      {:ok, msg} = Chat.send_message(scope, general.id, "Mobile typo message", :web)

      {:ok, lv, _html} = conn |> log_in_user(user) |> live("/rooms/#{general.id}")

      _ = WebHelpers.trigger_edit_button(lv, msg.id)

      lv
      |> form("#edit-message-form", edit: %{body: "Fixed cleanly on mobile"})
      |> render_submit()

      rendered = render(lv)
      assert rendered =~ "Fixed cleanly on mobile"
      assert rendered =~ "(edited)"
      WebHelpers.assert_no_clickable_invisible_actions!(rendered, msg.id)
    end

    test "FA-06.5: Touch message action targets use mobile-sized hit areas (>= 36px)", %{
      conn: conn
    } do
      [general, _random] = ensure_default_rooms!()
      {user, scope} = create_user_with_scope!("scoopahdoopah", %{display_name: "Scoopah"})

      {:ok, msg} = Chat.send_message(scope, general.id, "Touch target size check", :web)

      {:ok, lv, html} = conn |> log_in_user(user) |> live("/rooms/#{general.id}")
      WebHelpers.assert_no_clickable_invisible_actions!(html, msg.id)

      opened_html = WebHelpers.ensure_message_actions_open(lv, msg.id)
      initial_doc = Floki.parse_document!(html)
      opened_doc = Floki.parse_document!(opened_html)

      initial_triggers = Floki.find(initial_doc, "#messages-#{msg.id} button[phx-click]")
      assert initial_triggers != []

      assert Enum.any?(initial_triggers, &mobile_touch_sized_button?/1),
             "Expected at least one mobile-active (>= 36px) primary action trigger button on initial render of #messages-#{msg.id}"

      primary_action_buttons =
        Floki.find(opened_doc, "#edit-msg-#{msg.id}, #delete-msg-#{msg.id}")

      assert primary_action_buttons != [],
             "Expected #edit-msg-#{msg.id} / #delete-msg-#{msg.id} to be rendered when message actions are open"

      assert Enum.all?(primary_action_buttons, &mobile_touch_sized_button?/1),
             "Expected mobile-active (>= 36px, unprefixed or max-sm:/max-md:, excluding max-h-* and desktop-only sm:/md:/lg:) touch sizing on primary action buttons (#edit-msg-#{msg.id}, #delete-msg-#{msg.id}), got: #{inspect(Enum.map(primary_action_buttons, &Floki.raw_html/1))}"
    end

    test "FA-06.6: Room owner deleting another member's message also requires confirmation guard",
         %{
           conn: conn
         } do
      ensure_default_rooms!()
      {owner, owner_scope} = create_user_with_scope!(unique_username("owner"))
      {member, member_scope} = create_user_with_scope!(unique_username("member"))

      room =
        create_channel!(owner_scope, "mod-guard-#{System.unique_integer([:positive])}",
          kind: :private
        )

      {:ok, _room, _member} = Chat.invite_to_room(owner_scope, room.id, member.username)
      {:ok, msg} = Chat.send_message(member_scope, room.id, "Member message for moderation", :web)

      {:ok, lv, html} = conn |> log_in_user(owner) |> live("/rooms/#{room.id}")
      WebHelpers.assert_no_clickable_invisible_actions!(html, msg.id)

      # Single click does NOT delete
      _ = WebHelpers.trigger_delete_button(lv, msg.id)
      assert {:ok, _} = Chat.get_message(owner_scope, msg.id)

      # Confirming deletes it
      after_confirm = WebHelpers.confirm_delete_button(lv, msg.id)
      refute after_confirm =~ "Member message for moderation"
      assert {:error, :not_found} = Chat.get_message(owner_scope, msg.id)
    end
  end

  # ===========================================================================
  # FA-07: Auto-Growing <textarea> Composer & @username Mention Autocomplete
  # ===========================================================================

  describe "FA-07: Auto-Grow <textarea> Composer & @username Mention Autocomplete" do
    test "FA-07.1: #message-form renders auto-grow <textarea> with Composer hook and preserves multi-line submissions",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, lv, html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      assert has_element?(lv, "#message-form textarea.min-w-0")
      refute has_element?(lv, ~s(#message-form input[name="message[body]"]))
      assert html =~ ~s(phx-hook="Composer")

      multiline = "Line one\nLine two\nLine three"

      lv
      |> form("#message-form", message: %{body: multiline})
      |> render_submit()

      {:ok, %{messages: [sent]}} = Chat.list_messages_page(alice_scope, general.id)
      assert sent.body == multiline

      msg_html = WebHelpers.find_message_html(render(lv), sent.id)
      assert msg_html =~ "Line one"
      assert msg_html =~ "Line two"
      assert msg_html =~ "Line three"
    end

    test "FA-07.2: #edit-message-form uses <textarea> and saves multi-line edits cleanly", %{
      conn: conn
    } do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "Single line before edit", :web)

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      _ = WebHelpers.trigger_edit_button(lv, msg.id)

      assert has_element?(lv, "#edit-message-form textarea")
      refute has_element?(lv, ~s(#edit-message-form input[name="edit[body]"]))

      edited = "Edited first line\nEdited second line"

      lv
      |> form("#edit-message-form", edit: %{body: edited})
      |> render_submit()

      assert {:ok, %{body: ^edited}} = Chat.get_message(alice_scope, msg.id)
      msg_html = WebHelpers.find_message_html(render(lv), msg.id)
      assert msg_html =~ "Edited first line"
      assert msg_html =~ "Edited second line"
      assert msg_html =~ "(edited)"
    end

    test "FA-07.3: Web Composer syncs @username mention autocomplete candidates on room member changes",
         %{conn: conn} do
      ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bobcand"))

      room =
        create_channel!(alice_scope, "mention-sync-#{System.unique_integer([:positive])}",
          kind: :private
        )

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.room_topic(room.id))
      flush_mailbox()

      {:ok, alice_lv, html} = conn |> log_in_user(alice) |> live("/rooms/#{room.id}")
      %{proxy: {lv_ref, _topic, _}} = alice_lv
      assert html =~ ~s(phx-hook="Composer")

      refute composer_dom_html(html) =~ bob.username

      # Invite Bob -> broadcasts {:room_members_updated, room.id} and syncs Composer candidates
      # via EITHER DOM attributes inside footer/[phx-hook="Composer"] OR a LiveView push_event
      room_id = room.id
      {:ok, _room, _bob} = Chat.invite_to_room(alice_scope, room.id, bob.username)
      assert_receive {:room_members_updated, ^room_id}, 1_000

      synced =
        wait_until(fn ->
          dom_synced? = composer_dom_html(render(alice_lv)) =~ bob.username
          push_synced? = received_push_event_with?(lv_ref, bob.username)
          if dom_synced? or push_synced?, do: true
        end)

      assert synced
    end

    test "FA-07.4: SSH TUI @username mention autocomplete popup filters room members and completes on Tab" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bobdev"))

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)

      TuiSshHelpers.type_text(tui, "hello @bobdev")
      TuiSshHelpers.sync_tui(tui)

      popup_screen = TuiSshHelpers.screen_text(tui)
      assert popup_screen =~ bob.username

      TuiSshHelpers.press_key(tui, "tab")
      TuiSshHelpers.type_text(tui, "welcome aboard")
      TuiSshHelpers.press_key(tui, "enter")
      TuiSshHelpers.sync_tui(tui)

      {:ok, %{messages: msgs}} = Chat.list_messages_page(alice_scope, general.id)
      expected_body = "hello @#{bob.username} welcome aboard"
      assert Enum.any?(msgs, &(&1.body == expected_body))
    end

    test "FA-07.5: SSH TUI renders multi-line messages split across distinct rows without collapsing newlines" do
      [general, _random] = ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, _msg} =
        Chat.send_message(bob_scope, general.id, "Alpha row\nBeta row\nGamma row", :web)

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)
      lines = tui |> TuiSshHelpers.screen_text() |> String.split("\n")

      alpha_idx = Enum.find_index(lines, &String.contains?(&1, "Alpha row"))
      beta_idx = Enum.find_index(lines, &String.contains?(&1, "Beta row"))
      gamma_idx = Enum.find_index(lines, &String.contains?(&1, "Gamma row"))

      assert is_integer(alpha_idx), "Expected Alpha row on TUI screen"
      assert is_integer(beta_idx), "Expected Beta row on TUI screen"
      assert is_integer(gamma_idx), "Expected Gamma row on TUI screen"
      assert alpha_idx < beta_idx and beta_idx < gamma_idx
    end

    test "FA-07.6: SSH TUI preserves scrolled-up history position when new messages arrive (non-yanking scroll)" do
      [general, _random] = ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      for i <- 1..30 do
        label = String.pad_leading(Integer.to_string(i), 2, "0")
        {:ok, _} = Chat.send_message(bob_scope, general.id, "history-line-#{label}", :web)
      end

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 100, height: 22)

      # Scroll up to top history
      for _ <- 1..10 do
        TuiSshHelpers.press_key(tui, "page_up")
      end

      TuiSshHelpers.sync_tui(tui)
      assert TuiSshHelpers.screen_text(tui) =~ "history-line-01"

      # New live message arrives at the bottom while Alice is reading old history
      {:ok, _} = Chat.send_message(bob_scope, general.id, "brand-new-tail-msg", :web)
      TuiSshHelpers.sync_tui(tui)

      # Viewport must NOT yank back to bottom
      assert TuiSshHelpers.screen_text(tui) =~ "history-line-01"
    end
  end

  defp left_sidebar_text(html) do
    doc = Floki.parse_document!(html)
    asides = Floki.find(doc, "aside")

    left_aside =
      Enum.find(asides, fn aside -> Floki.find(aside, ~s(a[href="/settings"])) != [] end) ||
        List.first(asides)

    case left_aside do
      nil -> ""
      aside -> Floki.text(aside)
    end
  end

  defp mobile_touch_sized_button?(btn) do
    tokens =
      btn
      |> Floki.attribute("class")
      |> Enum.join(" ")
      |> String.split(~r/\s+/, trim: true)

    style = btn |> Floki.attribute("style") |> Enum.join(";")

    has_small_btn_modifier? =
      Enum.any?(
        tokens,
        &(&1 in [
            "btn-xs",
            "btn-sm",
            "max-sm:btn-xs",
            "max-sm:btn-sm",
            "max-md:btn-xs",
            "max-md:btn-sm"
          ])
      )

    has_explicit_size_token? =
      Enum.any?(tokens, fn token ->
        Regex.match?(
          ~r/^(?:max-sm:|max-md:)?(?:(?:min-h|h|size)-(?:9(?:\.5)?|1[0-6])|(?:min-h|h|size)-\[(?:(?:3[6-9]|[4-9]\d|\d{3,})(?:\.\d+)?px|(?:2\.2[5-9]\d*|2\.[3-9]\d*|[3-9](?:\.\d+)?|\d{2,}(?:\.\d+)?)rem)\]|(?:p|py)-(?:2(?:\.5)?|3(?:\.5)?|4(?:\.5)?|5(?:\.5)?|6)|touch-target)$/,
          token
        )
      end)

    has_btn_size_token? =
      not has_small_btn_modifier? and
        Enum.any?(tokens, &Regex.match?(~r/^(?:max-sm:|max-md:)?btn(?:-(?:md|lg|xl))?$/, &1))

    has_inline_size? =
      Regex.match?(
        ~r/(?:^|;)\s*(?:min-height|height)\s*:\s*(?:(?:3[6-9]|[4-9]\d|\d{3,})(?:\.\d+)?px|(?:2\.2[5-9]\d*|2\.[3-9]\d*|[3-9](?:\.\d+)?|\d{2,}(?:\.\d+)?)rem)(?:\s*!important)?(?:\s*;|\s*$)/i,
        style
      )

    has_explicit_size_token? or has_btn_size_token? or has_inline_size?
  end

  defp composer_dom_html(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find(~s(footer, [phx-hook="Composer"]))
    |> Floki.raw_html()
  end

  defp received_push_event_with?(lv_ref, needle) do
    receive do
      {^lv_ref, {:push_event, _event, payload}} ->
        if String.contains?(inspect(payload), needle) do
          true
        else
          received_push_event_with?(lv_ref, needle)
        end
    after
      0 -> false
    end
  end
end
