defmodule FreechatWeb.UserAuthLiveTest do
  use FreechatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Freechat.Accounts

  test "renders registration page, registers user, and redirects authenticated users", %{
    conn: conn
  } do
    {:ok, lv, html} = live(conn, ~p"/register")
    assert html =~ "Join Freechat"

    result =
      lv
      |> form("#registration_form",
        user: %{username: "newuser", display_name: "New User", password: "supersecretpassword"}
      )
      |> render_submit()

    assert result =~ "phx-trigger-action"
    assert %Accounts.User{username: "newuser"} = Accounts.get_user_by_username("newuser")

    # Authenticated users visiting /login or /register redirect to /
    {:ok, user} = Accounts.register_user(%{username: "bob", password: "supersecretpassword"})
    authed_conn = log_in_user(conn, user)

    assert {:error, {:redirect, %{to: "/"}}} = live(authed_conn, ~p"/login")
    assert {:error, {:redirect, %{to: "/"}}} = live(authed_conn, ~p"/register")
  end

  test "unauthenticated visitor is redirected to /login from / and /settings", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/settings")

    resp_conn = get(conn, ~p"/")
    assert redirected_to(resp_conn) == ~p"/login"
  end

  test "login page renders SSH quickstart and omits -p 22 when public port is 22", %{conn: conn} do
    prev = Application.get_env(:freechat, :ssh)
    on_exit(fn -> Application.put_env(:freechat, :ssh, prev) end)

    {:ok, _lv, html} = live(conn, ~p"/login")
    assert html =~ "ssh &lt;username&gt;@localhost -p 2222"

    Application.put_env(:freechat, :ssh, Keyword.put(prev, :public_port, 22))
    {:ok, _lv, html} = live(conn, ~p"/login")
    assert html =~ "ssh &lt;username&gt;@localhost"
    refute html =~ "-p 22"

    Application.put_env(
      :freechat,
      :ssh,
      prev |> Keyword.put(:public_port, 22) |> Keyword.put(:ipv6_only, true)
    )

    {:ok, _lv, html} = live(conn, ~p"/login")
    assert html =~ "ssh -6 &lt;username&gt;@localhost"
    refute html =~ "-p 22"
  end

  test "registration respects :enabled and :invite_code configuration", %{conn: conn} do
    prev_reg = Application.get_env(:freechat, :registration)
    on_exit(fn -> Application.put_env(:freechat, :registration, prev_reg) end)

    # 1. Closed registration renders closed notice and rejects save
    Application.put_env(:freechat, :registration, enabled: false, invite_code: nil)
    {:ok, closed_lv, closed_html} = live(conn, ~p"/register")
    assert closed_html =~ "Registration is currently closed"
    refute has_element?(closed_lv, "#registration_form")

    # Even if form was mounted before closing, server-side save blocks registration
    Application.put_env(:freechat, :registration, enabled: true, invite_code: nil)
    {:ok, open_lv, _html} = live(conn, ~p"/register")
    Application.put_env(:freechat, :registration, enabled: false, invite_code: nil)

    blocked_html =
      open_lv
      |> form("#registration_form",
        user: %{username: "lateuser", password: "supersecretpassword"}
      )
      |> render_submit()

    assert blocked_html =~ "Registration is currently closed"
    assert is_nil(Accounts.get_user_by_username("lateuser"))

    # 2. Invite code gate rejects missing/invalid codes and allows valid invite code
    Application.put_env(:freechat, :registration, enabled: true, invite_code: "secret-code")
    {:ok, invite_lv, invite_html} = live(build_conn(), ~p"/register")
    assert invite_html =~ "Invite Code"
    assert has_element?(invite_lv, "#invite_code")

    bad_html =
      invite_lv
      |> form("#registration_form",
        user: %{username: "inviteduser", password: "supersecretpassword"},
        invite_code: "wrong-code"
      )
      |> render_submit()

    assert bad_html =~ "Invalid invite code."
    assert is_nil(Accounts.get_user_by_username("inviteduser"))

    ok_html =
      invite_lv
      |> form("#registration_form",
        user: %{username: "inviteduser", password: "supersecretpassword"},
        invite_code: "secret-code"
      )
      |> render_submit()

    assert ok_html =~ "phx-trigger-action"
    assert %Accounts.User{username: "inviteduser"} = Accounts.get_user_by_username("inviteduser")

    # 3. Submitting an existing username with an invalid invite code does not leak uniqueness
    {:ok, enum_lv, _html} = live(build_conn(), ~p"/register")

    enum_html =
      enum_lv
      |> form("#registration_form",
        user: %{username: "inviteduser", password: "supersecretpassword"},
        invite_code: "wrong-code"
      )
      |> render_submit()

    assert enum_html =~ "Invalid invite code."
    refute enum_html =~ "has already been taken"
  end
end
