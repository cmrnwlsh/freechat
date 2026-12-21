Code.require_file("support/e2e_case.exs", __DIR__)

defmodule Freechat.E2E.Tier1ImageSharingTest do
  @moduledoc """
  Tier 1 (Feature Coverage) opaque-box E2E tests for:
  - FA-08: Image Sharing across Domain (`ImageValidator`, `Chat`), HTTP (`GET /attachments/:id`, CSP `blob:`),
    Web `ChatLive` (LiveView uploads, empty caption, inline thumbnails, multi-image, Lightbox),
    Headless SSH TUI (inline `:halfblocks`, `/view [#N]` lightbox, `/imgproto`), and Live OTP `:ssh` protocol rendering.
  """

  use Freechat.E2ECase, async: false

  alias Freechat.Chat
  alias Freechat.Chat.ImageValidator

  describe "FA-08: Web + SSH Image Sharing" do
    test "FA-08.1: ImageValidator.validate/2 accepts genuine PNG, JPEG, GIF, and WebP binaries with accurate metadata" do
      cases = [
        {"image/png", ImageFixtures.valid_png(4, 4), 4, 4},
        {"image/jpeg", ImageFixtures.valid_jpeg(4, 4), 4, 4},
        {"image/gif", ImageFixtures.valid_gif(4, 4), 4, 4},
        {"image/webp", ImageFixtures.valid_webp(4, 4), 4, 4}
      ]

      for {expected_mime, bytes, expected_w, expected_h} <- cases do
        expected_size = byte_size(bytes)
        expected_sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

        assert {:ok,
                %{
                  content_type: ^expected_mime,
                  byte_size: ^expected_size,
                  width: ^expected_w,
                  height: ^expected_h,
                  sha256: ^expected_sha
                }} = ImageValidator.validate(bytes)
      end
    end

    test "FA-08.2: Chat.send_message/5 persists empty-caption image messages, omits binary blob from preloaded metadata, and serves blob via get_attachment_with_blob/2" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      png = ImageFixtures.valid_png(8, 6)
      png_size = byte_size(png)

      assert {:ok, msg} =
               Chat.send_message(alice_scope, general.id, "", :web,
                 attachments: [%{filename: "snapshot.png", data: png}]
               )

      assert msg.body == ""

      assert [
               %{
                 id: att_id,
                 filename: "snapshot.png",
                 content_type: "image/png",
                 byte_size: ^png_size,
                 width: 8,
                 height: 6
               } = att
             ] = msg.attachments

      refute Map.has_key?(att, :data),
             "MessageAttachment metadata preloaded on timeline messages must never carry raw binary blob data"

      refute match?(%{data: bin} when is_binary(bin), Map.get(att, :blob)),
             "MessageAttachment metadata preloaded on timeline messages must never preload binary :blob data"

      # Room member Bob can retrieve the attachment metadata + raw binary blob
      assert {:ok, %{id: ^att_id, content_type: "image/png"}, ^png} =
               Chat.get_attachment_with_blob(bob_scope, att_id)

      # Preloaded on list_messages_page/3 as well
      assert {:ok, %{messages: [reloaded]}} = Chat.list_messages_page(bob_scope, general.id)
      assert [%{id: ^att_id, filename: "snapshot.png"}] = reloaded.attachments
    end

    test "FA-08.3: Browser CSP header permits img-src 'self' data: blob: while keeping strict script-src and frame-ancestors",
         %{conn: conn} do
      ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))

      for resp <- [get(conn, "/login"), build_conn() |> log_in_user(alice) |> get("/")] do
        assert resp.status == 200
        img_src = WebHelpers.extract_csp_directive(resp, "img-src")
        script_src = WebHelpers.extract_csp_directive(resp, "script-src")
        frame_ancestors = WebHelpers.extract_csp_directive(resp, "frame-ancestors")

        assert is_binary(img_src)
        assert img_src =~ "'self'"
        assert img_src =~ "data:"
        assert img_src =~ "blob:"

        assert script_src == "'self'"
        assert frame_ancestors == "'none'"
        assert get_resp_header(resp, "referrer-policy") == ["strict-origin-when-cross-origin"]
      end
    end

    test "FA-08.4: GET /attachments/:id returns 200 OK with exact bytes, security headers, ETag, and 304 Not Modified on If-None-Match",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      png = ImageFixtures.valid_png(8, 8)

      {:ok, %{attachments: [%{id: att_id}]}} =
        Chat.send_message(alice_scope, general.id, "Attached PNG", :web,
          attachments: [%{filename: "diagram.png", data: png}]
        )

      resp =
        conn
        |> log_in_user(bob)
        |> put_req_header("accept", "image/png,image/webp,*/*;q=0.8")
        |> get("/attachments/#{att_id}")

      assert resp.status == 200
      assert resp.resp_body == png

      [content_type | _] = get_resp_header(resp, "content-type")
      assert String.starts_with?(content_type, "image/png")
      assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]

      [csp | _] = get_resp_header(resp, "content-security-policy")
      assert csp =~ "default-src 'none'"
      assert csp =~ "sandbox"

      [cache_control | _] = get_resp_header(resp, "cache-control")
      assert cache_control =~ "private"
      assert cache_control =~ "max-age=31536000"
      assert cache_control =~ "immutable"

      [disposition | _] = get_resp_header(resp, "content-disposition")
      assert disposition =~ "inline"
      assert disposition =~ "diagram.png"

      [etag | _] = get_resp_header(resp, "etag")
      assert is_binary(etag) and byte_size(etag) > 0

      # Conditional GET with matching ETag returns 304 Not Modified with empty body
      resp_304 =
        build_conn()
        |> log_in_user(bob)
        |> put_req_header("accept", "image/png,*/*")
        |> put_req_header("if-none-match", etag)
        |> get("/attachments/#{att_id}")

      assert resp_304.status == 304
      assert resp_304.resp_body == ""
    end

    test "FA-08.5: Web ChatLive uploads PNG (empty caption) and JPEG (with caption), renders inline thumbnails, and toggles Lightbox",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      # 1. Upload PNG with empty caption ""
      png = ImageFixtures.valid_png(8, 8)

      WebHelpers.upload_and_send_images(
        lv,
        [%{name: "captionless.png", content: png, type: "image/png"}],
        ""
      )

      {:ok, %{messages: [png_msg]}} = Chat.list_messages_page(alice_scope, general.id)
      assert png_msg.body == ""
      assert [%{id: png_att_id, content_type: "image/png"}] = png_msg.attachments

      msg_html = WebHelpers.find_message_html(render(lv), png_msg.id)
      assert msg_html =~ ~s(/attachments/#{png_att_id})

      # Open and close full-screen Lightbox (verified outside #messages-<id> via Floki)
      lightbox_html = WebHelpers.open_image_lightbox(lv, png_msg.id, png_att_id)

      outside_msg_open =
        lightbox_html
        |> Floki.parse_document!()
        |> Floki.filter_out("#messages-#{png_msg.id}")

      assert Floki.find(outside_msg_open, ~s(img[src="/attachments/#{png_att_id}"])) != [],
             "Expected open Lightbox outside #messages-#{png_msg.id} to render <img src=\"/attachments/#{png_att_id}\">"

      after_close_html = WebHelpers.close_image_lightbox(lv)

      outside_msg_closed =
        after_close_html
        |> Floki.parse_document!()
        |> Floki.filter_out("#messages-#{png_msg.id}")

      assert Floki.find(outside_msg_closed, ~s(img[src="/attachments/#{png_att_id}"])) == [],
             "Expected Lightbox image outside #messages-#{png_msg.id} to disappear after closing Lightbox"

      # 2. Upload JPEG with caption
      jpeg = ImageFixtures.valid_jpeg(4, 4)

      WebHelpers.upload_and_send_images(
        lv,
        [%{name: "sunset.jpg", content: jpeg, type: "image/jpeg"}],
        "Evening sunset"
      )

      {:ok, %{messages: msgs}} = Chat.list_messages_page(alice_scope, general.id)
      jpeg_msg = Enum.find(msgs, &(&1.body == "Evening sunset"))
      assert jpeg_msg != nil
      assert [%{id: jpeg_att_id, content_type: "image/jpeg"}] = jpeg_msg.attachments

      jpeg_html = WebHelpers.find_message_html(render(lv), jpeg_msg.id)
      assert jpeg_html =~ "Evening sunset"
      assert jpeg_html =~ ~s(/attachments/#{jpeg_att_id})
    end

    test "FA-08.6: Web ChatLive uploads multiple images (GIF + WebP) in one message and syncs inline images live to peers",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      {:ok, bob_lv, _html} = build_conn() |> log_in_user(bob) |> live("/rooms/#{general.id}")

      gif = ImageFixtures.valid_gif(4, 4)
      webp = ImageFixtures.valid_webp(4, 4)

      WebHelpers.upload_and_send_images(
        alice_lv,
        [
          %{name: "anim.gif", content: gif, type: "image/gif"},
          %{name: "modern.webp", content: webp, type: "image/webp"}
        ],
        "Two formats together"
      )

      {:ok, %{messages: [msg]}} = Chat.list_messages_page(alice_scope, general.id)
      assert length(msg.attachments) == 2

      att_ids = Enum.map(msg.attachments, & &1.id)
      content_types = Enum.map(msg.attachments, & &1.content_type) |> Enum.sort()
      assert content_types == ["image/gif", "image/webp"]

      # Both Alice and Bob see both inline image attachments live
      for lv <- [alice_lv, bob_lv] do
        rendered_msg =
          wait_until(fn ->
            h = WebHelpers.find_message_html(render(lv), msg.id)

            if h && Enum.all?(att_ids, &String.contains?(h, "/attachments/#{&1}")),
              do: h
          end)

        assert rendered_msg =~ "Two formats together"
      end
    end

    test "FA-08.7: SSH TUI renders inline :halfblocks images, opens /view [#N] lightbox, and switches /imgproto" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      png = ImageFixtures.valid_png(16, 16)

      {:ok, _msg} =
        Chat.send_message(alice_scope, general.id, "Check this inline image", :web,
          attachments: [%{filename: "inline_art.png", data: png}]
        )

      test_pid = self()

      bob_tui =
        TuiSshHelpers.start_headless_tui(
          user: bob,
          width: 110,
          height: 32,
          initial_image_protocol: :halfblocks,
          set_image_protocol_fn: fn proto ->
            send(test_pid, {:proto_switched, proto})
            :ok
          end
        )

      # Wait for async image cache decode + inline halfblock rendering
      inline_screen =
        wait_until(
          fn ->
            s = TuiSshHelpers.screen_text(bob_tui)
            if s =~ "inline_art.png" and TuiSshHelpers.has_halfblocks?(s), do: s
          end,
          3_000
        )

      assert inline_screen =~ "Check this inline image"
      assert TuiSshHelpers.has_halfblocks?(inline_screen)

      # /view #1 opens full-screen image lightbox popup (must visibly change screen)
      TuiSshHelpers.submit_line(bob_tui, "/view #1")
      TuiSshHelpers.sync_tui(bob_tui)

      lightbox_screen =
        wait_until(
          fn ->
            s = TuiSshHelpers.screen_text(bob_tui)

            if s != inline_screen and s =~ "inline_art.png" and TuiSshHelpers.has_halfblocks?(s),
              do: s
          end,
          2_000
        )

      assert lightbox_screen != inline_screen
      assert lightbox_screen =~ "inline_art.png"
      assert TuiSshHelpers.has_halfblocks?(lightbox_screen)

      # Esc closes the lightbox cleanly and restores the timeline view
      TuiSshHelpers.press_key(bob_tui, "esc")
      TuiSshHelpers.sync_tui(bob_tui)

      after_esc_screen = TuiSshHelpers.screen_text(bob_tui)
      assert after_esc_screen != lightbox_screen
      assert after_esc_screen =~ "Check this inline image"

      # /imgproto switches protocol and invokes set_image_protocol_fn
      TuiSshHelpers.submit_line(bob_tui, "/imgproto kitty")
      TuiSshHelpers.sync_tui(bob_tui)
      assert_receive {:proto_switched, :kitty}, 1_000

      TuiSshHelpers.submit_line(bob_tui, "/imgproto off")
      TuiSshHelpers.sync_tui(bob_tui)
      refute TuiSshHelpers.has_halfblocks?(TuiSshHelpers.screen_text(bob_tui))
    end

    test "FA-08.8: Live OTP SSH session renders inline halfblocks and Kitty graphics protocol escape sequences over PTY" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      png = ImageFixtures.valid_png(16, 16)

      {:ok, _msg} =
        Chat.send_message(alice_scope, general.id, "SSH live graphics showcase", :web,
          attachments: [%{filename: "ssh_showcase.png", data: png}]
        )

      daemon = TuiSshHelpers.start_ephemeral_ssh_daemon()
      {_key, client_dir} = TuiSshHelpers.register_ephemeral_ssh_key!(bob_scope, daemon.tmp_dir)

      # Connect with standard xterm-256color + pixel cell size -> renders safe inline halfblocks
      ssh =
        TuiSshHelpers.connect_ssh_session(daemon.port, bob.username,
          client_dir: client_dir,
          term: ~c"xterm-256color",
          width: 100,
          height: 32,
          pixel_width: 1000,
          pixel_height: 640
        )

      {:ok, halfblock_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes ->
            TuiSshHelpers.strip_ansi(bytes) =~ "ssh_showcase.png" and
              TuiSshHelpers.has_halfblocks?(bytes)
          end,
          4_000
        )

      assert TuiSshHelpers.has_halfblocks?(halfblock_wire)

      # Switch to Kitty protocol via /imgproto kitty and open full-screen /view lightbox
      _ = TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 150, 400)
      :ok = TuiSshHelpers.send_ssh_input(ssh, "/imgproto kitty\r")

      {:ok, proto_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          &TuiSshHelpers.has_kitty_graphics?/1,
          4_000
        )

      proto_wire = proto_wire <> TuiSshHelpers.collect_ssh_output(ssh.conn, ssh.chan, 100, 300)

      :ok = TuiSshHelpers.send_ssh_input(ssh, "/view #1\r")

      lightbox_title_re = ~r/[╭┌╔][^\n│╰╮┐╗]*ssh_showcase\.png/u

      {:ok, view_wire} =
        TuiSshHelpers.wait_for_ssh_output(
          ssh.conn,
          ssh.chan,
          fn bytes ->
            combined = proto_wire <> bytes

            TuiSshHelpers.has_kitty_graphics?(combined) and
              (TuiSshHelpers.has_kitty_graphics?(bytes) or
                 String.contains?(bytes, <<0x10EEEE::utf8>>)) and
              Regex.match?(lightbox_title_re, TuiSshHelpers.strip_ansi(bytes))
          end,
          4_000
        )

      assert TuiSshHelpers.has_kitty_graphics?(proto_wire <> view_wire)

      assert TuiSshHelpers.has_kitty_graphics?(view_wire) or
               String.contains?(view_wire, <<0x10EEEE::utf8>>)

      assert Regex.match?(lightbox_title_re, TuiSshHelpers.strip_ansi(view_wire))
    end
  end
end
