defmodule FreechatWeb.UserSessionControllerTest do
  use FreechatWeb.ConnCase, async: false

  alias Freechat.Accounts

  setup do
    {:ok, user} = Accounts.register_user(%{username: "alice", password: "supersecretpassword"})
    %{user: user}
  end

  test "logs in and logs out via session controller and serves /healthz", %{
    conn: conn,
    user: user
  } do
    health_conn = get(conn, ~p"/healthz")

    assert %{"status" => "ok", "db_mode" => "single", "db_healthy" => true} =
             json_response(health_conn, 200)

    post_conn =
      post(conn, ~p"/login", %{
        "user" => %{"username" => user.username, "password" => "supersecretpassword"}
      })

    assert redirected_to(post_conn) == ~p"/"
    assert get_session(post_conn, :user_token)

    logged_in_conn = get(post_conn, ~p"/")
    assert html_response(logged_in_conn, 200) =~ "@alice"

    logout_conn = delete(post_conn, ~p"/logout")
    assert redirected_to(logout_conn) == ~p"/login"
    refute get_session(logout_conn, :user_token)
  end

  test "rejects invalid credentials on login", %{conn: conn} do
    conn =
      post(conn, ~p"/login", %{
        "user" => %{"username" => "alice", "password" => "wrongpassword"}
      })

    assert redirected_to(conn) == ~p"/login"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Invalid username or password"
  end

  test "sets strict Content-Security-Policy and Referrer-Policy headers on browser routes", %{
    conn: conn,
    user: user
  } do
    for resp_conn <- [get(conn, ~p"/login"), conn |> log_in_user(user) |> get(~p"/settings")] do
      [csp] = get_resp_header(resp_conn, "content-security-policy")
      [referrer] = get_resp_header(resp_conn, "referrer-policy")

      assert csp =~ "default-src 'self'"
      assert csp =~ "img-src 'self' data: blob:"
      assert csp =~ "style-src 'self' 'unsafe-inline'"
      assert csp =~ "script-src 'self'"
      assert csp =~ "connect-src 'self' ws: wss:"
      assert csp =~ "frame-src 'self'"
      assert csp =~ "frame-ancestors 'none'"
      assert csp =~ "base-uri 'self'"
      assert csp =~ "form-action 'self'"
      assert referrer == "strict-origin-when-cross-origin"

      refute csp =~ "unsafe-eval"
      refute Regex.match?(~r/script-src[^;]*(?:unsafe-inline|blob:|data:)/, csp)
      refute Regex.match?(~r/default-src[^;]*(?:blob:|data:|unsafe-)/, csp)
    end
  end

  test "re-login revokes prior session token, disconnects prior live_socket_id, and clears stale remember_me cookie (T5-W1)",
       %{conn: conn, user: user} do
    {:ok, bob} =
      Accounts.register_user(%{username: "bob_relogin", password: "supersecretpassword"})

    # Log in as Alice with remember_me=true
    alice_conn =
      post(conn, ~p"/login", %{
        "user" => %{
          "username" => user.username,
          "password" => "supersecretpassword",
          "remember_me" => "true"
        }
      })

    old_token = get_session(alice_conn, :user_token)
    old_socket_id = get_session(alice_conn, :live_socket_id)
    assert is_binary(old_token)
    assert is_binary(old_socket_id)
    assert alice_conn.resp_cookies["_freechat_web_remember_me"].value

    :ok = Phoenix.PubSub.subscribe(Freechat.PubSub, old_socket_id)

    # Re-login via POST /login as Bob without remember_me
    relogin_conn =
      alice_conn
      |> recycle()
      |> post(~p"/login", %{
        "user" => %{"username" => bob.username, "password" => "supersecretpassword"}
      })

    assert redirected_to(relogin_conn) == ~p"/"
    assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"}
    assert Accounts.get_user_by_session_token(old_token) == nil
    assert relogin_conn.resp_cookies["_freechat_web_remember_me"].max_age == 0
  end

  test "revoked and tampered remember_me cookies are cleared without writing session cookies (T5-W2)",
       %{conn: conn, user: user} do
    login_conn =
      post(conn, ~p"/login", %{
        "user" => %{
          "username" => user.username,
          "password" => "supersecretpassword",
          "remember_me" => "true"
        }
      })

    token = get_session(login_conn, :user_token)
    remember_cookie = login_conn.resp_cookies["_freechat_web_remember_me"].value
    assert is_binary(remember_cookie)

    # Revoke token in DB, then hit /attachments/:id with ONLY the revoked remember_me cookie
    :ok = Accounts.delete_user_session_token(token)

    revoked_resp =
      build_conn()
      |> put_req_cookie("_freechat_web_remember_me", remember_cookie)
      |> get(~p"/attachments/#{Ecto.UUID.generate()}")

    assert revoked_resp.status == 401
    assert revoked_resp.resp_cookies["_freechat_web_remember_me"].max_age == 0
    refute Map.has_key?(revoked_resp.resp_cookies, "_freechat_key")
    refute get_session(revoked_resp, :user_token)

    # Tampered remember_me cookie is also cleared without writing session
    tampered_resp =
      build_conn()
      |> put_req_cookie("_freechat_web_remember_me", "tampered.invalid.cookie")
      |> get(~p"/attachments/#{Ecto.UUID.generate()}")

    assert tampered_resp.status == 401
    assert tampered_resp.resp_cookies["_freechat_web_remember_me"].max_age == 0
    refute Map.has_key?(tampered_resp.resp_cookies, "_freechat_key")
    refute get_session(tampered_resp, :user_token)
  end

  test "POST /login handles malformed, non-map, and invalid-UTF-8 payloads without 500 and enforces IP rate limit (T5-W11)" do
    malformed_payloads = [
      %{},
      %{"user" => "not-a-map"},
      %{"user" => nil},
      %{"user" => %{"username" => 123, "password" => "pw"}},
      %{"user" => %{"username" => ["a"], "password" => "pw"}},
      %{"user" => %{"username" => <<0xFF, 0xFE>>, "password" => "pw"}},
      %{"user" => %{"username" => "alice", "password" => <<0xFF, 0xFE>>}}
    ]

    for payload <- malformed_payloads do
      resp = post(build_conn(), ~p"/login", payload)
      assert redirected_to(resp) == ~p"/login"
      assert Phoenix.Flash.get(resp.assigns.flash, :error) == "Invalid username or password"
      flashed_user = Phoenix.Flash.get(resp.assigns.flash, :username)
      assert is_binary(flashed_user) and String.valid?(flashed_user)
    end

    # Malformed payloads still count against :web_login_ip
    prev = Application.get_env(:freechat, :rate_limits, [])

    on_exit(fn ->
      Application.put_env(:freechat, :rate_limits, prev)
      Freechat.RateLimiter.reset!()
    end)

    Application.put_env(:freechat, :rate_limits, Keyword.put(prev, :web_login_ip, {2, 60_000}))
    Freechat.RateLimiter.reset!()

    _ = post(build_conn(), ~p"/login", %{})
    _ = post(build_conn(), ~p"/login", %{"user" => "bad"})
    limited = post(build_conn(), ~p"/login", %{})
    assert redirected_to(limited) == ~p"/login"
    assert Phoenix.Flash.get(limited.assigns.flash, :error) =~ "Too many login attempts"
  end
end
