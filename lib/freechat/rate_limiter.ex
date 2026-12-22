defmodule Freechat.RateLimiter do
  @moduledoc """
  Zero-dependency ETS-backed fixed-window rate limiter protecting web auth,
  SSH password authentication, chat message bursts, reactions, and image uploads.
  """

  use GenServer

  @table :freechat_rate_limiter
  @sweep_interval_ms 30_000

  @default_limits %{
    web_login: {10, 60_000},
    web_login_ip: {30, 60_000},
    web_register: {5, 60_000},
    web_password_update: {5, 60_000},
    ssh_auth: {10, 60_000},
    ssh_auth_ip: {20, 60_000},
    ssh_auth_global: {60, 60_000},
    ssh_pubkey: {60, 60_000},
    ssh_pubkey_global: {300, 60_000},
    chat_message: {25, 10_000},
    chat_reaction: {40, 10_000},
    image_upload: {10, 60_000}
  }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Checks and increments the rate-limit bucket for `action` and `subject`.

  Returns `:ok` while within the configured `{limit, window_ms}` budget, or
  `{:error, :rate_limited}` once exceeded.
  """
  @spec check_rate(atom(), term(), keyword()) :: :ok | {:error, :rate_limited}
  def check_rate(action, subject, opts \\ []) when is_atom(action) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _ref ->
        {limit, window_ms} = resolve_limit(action, opts)
        now_ms = System.monotonic_time(:millisecond)
        window_id = Integer.floor_div(now_ms, window_ms)
        expires_at_ms = (window_id + 1) * window_ms
        key = {action, subject, window_id}

        count =
          :ets.update_counter(
            @table,
            key,
            {2, 1},
            {key, 0, expires_at_ms}
          )

        if count <= limit do
          :ok
        else
          {:error, :rate_limited}
        end
    end
  end

  @type rate_check :: {atom(), term()} | {atom(), term(), keyword()}

  @doc """
  Checks and increments multiple `{action, subject}` (or `{action, subject, opts}`)
  rate-limit buckets in order.

  If any bucket exceeds its limit, every increment performed during this call
  is rolled back against its exact ETS window key so a rejected request never
  burns quota in sibling buckets.
  """
  @spec check_rates([rate_check()]) :: :ok | {:error, :rate_limited}
  def check_rates([]), do: :ok

  def check_rates(checks) when is_list(checks) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _ref ->
        acquire_checks(checks, [])
    end
  end

  @doc """
  Clears all active rate-limit buckets. Primarily intended for tests.
  """
  @spec reset!() :: :ok
  def reset! do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _ref ->
        :ets.delete_all_objects(@table)
        :ok
    end
  end

  @impl true
  def init(opts) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        {:read_concurrency, true},
        {:write_concurrency, true}
      ])
    end

    sweep_interval = Keyword.get(opts, :sweep_interval_ms, @sweep_interval_ms)
    schedule_sweep(sweep_interval)
    {:ok, %{sweep_interval_ms: sweep_interval}}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep_expired(System.monotonic_time(:millisecond))
    schedule_sweep(state.sweep_interval_ms)
    {:noreply, state}
  end

  @doc false
  @spec sweep_expired(integer()) :: non_neg_integer()
  def sweep_expired(now_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        0

      _ref ->
        match_spec = [{{:_, :_, :"$1"}, [{:<, :"$1", now_ms}], [true]}]
        :ets.select_delete(@table, match_spec)
    end
  end

  defp acquire_checks([], _acquired), do: :ok

  defp acquire_checks([check | rest], acquired) do
    case acquire_bucket(check) do
      {:ok, key} ->
        acquire_checks(rest, [key | acquired])

      {:error, key} ->
        Enum.each([key | acquired], &rollback_key/1)
        {:error, :rate_limited}
    end
  end

  defp acquire_bucket({action, subject}) when is_atom(action) do
    acquire_bucket({action, subject, []})
  end

  defp acquire_bucket({action, subject, opts}) when is_atom(action) and is_list(opts) do
    {limit, window_ms} = resolve_limit(action, opts)
    now_ms = System.monotonic_time(:millisecond)
    window_id = Integer.floor_div(now_ms, window_ms)
    expires_at_ms = (window_id + 1) * window_ms
    key = {action, subject, window_id}

    count =
      :ets.update_counter(
        @table,
        key,
        {2, 1},
        {key, 0, expires_at_ms}
      )

    if count <= limit do
      {:ok, key}
    else
      {:error, key}
    end
  end

  defp rollback_key(key) do
    case :ets.update_counter(@table, key, {2, -1, 0, 0}) do
      0 -> :ets.match_delete(@table, {key, 0, :_})
      _ -> :ok
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp resolve_limit(action, opts) do
    configured =
      :freechat
      |> Application.get_env(:rate_limits, [])
      |> Keyword.get(action, Map.get(@default_limits, action, {60, 60_000}))

    {default_limit, default_window} = configured

    limit = Keyword.get(opts, :limit, default_limit)
    window_ms = Keyword.get(opts, :window_ms, default_window)
    {limit, window_ms}
  end

  defp schedule_sweep(interval_ms) do
    Process.send_after(self(), :sweep, interval_ms)
  end
end
