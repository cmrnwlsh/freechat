defmodule FreechatWeb.ClientIP do
  @moduledoc """
  Resolves the real client IP address when running behind a trusted reverse proxy
  (such as Fly.io's `fly-proxy`).

  Proxy headers are only honored when `config :freechat, :trust_proxy_headers` is
  `true` (enabled automatically on Fly.io or via `TRUST_PROXY_HEADERS`), so clients
  cannot spoof their address when the app is directly exposed.

  When `config :freechat, :fly_proxy` is `true`, `x-forwarded-for` is parsed as
  `<client_ip>, <fly_edge_ip>` and the second-to-last entry is used, which defeats
  client-prepended spoofed addresses.
  """

  @behaviour Plug

  alias Phoenix.LiveView

  @impl Plug
  def init(mode), do: mode

  @impl Plug
  def call(conn, :session) do
    if trust_proxy_headers?() do
      ip = from_conn(conn)

      if Plug.Conn.get_session(conn, "client_ip") == ip do
        conn
      else
        Plug.Conn.put_session(conn, "client_ip", ip)
      end
    else
      conn
    end
  end

  def call(conn, _opts) do
    with true <- trust_proxy_headers?(),
         {:ok, ip_tuple} <- proxy_ip_from_headers(conn.req_headers) do
      %{conn | remote_ip: ip_tuple}
    else
      _ -> conn
    end
  end

  @doc """
  Returns the client IP string for a `Plug.Conn`.
  """
  @spec from_conn(Plug.Conn.t()) :: String.t()
  def from_conn(%Plug.Conn{remote_ip: remote_ip}), do: format_ip(remote_ip)

  @doc """
  Returns the client IP string (or `"web"` when unknown) for a LiveView socket.
  """
  @spec from_live(Phoenix.LiveView.Socket.t(), map()) :: String.t()
  def from_live(socket, session \\ %{}) do
    if trust_proxy_headers?() do
      from_session(session) || from_connect_headers(socket) || peer_ip_from_socket(socket)
    else
      peer_ip_from_socket(socket)
    end
  end

  @doc """
  Extracts a proxy-provided client IP tuple from request headers.
  """
  @spec proxy_ip_from_headers([{String.t(), String.t()}] | nil) ::
          {:ok, :inet.ip_address()} | :error
  def proxy_ip_from_headers(headers) when is_list(headers) do
    case header_ip(headers, "fly-client-ip") do
      {:ok, ip} -> {:ok, ip}
      :error -> forwarded_for_ip(headers)
    end
  end

  def proxy_ip_from_headers(_), do: :error

  defp header_ip(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, value} -> parse_ip(value)
      nil -> :error
    end
  end

  defp forwarded_for_ip(headers) do
    ips =
      headers
      |> Enum.filter(fn {name, _} -> name == "x-forwarded-for" end)
      |> Enum.flat_map(fn {_, value} -> String.split(value, ",") end)
      |> Enum.flat_map(fn candidate ->
        case parse_ip(candidate) do
          {:ok, ip} -> [ip]
          :error -> []
        end
      end)

    pick_forwarded(ips, fly_proxy?())
  end

  defp pick_forwarded([], _fly?), do: :error
  defp pick_forwarded(ips, true) when length(ips) >= 2, do: {:ok, Enum.at(ips, -2)}
  defp pick_forwarded(ips, _fly?), do: {:ok, List.last(ips)}

  defp from_session(%{"client_ip" => value}) when is_binary(value) do
    case parse_ip(value) do
      {:ok, ip} -> format_ip(ip)
      :error -> nil
    end
  end

  defp from_session(_), do: nil

  defp from_connect_headers(socket) do
    with true <- LiveView.connected?(socket),
         headers when is_list(headers) <- LiveView.get_connect_info(socket, :x_headers),
         {:ok, ip} <- proxy_ip_from_headers(headers) do
      format_ip(ip)
    else
      _ -> nil
    end
  end

  defp peer_ip_from_socket(socket) do
    peer_data = if LiveView.connected?(socket), do: LiveView.get_connect_info(socket, :peer_data)

    case peer_data do
      %{address: ip} -> format_ip(ip)
      _ -> "web"
    end
  end

  defp parse_ip(value) when is_binary(value) do
    case value |> String.trim() |> String.to_charlist() |> :inet.parse_address() do
      {:ok, ip} -> {:ok, ip}
      _ -> :error
    end
  end

  defp format_ip(ip), do: ip |> :inet.ntoa() |> to_string()

  defp trust_proxy_headers?, do: Application.get_env(:freechat, :trust_proxy_headers, false)
  defp fly_proxy?, do: Application.get_env(:freechat, :fly_proxy, false)
end
