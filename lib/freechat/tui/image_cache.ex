defmodule Freechat.TUI.ImageCache do
  @moduledoc """
  Bounded per-SSH-session LRU cache and async decode coordinator for
  `ExRatatui.Widgets.Image` handles.

  Decoded handles are created with `protocol: :auto, resize: :fit` so the same
  Rust resource works across both inline thumbnails and lightbox popups and
  re-encodes automatically when the session's image protocol or font size
  changes. Raw bytes are fetched exclusively through
  `Freechat.Chat.get_attachment_with_blob/2` (enforcing room membership).
  """

  alias ExRatatui.Image
  alias ExRatatui.Widgets.Image, as: ImageWidget
  alias Freechat.Chat
  alias Freechat.TUI.ImageTaskSupervisor

  @default_max_entries 8
  @default_max_bytes 32 * 1024 * 1024
  @default_max_errors 32
  @default_font_size {10, 20}
  @default_max_rows 8
  @default_decode_timeout_ms 15_000
  @task_shutdown_timeout_ms 500
  @worker_kill_timeout_ms 1_000
  @worker_exit_flush_ms 50

  defstruct max_entries: @default_max_entries,
            max_bytes: @default_max_bytes,
            max_errors: @default_max_errors,
            generation: 0,
            seq: 0,
            entries: %{},
            entry_bytes: %{},
            access: %{},
            errors: %{},
            in_flight: MapSet.new(),
            in_flight_pids: %{},
            in_flight_monitors: %{}

  @type t :: %__MODULE__{
          max_entries: pos_integer(),
          max_bytes: pos_integer(),
          max_errors: pos_integer(),
          generation: non_neg_integer(),
          seq: non_neg_integer(),
          entries: %{optional(binary()) => ImageWidget.t()},
          entry_bytes: %{optional(binary()) => non_neg_integer()},
          access: %{optional(binary()) => non_neg_integer()},
          errors: %{optional(binary()) => term()},
          in_flight: MapSet.t(binary()),
          in_flight_pids: %{optional(binary()) => pid()},
          in_flight_monitors: %{optional(reference()) => binary()}
        }

  @type lookup_result :: {:ok, ImageWidget.t()} | :loading | {:error, term()} | :miss

  @doc """
  Creates an empty bounded image cache.

  ## Options

    * `:max_entries` - maximum decoded `ExRatatui.Widgets.Image` handles
      retained in LRU order (default `8`).
    * `:max_errors` - maximum cached error reasons to avoid retry storms
      (default `32`).
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) when is_list(opts) do
    %__MODULE__{
      max_entries: positive_int(Keyword.get(opts, :max_entries), @default_max_entries),
      max_bytes: positive_int(Keyword.get(opts, :max_bytes), @default_max_bytes),
      max_errors: positive_int(Keyword.get(opts, :max_errors), @default_max_errors)
    }
  end

  @doc """
  Cancels all in-flight tasks, clears all cached handles, errors, and in-flight
  entries, and increments the generation counter so results from older async
  tasks are dropped silently.
  """
  @spec reset(t()) :: t()
  def reset(%__MODULE__{} = cache) do
    cache = cancel_in_flight(cache)

    %{
      cache
      | generation: cache.generation + 1,
        seq: 0,
        entries: %{},
        entry_bytes: %{},
        access: %{},
        errors: %{},
        in_flight: MapSet.new(),
        in_flight_pids: %{},
        in_flight_monitors: %{}
    }
  end

  @doc """
  Evicts all given `attachment_ids` from cached handles, errors, LRU access
  tracking, and in-flight requests, terminating any active in-flight decode
  tasks for those IDs.

  Idempotent and preserves `generation`, `seq`, and all other live entries.
  """
  @spec delete_many(t(), [term()]) :: t()
  def delete_many(%__MODULE__{} = cache, attachment_ids) when is_list(attachment_ids) do
    ids =
      attachment_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    if ids == [] do
      cache
    else
      in_flight_monitors = demonitor_attachment_ids(cache.in_flight_monitors, ids)

      ids
      |> Enum.map(&Map.get(cache.in_flight_pids, &1))
      |> stop_tasks()

      %{
        cache
        | entries: Map.drop(cache.entries, ids),
          entry_bytes: Map.drop(cache.entry_bytes, ids),
          access: Map.drop(cache.access, ids),
          errors: Map.drop(cache.errors, ids),
          in_flight: Enum.reduce(ids, cache.in_flight, &MapSet.delete(&2, &1)),
          in_flight_pids: Map.drop(cache.in_flight_pids, ids),
          in_flight_monitors: in_flight_monitors
      }
    end
  end

  def delete_many(%__MODULE__{} = cache, _other), do: cache

  @doc """
  Terminates all tracked in-flight fetch/decode tasks cleanly and clears
  `in_flight` tracking state.
  """
  @spec cancel_in_flight(t()) :: t()
  def cancel_in_flight(%__MODULE__{} = cache) do
    Enum.each(Map.keys(cache.in_flight_monitors), &Process.demonitor(&1, [:flush]))

    cache.in_flight_pids
    |> Map.values()
    |> stop_tasks()

    %{cache | in_flight: MapSet.new(), in_flight_pids: %{}, in_flight_monitors: %{}}
  end

  @doc """
  Pure cache lookup safe to call inside `render/2`.
  """
  @spec lookup(t(), binary() | nil) :: lookup_result()
  def lookup(%__MODULE__{} = cache, attachment_id) when is_binary(attachment_id) do
    cond do
      Map.has_key?(cache.entries, attachment_id) ->
        {:ok, Map.fetch!(cache.entries, attachment_id)}

      MapSet.member?(cache.in_flight, attachment_id) ->
        :loading

      Map.has_key?(cache.errors, attachment_id) ->
        {:error, Map.fetch!(cache.errors, attachment_id)}

      true ->
        :miss
    end
  end

  def lookup(%__MODULE__{}, _other), do: :miss

  @doc """
  Returns the number of currently cached decoded image handles.
  """
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{entries: entries}), do: map_size(entries)

  @doc """
  Requests decoding of `attachment_id` if not already cached, errored, or in
  flight.

  On cache hit, updates LRU recency without spawning work. On cache miss, starts
  an unlinked async task (under `Freechat.TUI.ImageTaskSupervisor` when running,
  else `Task.start/1`, or a custom `:task_starter`) that sends
  `{:image_cache_result, attachment_id, generation, result}` to `:caller`
  (default `self()`).
  """
  @spec request(t(), binary() | nil, term(), keyword()) :: t()
  def request(cache, attachment_id, scope, opts \\ [])

  def request(%__MODULE__{} = cache, attachment_id, scope, opts)
      when is_binary(attachment_id) and attachment_id != "" and is_list(opts) do
    cond do
      Map.has_key?(cache.entries, attachment_id) ->
        touch_entry(cache, attachment_id)

      Map.has_key?(cache.errors, attachment_id) or MapSet.member?(cache.in_flight, attachment_id) ->
        cache

      MapSet.size(cache.in_flight) >= cache.max_entries ->
        cache

      true ->
        spawn_fetch_decode(cache, attachment_id, scope, opts)
    end
  end

  def request(%__MODULE__{} = cache, _attachment_id, _scope, _opts), do: cache

  @doc """
  Prefetches up to `cache.max_entries` unique attachment IDs from `messages`
  (newest-first). Returns `cache` unchanged when `opts[:protocol] == :off`.
  """
  @spec prefetch_messages(t(), [map()], term(), keyword()) :: t()
  def prefetch_messages(cache, messages, scope, opts \\ [])

  def prefetch_messages(%__MODULE__{} = cache, messages, scope, opts)
      when is_list(messages) and is_list(opts) do
    if Keyword.get(opts, :protocol) == :off do
      cache
    else
      messages
      |> extract_attachment_ids(cache.max_entries)
      |> Enum.reverse()
      |> Enum.reduce(cache, &request(&2, &1, scope, opts))
    end
  end

  def prefetch_messages(%__MODULE__{} = cache, _messages, _scope, _opts), do: cache

  @doc """
  Applies an async decode completion message `{attachment_id, generation, result}`.

  Silently drops stale results whose `generation` does not match the current
  cache generation, enforces `max_entries` LRU eviction on `{:ok, image}`, and
  bounds cached errors to `max_errors`.
  """
  @spec put_result(
          t(),
          term(),
          non_neg_integer(),
          {:ok, ImageWidget.t()} | {:error, term()} | term()
        ) ::
          t()
  def put_result(%__MODULE__{generation: gen} = cache, _attachment_id, result_gen, _result)
      when result_gen != gen do
    cache
  end

  def put_result(%__MODULE__{} = cache, attachment_id, _gen, {:ok, %ImageWidget{} = image})
      when is_binary(attachment_id) and attachment_id != "" do
    next_seq = cache.seq + 1
    entries = Map.put(cache.entries, attachment_id, image)
    entry_bytes = Map.put(cache.entry_bytes, attachment_id, estimate_image_bytes(image))
    errors = Map.delete(cache.errors, attachment_id)
    access = Map.put(cache.access, attachment_id, next_seq)
    in_flight = MapSet.delete(cache.in_flight, attachment_id)
    in_flight_pids = Map.delete(cache.in_flight_pids, attachment_id)
    in_flight_monitors = demonitor_attachment_ids(cache.in_flight_monitors, [attachment_id])

    {entries, entry_bytes, access} =
      evict_entries_over(entries, entry_bytes, access, cache.max_entries, cache.max_bytes)

    %{
      cache
      | seq: next_seq,
        entries: entries,
        entry_bytes: entry_bytes,
        errors: errors,
        access: access,
        in_flight: in_flight,
        in_flight_pids: in_flight_pids,
        in_flight_monitors: in_flight_monitors
    }
  end

  def put_result(%__MODULE__{} = cache, attachment_id, _gen, {:error, reason})
      when is_binary(attachment_id) and attachment_id != "" do
    store_error(cache, attachment_id, reason)
  end

  def put_result(%__MODULE__{} = cache, attachment_id, _gen, other)
      when is_binary(attachment_id) and attachment_id != "" do
    store_error(cache, attachment_id, {:invalid_result, other})
  end

  def put_result(%__MODULE__{} = cache, _attachment_id, _result_gen, _result), do: cache

  @doc """
  Handles a `:DOWN` monitor message for a tracked in-flight decode task.

  If `ref` matches an active in-flight task, removes it from `in_flight`,
  `in_flight_pids`, and `in_flight_monitors`, records `{:error, {:exit, reason}}`
  so the concurrency slot is released without triggering a retry storm, and
  returns `{:ok, attachment_id, updated_cache}`.

  Returns `:ignored` when `ref` does not match an active in-flight task.
  """
  @spec handle_down(t(), term(), term()) :: {:ok, binary(), t()} | :ignored
  def handle_down(%__MODULE__{} = cache, ref, reason) when is_reference(ref) do
    case Map.pop(cache.in_flight_monitors, ref) do
      {nil, _monitors} ->
        :ignored

      {attachment_id, monitors} ->
        updated_cache =
          %{cache | in_flight_monitors: monitors}
          |> store_error(attachment_id, {:exit, reason})

        {:ok, attachment_id, updated_cache}
    end
  end

  def handle_down(%__MODULE__{}, _ref, _reason), do: :ignored

  @doc """
  Computes the deterministic inline thumbnail row height for an attachment from
  its DB pixel dimensions using `ExRatatui.Image.render_size/4` (`:fit`), so
  placeholders and decoded images share identical vertical geometry.
  """
  @spec inline_image_rows(term(), term(), term(), term()) :: pos_integer()
  def inline_image_rows(
        attachment,
        inner_width,
        font_size \\ @default_font_size,
        max_rows \\ @default_max_rows
      )

  def inline_image_rows(%{width: w, height: h}, inner_width, {fw, fh}, max_rows)
      when is_integer(w) and w > 0 and is_integer(h) and h > 0 and
             is_integer(inner_width) and
             is_integer(fw) and fw > 0 and is_integer(fh) and fh > 0 and
             is_integer(max_rows) and max_rows > 0 do
    cols = max(inner_width, 1)
    {_rw, rh} = Image.render_size({w, h}, {cols, max_rows}, {fw, fh}, :fit)
    ceil(rh / fh) |> max(min(2, max_rows)) |> min(max_rows)
  end

  def inline_image_rows(_attachment, _inner_width, _font_size, max_rows)
      when is_integer(max_rows) and max_rows > 0 do
    min(4, max_rows)
  end

  def inline_image_rows(_attachment, _inner_width, _font_size, _max_rows), do: 2

  ## Private helpers

  defp positive_int(n, _default) when is_integer(n) and n > 0, do: n
  defp positive_int(_other, default), do: default

  defp touch_entry(%__MODULE__{} = cache, attachment_id) do
    next_seq = cache.seq + 1
    %{cache | seq: next_seq, access: Map.put(cache.access, attachment_id, next_seq)}
  end

  defp spawn_fetch_decode(%__MODULE__{} = cache, attachment_id, scope, opts) do
    generation = cache.generation
    caller = Keyword.get(opts, :caller, self())
    fetch_fn = Keyword.get(opts, :fetch_fn, &Chat.get_attachment_with_blob/2)
    decode_fn = Keyword.get(opts, :decode_fn, &default_decode/1)
    task_starter = Keyword.get(opts, :task_starter, &default_start_task/1)
    timeout_ms = positive_int(Keyword.get(opts, :timeout_ms), @default_decode_timeout_ms)

    task_opts = %{
      fetch_fn: fetch_fn,
      decode_fn: decode_fn,
      scope: scope,
      attachment_id: attachment_id,
      caller: caller,
      timeout_ms: timeout_ms
    }

    work = fn ->
      case run_monitored_fetch_decode(task_opts) do
        {:ok, result} ->
          if is_pid(caller) do
            send(caller, {:image_cache_result, attachment_id, generation, result})
          end

        :cancelled ->
          :ok
      end
    end

    case start_async(task_starter, work) do
      {:ok, pid} ->
        {in_flight_pids, in_flight_monitors} =
          track_in_flight_task(
            cache.in_flight_pids,
            cache.in_flight_monitors,
            attachment_id,
            pid,
            caller
          )

        %{
          cache
          | in_flight: MapSet.put(cache.in_flight, attachment_id),
            in_flight_pids: in_flight_pids,
            in_flight_monitors: in_flight_monitors
        }

      {:error, reason} ->
        store_error(cache, attachment_id, reason)
    end
  end

  defp track_in_flight_task(pids, monitors, attachment_id, pid, caller)
       when is_pid(pid) and pid != self() and pid != caller do
    next_pids = Map.put(pids, attachment_id, pid)

    next_monitors =
      if caller == self() do
        Map.put(monitors, Process.monitor(pid), attachment_id)
      else
        monitors
      end

    {next_pids, next_monitors}
  end

  defp track_in_flight_task(pids, monitors, _attachment_id, _pid, _caller), do: {pids, monitors}

  defp demonitor_attachment_ids(monitors, ids) when map_size(monitors) == 0 or ids == [],
    do: monitors

  defp demonitor_attachment_ids(monitors, ids) do
    id_set = MapSet.new(ids)

    Enum.reduce(monitors, monitors, fn {ref, att_id}, acc ->
      if MapSet.member?(id_set, att_id) do
        Process.demonitor(ref, [:flush])
        Map.delete(acc, ref)
      else
        acc
      end
    end)
  end

  defp run_monitored_fetch_decode(%{caller: caller} = task_opts) do
    if caller_alive?(caller) do
      do_run_monitored_fetch_decode(task_opts)
    else
      :cancelled
    end
  end

  defp caller_alive?(caller) when is_pid(caller), do: Process.alive?(caller)
  defp caller_alive?(_caller), do: true

  defp do_run_monitored_fetch_decode(%{caller: caller} = task_opts) do
    prev_trap = Process.flag(:trap_exit, true)
    caller_mref = if is_pid(caller), do: Process.monitor(caller), else: nil
    run_with_trapped_worker(task_opts, prev_trap, caller_mref)
  end

  defp run_with_trapped_worker(
         %{
           fetch_fn: fetch_fn,
           decode_fn: decode_fn,
           scope: scope,
           attachment_id: attachment_id,
           caller: caller,
           timeout_ms: timeout_ms
         },
         prev_trap,
         caller_mref
       ) do
    parent = self()
    callers = Process.get(:"$callers", [])
    ref = make_ref()

    worker_pid =
      spawn_link(fn ->
        Process.put(:"$callers", [parent | callers])
        result = safe_fetch_and_decode(fetch_fn, decode_fn, scope, attachment_id)
        send(parent, {:worker_result, ref, result})
      end)

    await_worker(worker_pid, ref, caller_mref, caller, timeout_ms)
  after
    if is_reference(caller_mref), do: Process.demonitor(caller_mref, [:flush])
    Process.flag(:trap_exit, prev_trap)
  end

  defp await_worker(worker_pid, ref, caller_mref, caller, timeout_ms) do
    receive do
      {:worker_result, ^ref, result} ->
        flush_worker_exit(worker_pid)
        {:ok, result}

      {:EXIT, ^worker_pid, :normal} ->
        {:ok, drain_worker_result(ref)}

      {:EXIT, ^worker_pid, reason} ->
        {:ok, {:error, {:exit, reason}}}

      {:DOWN, ^caller_mref, :process, ^caller, _reason} when is_reference(caller_mref) ->
        kill_and_await_worker(worker_pid)
        :cancelled

      {:EXIT, _other_pid, _reason} ->
        kill_and_await_worker(worker_pid)
        :cancelled
    after
      timeout_ms ->
        kill_and_await_worker(worker_pid)
        {:ok, {:error, :timeout}}
    end
  end

  defp drain_worker_result(ref) do
    receive do
      {:worker_result, ^ref, result} -> result
    after
      0 -> {:error, {:exit, :normal}}
    end
  end

  defp flush_worker_exit(worker_pid) do
    receive do
      {:EXIT, ^worker_pid, _reason} -> :ok
    after
      @worker_exit_flush_ms -> :ok
    end
  end

  defp kill_and_await_worker(worker_pid) do
    mref = Process.monitor(worker_pid)
    Process.unlink(worker_pid)
    Process.exit(worker_pid, :kill)

    receive do
      {:DOWN, ^mref, :process, ^worker_pid, _reason} -> :ok
    after
      @worker_kill_timeout_ms ->
        Process.demonitor(mref, [:flush])
        :ok
    end

    receive do
      {:EXIT, ^worker_pid, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp stop_tasks(pids) do
    me = self()

    targets =
      pids
      |> Enum.filter(&(is_pid(&1) and &1 != me and Process.alive?(&1)))
      |> Enum.uniq()
      |> Enum.map(fn pid -> {pid, Process.monitor(pid)} end)

    # Signal tasks directly instead of calling Task.Supervisor.terminate_child/2
    # so a slow Rustler NIF decode cannot head-of-line block the global supervisor.
    Enum.each(targets, fn {pid, _mref} -> Process.exit(pid, :shutdown) end)
    pending = Map.new(targets, fn {pid, mref} -> {mref, pid} end)

    remaining = await_tasks_down(pending, deadline_ms())

    if map_size(remaining) > 0 do
      Enum.each(remaining, fn {_mref, pid} -> Process.exit(pid, :kill) end)
      still_alive = await_tasks_down(remaining, deadline_ms())
      Enum.each(still_alive, fn {mref, _pid} -> Process.demonitor(mref, [:flush]) end)
    end

    :ok
  end

  defp deadline_ms, do: System.monotonic_time(:millisecond) + @task_shutdown_timeout_ms

  defp await_tasks_down(pending, _deadline) when map_size(pending) == 0, do: pending

  defp await_tasks_down(pending, deadline) do
    remaining_ms = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:DOWN, mref, :process, _pid, _reason} when is_map_key(pending, mref) ->
        await_tasks_down(Map.delete(pending, mref), deadline)
    after
      remaining_ms ->
        pending
    end
  end

  defp default_decode(bytes) when is_binary(bytes) do
    Image.new(bytes, protocol: :auto, resize: :fit)
  end

  defp default_start_task(fun) when is_function(fun, 0) do
    case Process.whereis(ImageTaskSupervisor) do
      pid when is_pid(pid) -> start_supervised_task(pid, fun)
      nil -> Task.start(fun)
    end
  end

  defp start_supervised_task(sup_pid, fun) do
    case Task.Supervisor.start_child(sup_pid, fun) do
      {:error, :max_children} -> {:error, :max_children}
      other -> other
    end
  catch
    :exit, _reason -> Task.start(fun)
  end

  defp start_async(task_starter, work) do
    case task_starter.(work) do
      {:ok, pid} when is_pid(pid) -> {:ok, pid}
      :ok -> {:ok, nil}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:task_start_failed, other}}
    end
  rescue
    error -> {:error, {:task_start_exception, error}}
  catch
    kind, reason -> {:error, {:task_start_exit, kind, reason}}
  end

  defp safe_fetch_and_decode(fetch_fn, decode_fn, scope, attachment_id) do
    case fetch_fn.(scope, attachment_id) do
      {:ok, _attachment, bytes} when is_binary(bytes) ->
        normalize_decode_result(decode_fn.(bytes))

      {:ok, bytes} when is_binary(bytes) ->
        normalize_decode_result(decode_fn.(bytes))

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_fetch_result, other}}
    end
  rescue
    error -> {:error, {:exception, error}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp normalize_decode_result({:ok, %ImageWidget{} = image}), do: {:ok, image}
  defp normalize_decode_result({:error, reason}), do: {:error, reason}
  defp normalize_decode_result(other), do: {:error, {:unexpected_decode_result, other}}

  defp store_error(%__MODULE__{} = cache, attachment_id, reason) do
    next_seq = cache.seq + 1
    errors = Map.put(cache.errors, attachment_id, reason)
    entries = Map.delete(cache.entries, attachment_id)
    entry_bytes = Map.delete(cache.entry_bytes, attachment_id)
    access = Map.put(cache.access, attachment_id, next_seq)
    in_flight = MapSet.delete(cache.in_flight, attachment_id)
    in_flight_pids = Map.delete(cache.in_flight_pids, attachment_id)
    in_flight_monitors = demonitor_attachment_ids(cache.in_flight_monitors, [attachment_id])

    {errors, access} = evict_if_over(errors, access, cache.max_errors)

    %{
      cache
      | seq: next_seq,
        entries: entries,
        entry_bytes: entry_bytes,
        errors: errors,
        access: access,
        in_flight: in_flight,
        in_flight_pids: in_flight_pids,
        in_flight_monitors: in_flight_monitors
    }
  end

  defp estimate_image_bytes(%ImageWidget{state: ref} = widget) when is_reference(ref) do
    case Image.dimensions(widget) do
      {w, h} when is_integer(w) and w > 0 and is_integer(h) and h > 0 -> w * h * 4
      _ -> 0
    end
  rescue
    _ -> 0
  catch
    _, _ -> 0
  end

  defp estimate_image_bytes(_widget), do: 0

  defp evict_entries_over(entries, entry_bytes, access, max_entries, max_bytes) do
    total_bytes = entry_bytes |> Map.values() |> Enum.sum()

    cond do
      map_size(entries) > max_entries ->
        lru_key = Enum.min_by(Map.keys(entries), &Map.get(access, &1, 0))

        evict_entries_over(
          Map.delete(entries, lru_key),
          Map.delete(entry_bytes, lru_key),
          Map.delete(access, lru_key),
          max_entries,
          max_bytes
        )

      total_bytes > max_bytes and map_size(entries) > 1 ->
        lru_key = Enum.min_by(Map.keys(entries), &Map.get(access, &1, 0))

        evict_entries_over(
          Map.delete(entries, lru_key),
          Map.delete(entry_bytes, lru_key),
          Map.delete(access, lru_key),
          max_entries,
          max_bytes
        )

      true ->
        {entries, entry_bytes, access}
    end
  end

  defp evict_if_over(map, access, limit) when map_size(map) <= limit do
    {map, access}
  end

  defp evict_if_over(map, access, limit) do
    lru_key = Enum.min_by(Map.keys(map), &Map.get(access, &1, 0))
    evict_if_over(Map.delete(map, lru_key), Map.delete(access, lru_key), limit)
  end

  defp extract_attachment_ids(messages, limit) do
    messages
    |> Enum.reverse()
    |> Enum.flat_map(&message_attachment_ids/1)
    |> Enum.uniq()
    |> Enum.take(limit)
  end

  defp message_attachment_ids(%{attachments: attachments}) when is_list(attachments) do
    for %{id: id} <- attachments, is_binary(id), id != "", do: id
  end

  defp message_attachment_ids(_other), do: []
end
