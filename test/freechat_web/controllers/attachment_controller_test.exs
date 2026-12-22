defmodule FreechatWeb.AttachmentControllerTest do
  use FreechatWeb.ConnCase, async: false

  import Ecto.Query

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.Chat.MessageAttachment
  alias Freechat.Repo

  @png_3x2_b64 """
  iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP8zwAFTDAGAwATKQED8NgHhAAAAABJRU5ErkJggg==
  """

  @jpeg_sof0_3x2_b64 """
  /9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIs
  IxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAACAAMBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcI
  CQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcY
  GRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKj
  pKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/ACv/2Q==
  """

  @gif89a_9x4_b64 """
  R0lGODlhCQAEAIEAAP8AAAAAAAAAAAAAACH5BAEAAAAALAAAAAAJAAQAAAgMAAEIHEiwoMGDCAMCADs=
  """

  @webp_vp8_3x2_b64 """
  UklGRjYAAABXRUJQVlA4ICoAAADwAQCdASoDAAIAAUAmJaACdLoB+AAETAAA/ttR//G7IVD7ef++9AbwMAA=
  """

  defp decode_b64(str), do: str |> String.replace(~r/\s+/, "") |> Base.decode64!()
  defp valid_png, do: decode_b64(@png_3x2_b64)
  defp valid_jpeg, do: decode_b64(@jpeg_sof0_3x2_b64)
  defp valid_gif, do: decode_b64(@gif89a_9x4_b64)
  defp valid_webp, do: decode_b64(@webp_vp8_3x2_b64)

  defp create_user!(username) do
    {:ok, user} = Accounts.register_user(%{username: username, password: "supersecretpassword"})
    user
  end

  defp upload_attachment!(user, room, filename, data) do
    {:ok, msg} =
      Chat.send_message(Scope.for_user(user), room.id, "", :web,
        attachments: [%{filename: filename, data: data}]
      )

    [attachment] = msg.attachments
    {msg, attachment}
  end

  setup do
    Chat.ensure_default_rooms!()
    alice = create_user!("alice")
    bob = create_user!("bob")
    general = Chat.list_sidebar_rooms(Scope.for_user(alice)) |> Enum.find(&(&1.name == "general"))
    %{alice: alice, bob: bob, general: general}
  end

  describe "unauthenticated access" do
    test "returns 401 plain text without redirect, flash, or return_to mutation", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "cat.png", valid_png())

      resp = get(conn, ~p"/attachments/#{att.id}")

      assert resp.status == 401
      assert resp.resp_body == "Unauthorized"
      assert response_content_type(resp, :text)
      assert get_resp_header(resp, "location") == []
      assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(resp, "cache-control") == ["no-store"]
      assert is_nil(get_session(resp, :user_return_to))
    end

    test "returns 401 before UUID or If-None-Match evaluation", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "cat.png", valid_png())

      bad_uuid_resp = get(conn, ~p"/attachments/not-a-uuid")
      assert bad_uuid_resp.status == 401
      assert get_resp_header(bad_uuid_resp, "location") == []

      wildcard_resp =
        conn
        |> put_req_header("if-none-match", "*")
        |> get(~p"/attachments/#{att.id}")

      assert wildcard_resp.status == 401
      assert get_resp_header(wildcard_resp, "location") == []

      matching_etag_resp =
        conn
        |> put_req_header("if-none-match", ~s("#{att.sha256}"))
        |> get(~p"/attachments/#{att.id}")

      assert matching_etag_resp.status == 401
    end

    test "rejects revoked session and replayed token after logout", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "secret.png", valid_png())

      post_conn =
        post(conn, ~p"/login", %{
          "user" => %{"username" => alice.username, "password" => "supersecretpassword"}
        })

      token = get_session(post_conn, :user_token)
      assert is_binary(token)

      ok_resp = post_conn |> recycle() |> get(~p"/attachments/#{att.id}")
      assert ok_resp.status == 200

      logout_conn = delete(post_conn, ~p"/logout")
      assert redirected_to(logout_conn) == ~p"/login"

      post_logout_resp = logout_conn |> recycle() |> get(~p"/attachments/#{att.id}")
      assert post_logout_resp.status == 401
      assert get_resp_header(post_logout_resp, "location") == []

      replayed_resp =
        build_conn()
        |> init_test_session(%{user_token: token})
        |> get(~p"/attachments/#{att.id}")

      assert replayed_resp.status == 401
      assert get_resp_header(replayed_resp, "location") == []
    end

    test "supports remember-me cookie authentication and revokes it on logout", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "cookie.png", valid_png())

      post_conn =
        post(conn, ~p"/login", %{
          "user" => %{
            "username" => alice.username,
            "password" => "supersecretpassword",
            "remember_me" => "true"
          }
        })

      remember_cookie = post_conn.resp_cookies["_freechat_web_remember_me"].value
      assert is_binary(remember_cookie)

      cookie_conn =
        build_conn()
        |> put_req_cookie("_freechat_web_remember_me", remember_cookie)
        |> get(~p"/attachments/#{att.id}")

      assert cookie_conn.status == 200
      assert cookie_conn.resp_body == valid_png()

      logout_conn = delete(post_conn, ~p"/logout")
      assert logout_conn.resp_cookies["_freechat_web_remember_me"].max_age == 0

      after_logout =
        logout_conn
        |> recycle()
        |> get(~p"/attachments/#{att.id}")

      assert after_logout.status == 401

      replayed_cookie_resp =
        build_conn()
        |> put_req_cookie("_freechat_web_remember_me", remember_cookie)
        |> get(~p"/attachments/#{att.id}")

      assert replayed_cookie_resp.status == 401
    end
  end

  describe "authorized member access" do
    test "serves PNG, JPEG, GIF, and WebP bytes with strict media headers", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      formats = [
        {"photo.png", valid_png(), "image/png"},
        {"pic.jpg", valid_jpeg(), "image/jpeg"},
        {"anim.gif", valid_gif(), "image/gif"},
        {"snap.webp", valid_webp(), "image/webp"}
      ]

      authed_conn = log_in_user(conn, alice)

      for {filename, bytes, mime} <- formats do
        {_msg, att} = upload_attachment!(alice, general, filename, bytes)
        resp = get(authed_conn, ~p"/attachments/#{att.id}")

        assert resp.status == 200
        assert resp.resp_body == bytes
        assert get_resp_header(resp, "content-type") == [mime]
        assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]

        assert get_resp_header(resp, "content-security-policy") == [
                 "default-src 'none'; frame-ancestors 'none'; sandbox"
               ]

        assert get_resp_header(resp, "etag") == [~s("#{att.sha256}")]
        assert get_resp_header(resp, "cache-control") == ["private, no-cache"]

        assert get_resp_header(resp, "content-disposition") == [
                 ~s(inline; filename="#{filename}")
               ]
      end
    end

    test "accepts non-HTML Accept headers without returning 406", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "cat.png", valid_png())
      authed_conn = log_in_user(conn, alice)

      accept_headers = [
        "image/png",
        "image/*",
        "*/*",
        "image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8",
        "application/octet-stream"
      ]

      for accept <- accept_headers do
        resp =
          authed_conn
          |> put_req_header("accept", accept)
          |> get(~p"/attachments/#{att.id}")

        assert resp.status == 200
        assert resp.resp_body == valid_png()
      end
    end

    test "supports HEAD requests with empty body and matching headers", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "head.png", valid_png())

      resp = conn |> log_in_user(alice) |> head(~p"/attachments/#{att.id}")

      assert resp.status == 200
      assert resp.resp_body == ""
      assert get_resp_header(resp, "content-type") == ["image/png"]
      assert get_resp_header(resp, "etag") == [~s("#{att.sha256}")]
      assert get_resp_header(resp, "cache-control") == ["private, no-cache"]
      assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]

      assert get_resp_header(resp, "content-security-policy") == [
               "default-src 'none'; frame-ancestors 'none'; sandbox"
             ]
    end

    test "does not consume pending session flash on concurrent media fetch", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "flash.png", valid_png())

      conn_with_flash =
        conn
        |> log_in_user(alice)
        |> put_session("phoenix_flash", %{"info" => "Keep this banner"})

      media_resp = get(conn_with_flash, ~p"/attachments/#{att.id}")
      assert media_resp.status == 200
      assert get_session(media_resp, "phoenix_flash") == %{"info" => "Keep this banner"}
    end

    test "uses sandboxed CSP on attachments while browser HTML routes keep img-src blob:", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "csp.png", valid_png())
      authed_conn = log_in_user(conn, alice)

      html_resp = get(authed_conn, ~p"/settings")
      [html_csp] = get_resp_header(html_resp, "content-security-policy")
      assert html_csp =~ "img-src 'self' data: blob:"
      assert html_csp =~ "script-src 'self'"
      assert html_csp =~ "frame-ancestors 'none'"

      media_resp = get(authed_conn, ~p"/attachments/#{att.id}")

      assert get_resp_header(media_resp, "content-security-policy") == [
               "default-src 'none'; frame-ancestors 'none'; sandbox"
             ]
    end
  end

  describe "authorization and zero existence leak" do
    test "returns identical 404 for private non-member, unknown UUID, and malformed UUID", %{
      conn: conn,
      alice: alice,
      bob: bob
    } do
      {:ok, vault} = Chat.create_channel(Scope.for_user(alice), %{name: "vault", kind: :private})
      {_msg, att} = upload_attachment!(alice, vault, "vault.png", valid_png())

      bob_conn = log_in_user(conn, bob)

      non_member_resp = get(bob_conn, ~p"/attachments/#{att.id}")
      unknown_resp = get(bob_conn, ~p"/attachments/#{Ecto.UUID.generate()}")
      malformed_resp = get(bob_conn, ~p"/attachments/not-a-uuid")

      for resp <- [non_member_resp, unknown_resp, malformed_resp] do
        assert resp.status == 404
        assert resp.resp_body == "Not found"
        assert response_content_type(resp, :text)
        assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]
        assert get_resp_header(resp, "cache-control") == ["no-store"]
      end

      wildcard_non_member =
        bob_conn
        |> put_req_header("if-none-match", "*")
        |> get(~p"/attachments/#{att.id}")

      assert wildcard_non_member.status == 404

      etag_non_member =
        bob_conn
        |> put_req_header("if-none-match", ~s("#{att.sha256}"))
        |> get(~p"/attachments/#{att.id}")

      assert etag_non_member.status == 404

      wildcard_unknown =
        bob_conn
        |> put_req_header("if-none-match", "*")
        |> get(~p"/attachments/#{Ecto.UUID.generate()}")

      assert wildcard_unknown.status == 404
    end

    test "enforces public room membership join and leave lifecycle", %{
      conn: conn,
      alice: alice,
      bob: bob
    } do
      {:ok, eng} = Chat.create_channel(Scope.for_user(alice), %{name: "eng", kind: :public})
      {_msg, att} = upload_attachment!(alice, eng, "arch.png", valid_png())

      bob_conn = log_in_user(conn, bob)
      assert get(bob_conn, ~p"/attachments/#{att.id}").status == 404

      {:ok, _room} = Chat.join_public_room(Scope.for_user(bob), "eng")
      assert get(bob_conn, ~p"/attachments/#{att.id}").status == 200

      :ok = Chat.leave_room(Scope.for_user(bob), eng.id)
      assert get(bob_conn, ~p"/attachments/#{att.id}").status == 404
    end

    test "restricts DM attachments to participants only", %{
      conn: conn,
      alice: alice,
      bob: bob
    } do
      carol = create_user!("carol")
      {:ok, dm} = Chat.get_or_create_dm(Scope.for_user(alice), bob.username)
      {_msg, att} = upload_attachment!(alice, dm, "dm.png", valid_png())

      bob_resp = conn |> log_in_user(bob) |> get(~p"/attachments/#{att.id}")
      carol_resp = conn |> log_in_user(carol) |> get(~p"/attachments/#{att.id}")

      assert bob_resp.status == 200
      assert carol_resp.status == 404
    end

    test "returns 404 once the parent message is deleted", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {msg, att} = upload_attachment!(alice, general, "temp.png", valid_png())
      alice_conn = log_in_user(conn, alice)

      assert get(alice_conn, ~p"/attachments/#{att.id}").status == 200

      {:ok, _deleted} = Chat.delete_message(Scope.for_user(alice), msg.id)
      assert get(alice_conn, ~p"/attachments/#{att.id}").status == 404
    end
  end

  describe "conditional If-None-Match caching" do
    test "returns 304 for matching strong, weak, list, wildcard, and repeated headers", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "cached.png", valid_png())
      authed_conn = log_in_user(conn, alice)

      matching_headers = [
        ~s("#{att.sha256}"),
        ~s(W/"#{att.sha256}"),
        ~s("0000", W/"#{att.sha256}", "ffff"),
        ~s("a,b", "#{att.sha256}"),
        "*",
        " * "
      ]

      for header <- matching_headers do
        resp =
          authed_conn
          |> put_req_header("if-none-match", header)
          |> get(~p"/attachments/#{att.id}")

        assert resp.status == 304
        assert resp.resp_body == ""
        assert get_resp_header(resp, "etag") == [~s("#{att.sha256}")]
        assert get_resp_header(resp, "cache-control") == ["private, no-cache"]
        assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]

        assert get_resp_header(resp, "content-security-policy") == [
                 "default-src 'none'; frame-ancestors 'none'; sandbox"
               ]
      end

      multi_header_conn = %{
        authed_conn
        | req_headers: [
            {"if-none-match", ~s("other")},
            {"if-none-match", ~s("#{att.sha256}")}
          ]
      }

      multi_resp = get(multi_header_conn, ~p"/attachments/#{att.id}")
      assert multi_resp.status == 304
      assert multi_resp.resp_body == ""
    end

    test "returns 200 without crashing on non-matching, malformed, or trap If-None-Match", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "miss.png", valid_png())
      authed_conn = log_in_user(conn, alice)

      non_matching_headers = [
        ~s("#{String.duplicate("0", 64)}"),
        ~s(w/"#{att.sha256}"),
        ~s(W/ "#{att.sha256}"),
        ~s("*"),
        ~s("foo, *, bar"),
        ~s("foo", *, "bar"),
        att.sha256,
        ~s("#{att.sha256}),
        ~s("#{att.sha256}" trailing),
        "",
        "   ",
        "W/",
        <<0xFF, 0xFE>>
      ]

      for header <- non_matching_headers do
        resp =
          authed_conn
          |> put_req_header("if-none-match", header)
          |> get(~p"/attachments/#{att.id}")

        assert resp.status == 200
        assert resp.resp_body == valid_png()
      end
    end
  end

  describe "Content-Disposition and defensive sanitization" do
    test "formats ASCII, spaces, traversal/control chars, and RFC 5987 UTF-8 filenames safely", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      authed_conn = log_in_user(conn, alice)

      cases = [
        {"cat.png", valid_png(), ~s(inline; filename="cat.png")},
        {"Screenshot 2026.png", valid_png(), ~s(inline; filename="Screenshot 2026.png")},
        {"café.png", valid_png(),
         ~s(inline; filename="cafe.png"; filename*=UTF-8''caf%C3%A9.png)},
        {"写真.png", valid_png(),
         ~s(inline; filename="image.png"; filename*=UTF-8''%E5%86%99%E7%9C%9F.png)},
        {"café_写真.webp", valid_webp(),
         ~s(inline; filename="cafe_.webp"; filename*=UTF-8''caf%C3%A9_%E5%86%99%E7%9C%9F.webp)},
        {"100% café.png", valid_png(),
         ~s(inline; filename="100% cafe.png"; filename*=UTF-8''100%25%20caf%C3%A9.png)}
      ]

      for {filename, bytes, expected_cd} <- cases do
        {_msg, att} = upload_attachment!(alice, general, filename, bytes)
        resp = get(authed_conn, ~p"/attachments/#{att.id}")

        assert resp.status == 200
        [cd] = get_resp_header(resp, "content-disposition")
        assert cd == expected_cd
        assert Enum.all?(String.to_charlist(cd), &(&1 in 0x20..0x7E))
      end

      {_msg, evil_att} =
        upload_attachment!(alice, general, "../../evil\"\r\n;x=1.png", valid_png())

      evil_resp = get(authed_conn, ~p"/attachments/#{evil_att.id}")
      assert evil_resp.status == 200
      [evil_cd] = get_resp_header(evil_resp, "content-disposition")
      assert String.starts_with?(evil_cd, ~s(inline; filename="))
      refute evil_cd =~ "\r"
      refute evil_cd =~ "\n"
      refute evil_cd =~ ".."
      assert Enum.all?(String.to_charlist(evil_cd), &(&1 in 0x20..0x7E))
    end

    test "defensively sanitizes tampered DB filename and untrusted content_type", %{
      conn: conn,
      alice: alice,
      general: general
    } do
      {_msg, att} = upload_attachment!(alice, general, "normal.png", valid_png())

      Repo.update_all(
        from(a in MessageAttachment, where: a.id == ^att.id),
        set: [
          filename: "evil\"\r\nX-Injected: yes;\\bad.png",
          content_type: "text/html"
        ]
      )

      resp = conn |> log_in_user(alice) |> get(~p"/attachments/#{att.id}")

      assert resp.status == 200
      assert get_resp_header(resp, "content-type") == ["application/octet-stream"]
      assert get_resp_header(resp, "x-injected") == []

      [cd] = get_resp_header(resp, "content-disposition")
      assert String.starts_with?(cd, ~s(attachment; filename="))
      refute cd =~ "\r"
      refute cd =~ "\n"
      assert Enum.all?(String.to_charlist(cd), &(&1 in 0x20..0x7E))
    end

    test "conditional 304 skips attachment_blobs query and responses emit Cross-Origin-Resource-Policy: same-origin (T5-W9)",
         %{conn: conn, alice: alice, general: general} do
      {_msg, att} = upload_attachment!(alice, general, "zero_blob.png", valid_png())
      authed_conn = log_in_user(conn, alice)

      handler_id = {:t5_att_blob_spy, make_ref()}
      parent = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:freechat, :repo, :query],
          fn _ev, _meas, meta, pid -> send(pid, {:sql, meta.query}) end,
          parent
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      # 1. Conditional 304 hits metadata only — ZERO SQL queries touching attachment_blobs
      resp_304 =
        authed_conn
        |> put_req_header("if-none-match", ~s("#{att.sha256}"))
        |> get(~p"/attachments/#{att.id}")

      assert resp_304.status == 304
      assert resp_304.resp_body == ""
      assert get_resp_header(resp_304, "cross-origin-resource-policy") == ["same-origin"]

      queries_304 = collect_sql_queries([])
      refute Enum.any?(queries_304, &String.contains?(&1, "attachment_blobs"))

      # 2. Mismatched If-None-Match falls back to 200 with blob & CORP: same-origin
      resp_200 =
        authed_conn
        |> put_req_header("if-none-match", ~s("#{String.duplicate("0", 64)}"))
        |> get(~p"/attachments/#{att.id}")

      assert resp_200.status == 200
      assert resp_200.resp_body == valid_png()
      assert get_resp_header(resp_200, "cross-origin-resource-policy") == ["same-origin"]

      queries_200 = collect_sql_queries([])
      assert Enum.any?(queries_200, &String.contains?(&1, "attachment_blobs"))
    end
  end

  defp collect_sql_queries(acc) do
    receive do
      {:sql, query} -> collect_sql_queries([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
