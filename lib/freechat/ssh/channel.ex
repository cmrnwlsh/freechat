defmodule Freechat.SSH.Channel do
  @moduledoc """
  OTP `:ssh_server_channel` implementation for Freechat built exclusively on
  public `ExRatatui.Session`, `ExRatatui.Transport`, and
  `ExRatatui.Transport.ByteStream` APIs.

  In addition to full lifecycle parity with `ExRatatui.SSH` (shell/subsystem
  flows, alt-screen enter/leave, 50ms bare-Esc detection, resize handling, and
  clean disconnect teardown), this channel:

    * Captures the client PTY `$TERM` and pixel cell size (`pw/w`, `ph/h`) to
      configure a concrete `ExRatatui.Session` image protocol and font size,
      updating font size live on `:window_change`.
    * Injects FIFO-serialized `:bell_fn` (`\\a`), sanitized `:osc_title_fn`
      (OSC 0 `\\e]0;<title>\\a`), `:set_image_protocol_fn`,
      `:initial_image_protocol`, and `:initial_font_size` into `ChatApp.mount/1`.
  """

  @behaviour :ssh_server_channel
  @behaviour ExRatatui.Transport

  require Logger

  alias ExRatatui.Event
  alias ExRatatui.Session
  alias ExRatatui.Transport
  alias ExRatatui.Transport.ByteStream

  @enter_screen "\e[?1049h\e[?25l"
  @leave_screen "\e[?1049l\e[?25h\e[0m"
  @cpr_size_query "\e[s\e[9999;9999H\e[6n\e[u"
  @push_keyboard_enhancement "\e[>15u"
  @pop_keyboard_enhancement "\e[<u"
  @enable_mouse_capture "\e[?1000h\e[?1002h\e[?1003h\e[?1006h"
  @disable_mouse_capture "\e[?1006l\e[?1003l\e[?1002l\e[?1000l"

  @esc_timeout_ms 50
  @stop_grace_ms 5_000
  @sync_shutdown_wait_ms 100
  @send_timeout_ms 5_000
  @default_font_size {10, 20}
  @max_cell_width 64
  @max_cell_height 128
  @max_pty_width 512
  @max_pty_height 256
  @max_osc_title_graphemes 128
  @max_osc_title_bytes 512

  @concrete_protocols [:halfblocks, :kitty, :sixel, :iterm2]

  @type concrete_image_protocol :: :halfblocks | :kitty | :sixel | :iterm2
  @type sender_fn :: (term(), non_neg_integer(), iodata() -> :ok | {:error, term()})
  @type replier_fn :: (term(), boolean(), :success | :failure, non_neg_integer() -> :ok)
  @type starter_fn :: (keyword() -> {:ok, pid()} | {:error, term()})
  @type user_fn :: (term(), [atom()] -> keyword() | {:error, term()})

  defstruct [
    :mod,
    :app_opts,
    :conn,
    :channel_id,
    :session,
    :server_pid,
    :sender,
    :replier,
    :starter,
    :user_fn,
    image_protocol: :auto,
    image_font_size: @default_font_size,
    initial_image_protocol: :halfblocks,
    initial_font_size: @default_font_size,
    rendering: false,
    subsystem_mode: false,
    esc_timer: nil,
    keyboard_enhancement: false,
    mouse_capture: false,
    stop_grace_ms: @stop_grace_ms
  ]

  @type t :: %__MODULE__{
          mod: module(),
          app_opts: keyword(),
          conn: term() | nil,
          channel_id: non_neg_integer() | nil,
          session: Session.t() | nil,
          server_pid: pid() | nil,
          sender: sender_fn(),
          replier: replier_fn(),
          starter: starter_fn(),
          user_fn: user_fn(),
          image_protocol: ExRatatui.Image.protocol() | nil,
          image_font_size: {pos_integer(), pos_integer()},
          initial_image_protocol: concrete_image_protocol(),
          initial_font_size: {pos_integer(), pos_integer()},
          rendering: boolean(),
          subsystem_mode: boolean(),
          esc_timer: reference() | nil,
          keyboard_enhancement: boolean(),
          mouse_capture: boolean(),
          stop_grace_ms: non_neg_integer()
        }

  ## :ssh_server_channel callbacks

  @impl :ssh_server_channel
  def init(args) when is_list(args) do
    mod = Keyword.fetch!(args, :mod)
    app_opts = Keyword.get(args, :app_opts, [])
    image_protocol = Keyword.get(args, :image_protocol, :auto)
    image_font_size = normalize_font_size(Keyword.get(args, :image_font_size, @default_font_size))

    state = %__MODULE__{
      mod: mod,
      app_opts: app_opts,
      sender: Keyword.get(args, :sender, &default_send/3),
      replier: Keyword.get(args, :replier, &:ssh_connection.reply_request/4),
      starter: Keyword.get(args, :starter, &Transport.start_server/1),
      user_fn: Keyword.get(args, :user_fn, &:ssh.connection_info/2),
      subsystem_mode: Keyword.get(args, :subsystem, false),
      image_protocol: image_protocol,
      image_font_size: image_font_size,
      initial_image_protocol: resolve_image_protocol(image_protocol, nil),
      initial_font_size: image_font_size,
      keyboard_enhancement: Keyword.get(app_opts, :keyboard_enhancement, false),
      mouse_capture: Keyword.get(app_opts, :mouse_capture, false),
      stop_grace_ms: Keyword.get(args, :stop_grace_ms, @stop_grace_ms)
    }

    {:ok, state}
  end

  @impl :ssh_server_channel
  def handle_msg(
        {:ssh_channel_up, channel_id, conn},
        %__MODULE__{subsystem_mode: true} = state
      ) do
    initial_protocol = resolve_image_protocol(state.image_protocol, nil)
    initial_font_size = normalize_font_size(state.image_font_size)
    session = build_session(80, 24, initial_protocol, initial_font_size)

    primed = %{
      state
      | session: session,
        conn: conn,
        channel_id: channel_id,
        initial_image_protocol: initial_protocol,
        initial_font_size: initial_font_size
    }

    case start_server(primed) do
      {:ok, server_pid} ->
        _ = safe_write(primed.sender, conn, channel_id, @cpr_size_query)
        {:ok, %{primed | server_pid: server_pid, rendering: true}}

      {:error, _reason} ->
        Session.close(session)
        {:stop, channel_id, %{state | conn: conn, channel_id: channel_id}}
    end
  end

  def handle_msg({:ssh_channel_up, channel_id, conn}, %__MODULE__{} = state) do
    {:ok, %{state | channel_id: channel_id, conn: conn}}
  end

  def handle_msg(
        :esc_timeout,
        %__MODULE__{session: %Session{} = session, server_pid: server_pid} = state
      )
      when is_pid(server_pid) do
    Session.reset_parser(session)
    send(server_pid, {:ex_ratatui_event, %Event.Key{code: "esc", modifiers: [], kind: "press"}})
    {:ok, %{state | esc_timer: nil}}
  end

  def handle_msg(:esc_timeout, %__MODULE__{} = state) do
    {:ok, %{state | esc_timer: nil}}
  end

  def handle_msg({:EXIT, pid, _reason}, %__MODULE__{server_pid: pid, channel_id: id} = state) do
    _ = maybe_leave_screen(state)
    state = cancel_esc_timer(state)
    {:stop, id, %{state | server_pid: nil, rendering: false}}
  end

  def handle_msg(_msg, %__MODULE__{} = state), do: {:ok, state}

  @impl :ssh_server_channel
  def handle_ssh_msg(
        {:ssh_cm, conn, {:pty, channel_id, want_reply, {term, width, height, pw, ph, _modes}}},
        %__MODULE__{session: nil} = state
      ) do
    {w, h} = normalize_pty_size(width, height)
    initial_protocol = resolve_image_protocol(state.image_protocol, term)
    initial_font_size = compute_font_size(width, height, pw, ph, state.image_font_size)
    session = build_session(w, h, initial_protocol, initial_font_size)

    state.replier.(conn, want_reply, :success, channel_id)

    {:ok,
     %{
       state
       | session: session,
         conn: conn,
         channel_id: channel_id,
         initial_image_protocol: initial_protocol,
         initial_font_size: initial_font_size
     }}
  end

  def handle_ssh_msg(
        {:ssh_cm, conn, {:pty, channel_id, want_reply, {_term, width, height, pw, ph, _modes}}},
        %__MODULE__{session: %Session{}} = state
      ) do
    {w, h} = normalize_pty_size(width, height)
    state = maybe_update_font_size(state, width, height, pw, ph)
    _ = Session.resize(state.session, w, h)
    if is_pid(state.server_pid), do: send(state.server_pid, {:ex_ratatui_resize, w, h})
    state.replier.(conn, want_reply, :success, channel_id)
    {:ok, state}
  end

  def handle_ssh_msg(
        {:ssh_cm, conn, {:shell, channel_id, want_reply}},
        %__MODULE__{session: nil} = state
      ) do
    state.replier.(conn, want_reply, :failure, channel_id)
    {:stop, channel_id, state}
  end

  def handle_ssh_msg(
        {:ssh_cm, conn, {:shell, channel_id, want_reply}},
        %__MODULE__{server_pid: server_pid} = state
      )
      when is_pid(server_pid) do
    state.replier.(conn, want_reply, :failure, channel_id)
    {:ok, state}
  end

  def handle_ssh_msg(
        {:ssh_cm, conn, {:shell, channel_id, want_reply}},
        %__MODULE__{session: %Session{}} = state
      ) do
    case start_server(state) do
      {:ok, server_pid} ->
        state.replier.(conn, want_reply, :success, channel_id)
        {:ok, %{state | server_pid: server_pid, rendering: true}}

      {:error, _reason} ->
        state.replier.(conn, want_reply, :failure, channel_id)
        {:stop, channel_id, state}
    end
  end

  def handle_ssh_msg(
        {:ssh_cm, _conn, {:data, _channel_id, _type, data}},
        %__MODULE__{session: %Session{} = session, server_pid: server_pid} = state
      )
      when is_pid(server_pid) and is_binary(data) and byte_size(data) > 0 do
    state = cancel_esc_timer(state)
    events = Session.feed_input(session, data)
    Enum.each(events, &dispatch_input_event(&1, session, server_pid))
    {:ok, maybe_arm_esc_timer(state, data)}
  end

  def handle_ssh_msg(
        {:ssh_cm, _conn, {:window_change, _channel_id, width, height, pw, ph}},
        %__MODULE__{session: %Session{}, server_pid: server_pid} = state
      )
      when is_pid(server_pid) do
    {w, h} = normalize_pty_size(width, height)
    state = maybe_update_font_size(state, width, height, pw, ph)
    :ok = ByteStream.forward_resize(state.session, server_pid, w, h)
    {:ok, state}
  end

  def handle_ssh_msg(
        {:ssh_cm, _conn, {:window_change, _channel_id, width, height, pw, ph}},
        %__MODULE__{session: %Session{}, server_pid: nil} = state
      ) do
    {w, h} = normalize_pty_size(width, height)
    state = maybe_update_font_size(state, width, height, pw, ph)
    _ = Session.resize(state.session, w, h)
    {:ok, state}
  end

  def handle_ssh_msg(
        {:ssh_cm, conn, {:exec, channel_id, want_reply, _cmd}},
        %__MODULE__{server_pid: server_pid} = state
      )
      when is_pid(server_pid) do
    state.replier.(conn, want_reply, :failure, channel_id)
    {:ok, state}
  end

  def handle_ssh_msg(
        {:ssh_cm, conn, {:exec, channel_id, want_reply, _cmd}},
        %__MODULE__{} = state
      ) do
    state.replier.(conn, want_reply, :failure, channel_id)
    {:stop, channel_id, state}
  end

  def handle_ssh_msg({:ssh_cm, _conn, {:eof, channel_id}}, %__MODULE__{} = state) do
    {:stop, channel_id, state}
  end

  def handle_ssh_msg(
        {:ssh_cm, conn, {:env, channel_id, want_reply, _var, _val}},
        %__MODULE__{} = state
      ) do
    state.replier.(conn, want_reply, :failure, channel_id)
    {:ok, state}
  end

  def handle_ssh_msg({:ssh_cm, _conn, {:exit_status, channel_id, _status}}, %__MODULE__{} = state) do
    {:stop, channel_id, state}
  end

  def handle_ssh_msg(
        {:ssh_cm, _conn, {:exit_signal, channel_id, _, _, _}},
        %__MODULE__{} = state
      ) do
    {:stop, channel_id, state}
  end

  def handle_ssh_msg({:ssh_cm, _conn, {:signal, _channel_id, _name}}, %__MODULE__{} = state) do
    {:ok, state}
  end

  def handle_ssh_msg(_msg, %__MODULE__{} = state), do: {:ok, state}

  @impl :ssh_server_channel
  def terminate(_reason, %__MODULE__{} = state) do
    _ = cancel_esc_timer(state)
    _ = maybe_leave_screen(state)
    _ = stop_server_and_close_session(state.server_pid, state.session, state.stop_grace_ms)
    :ok
  end

  ## Public pure helpers

  @doc """
  Resolves a concrete `ExRatatui.Session` image protocol (`:halfblocks | :kitty | :sixel | :iterm2`)
  from daemon configuration and the client's PTY `$TERM`.

  Explicit non-`:auto` daemon configuration always takes precedence. Otherwise
  `$TERM` is decoded safely and matched against known graphics-capable terminals,
  defaulting to `:halfblocks`.
  """
  @spec resolve_image_protocol(term(), term()) :: concrete_image_protocol()
  def resolve_image_protocol(configured, _term) when configured in @concrete_protocols do
    configured
  end

  def resolve_image_protocol(_configured, term) do
    term
    |> decode_term()
    |> String.trim()
    |> String.downcase()
    |> match_term_protocol()
  end

  @doc """
  Computes terminal cell pixel dimensions `{cell_w, cell_h}` from PTY character
  and pixel dimensions, requiring all four raw integers to be strictly positive.

  Falls back to normalized `fallback` (default `{10, 20}`) whenever any raw
  dimension is missing/zero or divides below `1`, and clamps the upper bound to
  `{64, 128}`.
  """
  @spec compute_font_size(term(), term(), term(), term(), {pos_integer(), pos_integer()} | nil) ::
          {pos_integer(), pos_integer()}
  def compute_font_size(width, height, pw, ph, fallback \\ @default_font_size)

  def compute_font_size(width, height, pw, ph, fallback)
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 and
             is_integer(pw) and pw > 0 and is_integer(ph) and ph > 0 do
    cell_w = div(pw, width)
    cell_h = div(ph, height)

    if cell_w >= 1 and cell_h >= 1 do
      {min(cell_w, @max_cell_width), min(cell_h, @max_cell_height)}
    else
      normalize_font_size(fallback)
    end
  end

  def compute_font_size(_width, _height, _pw, _ph, fallback), do: normalize_font_size(fallback)

  @doc """
  Sanitizes an untrusted window title for safe inclusion in an OSC 0 sequence.

  Drops invalid UTF-8 chunks, filters out C0 (`U+0000..U+001F`), DEL (`U+007F`),
  and C1 (`U+0080..U+009F`) codepoints while preserving valid multibyte UTF-8
  such as `"·"`, emojis, and CJK, and truncates cleanly to at most 128 graphemes
  and 512 UTF-8 bytes.
  """
  @spec sanitize_osc_title(term()) :: String.t()
  def sanitize_osc_title(title) when is_binary(title) do
    title
    |> drop_invalid_utf8()
    |> strip_osc_controls()
    |> String.slice(0, @max_osc_title_graphemes)
    |> truncate_to_max_bytes(@max_osc_title_bytes)
  end

  def sanitize_osc_title(_), do: ""

  @doc """
  Formats a sanitized OSC 0 terminal title escape sequence (`ESC ] 0 ; <title> BEL`).
  """
  @spec format_osc_title(term()) :: binary()
  def format_osc_title(title) do
    clean = sanitize_osc_title(title)
    <<27, ?], ?0, ?;, clean::binary, 7>>
  end

  @doc """
  Builds a FIFO-safe writer callback backed by `sender.(conn, channel_id, bytes)`
  that swallows `:closed` errors and exits cleanly.
  """
  @spec make_writer_fn(sender_fn(), term(), non_neg_integer()) :: Transport.writer_fn()
  def make_writer_fn(sender, conn, channel_id) when is_function(sender, 3) do
    fn bytes -> safe_write(sender, conn, channel_id, bytes) end
  end

  @doc """
  Builds a protocol-switching callback for `ExRatatui.Session` that maps `:auto`
  back to `initial_protocol` (preserving `image_font_size`), treats `:off` and
  unknown atoms as no-ops, and applies concrete protocols directly.
  """
  @spec make_set_image_protocol_fn(Session.t(), concrete_image_protocol()) :: (atom() -> :ok)
  def make_set_image_protocol_fn(%Session{} = session, initial_protocol)
      when initial_protocol in @concrete_protocols do
    fn
      :off ->
        :ok

      :auto ->
        Session.set_image_protocol(session, initial_protocol)

      protocol when protocol in @concrete_protocols ->
        Session.set_image_protocol(session, protocol)

      _other ->
        :ok
    end
  end

  @doc false
  @spec start_server(t()) :: {:ok, pid()} | {:error, term()}
  def start_server(%__MODULE__{} = state) do
    writer_fn = make_writer_fn(state.sender, state.conn, state.channel_id)
    bell_fn = fn -> writer_fn.(<<7>>) end
    osc_title_fn = fn title -> writer_fn.(format_osc_title(title)) end

    set_image_protocol_fn =
      make_set_image_protocol_fn(state.session, state.initial_image_protocol)

    opts =
      state.app_opts
      |> Keyword.put_new(:bell_fn, bell_fn)
      |> Keyword.put_new(:osc_title_fn, osc_title_fn)
      |> Keyword.put_new(:set_image_protocol_fn, set_image_protocol_fn)
      |> Keyword.put_new(:initial_image_protocol, state.initial_image_protocol)
      |> Keyword.put_new(:initial_font_size, state.initial_font_size)
      |> Keyword.put(:mod, state.mod)
      |> Keyword.put(:name, nil)
      |> Keyword.put(:transport, {:session, state.session, writer_fn})
      |> put_ssh_user(state)

    _ = safe_write(state.sender, state.conn, state.channel_id, enter_screen(state))

    case state.starter.(opts) do
      {:ok, pid} ->
        {:ok, pid}

      error ->
        _ = safe_write(state.sender, state.conn, state.channel_id, leave_screen(state))
        error
    end
  end

  @doc false
  @spec normalize_pty_size(term(), term()) :: {pos_integer(), pos_integer()}
  def normalize_pty_size(width, height) do
    {
      fallback_dimension(width, 80, @max_pty_width),
      fallback_dimension(height, 24, @max_pty_height)
    }
  end

  ## Private helpers

  defp default_send(conn, channel_id, data) do
    :ssh_connection.send(conn, channel_id, data, @send_timeout_ms)
  end

  defp build_session(width, height, protocol, font_size) do
    session = Session.new(width, height)
    :ok = Session.set_image_protocol(session, protocol)
    :ok = Session.set_image_font_size(session, font_size)
    session
  end

  defp safe_write(sender, conn, channel_id, bytes) do
    case sender.(conn, channel_id, bytes) do
      :ok ->
        :ok

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        Logger.warning("Freechat.SSH.Channel writer failed: #{inspect(reason)}")
        :ok
    end
  catch
    :exit, _reason -> :ok
  end

  defp put_ssh_user(opts, %__MODULE__{conn: conn, user_fn: user_fn}) do
    case user_fn.(conn, [:user]) do
      [user: user] when is_list(user) or is_binary(user) ->
        put_decoded_ssh_user(opts, decode_term(user))

      _ ->
        opts
    end
  catch
    :exit, _reason -> opts
  end

  defp put_decoded_ssh_user(opts, ""), do: opts
  defp put_decoded_ssh_user(opts, user), do: Keyword.put(opts, :ssh_user, user)

  defp maybe_update_font_size(%__MODULE__{} = state, width, height, pw, ph)
       when is_integer(width) and width > 0 and is_integer(height) and height > 0 and
              is_integer(pw) and pw > 0 and is_integer(ph) and ph > 0 do
    cell_size = compute_font_size(width, height, pw, ph, state.initial_font_size)

    if cell_size != state.initial_font_size do
      _ = Session.set_image_font_size(state.session, cell_size)
      if is_pid(state.server_pid), do: send(state.server_pid, {:ssh_font_size, cell_size})
      %{state | initial_font_size: cell_size}
    else
      state
    end
  end

  defp maybe_update_font_size(%__MODULE__{} = state, _width, _height, _pw, _ph), do: state

  defp normalize_font_size({w, h})
       when is_integer(w) and w > 0 and is_integer(h) and h > 0 do
    {min(w, @max_cell_width), min(h, @max_cell_height)}
  end

  defp normalize_font_size(_), do: @default_font_size

  defp fallback_dimension(n, _default, max_dim) when is_integer(n) and n > 0, do: min(n, max_dim)
  defp fallback_dimension(_n, default, _max_dim), do: default

  defp decode_term(term) when is_binary(term) or is_list(term) do
    case :unicode.characters_to_binary(term) do
      bin when is_binary(bin) -> bin
      _ -> ""
    end
  rescue
    ArgumentError -> ""
  end

  defp decode_term(_), do: ""

  defp match_term_protocol(term) do
    cond do
      kitty_term?(term) -> :kitty
      sixel_term?(term) -> :sixel
      iterm2_term?(term) -> :iterm2
      true -> :halfblocks
    end
  end

  defp kitty_term?(term) do
    term in ["kitty", "ghostty"] or
      String.starts_with?(term, ["xterm-kitty", "kitty-", "xterm-ghostty", "ghostty-", "wezterm"])
  end

  defp sixel_term?(term) do
    term == "foot" or
      String.starts_with?(term, ["foot-", "mlterm", "yaft"]) or
      String.contains?(term, "sixel")
  end

  defp iterm2_term?(term), do: String.starts_with?(term, "iterm")

  defp drop_invalid_utf8(bin) do
    if String.valid?(bin) do
      bin
    else
      bin
      |> String.chunk(:valid)
      |> Enum.filter(&String.valid?/1)
      |> IO.iodata_to_binary()
    end
  end

  defp strip_osc_controls(str) do
    for <<cp::utf8 <- str>>,
        cp > 0x1F and
          (cp < 0x7F or cp > 0x9F) and
          cp not in [0x061C, 0x200E, 0x200F, 0x2028, 0x2029] and
          cp not in 0x202A..0x202E and
          cp not in 0x2066..0x2069,
        into: "",
        do: <<cp::utf8>>
  end

  defp truncate_to_max_bytes(str, max_bytes) when byte_size(str) <= max_bytes, do: str

  defp truncate_to_max_bytes(str, max_bytes) do
    case take_graphemes_within_bytes(String.graphemes(str), max_bytes, [], 0) do
      "" -> truncate_codepoints_to_bytes(str, max_bytes, [], 0)
      truncated -> truncated
    end
  end

  defp take_graphemes_within_bytes([], _max_bytes, acc, _bytes) do
    acc |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp take_graphemes_within_bytes([grapheme | rest], max_bytes, acc, bytes) do
    g_size = byte_size(grapheme)

    if bytes + g_size <= max_bytes do
      take_graphemes_within_bytes(rest, max_bytes, [grapheme | acc], bytes + g_size)
    else
      acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp truncate_codepoints_to_bytes(<<cp::utf8, rest::binary>>, max_bytes, acc, bytes) do
    encoded = <<cp::utf8>>
    cp_size = byte_size(encoded)

    if bytes + cp_size <= max_bytes do
      truncate_codepoints_to_bytes(rest, max_bytes, [encoded | acc], bytes + cp_size)
    else
      acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp truncate_codepoints_to_bytes(<<>>, _max_bytes, acc, _bytes) do
    acc |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp dispatch_input_event(%Event.Resize{width: w, height: h}, %Session{} = session, server_pid)
       when is_integer(w) and w > 0 and is_integer(h) and h > 0 do
    {cw, ch} = normalize_pty_size(w, h)
    :ok = ByteStream.forward_resize(session, server_pid, cw, ch)
  end

  defp dispatch_input_event(%Event.Resize{}, %Session{}, _server_pid), do: :ok

  defp dispatch_input_event(event, %Session{}, server_pid) do
    send(server_pid, {:ex_ratatui_event, event})
    :ok
  end

  defp maybe_arm_esc_timer(%__MODULE__{} = state, data)
       when is_binary(data) and byte_size(data) > 0 do
    if :binary.last(data) == 0x1B do
      ref = Process.send_after(self(), :esc_timeout, @esc_timeout_ms)
      %{state | esc_timer: ref}
    else
      state
    end
  end

  defp maybe_arm_esc_timer(%__MODULE__{} = state, _data), do: state

  defp cancel_esc_timer(%__MODULE__{esc_timer: nil} = state), do: state

  defp cancel_esc_timer(%__MODULE__{esc_timer: ref} = state) do
    Process.cancel_timer(ref)

    receive do
      :esc_timeout -> :ok
    after
      0 -> :ok
    end

    %{state | esc_timer: nil}
  end

  defp stop_server_and_close_session(pid, session, grace_ms) when is_pid(pid) do
    if Process.alive?(pid) do
      ref = Process.monitor(pid)
      Process.exit(pid, :shutdown)
      await_sync_shutdown(pid, ref, session, grace_ms)
    else
      maybe_close_session(session)
    end

    :ok
  end

  defp stop_server_and_close_session(_pid, session, _grace_ms) do
    maybe_close_session(session)
  end

  defp await_sync_shutdown(pid, ref, session, grace_ms) do
    sync_wait = min(grace_ms, @sync_shutdown_wait_ms)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} ->
        maybe_close_session(session)
    after
      sync_wait ->
        Process.demonitor(ref, [:flush])
        finish_graceful_shutdown(pid, session, max(grace_ms - sync_wait, 0))
    end
  end

  defp finish_graceful_shutdown(pid, session, 0) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    await_killed(ref, pid)
    maybe_close_session(session)
  end

  defp finish_graceful_shutdown(pid, session, remaining_ms) do
    spawn_reaper(pid, session, remaining_ms)
  end

  defp spawn_reaper(pid, session, grace_ms) do
    spawn(fn -> reap_server(pid, session, grace_ms) end)
  end

  defp reap_server(pid, session, grace_ms) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} ->
        :ok
    after
      grace_ms ->
        Process.exit(pid, :kill)
        await_killed(ref, pid)
    end

    maybe_close_session(session)
  end

  defp await_killed(ref, pid) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      500 -> :ok
    end
  end

  defp maybe_close_session(nil), do: :ok
  defp maybe_close_session(%Session{} = session), do: Session.close(session)

  defp maybe_leave_screen(%__MODULE__{rendering: false}), do: :ok

  defp maybe_leave_screen(%__MODULE__{sender: sender, conn: conn, channel_id: channel_id} = state) do
    _ = safe_write(sender, conn, channel_id, leave_screen(state))
    :ok
  end

  defp enter_screen(%__MODULE__{} = state) do
    @enter_screen <>
      if(state.keyboard_enhancement, do: @push_keyboard_enhancement, else: "") <>
      if(state.mouse_capture, do: @enable_mouse_capture, else: "")
  end

  defp leave_screen(%__MODULE__{} = state) do
    if(state.mouse_capture, do: @disable_mouse_capture, else: "") <>
      if(state.keyboard_enhancement, do: @pop_keyboard_enhancement, else: "") <>
      @leave_screen
  end
end
