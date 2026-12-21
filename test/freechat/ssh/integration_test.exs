defmodule Freechat.SSH.IntegrationTest do
  use Freechat.DataCase, async: false

  import ExUnit.CaptureLog

  alias ExRatatui.SSH.Daemon
  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.SSH.Supervisor, as: SSHSupervisor

  @logo_path Path.expand("../../../deps/ex_ratatui/assets/logo.png", __DIR__)

  defmodule ChannelProbeApp do
    @moduledoc false
    use ExRatatui.App

    alias ExRatatui.Event.Key
    alias ExRatatui.Image
    alias ExRatatui.Layout.Rect
    alias ExRatatui.Widgets.Paragraph

    @impl true
    def mount(opts) do
      {:ok, image} =
        opts
        |> Keyword.fetch!(:image_bytes)
        |> Image.new(protocol: :auto, resize: :fit)

      test_pid = Keyword.fetch!(opts, :test_pid)

      send(test_pid, {
        :probe_mounted,
        %{
          ssh_user: Keyword.get(opts, :ssh_user),
          initial_image_protocol: Keyword.get(opts, :initial_image_protocol),
          initial_font_size: Keyword.get(opts, :initial_font_size),
          width: Keyword.get(opts, :width),
          height: Keyword.get(opts, :height)
        }
      })

      {:ok,
       %{
         bell_fn: Keyword.fetch!(opts, :bell_fn),
         osc_title_fn: Keyword.fetch!(opts, :osc_title_fn),
         set_image_protocol_fn: Keyword.fetch!(opts, :set_image_protocol_fn),
         image: image,
         tick: 0
       }}
    end

    @impl true
    def render(state, frame) do
      header = %Paragraph{text: "probe:#{state.tick}:#{frame.width}x#{frame.height}"}

      img_rect = %Rect{
        x: 0,
        y: 1,
        width: min(20, frame.width),
        height: min(10, max(frame.height - 1, 1))
      }

      [{header, %Rect{x: 0, y: 0, width: frame.width, height: 1}}, {state.image, img_rect}]
    end

    @impl true
    def handle_event(%Key{code: "c", modifiers: mods}, state) do
      if "ctrl" in mods, do: {:stop, state}, else: {:noreply, state}
    end

    def handle_event(%Key{code: "q"}, state), do: {:stop, state}

    def handle_event(%Key{code: "f"}, state) do
      :ok = state.osc_title_fn.("(2) #general · Freechat\e\a")
      :ok = state.bell_fn.()
      {:noreply, %{state | tick: state.tick + 1}}
    end

    def handle_event(%Key{code: "h"}, state) do
      :ok = state.set_image_protocol_fn.(:halfblocks)
      {:noreply, %{state | tick: state.tick + 1}}
    end

    def handle_event(%Key{code: "k"}, state) do
      :ok = state.set_image_protocol_fn.(:kitty)
      {:noreply, %{state | tick: state.tick + 1}}
    end

    def handle_event(%Key{code: "a"}, state) do
      :ok = state.set_image_protocol_fn.(:auto)
      {:noreply, %{state | tick: state.tick + 1}}
    end

    def handle_event(_event, state), do: {:noreply, state}
  end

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

  defp start_ephemeral_ssh_daemon(sys_dir, overrides \\ []) do
    File.mkdir_p!(sys_dir)
    _ = Daemon.ensure_host_key!(sys_dir)

    daemon_opts =
      [port: 0, system_dir: sys_dir]
      |> Keyword.merge(overrides)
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

  defp collect_ssh_until_closed(conn, chan, acc \\ "", timeout \\ 1_500) do
    receive do
      {:ssh_cm, ^conn, {:data, ^chan, 0, chunk}} ->
        collect_ssh_until_closed(conn, chan, acc <> chunk, 250)

      {:ssh_cm, ^conn, {:closed, ^chan}} ->
        acc

      {:ssh_cm, ^conn, {:eof, ^chan}} ->
        collect_ssh_until_closed(conn, chan, acc, 200)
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

  test "Freechat.SSH.Channel handles PTY $TERM, FIFO bell/OSC0, window_change font sizing, live protocol switches, and alt-screen teardown" do
    {:ok, alice} =
      Accounts.register_user(%{
        username: "channel_alice",
        display_name: "Channel Alice",
        password: "supersecretpassword"
      })

    tmp_dir =
      Path.join(System.tmp_dir!(), "freechat_chan_int_#{System.unique_integer([:positive])}")

    sys_dir = Path.join(tmp_dir, "system")
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    logo_bytes = File.read!(@logo_path)

    {daemon_pid, port} =
      start_ephemeral_ssh_daemon(sys_dir,
        mod: ChannelProbeApp,
        app_opts: [test_pid: self(), image_bytes: logo_bytes]
      )

    on_exit(fn ->
      if Process.alive?(daemon_pid) do
        try do
          GenServer.stop(daemon_pid)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    # 1. Kitty terminal PTY detection + FIFO OSC0/bell + live window_change {12, 24} + live protocol switches
    {:ok, conn} =
      :ssh.connect(
        ~c"127.0.0.1",
        port,
        [
          {:user, String.to_charlist(alice.username)},
          {:password, ~c"supersecretpassword"},
          {:auth_methods, ~c"password"},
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
        [term: ~c"xterm-kitty", width: 100, height: 30],
        5_000
      )

    :ok = :ssh_connection.shell(conn, chan)

    assert_receive {:probe_mounted,
                    %{
                      ssh_user: "channel_alice",
                      initial_image_protocol: :kitty,
                      initial_font_size: {10, 20},
                      width: 100,
                      height: 30
                    }},
                   5_000

    initial_wire = collect_ssh_output(conn, chan, "", 1_500)
    assert String.starts_with?(initial_wire, "\e[?1049h\e[?25l")
    assert initial_wire =~ "\e_G"
    assert initial_wire =~ "v=200"

    # FIFO sanitized OSC 0 title followed immediately by BEL (0x07)
    :ok = :ssh_connection.send(conn, chan, "f", 5_000)
    fifo_wire = collect_ssh_output(conn, chan, "", 1_000)
    expected_osc = "\e]0;(2) #general · Freechat\a"
    assert fifo_wire =~ expected_osc
    {osc_pos, osc_len} = :binary.match(fifo_wire, expected_osc)

    after_osc =
      binary_part(fifo_wire, osc_pos + osc_len, byte_size(fifo_wire) - osc_pos - osc_len)

    assert String.starts_with?(after_osc, <<7>>)

    # Live switch to :halfblocks emits Unicode halfblocks and zero Kitty graphics escapes
    :ok = :ssh_connection.send(conn, chan, "h", 5_000)
    hb_wire = collect_ssh_output(conn, chan, "", 1_000)
    assert hb_wire =~ "▀" or hb_wire =~ "▄"
    refute hb_wire =~ "\e_G"

    # Live window_change updates terminal size to 120x40 and cell pixel size to {12, 24}
    :ok = :ssh_connection.window_change(conn, chan, 120, 40, 1440, 960)
    resize_wire = collect_ssh_output(conn, chan, "", 1_000)
    assert resize_wire =~ "120x40"

    # Live switch to :auto restores initial :kitty with updated {12, 24} pixel scaling (v=240!)
    :ok = :ssh_connection.send(conn, chan, "a", 5_000)
    kitty_wire = collect_ssh_output(conn, chan, "", 1_500)
    assert kitty_wire =~ "\e_G"
    assert kitty_wire =~ "v=240"

    # Clean teardown via Ctrl+C flushes alt-screen leave sequence before close
    :ok = :ssh_connection.send(conn, chan, <<3>>, 5_000)
    teardown_wire = collect_ssh_until_closed(conn, chan)
    assert teardown_wire =~ "\e[?1049l\e[?25h\e[0m"
    :ssh.close(conn)

    # 2. xterm-256color defaults safely to :halfblocks and can switch live to :kitty
    {:ok, conn2} =
      :ssh.connect(
        ~c"127.0.0.1",
        port,
        [
          {:user, String.to_charlist(alice.username)},
          {:password, ~c"supersecretpassword"},
          {:auth_methods, ~c"password"},
          {:silently_accept_hosts, true},
          {:user_interaction, false}
        ],
        5_000
      )

    {:ok, chan2} = :ssh_connection.session_channel(conn2, 5_000)

    :success =
      :ssh_connection.ptty_alloc(
        conn2,
        chan2,
        [term: ~c"xterm-256color", width: 80, height: 24],
        5_000
      )

    :ok = :ssh_connection.shell(conn2, chan2)

    assert_receive {:probe_mounted,
                    %{
                      ssh_user: "channel_alice",
                      initial_image_protocol: :halfblocks,
                      initial_font_size: {10, 20},
                      width: 80,
                      height: 24
                    }},
                   5_000

    wire2 = collect_ssh_output(conn2, chan2, "", 1_500)
    assert wire2 =~ "▀" or wire2 =~ "▄"
    refute wire2 =~ "\e_G"

    :ok = :ssh_connection.send(conn2, chan2, "k", 5_000)
    switched_kitty = collect_ssh_output(conn2, chan2, "", 1_500)
    assert switched_kitty =~ "\e_G"

    :ok = :ssh_connection.send(conn2, chan2, "q", 5_000)
    teardown2 = collect_ssh_until_closed(conn2, chan2)
    assert teardown2 =~ "\e[?1049l\e[?25h\e[0m"
    :ssh.close(conn2)
  end

  test "clamps oversized wire PTY/window_change/CPR dimensions and survives abrupt Kitty disconnects cleanly" do
    {:ok, alice} =
      Accounts.register_user(%{
        username: "channel_hardened",
        display_name: "Channel Hardened",
        password: "supersecretpassword"
      })

    tmp_dir =
      Path.join(System.tmp_dir!(), "freechat_chan_hard_#{System.unique_integer([:positive])}")

    sys_dir = Path.join(tmp_dir, "system")
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    logo_bytes = File.read!(@logo_path)

    {daemon_pid, port} =
      start_ephemeral_ssh_daemon(sys_dir,
        mod: ChannelProbeApp,
        app_opts: [test_pid: self(), image_bytes: logo_bytes]
      )

    on_exit(fn -> stop_daemon_safely(daemon_pid) end)

    # 1. Oversized ptty_alloc (65_536 would wrap u16 -> 0), window_change (1B), and 14-byte CPR stdin
    {:ok, conn} = connect_password(port, alice.username, "supersecretpassword")
    {:ok, chan} = :ssh_connection.session_channel(conn, 5_000)

    :success =
      :ssh_connection.ptty_alloc(
        conn,
        chan,
        [term: ~c"xterm-kitty", width: 65_536, height: 24],
        5_000
      )

    :ok = :ssh_connection.shell(conn, chan)

    assert_receive {:probe_mounted,
                    %{
                      ssh_user: "channel_hardened",
                      initial_image_protocol: :kitty,
                      width: 512,
                      height: 24
                    }},
                   5_000

    _ = collect_ssh_output(conn, chan, "", 1_000)

    :ok = :ssh_connection.window_change(conn, chan, 1_000_000_000, 1_000_000_000, 0, 0)
    wc_wire = collect_ssh_output(conn, chan, "", 1_000)
    assert wc_wire =~ "512x256"

    :ok = :ssh_connection.window_change(conn, chan, 100, 30, 0, 0)
    shrink_wire = collect_ssh_output(conn, chan, "", 1_000)
    assert shrink_wire =~ "100x30"

    :ok = :ssh_connection.send(conn, chan, "\e[51712;51712R", 5_000)
    cpr_wire = collect_ssh_output(conn, chan, "", 1_000)
    assert cpr_wire =~ "512x256"

    :ok = :ssh_connection.send(conn, chan, "q", 5_000)
    _ = collect_ssh_until_closed(conn, chan)
    :ssh.close(conn)

    # 2. Abrupt disconnects during active Kitty rendering log zero "session is closed" errors
    log =
      capture_log(fn ->
        for idx <- 1..8 do
          mode = if rem(idx, 2) == 0, do: :kill, else: :close
          abrupt_kitty_disconnect!(port, alice.username, "supersecretpassword", mode)
        end

        Process.sleep(150)
      end)

    refute log =~ "session is closed"
  end

  defp connect_password(port, username, password) do
    :ssh.connect(
      ~c"127.0.0.1",
      port,
      [
        {:user, String.to_charlist(username)},
        {:password, String.to_charlist(password)},
        {:auth_methods, ~c"password"},
        {:silently_accept_hosts, true},
        {:user_interaction, false}
      ],
      5_000
    )
  end

  defp abrupt_kitty_disconnect!(port, username, password, mode) do
    {:ok, conn} = connect_password(port, username, password)
    {:ok, chan} = :ssh_connection.session_channel(conn, 5_000)

    :success =
      :ssh_connection.ptty_alloc(
        conn,
        chan,
        [term: ~c"xterm-kitty", width: 100, height: 30],
        5_000
      )

    :ok = :ssh_connection.shell(conn, chan)
    assert_receive {:probe_mounted, %{initial_image_protocol: :kitty}}, 5_000

    # Trigger active Kitty repaints and abruptly drop the SSH connection mid-render
    _ = :ssh_connection.send(conn, chan, "kkkkk", 5_000)

    case mode do
      :close -> :ssh.close(conn)
      :kill -> Process.exit(conn, :kill)
    end
  end

  test "drives real Freechat.TUI.ChatApp over live OTP SSH for OSC 0, terminal bell, /bell off, profile commands, and Kitty/Halfblocks images" do
    [general, _random] = Chat.ensure_default_rooms!()

    {:ok, alice} =
      Accounts.register_user(%{
        username: "ssh_e2e_alice",
        display_name: "SSH Alice",
        password: "supersecretpassword"
      })

    {:ok, bob} =
      Accounts.register_user(%{
        username: "ssh_e2e_bob",
        display_name: "SSH Bob",
        password: "supersecretpassword"
      })

    bob_scope = Scope.for_user(bob)
    png_bytes = File.read!(@logo_path)

    tmp_dir =
      Path.join(System.tmp_dir!(), "freechat_chatapp_ssh_#{System.unique_integer([:positive])}")

    sys_dir = Path.join(tmp_dir, "system")
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    {daemon_pid, port} =
      start_ephemeral_ssh_daemon(sys_dir,
        app_opts: [bell_cooldown_ms: 0]
      )

    on_exit(fn -> stop_daemon_safely(daemon_pid) end)

    {:ok, conn} = connect_password(port, alice.username, "supersecretpassword")
    on_exit(fn -> :ssh.close(conn) end)
    {:ok, chan} = :ssh_connection.session_channel(conn, 5_000)

    :success =
      :ssh_connection.ptty_alloc(
        conn,
        chan,
        [term: ~c"xterm-kitty", width: 100, height: 30],
        5_000
      )

    :ok = :ssh_connection.shell(conn, chan)

    # 1. Initial ChatApp frame + OSC 0 window title on the SSH wire
    initial_wire =
      collect_ssh_until(conn, chan, &(&1 =~ "\e]0;#general · Freechat\a"), 3_000)

    assert initial_wire =~ "Freechat"
    assert initial_wire =~ "\e]0;#general · Freechat\a"

    # 2. Bob sends a real PNG image -> ChatApp fetches & renders Kitty inline bytes (\e_G)
    {:ok, _img_msg} =
      Chat.send_message(bob_scope, general.id, "ssh inline image", :web,
        attachments: [%{filename: "logo.png", data: png_bytes}]
      )

    kitty_inline_wire = collect_ssh_until(conn, chan, &(&1 =~ "\e_G"), 5_000)
    assert kitty_inline_wire =~ "\e_G"
    _ = drain_ssh_windowed(conn, chan, 300)

    # 3. Switch live to :halfblocks -> renders Unicode halfblocks with zero Kitty escapes
    :ok = :ssh_connection.send(conn, chan, "/imgproto halfblocks\r", 5_000)
    hb_wire = collect_ssh_until(conn, chan, &(&1 =~ "▀" or &1 =~ "▄"), 3_000)
    assert hb_wire =~ "▀" or hb_wire =~ "▄"
    refute hb_wire =~ "\e_G"
    _ = drain_ssh_windowed(conn, chan, 300)

    # 4. Switch back to :kitty and open lightbox via /view -> Kitty bytes over wire, Esc closes
    :ok = :ssh_connection.send(conn, chan, "/imgproto kitty\r", 5_000)
    _ = collect_ssh_until(conn, chan, &(&1 =~ "\e_G"), 5_000)
    _ = drain_ssh_windowed(conn, chan, 300)

    :ok = :ssh_connection.send(conn, chan, "/view\r", 5_000)
    lightbox_wire = collect_ssh_until(conn, chan, &(&1 =~ "\e_G"), 5_000)
    assert lightbox_wire =~ "\e_G"
    _ = drain_ssh_windowed(conn, chan, 400)

    :ok = :ssh_connection.send(conn, chan, <<27>>, 5_000)
    _ = collect_ssh_until(conn, chan, &(&1 =~ "\e_G"), 5_000)
    _ = drain_ssh_windowed(conn, chan, 400)

    # 5. Mention from Bob emits genuine standalone terminal BEL (0x07 outside OSC 0)
    {:ok, _mention1} =
      Chat.send_message(bob_scope, general.id, "hey @ssh_e2e_alice bell check", :web)

    bell_wire =
      collect_ssh_until(conn, chan, &(strip_osc_sequences(&1) =~ <<7>>), 4_000)

    assert strip_osc_sequences(bell_wire) =~ <<7>>
    _ = drain_ssh_windowed(conn, chan, 300)

    # 6. /bell off persists in DB and suppresses subsequent mention bells
    :ok = :ssh_connection.send(conn, chan, "/bell off\r", 5_000)
    _ = collect_ssh_until(conn, chan, &(&1 =~ "bell:off"), 3_000)
    _ = drain_ssh_windowed(conn, chan, 300)
    assert Accounts.get_user!(alice.id).ssh_bell_mode == :off

    {:ok, _mention2} =
      Chat.send_message(bob_scope, general.id, "hey @ssh_e2e_alice silent now", :web)

    silent_wire = collect_ssh_until(conn, chan, &(&1 =~ "silent now"), 3_000)
    refute strip_osc_sequences(silent_wire) =~ <<7>>

    # 7. /nick and /status persist through live SSH session
    :ok = :ssh_connection.send(conn, chan, "/nick Wire Alice\r", 5_000)
    _ = collect_ssh_until(conn, chan, &(&1 =~ "Wire Alice"), 3_000)
    :ok = :ssh_connection.send(conn, chan, "/status On SSH\r", 5_000)
    _ = collect_ssh_until(conn, chan, &(&1 =~ "On SSH"), 3_000)

    reloaded = Accounts.get_user!(alice.id)
    assert reloaded.display_name == "Wire Alice"
    assert reloaded.status == "On SSH"

    # 8. Ctrl+Q disconnects cleanly with alt-screen leave sequence
    :ok = :ssh_connection.send(conn, chan, <<17>>, 5_000)
    teardown = collect_ssh_until_closed(conn, chan)
    assert teardown =~ "\e[?1049l\e[?25h\e[0m"
    :ssh.close(conn)

    # 9. Non-interactive :ssh_connection.exec is cleanly rejected without hanging (T5-S4)
    {:ok, exec_conn} =
      :ssh.connect(
        ~c"127.0.0.1",
        port,
        [
          {:user, String.to_charlist(alice.username)},
          {:password, ~c"supersecretpassword"},
          {:auth_methods, ~c"password"},
          {:silently_accept_hosts, true},
          {:user_interaction, false}
        ],
        5_000
      )

    {:ok, exec_chan} = :ssh_connection.session_channel(exec_conn, 5_000)
    assert :failure == :ssh_connection.exec(exec_conn, exec_chan, ~c"id", 5_000)
    :ssh.close(exec_conn)
  end

  defp collect_ssh_until(conn, chan, predicate, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_collect_ssh_until(conn, chan, predicate, deadline, "")
  end

  defp do_collect_ssh_until(conn, chan, predicate, deadline, acc) do
    if predicate.(acc) do
      acc
    else
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)
      await_ssh_chunk(conn, chan, predicate, deadline, remaining, acc)
    end
  end

  defp await_ssh_chunk(_conn, _chan, _predicate, _deadline, 0, acc), do: acc

  defp await_ssh_chunk(conn, chan, predicate, deadline, remaining, acc) do
    receive do
      {:ssh_cm, ^conn, {:data, ^chan, 0, chunk}} ->
        :ok = :ssh_connection.adjust_window(conn, chan, byte_size(chunk))
        do_collect_ssh_until(conn, chan, predicate, deadline, acc <> chunk)
    after
      remaining -> acc
    end
  end

  defp drain_ssh_windowed(conn, chan, idle_ms, acc \\ "") do
    receive do
      {:ssh_cm, ^conn, {:data, ^chan, 0, chunk}} ->
        :ok = :ssh_connection.adjust_window(conn, chan, byte_size(chunk))
        drain_ssh_windowed(conn, chan, 200, acc <> chunk)
    after
      idle_ms -> acc
    end
  end

  defp strip_osc_sequences(bin) do
    Regex.replace(~r/\e\]0;[^\a]*\a/, bin, "")
  end

  defp stop_daemon_safely(daemon_pid) do
    if Process.alive?(daemon_pid) do
      try do
        GenServer.stop(daemon_pid)
      catch
        :exit, _ -> :ok
      end
    end
  end
end
