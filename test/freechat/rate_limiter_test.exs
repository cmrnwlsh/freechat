defmodule Freechat.RateLimiterTest do
  use FreechatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.RateLimiter
  alias Freechat.SSH.Authenticator

  defp put_rate_limit(action, {limit, window_ms}) do
    prev = Application.get_env(:freechat, :rate_limits, [])
    Application.put_env(:freechat, :rate_limits, Keyword.put(prev, action, {limit, window_ms}))

    on_exit(fn ->
      Application.put_env(:freechat, :rate_limits, prev)
    end)
  end

  defp create_user!(username) do
    {:ok, user} =
      Accounts.register_user(%{
        username: username,
        display_name: String.capitalize(username),
        password: "supersecretpassword"
      })

    user
  end

  test "enforces fixed-window limits, isolates subjects, resets, and sweeps expired entries" do
    assert :ok = RateLimiter.check_rate(:test_bucket, "ip-1", limit: 2, window_ms: 60_000)
    assert :ok = RateLimiter.check_rate(:test_bucket, "ip-1", limit: 2, window_ms: 60_000)

    assert {:error, :rate_limited} =
             RateLimiter.check_rate(:test_bucket, "ip-1", limit: 2, window_ms: 60_000)

    assert :ok = RateLimiter.check_rate(:test_bucket, "ip-2", limit: 2, window_ms: 60_000)

    assert RateLimiter.sweep_expired(System.monotonic_time(:millisecond) + 120_000) >= 2
    assert :ok = RateLimiter.check_rate(:test_bucket, "ip-1", limit: 2, window_ms: 60_000)

    :ok = RateLimiter.reset!()
    assert :ok = RateLimiter.check_rate(:test_bucket, "ip-1", limit: 2, window_ms: 60_000)
  end

  test "throttles Chat.send_message/4 and surfaces friendly ChatLive flash" do
    put_rate_limit(:chat_message, {2, 60_000})
    [general, _random] = Chat.ensure_default_rooms!()
    alice = create_user!("alice_burst")
    scope = Scope.for_user(alice)

    {:ok, lv, _html} =
      build_conn()
      |> log_in_user(alice)
      |> live(~p"/")

    assert {:ok, _} = Chat.send_message(scope, general.id, "msg-1", :ssh)
    assert {:ok, _} = Chat.send_message(scope, general.id, "msg-2", :ssh)
    assert {:error, :rate_limited} = Chat.send_message(scope, general.id, "msg-3", :ssh)

    lv |> form("#message-form", message: %{body: "msg-4"}) |> render_submit()
    assert render(lv) =~ "sending messages too fast"
  end

  test "throttles SSH password verification after repeated attempts" do
    put_rate_limit(:ssh_auth, {2, 60_000})
    _user = create_user!("ssh_target")

    refute Authenticator.verify_password(~c"ssh_target", ~c"wrongpassword1")
    refute Authenticator.verify_password(~c"ssh_target", ~c"wrongpassword2")

    # Even valid password is rejected once rate limit is hit
    refute Authenticator.verify_password(~c"ssh_target", ~c"supersecretpassword")

    # Different username stays unaffected
    _other = create_user!("ssh_other")
    assert Authenticator.verify_password(~c"ssh_other", ~c"supersecretpassword")
  end

  test "throttles web login attempts and web registration form submissions", %{conn: conn} do
    put_rate_limit(:web_login, {2, 60_000})
    put_rate_limit(:web_register, {2, 60_000})

    user = create_user!("login_victim")

    conn1 =
      post(conn, ~p"/login", user: %{username: user.username, password: "wrongpassword1"})

    assert Phoenix.Flash.get(conn1.assigns.flash, :error) =~ "Invalid username or password"

    conn2 =
      post(build_conn(), ~p"/login", user: %{username: user.username, password: "wrongpassword2"})

    assert Phoenix.Flash.get(conn2.assigns.flash, :error) =~ "Invalid username or password"

    conn3 =
      post(build_conn(), ~p"/login",
        user: %{username: user.username, password: "supersecretpassword"}
      )

    assert Phoenix.Flash.get(conn3.assigns.flash, :error) =~ "Too many login attempts"

    {:ok, reg_lv, _html} = live(build_conn(), ~p"/register")

    reg_lv
    |> form("#registration_form", user: %{username: "reg1", password: "short"})
    |> render_submit()

    reg_lv
    |> form("#registration_form", user: %{username: "reg2", password: "short"})
    |> render_submit()

    reg_lv
    |> form("#registration_form",
      user: %{username: "reg3_valid", password: "supersecretpassword"}
    )
    |> render_submit()

    assert render(reg_lv) =~ "Too many registration attempts"
  end

  test "verify_password/4 enforces max_auth_tries, per-IP, and global SSH rate limits" do
    prev_ssh = Application.get_env(:freechat, :ssh, [])
    on_exit(fn -> Application.put_env(:freechat, :ssh, prev_ssh) end)

    _alice = create_user!("ssh_ip_alice")
    _bob = create_user!("ssh_ip_bob")

    # 1. Per-connection max_auth_tries disconnects once exhausted
    Application.put_env(:freechat, :ssh, Keyword.put(prev_ssh, :max_auth_tries, 2))
    peer = {{198, 51, 100, 10}, 55_000}

    assert {false, 1} ==
             Authenticator.verify_password(~c"ssh_ip_alice", ~c"bad1", peer, :undefined)

    assert :disconnect == Authenticator.verify_password(~c"ssh_ip_alice", ~c"bad2", peer, 1)

    assert :disconnect ==
             Authenticator.verify_password(~c"ssh_ip_alice", ~c"supersecretpassword", peer, 2)

    # 2. When rate_limit_by_ip is false, peer IP limits are ignored
    RateLimiter.reset!()
    put_rate_limit(:ssh_auth_ip, {2, 60_000})

    Application.put_env(
      :freechat,
      :ssh,
      prev_ssh |> Keyword.put(:rate_limit_by_ip, false) |> Keyword.put(:max_auth_tries, 3)
    )

    assert {true, 0} ==
             Authenticator.verify_password(
               ~c"ssh_ip_alice",
               ~c"supersecretpassword",
               peer,
               :undefined
             )

    assert {true, 0} ==
             Authenticator.verify_password(
               ~c"ssh_ip_bob",
               ~c"supersecretpassword",
               peer,
               :undefined
             )

    assert {true, 0} ==
             Authenticator.verify_password(
               ~c"ssh_ip_alice",
               ~c"supersecretpassword",
               peer,
               :undefined
             )

    # 3. When rate_limit_by_ip is true, username spraying from one IP disconnects while other IPs work
    RateLimiter.reset!()
    Application.put_env(:freechat, :ssh, Keyword.put(prev_ssh, :rate_limit_by_ip, true))

    assert {false, 1} ==
             Authenticator.verify_password(~c"spray_u1", ~c"wrong", peer, :undefined)

    assert {false, 1} ==
             Authenticator.verify_password(~c"spray_u2", ~c"wrong", peer, :undefined)

    assert :disconnect ==
             Authenticator.verify_password(
               ~c"ssh_ip_alice",
               ~c"supersecretpassword",
               peer,
               :undefined
             )

    other_peer = {{198, 51, 100, 11}, 55_001}

    assert {true, 0} ==
             Authenticator.verify_password(
               ~c"ssh_ip_alice",
               ~c"supersecretpassword",
               other_peer,
               :undefined
             )

    # 4. Global SSH auth budget disconnects across distinct IPs and usernames
    RateLimiter.reset!()
    put_rate_limit(:ssh_auth_global, {1, 60_000})

    assert {false, 1} ==
             Authenticator.verify_password(~c"spray_u3", ~c"wrong", peer, :undefined)

    assert :disconnect ==
             Authenticator.verify_password(
               ~c"ssh_ip_bob",
               ~c"supersecretpassword",
               other_peer,
               :undefined
             )
  end

  test "POST /login enforces rate limits across _action query params and per-IP spraying", %{
    conn: conn
  } do
    put_rate_limit(:web_login, {1, 60_000})
    user = create_user!("action_victim")

    conn1 =
      post(conn, ~p"/login?_action=registered",
        user: %{username: user.username, password: "wrong"}
      )

    assert Phoenix.Flash.get(conn1.assigns.flash, :error) =~ "Invalid username or password"

    conn2 =
      post(build_conn(), ~p"/login?_action=password_updated",
        user: %{username: user.username, password: "supersecretpassword"}
      )

    assert Phoenix.Flash.get(conn2.assigns.flash, :error) =~ "Too many login attempts"

    RateLimiter.reset!()
    put_rate_limit(:web_login, {100, 60_000})
    put_rate_limit(:web_login_ip, {2, 60_000})

    _ = post(build_conn(), ~p"/login", user: %{username: "u1", password: "wrong"})
    _ = post(build_conn(), ~p"/login", user: %{username: "u2", password: "wrong"})

    blocked =
      post(build_conn(), ~p"/login",
        user: %{username: user.username, password: "supersecretpassword"}
      )

    assert Phoenix.Flash.get(blocked.assigns.flash, :error) =~ "Too many login attempts"
  end
end
