import Config

if config_env() != :test do
  cluster_mode =
    case System.get_env("FREECHAT_CLUSTER_MODE") do
      "rpc" -> :rpc
      "litefs" -> :litefs
      _ -> :single
    end

  db_role =
    case System.get_env("FREECHAT_DB_ROLE") do
      "worker" -> :worker
      _ -> :primary
    end

  primary_node =
    case System.get_env("FREECHAT_PRIMARY_NODE") do
      nil -> nil
      "" -> nil
      value -> String.to_atom(value)
    end

  litefs_dir = System.get_env("FREECHAT_LITEFS_DIR") || "/litefs"

  parse_pos_int = fn env_var, default ->
    case System.get_env(env_var) do
      nil ->
        default

      raw ->
        case Integer.parse(String.trim(raw)) do
          {val, ""} when val > 0 -> val
          _ -> default
        end
    end
  end

  parse_non_empty_env = fn env_var ->
    case System.get_env(env_var) do
      nil ->
        nil

      raw ->
        case String.trim(raw) do
          "" -> nil
          trimmed -> trimmed
        end
    end
  end

  config :freechat, Freechat.DB,
    mode: cluster_mode,
    role: db_role,
    primary_node: primary_node,
    litefs_dir: litefs_dir,
    rpc_timeout: parse_pos_int.("FREECHAT_RPC_TIMEOUT_MS", 10_000)

  cluster_nodes =
    case System.get_env("CLUSTER_NODES") do
      nil ->
        []

      raw ->
        raw
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&String.to_atom/1)
    end

  config :freechat, Freechat.Cluster.Connector,
    nodes: cluster_nodes,
    interval_ms: 5_000

  config :freechat, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  on_fly? = not is_nil(System.get_env("FLY_APP_NAME"))

  ssh_enabled =
    case System.get_env("SSH_ENABLED") do
      "false" -> false
      "0" -> false
      _ -> true
    end

  ssh_port = parse_pos_int.("SSH_PORT", 2222)

  ssh_system_dir =
    case System.get_env("SSH_SYSTEM_DIR") do
      nil -> nil
      "" -> nil
      dir -> String.to_charlist(dir)
    end

  ssh_public_port = parse_pos_int.("SSH_PUBLIC_PORT", ssh_port)

  ssh_ipv6_only =
    case System.get_env("SSH_IPV6_ONLY") do
      "true" -> true
      "1" -> true
      _ -> false
    end

  ssh_rate_limit_by_ip =
    case System.get_env("SSH_RATE_LIMIT_BY_IP") do
      "true" -> true
      "1" -> true
      "false" -> false
      "0" -> false
      _ -> not on_fly?
    end

  ssh_image_protocol =
    case System.get_env("SSH_IMAGE_PROTOCOL") do
      nil ->
        :auto

      raw ->
        case raw |> String.trim() |> String.downcase() do
          "auto" -> :auto
          "halfblocks" -> :halfblocks
          "kitty" -> :kitty
          "sixel" -> :sixel
          "iterm2" -> :iterm2
          _ -> :auto
        end
    end

  parse_font_size = fn env_var, default ->
    case System.get_env(env_var) do
      nil ->
        default

      raw ->
        case String.split(String.trim(raw), ~r/[xX,]/) do
          [w_str, h_str] ->
            with {w, ""} <- Integer.parse(String.trim(w_str)),
                 {h, ""} <- Integer.parse(String.trim(h_str)),
                 true <- w > 0 and h > 0 do
              {w, h}
            else
              _ -> default
            end

          _ ->
            default
        end
    end
  end

  config :freechat, :ssh,
    enabled: ssh_enabled,
    port: ssh_port,
    public_port: ssh_public_port,
    ipv6_only: ssh_ipv6_only,
    rate_limit_by_ip: ssh_rate_limit_by_ip,
    max_sessions: parse_pos_int.("SSH_MAX_SESSIONS", 100),
    max_channels: parse_pos_int.("SSH_MAX_CHANNELS", 4),
    max_auth_tries: parse_pos_int.("SSH_MAX_AUTH_TRIES", 3),
    hello_timeout_ms: parse_pos_int.("SSH_HELLO_TIMEOUT_MS", 10_000),
    negotiation_timeout_ms: parse_pos_int.("SSH_NEGOTIATION_TIMEOUT_MS", 30_000),
    max_initial_idle_time_ms: parse_pos_int.("SSH_MAX_INITIAL_IDLE_TIME_MS", 30_000),
    idle_time_ms: parse_pos_int.("SSH_IDLE_TIME_MS", 60_000),
    system_dir: ssh_system_dir,
    image_protocol: ssh_image_protocol,
    image_font_size: parse_font_size.("SSH_IMAGE_FONT_SIZE", {10, 20})

  allow_registration =
    case System.get_env("ALLOW_REGISTRATION") do
      "false" -> false
      "0" -> false
      _ -> true
    end

  invite_code =
    case System.get_env("INVITE_CODE") do
      nil ->
        nil

      raw ->
        case String.trim(raw) do
          "" -> nil
          trimmed -> trimmed
        end
    end

  config :freechat, :registration,
    enabled: allow_registration,
    invite_code: invite_code

  trust_proxy_headers =
    case System.get_env("TRUST_PROXY_HEADERS") do
      "true" -> true
      "1" -> true
      "false" -> false
      "0" -> false
      _ -> on_fly?
    end

  config :freechat, :trust_proxy_headers, trust_proxy_headers
  config :freechat, :fly_proxy, on_fly?

  config :freechat,
         :max_image_upload_bytes,
         parse_pos_int.("MAX_IMAGE_UPLOAD_BYTES", 5_000_000)

  db_path = parse_non_empty_env.("DATABASE_PATH")

  if db_path do
    config :freechat, Freechat.Repo,
      database: db_path,
      pool_size: parse_pos_int.("POOL_SIZE", 5),
      journal_mode: :wal,
      synchronous: :normal,
      temp_store: :memory,
      cache_size: -64_000,
      busy_timeout: 5_000,
      foreign_keys: :on
  end

  if System.get_env("PORT") do
    port = parse_pos_int.("PORT", 4000)
    endpoint_cfg = Application.get_env(:freechat, FreechatWeb.Endpoint, [])
    http_cfg = Keyword.get(endpoint_cfg, :http, ip: {127, 0, 0, 1}, port: 4000)

    config :freechat, FreechatWeb.Endpoint, http: Keyword.put(http_cfg, :port, port)
  end

  if System.get_env("PHX_SERVER") do
    config :freechat, FreechatWeb.Endpoint, server: true
  end

  if config_env() == :prod do
    local_repo? = cluster_mode in [:single, :litefs] or db_role == :primary

    if local_repo? and is_nil(db_path) do
      raise """
      environment variable DATABASE_PATH is missing or blank.
      For example: /var/lib/freechat/freechat.db
      """
    end

    if cluster_mode == :rpc and db_role == :worker and is_nil(primary_node) do
      raise """
      environment variable FREECHAT_PRIMARY_NODE is missing for :rpc worker mode.
      """
    end

    secret_key_base =
      case parse_non_empty_env.("SECRET_KEY_BASE") do
        val when is_binary(val) and byte_size(val) >= 64 ->
          val

        _ ->
          raise """
          environment variable SECRET_KEY_BASE is missing, blank, or shorter than 64 bytes.
          You can generate one by calling: mix phx.gen.secret
          """
      end

    host = System.get_env("PHX_HOST") || "localhost"
    port = parse_pos_int.("PORT", 4000)

    default_scheme = if host in ["localhost", "127.0.0.1"], do: "http", else: "https"
    scheme = System.get_env("PHX_SCHEME") || default_scheme

    default_url_port = if scheme == "https", do: 443, else: port
    url_port = parse_pos_int.("PHX_URL_PORT", default_url_port)

    config :freechat, FreechatWeb.Endpoint,
      url: [host: host, port: url_port, scheme: scheme],
      http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: port],
      secret_key_base: secret_key_base
  end
end
