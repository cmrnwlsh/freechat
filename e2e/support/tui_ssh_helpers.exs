defmodule Freechat.E2E.TuiSshHelpers do
  @moduledoc """
  Two-tier opaque-box SSH/TUI drivers and wire-protocol parsers for Freechat E2E tests.

  1. Headless `CellSession` / `Session` TUI drivers via `ExRatatui.Transport.start_server/1`,
     supporting live PubSub, real resizes, injectable M5 callbacks (`bell_fn`, `osc_title_fn`,
     `set_image_protocol_fn`, `initial_image_protocol`, `initial_font_size`), and rendered
     screen/ANSI capture without coupling to internal `ChatApp` state.
  2. Live OTP `:ssh` driver with ephemeral Ed25519 keygen, `Freechat.SSH.Supervisor.daemon_opts/1`,
     `:ssh.daemon_info/1` port discovery, PTY allocation (including pixel dimensions via OTP's
     `:pixel_widh` / `:pixel_height`) + post-shell `window_change/6`, and flow-control-safe
     (`:ssh_connection.adjust_window/3`) output collection.
  """

  import ExUnit.Assertions

  alias ExRatatui.CellSession
  alias ExRatatui.Event.{Key, Paste}
  alias ExRatatui.Runtime
  alias ExRatatui.Session
  alias ExRatatui.SSH.Daemon
  alias ExRatatui.Transport
  alias ExRatatui.Transport.ByteStream
  alias Freechat.Accounts
  alias Freechat.SSH.Supervisor, as: SSHSupervisor

  @top_left_corners ["╭", "┌", "╔"]
  @top_right_corners ["╮", "┐", "╗"]
  @bottom_left_corners ["╰", "└", "╚"]

  # ---------------------------------------------------------------------------
  # 1. Headless CellSession & Session TUI Drivers
  # ---------------------------------------------------------------------------

  @doc """
  Starts `Freechat.TUI.ChatApp` on an in-memory `ExRatatui.CellSession` via
  `ExRatatui.Transport.start_server/1`.

  Options:
  - `:user` or `:ssh_user` — target Freechat user (required)
  - `:width` (default `100`), `:height` (default `30`)
  - `:font_size` — optional `{fw, fh}` passed to `CellSession.new/3`
  - Any additional opts (`:bell_fn`, `:osc_title_fn`, `:set_image_protocol_fn`,
    `:initial_image_protocol`, `:initial_font_size`, etc.) are forwarded directly
    to `ChatApp.mount/1`.
  """
  def start_headless_tui(opts) when is_list(opts) do
    width = Keyword.get(opts, :width, 100)
    height = Keyword.get(opts, :height, 30)
    font_size = Keyword.get(opts, :font_size) || Keyword.get(opts, :initial_font_size)

    cs =
      if valid_font_size?(font_size) do
        CellSession.new(width, height, font_size: font_size)
      else
        CellSession.new(width, height)
      end

    forward_opts =
      opts
      |> Keyword.drop([:width, :height, :font_size])
      |> maybe_put_new(:initial_font_size, font_size)

    server_opts =
      [
        mod: Freechat.TUI.ChatApp,
        name: nil,
        transport: {:cell_session, cs, fn _diff -> :ok end}
      ] ++ forward_opts

    {:ok, pid} = Transport.start_server(server_opts)

    ExUnit.Callbacks.on_exit(fn ->
      safe_stop_genserver(pid)
    end)

    sync_tui(pid)

    %{
      pid: pid,
      cell_session: cs,
      width: width,
      height: height,
      mode: :cell_session
    }
  end

  @doc """
  Starts `Freechat.TUI.ChatApp` on an `ExRatatui.Session` capturing raw emitted
  ANSI / terminal graphics (Kitty, Sixel, iTerm2, Halfblocks) bytes.
  """
  def start_session_tui(opts) when is_list(opts) do
    width = Keyword.get(opts, :width, 100)
    height = Keyword.get(opts, :height, 30)

    image_protocol =
      Keyword.get(opts, :image_protocol) || Keyword.get(opts, :initial_image_protocol)

    image_font_size =
      Keyword.get(opts, :image_font_size) || Keyword.get(opts, :initial_font_size)

    session = Session.new(width, height)

    if image_protocol in [:auto, :halfblocks, :kitty, :sixel, :iterm2] do
      :ok = Session.set_image_protocol(session, image_protocol)
    end

    if valid_font_size?(image_font_size) do
      :ok = Session.set_image_font_size(session, image_font_size)
    end

    {:ok, output_agent} = Agent.start_link(fn -> [] end)

    writer_fn = fn bytes ->
      if Process.alive?(output_agent) do
        Agent.update(output_agent, fn chunks -> [bytes | chunks] end)
      end

      :ok
    end

    default_proto_fn = fn proto ->
      if proto in [:auto, :halfblocks, :kitty, :sixel, :iterm2] do
        Session.set_image_protocol(session, proto)
      end

      :ok
    end

    forward_opts =
      opts
      |> Keyword.drop([:width, :height, :image_protocol, :image_font_size])
      |> Keyword.put_new(:set_image_protocol_fn, default_proto_fn)
      |> maybe_put_new(:initial_image_protocol, image_protocol)
      |> maybe_put_new(:initial_font_size, image_font_size)

    server_opts =
      [
        mod: Freechat.TUI.ChatApp,
        name: nil,
        transport: {:session, session, writer_fn}
      ] ++ forward_opts

    {:ok, pid} = Transport.start_server(server_opts)

    ExUnit.Callbacks.on_exit(fn ->
      safe_stop_genserver(pid)
      safe_stop_agent(output_agent)
    end)

    sync_tui(pid)

    %{
      pid: pid,
      session: session,
      output_agent: output_agent,
      width: width,
      height: height,
      mode: :session
    }
  end

  @doc "Returns all accumulated raw ANSI/graphics output bytes from a `start_session_tui/1` handle."
  def session_output(%{output_agent: agent} = tui) do
    sync_tui(tui)

    agent
    |> Agent.get(&Enum.reverse/1)
    |> IO.iodata_to_binary()
  end

  @doc "Clears accumulated ANSI/graphics output on a `start_session_tui/1` handle."
  def clear_session_output(%{output_agent: agent} = tui) do
    sync_tui(tui)
    Agent.update(agent, fn _ -> [] end)
    :ok
  end

  @doc "Injects a `%ExRatatui.Event.Key{kind: \"press\"}` event into the TUI server."
  def press_key(tui_or_pid, code, modifiers \\ []) do
    pid = tui_pid(tui_or_pid)
    event = %Key{code: to_string(code), kind: "press", modifiers: modifiers}
    :ok = Runtime.inject_event(pid, event)
  end

  @doc "Types a string grapheme-by-grapheme via real key-press events."
  def type_text(tui_or_pid, text) when is_binary(text) do
    Enum.each(String.graphemes(text), fn ch ->
      press_key(tui_or_pid, ch, [])
    end)

    :ok
  end

  @doc "Types `text` and submits with `enter`."
  def submit_line(tui_or_pid, text) when is_binary(text) do
    type_text(tui_or_pid, text)
    press_key(tui_or_pid, "enter", [])
  end

  @doc "Injects a `%ExRatatui.Event.Paste{}` event."
  def paste_text(tui_or_pid, text) when is_binary(text) do
    pid = tui_pid(tui_or_pid)
    :ok = Runtime.inject_event(pid, %Paste{content: text})
  end

  @doc "Resizes a headless TUI handle (`CellSession` or `Session`) and waits for redraw."
  def resize_tui(%{mode: :cell_session, pid: pid, cell_session: cs} = tui, width, height) do
    resize_tui(pid, cs, width, height)
    %{tui | width: width, height: height}
  end

  def resize_tui(%{mode: :session, pid: pid, session: session} = tui, width, height) do
    resize_tui(pid, session, width, height)
    %{tui | width: width, height: height}
  end

  @doc "Resizes a TUI server given `(pid, cell_session_or_session, width, height)`."
  def resize_tui(pid, handle, width, height)
      when is_pid(pid) and is_integer(width) and is_integer(height) do
    cond do
      is_struct(handle, CellSession) ->
        :ok = CellSession.resize(handle, width, height)
        send(pid, {:ex_ratatui_resize, width, height})
        sync_tui(pid)

      is_struct(handle, Session) ->
        :ok = ByteStream.forward_resize(handle, pid, width, height)
        sync_tui(pid)

      true ->
        raise ArgumentError, "Expected CellSession or Session struct, got: #{inspect(handle)}"
    end
  end

  @doc """
  Double `ExRatatui.Runtime.snapshot/1` barrier ensuring both queued PubSub messages
  and any coalesced deferred redraws have completed.
  """
  def sync_tui(tui_or_pid) do
    pid = tui_pid(tui_or_pid)
    _ = Runtime.snapshot(pid)
    _ = Runtime.snapshot(pid)
    :ok
  end

  @doc "Returns the current `ExRatatui.CellSession.Snapshot` after synchronizing."
  def screen_snapshot(%{cell_session: cs} = tui) do
    sync_tui(tui)
    CellSession.take_cells(cs)
  end

  @doc "Returns the rendered cell grid of a `CellSession` TUI as newline-joined row text."
  def screen_text(%{cell_session: _} = tui) do
    snap = screen_snapshot(tui)

    snap.cells
    |> Enum.group_by(& &1.row)
    |> Enum.sort_by(fn {row, _cells} -> row end)
    |> Enum.map_join("\n", fn {_row, cells} ->
      cells
      |> Enum.sort_by(& &1.col)
      |> Enum.reject(& &1.skip)
      |> Enum.map_join("", & &1.symbol)
      |> String.trim_trailing()
    end)
  end

  @doc """
  Extracts and unwraps text from the center timeline pane of a `CellSession` TUI.

  Inspects only rendered Unicode box-drawing corners in `screen_snapshot(tui)` to
  locate the 2nd body pane from the left (compatible with both 3-pane and 2-pane
  layouts and immune to interior `"│ "` quote prefixes and right-border scrollbar
  glyphs), trims each interior row, and joins non-empty rows with single spaces so
  wrapped timeline messages read continuously without sidebar splice artifacts.
  """
  def timeline_text(%{cell_session: _} = tui) do
    snap = screen_snapshot(tui)

    case find_timeline_bounds(snap) do
      {:ok, {top_row, bottom_row, left_col, right_col}} ->
        snap.cells
        |> Enum.filter(fn cell ->
          cell.row > top_row and cell.row < bottom_row and
            cell.col > left_col and cell.col < right_col and not cell.skip
        end)
        |> Enum.group_by(& &1.row)
        |> Enum.sort_by(fn {row, _cells} -> row end)
        |> Enum.map(fn {_row, cells} ->
          cells
          |> Enum.sort_by(& &1.col)
          |> Enum.map_join("", & &1.symbol)
          |> String.trim()
        end)
        |> Enum.reject(&(&1 == ""))
        |> Enum.join(" ")
        |> then(&Regex.replace(~r/[ \t]+/, &1, " "))

      :error ->
        screen_text(tui)
    end
  end

  @doc """
  Switches a headless `CellSession` TUI to an already-joined channel (including
  `:private` channels where `/join` is rejected) via the `:rooms` sidebar UI.

  Pane-order-independent: works identically in the 3-pane baseline layout and
  the 4-pane M5 `:timeline` layout (or narrow `< 80` layout). Verifies the
  active room header switches to `#<room_name>` and leaves focus in `:composer`.
  """
  def switch_room_via_sidebar!(%{cell_session: _} = tui, room_or_name) do
    room_name =
      case room_or_name do
        %{name: name} when is_binary(name) -> String.trim_leading(name, "#")
        name when is_binary(name) -> String.trim_leading(name, "#")
      end

    visible? =
      poll_until(
        fn ->
          header_shows_room?(screen_text(tui), room_name) or
            room_visible_in_sidebar?(tui, room_name)
        end,
        2_500
      )

    unless visible? do
      flunk(
        "Expected ##{room_name} to appear in TUI Rooms sidebar before switching. Screen:\n#{screen_text(tui)}"
      )
    end

    # Dismiss any popup or non-composer focus first so we always return in :composer
    press_key(tui, "esc")
    sync_tui(tui)

    if header_shows_room?(screen_text(tui), room_name) do
      :ok
    else
      focused? =
        Enum.any?(1..5, fn _ ->
          press_key(tui, "tab")
          sync_tui(tui)
          rooms_pane_focused?(tui)
        end)

      unless focused? do
        flunk(
          "Could not focus :rooms pane via Tab to switch to ##{room_name}. Screen:\n#{screen_text(tui)}"
        )
      end

      found? =
        room_line_matches?(highlighted_room_line(tui) || "", room_name) or
          walk_rooms_sidebar(tui, room_name, "up", 30) or
          walk_rooms_sidebar(tui, room_name, "down", 30)

      unless found? do
        flunk(
          "Could not highlight ##{room_name} in TUI Rooms sidebar. Visible rows: #{inspect(rooms_sidebar_lines(tui))}"
        )
      end

      press_key(tui, "enter")
      sync_tui(tui)

      switched? = poll_until(fn -> header_shows_room?(screen_text(tui), room_name) end, 2_000)

      unless switched? do
        flunk(
          "Expected TUI active room header to switch to ##{room_name} after pressing Enter in :rooms sidebar. Screen:\n#{screen_text(tui)}"
        )
      end

      :ok
    end
  end

  @doc "Stops a TUI server (and any associated session output agent) gracefully."
  def stop_tui(%{pid: pid, output_agent: agent}) do
    safe_stop_genserver(pid)
    safe_stop_agent(agent)
  end

  def stop_tui(tui_or_pid) do
    safe_stop_genserver(tui_pid(tui_or_pid))
  end

  # ---------------------------------------------------------------------------
  # 2. Live OTP :ssh Daemon & Client Driver
  # ---------------------------------------------------------------------------

  @doc "Generates an ephemeral Ed25519 SSH keypair inside `dir`. Returns `{openssh_pub, dir}`."
  def generate_ed25519_keypair(dir) when is_binary(dir) do
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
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
        "e2e@freechat",
        "-q"
      ])

    File.chmod!(priv_path, 0o600)
    openssh_pub = priv_path |> Kernel.<>(".pub") |> File.read!() |> String.trim()
    {openssh_pub, dir}
  end

  @doc """
  Starts an ephemeral `ExRatatui.SSH.Daemon` configured via `Freechat.SSH.Supervisor.daemon_opts/1`
  on an OS-assigned port (`port: 0`), discovering the bound port via `:ssh.daemon_info/1`.
  Automatically stops the daemon and removes the temp directory in `on_exit`.
  """
  def start_ephemeral_ssh_daemon(opts \\ []) when is_list(opts) do
    tmp_dir =
      Keyword.get_lazy(opts, :tmp_dir, fn ->
        Path.join(System.tmp_dir!(), "freechat_e2e_ssh_#{System.unique_integer([:positive])}")
      end)

    sys_dir = Path.join(tmp_dir, "system")
    File.mkdir_p!(sys_dir)
    _ = Daemon.ensure_host_key!(sys_dir)

    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(tmp_dir) end)

    extra_opts = Keyword.drop(opts, [:tmp_dir])

    daemon_opts =
      ([port: 0, system_dir: sys_dir] ++ extra_opts)
      |> SSHSupervisor.daemon_opts()
      |> Keyword.put(:name, nil)

    {:ok, daemon_pid} = Daemon.start_link(daemon_opts)

    ExUnit.Callbacks.on_exit(fn ->
      safe_stop_genserver(daemon_pid)
    end)

    {:ok, daemon_ref} = Daemon.daemon_ref(daemon_pid)
    {:ok, info} = :ssh.daemon_info(daemon_ref)
    port = Keyword.fetch!(info, :port)

    %{
      daemon_pid: daemon_pid,
      port: port,
      tmp_dir: tmp_dir,
      sys_dir: sys_dir
    }
  end

  @doc "Generates and registers an ephemeral Ed25519 SSH key for `scope`. Returns `{ssh_key, client_dir}`."
  def register_ephemeral_ssh_key!(scope, tmp_dir, title \\ "E2E SSH Key") do
    client_dir = Path.join(tmp_dir, "client_#{System.unique_integer([:positive])}")
    {openssh_pub, ^client_dir} = generate_ed25519_keypair(client_dir)

    {:ok, ssh_key} =
      Accounts.create_user_ssh_key(scope, %{
        title: title,
        public_key: openssh_pub
      })

    {ssh_key, client_dir}
  end

  @doc """
  Opens a real OTP `:ssh` session with PTY and starts the interactive shell.

  Options:
  - `:client_dir` (for `:publickey` auth) OR `:password` (for `:password` auth)
  - `:term` (default `~c"xterm-256color"`)
  - `:width` (default `100`), `:height` (default `30`)
  - `:pixel_width` & `:pixel_height` — optional; when provided, passed directly
    in `:ssh_connection.ptty_alloc/4` (using OTP's `:pixel_widh` / `:pixel_height`
    options) so the server channel receives pixel dimensions on initial PTY setup.
    Use `ssh_window_change/5` for post-shell resizes.
  """
  def connect_ssh_session(port, username, opts \\ [])
      when is_integer(port) and is_binary(username) do
    auth_opts =
      case Keyword.fetch(opts, :client_dir) do
        {:ok, client_dir} ->
          [
            {:auth_methods, ~c"publickey"},
            {:user_dir, String.to_charlist(client_dir)}
          ]

        :error ->
          password = Keyword.fetch!(opts, :password)

          [
            {:auth_methods, ~c"password"},
            {:password, String.to_charlist(password)}
          ]
      end

    connect_opts =
      [
        {:user, String.to_charlist(username)},
        {:silently_accept_hosts, true},
        {:user_interaction, false}
      ] ++ auth_opts

    {:ok, conn} = :ssh.connect(~c"127.0.0.1", port, connect_opts, 5_000)

    ExUnit.Callbacks.on_exit(fn ->
      safe_close_ssh(conn)
    end)

    {:ok, chan} = :ssh_connection.session_channel(conn, 1_048_576, 32_768, 5_000)

    term =
      case Keyword.get(opts, :term, ~c"xterm-256color") do
        t when is_binary(t) -> String.to_charlist(t)
        t when is_list(t) -> t
      end

    width = Keyword.get(opts, :width, 100)
    height = Keyword.get(opts, :height, 30)
    pw = Keyword.get(opts, :pixel_width)
    ph = Keyword.get(opts, :pixel_height)

    pty_opts =
      if is_integer(pw) or is_integer(ph) do
        # OTP :ssh_connection.ptty_alloc/4 uses the legacy atom `:pixel_widh` (without "t").
        [
          term: term,
          width: width,
          height: height,
          pixel_widh: pw || width * 10,
          pixel_height: ph || height * 20
        ]
      else
        [term: term, width: width, height: height]
      end

    :success = :ssh_connection.ptty_alloc(conn, chan, pty_opts, 5_000)
    :ok = :ssh_connection.shell(conn, chan)

    %{conn: conn, chan: chan}
  end

  @doc "Sends raw input bytes over an open OTP `:ssh` session channel."
  def send_ssh_input(%{conn: conn, chan: chan}, bytes) when is_binary(bytes) do
    :ok = :ssh_connection.send(conn, chan, bytes, 5_000)
  end

  @doc """
  Sends a bare ESC (`<<0x1B>>`) byte over SSH and sleeps `>= 80ms` so
  `ExRatatui.SSH`'s 50ms `@esc_timeout_ms` disambiguation timer fires cleanly.
  """
  def send_ssh_esc(%{conn: conn, chan: chan}, wait_ms \\ 100) do
    :ok = :ssh_connection.send(conn, chan, <<0x1B>>, 5_000)
    Process.sleep(max(wait_ms, 80))
    :ok
  end

  @doc "Sends an SSH `window_change` event (character + pixel dimensions)."
  def ssh_window_change(
        %{conn: conn, chan: chan},
        width,
        height,
        pixel_width \\ 0,
        pixel_height \\ 0
      ) do
    :ok = :ssh_connection.window_change(conn, chan, width, height, pixel_width, pixel_height)
  end

  @doc """
  Flow-control-safe SSH wire reader: collects `{:ssh_cm, conn, {:data, chan, 0, chunk}}`
  frames, ALWAYS calling `:ssh_connection.adjust_window(conn, chan, byte_size(chunk))`,
  until `predicate.(acc)` returns truthy or `timeout_ms` expires.

  Returns `{:ok, acc}` when matched or `{:timeout, acc}` on timeout.
  """
  def wait_for_ssh_output(conn, chan, predicate, timeout_ms \\ 2_500)
      when is_function(predicate, 1) and is_integer(timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_ssh_output(conn, chan, predicate, deadline, <<>>)
  end

  @doc """
  Drains any currently arriving SSH channel bytes (adjusting window on every chunk)
  until the stream is idle for `idle_ms` or `max_ms` elapses.
  """
  def collect_ssh_output(conn, chan, idle_ms \\ 200, max_ms \\ 1_500) do
    deadline = System.monotonic_time(:millisecond) + max_ms
    do_collect_ssh_output(conn, chan, idle_ms, deadline, <<>>)
  end

  @doc "Closes an OTP `:ssh` session safely."
  def close_ssh_session(%{conn: conn}), do: safe_close_ssh(conn)

  # ---------------------------------------------------------------------------
  # 3. Pure ANSI / OSC / Bell / Graphics Wire Parsers
  # ---------------------------------------------------------------------------

  @doc """
  Extracts all OSC 0 window titles (`\\e]0;<title>\\a` or `\\e]0;<title>\\e\\\\`)
  from raw SSH bytes in order of arrival.
  """
  def extract_osc0_titles(raw_bytes) when is_binary(raw_bytes) do
    ~r/\e\]0;([^\x07\e]*)(?:\x07|\e\\)/
    |> Regex.scan(raw_bytes)
    |> Enum.map(fn [_, title] -> title end)
  end

  @doc """
  Counts standalone terminal bell bytes (`<<7>>` / `\\a`) in `raw_bytes`.

  Strips APC (`\\e_...\\e\\\\`), DCS (`\\eP...\\e\\\\`), and ALL OSC sequences
  (`\\e]...\\a` / `\\e]...\\e\\\\`) BEFORE counting `<<7>>` so OSC 0 window titles
  and iTerm2 image payloads never false-positive as bells.
  """
  def count_standalone_bells(raw_bytes) when is_binary(raw_bytes) do
    stripped =
      raw_bytes
      |> then(&Regex.replace(~r/\e_.*?\e\\/s, &1, ""))
      |> then(&Regex.replace(~r/\eP.*?\e\\/s, &1, ""))
      |> then(&Regex.replace(~r/\e\][^\x07\e]*(?:\x07|\e\\)/, &1, ""))

    stripped |> :binary.matches(<<7>>) |> length()
  end

  @doc "Strips APC, DCS, OSC, CSI, 2-byte ESC sequences, and BEL from raw ANSI output."
  def strip_ansi(raw_bytes) when is_binary(raw_bytes) do
    raw_bytes
    |> then(&Regex.replace(~r/\e_.*?\e\\/s, &1, ""))
    |> then(&Regex.replace(~r/\eP.*?\e\\/s, &1, ""))
    |> then(&Regex.replace(~r/\e\][^\x07\e]*(?:\x07|\e\\)/, &1, ""))
    |> then(&Regex.replace(~r/\e\[[0-9;]*[Hf]/, &1, " "))
    |> then(&Regex.replace(~r/\e\[[0-?]*[ -\/]*[@-~]/, &1, ""))
    |> then(&Regex.replace(~r/\e[@-Z\\-_]/, &1, ""))
    |> String.replace(<<7>>, "")
  end

  @doc "Returns `true` if `raw_bytes` contains Kitty graphics APC payload (`\\e_G`)."
  def has_kitty_graphics?(raw_bytes) when is_binary(raw_bytes) do
    String.contains?(raw_bytes, "\e_G")
  end

  @doc "Returns `true` if `raw_bytes` contains Sixel DCS payload (`\\eP...q`)."
  def has_sixel_graphics?(raw_bytes) when is_binary(raw_bytes) do
    Regex.match?(~r/\eP[0-9;]*q/, raw_bytes)
  end

  @doc "Returns `true` if `raw_bytes` contains iTerm2 inline image OSC 1337 payload."
  def has_iterm2_graphics?(raw_bytes) when is_binary(raw_bytes) do
    String.contains?(raw_bytes, "\e]1337;File=")
  end

  @doc """
  Returns `true` if `text_or_bytes` contains Unicode half-block image glyphs (`▀`, `▄`).

  Deliberately excludes full block (`█`, U+2588) because `ExRatatui.Widgets.Scrollbar`
  uses `"█"` for its thumb glyph while `ratatui-image` `:halfblocks` emits only `"▀"`/`"▄"`.
  """
  def has_halfblocks?(text_or_bytes) when is_binary(text_or_bytes) do
    String.contains?(text_or_bytes, "▀") or String.contains?(text_or_bytes, "▄")
  end

  # -- Private helpers --

  defp do_wait_for_ssh_output(conn, chan, predicate, deadline, acc) do
    if predicate.(acc) do
      {:ok, acc}
    else
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        {:timeout, acc}
      else
        receive do
          {:ssh_cm, ^conn, {:data, ^chan, 0, chunk}} ->
            :ok = :ssh_connection.adjust_window(conn, chan, byte_size(chunk))
            do_wait_for_ssh_output(conn, chan, predicate, deadline, acc <> chunk)

          {:ssh_cm, ^conn, {:eof, ^chan}} ->
            if predicate.(acc), do: {:ok, acc}, else: {:timeout, acc}

          {:ssh_cm, ^conn, {:closed, ^chan}} ->
            if predicate.(acc), do: {:ok, acc}, else: {:timeout, acc}
        after
          min(remaining, 100) ->
            do_wait_for_ssh_output(conn, chan, predicate, deadline, acc)
        end
      end
    end
  end

  defp do_collect_ssh_output(conn, chan, idle_ms, deadline, acc) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      acc
    else
      wait = min(idle_ms, remaining)

      receive do
        {:ssh_cm, ^conn, {:data, ^chan, 0, chunk}} ->
          :ok = :ssh_connection.adjust_window(conn, chan, byte_size(chunk))
          do_collect_ssh_output(conn, chan, idle_ms, deadline, acc <> chunk)

        {:ssh_cm, ^conn, {:eof, ^chan}} ->
          acc

        {:ssh_cm, ^conn, {:closed, ^chan}} ->
          acc
      after
        wait -> acc
      end
    end
  end

  defp tui_pid(%{pid: pid}), do: pid
  defp tui_pid(pid) when is_pid(pid), do: pid

  defp valid_font_size?({fw, fh})
       when is_integer(fw) and fw > 0 and is_integer(fh) and fh > 0,
       do: true

  defp valid_font_size?(_), do: false

  defp maybe_put_new(opts, _key, nil), do: opts
  defp maybe_put_new(opts, key, value), do: Keyword.put_new(opts, key, value)

  defp safe_stop_genserver(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid, :normal, 2_000)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  defp safe_stop_agent(agent) when is_pid(agent) do
    if Process.alive?(agent) do
      try do
        Agent.stop(agent, :normal, 2_000)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  defp poll_until(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_poll_until(fun, deadline)
  end

  defp do_poll_until(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(25)
        do_poll_until(fun, deadline)
      end
    end
  end

  defp rooms_sidebar_lines(tui) do
    tui
    |> screen_text()
    |> String.split("\n")
    |> Enum.drop(3)
    |> Enum.flat_map(fn line ->
      trimmed = String.trim_leading(line)

      if String.starts_with?(trimmed, ["│", "┃", "║"]) do
        case String.split(trimmed, ["│", "┃", "║"]) do
          ["", first_cell | _] -> [first_cell]
          _ -> []
        end
      else
        []
      end
    end)
  end

  defp highlighted_room_line(tui) do
    tui
    |> rooms_sidebar_lines()
    |> Enum.find(&String.contains?(&1, "▸"))
  end

  defp room_visible_in_sidebar?(tui, room_name) do
    tui
    |> rooms_sidebar_lines()
    |> Enum.any?(&room_line_matches?(&1, room_name))
  end

  defp room_line_matches?(line, room_name) do
    Regex.match?(~r/##{Regex.escape(room_name)}(?:$|[^a-zA-Z0-9_-])/, line)
  end

  defp header_shows_room?(screen, room_name) do
    header = screen |> String.split("\n") |> Enum.take(4) |> Enum.join("\n")
    Regex.match?(~r/##{Regex.escape(room_name)}(?:$|[^a-zA-Z0-9_-])/, header)
  end

  defp rooms_pane_focused?(tui) do
    before = highlighted_room_line(tui)
    press_key(tui, "down")
    sync_tui(tui)
    after_down = highlighted_room_line(tui)

    if after_down != before do
      true
    else
      press_key(tui, "up")
      sync_tui(tui)
      highlighted_room_line(tui) != before
    end
  end

  defp walk_rooms_sidebar(tui, room_name, direction, max_steps) do
    result =
      Enum.reduce_while(1..max_steps, highlighted_room_line(tui), fn _step, prev_line ->
        press_key(tui, direction)
        sync_tui(tui)
        curr_line = highlighted_room_line(tui)

        cond do
          is_binary(curr_line) and room_line_matches?(curr_line, room_name) ->
            {:halt, :found}

          curr_line == prev_line ->
            {:halt, :not_found}

          true ->
            {:cont, curr_line}
        end
      end)

    result == :found
  end

  defp find_timeline_bounds(%{cells: cells, width: width, height: height}) do
    by_row = Enum.group_by(cells, & &1.row)
    cell_map = Map.new(cells, fn cell -> {{cell.row, cell.col}, cell.symbol} end)

    body_top =
      by_row
      |> Enum.filter(fn {row, _} -> row >= 3 end)
      |> Enum.sort_by(fn {row, _} -> row end)
      |> Enum.find_value(fn {row, row_cells} ->
        top_lefts =
          row_cells
          |> Enum.filter(&(&1.symbol in @top_left_corners))
          |> Enum.map(& &1.col)
          |> Enum.sort()

        case top_lefts do
          [_rooms_left, timeline_left | rest_lefts] ->
            {row, timeline_left, List.first(rest_lefts), row_cells}

          _ ->
            nil
        end
      end)

    case body_top do
      {top_row, left_col, next_left, row_cells} ->
        right_limit = if next_left, do: next_left - 1, else: width - 1

        right_col =
          row_cells
          |> Enum.filter(fn c ->
            c.col > left_col and c.col <= right_limit and c.symbol in @top_right_corners
          end)
          |> Enum.map(& &1.col)
          |> Enum.max(fn -> right_limit end)

        bottom_row = find_timeline_bottom_row(cell_map, top_row, height, left_col)

        if is_integer(bottom_row) and bottom_row > top_row + 1 and right_col > left_col + 1 do
          {:ok, {top_row, bottom_row, left_col, right_col}}
        else
          :error
        end

      nil ->
        :error
    end
  end

  defp find_timeline_bottom_row(cell_map, top_row, height, left_col) do
    rows = if top_row + 1 <= height - 1, do: (top_row + 1)..(height - 1), else: []
    Enum.find(rows, &(Map.get(cell_map, {&1, left_col}) in @bottom_left_corners))
  end

  defp safe_close_ssh(conn) do
    try do
      :ssh.close(conn)
    catch
      _, _ -> :ok
    end

    :ok
  end
end
