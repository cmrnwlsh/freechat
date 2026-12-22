defmodule Freechat.TUI.ImageCacheTest do
  use Freechat.DataCase, async: false

  alias ExRatatui.Image
  alias ExRatatui.Widgets.Image, as: ImageWidget
  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.TUI.ImageCache

  @logo_path Path.expand("../../../deps/ex_ratatui/assets/logo.png", __DIR__)

  defp register_user!(username) do
    {:ok, user} =
      Accounts.register_user(%{
        username: username,
        display_name: String.capitalize(username),
        password: "supersecretpassword"
      })

    user
  end

  defp decode_logo! do
    {:ok, img} = @logo_path |> File.read!() |> Image.new(protocol: :auto, resize: :fit)
    img
  end

  describe "real DB attachment async decode and authorization" do
    test "fetches via Chat.get_attachment_with_blob/2, decodes PNG asynchronously, and rejects unauthorized users" do
      Chat.ensure_default_rooms!()
      alice = register_user!("cache_alice")
      bob = register_user!("cache_bob")
      alice_scope = Scope.for_user(alice)
      bob_scope = Scope.for_user(bob)

      {:ok, private_room} =
        Chat.create_channel(alice_scope, %{
          name: "secret-images",
          kind: :private,
          topic: "Private photos"
        })

      png_bytes = File.read!(@logo_path)

      {:ok, message} =
        Chat.send_message(alice_scope, private_room.id, "", :web,
          attachments: [%{filename: "logo.png", data: png_bytes}]
        )

      [att] = message.attachments
      assert %Ecto.Association.NotLoaded{} = att.blob

      # Authorized member (alice) loads and decodes via default DB + ExRatatui.Image + ImageTaskSupervisor
      cache = ImageCache.new()
      assert ImageCache.lookup(cache, att.id) == :miss

      cache = ImageCache.request(cache, att.id, alice_scope)
      assert ImageCache.lookup(cache, att.id) == :loading

      att_id = att.id
      assert_receive {:image_cache_result, ^att_id, 0, {:ok, %ImageWidget{} = img}}, 5_000

      cache = ImageCache.put_result(cache, att_id, 0, {:ok, img})
      assert ImageCache.lookup(cache, att_id) == {:ok, img}
      assert ImageCache.size(cache) == 1
      assert Image.dimensions(img) == {att.width, att.height}

      # Unauthorized non-member (bob) receives {:error, :unauthorized} and caches it without retrying
      bob_cache = ImageCache.new() |> ImageCache.request(att_id, bob_scope)
      assert ImageCache.lookup(bob_cache, att_id) == :loading
      assert_receive {:image_cache_result, ^att_id, 0, {:error, :unauthorized}}, 5_000

      bob_cache = ImageCache.put_result(bob_cache, att_id, 0, {:error, :unauthorized})
      assert ImageCache.lookup(bob_cache, att_id) == {:error, :unauthorized}
      assert ImageCache.size(bob_cache) == 0

      # Second request on cached error does not spawn another fetch
      bob_cache_again = ImageCache.request(bob_cache, att_id, bob_scope)
      assert bob_cache_again == bob_cache
      refute_receive {:image_cache_result, ^att_id, _, _}, 100
    end
  end

  describe "LRU eviction, touch-on-hit, and generation reset" do
    test "enforces max_entries=8 LRU bound and preserves recently touched entries" do
      img = decode_logo!()

      cache =
        Enum.reduce(1..8, ImageCache.new(), fn i, acc ->
          ImageCache.put_result(acc, "att-#{i}", 0, {:ok, img})
        end)

      assert ImageCache.size(cache) == 8

      # Touch att-1 via request/4 -> no task spawned, att-1 becomes most recently used
      test_pid = self()

      cache =
        ImageCache.request(cache, "att-1", :scope,
          task_starter: fn _fun ->
            send(test_pid, :unexpected_spawn)
            {:ok, self()}
          end
        )

      refute_received :unexpected_spawn

      # Inserting att-9 evicts att-2 (oldest untouched), keeping att-1 and att-3..att-9
      cache = ImageCache.put_result(cache, "att-9", 0, {:ok, img})

      assert ImageCache.size(cache) == 8
      assert ImageCache.lookup(cache, "att-1") == {:ok, img}
      assert ImageCache.lookup(cache, "att-2") == :miss
      assert ImageCache.lookup(cache, "att-9") == {:ok, img}

      for i <- 3..8 do
        assert ImageCache.lookup(cache, "att-#{i}") == {:ok, img}
      end
    end

    test "reset/1 clears handles/errors/in_flight and drops stale generation results" do
      img = decode_logo!()
      test_pid = self()

      cache =
        ImageCache.new()
        |> ImageCache.put_result("cached-1", 0, {:ok, img})
        |> ImageCache.put_result("failed-1", 0, {:error, :invalid})
        |> ImageCache.request("slow-1", :scope,
          task_starter: fn _fun ->
            send(test_pid, :started_slow)
            {:ok, self()}
          end
        )

      assert_received :started_slow
      assert ImageCache.size(cache) == 1
      assert ImageCache.lookup(cache, "slow-1") == :loading

      reset_cache = ImageCache.reset(cache)
      assert reset_cache.generation == 1
      assert ImageCache.size(reset_cache) == 0
      assert ImageCache.lookup(reset_cache, "cached-1") == :miss
      assert ImageCache.lookup(reset_cache, "failed-1") == :miss
      assert ImageCache.lookup(reset_cache, "slow-1") == :miss

      # Late result from generation 0 is ignored
      after_stale = ImageCache.put_result(reset_cache, "slow-1", 0, {:ok, img})
      assert after_stale == reset_cache
      assert ImageCache.size(after_stale) == 0

      # Result from current generation 1 is accepted
      after_fresh = ImageCache.put_result(reset_cache, "slow-1", 1, {:ok, img})
      assert ImageCache.lookup(after_fresh, "slow-1") == {:ok, img}
      assert ImageCache.size(after_fresh) == 1
    end
  end

  describe "in-flight deduplication, error handling, and prefetch_messages/4" do
    test "deduplicates in-flight requests and handles fetch/decode exceptions without leaking in_flight" do
      test_pid = self()
      counter = :counters.new(1, [])

      starter = fn _fun ->
        :counters.add(counter, 1, 1)
        {:ok, self()}
      end

      cache = ImageCache.new()
      cache = ImageCache.request(cache, "dup-1", :scope, task_starter: starter)
      cache = ImageCache.request(cache, "dup-1", :scope, task_starter: starter)
      assert :counters.get(counter, 1) == 1
      assert ImageCache.lookup(cache, "dup-1") == :loading

      # Exception inside decode_fn returns {:error, {:exception, _}} cleanly
      cache =
        ImageCache.request(cache, "boom-1", :scope,
          caller: test_pid,
          fetch_fn: fn :scope, "boom-1" -> {:ok, <<1, 2, 3>>} end,
          decode_fn: fn _bytes -> raise "decode crash" end
        )

      assert_receive {:image_cache_result, "boom-1", 0, {:error, {:exception, %RuntimeError{}}}},
                     2_000

      cache = ImageCache.put_result(cache, "boom-1", 0, {:error, :decode_failed})
      assert ImageCache.lookup(cache, "boom-1") == {:error, :decode_failed}
      refute MapSet.member?(cache.in_flight, "boom-1")

      # Error cache evicts oldest when exceeding max_errors
      small_err =
        ImageCache.new(max_errors: 2)
        |> ImageCache.put_result("e1", 0, {:error, :a})
        |> ImageCache.put_result("e2", 0, {:error, :b})
        |> ImageCache.put_result("e3", 0, {:error, :c})

      assert ImageCache.lookup(small_err, "e1") == :miss
      assert ImageCache.lookup(small_err, "e2") == {:error, :b}
      assert ImageCache.lookup(small_err, "e3") == {:error, :c}
    end

    test "prefetch_messages/4 is a no-op when :off and prefetches newest-first up to max_entries" do
      test_pid = self()

      messages = [
        %{id: "m1", attachments: [%{id: "a1"}]},
        %{id: "m2", attachments: %Ecto.Association.NotLoaded{}},
        %{id: "m3", attachments: nil},
        %{id: "m4", attachments: [%{id: "a2"}]},
        %{id: "m5", attachments: [%{id: "a3"}, %{id: "a2"}]}
      ]

      starter = fn fun ->
        send(test_pid, {:spawned, fun})
        {:ok, self()}
      end

      # :off does nothing
      off_cache =
        ImageCache.new(max_entries: 2)
        |> ImageCache.prefetch_messages(messages, :scope, protocol: :off, task_starter: starter)

      assert MapSet.size(off_cache.in_flight) == 0
      refute_received {:spawned, _}

      # Active protocol prefetches newest 2 unique IDs (a3, a2), skipping a1 and unloaded attachments
      cache =
        ImageCache.new(max_entries: 2)
        |> ImageCache.prefetch_messages(messages, :scope,
          protocol: :halfblocks,
          task_starter: starter
        )

      assert MapSet.equal?(cache.in_flight, MapSet.new(["a2", "a3"]))
      refute MapSet.member?(cache.in_flight, "a1")
    end

    test "monitored worker turns untrappable :kill exits in fetch_fn or decode_fn into clean errors" do
      cache =
        ImageCache.new()
        |> ImageCache.request("kill-fetch", :scope,
          fetch_fn: fn _, _ -> Process.exit(self(), :kill) end
        )
        |> ImageCache.request("kill-decode", :scope,
          fetch_fn: fn _, _ -> {:ok, <<1, 2, 3>>} end,
          decode_fn: fn _ -> Process.exit(self(), :kill) end
        )

      assert_receive {:image_cache_result, "kill-fetch", 0, {:error, {:exit, :killed}}}, 2_000
      assert_receive {:image_cache_result, "kill-decode", 0, {:error, {:exit, :killed}}}, 2_000

      cache =
        cache
        |> ImageCache.put_result("kill-fetch", 0, {:error, {:exit, :killed}})
        |> ImageCache.put_result("kill-decode", 0, {:error, {:exit, :killed}})

      assert MapSet.size(cache.in_flight) == 0
      assert ImageCache.lookup(cache, "kill-fetch") == {:error, {:exit, :killed}}
      assert ImageCache.lookup(cache, "kill-decode") == {:error, {:exit, :killed}}
    end

    test "bounds burst in_flight concurrency to max_entries and ignores non-binary put_result IDs" do
      counter = :counters.new(1, [])

      starter = fn _fun ->
        :counters.add(counter, 1, 1)
        {:ok, self()}
      end

      messages = for i <- 1..10, do: %{id: "m-#{i}", attachments: [%{id: "att-#{i}"}]}

      cache =
        Enum.reduce(1..10, ImageCache.new(max_entries: 3), fn n, acc ->
          ImageCache.prefetch_messages(acc, Enum.take(messages, n), :scope,
            protocol: :halfblocks,
            task_starter: starter
          )
        end)

      assert MapSet.size(cache.in_flight) == 3
      assert :counters.get(counter, 1) == 3

      # Additional direct request is suppressed while in_flight == max_entries
      same_cache = ImageCache.request(cache, "att-99", :scope, task_starter: starter)
      assert same_cache == cache
      assert :counters.get(counter, 1) == 3

      # Completing one in-flight item frees a slot for the next request
      [done_id | _] = MapSet.to_list(cache.in_flight)
      cache = ImageCache.put_result(cache, done_id, 0, {:error, :failed})
      assert MapSet.size(cache.in_flight) == 2

      cache = ImageCache.request(cache, "att-99", :scope, task_starter: starter)
      assert MapSet.size(cache.in_flight) == 3
      assert MapSet.member?(cache.in_flight, "att-99")
      assert :counters.get(counter, 1) == 4

      # Non-binary and empty-string IDs in put_result/4 are safe no-ops
      img = decode_logo!()
      assert ImageCache.put_result(cache, nil, 0, {:ok, :x}) == cache
      assert ImageCache.put_result(cache, 123, 0, {:error, :bad}) == cache
      assert ImageCache.put_result(cache, "", 0, {:ok, img}) == cache
    end
  end

  describe "inline_image_rows/4" do
    test "matches ExRatatui.Image.render_size/4 across aspect ratios, font sizes, and fallbacks" do
      # 1920x1080 in 36x8 @ {10, 20} -> render_size = {284, 160} -> ceil(160/20) = 8
      assert ImageCache.inline_image_rows(%{width: 1920, height: 1080}, 36, {10, 20}, 8) == 8

      # 1600x200 banner in 36x8 @ {10, 20} -> render_size = {360, 45} -> ceil(45/20) = 3
      assert ImageCache.inline_image_rows(%{width: 1600, height: 200}, 36, {10, 20}, 8) == 3

      # 16x16 tiny icon clamped to minimum 2 rows (when max_rows >= 2)
      assert ImageCache.inline_image_rows(%{width: 16, height: 16}, 36, {10, 20}, 8) == 2

      # Respects max_rows=1 without exceeding max_rows
      assert ImageCache.inline_image_rows(%{width: 16, height: 16}, 36, {10, 20}, 1) == 1

      # HiDPI font size {20, 40}: 800x400 in 40x8 -> target 800x320 -> {640, 320} -> 8 rows
      assert ImageCache.inline_image_rows(%{width: 800, height: 400}, 40, {20, 40}, 8) == 8

      # Missing/invalid dimensions and non-integer inner_width fall back safely
      assert ImageCache.inline_image_rows(nil, 40, {10, 20}, 8) == 4
      assert ImageCache.inline_image_rows(%{width: nil, height: nil}, 40, {10, 20}, 3) == 3
      assert ImageCache.inline_image_rows(%{width: 100, height: 100}, nil, {10, 20}, 8) == 4
      assert ImageCache.inline_image_rows(%{width: 100, height: 100}, "40", {10, 20}, 8) == 4
      assert ImageCache.inline_image_rows(%{width: 100, height: 100}, nil, {10, 20}, 1) == 1
    end
  end

  describe "delete_many/2, cancel_in_flight/1, and worker cancellation lifecycle" do
    test "delete_many/2 evicts cached handle, error, access, and terminates active in-flight worker without affecting live entries" do
      img = decode_logo!()
      test_pid = self()

      blocking_fetch = fn _scope, id ->
        send(test_pid, {:worker_started, id, self()})

        receive do
          :never -> {:ok, <<>>}
        end
      end

      cache =
        ImageCache.new()
        |> ImageCache.put_result("live-ok", 0, {:ok, img})
        |> ImageCache.put_result("live-err", 0, {:error, :keep_me})
        |> ImageCache.put_result("del-ok", 0, {:ok, img})
        |> ImageCache.put_result("del-err", 0, {:error, :stale})
        |> ImageCache.request("del-inflight", :scope, fetch_fn: blocking_fetch)
        |> ImageCache.request("live-inflight", :scope, fetch_fn: blocking_fetch)

      assert_receive {:worker_started, "del-inflight", del_worker_pid}, 2_000
      assert_receive {:worker_started, "live-inflight", live_worker_pid}, 2_000

      del_outer_pid = Map.fetch!(cache.in_flight_pids, "del-inflight")
      live_outer_pid = Map.fetch!(cache.in_flight_pids, "live-inflight")
      assert Process.alive?(del_outer_pid)
      assert Process.alive?(del_worker_pid)

      prev_gen = cache.generation
      prev_seq = cache.seq

      updated =
        ImageCache.delete_many(cache, ["del-ok", "del-err", "del-inflight", nil, "", "unknown"])

      # Deleted entries, errors, access, in_flight, and in_flight_pids are gone; workers terminated synchronously
      assert updated.generation == prev_gen
      assert updated.seq == prev_seq
      assert ImageCache.lookup(updated, "del-ok") == :miss
      assert ImageCache.lookup(updated, "del-err") == :miss
      assert ImageCache.lookup(updated, "del-inflight") == :miss
      refute Map.has_key?(updated.access, "del-ok")
      refute Map.has_key?(updated.access, "del-err")
      refute MapSet.member?(updated.in_flight, "del-inflight")
      refute Map.has_key?(updated.in_flight_pids, "del-inflight")
      refute Process.alive?(del_outer_pid)
      refute Process.alive?(del_worker_pid)

      # Live entries and unrelated in-flight workers remain completely intact
      assert ImageCache.size(updated) == 1
      assert ImageCache.lookup(updated, "live-ok") == {:ok, img}
      assert ImageCache.lookup(updated, "live-err") == {:error, :keep_me}
      assert ImageCache.lookup(updated, "live-inflight") == :loading
      assert Process.alive?(live_outer_pid)
      assert Process.alive?(live_worker_pid)

      # Idempotent second call and cleanup of remaining live worker
      assert ImageCache.delete_many(updated, ["del-ok", "del-inflight"]) == updated
      _ = ImageCache.cancel_in_flight(updated)
      refute Process.alive?(live_outer_pid)
      refute Process.alive?(live_worker_pid)
      refute_receive {:image_cache_result, "del-inflight", _, _}, 50
    end

    test "reset/1 and cancel_in_flight/1 terminate both outer tasks and inner workers before returning" do
      test_pid = self()

      blocking_fetch = fn _scope, id ->
        send(test_pid, {:worker_started, id, self()})

        receive do
          :never -> {:ok, <<>>}
        end
      end

      # 1. cancel_in_flight/1 stops supervised and unsupervised tasks + inner workers synchronously
      cache =
        ImageCache.new()
        |> ImageCache.request("sup-1", :scope, fetch_fn: blocking_fetch)
        |> ImageCache.request("raw-1", :scope,
          fetch_fn: blocking_fetch,
          task_starter: &Task.start/1
        )

      assert_receive {:worker_started, "sup-1", sup_worker}, 2_000
      assert_receive {:worker_started, "raw-1", raw_worker}, 2_000
      sup_outer = Map.fetch!(cache.in_flight_pids, "sup-1")
      raw_outer = Map.fetch!(cache.in_flight_pids, "raw-1")

      cancelled = ImageCache.cancel_in_flight(cache)
      assert MapSet.size(cancelled.in_flight) == 0
      assert cancelled.in_flight_pids == %{}
      refute Process.alive?(sup_outer)
      refute Process.alive?(sup_worker)
      refute Process.alive?(raw_outer)
      refute Process.alive?(raw_worker)
      refute_receive {:image_cache_result, _, _, _}, 50

      # 2. reset/1 also cancels active tasks + inner workers and bumps generation
      cache2 =
        ImageCache.new()
        |> ImageCache.request("room-1", :scope, fetch_fn: blocking_fetch)

      assert_receive {:worker_started, "room-1", room_worker}, 2_000
      room_outer = Map.fetch!(cache2.in_flight_pids, "room-1")

      reset_cache = ImageCache.reset(cache2)
      assert reset_cache.generation == 1
      assert MapSet.size(reset_cache.in_flight) == 0
      assert reset_cache.in_flight_pids == %{}
      refute Process.alive?(room_outer)
      refute Process.alive?(room_worker)
      refute_receive {:image_cache_result, "room-1", _, _}, 50
    end

    test "abrupt caller death and decode timeouts terminate inner fetch/decode workers cleanly" do
      test_pid = self()

      blocking_fetch = fn _scope, id ->
        send(test_pid, {:worker_started, id, self()})

        receive do
          :never -> {:ok, <<>>}
        end
      end

      # 1. Abrupt caller death (:kill) tears down outer task and inner worker via caller monitor
      caller_pid =
        spawn(fn ->
          receive do
            :stay -> :ok
          end
        end)

      cache =
        ImageCache.new()
        |> ImageCache.request("orphan-1", :scope,
          caller: caller_pid,
          fetch_fn: blocking_fetch
        )

      assert_receive {:worker_started, "orphan-1", orphan_worker}, 2_000
      orphan_outer = Map.fetch!(cache.in_flight_pids, "orphan-1")
      outer_mref = Process.monitor(orphan_outer)
      worker_mref = Process.monitor(orphan_worker)

      Process.exit(caller_pid, :kill)
      assert_receive {:DOWN, ^worker_mref, :process, ^orphan_worker, _}, 2_000
      assert_receive {:DOWN, ^outer_mref, :process, ^orphan_outer, _}, 2_000

      # 2. Timeout kills stalled inner worker and delivers {:error, :timeout} cleanly
      _timeout_cache =
        ImageCache.new()
        |> ImageCache.request("slow-timeout", :scope,
          fetch_fn: blocking_fetch,
          timeout_ms: 50
        )

      assert_receive {:worker_started, "slow-timeout", slow_worker}, 2_000
      assert_receive {:image_cache_result, "slow-timeout", 0, {:error, :timeout}}, 2_000
      refute Process.alive?(slow_worker)
    end
  end

  describe "handle_down/3 task monitoring" do
    test "releases crashed outer task slot, ignores unknown refs, and demonitors on normal lifecycle transitions" do
      test_pid = self()

      blocking_fetch = fn _scope, id ->
        send(test_pid, {:mon_worker_started, id, self()})

        receive do
          :never -> {:ok, <<>>}
        end
      end

      # 1. Outer task killed -> caller gets {:DOWN, ref, :process, pid, :killed} and slot is freed
      cache =
        ImageCache.new(max_entries: 1)
        |> ImageCache.request("crash-1", :scope, fetch_fn: blocking_fetch)

      assert_receive {:mon_worker_started, "crash-1", _worker_1}, 2_000
      outer_1 = Map.fetch!(cache.in_flight_pids, "crash-1")
      assert map_size(cache.in_flight_monitors) == 1

      # Slot is full so a second request is suppressed while crash-1 is in flight
      assert ImageCache.request(cache, "after-crash", :scope, fetch_fn: blocking_fetch) == cache

      Process.exit(outer_1, :kill)
      assert_receive {:DOWN, down_ref, :process, ^outer_1, :killed}, 2_000

      assert {:ok, "crash-1", updated} = ImageCache.handle_down(cache, down_ref, :killed)
      assert MapSet.size(updated.in_flight) == 0
      assert updated.in_flight_pids == %{}
      assert updated.in_flight_monitors == %{}
      assert ImageCache.lookup(updated, "crash-1") == {:error, {:exit, :killed}}

      # Freed slot can immediately accept the next request
      updated = ImageCache.request(updated, "after-crash", :scope, fetch_fn: blocking_fetch)
      assert_receive {:mon_worker_started, "after-crash", _worker_2}, 2_000
      assert ImageCache.lookup(updated, "after-crash") == :loading
      assert map_size(updated.in_flight_monitors) == 1

      # Unknown ref and non-reference are ignored safely
      assert ImageCache.handle_down(updated, make_ref(), :killed) == :ignored
      assert ImageCache.handle_down(updated, :not_a_ref, :killed) == :ignored

      # 2. cancel_in_flight/1 demonitors and flushes :DOWN
      cancelled = ImageCache.cancel_in_flight(updated)
      assert cancelled.in_flight_monitors == %{}
      refute_receive {:DOWN, _, :process, _, _}, 50

      # 3. delete_many/2 demonitors and flushes :DOWN
      cache_del =
        ImageCache.new()
        |> ImageCache.request("del-mon", :scope, fetch_fn: blocking_fetch)

      assert_receive {:mon_worker_started, "del-mon", _}, 2_000
      assert map_size(cache_del.in_flight_monitors) == 1
      after_del = ImageCache.delete_many(cache_del, ["del-mon"])
      assert after_del.in_flight_monitors == %{}
      refute_receive {:DOWN, _, :process, _, _}, 50

      # 4. reset/1 demonitors and flushes :DOWN
      cache_rst =
        ImageCache.new()
        |> ImageCache.request("rst-mon", :scope, fetch_fn: blocking_fetch)

      assert_receive {:mon_worker_started, "rst-mon", _}, 2_000
      assert map_size(cache_rst.in_flight_monitors) == 1
      after_rst = ImageCache.reset(cache_rst)
      assert after_rst.in_flight_monitors == %{}
      refute_receive {:DOWN, _, :process, _, _}, 50

      # 5. put_result/4 demonitors and flushes :DOWN
      img = decode_logo!()

      cache_ok =
        ImageCache.new()
        |> ImageCache.request("ok-mon", :scope, fetch_fn: blocking_fetch)

      assert_receive {:mon_worker_started, "ok-mon", _}, 2_000
      ok_outer = Map.fetch!(cache_ok.in_flight_pids, "ok-mon")
      assert map_size(cache_ok.in_flight_monitors) == 1

      after_ok = ImageCache.put_result(cache_ok, "ok-mon", 0, {:ok, img})
      assert after_ok.in_flight_monitors == %{}
      Process.exit(ok_outer, :kill)
      refute_receive {:DOWN, _, :process, ^ok_outer, _}, 50

      # 6. Separate caller does not add a monitor to self()
      caller_pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      other_caller_cache =
        ImageCache.new()
        |> ImageCache.request("other-caller", :scope,
          caller: caller_pid,
          fetch_fn: blocking_fetch
        )

      assert_receive {:mon_worker_started, "other-caller", _}, 2_000
      assert other_caller_cache.in_flight_monitors == %{}
      _ = ImageCache.cancel_in_flight(other_caller_cache)
      send(caller_pid, :stop)
    end

    test "reset/1 shuts down multiple exit-trapping tasks within a single shared deadline" do
      test_pid = self()

      spawn_stubborn = fn fun ->
        pid =
          spawn(fn ->
            Process.flag(:trap_exit, true)
            fun.()
          end)

        {:ok, pid}
      end

      stubborn_fetch = fn _scope, id ->
        send(test_pid, {:stubborn_started, id, self()})

        receive do
          :never -> {:ok, <<>>}
        end
      end

      cache =
        Enum.reduce(1..4, ImageCache.new(max_entries: 4), fn i, acc ->
          ImageCache.request(acc, "stubborn-#{i}", :scope,
            fetch_fn: stubborn_fetch,
            task_starter: spawn_stubborn
          )
        end)

      pids =
        for i <- 1..4 do
          id = "stubborn-#{i}"
          assert_receive {:stubborn_started, ^id, pid}, 2_000
          pid
        end

      started_ms = System.monotonic_time(:millisecond)
      _ = ImageCache.reset(cache)
      elapsed_ms = System.monotonic_time(:millisecond) - started_ms

      assert elapsed_ms < 1_500
      assert Enum.all?(pids, &(not Process.alive?(&1)))
    end
  end
end
