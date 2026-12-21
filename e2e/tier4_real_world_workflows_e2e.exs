Code.require_file("support/e2e_case.exs", __DIR__)

defmodule Freechat.E2E.Tier4RealWorldWorkflowsTest do
  @moduledoc """
  Tier 4 (Real-World End-to-End Application Scenarios) opaque-box E2E tests
  exercising multi-user, multi-step realistic workflows across Web LiveView,
  HTTP media endpoints, headless SSH TUI, and live OTP `:ssh` sessions.
  """

  use Freechat.E2ECase, async: false

  alias Freechat.Accounts
  alias Freechat.Chat

  describe "Tier 4: Real-World Multi-User Workflows" do
    test "T4.1: Full daily-driver team session across Web and live OTP :ssh (Ed25519 + xterm-kitty PTY)",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))
      {outsider, outsider_scope} = create_user_with_scope!(unique_username("outsider"))

      # Step 1: Alice configures profile via UserSettingsLive
      {:ok, settings_lv, settings_html} = conn |> log_in_user(alice) |> live("/settings")
      prefix = WebHelpers.detect_profile_form_prefix(settings_html)

      settings_lv
      |> form("#profile_form", %{
        prefix => %{
          "display_name" => "Alice Lead",
          "status" => "Planning sprint",
          "ssh_bell_mode" => "mentions"
        }
      })
      |> render_submit()

      alice = Accounts.get_user!(alice.id)
      assert alice.display_name == "Alice Lead"
      assert Map.get(alice, :status) == "Planning sprint"

      # Step 2: Bob connects via live OTP :ssh with Ed25519 + xterm-kitty PTY and sets profile
      daemon = TuiSshHelpers.start_ephemeral_ssh_daemon()
      {_key, client_dir} = TuiSshHelpers.register_ephemeral_ssh_key!(bob_scope, daemon.tmp_dir)

      bob_ssh =
        TuiSshHelpers.connect_ssh_session(daemon.port, bob.username,
          client_dir: client_dir,
          term: ~c"xterm-kitty",
          width: 100,
          height: 32,
          pixel_width: 1000,
          pixel_height: 640
        )

      {:ok, _init_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          bob_ssh.conn,
          bob_ssh.chan,
          fn bytes -> TuiSshHelpers.strip_ansi(bytes) =~ "Freechat" end,
          3_000
        )

      :ok = TuiSshHelpers.send_ssh_input(bob_ssh, "/nick Bob SRE\r")
      :ok = TuiSshHelpers.send_ssh_input(bob_ssh, "/status Watching metrics\r")

      wait_until(fn ->
        u = Accounts.get_user!(bob.id)
        u.display_name == "Bob SRE" and Map.get(u, :status) == "Watching metrics"
      end)

      # Step 3: Bob creates private #release via live SSH (/private auto-switches Bob into it) & invites Alice
      rel_name = "rel-#{System.unique_integer([:positive])}"
      :ok = TuiSshHelpers.send_ssh_input(bob_ssh, "/private ##{rel_name}\r")

      release =
        wait_until(
          fn ->
            bob_scope
            |> Chat.list_sidebar_rooms()
            |> Enum.find(&(&1.name == rel_name))
          end,
          3_000
        )

      assert release != nil
      assert release.kind == :private

      :ok = TuiSshHelpers.send_ssh_input(bob_ssh, "/invite @#{alice.username}\r")

      assert wait_until(
               fn ->
                 alice_scope
                 |> Chat.list_sidebar_rooms()
                 |> Enum.any?(&(&1.id == release.id))
               end,
               3_000
             )

      _ = TuiSshHelpers.collect_ssh_output(bob_ssh.conn, bob_ssh.chan, 150, 500)

      # Alice seeds #1 and we wait for Bob's live SSH wire to receive it so #1/#2/#3 tags stay deterministic
      {:ok, _seed} = Chat.send_message(alice_scope, release.id, "Release checklist opened", :web)

      {:ok, _seed_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          bob_ssh.conn,
          bob_ssh.chan,
          fn bytes -> TuiSshHelpers.strip_ansi(bytes) =~ "Release checklist opened" end,
          3_000
        )

      _ = TuiSshHelpers.collect_ssh_output(bob_ssh.conn, bob_ssh.chan, 150, 400)

      monotonic_tick()
      :ok = Chat.mark_room_read(alice_scope, general.id)
      :ok = Chat.mark_room_read(alice_scope, release.id)
      monotonic_tick()

      {:ok, alice_lv, _} = build_conn() |> log_in_user(alice) |> live("/rooms/#{general.id}")

      # Step 4: Bob (already in private #release) @mentions Alice -> browser_notify + (1) <title>
      :ok = TuiSshHelpers.send_ssh_input(bob_ssh, "Ready to cut release @#{alice.username}\r")

      assert_push_event(alice_lv, "browser_notify", notify_payload, 3_000)
      assert WebHelpers.payload_get(notify_payload, :room_id) == release.id

      assert wait_until(fn ->
               page_title(alice_lv) =~ "(1) #general"
             end)

      # Step 5: Alice catches up #release on Web -> sees "New messages" divider, uploads multiline + 320x240 PNG, opens Lightbox
      alice_lv |> element("#sidebar-room-#{release.id} a") |> render_click()
      assert render(alice_lv) =~ "New messages"
      assert render(alice_lv) =~ "Ready to cut release"

      png = ImageFixtures.valid_png(320, 240)

      WebHelpers.upload_and_send_images(
        alice_lv,
        [%{name: "release_graph.png", content: png, type: "image/png"}],
        "Release dashboard\nAll checks green"
      )

      {:ok, %{messages: rel_msgs}} = Chat.list_messages_page(alice_scope, release.id)
      img_msg = Enum.find(rel_msgs, &(&1.body == "Release dashboard\nAll checks green"))
      assert img_msg != nil
      assert [%{id: att_id}] = img_msg.attachments

      # Open and close Web Lightbox
      lb_open = WebHelpers.open_image_lightbox(alice_lv, img_msg.id, att_id)

      assert lb_open
             |> Floki.parse_document!()
             |> Floki.filter_out("#messages-#{img_msg.id}")
             |> Floki.find(~s(img[src="/attachments/#{att_id}"])) != []

      lb_closed = WebHelpers.close_image_lightbox(alice_lv)

      assert lb_closed
             |> Floki.parse_document!()
             |> Floki.filter_out("#messages-#{img_msg.id}")
             |> Floki.find(~s(img[src="/attachments/#{att_id}"])) == []

      # Step 6: Bob switches to Kitty graphics, opens /view #3 lightbox over live SSH, closes with Esc, reacts & replies
      {:ok, arrival_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          bob_ssh.conn,
          bob_ssh.chan,
          fn bytes ->
            stripped = TuiSshHelpers.strip_ansi(bytes)
            stripped =~ "Release dashboard" or stripped =~ "release_graph.png"
          end,
          3_000
        )

      arrival_wire =
        arrival_wire <> TuiSshHelpers.collect_ssh_output(bob_ssh.conn, bob_ssh.chan, 150, 400)

      :ok = TuiSshHelpers.send_ssh_input(bob_ssh, "/imgproto kitty\r")
      proto_wire = TuiSshHelpers.collect_ssh_output(bob_ssh.conn, bob_ssh.chan, 200, 600)
      :ok = TuiSshHelpers.send_ssh_input(bob_ssh, "/view #3\r")

      {:ok, view_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          bob_ssh.conn,
          bob_ssh.chan,
          fn bytes ->
            TuiSshHelpers.has_kitty_graphics?(bytes) or
              (TuiSshHelpers.has_kitty_graphics?(arrival_wire <> proto_wire) and
                 (String.contains?(bytes, <<0x10EEEE::utf8>>) or
                    TuiSshHelpers.strip_ansi(bytes) =~ "release_graph.png"))
          end,
          4_000
        )

      assert TuiSshHelpers.has_kitty_graphics?(arrival_wire <> proto_wire <> view_wire)

      assert TuiSshHelpers.has_kitty_graphics?(view_wire) or
               String.contains?(view_wire, <<0x10EEEE::utf8>>) or
               TuiSshHelpers.strip_ansi(view_wire) =~ "release_graph.png"

      :ok = TuiSshHelpers.send_ssh_esc(bob_ssh)
      _ = TuiSshHelpers.collect_ssh_output(bob_ssh.conn, bob_ssh.chan, 150, 400)

      :ok = TuiSshHelpers.send_ssh_input(bob_ssh, "/react #3 +1\r")
      _ = TuiSshHelpers.collect_ssh_output(bob_ssh.conn, bob_ssh.chan, 150, 400)
      :ok = TuiSshHelpers.send_ssh_input(bob_ssh, "/reply #3 Looks solid, shipping now!\r")

      # Alice sees Bob's 👍 1 and quoted reply live on Web, clicks pill -> 👍 2
      assert wait_until(
               fn ->
                 pill = reaction_pill_text(render(alice_lv), img_msg.id, "👍")
                 pill && pill =~ "👍" && Regex.match?(~r/\b1\b/, pill)
               end,
               3_000
             )

      WebHelpers.click_reaction_pill(alice_lv, img_msg.id, "👍")

      assert wait_until(fn ->
               pill = reaction_pill_text(render(alice_lv), img_msg.id, "👍")
               pill && pill =~ "👍" && Regex.match?(~r/\b2\b/, pill)
             end)

      assert wait_until(
               fn ->
                 render(alice_lv) =~ "Looks solid, shipping now!"
               end,
               3_000
             )

      # Step 7: Security boundaries (outsider 404 on attachment, cross-room reply IDOR denied)
      outsider_resp =
        build_conn()
        |> log_in_user(outsider)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert outsider_resp.status == 404

      assert {:error, :invalid_reply_target} =
               Chat.send_message(outsider_scope, general.id, "Cross-room probe", :web,
                 reply_to_id: img_msg.id
               )
    end

    test "T4.2: Android mobile incident & recovery journey (scoopahdoopah Web + teammate Web & SSH)",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()

      {scoop, scoop_scope} =
        create_user_with_scope!("scoopahdoopah", %{display_name: "Scoopah Doopah"})

      {teammate, teammate_scope} = create_user_with_scope!(unique_username("teammate"))

      {:ok, scoop_lv, _} = conn |> log_in_user(scoop) |> live("/rooms/#{general.id}")
      {:ok, team_lv, _} = build_conn() |> log_in_user(teammate) |> live("/rooms/#{general.id}")
      team_tui = TuiSshHelpers.start_headless_tui(user: teammate, width: 115, height: 32)

      # Step 1: scoopahdoopah uploads PNG + multiline incident note via <textarea>
      png = ImageFixtures.valid_png(16, 16)

      WebHelpers.upload_and_send_images(
        scoop_lv,
        [%{name: "android_crash.png", content: png, type: "image/png"}],
        "Mobile incident line 1\nMobile incident line 2"
      )

      {:ok, %{messages: [msg]}} = Chat.list_messages_page(scoop_scope, general.id)
      assert [%{id: att_id}] = msg.attachments

      # Step 2: Android regression safety — zero clickable invisible buttons & no wrapped invisible action row
      WebHelpers.assert_no_wrapped_invisible_action_row!(render(scoop_lv), msg.id)
      opened_html = WebHelpers.ensure_message_actions_open(scoop_lv, msg.id)
      WebHelpers.assert_no_clickable_invisible_actions!(opened_html, msg.id)

      # Step 3: Edit via multiline <textarea> #edit-message-form -> syncs to Web & SSH
      _ = WebHelpers.trigger_edit_button(scoop_lv, msg.id)
      assert has_element?(scoop_lv, "#edit-message-form textarea")

      scoop_lv
      |> form("#edit-message-form", edit: %{body: "Updated incident line 1\nVerified on Android"})
      |> render_submit()

      assert wait_until(fn ->
               h = WebHelpers.find_message_html(render(team_lv), msg.id)
               h && h =~ "Verified on Android" && h =~ "(edited)"
             end)

      assert wait_until(fn ->
               TuiSshHelpers.screen_text(team_tui) =~ "Verified on Android"
             end)

      # Step 4: Teammate reacts 👀 on Web and replies via SSH TUI
      WebHelpers.open_reaction_picker_and_react(team_lv, msg.id, "👀")
      TuiSshHelpers.submit_line(team_tui, "/reply #1 Checking Android viewport logs now")

      reply =
        wait_until(fn ->
          {:ok, %{messages: msgs}} = Chat.list_messages_page(teammate_scope, general.id)
          Enum.find(msgs, &(&1.body == "Checking Android viewport logs now"))
        end)

      assert reply.reply_to_id == msg.id

      # Step 5: Accidental single tap on #delete-msg-* -> Cancel preserves message, image, reaction & reply
      _ = WebHelpers.trigger_delete_button(scoop_lv, msg.id)
      assert {:ok, _} = Chat.get_message(scoop_scope, msg.id)

      _ = WebHelpers.cancel_delete_button(scoop_lv, msg.id)

      assert {:ok, intact} = Chat.get_message(scoop_scope, msg.id)
      assert intact.body == "Updated incident line 1\nVerified on Android"
      assert Enum.any?(intact.reaction_summaries, &(&1.emoji == "👀"))

      att_ok =
        build_conn()
        |> log_in_user(teammate)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert att_ok.status == 200

      assert {:ok, %{reply_to_id: parent_id, reply_to_deleted: false}} =
               Chat.get_message(teammate_scope, reply.id)

      assert parent_id == msg.id

      # Step 6: Deliberate two-step confirm delete -> removes message, 404 media, updates reply on Web & SSH
      _ = WebHelpers.trigger_delete_button(scoop_lv, msg.id)
      _ = WebHelpers.confirm_delete_button(scoop_lv, msg.id)

      att_gone =
        build_conn()
        |> log_in_user(teammate)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert att_gone.status == 404

      assert wait_until(fn ->
               h = WebHelpers.find_message_html(render(team_lv), reply.id)

               h && Regex.match?(~r/deleted/i, h) &&
                 is_nil(WebHelpers.find_message_html(render(team_lv), msg.id))
             end)

      assert wait_until(fn ->
               s = TuiSshHelpers.timeline_text(team_tui)

               s =~ "Checking Android viewport logs now" and
                 not String.contains?(s, "Verified on Android") and
                 Regex.match?(~r/deleted/i, s)
             end)
    end

    test "T4.3: Media security, membership revocation & HTTP session lifecycle audit", %{
      conn: conn
    } do
      ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))
      {outsider, _outsider_scope} = create_user_with_scope!(unique_username("outsider"))

      # Step 1: Real HTTP POST /login for Alice and Bob
      alice_login = WebHelpers.http_login(conn, alice.username)
      assert alice_login.status == 302
      bob_login = WebHelpers.http_login(build_conn(), bob.username)
      assert bob_login.status == 302

      # Step 2: Private channel with JPEG + WebP uploaded via Web ChatLive
      audit_room =
        create_channel!(alice_scope, "audit-#{System.unique_integer([:positive])}",
          kind: :private
        )

      {:ok, _room, _bob} = Chat.invite_to_room(alice_scope, audit_room.id, bob.username)

      {:ok, alice_lv, _} =
        alice_login |> recycle() |> live("/rooms/#{audit_room.id}")

      jpeg = ImageFixtures.valid_jpeg(4, 4)
      webp = ImageFixtures.valid_webp(4, 4)

      WebHelpers.upload_and_send_images(
        alice_lv,
        [
          %{name: "evidence.jpg", content: jpeg, type: "image/jpeg"},
          %{name: "evidence.webp", content: webp, type: "image/webp"}
        ],
        "Private audit artifacts"
      )

      {:ok, %{messages: [msg]}} = Chat.list_messages_page(alice_scope, audit_room.id)
      jpeg_att = Enum.find(msg.attachments, &(&1.content_type == "image/jpeg"))
      webp_att = Enum.find(msg.attachments, &(&1.content_type == "image/webp"))
      assert jpeg_att != nil and webp_att != nil

      # Step 3: Member Bob gets 200 OK + security headers + ETag/304 on both formats
      for {att, expected_bytes, expected_mime} <- [
            {jpeg_att, jpeg, "image/jpeg"},
            {webp_att, webp, "image/webp"}
          ] do
        resp =
          bob_login
          |> recycle()
          |> put_req_header("accept", "image/webp,image/jpeg,*/*;q=0.8")
          |> get("/attachments/#{att.id}")

        assert resp.status == 200
        assert resp.resp_body == expected_bytes
        assert hd(get_resp_header(resp, "content-type")) =~ expected_mime
        assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]
        assert hd(get_resp_header(resp, "content-security-policy")) =~ "default-src 'none'"
        assert hd(get_resp_header(resp, "content-security-policy")) =~ "sandbox"
        assert hd(get_resp_header(resp, "cache-control")) =~ "private"
        assert hd(get_resp_header(resp, "cache-control")) =~ "immutable"

        [etag | _] = get_resp_header(resp, "etag")

        resp_304 =
          bob_login
          |> recycle()
          |> put_req_header("accept", "image/*")
          |> put_req_header("if-none-match", etag)
          |> get("/attachments/#{att.id}")

        assert resp_304.status == 304
        assert resp_304.resp_body == ""
      end

      # Step 4: Unauthenticated 401 (no 302), outsider 404, spoofed SVG-as-PNG rejected
      unauth = build_conn() |> get("/attachments/#{jpeg_att.id}")
      assert unauth.status == 401
      assert get_resp_header(unauth, "location") == []

      outsider_resp =
        build_conn()
        |> log_in_user(outsider)
        |> put_req_header("accept", "image/jpeg,*/*")
        |> get("/attachments/#{jpeg_att.id}")

      assert outsider_resp.status == 404

      WebHelpers.upload_and_send_images(
        alice_lv,
        [%{name: "trojan.png", content: ImageFixtures.valid_svg(), type: "image/png"}],
        "Spoofed audit probe"
      )

      {:ok, %{messages: after_spoof}} = Chat.list_messages_page(alice_scope, audit_room.id)
      assert length(after_spoof) == 1

      # Step 5: Membership revocation (Bob leaves room) -> immediate 404 for Bob
      :ok = Chat.leave_room(bob_scope, audit_room.id)

      for att <- [jpeg_att, webp_att] do
        revoked =
          bob_login
          |> recycle()
          |> put_req_header("accept", "image/*")
          |> get("/attachments/#{att.id}")

        assert revoked.status == 404
      end

      # Step 6: Session logout (Alice logs out via DELETE /logout) -> immediate 401 (post-logout + replayed cookie)
      alice_before_logout =
        alice_login
        |> recycle()
        |> put_req_header("accept", "image/jpeg,*/*")
        |> get("/attachments/#{jpeg_att.id}")

      assert alice_before_logout.status == 200

      logout_resp = alice_before_logout |> recycle() |> WebHelpers.http_logout()
      assert logout_resp.status in [200, 302]

      after_logout = logout_resp |> recycle() |> get("/attachments/#{jpeg_att.id}")
      assert after_logout.status == 401
      assert get_resp_header(after_logout, "location") == []

      replayed = alice_login |> recycle() |> get("/attachments/#{jpeg_att.id}")
      assert replayed.status == 401
    end

    test "T4.4: Live SSH power-user multi-room workflow (Ed25519 + xterm-kitty PTY, bells, OSC 0, halfblocks/Kitty, resize & /quit)",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {ops_user, ops_scope} = create_user_with_scope!(unique_username("opsuser"))
      {web_peer, _peer_scope} = create_user_with_scope!(unique_username("webpeer"))

      daemon = TuiSshHelpers.start_ephemeral_ssh_daemon()
      {_key, client_dir} = TuiSshHelpers.register_ephemeral_ssh_key!(ops_scope, daemon.tmp_dir)

      # Step 1: Connect with xterm-kitty + 1000x640 pixel PTY
      ssh =
        TuiSshHelpers.connect_ssh_session(daemon.port, ops_user.username,
          client_dir: client_dir,
          term: ~c"xterm-kitty",
          width: 100,
          height: 32,
          pixel_width: 1000,
          pixel_height: 640
        )

      {:ok, _init} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes -> TuiSshHelpers.strip_ansi(bytes) =~ "Freechat" end,
          3_000
        )

      # Step 2: /nick, /status, /bell mentions, /create #ops
      ops_room_name = "ops#{System.unique_integer([:positive])}"
      :ok = TuiSshHelpers.send_ssh_input(ssh, "/nick Ops Lead\r")
      :ok = TuiSshHelpers.send_ssh_input(ssh, "/status On-call primary\r")
      :ok = TuiSshHelpers.send_ssh_input(ssh, "/bell mentions\r")
      :ok = TuiSshHelpers.send_ssh_input(ssh, "/create ##{ops_room_name}\r")

      wait_until(
        fn ->
          u = Accounts.get_user!(ops_user.id)
          rooms = Chat.list_sidebar_rooms(ops_scope)

          u.display_name == "Ops Lead" and
            Map.get(u, :status) == "On-call primary" and
            Map.get(u, :ssh_bell_mode) == :mentions and
            Enum.any?(rooms, &(&1.name == ops_room_name))
        end,
        3_000
      )

      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 200, 700)

      # Step 3: Web peer uploads PNG & @mentions ops_user in #general -> OSC 0 title + real standalone \a bell
      {:ok, peer_lv, _} = conn |> log_in_user(web_peer) |> live("/rooms/#{general.id}")
      png = ImageFixtures.valid_png(320, 240)

      monotonic_tick()

      WebHelpers.upload_and_send_images(
        peer_lv,
        [%{name: "ops_alert.png", content: png, type: "image/png"}],
        "Alert @#{ops_user.username} inspect latency spike"
      )

      {:ok, bell_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes ->
            Enum.any?(TuiSshHelpers.extract_osc0_titles(bytes), &(&1 =~ "(1)")) and
              TuiSshHelpers.count_standalone_bells(bytes) >= 1
          end,
          3_500
        )

      assert Enum.any?(TuiSshHelpers.extract_osc0_titles(bell_wire), &(&1 =~ "(1)"))
      assert TuiSshHelpers.count_standalone_bells(bell_wire) >= 1

      # Step 4: /bell off suppresses standalone bells even on @mention while OSC 0 still updates
      :ok = TuiSshHelpers.send_ssh_input(ssh, "/bell off\r")

      wait_until(fn ->
        Map.get(Accounts.get_user!(ops_user.id), :ssh_bell_mode) == :off
      end)

      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 200, 600)

      monotonic_tick()

      peer_lv
      |> form("#message-form", message: %{body: "Second ping @#{ops_user.username} muted"})
      |> render_submit()

      {:ok, muted_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes ->
            Enum.any?(TuiSshHelpers.extract_osc0_titles(bytes), &(&1 =~ "(2)"))
          end,
          3_000
        )

      muted_full = muted_wire <> TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 150, 300)
      assert Enum.any?(TuiSshHelpers.extract_osc0_titles(muted_full), &(&1 =~ "(2)"))
      assert TuiSshHelpers.count_standalone_bells(muted_full) == 0

      # Step 5: Switch to :halfblocks while still in imageless #ops so /join #general paints fresh halfblocks
      :ok = TuiSshHelpers.send_ssh_input(ssh, "/imgproto halfblocks\r")
      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 200, 600)

      :ok = TuiSshHelpers.send_ssh_input(ssh, "/join #general\r")

      {:ok, hb_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          &TuiSshHelpers.has_halfblocks?/1,
          3_500
        )

      assert TuiSshHelpers.has_halfblocks?(hb_wire)
      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 150, 400)

      :ok = TuiSshHelpers.send_ssh_input(ssh, "/view #1\r")

      {:ok, view_hb_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes ->
            TuiSshHelpers.strip_ansi(bytes) =~ "ops_alert.png" or
              TuiSshHelpers.has_halfblocks?(bytes)
          end,
          3_000
        )

      assert byte_size(view_hb_wire) > 0
      :ok = TuiSshHelpers.send_ssh_esc(ssh)
      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 150, 400)

      :ok = TuiSshHelpers.send_ssh_input(ssh, "/imgproto kitty\r")
      proto_wire = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 200, 600)

      :ok = TuiSshHelpers.send_ssh_input(ssh, "/view #1\r")

      {:ok, view_kitty_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes ->
            TuiSshHelpers.has_kitty_graphics?(bytes) or
              (TuiSshHelpers.has_kitty_graphics?(proto_wire) and
                 (String.contains?(bytes, <<0x10EEEE::utf8>>) or
                    TuiSshHelpers.strip_ansi(bytes) =~ "ops_alert.png"))
          end,
          4_000
        )

      assert TuiSshHelpers.has_kitty_graphics?(proto_wire <> view_kitty_wire)

      assert TuiSshHelpers.has_kitty_graphics?(view_kitty_wire) or
               String.contains?(view_kitty_wire, <<0x10EEEE::utf8>>) or
               TuiSshHelpers.strip_ansi(view_kitty_wire) =~ "ops_alert.png"

      :ok = TuiSshHelpers.send_ssh_esc(ssh)
      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 150, 400)

      # Post-shell narrow resize (72x24) redraws cleanly without disconnecting
      :ok = TuiSshHelpers.ssh_window_change(ssh, 72, 24, 720, 480)
      resize_wire = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 200, 800)
      assert byte_size(resize_wire) > 0

      # Clean exit via /quit
      :ok = TuiSshHelpers.send_ssh_input(ssh, "/quit\r")
      assert :ok = wait_for_ssh_close(ssh.conn, ssh.chan, 3_000)
    end

    test "T4.5: Cross-transport team moderation, multi-room unread triage & DM handoff (owner Web + member Web + on-call SSH)",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {owner, owner_scope} = create_user_with_scope!(unique_username("owner"))
      {member, member_scope} = create_user_with_scope!(unique_username("member"))
      {oncall, oncall_scope} = create_user_with_scope!(unique_username("oncall"))

      warroom =
        create_channel!(owner_scope, "war-#{System.unique_integer([:positive])}", kind: :private)

      {:ok, _r, _m} = Chat.invite_to_room(owner_scope, warroom.id, member.username)
      {:ok, _r, _o} = Chat.invite_to_room(owner_scope, warroom.id, oncall.username)

      # Seed baseline read message in #incident-warroom so "New messages" divider has prior history
      {:ok, _baseline} = Chat.send_message(owner_scope, warroom.id, "Warroom opened", :web)
      monotonic_tick()

      for scope <- [owner_scope, member_scope, oncall_scope],
          room <- [general, random, warroom] do
        :ok = Chat.mark_room_read(scope, room.id)
      end

      monotonic_tick()

      # Mount owner in #incident-warroom (Web), member in #incident-warroom (Web), oncall in #general (SSH TUI)
      {:ok, owner_lv, _} = conn |> log_in_user(owner) |> live("/rooms/#{warroom.id}")
      {:ok, member_lv, _} = build_conn() |> log_in_user(member) |> live("/rooms/#{warroom.id}")

      oncall_tui =
        TuiSshHelpers.start_headless_tui(
          user: oncall,
          width: 115,
          height: 32,
          initial_image_protocol: :halfblocks
        )

      # Step 1: Member posts multiline update + PNG in warroom AND 1 message in #random
      png = ImageFixtures.valid_png(16, 16)

      WebHelpers.upload_and_send_images(
        member_lv,
        [%{name: "sev1_trace.png", content: png, type: "image/png"}],
        "SEV-1 stack trace\nNeeds immediate triage"
      )

      monotonic_tick()
      {:ok, _} = Chat.send_message(member_scope, random.id, "FYI heads up in random", :web)

      {:ok, %{messages: war_msgs}} = Chat.list_messages_page(owner_scope, warroom.id)
      member_msg = Enum.find(war_msgs, &(&1.body == "SEV-1 stack trace\nNeeds immediate triage"))
      assert member_msg != nil
      assert [%{id: att_id}] = member_msg.attachments

      # Step 2: On-call engineer sees numeric unread badges in SSH sidebar, switches to private warroom -> "New messages" + inline image
      assert wait_until(fn ->
               screen = TuiSshHelpers.screen_text(oncall_tui)

               war_cell = sidebar_cell_for(screen, warroom.name)
               rand_cell = sidebar_cell_for(screen, "random")
               war_badge = if war_cell, do: String.replace(war_cell, warroom.name, ""), else: ""

               war_cell != nil and war_badge =~ "1" and rand_cell != nil and rand_cell =~ "1"
             end)

      :ok = TuiSshHelpers.switch_room_via_sidebar!(oncall_tui, warroom)

      war_screen =
        wait_until(
          fn ->
            s = TuiSshHelpers.screen_text(oncall_tui)

            if s =~ "New messages" and s =~ "SEV-1 stack trace" and
                 TuiSshHelpers.has_halfblocks?(s),
               do: s
          end,
          3_000
        )

      assert war_screen =~ "New messages"
      assert war_screen =~ "Needs immediate triage"

      # Step 3: On-call engineer uses :timeline pane to quick-react ('1') and reply ('r')
      reacted_emoji =
        Enum.find_value(1..3, fn _step ->
          TuiSshHelpers.press_key(oncall_tui, "tab")
          TuiSshHelpers.press_key(oncall_tui, "1")
          TuiSshHelpers.sync_tui(oncall_tui)

          {:ok, reloaded} = Chat.get_message(oncall_scope, member_msg.id)

          case Map.get(reloaded, :reaction_summaries, []) do
            [%{emoji: emoji, count: c} | _] when c >= 1 -> emoji
            _ -> nil
          end
        end)

      assert is_binary(reacted_emoji),
             "Expected on-call :timeline quick-react '1' to persist reaction on member_msg"

      # Still focused on :timeline -> press 'r' to start interactive reply and submit
      TuiSshHelpers.press_key(oncall_tui, "r")
      TuiSshHelpers.submit_line(oncall_tui, "On-call engineer triaging SEV-1")
      TuiSshHelpers.sync_tui(oncall_tui)

      oncall_reply =
        wait_until(fn ->
          {:ok, %{messages: msgs}} = Chat.list_messages_page(oncall_scope, warroom.id)
          Enum.find(msgs, &(&1.body == "On-call engineer triaging SEV-1"))
        end)

      assert oncall_reply.reply_to_id == member_msg.id

      # Step 4: On-call updates /nick & /status, then opens DM to owner -> Web browser_notify & (N) <title>
      TuiSshHelpers.submit_line(oncall_tui, "/nick On-Call Hero")
      TuiSshHelpers.submit_line(oncall_tui, "/status Triaging SEV-1")
      TuiSshHelpers.sync_tui(oncall_tui)

      assert Accounts.get_user!(oncall.id).display_name == "On-Call Hero"
      assert Map.get(Accounts.get_user!(oncall.id), :status) == "Triaging SEV-1"

      TuiSshHelpers.submit_line(oncall_tui, "/dm @#{owner.username}")
      TuiSshHelpers.sync_tui(oncall_tui)
      TuiSshHelpers.submit_line(oncall_tui, "Escalating SEV-1 directly to owner")
      TuiSshHelpers.sync_tui(oncall_tui)

      assert_push_event(owner_lv, "browser_notify", dm_payload, 2_000)
      dm_room_id = WebHelpers.payload_get(dm_payload, :room_id)
      assert is_binary(dm_room_id)

      assert wait_until(fn ->
               page_title(owner_lv) =~ "(2) ##{warroom.name}"
             end)

      # Step 5: Owner moderates member's message on Web (zero clickable invisible actions, cancel preserves, confirm deletes)
      WebHelpers.assert_no_wrapped_invisible_action_row!(render(owner_lv), member_msg.id)

      _ = WebHelpers.trigger_delete_button(owner_lv, member_msg.id)
      assert {:ok, _} = Chat.get_message(owner_scope, member_msg.id)
      _ = WebHelpers.cancel_delete_button(owner_lv, member_msg.id)

      assert {:ok, preserved} = Chat.get_message(owner_scope, member_msg.id)
      assert Enum.any?(preserved.reaction_summaries, &(&1.emoji == reacted_emoji))

      _ = WebHelpers.trigger_delete_button(owner_lv, member_msg.id)
      _ = WebHelpers.confirm_delete_button(owner_lv, member_msg.id)

      gone_resp =
        build_conn()
        |> log_in_user(owner)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert gone_resp.status == 404

      # Step 6: On-call returns to private warroom via sidebar -> sees deleted-parent reply; Owner catches up DM + #random -> 0 unread
      :ok = TuiSshHelpers.switch_room_via_sidebar!(oncall_tui, warroom)

      assert wait_until(fn ->
               s = TuiSshHelpers.timeline_text(oncall_tui)

               s =~ "On-call engineer triaging SEV-1" and
                 not String.contains?(s, "SEV-1 stack trace") and
                 Regex.match?(~r/deleted/i, s)
             end)

      owner_lv |> element("#sidebar-room-#{dm_room_id} a") |> render_click()
      assert render(owner_lv) =~ "Escalating SEV-1 directly to owner"

      assert wait_until(fn ->
               page_title(owner_lv) =~ "(1)"
             end)

      owner_lv |> element("#sidebar-room-#{random.id} a") |> render_click()

      assert wait_until(fn ->
               title = page_title(owner_lv)
               title =~ "#random" and not Regex.match?(~r/\(\d+\)/, title)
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

  defp sidebar_cell_for(screen, room_name) do
    screen
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      line
      |> String.split(["│", "┃", "║"])
      |> Enum.find(&String.contains?(&1, room_name))
    end)
  end

  defp wait_for_ssh_close(conn, chan, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_ssh_close(conn, chan, deadline)
  end

  defp do_wait_for_ssh_close(conn, chan, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      receive do
        {:ssh_cm, ^conn, {:data, ^chan, 0, chunk}} ->
          :ok = :ssh_connection.adjust_window(conn, chan, byte_size(chunk))
          do_wait_for_ssh_close(conn, chan, deadline)

        {:ssh_cm, ^conn, {:eof, ^chan}} ->
          :ok

        {:ssh_cm, ^conn, {:closed, ^chan}} ->
          :ok

        {:ssh_cm, ^conn, {:exit_status, ^chan, _status}} ->
          :ok
      after
        min(remaining, 100) ->
          do_wait_for_ssh_close(conn, chan, deadline)
      end
    end
  end
end
