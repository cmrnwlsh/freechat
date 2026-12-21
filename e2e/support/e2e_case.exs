Code.require_file("image_fixtures.exs", __DIR__)
Code.require_file("web_helpers.exs", __DIR__)
Code.require_file("tui_ssh_helpers.exs", __DIR__)

defmodule Freechat.E2ECase do
  @moduledoc """
  Shared `ExUnit.CaseTemplate` and opaque-box fixture/isolation helpers for the
  standalone `e2e/` test suite (`mix test e2e/*_e2e.exs`).

  Always use with `async: false` so SQLite's single-writer lock, shared Ecto
  Sandbox transactions, `Freechat.RateLimiter`, and `FreechatWeb.Presence` remain
  strictly isolated across tests.
  """

  use ExUnit.CaseTemplate

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.RateLimiter

  @default_password "supersecretpassword"

  using do
    quote do
      @endpoint FreechatWeb.Endpoint

      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import Freechat.DataCase, only: [errors_on: 1]
      import FreechatWeb.ConnCase, only: [log_in_user: 2]
      import Freechat.E2ECase

      alias Freechat.E2E.{ImageFixtures, TuiSshHelpers, WebHelpers}
    end
  end

  setup tags do
    Freechat.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc "Ensures default `#general` and `#random` rooms exist in SQLite."
  def ensure_default_rooms! do
    Chat.ensure_default_rooms!()
  end

  @doc "Returns the shared test password used by `create_user!/2`."
  def default_password, do: @default_password

  @doc """
  Generates a unique valid Freechat username (`<= 24` chars, matching
  `^[a-z0-9][a-z0-9_-]{1,23}$`).
  """
  def unique_username(prefix \\ "u") when is_binary(prefix) do
    sanitized =
      prefix
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9_-]/, "")
      |> String.replace(~r/^[^a-z0-9]+/, "")

    base = if sanitized == "", do: "u", else: sanitized
    suffix = Integer.to_string(System.unique_integer([:positive, :monotonic]))
    max_base = max(1, 24 - byte_size(suffix) - 1)
    trimmed_base = String.slice(base, 0, max_base)
    "#{trimmed_base}_#{suffix}"
  end

  @doc """
  Ensures default rooms exist, then registers and returns a Freechat user via
  `Freechat.Accounts.register_user/1`.
  """
  def create_user!(username_or_attrs \\ nil, overrides \\ %{})

  def create_user!(nil, overrides) when is_map(overrides) do
    create_user!(unique_username("user"), overrides)
  end

  def create_user!(attrs, overrides) when is_map(attrs) and is_map(overrides) do
    ensure_default_rooms!()
    merged = Map.merge(normalize_user_attrs(attrs), normalize_user_attrs(overrides))
    username = Map.get(merged, "username") || unique_username("user")

    reg_attrs =
      %{
        "username" => username,
        "display_name" => String.capitalize(username),
        "password" => @default_password
      }
      |> Map.merge(merged)
      |> Map.put("username", username)

    {:ok, user} = Accounts.register_user(reg_attrs)
    user
  end

  def create_user!(username, overrides) when is_binary(username) and is_map(overrides) do
    ensure_default_rooms!()
    normalized_overrides = normalize_user_attrs(overrides)

    reg_attrs =
      %{
        "username" => username,
        "display_name" => String.capitalize(username),
        "password" => @default_password
      }
      |> Map.merge(normalized_overrides)

    {:ok, user} = Accounts.register_user(reg_attrs)
    user
  end

  @doc "Creates a user (ensuring default rooms first) and returns `{user, scope}`."
  def create_user_with_scope!(username_or_attrs \\ nil, overrides \\ %{}) do
    user = create_user!(username_or_attrs, overrides)
    {user, scope_for(user)}
  end

  @doc "Wraps `user` in a `Freechat.Accounts.Scope`."
  def scope_for(user), do: Scope.for_user(user)

  @doc "Creates a public or private channel via `Freechat.Chat.create_channel/2`."
  def create_channel!(scope, name, opts \\ []) when is_binary(name) and is_list(opts) do
    kind = Keyword.get(opts, :kind, :public)
    topic = Keyword.get(opts, :topic, "")
    {:ok, room} = Chat.create_channel(scope, %{name: name, kind: kind, topic: topic})
    room
  end

  @doc "Gets or creates a DM room with `target_username`."
  def create_dm!(scope, target_username) when is_binary(target_username) do
    {:ok, room} = Chat.get_or_create_dm(scope, target_username)
    room
  end

  @doc "Returns the sidebar room entry map matching `room_id` (or `nil`)."
  def find_sidebar_entry(scope, room_id) do
    scope
    |> Chat.list_sidebar_rooms()
    |> Enum.find(&(&1.id == room_id))
  end

  @doc """
  Overrides a single `:freechat, :rate_limits` entry for the current test, resets
  `Freechat.RateLimiter`, and restores the previous config + resets ETS in `on_exit`.
  """
  def put_rate_limit(action, {limit, window_ms})
      when is_atom(action) and is_integer(limit) and is_integer(window_ms) do
    put_rate_limits([{action, {limit, window_ms}}])
  end

  @doc """
  Overrides one or more `:freechat, :rate_limits` entries for the current test and
  restores the original configuration + resets `Freechat.RateLimiter` in `on_exit`.
  """
  def put_rate_limits(overrides) when is_list(overrides) do
    prev = Application.fetch_env(:freechat, :rate_limits)
    current = Application.get_env(:freechat, :rate_limits, [])
    updated = Keyword.merge(current, overrides)
    Application.put_env(:freechat, :rate_limits, updated)
    RateLimiter.reset!()

    ExUnit.Callbacks.on_exit(fn ->
      case prev do
        {:ok, old} -> Application.put_env(:freechat, :rate_limits, old)
        :error -> Application.delete_env(:freechat, :rate_limits)
      end

      RateLimiter.reset!()
    end)

    :ok
  end

  @doc """
  Temporarily sets `Application.put_env(:freechat, key, value)` and restores the
  prior value (or deletes it) in `on_exit`.
  """
  def put_app_env(key, value), do: put_app_env(:freechat, key, value)

  @doc """
  Temporarily sets `Application.put_env(app, key, value)` and restores the prior
  value (or deletes it) in `on_exit`.
  """
  def put_app_env(app, key, value) when is_atom(app) and is_atom(key) do
    prev = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      case prev do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)

    :ok
  end

  @doc """
  Polls `fun.()` every 15ms until it returns a truthy value or `timeout_ms` elapses.
  Raises `ExUnit.AssertionError` on timeout.
  """
  def wait_until(fun, timeout_ms \\ 2_000) when is_function(fun, 0) and is_integer(timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  @doc "Drains all currently queued messages from the test process mailbox."
  def flush_mailbox do
    receive do
      _ -> flush_mailbox()
    after
      0 -> :ok
    end
  end

  @doc """
  Sleeps briefly so back-to-back `:utc_datetime_usec` timestamps (such as
  `mark_room_read/2` followed immediately by `send_message/4`) are strictly monotonic.
  """
  def monotonic_tick(ms \\ 5) when is_integer(ms) and ms > 0 do
    Process.sleep(ms)
  end

  defp normalize_user_attrs(attrs) when is_map(attrs) do
    Map.new(attrs, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} when is_binary(k) -> {k, v}
    end)
  end

  defp do_wait_until(fun, deadline) do
    case fun.() do
      truthy when truthy not in [false, nil] ->
        truthy

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          ExUnit.Assertions.flunk("Condition did not become truthy within timeout")
        else
          Process.sleep(15)
          do_wait_until(fun, deadline)
        end
    end
  end
end
