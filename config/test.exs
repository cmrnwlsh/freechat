import Config

config :bcrypt_elixir, :log_rounds, 4

config :freechat, Freechat.Repo,
  database: Path.expand("../freechat_test#{System.get_env("MIX_TEST_PARTITION")}.db", __DIR__),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 5,
  journal_mode: :wal,
  synchronous: :normal,
  temp_store: :memory,
  cache_size: -64_000,
  busy_timeout: 5_000,
  foreign_keys: :on

config :freechat, :ssh,
  enabled: false,
  port: 0,
  system_dir: nil

config :freechat, :bootstrap_default_rooms, false

config :freechat, :rate_limits,
  web_login: {10, 60_000},
  web_login_ip: {30, 60_000},
  web_register: {5, 60_000},
  web_password_update: {20, 60_000},
  ssh_auth: {10, 60_000},
  ssh_auth_ip: {20, 60_000},
  ssh_auth_global: {60, 60_000},
  ssh_pubkey: {200, 60_000},
  ssh_pubkey_global: {600, 60_000},
  chat_message: {200, 10_000},
  chat_reaction: {200, 10_000},
  image_upload: {100, 60_000}

config :freechat, :sql_sandbox, true

config :freechat, FreechatWeb.Endpoint,
  http: [
    ip: {127, 0, 0, 1},
    port: 4002 + String.to_integer(System.get_env("MIX_TEST_PARTITION") || "0")
  ],
  secret_key_base:
    "freechat_test_secret_key_base_only_used_during_mix_test_execution_1234567890abcdef",
  server: true

termux_android16? =
  File.exists?("/apex/com.android.tethering/lib64") and
    File.exists?("/data/data/com.termux/files/usr/bin/chromedriver")

non_empty_env = fn name ->
  case System.get_env(name) do
    nil ->
      nil

    value ->
      case String.trim(value) do
        "" -> nil
        trimmed -> trimmed
      end
  end
end

chromedriver_path =
  cond do
    path = non_empty_env.("CHROMEDRIVER_PATH") -> path
    termux_android16? -> Path.expand("../scripts/termux-chromedriver.sh", __DIR__)
    true -> System.find_executable("chromedriver")
  end

chrome_binary =
  cond do
    path = non_empty_env.("CHROME_BINARY") ->
      path

    termux_android16? and File.exists?("/data/data/com.termux/files/usr/bin/chromium-browser") ->
      Path.expand("../scripts/termux-chromium.sh", __DIR__)

    true ->
      nil
  end

chrome_args = [
  "--no-sandbox",
  "--disable-dev-shm-usage",
  "--disable-gpu",
  "--headless=new",
  "--window-size=1280,800",
  "--user-agent=Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36"
]

chromedriver_opts =
  [
    capabilities: %{
      javascriptEnabled: true,
      loadImages: true,
      takesScreenshot: true,
      cssSelectorsEnabled: true,
      unhandledPromptBehavior: "accept",
      chromeOptions: %{args: chrome_args}
    }
  ]
  |> then(fn opts ->
    if chromedriver_path, do: Keyword.put(opts, :path, chromedriver_path), else: opts
  end)
  |> then(fn opts ->
    if chrome_binary, do: Keyword.put(opts, :binary, chrome_binary), else: opts
  end)

config :wallaby,
  otp_app: :freechat,
  driver: Wallaby.Chrome,
  screenshot_on_failure: true,
  screenshot_dir: "tmp/wallaby_screenshots",
  chromedriver: chromedriver_opts

config :logger, level: :warning

config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  enable_expensive_runtime_checks: true
