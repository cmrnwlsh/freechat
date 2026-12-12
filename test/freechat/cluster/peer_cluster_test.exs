defmodule Freechat.Cluster.PeerClusterTest do
  use Freechat.DataCase, async: false

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias FreechatWeb.Presence

  @peer_apps [:freechat, :phoenix, :ecto_sql, :logger, :bcrypt_elixir]

  defp ensure_distributed_primary! do
    started_here? = not Node.alive?()

    if started_here? do
      _ = System.cmd("epmd", ["-daemon"])
      {:ok, _} = Node.start(:"freechat_primary_test@127.0.0.1", :longnames)
      :erlang.set_cookie(:freechat_peer_test_cookie)
    end

    {started_here?, :erlang.get_cookie()}
  end

  defp start_worker_peer!(cookie) do
    paths = Enum.flat_map(:code.get_path(), fn p -> [~c"-pa", p] end)
    cookie_charlist = cookie |> Atom.to_string() |> String.to_charlist()

    {:ok, peer, worker} =
      :peer.start_link(%{
        name: :freechat_worker_test,
        host: ~c"127.0.0.1",
        longnames: true,
        args: [~c"-setcookie", cookie_charlist | paths]
      })

    true = Node.connect(worker)
    copy_app_env_to_worker(worker)

    :ok =
      :erpc.call(worker, Application, :put_env, [
        :freechat,
        Freechat.DB,
        [mode: :rpc, role: :worker, primary_node: node(), rpc_timeout: 10_000]
      ])

    :ok =
      :erpc.call(worker, Application, :put_env, [
        :freechat,
        Freechat.Cluster.Connector,
        [nodes: [node()], interval_ms: 5_000]
      ])

    :ok =
      :erpc.call(worker, Application, :put_env, [
        :freechat,
        :ssh,
        [enabled: false, port: 0, system_dir: nil]
      ])

    :ok =
      :erpc.call(worker, Application, :put_env, [:freechat, :bootstrap_default_rooms, false])

    :ok =
      :erpc.call(worker, Application, :put_env, [
        :freechat,
        FreechatWeb.Endpoint,
        [server: false, secret_key_base: String.duplicate("a", 64)]
      ])

    {:ok, _} = :erpc.call(worker, Application, :ensure_all_started, [:freechat])
    {peer, worker}
  end

  defp copy_app_env_to_worker(worker) do
    Enum.each(@peer_apps, fn app ->
      _ = :erpc.call(worker, Application, :load, [app])

      app
      |> Application.get_all_env()
      |> Enum.each(fn {k, v} ->
        :ok = :erpc.call(worker, Application, :put_env, [app, k, v])
      end)
    end)
  end

  defp wait_until(fun, timeout_ms \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(50)
        do_wait_until(fun, deadline)
      else
        false
      end
    end
  end

  test "worker peer node routes DB writes/reads via :erpc, syncs PubSub, and merges Presence" do
    {started_here?, cookie} = ensure_distributed_primary!()
    {peer, worker} = start_worker_peer!(cookie)

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        _, _ -> :ok
      end

      if started_here? and Node.alive?() do
        _ = Node.stop()
      end
    end)

    # Worker has no local Repo process
    refute :erpc.call(worker, Freechat.DB, :local_repo?, [])
    assert :erpc.call(worker, Process, :whereis, [Freechat.Repo]) == nil
    assert :erpc.call(worker, Freechat.DB, :primary_node, []) == node()

    Chat.ensure_default_rooms!()

    {:ok, alice} =
      :erpc.call(worker, Accounts, :register_user, [
        %{
          username: "cluster_alice",
          display_name: "Cluster Alice",
          password: "supersecretpassword"
        }
      ])

    alice_scope = Scope.for_user(alice)

    {:ok, room} =
      :erpc.call(worker, Chat, :create_channel, [
        alice_scope,
        %{name: "beam-sync", topic: "ERPC verified", kind: :public}
      ])

    :ok = Chat.subscribe_user(alice_scope, room.id)

    {:ok, msg} =
      :erpc.call(worker, Chat, :send_message, [
        alice_scope,
        room.id,
        "clustered hello from worker",
        :ssh
      ])

    assert_receive {:new_message, ^msg}, 2_000

    # FTS5 search from worker node queries primary DB over :erpc
    hits = :erpc.call(worker, Chat, :search_messages, [alice_scope, "clustered", []])
    assert Enum.any?(hits, &(&1.message.id == msg.id))

    # Presence tracks :web on primary + :ssh on worker and merges transports on both nodes
    holder = :erpc.call(worker, Kernel, :spawn, [Process, :sleep, [10_000]])
    {:ok, _} = Presence.track_session(self(), alice, :web)
    {:ok, _} = :erpc.call(worker, Presence, :track_session, [holder, alice, :ssh])

    expected_primary = Atom.to_string(node())
    expected_worker = Atom.to_string(worker)

    assert wait_until(fn ->
             primary_list = Presence.list_online_users()
             worker_list = :erpc.call(worker, Presence, :list_online_users, [])

             p_entry = Enum.find(primary_list, &(&1.user_id == alice.id))
             w_entry = Enum.find(worker_list, &(&1.user_id == alice.id))

             p_entry != nil and w_entry != nil and
               p_entry.transports == [:ssh, :web] and
               w_entry.transports == [:ssh, :web] and
               expected_primary in p_entry.nodes and
               expected_worker in p_entry.nodes
           end)

    # Untrack on both nodes and verify clean removal replicates before stopping worker peer
    :ok = Presence.untrack(self(), Presence.topic(), alice.id)
    :ok = :erpc.call(worker, Presence, :untrack, [holder, Presence.topic(), alice.id])

    assert wait_until(fn ->
             not Enum.any?(Presence.list_online_users(), &(&1.user_id == alice.id))
           end)
  end
end
