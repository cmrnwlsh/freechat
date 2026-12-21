Code.require_file("support/e2e_case.exs", __DIR__)

defmodule Freechat.E2E.Tier3CrossTransportCombinationsTest do
  @moduledoc """
  Tier 3 (Cross-Feature & Cross-Transport Combinations) opaque-box E2E tests
  verifying Web ↔ SSH parity, cascading deletes, membership-driven mention/media
  sync, multiline/scrollbar adaptation, and Android touch-safety combined workflows.
  """

  use Freechat.E2ECase, async: false

  alias Freechat.Accounts
  alias Freechat.Chat

  describe "Tier 3: Cross-Feature & Web ↔ SSH Combinations" do
    test "T3.1: Web ↔ SSH bidirectional reaction sync (Web creates -> SSH +1 -> Web increments to 2 -> SSH removes back to 1)",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 110, height: 30)

      # Alice creates message via Web composer
      alice_lv
      |> form("#message-form", message: %{body: "Bidirectional reaction target"})
      |> render_submit()

      {:ok, %{messages: [msg]}} = Chat.list_messages_page(alice_scope, general.id)

      assert wait_until(fn ->
               TuiSshHelpers.screen_text(bob_tui) =~ "Bidirectional reaction target"
             end)

      # Bob reacts via SSH TUI `/react #1 +1` -> Alice sees 👍 1 live on Web
      TuiSshHelpers.submit_line(bob_tui, "/react #1 +1")

      pill_one =
        wait_until(fn ->
          p = reaction_pill_text(render(alice_lv), msg.id, "👍")
          if p && p =~ "👍" && Regex.match?(~r/\b1\b/, p), do: p
        end)

      assert Regex.match?(~r/\b1\b/, pill_one)

      # Alice clicks 👍 pill on Web -> count becomes 2 on both Web & SSH TUI
      WebHelpers.click_reaction_pill(alice_lv, msg.id, "👍")

      pill_two =
        wait_until(fn ->
          p = reaction_pill_text(render(alice_lv), msg.id, "👍")
          if p && p =~ "👍" && Regex.match?(~r/\b2\b/, p), do: p
        end)

      assert Regex.match?(~r/\b2\b/, pill_two)

      assert wait_until(fn ->
               screen = TuiSshHelpers.screen_text(bob_tui)
               screen =~ "👍" and Regex.match?(~r/👍\s*2/u, screen)
             end)

      # Bob removes his reaction via SSH `/react #1 +1` -> Alice drops back to 👍 1
      TuiSshHelpers.submit_line(bob_tui, "/react #1 +1")

      pill_back_to_one =
        wait_until(fn ->
          p = reaction_pill_text(render(alice_lv), msg.id, "👍")
          if p && p =~ "👍" && Regex.match?(~r/\b1\b/, p) && not Regex.match?(~r/\b2\b/, p), do: p
        end)

      assert Regex.match?(~r/\b1\b/, pill_back_to_one)
      {:ok, reloaded} = Chat.get_message(alice_scope, msg.id)
      assert [%{emoji: "👍", count: 1}] = reloaded.reaction_summaries
    end

    test "T3.2: Web ↔ SSH threaded reply lifecycle (SSH /reply -> Web edit parent -> Web two-step confirm delete -> both show deleted-parent state)",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 115, height: 30)

      alice_lv
      |> form("#message-form", message: %{body: "Parent draft from Web"})
      |> render_submit()

      {:ok, %{messages: [parent]}} = Chat.list_messages_page(alice_scope, general.id)

      assert wait_until(fn ->
               TuiSshHelpers.screen_text(bob_tui) =~ "Parent draft from Web"
             end)

      # Bob replies from SSH TUI targeting #1
      TuiSshHelpers.submit_line(bob_tui, "/reply #1 SSH reply to Web parent")

      reply =
        wait_until(fn ->
          {:ok, %{messages: msgs}} = Chat.list_messages_page(bob_scope, general.id)
          Enum.find(msgs, &(&1.body == "SSH reply to Web parent"))
        end)

      assert reply.reply_to_id == parent.id

      assert wait_until(fn ->
               h = WebHelpers.find_message_html(render(alice_lv), reply.id)
               h && h =~ "SSH reply to Web parent" && h =~ "Parent draft from Web"
             end)

      # Alice edits parent via Web -> Bob sees edited parent live on SSH TUI
      _ = WebHelpers.trigger_edit_button(alice_lv, parent.id)

      alice_lv
      |> form("#edit-message-form", edit: %{body: "Parent revised on Web"})
      |> render_submit()

      assert wait_until(fn ->
               TuiSshHelpers.screen_text(bob_tui) =~ "Parent revised on Web"
             end)

      # Alice two-step deletes parent -> BOTH Web and SSH transition reply to deleted-parent state
      _ = WebHelpers.trigger_delete_button(alice_lv, parent.id)
      assert {:ok, _} = Chat.get_message(alice_scope, parent.id)

      _ = WebHelpers.confirm_delete_button(alice_lv, parent.id)

      web_child_html =
        wait_until(fn ->
          h = WebHelpers.find_message_html(render(alice_lv), reply.id)
          if h && Regex.match?(~r/deleted/i, h), do: h
        end)

      assert web_child_html =~ "SSH reply to Web parent"
      refute WebHelpers.find_message_html(render(alice_lv), parent.id)

      ssh_screen =
        wait_until(fn ->
          s = TuiSshHelpers.screen_text(bob_tui)

          if s =~ "SSH reply to Web parent" and not String.contains?(s, "Parent revised on Web") and
               Regex.match?(~r/deleted/i, s),
             do: s
        end)

      assert ssh_screen =~ "SSH reply to Web parent"
    end

    test "T3.3: Captionless Web image upload -> SSH inline :halfblocks + /view #1 lightbox + /imgproto off -> Web confirm delete -> 404 & SSH removal",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      bob_tui =
        TuiSshHelpers.start_headless_tui(
          user: bob,
          width: 110,
          height: 32,
          initial_image_protocol: :halfblocks
        )

      png = ImageFixtures.valid_png(16, 16)

      WebHelpers.upload_and_send_images(
        alice_lv,
        [%{name: "arch_diagram.png", content: png, type: "image/png"}],
        ""
      )

      {:ok, %{messages: [img_msg]}} = Chat.list_messages_page(alice_scope, general.id)
      assert img_msg.body == ""
      assert [%{id: att_id}] = img_msg.attachments

      # SSH renders captionless image inline via :halfblocks
      inline_screen =
        wait_until(
          fn ->
            s = TuiSshHelpers.screen_text(bob_tui)
            if s =~ "arch_diagram.png" and TuiSshHelpers.has_halfblocks?(s), do: s
          end,
          3_000
        )

      # Open & close /view #1 lightbox
      TuiSshHelpers.submit_line(bob_tui, "/view #1")

      lightbox_screen =
        wait_until(
          fn ->
            s = TuiSshHelpers.screen_text(bob_tui)

            if s != inline_screen and s =~ "arch_diagram.png" and TuiSshHelpers.has_halfblocks?(s),
              do: s
          end,
          2_000
        )

      assert lightbox_screen != inline_screen
      TuiSshHelpers.press_key(bob_tui, "esc")
      TuiSshHelpers.sync_tui(bob_tui)

      # /imgproto off disables halfblock image rendering
      TuiSshHelpers.submit_line(bob_tui, "/imgproto off")
      TuiSshHelpers.sync_tui(bob_tui)
      refute TuiSshHelpers.has_halfblocks?(TuiSshHelpers.screen_text(bob_tui))

      # Alice deletes image via two-step confirmation -> GET /attachments/:id returns 404 & SSH removes message
      _ = WebHelpers.trigger_delete_button(alice_lv, img_msg.id)
      _ = WebHelpers.confirm_delete_button(alice_lv, img_msg.id)

      resp_404 =
        build_conn()
        |> log_in_user(bob)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert resp_404.status == 404

      assert wait_until(fn ->
               not String.contains?(TuiSshHelpers.screen_text(bob_tui), "arch_diagram.png")
             end)
    end

    test "T3.4: Bidirectional profile & bell sync between UserSettingsLive/ChatLive and SSH TUI (/nick, /status, /members, Online pane, bell_fn)",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, settings_lv, settings_html} = conn |> log_in_user(alice) |> live("/settings")
      {:ok, alice_chat_lv, _} = build_conn() |> log_in_user(alice) |> live("/rooms/#{general.id}")
      {:ok, bob_chat_lv, _} = build_conn() |> log_in_user(bob) |> live("/rooms/#{general.id}")
      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 115, height: 30)

      # 1. Alice saves profile + ssh_bell_mode: "all" via UserSettingsLive
      prefix = WebHelpers.detect_profile_form_prefix(settings_html)

      settings_lv
      |> form("#profile_form", %{
        prefix => %{
          "display_name" => "Alice Settings",
          "status" => "Reviewing PRs",
          "ssh_bell_mode" => "all"
        }
      })
      |> render_submit()

      # Bob's SSH Online pane & /members popup reflect Alice's Web settings update live
      assert wait_until(fn ->
               s = TuiSshHelpers.screen_text(bob_tui)
               s =~ "Alice Settings" or s =~ "Reviewing PRs"
             end)

      TuiSshHelpers.submit_line(bob_tui, "/members")
      TuiSshHelpers.sync_tui(bob_tui)
      members_screen = TuiSshHelpers.screen_text(bob_tui)
      assert members_screen =~ "Alice Settings"
      assert members_screen =~ "Reviewing PRs"
      TuiSshHelpers.press_key(bob_tui, "esc")
      TuiSshHelpers.sync_tui(bob_tui)

      # Alice starts SSH TUI and inherits :all bell mode persisted by UserSettingsLive
      reloaded_alice = Accounts.get_user!(alice.id)
      test_pid = self()

      alice_tui =
        TuiSshHelpers.start_headless_tui(
          user: reloaded_alice,
          width: 115,
          height: 30,
          bell_fn: fn ->
            send(test_pid, :synced_all_bell)
            :ok
          end
        )

      flush_mailbox()
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Non-mention rings in :all mode", :web)
      TuiSshHelpers.sync_tui(alice_tui)
      assert_receive :synced_all_bell, 1_000

      # 2. Alice updates profile via SSH /nick & /status -> syncs live to Web sidebar footer, Presence & Members modal
      TuiSshHelpers.submit_line(alice_tui, "/nick Alice SSH Sync")
      TuiSshHelpers.submit_line(alice_tui, "/status On SSH duty")
      TuiSshHelpers.sync_tui(alice_tui)

      assert wait_until(fn ->
               footer = left_sidebar_text(render(alice_chat_lv))
               footer =~ "Alice SSH Sync" and footer =~ "On SSH duty"
             end)

      assert wait_until(fn ->
               doc = bob_chat_lv |> render() |> Floki.parse_document!()
               presence_text = doc |> Floki.find("#presence-user-#{alice.id}") |> Floki.text()
               presence_text =~ "Alice SSH Sync" and presence_text =~ "On SSH duty"
             end)

      bob_chat_lv |> element("#open-members-btn") |> render_click()

      modal_text =
        bob_chat_lv
        |> render()
        |> Floki.parse_document!()
        |> Floki.find("#chat-modal")
        |> Floki.text()

      assert modal_text =~ "Alice SSH Sync"
      assert modal_text =~ "On SSH duty"
    end

    test "T3.5: Combined private-room workflow (Reply + @mention + Image + Reaction) verifies browser_notify, SSH bell_fn, member 200, and outsider 404",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))
      {outsider, _outsider_scope} = create_user_with_scope!(unique_username("outsider"))

      warroom =
        create_channel!(alice_scope, "warroom-#{System.unique_integer([:positive])}",
          kind: :private
        )

      {:ok, _room, _bob} = Chat.invite_to_room(alice_scope, warroom.id, bob.username)
      {:ok, alice_parent} = Chat.send_message(alice_scope, warroom.id, "Incident kickoff", :web)

      # Alice watches #general on Web; Bob watches #general on SSH TUI
      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      test_pid = self()

      bob_tui =
        TuiSshHelpers.start_headless_tui(
          user: bob,
          width: 110,
          height: 30,
          bell_fn: fn ->
            send(test_pid, :bob_warroom_bell)
            :ok
          end
        )

      flush_mailbox()

      # Bob sends a quoted reply + @mention + PNG image in #warroom -> Alice gets browser_notify
      png1 = ImageFixtures.valid_png(12, 12)

      {:ok, bob_msg} =
        Chat.send_message(bob_scope, warroom.id, "Update for @#{alice.username}", :web,
          reply_to_id: alice_parent.id,
          attachments: [%{filename: "metrics.png", data: png1}]
        )

      assert [%{id: bob_att_id}] = bob_msg.attachments
      assert_push_event(alice_lv, "browser_notify", notify_payload, 1_000)
      assert WebHelpers.payload_get(notify_payload, :room_id) == warroom.id

      # Alice switches into #warroom on Web, reacts 🔥 to Bob's image reply, and replies mentioning @bob with another PNG
      alice_lv |> element("#sidebar-room-#{warroom.id} a") |> render_click()
      WebHelpers.open_reaction_picker_and_react(alice_lv, bob_msg.id, "🔥")
      _ = WebHelpers.click_reply_button(alice_lv, bob_msg.id)

      png2 = ImageFixtures.valid_png(16, 16)

      WebHelpers.upload_and_send_images(
        alice_lv,
        [%{name: "patch.png", content: png2, type: "image/png"}],
        "Ack @#{bob.username} applying patch"
      )

      # Bob in #general receives SSH bell_fn ring from Alice's @mention + reply
      TuiSshHelpers.sync_tui(bob_tui)
      assert_receive :bob_warroom_bell, 1_500

      # Media authorization: member Bob gets 200 OK; outsider gets 404 Not Found
      member_resp =
        build_conn()
        |> log_in_user(bob)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{bob_att_id}")

      assert member_resp.status == 200
      assert member_resp.resp_body == png1

      outsider_resp =
        build_conn()
        |> log_in_user(outsider)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{bob_att_id}")

      assert outsider_resp.status == 404
    end

    test "T3.6: Unread <title>, numeric badges, \"New messages\" divider, and live OTP :ssh OSC 0 titles stay synchronized across room switches",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, _} = Chat.send_message(bob_scope, random.id, "Old random baseline", :web)
      monotonic_tick()
      :ok = Chat.mark_room_read(alice_scope, general.id)
      :ok = Chat.mark_room_read(alice_scope, random.id)
      monotonic_tick()

      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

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

      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 150, 400)

      # Bob posts 2 messages in #random and 1 in DM -> total 3 unread
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Random sync 1", :web)
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, random.id, "Random sync 2", :web)
      dm = create_dm!(bob_scope, alice.username)
      monotonic_tick()
      {:ok, _} = Chat.send_message(bob_scope, dm.id, "DM sync ping", :web)

      assert wait_until(fn ->
               page_title(alice_lv) =~ "(3) #general"
             end)

      random_badge =
        alice_lv
        |> render()
        |> Floki.parse_document!()
        |> Floki.find("#sidebar-room-#{random.id}")
        |> Floki.text()

      assert random_badge =~ "2"

      {:ok, wire3} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes ->
            bytes
            |> TuiSshHelpers.extract_osc0_titles()
            |> Enum.any?(&(&1 =~ "(3)" and &1 =~ "#general"))
          end,
          3_000
        )

      assert Enum.any?(TuiSshHelpers.extract_osc0_titles(wire3), &(&1 =~ "(3)"))

      # Alice catches up #random on Web -> shows "New messages", title becomes (1) #random
      alice_lv |> element("#sidebar-room-#{random.id} a") |> render_click()

      assert wait_until(fn ->
               page_title(alice_lv) =~ "(1) #random"
             end)

      assert render(alice_lv) =~ "New messages"

      # Alice catches up DM on Web -> unread prefix clears completely
      alice_lv |> element("#sidebar-room-#{dm.id} a") |> render_click()

      assert wait_until(fn ->
               title = page_title(alice_lv)
               not Regex.match?(~r/\(\d+\)/, title)
             end)

      assert find_sidebar_entry(alice_scope, random.id).unread_count == 0
      assert find_sidebar_entry(alice_scope, dm.id).unread_count == 0
    end

    test "T3.7: Cascading deletion of a message with image attachment, reactions, and child replies syncs cleanly across Web and SSH",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 115, height: 30)

      png = ImageFixtures.valid_png(16, 16)

      WebHelpers.upload_and_send_images(
        alice_lv,
        [%{name: "cascade.png", content: png, type: "image/png"}],
        "Cascade parent with media"
      )

      {:ok, %{messages: [parent]}} = Chat.list_messages_page(alice_scope, general.id)
      assert [%{id: att_id}] = parent.attachments

      assert wait_until(fn ->
               TuiSshHelpers.screen_text(bob_tui) =~ "Cascade parent with media"
             end)

      # Bob reacts & replies via SSH; Alice also reacts on Web
      TuiSshHelpers.submit_line(bob_tui, "/react #1 +1")
      TuiSshHelpers.submit_line(bob_tui, "/reply #1 Child depending on cascade parent")

      child =
        wait_until(fn ->
          {:ok, %{messages: msgs}} = Chat.list_messages_page(bob_scope, general.id)
          Enum.find(msgs, &(&1.body == "Child depending on cascade parent"))
        end)

      WebHelpers.open_reaction_picker_and_react(alice_lv, parent.id, "🔥")

      # Alice deletes parent via Web two-step confirm
      _ = WebHelpers.trigger_delete_button(alice_lv, parent.id)
      _ = WebHelpers.confirm_delete_button(alice_lv, parent.id)

      # Attachment is 404, child has reply_to_deleted: true in DB, both Web & SSH sync live
      resp_404 =
        build_conn()
        |> log_in_user(bob)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert resp_404.status == 404

      {:ok, reloaded_child} = Chat.get_message(bob_scope, child.id)
      assert reloaded_child.reply_to_deleted == true
      assert is_nil(reloaded_child.reply_to_id)

      assert wait_until(fn ->
               h = WebHelpers.find_message_html(render(alice_lv), child.id)
               h && Regex.match?(~r/deleted/i, h) && h =~ "Child depending on cascade parent"
             end)

      assert wait_until(fn ->
               s = TuiSshHelpers.screen_text(bob_tui)

               s =~ "Child depending on cascade parent" and
                 not String.contains?(s, "Cascade parent with media") and
                 Regex.match?(~r/deleted/i, s)
             end)
    end

    test "T3.8: Room invite & leave live-sync Web @mention candidates, SSH @mention autocomplete, and immediately revoke GET /attachments/:id (200 -> 404)",
         %{conn: conn} do
      ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bobteam"))

      secret_room =
        create_channel!(alice_scope, "team-#{System.unique_integer([:positive])}", kind: :private)

      {:ok, alice_lv, initial_html} =
        conn |> log_in_user(alice) |> live("/rooms/#{secret_room.id}")

      %{proxy: {lv_ref, _topic, _}} = alice_lv
      refute composer_dom_html(initial_html) =~ bob.username

      alice_tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)
      :ok = TuiSshHelpers.switch_room_via_sidebar!(alice_tui, secret_room)

      # Invite Bob -> Web @mention syncs + SSH @mention autocomplete includes Bob
      {:ok, _room, _bob} = Chat.invite_to_room(alice_scope, secret_room.id, bob.username)

      assert wait_until(fn ->
               composer_dom_html(render(alice_lv)) =~ bob.username or
                 received_push_event_with?(lv_ref, bob.username)
             end)

      TuiSshHelpers.sync_tui(alice_tui)
      TuiSshHelpers.type_text(alice_tui, "ping @bobteam")
      TuiSshHelpers.sync_tui(alice_tui)
      assert TuiSshHelpers.screen_text(alice_tui) =~ bob.username
      TuiSshHelpers.press_key(alice_tui, "tab")
      TuiSshHelpers.press_key(alice_tui, "enter")
      TuiSshHelpers.sync_tui(alice_tui)

      {:ok, %{messages: msgs}} = Chat.list_messages_page(alice_scope, secret_room.id)
      assert Enum.any?(msgs, &(&1.body =~ "@#{bob.username}"))

      # Alice shares PNG in private room -> Bob can download (200 OK)
      png = ImageFixtures.valid_png(8, 8)

      {:ok, %{attachments: [%{id: att_id}]}} =
        Chat.send_message(alice_scope, secret_room.id, "Confidential spec", :web,
          attachments: [%{filename: "spec.png", data: png}]
        )

      ok_resp =
        build_conn()
        |> log_in_user(bob)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert ok_resp.status == 200
      assert ok_resp.resp_body == png

      # Bob leaves room -> immediate 404 on GET /attachments/:id AND removed from @mention candidates
      :ok = Chat.leave_room(bob_scope, secret_room.id)

      revoked_resp =
        build_conn()
        |> log_in_user(bob)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert revoked_resp.status == 404

      # SSH TUI no longer autocompletes departed Bob when typing @bobteam + Tab.
      # Pressing Esc after Tab restores :composer focus when 0 matches caused Tab to cycle panes
      # (and is a safe no-op if autocomplete wrongly completed and stayed in :composer).
      TuiSshHelpers.sync_tui(alice_tui)
      TuiSshHelpers.type_text(alice_tui, "afterleave @bobteam")
      TuiSshHelpers.press_key(alice_tui, "tab")
      TuiSshHelpers.press_key(alice_tui, "esc")
      TuiSshHelpers.press_key(alice_tui, "enter")
      TuiSshHelpers.sync_tui(alice_tui)

      {:ok, %{messages: msgs_after}} = Chat.list_messages_page(alice_scope, secret_room.id)
      after_msg = Enum.find(msgs_after, &String.starts_with?(&1.body, "afterleave "))
      assert after_msg != nil
      refute after_msg.body =~ "@#{bob.username}"
    end

    test "T3.9: Multiline message created & edited via Web <textarea> renders cleanly with reactions & Scrollbar in both wide (100x30) and narrow (70x24) SSH TUI",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      for i <- 1..25 do
        {:ok, _} = Chat.send_message(bob_scope, general.id, "seed-history-#{i}", :web)
      end

      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 100, height: 30)

      # Create multiline message via Web <textarea>
      alice_lv
      |> form("#message-form", message: %{body: "Draft A\nDraft B\nDraft C"})
      |> render_submit()

      {:ok, %{messages: msgs}} = Chat.list_messages_page(alice_scope, general.id)
      msg = Enum.find(msgs, &(&1.body == "Draft A\nDraft B\nDraft C"))
      assert msg != nil

      # Edit multiline message via Web <textarea> and react 🎉
      _ = WebHelpers.trigger_edit_button(alice_lv, msg.id)

      alice_lv
      |> form("#edit-message-form",
        edit: %{body: "Final Line One\nFinal Line Two\nFinal Line Three"}
      )
      |> render_submit()

      WebHelpers.open_reaction_picker_and_react(alice_lv, msg.id, "🎉")

      # Wide (100x30) SSH TUI renders distinct ordered lines, 🎉, Online pane & Scrollbar
      wide_screen =
        wait_until(fn ->
          s = TuiSshHelpers.screen_text(bob_tui)

          if s =~ "Final Line One" and s =~ "Final Line Three" and s =~ "🎉", do: s
        end)

      wide_lines = String.split(wide_screen, "\n")
      i1 = Enum.find_index(wide_lines, &String.contains?(&1, "Final Line One"))
      i2 = Enum.find_index(wide_lines, &String.contains?(&1, "Final Line Two"))
      i3 = Enum.find_index(wide_lines, &String.contains?(&1, "Final Line Three"))
      assert is_integer(i1) and is_integer(i2) and is_integer(i3)
      assert i1 < i2 and i2 < i3
      assert wide_screen =~ "Online"
      assert Enum.any?(["█", "▐", "▌", "║", "▲", "▼"], &String.contains?(wide_screen, &1))

      # Resize to narrow (70x24) -> hides Online pane while preserving multiline, 🎉 & Scrollbar
      narrow_tui = TuiSshHelpers.resize_tui(bob_tui, 70, 24)
      narrow_screen = TuiSshHelpers.screen_text(narrow_tui)

      assert Process.alive?(narrow_tui.pid)
      refute narrow_screen =~ "Online ["
      assert narrow_screen =~ "Final Line One"
      assert narrow_screen =~ "Final Line Two"
      assert narrow_screen =~ "Final Line Three"
      assert narrow_screen =~ "🎉"
      assert Enum.any?(["█", "▐", "▌", "║", "▲", "▼"], &String.contains?(narrow_screen, &1))
    end

    test "T3.10: Android scoopahdoopah posts image + multiline, SSH peer reacts & replies, Cancel preserves all, Confirm deletes & syncs",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()

      {scoop, scoop_scope} =
        create_user_with_scope!("scoopahdoopah", %{display_name: "Scoopah Doopah"})

      {peer, peer_scope} = create_user_with_scope!(unique_username("sshpeer"))

      {:ok, scoop_lv, _} = conn |> log_in_user(scoop) |> live("/rooms/#{general.id}")
      peer_tui = TuiSshHelpers.start_headless_tui(user: peer, width: 115, height: 32)

      png = ImageFixtures.valid_png(16, 16)

      WebHelpers.upload_and_send_images(
        scoop_lv,
        [%{name: "android_bug.png", content: png, type: "image/png"}],
        "Android line 1\nAndroid line 2"
      )

      {:ok, %{messages: [msg]}} = Chat.list_messages_page(scoop_scope, general.id)
      assert [%{id: att_id}] = msg.attachments

      # Android touch-safety assertion on initial render
      WebHelpers.assert_no_wrapped_invisible_action_row!(render(scoop_lv), msg.id)

      # SSH peer receives image + multiline, reacts 🔥 and replies
      assert wait_until(fn ->
               s = TuiSshHelpers.screen_text(peer_tui)
               s =~ "Android line 1" and s =~ "Android line 2"
             end)

      TuiSshHelpers.submit_line(peer_tui, "/react #1 fire")
      TuiSshHelpers.submit_line(peer_tui, "/reply #1 Confirmed on SSH terminal")

      reply =
        wait_until(fn ->
          {:ok, %{messages: msgs}} = Chat.list_messages_page(peer_scope, general.id)
          Enum.find(msgs, &(&1.body == "Confirmed on SSH terminal"))
        end)

      # scoopahdoopah sees reaction & reply on Web, verifies zero clickable invisible actions
      assert wait_until(fn ->
               h = WebHelpers.find_message_html(render(scoop_lv), msg.id)
               h && h =~ "🔥"
             end)

      WebHelpers.assert_no_clickable_invisible_actions!(render(scoop_lv), msg.id)

      # Trigger delete then Cancel -> message, attachment, reaction, and reply all preserved
      _ = WebHelpers.trigger_delete_button(scoop_lv, msg.id)
      _ = WebHelpers.cancel_delete_button(scoop_lv, msg.id)

      assert {:ok, preserved} = Chat.get_message(scoop_scope, msg.id)
      assert Enum.any?(preserved.reaction_summaries, &(&1.emoji == "🔥"))

      ok_att =
        build_conn()
        |> log_in_user(peer)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert ok_att.status == 200

      assert {:ok, %{reply_to_id: parent_id, reply_to_deleted: false}} =
               Chat.get_message(peer_scope, reply.id)

      assert parent_id == msg.id

      # Trigger delete then Confirm -> attachment 404, SSH peer sees deleted-parent reply
      _ = WebHelpers.trigger_delete_button(scoop_lv, msg.id)
      _ = WebHelpers.confirm_delete_button(scoop_lv, msg.id)

      gone_att =
        build_conn()
        |> log_in_user(peer)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert gone_att.status == 404

      assert wait_until(fn ->
               s = TuiSshHelpers.screen_text(peer_tui)

               s =~ "Confirmed on SSH terminal" and
                 not String.contains?(s, "Android line 1") and
                 Regex.match?(~r/deleted/i, s)
             end)
    end
  end

  defp reaction_pill_text(html, message_id, emoji) do
    buttons =
      html
      |> Floki.parse_document!()
      |> Floki.find("#messages-#{message_id} button")
      |> Enum.filter(fn btn ->
        Floki.attribute(btn, "phx-value-emoji") == [emoji] or
          String.contains?(Floki.text(btn), emoji)
      end)
      |> Enum.map(fn btn ->
        btn |> Floki.text() |> String.replace(~r/\s+/, " ") |> String.trim()
      end)

    Enum.find(buttons, &Regex.match?(~r/\b\d+\b/, &1)) || List.first(buttons)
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
