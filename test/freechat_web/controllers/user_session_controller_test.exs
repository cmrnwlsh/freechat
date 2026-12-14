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
    conn: conn
  } do
    resp_conn = get(conn, ~p"/login")
    [csp] = get_resp_header(resp_conn, "content-security-policy")
    [referrer] = get_resp_header(resp_conn, "referrer-policy")

    assert csp =~ "script-src 'self'"
    assert csp =~ "frame-ancestors 'none'"
    assert referrer == "strict-origin-when-cross-origin"
  end
end
