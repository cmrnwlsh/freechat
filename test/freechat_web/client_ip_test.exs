defmodule FreechatWeb.ClientIPTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias FreechatWeb.ClientIP

  setup do
    prev_trust = Application.get_env(:freechat, :trust_proxy_headers)
    prev_fly = Application.get_env(:freechat, :fly_proxy)

    on_exit(fn ->
      Application.put_env(:freechat, :trust_proxy_headers, prev_trust)
      Application.put_env(:freechat, :fly_proxy, prev_fly)
    end)

    :ok
  end

  defp conn_with(headers) do
    Enum.reduce(headers, conn(:get, "/"), fn {k, v}, acc -> put_req_header(acc, k, v) end)
  end

  defp session_conn(conn) do
    conn
    |> init_test_session(%{})
    |> ClientIP.call(:session)
  end

  test "ignores proxy headers when proxy trust is disabled" do
    Application.put_env(:freechat, :trust_proxy_headers, false)

    conn =
      [{"fly-client-ip", "203.0.113.9"}, {"x-forwarded-for", "198.51.100.1"}]
      |> conn_with()
      |> ClientIP.call([])

    assert conn.remote_ip == {127, 0, 0, 1}
    assert ClientIP.from_conn(conn) == "127.0.0.1"
    refute get_session(session_conn(conn), "client_ip")
  end

  test "fly-client-ip overrides remote_ip and is persisted in the session behind fly-proxy" do
    Application.put_env(:freechat, :trust_proxy_headers, true)
    Application.put_env(:freechat, :fly_proxy, true)

    conn = [{"fly-client-ip", "203.0.113.9"}] |> conn_with() |> ClientIP.call([])
    assert conn.remote_ip == {203, 0, 113, 9}
    assert ClientIP.from_conn(conn) == "203.0.113.9"
    assert get_session(session_conn(conn), "client_ip") == "203.0.113.9"
  end

  test "fly-client-ip is ignored when fly_proxy is false" do
    Application.put_env(:freechat, :trust_proxy_headers, true)
    Application.put_env(:freechat, :fly_proxy, false)

    conn =
      [{"fly-client-ip", "198.51.100.42"}]
      |> conn_with()
      |> ClientIP.call([])

    assert conn.remote_ip == {127, 0, 0, 1}

    conn_with_xff =
      [{"fly-client-ip", "198.51.100.42"}, {"x-forwarded-for", "203.0.113.9"}]
      |> conn_with()
      |> ClientIP.call([])

    assert conn_with_xff.remote_ip == {203, 0, 113, 9}
  end

  test "malformed proxy IPs are ignored" do
    Application.put_env(:freechat, :trust_proxy_headers, true)

    conn =
      [{"fly-client-ip", "not-an-ip"}, {"x-forwarded-for", "garbage, also-bad"}]
      |> conn_with()
      |> ClientIP.call([])

    assert conn.remote_ip == {127, 0, 0, 1}
  end

  test "x-forwarded-for uses the second-to-last entry behind fly-proxy" do
    Application.put_env(:freechat, :trust_proxy_headers, true)
    Application.put_env(:freechat, :fly_proxy, true)

    conn =
      [{"x-forwarded-for", "6.6.6.6, 203.0.113.9, 172.16.0.1"}]
      |> conn_with()
      |> ClientIP.call([])

    assert conn.remote_ip == {203, 0, 113, 9}
  end

  test "x-forwarded-for uses the last entry behind a generic single-hop proxy" do
    Application.put_env(:freechat, :trust_proxy_headers, true)
    Application.put_env(:freechat, :fly_proxy, false)

    conn =
      [{"x-forwarded-for", "6.6.6.6, 203.0.113.9"}]
      |> conn_with()
      |> ClientIP.call([])

    assert conn.remote_ip == {203, 0, 113, 9}
  end

  test "malformed trailing x-forwarded-for token does not fall back to earlier spoofed IP" do
    Application.put_env(:freechat, :trust_proxy_headers, true)
    Application.put_env(:freechat, :fly_proxy, false)

    conn =
      [{"x-forwarded-for", "6.6.6.6, not-an-ip"}]
      |> conn_with()
      |> ClientIP.call([])

    assert conn.remote_ip == {127, 0, 0, 1}
  end

  test "proxy_ip_from_headers/1 handles missing headers" do
    assert ClientIP.proxy_ip_from_headers([]) == :error
    assert ClientIP.proxy_ip_from_headers(nil) == :error
  end
end
