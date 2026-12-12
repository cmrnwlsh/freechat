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

  config :freechat, Freechat.DB,
    mode: cluster_mode,
    role: db_role,
    primary_node: primary_node,
    litefs_dir: litefs_dir,
    rpc_timeout: String.to_integer(System.get_env("FREECHAT_RPC_TIMEOUT_MS") || "10000")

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

  ssh_enabled =
    case System.get_env("SSH_ENABLED") do
      "false" -> false
      "0" -> false
      _ -> true
    end

  ssh_port = String.to_integer(System.get_env("SSH_PORT") || "2222")

  ssh_system_dir =
    case System.get_env("SSH_SYSTEM_DIR") do
      nil -> nil
      "" -> nil
      dir -> String.to_charlist(dir)
    end

  config :freechat, :ssh,
    enabled: ssh_enabled,
    port: ssh_port,
    system_dir: ssh_system_dir

  if db_path = System.get_env("DATABASE_PATH") do
    config :freechat, Freechat.Repo,
      database: db_path,
      pool_size: String.to_integer(System.get_env("POOL_SIZE") || "5"),
      journal_mode: :wal,
      synchronous: :normal,
      temp_store: :memory,
      cache_size: -64_000,
      busy_timeout: 5_000,
      foreign_keys: :on
  end

  if port_str = System.get_env("PORT") do
    port = String.to_integer(port_str)
    endpoint_cfg = Application.get_env(:freechat, FreechatWeb.Endpoint, [])
    http_cfg = Keyword.get(endpoint_cfg, :http, ip: {127, 0, 0, 1}, port: 4000)

    config :freechat, FreechatWeb.Endpoint, http: Keyword.put(http_cfg, :port, port)
  end

  if System.get_env("PHX_SERVER") do
    config :freechat, FreechatWeb.Endpoint, server: true
  end

  if config_env() == :prod do
    local_repo? = cluster_mode in [:single, :litefs] or db_role == :primary

    if local_repo? and is_nil(System.get_env("DATABASE_PATH")) do
      raise """
      environment variable DATABASE_PATH is missing.
      For example: /var/lib/freechat/freechat.db
      """
    end

    secret_key_base =
      System.get_env("SECRET_KEY_BASE") ||
        raise """
        environment variable SECRET_KEY_BASE is missing.
        You can generate one by calling: mix phx.gen.secret
        """

    host = System.get_env("PHX_HOST") || "localhost"
    port = String.to_integer(System.get_env("PORT") || "4000")

    config :freechat, FreechatWeb.Endpoint,
      url: [host: host, port: port, scheme: System.get_env("PHX_SCHEME") || "http"],
      http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: port],
      secret_key_base: secret_key_base
  end
end
