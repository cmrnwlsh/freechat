Code.require_file("support/e2e_case.exs", __DIR__)

defmodule Freechat.E2E.Tier2SecurityMediaBoundariesTest do
  @moduledoc """
  Tier 2 (Boundary, Corner Case & Security) opaque-box E2E tests for FA-08
  (Image Sharing, Media Security, Upload Limits & CSP Regression Guards).
  """

  use Freechat.E2ECase, async: false

  alias Freechat.Chat
  alias Freechat.Chat.ImageValidator

  describe "FA-08: Media Security & Validation Boundaries" do
    test "T2-FA08.1: ImageValidator.validate/2 rejects SVG, BMP (despite NIF decode support), HTML polyglot, empty bytes, and corrupt PNG" do
      bmp = ImageFixtures.valid_bmp(4, 4)

      # Prove BMP is genuinely decodable by ExRatatui.Image NIF yet strictly rejected by ImageValidator
      assert {:ok, _nif_img} = ExRatatui.Image.new(bmp)
      assert {:error, :unsupported_format} = ImageValidator.validate(bmp)

      assert {:error, :unsupported_format} = ImageValidator.validate(ImageFixtures.valid_svg())

      assert {:error, :unsupported_format} =
               ImageValidator.validate(ImageFixtures.html_polyglot())

      assert {:error, :empty} = ImageValidator.validate(ImageFixtures.empty_bytes())
      assert {:error, :invalid_image} = ImageValidator.validate(ImageFixtures.corrupt_png())
    end

    test "T2-FA08.2: ImageValidator.validate/2 enforces dimension limits, default 5MB byte limit, and configurable :max_image_upload_bytes" do
      assert {:error, :dimensions_too_large} =
               ImageValidator.validate(ImageFixtures.oversized_dimensions_png(5_000, 5_000))

      assert {:error, :dimensions_too_large} =
               ImageValidator.validate(ImageFixtures.oversized_dimensions_png(4_097, 10))

      assert {:error, :dimensions_too_large} =
               ImageValidator.validate(ImageFixtures.oversized_dimensions_png(10, 4_097))

      oversized = ImageFixtures.oversized_bytes_png()
      assert byte_size(oversized) > 5_000_000
      assert {:error, :too_large} = ImageValidator.validate(oversized)

      # Dynamic app env override :max_image_upload_bytes must be honored
      put_app_env(:max_image_upload_bytes, 100)

      small_png = ImageFixtures.valid_png(1, 1)
      larger_png = ImageFixtures.oversized_bytes_png(250)

      assert byte_size(small_png) <= 100
      assert byte_size(larger_png) > 100

      assert {:error, :too_large} = ImageValidator.validate(larger_png)

      assert {:ok, %{content_type: "image/png", width: 1, height: 1}} =
               ImageValidator.validate(small_png)
    end

    test "T2-FA08.3: Chat.send_message/5 rejects empty/whitespace bodies without attachments and rejects invalid attachments transactionally" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      assert {:error, _} = Chat.send_message(alice_scope, general.id, "", :web, attachments: [])

      assert {:error, _} =
               Chat.send_message(alice_scope, general.id, "   \n\t ", :web, attachments: [])

      invalid_uploads = [
        [%{filename: "xss.svg", data: ImageFixtures.valid_svg()}],
        [%{filename: "bitmap.bmp", data: ImageFixtures.valid_bmp(4, 4)}],
        [%{filename: "broken.png", data: ImageFixtures.corrupt_png()}],
        # Mixed valid + invalid batch must roll back atomically (zero partial attachments/messages)
        [
          %{filename: "good.png", data: ImageFixtures.valid_png(4, 4)},
          %{filename: "bad.svg", data: ImageFixtures.valid_svg()}
        ]
      ]

      for attachments <- invalid_uploads do
        assert {:error, _} =
                 Chat.send_message(alice_scope, general.id, "Should not persist", :web,
                   attachments: attachments
                 )
      end

      assert {:ok, %{messages: []}} = Chat.list_messages_page(alice_scope, general.id)
    end

    test "T2-FA08.4: :image_upload rate limit blocks the 3rd upload while text-only messages use the :chat_message bucket" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      put_rate_limit(:image_upload, {2, 60_000})
      png = ImageFixtures.valid_png(4, 4)

      assert {:ok, _m1} =
               Chat.send_message(alice_scope, general.id, "img 1", :web,
                 attachments: [%{filename: "one.png", data: png}]
               )

      assert {:ok, _m2} =
               Chat.send_message(alice_scope, general.id, "img 2", :web,
                 attachments: [%{filename: "two.png", data: png}]
               )

      assert {:error, :rate_limited} =
               Chat.send_message(alice_scope, general.id, "img 3", :web,
                 attachments: [%{filename: "three.png", data: png}]
               )

      # Plain text message uses :chat_message bucket and still succeeds
      assert {:ok, %{body: "Text still works"}} =
               Chat.send_message(alice_scope, general.id, "Text still works", :web)
    end

    test "T2-FA08.5: GET /attachments/:id returns 401 plain text when unauthenticated (no 302 redirect) and immediately after DELETE /logout",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      png = ImageFixtures.valid_png(6, 6)

      {:ok, %{attachments: [%{id: att_id}]}} =
        Chat.send_message(alice_scope, general.id, "Private session test", :web,
          attachments: [%{filename: "secret.png", data: png}]
        )

      # 1. Unauthenticated request returns strict 401 plain text (never 302 HTML redirect)
      unauth_resp =
        conn
        |> put_req_header("accept", "image/png,image/webp,*/*;q=0.8")
        |> get("/attachments/#{att_id}")

      assert unauth_resp.status == 401
      assert get_resp_header(unauth_resp, "location") == []
      [unauth_ct | _] = get_resp_header(unauth_resp, "content-type")
      assert unauth_ct =~ "text/plain"
      refute unauth_resp.resp_body =~ "<html"
      refute unauth_resp.resp_body =~ "/login"

      # 2. Real HTTP POST /login grants 200 OK media access
      login_resp = WebHelpers.http_login(build_conn(), alice.username)
      assert login_resp.status == 302

      authed_resp =
        login_resp
        |> recycle()
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert authed_resp.status == 200
      assert authed_resp.resp_body == png

      # 3. DELETE /logout revokes session immediately -> 401 on post-logout and replayed cookie
      logout_resp = login_resp |> recycle() |> WebHelpers.http_logout()
      assert logout_resp.status in [200, 302]

      after_logout_resp =
        logout_resp
        |> recycle()
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert after_logout_resp.status == 401
      assert get_resp_header(after_logout_resp, "location") == []

      replayed_old_session_resp =
        login_resp
        |> recycle()
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert replayed_old_session_resp.status == 401
      assert get_resp_header(replayed_old_session_resp, "location") == []
    end

    test "T2-FA08.6: GET /attachments/:id returns 404 (never 403) for private-channel non-members, DM outsiders, unknown UUIDs, and malformed IDs" do
      ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))
      {outsider, outsider_scope} = create_user_with_scope!(unique_username("outsider"))

      private_room =
        create_channel!(alice_scope, "vault-#{System.unique_integer([:positive])}",
          kind: :private
        )

      dm_room = create_dm!(alice_scope, bob.username)
      png = ImageFixtures.valid_png(4, 4)

      {:ok, %{attachments: [%{id: private_att_id}]}} =
        Chat.send_message(alice_scope, private_room.id, "Vault image", :web,
          attachments: [%{filename: "vault.png", data: png}]
        )

      {:ok, %{attachments: [%{id: dm_att_id}]}} =
        Chat.send_message(alice_scope, dm_room.id, "DM image", :web,
          attachments: [%{filename: "dm.png", data: png}]
        )

      # Positive control: authorized member Alice receives 200 OK for both private and DM attachments
      for path <- ["/attachments/#{private_att_id}", "/attachments/#{dm_att_id}"] do
        member_resp =
          build_conn()
          |> log_in_user(alice)
          |> put_req_header("accept", "image/png,*/*")
          |> get(path)

        assert member_resp.status == 200
        assert member_resp.resp_body == png
      end

      # Domain-level authorization denial for non-member
      assert {:error, reason} = Chat.get_attachment_with_blob(outsider_scope, private_att_id)
      assert reason in [:unauthorized, :not_found]

      for path <- [
            "/attachments/#{private_att_id}",
            "/attachments/#{dm_att_id}",
            "/attachments/#{Ecto.UUID.generate()}",
            "/attachments/not-a-valid-uuid"
          ] do
        resp =
          build_conn()
          |> log_in_user(outsider)
          |> put_req_header("accept", "image/png,*/*")
          |> get(path)

        assert resp.status == 404,
               "Expected 404 (not 403 or 200) for #{path}, got status #{resp.status}"

        refute resp.resp_body == png
      end
    end

    test "T2-FA08.7: GET /attachments/:id honors non-HTML Accept headers and returns 404 after parent message deletion",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      png = ImageFixtures.valid_png(8, 4)

      {:ok, %{id: msg_id, attachments: [%{id: att_id}]}} =
        Chat.send_message(alice_scope, general.id, "Ephemeral media", :web,
          attachments: [%{filename: "ephemeral.png", data: png}]
        )

      # Strict image-only Accept header without text/html succeeds
      resp =
        conn
        |> log_in_user(bob)
        |> put_req_header("accept", "image/png,image/webp,*/*;q=0.8")
        |> get("/attachments/#{att_id}")

      assert resp.status == 200
      assert resp.resp_body == png

      strict_png_resp =
        build_conn()
        |> log_in_user(bob)
        |> put_req_header("accept", "image/png")
        |> get("/attachments/#{att_id}")

      assert strict_png_resp.status == 200
      assert strict_png_resp.resp_body == png

      # Deleting parent message cascades attachment removal -> 404
      assert {:ok, _} = Chat.delete_message(alice_scope, msg_id)

      after_delete =
        build_conn()
        |> log_in_user(alice)
        |> put_req_header("accept", "image/png,*/*")
        |> get("/attachments/#{att_id}")

      assert after_delete.status == 404
      assert {:error, :not_found} = Chat.get_attachment_with_blob(alice_scope, att_id)
    end

    test "T2-FA08.8: Web ChatLive LiveView upload enforces disallowed .svg, > 5MB size cap, and max_entries: 4 boundaries",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      # 1. Disallowed .svg file rejected with :not_accepted
      {:ok, lv1, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      svg_upload =
        WebHelpers.prepare_file_upload(lv1, [
          %{name: "vector.svg", content: ImageFixtures.valid_svg(), type: "image/svg+xml"}
        ])

      assert {:error, [[_, :not_accepted]]} = render_upload(svg_upload, "vector.svg")

      # 2. Oversized > 5MB PNG rejected with :too_large
      {:ok, lv2, _} = build_conn() |> log_in_user(alice) |> live("/rooms/#{general.id}")
      big_png = ImageFixtures.oversized_bytes_png(5_000_100)

      big_upload =
        WebHelpers.prepare_file_upload(lv2, [
          %{name: "huge.png", content: big_png, type: "image/png"}
        ])

      assert {:error, [[_, :too_large]]} = render_upload(big_upload, "huge.png")

      # 3. 5 files exceeding max_entries: 4 rejected (handles both auto_upload: true & false)
      {:ok, lv3, _} = build_conn() |> log_in_user(alice) |> live("/rooms/#{general.id}")
      tiny_png = ImageFixtures.valid_png(4, 4)

      five_entries =
        for i <- 1..5 do
          %{name: "batch_#{i}.png", content: tiny_png, type: "image/png"}
        end

      many_preflight = WebHelpers.prepare_file_upload(lv3, five_entries)

      case preflight_upload(many_preflight) do
        {:error, errors} ->
          assert Enum.any?(errors, &match?([_, :too_many_files], &1)),
                 "Expected :too_many_files in preflight errors, got: #{inspect(errors)}"

        {:ok, %{config: %{max_entries: max_entries}, entries: allowed_entries}} ->
          assert max_entries == 4
          assert map_size(allowed_entries) == 4
      end

      {:ok, lv4, _} = build_conn() |> log_in_user(alice) |> live("/rooms/#{general.id}")
      many_upload = WebHelpers.prepare_file_upload(lv4, five_entries)
      assert {:error, fifth_reason} = render_upload(many_upload, "batch_5.png")

      assert fifth_reason == :not_allowed or
               (is_list(fifth_reason) and
                  Enum.any?(fifth_reason, &match?([_, :too_many_files], &1))),
             "Expected 5th file upload to fail max_entries: 4, got: #{inspect(fifth_reason)}"

      assert {:ok, %{messages: []}} = Chat.list_messages_page(alice_scope, general.id)
    end

    test "T2-FA08.9: Web ChatLive rejects spoofed MIME/extension uploads (SVG and HTML disguised as .png) server-side with zero persisted rows",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      {:ok, lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")

      # Attack 1: SVG bytes disguised with .png extension and image/png MIME type
      WebHelpers.upload_and_send_images(
        lv,
        [%{name: "evil.png", content: ImageFixtures.valid_svg(), type: "image/png"}],
        "Spoofed SVG payload"
      )

      assert Process.alive?(lv.pid)
      assert {:ok, %{messages: []}} = Chat.list_messages_page(alice_scope, general.id)
      html1 = render(lv)
      refute timeline_html(html1) =~ "Spoofed SVG payload"
      refute html1 =~ "/attachments/"

      # Attack 2: HTML polyglot disguised with .png extension and image/png MIME type
      {:ok, lv2, _html} = build_conn() |> log_in_user(alice) |> live("/rooms/#{general.id}")

      WebHelpers.upload_and_send_images(
        lv2,
        [%{name: "polyglot.png", content: ImageFixtures.html_polyglot(), type: "image/png"}],
        "Spoofed HTML payload"
      )

      assert Process.alive?(lv2.pid)
      assert {:ok, %{messages: []}} = Chat.list_messages_page(alice_scope, general.id)
      html2 = render(lv2)
      refute timeline_html(html2) =~ "Spoofed HTML payload"
      refute html2 =~ "/attachments/"

      # Positive control: lv2 recovers cleanly and persists a legitimate PNG upload (anti-vacuity)
      valid_png = ImageFixtures.valid_png(8, 8)

      WebHelpers.upload_and_send_images(
        lv2,
        [%{name: "recovery.png", content: valid_png, type: "image/png"}],
        "Legitimate PNG after rejected attacks"
      )

      assert {:ok, %{messages: [persisted]}} = Chat.list_messages_page(alice_scope, general.id)
      assert persisted.body == "Legitimate PNG after rejected attacks"
      assert [%{id: att_id, content_type: "image/png"}] = persisted.attachments

      recovered_html = render(lv2)
      assert timeline_html(recovered_html) =~ "Legitimate PNG after rejected attacks"
      assert recovered_html =~ "/attachments/#{att_id}"
    end

    test "T2-FA08.10: CSP security regression guard across /login, /, and /settings preserves strict script-src, frame-ancestors, and referrer-policy",
         %{conn: conn} do
      ensure_default_rooms!()
      {alice, _alice_scope} = create_user_with_scope!(unique_username("alice"))

      responses = [
        {"/login", get(conn, "/login")},
        {"/", build_conn() |> log_in_user(alice) |> get("/")},
        {"/settings", build_conn() |> log_in_user(alice) |> get("/settings")}
      ]

      for {path, resp} <- responses do
        assert resp.status == 200, "Expected 200 OK on #{path}, got #{resp.status}"

        img_src = WebHelpers.extract_csp_directive(resp, "img-src")
        script_src = WebHelpers.extract_csp_directive(resp, "script-src")
        frame_ancestors = WebHelpers.extract_csp_directive(resp, "frame-ancestors")

        assert is_binary(img_src), "Expected img-src directive on #{path}"
        assert img_src =~ "'self'"
        assert img_src =~ "data:"
        assert img_src =~ "blob:"

        assert script_src == "'self'",
               "Expected strict script-src 'self' on #{path}, got: #{inspect(script_src)}"

        refute script_src =~ "unsafe-inline"
        refute script_src =~ "unsafe-eval"

        assert frame_ancestors == "'none'",
               "Expected strict frame-ancestors 'none' on #{path}, got: #{inspect(frame_ancestors)}"

        assert get_resp_header(resp, "referrer-policy") == ["strict-origin-when-cross-origin"]
      end
    end
  end

  defp timeline_html(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("#messages-timeline")
    |> Floki.raw_html()
  end
end
