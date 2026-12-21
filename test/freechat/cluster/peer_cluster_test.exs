defmodule Freechat.Cluster.PeerClusterTest do
  use Freechat.DataCase, async: false

  import Ecto.Query

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.Chat.{AttachmentBlob, Message, MessageAttachment, MessageReaction}
  alias Freechat.Repo
  alias FreechatWeb.Presence

  @peer_apps [:freechat, :phoenix, :ecto_sql, :logger, :bcrypt_elixir]

  @png_3x2_b64 """
  iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP8zwAFTDAGAwATKQED8NgHhAAAAABJRU5ErkJggg==
  """

  defp valid_png, do: Base.decode64!(@png_3x2_b64, ignore: :whitespace)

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

  defp register_on_worker!(worker, username, display_name) do
    {:ok, user} =
      :erpc.call(worker, Accounts, :register_user, [
        %{
          username: username,
          display_name: display_name,
          password: "supersecretpassword"
        }
      ])

    user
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

  defp assert_worker_db_and_fts(worker, alice_scope, room) do
    {:ok, msg} =
      :erpc.call(worker, Chat, :send_message, [
        alice_scope,
        room.id,
        "clustered hello from worker",
        :ssh
      ])

    assert_receive {:new_message, ^msg}, 2_000

    hits = :erpc.call(worker, Chat, :search_messages, [alice_scope, "clustered", []])
    assert Enum.any?(hits, &(&1.message.id == msg.id))
  end

  defp assert_worker_profile_bell_and_presence(worker, alice, alice_scope) do
    Phoenix.PubSub.subscribe(Freechat.PubSub, Accounts.profiles_topic())

    holder = :erpc.call(worker, Kernel, :spawn, [Process, :sleep, [20_000]])
    {:ok, _} = Presence.track_session(self(), alice, :web)
    {:ok, _} = :erpc.call(worker, Presence, :track_session, [holder, alice, :ssh])

    expected_primary = Atom.to_string(node())
    expected_worker = Atom.to_string(worker)

    assert wait_until(fn ->
             presence_merged?(worker, alice.id, expected_primary, expected_worker, nil)
           end)

    {:ok, updated_alice} =
      :erpc.call(worker, Accounts, :update_user_profile, [
        alice_scope,
        %{display_name: "Cluster Alice v2", status: "Shipping on worker"}
      ])

    assert Accounts.get_user!(alice.id).status == "Shipping on worker"
    assert_receive {:user_profile_updated, ^updated_alice}, 2_000

    {:ok, _} = Presence.update_session(self(), updated_alice, :web)
    {:ok, _} = :erpc.call(worker, Presence, :update_session, [holder, updated_alice, :ssh])

    assert wait_until(fn ->
             presence_merged?(
               worker,
               alice.id,
               expected_primary,
               expected_worker,
               "Shipping on worker"
             )
           end)

    {:ok, bell_user} =
      :erpc.call(worker, Accounts, :update_ssh_bell_mode, [alice_scope, :all])

    assert Accounts.get_user!(alice.id).ssh_bell_mode == :all
    assert_receive {:user_profile_updated, ^bell_user}, 2_000

    holder
  end

  defp presence_merged?(worker, user_id, expected_primary, expected_worker, expected_status) do
    p_entry = Enum.find(Presence.list_online_users(), &(&1.user_id == user_id))

    w_entry =
      worker
      |> :erpc.call(Presence, :list_online_users, [])
      |> Enum.find(&(&1.user_id == user_id))

    entry_matches?(p_entry, expected_primary, expected_worker, expected_status) and
      entry_matches?(w_entry, expected_primary, expected_worker, expected_status)
  end

  defp entry_matches?(nil, _primary, _worker, _status), do: false

  defp entry_matches?(entry, primary, worker, status) do
    entry.transports == [:ssh, :web] and
      primary in entry.nodes and
      worker in entry.nodes and
      entry.status == status
  end

  defp assert_worker_m1b_chat_parity(worker, scopes, room) do
    %{alice: alice_scope, bob: bob_scope, carol: carol_scope} = scopes
    room_id = room.id
    png = valid_png()

    Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.user_rooms_topic(bob_scope.user.id))

    assert {:ok, _} = :erpc.call(worker, Chat, :join_public_room, [bob_scope, "beam-sync"])
    assert_receive {:room_members_updated, ^room_id}, 2_000

    {:ok, bob_parent} =
      :erpc.call(worker, Chat, :send_message, [bob_scope, room_id, "parent from bob", :web])

    assert_receive {:new_message, ^bob_parent}, 2_000
    assert :ok = :erpc.call(worker, Chat, :mark_room_read, [bob_scope, room_id])
    Process.sleep(2)

    {:ok, reply_with_img} =
      :erpc.call(worker, Chat, :send_message, [
        alice_scope,
        room_id,
        "reply with png",
        :web,
        [reply_to_id: bob_parent.id, attachments: [%{filename: "worker.png", data: png}]]
      ])

    reply_id = reply_with_img.id
    assert [att] = reply_with_img.attachments
    assert %Ecto.Association.NotLoaded{} = att.blob

    assert_receive {:new_message, ^reply_with_img}, 2_000

    assert_receive {:user_notification,
                    %{
                      room_id: ^room_id,
                      message_id: ^reply_id,
                      reason: :reply,
                      sender_username: "cluster_alice"
                    }},
                   2_000

    assert {:ok, ^reply_with_img} = :erpc.call(worker, Chat, :get_message, [bob_scope, reply_id])

    assert {:ok, %MessageAttachment{}, ^png} =
             :erpc.call(worker, Chat, :get_attachment_with_blob, [bob_scope, att.id])

    assert_worker_vault_isolation(worker, alice_scope, carol_scope, png)
    assert_worker_reaction_and_unread(worker, bob_scope, room_id, reply_with_img)

    {bob_parent, reply_with_img, att}
  end

  defp assert_worker_vault_isolation(worker, alice_scope, carol_scope, png) do
    {:ok, vault} =
      :erpc.call(worker, Chat, :create_channel, [
        alice_scope,
        %{name: "beam-vault", kind: :private}
      ])

    {:ok, vault_msg} =
      :erpc.call(worker, Chat, :send_message, [
        alice_scope,
        vault.id,
        "",
        :web,
        [attachments: [%{filename: "secret.png", data: png}]]
      ])

    [vault_att] = vault_msg.attachments

    assert {:error, :unauthorized} =
             :erpc.call(worker, Chat, :get_attachment_with_blob, [carol_scope, vault_att.id])
  end

  defp assert_worker_reaction_and_unread(worker, bob_scope, room_id, reply_with_img) do
    reply_id = reply_with_img.id

    assert {:ok, reacted, :added} =
             :erpc.call(worker, Chat, :toggle_reaction, [bob_scope, reply_id, ":rocket:"])

    assert reacted.reaction_summaries == [
             %{
               emoji: "🚀",
               count: 1,
               user_ids: [bob_scope.user.id],
               usernames: ["cluster_bob"]
             }
           ]

    assert_receive {:reactions_updated,
                    %{room_id: ^room_id, message_id: ^reply_id, message: ^reacted}},
                   2_000

    bob_sidebar = :erpc.call(worker, Chat, :list_sidebar_rooms, [bob_scope])
    beam_entry = Enum.find(bob_sidebar, &(&1.id == room_id))
    assert beam_entry.unread_count == 1
    assert beam_entry.unread? == true

    assert {:ok, page} =
             :erpc.call(worker, Chat, :list_messages_page, [bob_scope, room_id, [limit: 50]])

    assert page.last_read_at != nil
    assert DateTime.compare(reply_with_img.inserted_at, page.last_read_at) == :gt

    assert :ok = :erpc.call(worker, Chat, :mark_room_read, [bob_scope, room_id])

    after_read =
      Enum.find(:erpc.call(worker, Chat, :list_sidebar_rooms, [bob_scope]), &(&1.id == room_id))

    assert after_read.unread_count == 0
    assert after_read.unread? == false
  end

  defp assert_worker_delete_and_leave(worker, scopes, room_id, bob_parent, reply_with_img, att) do
    %{alice: alice_scope, bob: bob_scope} = scopes
    parent_id = bob_parent.id
    reply_id = reply_with_img.id

    assert {:ok, %Message{id: ^parent_id}} =
             :erpc.call(worker, Chat, :delete_message, [bob_scope, parent_id])

    assert_receive {:message_deleted, %{id: ^parent_id, room_id: ^room_id}}, 2_000
    assert_receive {:message_updated, %Message{id: ^reply_id} = updated_child}, 2_000
    assert updated_child.reply_to_deleted == true
    assert updated_child.reply_to_id == nil
    assert updated_child.reply_to == nil
    assert [%{emoji: "🚀", count: 1}] = updated_child.reaction_summaries
    assert [%MessageAttachment{blob: %Ecto.Association.NotLoaded{}}] = updated_child.attachments

    assert {:ok, %Message{id: ^reply_id}} =
             :erpc.call(worker, Chat, :delete_message, [alice_scope, reply_id])

    assert {:error, :not_found} =
             :erpc.call(worker, Chat, :get_attachment_with_blob, [alice_scope, att.id])

    assert Repo.get(MessageAttachment, att.id) == nil
    assert Repo.get(AttachmentBlob, att.id) == nil
    assert Repo.all(from r in MessageReaction, where: r.message_id == ^reply_id) == []

    assert :ok = :erpc.call(worker, Chat, :leave_room, [bob_scope, room_id])
    assert_receive {:room_members_updated, ^room_id}, 2_000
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

    alice = register_on_worker!(worker, "cluster_alice", "Cluster Alice")
    bob = register_on_worker!(worker, "cluster_bob", "Cluster Bob")
    carol = register_on_worker!(worker, "cluster_carol", "Cluster Carol")

    scopes = %{
      alice: Scope.for_user(alice),
      bob: Scope.for_user(bob),
      carol: Scope.for_user(carol)
    }

    {:ok, room} =
      :erpc.call(worker, Chat, :create_channel, [
        scopes.alice,
        %{name: "beam-sync", topic: "ERPC verified", kind: :public}
      ])

    :ok = Chat.subscribe_user(scopes.alice, room.id)

    assert_worker_db_and_fts(worker, scopes.alice, room)
    holder = assert_worker_profile_bell_and_presence(worker, alice, scopes.alice)

    {bob_parent, reply_with_img, att} =
      assert_worker_m1b_chat_parity(worker, scopes, room)

    assert_worker_delete_and_leave(worker, scopes, room.id, bob_parent, reply_with_img, att)

    # Untrack on both nodes and verify clean removal replicates before stopping worker peer
    :ok = Presence.untrack(self(), Presence.topic(), alice.id)
    :ok = :erpc.call(worker, Presence, :untrack, [holder, Presence.topic(), alice.id])

    assert wait_until(fn ->
             not Enum.any?(Presence.list_online_users(), &(&1.user_id == alice.id))
           end)
  end
end
