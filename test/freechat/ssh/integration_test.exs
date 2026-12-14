defmodule Freechat.SSH.IntegrationTest do
  use Freechat.DataCase, async: false

  alias ExRatatui.SSH.Daemon
  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.SSH.Supervisor, as: SSHSupervisor

  defp generate_ed25519_keypair(dir) do
    priv_path = Path.join(dir, "id_ed25519")

    {_, 0} =
      System.cmd("ssh-keygen", [
        "-t",
        "ed25519",
        "-f",
        priv_path,
        "-N",
        "",
        "-C",
        "test@freechat",
        "-q"
      ])

    File.chmod!(priv_path, 0o600)
    openssh_pub = priv_path |> Kernel.<>(".pub") |> File.read!() |> String.trim()
    {openssh_pub, dir}
  end

  defp start_ephemeral_ssh_daemon(sys_dir) do
    File.mkdir_p!(sys_dir)
    _ = Daemon.ensure_host_key!(sys_dir)

    daemon_opts =
      [port: 0, system_dir: sys_dir]
      |> SSHSupervisor.daemon_opts()
      |> Keyword.put(:name, nil)

    {:ok, daemon_pid} = Daemon.start_link(daemon_opts)

    {:ok, daemon_ref} = Daemon.daemon_ref(daemon_pid)
    {:ok, info} = :ssh.daemon_info(daemon_ref)
    port = Keyword.fetch!(info, :port)

    {daemon_pid, port}
  end

  defp collect_ssh_output(conn, chan, acc \\ "", timeout \\ 1_000) do
    receive do
      {:ssh_cm, ^conn, {:data, ^chan, 0, chunk}} ->
        collect_ssh_output(conn, chan, acc <> chunk, 200)
    after
      timeout -> acc
    end
  end

  test "authenticates via public key and password over real OTP SSH and sends messages" do
    Chat.ensure_default_rooms!()

    {:ok, alice} =
      Accounts.register_user(%{
        username: "alice",
        display_name: "Alice",
        password: "supersecretpassword"
      })

    tmp_dir =
      Path.join(System.tmp_dir!(), "freechat_ssh_test_#{System.unique_integer([:positive])}")

    sys_dir = Path.join(tmp_dir, "system")
    client_dir = Path.join(tmp_dir, "client")
    File.mkdir_p!(client_dir)
    File.chmod!(client_dir, 0o700)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    {openssh_pub, ^client_dir} = generate_ed25519_keypair(client_dir)

    {:ok, _ssh_key} =
      Accounts.create_user_ssh_key(Scope.for_user(alice), %{
        title: "Integration Key",
        public_key: openssh_pub
      })

    {daemon_pid, port} = start_ephemeral_ssh_daemon(sys_dir)

    on_exit(fn ->
      if Process.alive?(daemon_pid) do
        try do
          GenServer.stop(daemon_pid)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    # 1. Public-key authentication
    {:ok, conn} =
      :ssh.connect(
        ~c"127.0.0.1",
        port,
        [
          {:user, ~c"alice"},
          {:auth_methods, ~c"publickey"},
          {:user_dir, String.to_charlist(client_dir)},
          {:silently_accept_hosts, true},
          {:user_interaction, false}
        ],
        5_000
      )

    {:ok, chan} = :ssh_connection.session_channel(conn, 5_000)

    :success =
      :ssh_connection.ptty_alloc(
        conn,
        chan,
        [term: ~c"xterm-256color", width: 100, height: 30],
        5_000
      )

    :ok = :ssh_connection.shell(conn, chan)

    initial_ansi = collect_ssh_output(conn, chan)
    assert initial_ansi =~ "Freechat"
    assert initial_ansi =~ "alice"

    :ok = :ssh_connection.send(conn, chan, "hello from real ssh\r", 5_000)
    _ = collect_ssh_output(conn, chan, "", 500)
    :ssh.close(conn)

    [general | _] = Chat.list_sidebar_rooms(Scope.for_user(alice))
    {:ok, msgs} = Chat.list_messages(Scope.for_user(alice), general.id)
    assert Enum.any?(msgs, &(&1.body == "hello from real ssh" and &1.origin == :ssh))

    # 2. Password authentication fallback
    {:ok, pwd_conn} =
      :ssh.connect(
        ~c"127.0.0.1",
        port,
        [
          {:user, ~c"alice"},
          {:password, ~c"supersecretpassword"},
          {:auth_methods, ~c"password"},
          {:silently_accept_hosts, true},
          {:user_interaction, false}
        ],
        5_000
      )

    :ssh.close(pwd_conn)

    # 3. Invalid password rejected
    assert {:error, _} =
             :ssh.connect(
               ~c"127.0.0.1",
               port,
               [
                 {:user, ~c"alice"},
                 {:password, ~c"wrongpassword"},
                 {:auth_methods, ~c"password"},
                 {:silently_accept_hosts, true},
                 {:user_interaction, false}
               ],
               5_000
             )

    # 4. Key-only mode rejects valid password while keeping public-key login working
    {:ok, _} = Accounts.update_ssh_password_enabled(Scope.for_user(alice), false)

    assert {:error, _} =
             :ssh.connect(
               ~c"127.0.0.1",
               port,
               [
                 {:user, ~c"alice"},
                 {:password, ~c"supersecretpassword"},
                 {:auth_methods, ~c"password"},
                 {:silently_accept_hosts, true},
                 {:user_interaction, false}
               ],
               5_000
             )

    {:ok, key_only_conn} =
      :ssh.connect(
        ~c"127.0.0.1",
        port,
        [
          {:user, ~c"alice"},
          {:auth_methods, ~c"publickey"},
          {:user_dir, String.to_charlist(client_dir)},
          {:silently_accept_hosts, true},
          {:user_interaction, false}
        ],
        5_000
      )

    :ssh.close(key_only_conn)
  end
end
