defmodule Freechat.RateLimiterTest do
  use FreechatWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.RateLimiter
  alias Freechat.SSH.{Authenticator, KeyCallback}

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

  test "enforces configured :chat_reaction and :image_upload buckets with subject isolation" do
    rate_limits = Application.get_env(:freechat, :rate_limits, [])
    assert Keyword.get(rate_limits, :chat_reaction) == {200, 10_000}
    assert Keyword.get(rate_limits, :image_upload) == {100, 60_000}

    put_rate_limit(:chat_reaction, {2, 60_000})
    put_rate_limit(:image_upload, {2, 60_000})

    assert :ok = RateLimiter.check_rate(:chat_reaction, "user-1")
    assert :ok = RateLimiter.check_rate(:chat_reaction, "user-1")
    assert {:error, :rate_limited} = RateLimiter.check_rate(:chat_reaction, "user-1")
    assert :ok = RateLimiter.check_rate(:chat_reaction, "user-2")

    assert :ok = RateLimiter.check_rate(:image_upload, "user-1")
    assert :ok = RateLimiter.check_rate(:image_upload, "user-1")
    assert {:error, :rate_limited} = RateLimiter.check_rate(:image_upload, "user-1")
    assert :ok = RateLimiter.check_rate(:image_upload, "user-2")
  end

  test "falls back to module defaults for :chat_reaction (40/10s) and :image_upload (10/60s)" do
    prev = Application.get_env(:freechat, :rate_limits, [])
    Application.put_env(:freechat, :rate_limits, [])

    on_exit(fn ->
      Application.put_env(:freechat, :rate_limits, prev)
    end)

    for _ <- 1..10 do
      assert :ok = RateLimiter.check_rate(:image_upload, "default-user")
    end

    assert {:error, :rate_limited} = RateLimiter.check_rate(:image_upload, "default-user")

    for _ <- 1..40 do
      assert :ok = RateLimiter.check_rate(:chat_reaction, "default-user")
    end

    assert {:error, :rate_limited} = RateLimiter.check_rate(:chat_reaction, "default-user")
  end

  test "check_rates/1 rolls back earlier ETS increments when a later bucket is rate limited" do
    assert :ok = RateLimiter.check_rates([])

    # Exhaust bucket B completely while bucket A is fresh
    assert :ok = RateLimiter.check_rate(:bucket_b, "user-1", limit: 2, window_ms: 60_000)
    assert :ok = RateLimiter.check_rate(:bucket_b, "user-1", limit: 2, window_ms: 60_000)

    # Repeated rejected multi-bucket checks must NOT burn bucket A quota
    for _ <- 1..5 do
      assert {:error, :rate_limited} =
               RateLimiter.check_rates([
                 {:bucket_a, "user-1", limit: 3, window_ms: 60_000},
                 {:bucket_b, "user-1", limit: 2, window_ms: 60_000}
               ])
    end

    # Bucket A still retains its entire 3-request budget
    assert :ok = RateLimiter.check_rate(:bucket_a, "user-1", limit: 3, window_ms: 60_000)
    assert :ok = RateLimiter.check_rate(:bucket_a, "user-1", limit: 3, window_ms: 60_000)
    assert :ok = RateLimiter.check_rate(:bucket_a, "user-1", limit: 3, window_ms: 60_000)

    assert {:error, :rate_limited} =
             RateLimiter.check_rate(:bucket_a, "user-1", limit: 3, window_ms: 60_000)
  end

  test "check_rates/1 leaves later buckets untouched when an earlier bucket fails and handles duplicates" do
    # Exhaust bucket A while bucket B is fresh
    assert :ok = RateLimiter.check_rate(:bucket_a, "user-2", limit: 1, window_ms: 60_000)

    for _ <- 1..3 do
      assert {:error, :rate_limited} =
               RateLimiter.check_rates([
                 {:bucket_a, "user-2", limit: 1, window_ms: 60_000},
                 {:bucket_b, "user-2", limit: 2, window_ms: 60_000}
               ])
    end

    # Bucket B still retains its full 2-request budget
    assert :ok = RateLimiter.check_rate(:bucket_b, "user-2", limit: 2, window_ms: 60_000)
    assert :ok = RateLimiter.check_rate(:bucket_b, "user-2", limit: 2, window_ms: 60_000)

    assert {:error, :rate_limited} =
             RateLimiter.check_rate(:bucket_b, "user-2", limit: 2, window_ms: 60_000)

    # All buckets passing consumes 1 token from each bucket
    assert :ok =
             RateLimiter.check_rates([
               {:bucket_c, "user-3", limit: 2, window_ms: 60_000},
               {:bucket_d, "user-3", limit: 1, window_ms: 60_000}
             ])

    assert {:error, :rate_limited} =
             RateLimiter.check_rate(:bucket_d, "user-3", limit: 1, window_ms: 60_000)

    assert :ok = RateLimiter.check_rate(:bucket_c, "user-3", limit: 2, window_ms: 60_000)

    assert {:error, :rate_limited} =
             RateLimiter.check_rate(:bucket_c, "user-3", limit: 2, window_ms: 60_000)

    # Duplicate bucket exceeding limit rolls back cleanly without burning the slot
    assert {:error, :rate_limited} =
             RateLimiter.check_rates([
               {:bucket_dup, "user-4", limit: 1, window_ms: 60_000},
               {:bucket_dup, "user-4", limit: 1, window_ms: 60_000}
             ])

    assert :ok = RateLimiter.check_rate(:bucket_dup, "user-4", limit: 1, window_ms: 60_000)
  end

  test "enforces SSH pubkey rate limits, atomic password rollback, bounded ETS subjects, and safe charlist decoding (T5-S2)" do
    {:ok, alice} =
      Accounts.register_user(%{username: "t5_pk_alice", password: "pässwörd_🔐"})

    {:ok, _bob} =
      Accounts.register_user(%{username: "t5_pk_bob", password: "supersecretpassword"})

    {:ECPrivateKey, _, _priv, params, pub_bytes, _} =
      :public_key.generate_key({:namedCurve, :ed25519})

    pubkey = {{:ECPoint, pub_bytes}, params}

    raw_key =
      :ssh_file.encode([{pubkey, [{:comment, ~c"a@b"}]}], :auth_keys)
      |> to_string()
      |> String.trim()

    {:ok, _} =
      Accounts.create_user_ssh_key(Scope.for_user(alice), %{title: "K", public_key: raw_key})

    # 1. Valid UTF-8 password charlist authenticates cleanly
    assert {true, 0} ==
             Authenticator.verify_password(
               ~c"t5_pk_alice",
               String.to_charlist("pässwörd_🔐"),
               nil,
               :undefined
             )

    # 2. Invalid/non-UTF-8 charlists never crash password or pubkey callbacks
    for bad <- [[0xD800], [-1], [<<0xFF, 0xFE>>]] do
      assert :disconnect == Authenticator.verify_password(bad, ~c"pw", nil, :undefined)
      assert :disconnect == Authenticator.verify_password(~c"t5_pk_alice", bad, nil, :undefined)
      assert false == KeyCallback.is_auth_key(pubkey, bad, [])
    end

    # 3. Pubkey per-user and global rate limits throttle repeated probes
    RateLimiter.reset!()
    put_rate_limit(:ssh_pubkey, {2, 60_000})
    put_rate_limit(:ssh_pubkey_global, {5, 60_000})

    assert true == KeyCallback.is_auth_key(pubkey, ~c"t5_pk_alice", [])
    assert true == KeyCallback.is_auth_key(pubkey, ~c"t5_pk_alice", [])
    assert false == KeyCallback.is_auth_key(pubkey, ~c"t5_pk_alice", [])
    assert false == KeyCallback.is_auth_key(pubkey, ~c"t5_pk_bob", [])

    # 4. Exhausted per-user :ssh_auth bucket rolls back and does NOT burn :ssh_auth_global
    RateLimiter.reset!()
    put_rate_limit(:ssh_auth, {1, 60_000})
    put_rate_limit(:ssh_auth_global, {2, 60_000})

    assert {false, 1} == Authenticator.verify_password(~c"t5_pk_alice", ~c"bad", nil, :undefined)

    for _ <- 1..5 do
      assert :disconnect ==
               Authenticator.verify_password(~c"t5_pk_alice", ~c"bad", nil, :undefined)
    end

    assert {true, 0} ==
             Authenticator.verify_password(
               ~c"t5_pk_bob",
               ~c"supersecretpassword",
               nil,
               :undefined
             )

    # 5. Oversized 20 KB usernames hash to bounded ETS subject keys (<= 72 bytes)
    RateLimiter.reset!()
    huge_user = List.duplicate(?a, 20_000)
    assert false == KeyCallback.is_auth_key(pubkey, huge_user, [])
    assert {false, 1} == Authenticator.verify_password(huge_user, ~c"bad", nil, :undefined)

    entries = :ets.tab2list(:freechat_rate_limiter)

    assert Enum.all?(entries, fn {{_action, subject, _win}, _cnt, _exp} ->
             not is_binary(subject) or byte_size(subject) <= 72
           end)
  end

  test "log_auth_failure/3 strips ANSI/control sequences and handles invalid charlists safely (T5-S3)" do
    log =
      capture_log(fn ->
        assert :ok =
                 Authenticator.log_auth_failure(
                   ~c"evil\e[31m\a\r\nFAKE",
                   {{127, 0, 0, 1}, 1234},
                   :bad_pwd
                 )

        assert :ok =
                 Authenticator.log_auth_failure([0xD800], {{127, 0, 0, 1}, 1235}, :bad_pwd)
      end)

    assert log =~ "user=evil[31m_FAKE ip=127.0.0.1"
    assert log =~ "user=invalid ip=127.0.0.1"
    refute log =~ "\e[31m"
    refute log =~ <<7>>
  end
end
