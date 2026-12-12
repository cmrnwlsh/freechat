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
end
