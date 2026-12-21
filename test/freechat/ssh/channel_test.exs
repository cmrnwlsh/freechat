defmodule Freechat.SSH.ChannelTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ExRatatui.Event
  alias ExRatatui.Image
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Session
  alias Freechat.SSH.Channel
  alias Freechat.SSH.Supervisor, as: SSHSupervisor
  alias Freechat.TUI.ImageTaskSupervisor

  @logo_path Path.expand("../../../deps/ex_ratatui/assets/logo.png", __DIR__)

  defp fake_channel_opts(overrides \\ []) do
    test_pid = self()

    defaults = [
      mod: Freechat.TUI.ChatApp,
      sender: fn conn, chan, data ->
        send(test_pid, {:sent, conn, chan, IO.iodata_to_binary(data)})
        :ok
      end,
      replier: fn conn, want_reply, status, chan ->
        send(test_pid, {:replied, conn, want_reply, status, chan})
        :ok
      end,
      starter: fn opts ->
        send(test_pid, {:started, opts})
        {:ok, test_pid}
      end,
      user_fn: fn _conn, [:user] -> [user: ~c"alice"] end
    ]

    Keyword.merge(defaults, overrides)
  end

  describe "Freechat.SSH.Supervisor" do
    test "unconditionally supervises Freechat.TUI.ImageTaskSupervisor even when SSH is disabled" do
      pid = Process.whereis(ImageTaskSupervisor)
      assert is_pid(pid)
      assert Process.alive?(pid)

      children = Supervisor.which_children(SSHSupervisor)

      assert Enum.any?(children, fn
               {ImageTaskSupervisor, ^pid, :supervisor, [Task.Supervisor]} -> true
               _ -> false
             end)
    end

    test "daemon_opts/1 forwards image config, daemon_starter, and auto_host_key without system_dir" do
      opts = SSHSupervisor.daemon_opts([])

      assert Keyword.fetch!(opts, :mod) == Freechat.TUI.ChatApp
      assert Keyword.fetch!(opts, :app_opts) == []
      assert Keyword.fetch!(opts, :port) == 2222
      assert Keyword.fetch!(opts, :image_protocol) == :auto
      assert Keyword.fetch!(opts, :image_font_size) == {10, 20}
      assert Keyword.fetch!(opts, :daemon_starter) == (&SSHSupervisor.start_ssh_daemon/2)
      assert Keyword.fetch!(opts, :auto_host_key) == true
      refute Keyword.has_key?(opts, :system_dir)
      assert Keyword.fetch!(opts, :auth_methods) == ~c"publickey,password"
      assert Keyword.fetch!(opts, :tcpip_tunnel_in) == false
      assert Keyword.fetch!(opts, :tcpip_tunnel_out) == false
    end

    test "daemon_opts/1 sets system_dir without auto_host_key and respects custom overrides" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "freechat_sup_test_#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      custom_starter = fn _port, _opts -> {:ok, :fake_ref} end

      opts =
        SSHSupervisor.daemon_opts(
          port: 2200,
          system_dir: tmp_dir,
          image_protocol: :kitty,
          image_font_size: {12, 24},
          mod: __MODULE__,
          app_opts: [custom: true],
          daemon_starter: custom_starter
        )

      assert Keyword.fetch!(opts, :port) == 2200
      assert Keyword.fetch!(opts, :system_dir) == String.to_charlist(tmp_dir)
      refute Keyword.has_key?(opts, :auto_host_key)
      assert Keyword.fetch!(opts, :image_protocol) == :kitty
      assert Keyword.fetch!(opts, :image_font_size) == {12, 24}
      assert Keyword.fetch!(opts, :mod) == __MODULE__
      assert Keyword.fetch!(opts, :app_opts) == [custom: true]
      assert Keyword.fetch!(opts, :daemon_starter) == custom_starter

      charlist_opts = SSHSupervisor.daemon_opts(system_dir: String.to_charlist(tmp_dir))
      assert Keyword.fetch!(charlist_opts, :system_dir) == String.to_charlist(tmp_dir)
      refute Keyword.has_key?(charlist_opts, :auto_host_key)
    end

    test "rewrite_channel_opts/1 swaps ExRatatui.SSH to Freechat.SSH.Channel on ssh_cli and subsystems" do
      cli_args = [mod: Freechat.TUI.ChatApp, image_protocol: :auto]
      sub_args = [mod: Freechat.TUI.ChatApp, subsystem: true]

      input = [
        ssh_cli: {ExRatatui.SSH, cli_args},
        subsystems: [
          {~c"Elixir.Freechat.TUI.ChatApp", {ExRatatui.SSH, sub_args}},
          {~c"sftp", {:ssh_sftpd, []}}
        ],
        exec: :disabled
      ]

      rewritten = SSHSupervisor.rewrite_channel_opts(input)

      assert Keyword.fetch!(rewritten, :ssh_cli) == {Channel, cli_args}

      assert Keyword.fetch!(rewritten, :subsystems) == [
               {~c"Elixir.Freechat.TUI.ChatApp", {Channel, sub_args}},
               {~c"sftp", {:ssh_sftpd, []}}
             ]

      assert Keyword.fetch!(rewritten, :exec) == :disabled
      assert SSHSupervisor.rewrite_channel_opts(exec: :disabled) == [exec: :disabled]
    end
  end

  describe "resolve_image_protocol/2" do
    test "explicit non-:auto daemon configuration always takes precedence" do
      for proto <- [:halfblocks, :kitty, :sixel, :iterm2] do
        assert Channel.resolve_image_protocol(proto, ~c"xterm-kitty") == proto
        assert Channel.resolve_image_protocol(proto, ~c"xterm-256color") == proto
        assert Channel.resolve_image_protocol(proto, nil) == proto
      end
    end

    test "auto-detects kitty, sixel, and iterm2 from PTY $TERM charlists and binaries" do
      for term <- [
            ~c"xterm-kitty",
            "kitty",
            "kitty-direct",
            ~c"xterm-ghostty",
            "ghostty",
            "ghostty-256color",
            "wezterm",
            ~c"  WezTerm-256color  "
          ] do
        assert Channel.resolve_image_protocol(:auto, term) == :kitty
      end

      for term <- [
            ~c"foot",
            "foot-extra",
            "foot-direct",
            ~c"mlterm",
            "mlterm-256color",
            "yaft",
            "yaft-256color",
            "xterm-sixel",
            "vt340-sixel"
          ] do
        assert Channel.resolve_image_protocol(:auto, term) == :sixel
      end

      for term <- [~c"iterm", "iterm2", "iTerm.app", "iterm2-direct"] do
        assert Channel.resolve_image_protocol(:auto, term) == :iterm2
      end
    end

    test "falls back to concrete :halfblocks for unknown, empty, nil, or malformed $TERM" do
      for term <- [
            ~c"xterm-256color",
            "tmux-256color",
            "screen-256color",
            "alacritty",
            "football",
            "",
            nil,
            <<0xFF, 0xFE>>,
            [255, 254],
            [0xD800],
            [-1],
            :not_a_term
          ] do
        assert Channel.resolve_image_protocol(:auto, term) == :halfblocks
        assert Channel.resolve_image_protocol(nil, term) == :halfblocks
      end
    end
  end

  describe "compute_font_size/5" do
    test "computes cell size when all four raw dimensions are strictly positive" do
      assert Channel.compute_font_size(120, 40, 1200, 800) == {10, 20}
      assert Channel.compute_font_size(120, 40, 1440, 960) == {12, 24}
      assert Channel.compute_font_size(100, 30, 2400, 1440) == {24, 48}
    end

    test "clamps extreme pixel dimensions to {64, 128}" do
      assert Channel.compute_font_size(10, 10, 10_000, 10_000) == {64, 128}
    end

    test "falls back when any dimension is zero, divides below 1, or is invalid" do
      # Guards OTP 28 ptty_alloc pixel_widh bug where pw=0 and ph=800
      assert Channel.compute_font_size(120, 40, 0, 800) == {10, 20}
      assert Channel.compute_font_size(120, 40, 1200, 0) == {10, 20}
      assert Channel.compute_font_size(0, 0, 1200, 800) == {10, 20}
      assert Channel.compute_font_size(120, 40, 50, 800) == {10, 20}
      assert Channel.compute_font_size(120, 40, 1200, 20) == {10, 20}
      assert Channel.compute_font_size(120, 40, 0, 800, {9, 18}) == {9, 18}
      assert Channel.compute_font_size(120, 40, 0, 800, {100, 200}) == {64, 128}
      assert Channel.compute_font_size(120, 40, 0, 800, nil) == {10, 20}
    end
  end

  describe "sanitize_osc_title/1 and format_osc_title/1" do
    test "preserves safe UTF-8 text including middle dot, emojis, and CJK" do
      title = "(2) #general · Freechat 🚀 日本語"
      assert Channel.sanitize_osc_title(title) == title
      assert Channel.format_osc_title(title) == <<27, ?], ?0, ?;, title::binary, 7>>
    end

    test "strips C0, BEL, ESC, DEL, UTF-8 C1 controls, and raw invalid UTF-8 bytes" do
      raw =
        "hello\a\e]2;pwn\x00\x09\r\n\x7F" <>
          "\u009B31m\u009C" <>
          <<0x9C, 0xFF, 0xFE>> <>
          "·👍world"

      clean = Channel.sanitize_osc_title(raw)
      assert clean == "hello]2;pwn31m·👍world"
      refute String.contains?(clean, "\a")
      refute String.contains?(clean, "\e")
      assert String.valid?(clean)
      assert Channel.format_osc_title(raw) == <<27, ?], ?0, ?;, clean::binary, 7>>
    end

    test "truncates cleanly to 128 graphemes and 512 UTF-8 bytes without splitting emoji clusters" do
      four_byte_emoji = "🚀"
      clean_emoji = Channel.sanitize_osc_title(String.duplicate(four_byte_emoji, 140))
      assert String.valid?(clean_emoji)
      assert String.length(clean_emoji) == 128
      assert byte_size(clean_emoji) == 512
      assert clean_emoji == String.duplicate(four_byte_emoji, 128)

      cluster = "👨‍👩‍👧‍👦"
      clean_zwj = Channel.sanitize_osc_title(String.duplicate(cluster, 140))
      assert String.valid?(clean_zwj)
      assert byte_size(clean_zwj) <= 512
      assert clean_zwj == String.duplicate(cluster, 20)

      combining_abuse = "a" <> String.duplicate("\u0301", 5_000)
      clean_combining = Channel.sanitize_osc_title(combining_abuse)
      assert String.valid?(clean_combining)
      assert byte_size(clean_combining) <= 512
      assert String.length(clean_combining) == 1
      assert String.starts_with?(clean_combining, "a")

      prefixed_combining = "hi" <> combining_abuse
      clean_prefixed = Channel.sanitize_osc_title(prefixed_combining)
      assert String.valid?(clean_prefixed)
      assert byte_size(clean_prefixed) <= 512
      assert clean_prefixed == "hi"

      assert Channel.sanitize_osc_title(nil) == ""
      assert Channel.format_osc_title(nil) == "\e]0;\a"
    end
  end

  describe "make_writer_fn/3 and make_set_image_protocol_fn/2" do
    test "writer_fn returns :ok on success, :closed, logged errors, and exits" do
      ok_writer = Channel.make_writer_fn(fn :c, 1, "hi" -> :ok end, :c, 1)
      assert ok_writer.("hi") == :ok

      closed_writer = Channel.make_writer_fn(fn :c, 1, _ -> {:error, :closed} end, :c, 1)
      assert capture_log(fn -> assert closed_writer.("hi") == :ok end) == ""

      err_writer = Channel.make_writer_fn(fn :c, 1, _ -> {:error, :timeout} end, :c, 1)

      log =
        capture_log(fn ->
          assert err_writer.("hi") == :ok
        end)

      assert log =~ "writer failed"

      exit_writer = Channel.make_writer_fn(fn :c, 1, _ -> exit(:noproc) end, :c, 1)
      assert exit_writer.("hi") == :ok
    end

    test "set_image_protocol_fn maps :auto back to initial_protocol preserving font_size and ignores :off" do
      png_bytes = File.read!(@logo_path)
      {:ok, img} = Image.new(png_bytes, protocol: :auto, resize: :fit)
      rect = %Rect{x: 0, y: 0, width: 20, height: 10}

      session = Session.new(40, 16)
      on_exit(fn -> Session.close(session) end)

      :ok = Session.set_image_protocol(session, :kitty)
      :ok = Session.set_image_font_size(session, {12, 24})

      setter = Channel.make_set_image_protocol_fn(session, :kitty)

      assert setter.(:halfblocks) == :ok
      :ok = Session.draw(session, [{img, rect}])
      hb_out = Session.take_output(session)
      assert hb_out =~ "▀" or hb_out =~ "▄"
      refute hb_out =~ "\e_G"

      assert setter.(:off) == :ok
      assert setter.(:bogus) == :ok

      # :auto restores :kitty while keeping {12, 24} cell pixel dimensions intact!
      assert setter.(:auto) == :ok
      :ok = Session.draw(session, [{img, rect}])
      kitty_out = Session.take_output(session)
      assert kitty_out =~ "\e_G"
      # At {12, 24} in 20x10 rect (240x240px target), 871x1121 logo fits to ~186x240 -> v=240
      assert kitty_out =~ "v=240"
    end
  end

  describe "Channel state machine lifecycle" do
    test "shell flow captures PTY $TERM/font_size, enters alt-screen before start, and injects callbacks" do
      {:ok, state} = Channel.init(fake_channel_opts())
      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 7, :fake_conn}, state)

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :fake_conn, {:pty, 7, true, {~c"xterm-kitty", 120, 40, 1440, 960, []}}},
          state
        )

      assert_receive {:replied, :fake_conn, true, :success, 7}
      assert state.initial_image_protocol == :kitty
      assert state.initial_font_size == {12, 24}
      assert Session.size(state.session) == {120, 40}

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :fake_conn, {:shell, 7, true}}, state)

      # Alt-screen enter MUST arrive BEFORE starter.(opts) runs
      assert_receive {:sent, :fake_conn, 7, "\e[?1049h\e[?25l"}
      assert_receive {:started, opts}
      assert_receive {:replied, :fake_conn, true, :success, 7}

      assert state.rendering == true
      assert Keyword.fetch!(opts, :ssh_user) == "alice"
      assert Keyword.fetch!(opts, :initial_image_protocol) == :kitty
      assert Keyword.fetch!(opts, :initial_font_size) == {12, 24}
      assert {:session, session, _writer} = Keyword.fetch!(opts, :transport)
      assert session == state.session

      # Duplicate shell request rejected cleanly
      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :fake_conn, {:shell, 7, true}}, state)
      assert_receive {:replied, :fake_conn, true, :failure, 7}

      # Injected bell_fn and osc_title_fn write FIFO through sender
      assert opts[:bell_fn].() == :ok
      assert_receive {:sent, :fake_conn, 7, <<7>>}

      assert opts[:osc_title_fn].("(3) #general · Freechat\e\a") == :ok
      assert_receive {:sent, :fake_conn, 7, "\e]0;(3) #general · Freechat\a"}

      # Clean EXIT flushes leave-screen ONCE and terminate/2 does NOT double-emit
      {:stop, 7, stopped_state} = Channel.handle_msg({:EXIT, self(), :normal}, state)
      assert stopped_state.rendering == false
      assert stopped_state.server_pid == nil
      assert_receive {:sent, :fake_conn, 7, "\e[?1049l\e[?25h\e[0m"}

      assert Channel.terminate(:normal, stopped_state) == :ok
      refute_receive {:sent, :fake_conn, 7, _}
    end

    test "keyboard_enhancement and mouse_capture enter and leave in reverse order" do
      {:ok, state} =
        Channel.init(
          fake_channel_opts(app_opts: [keyboard_enhancement: true, mouse_capture: true])
        )

      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 1, :conn}, state)

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 1, true, {~c"xterm-256color", 80, 24, 0, 0, []}}},
          state
        )

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 1, true}}, state)

      assert_receive {:sent, :conn, 1,
                      "\e[?1049h\e[?25l\e[>15u\e[?1000h\e[?1002h\e[?1003h\e[?1006h"}

      {:stop, 1, state} = Channel.handle_msg({:EXIT, self(), :normal}, state)

      assert_receive {:sent, :conn, 1,
                      "\e[?1006l\e[?1003l\e[?1002l\e[?1000l\e[<u\e[?1049l\e[?25h\e[0m"}

      assert Channel.terminate(:normal, state) == :ok
    end

    test "rejects shell without PTY and rolls back alt-screen on starter error" do
      {:ok, state} = Channel.init(fake_channel_opts())
      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 2, :conn}, state)
      {:stop, 2, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 2, true}}, state)
      assert_receive {:replied, :conn, true, :failure, 2}
      assert Channel.terminate(:normal, state) == :ok

      {:ok, fail_state} =
        Channel.init(fake_channel_opts(starter: fn _opts -> {:error, :boom} end))

      {:ok, fail_state} = Channel.handle_msg({:ssh_channel_up, 3, :conn}, fail_state)

      {:ok, fail_state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 3, true, {~c"xterm-256color", 80, 24, 0, 0, []}}},
          fail_state
        )

      {:stop, 3, fail_state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 3, true}}, fail_state)

      assert_receive {:sent, :conn, 3, "\e[?1049h\e[?25l"}
      assert_receive {:sent, :conn, 3, "\e[?1049l\e[?25h\e[0m"}
      assert_receive {:replied, :conn, true, :failure, 3}
      assert fail_state.rendering == false
      assert Channel.terminate(:normal, fail_state) == :ok
      refute_receive {:sent, :conn, 3, _}
    end

    test "subsystem mode creates 80x24 session, emits CPR query, and handles late PTY resize" do
      {:ok, state} = Channel.init(fake_channel_opts(subsystem: true))
      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 9, :conn}, state)

      assert state.rendering == true
      assert Session.size(state.session) == {80, 24}
      assert_receive {:sent, :conn, 9, "\e[?1049h\e[?25l"}
      assert_receive {:started, opts}
      assert Keyword.fetch!(opts, :initial_image_protocol) == :halfblocks
      assert_receive {:sent, :conn, 9, "\e[s\e[9999;9999H\e[6n\e[u"}

      # Late PTY resizes in-place and updates font size when all 4 raw dims > 0
      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 9, true, {~c"xterm-kitty", 100, 30, 1200, 720, []}}},
          state
        )

      assert Session.size(state.session) == {100, 30}
      assert state.initial_font_size == {12, 24}
      assert_receive {:ex_ratatui_resize, 100, 30}
      assert_receive {:replied, :conn, true, :success, 9}

      {:stop, 9, state} = Channel.handle_msg({:EXIT, self(), :normal}, state)
      assert Channel.terminate(:normal, state) == :ok
    end

    test "bare Esc arms 50ms timeout, emits synthetic Esc, and cancels when follow-up byte arrives" do
      {:ok, state} = Channel.init(fake_channel_opts())
      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 4, :conn}, state)

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 4, true, {~c"xterm-256color", 80, 24, 0, 0, []}}},
          state
        )

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 4, true}}, state)

      # Bare Esc arms timer
      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 4, 0, <<0x1B>>}}, state)
      assert is_reference(state.esc_timer)
      assert_receive :esc_timeout, 250

      {:ok, state} = Channel.handle_msg(:esc_timeout, state)
      assert state.esc_timer == nil
      assert_receive {:ex_ratatui_event, %Event.Key{code: "esc", modifiers: [], kind: "press"}}

      # Split CSI sequence cancels timer instead of firing synthetic Esc
      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 4, 0, <<0x1B>>}}, state)
      assert is_reference(state.esc_timer)
      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 4, 0, "[A"}}, state)
      assert state.esc_timer == nil
      assert_receive {:ex_ratatui_event, %Event.Key{code: "up", modifiers: [], kind: "press"}}
      refute_receive :esc_timeout, 120

      {:stop, 4, state} = Channel.handle_msg({:EXIT, self(), :normal}, state)
      assert Channel.terminate(:normal, state) == :ok
    end

    test "trailing bare Esc batched with prior input arms 50ms timeout and empty frames keep it armed" do
      {:ok, state} = Channel.init(fake_channel_opts())
      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 14, :conn}, state)

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 14, true, {~c"xterm-256color", 80, 24, 0, 0, []}}},
          state
        )

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 14, true}}, state)

      # <<"a", 0x1B>> dispatches "a" immediately AND arms esc_timer; timeout emits "esc" and resets parser
      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 14, 0, <<"a", 0x1B>>}}, state)

      assert_receive {:ex_ratatui_event, %Event.Key{code: "a", modifiers: [], kind: "press"}}
      assert is_reference(state.esc_timer)
      assert_receive :esc_timeout, 250

      {:ok, state} = Channel.handle_msg(:esc_timeout, state)
      assert state.esc_timer == nil
      assert_receive {:ex_ratatui_event, %Event.Key{code: "esc", modifiers: [], kind: "press"}}

      # Parser was reset on timeout, so "b" arrives as plain "b", not Alt+b
      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 14, 0, "b"}}, state)
      assert_receive {:ex_ratatui_event, %Event.Key{code: "b", modifiers: [], kind: "press"}}

      # <<"\e[A", 0x1B>> dispatches "up" immediately AND arms esc_timer
      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 14, 0, <<"\e[A", 0x1B>>}}, state)

      assert_receive {:ex_ratatui_event, %Event.Key{code: "up", modifiers: [], kind: "press"}}
      assert is_reference(state.esc_timer)
      assert_receive :esc_timeout, 250

      {:ok, state} = Channel.handle_msg(:esc_timeout, state)
      assert state.esc_timer == nil
      assert_receive {:ex_ratatui_event, %Event.Key{code: "esc", modifiers: [], kind: "press"}}

      # <<"a", 0x1B>> followed by "[A" cancels esc_timer and produces "up" without synthetic "esc"
      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 14, 0, <<"a", 0x1B>>}}, state)

      assert_receive {:ex_ratatui_event, %Event.Key{code: "a", modifiers: [], kind: "press"}}
      assert is_reference(state.esc_timer)

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 14, 0, "[A"}}, state)
      assert state.esc_timer == nil
      assert_receive {:ex_ratatui_event, %Event.Key{code: "up", modifiers: [], kind: "press"}}
      refute_receive :esc_timeout, 120

      # Empty data frame does NOT cancel a pending esc_timer
      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 14, 0, <<0x1B>>}}, state)
      esc_ref = state.esc_timer
      assert is_reference(esc_ref)

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 14, 0, <<>>}}, state)
      assert state.esc_timer == esc_ref
      assert_receive :esc_timeout, 250

      {:ok, state} = Channel.handle_msg(:esc_timeout, state)
      assert state.esc_timer == nil
      assert_receive {:ex_ratatui_event, %Event.Key{code: "esc", modifiers: [], kind: "press"}}

      {:stop, 14, state} = Channel.handle_msg({:EXIT, self(), :normal}, state)
      assert Channel.terminate(:normal, state) == :ok
    end

    test "window_change resizes session, updates pixel font size, and handles misc SSH messages" do
      {:ok, state} = Channel.init(fake_channel_opts(image_protocol: :kitty))
      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 5, :conn}, state)

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 5, true, {~c"xterm-kitty", 80, 24, 0, 0, []}}},
          state
        )

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 5, true}}, state)
      assert state.initial_font_size == {10, 20}

      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:window_change, 5, 120, 40, 1440, 960}}, state)

      assert Session.size(state.session) == {120, 40}
      assert state.initial_font_size == {12, 24}
      assert_receive {:ex_ratatui_resize, 120, 40}

      # Zero pixel dims preserve previous {12, 24} font size
      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:window_change, 5, 100, 30, 0, 0}}, state)

      assert Session.size(state.session) == {100, 30}
      assert state.initial_font_size == {12, 24}
      assert_receive {:ex_ratatui_resize, 100, 30}

      # :env replies failure, :signal and unknown messages succeed, :eof/:exit_* stop
      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:env, 5, true, ~c"LANG", ~c"C"}}, state)

      assert_receive {:replied, :conn, true, :failure, 5}

      assert {:ok, state} ==
               Channel.handle_ssh_msg({:ssh_cm, :conn, {:signal, 5, ~c"HUP"}}, state)

      assert {:ok, state} == Channel.handle_ssh_msg(:unexpected, state)
      assert {:stop, 5, ^state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:eof, 5}}, state)

      assert {:stop, 5, ^state} =
               Channel.handle_ssh_msg({:ssh_cm, :conn, {:exit_status, 5, 0}}, state)

      assert {:stop, 5, ^state} =
               Channel.handle_ssh_msg(
                 {:ssh_cm, :conn, {:exit_signal, 5, ~c"TERM", false, ~c""}},
                 state
               )

      {:stop, 5, state} = Channel.handle_msg({:EXIT, self(), :normal}, state)
      assert Channel.terminate(:normal, state) == :ok
    end

    test "terminate/2 sends leave-screen, reaps stubborn server, and closes session" do
      stubborn =
        spawn(fn ->
          Process.flag(:trap_exit, true)

          receive do
            :never -> :ok
          end
        end)

      ref = Process.monitor(stubborn)

      {:ok, state} =
        Channel.init(
          fake_channel_opts(
            stop_grace_ms: 30,
            starter: fn _opts -> {:ok, stubborn} end
          )
        )

      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 6, :conn}, state)

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 6, true, {~c"xterm-256color", 80, 24, 0, 0, []}}},
          state
        )

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 6, true}}, state)
      assert_receive {:sent, :conn, 6, "\e[?1049h\e[?25l"}

      assert Channel.terminate(:normal, state) == :ok
      assert_receive {:sent, :conn, 6, "\e[?1049l\e[?25h\e[0m"}
      assert_receive {:DOWN, ^ref, :process, ^stubborn, :killed}, 500
      assert_eventually_closed(state.session)
      assert Session.close(state.session) == :ok
    end

    test "clamps oversized PTY, window_change, and stdin CPR dimensions to 512x256 without wrap or crash" do
      assert Channel.normalize_pty_size(1_000_000_000, 1_000_000_000) == {512, 256}
      assert Channel.normalize_pty_size(65_536, 24) == {512, 24}
      assert Channel.normalize_pty_size(0, -10) == {80, 24}

      # Oversized initial PTY (would wrap u16 to 0 or allocate 128 GB unclamped)
      {:ok, state} = Channel.init(fake_channel_opts())
      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 11, :conn}, state)

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 11, true, {~c"xterm-kitty", 65_536, 24, 0, 0, []}}},
          state
        )

      assert Session.size(state.session) == {512, 24}

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 11, true}}, state)
      assert_receive {:started, _opts}

      # Oversized late PTY clamped safely
      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn,
           {:pty, 11, true, {~c"xterm-kitty", 1_000_000_000, 1_000_000_000, 0, 0, []}}},
          state
        )

      assert Session.size(state.session) == {512, 256}
      assert_receive {:ex_ratatui_resize, 512, 256}

      # Shrink back, then test oversized window_change
      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:window_change, 11, 80, 24, 0, 0}}, state)

      assert Session.size(state.session) == {80, 24}
      assert_receive {:ex_ratatui_resize, 80, 24}

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:window_change, 11, 1_000_000_000, 1_000_000_000, 0, 0}},
          state
        )

      assert Session.size(state.session) == {512, 256}
      assert_receive {:ex_ratatui_resize, 512, 256}

      # Shrink back, then send adversarial 14-byte CPR stdin payload "\e[51712;51712R"
      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:window_change, 11, 80, 24, 0, 0}}, state)

      assert_receive {:ex_ratatui_resize, 80, 24}

      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 11, 0, "\e[51712;51712R"}}, state)

      assert Session.size(state.session) == {512, 256}
      assert_receive {:ex_ratatui_resize, 512, 256}

      # Normal CPR resize still works and zero-dim CPR is ignored safely
      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 11, 0, "\e[30;100R"}}, state)

      assert Session.size(state.session) == {100, 30}
      assert_receive {:ex_ratatui_resize, 100, 30}

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:data, 11, 0, "\e[0;0R"}}, state)
      assert Session.size(state.session) == {100, 30}
      refute_receive {:ex_ratatui_resize, _, _}
      refute_receive {:ex_ratatui_event, %Event.Resize{}}

      {:stop, 11, state} = Channel.handle_msg({:EXIT, self(), :normal}, state)
      assert Channel.terminate(:normal, state) == :ok
    end

    test "terminate/2 defers session close until alive server exits, and closes synchronously when dead or nil" do
      test_pid = self()

      graceful_server =
        spawn(fn ->
          Process.flag(:trap_exit, true)

          receive do
            {:session, session} ->
              receive do
                {:EXIT, _from, :shutdown} ->
                  draw_result = Session.draw(session, [])
                  send(test_pid, {:shutdown_draw, draw_result})
              end
          end
        end)

      ref = Process.monitor(graceful_server)

      {:ok, state} =
        Channel.init(
          fake_channel_opts(
            stop_grace_ms: 500,
            starter: fn opts ->
              {:session, session, _writer} = Keyword.fetch!(opts, :transport)
              send(graceful_server, {:session, session})
              {:ok, graceful_server}
            end
          )
        )

      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 12, :conn}, state)

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 12, true, {~c"xterm-256color", 80, 24, 0, 0, []}}},
          state
        )

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 12, true}}, state)

      assert Channel.terminate(:normal, state) == :ok
      assert_receive {:shutdown_draw, :ok}, 500
      assert_receive {:DOWN, ^ref, :process, ^graceful_server, :normal}, 500
      assert_eventually_closed(state.session)

      # When server_pid is nil, terminate/2 closes session synchronously
      nil_session = Session.new(80, 24)
      nil_state = %{state | server_pid: nil, rendering: false, session: nil_session}
      assert Channel.terminate(:normal, nil_state) == :ok
      assert {:error, "session is closed"} = Session.draw(nil_session, [])

      # When server_pid is already dead, terminate/2 closes session synchronously
      dead_session = Session.new(80, 24)
      dead_state = %{state | server_pid: graceful_server, rendering: false, session: dead_session}
      assert Channel.terminate(:normal, dead_state) == :ok
      assert {:error, "session is closed"} = Session.draw(dead_session, [])
    end

    test "propagates font_size on pre/post-shell window_change & late pty, and cleanly rejects :exec (T5-S4)" do
      # 1. Pre-shell :window_change updates Session size and initial_font_size before start_server
      {:ok, state} = Channel.init(fake_channel_opts())
      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 20, :conn}, state)

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 20, true, {~c"xterm-kitty", 80, 24, 0, 0, []}}},
          state
        )

      assert_receive {:replied, :conn, true, :success, 20}

      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:window_change, 20, 120, 40, 1440, 960}}, state)

      assert Session.size(state.session) == {120, 40}
      assert state.initial_font_size == {12, 24}

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 20, true}}, state)
      assert_receive {:sent, :conn, 20, "\e[?1049h\e[?25l"}
      assert_receive {:started, opts}
      assert_receive {:replied, :conn, true, :success, 20}
      assert Keyword.get(opts, :initial_font_size) == {12, 24}

      # 2. Post-shell :window_change emits {:ssh_font_size, {16, 32}} strictly BEFORE {:ex_ratatui_resize, ...}
      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:window_change, 20, 100, 30, 1600, 960}}, state)

      assert {:ssh_font_size, {16, 32}} == receive_next_msg()
      assert {:ex_ratatui_resize, 100, 30} == receive_next_msg()

      # Unchanged font size or pw == 0 emits resize only (NO redundant :ssh_font_size)
      {:ok, state} =
        Channel.handle_ssh_msg({:ssh_cm, :conn, {:window_change, 20, 90, 28, 0, 0}}, state)

      assert {:ex_ratatui_resize, 90, 28} == receive_next_msg()
      refute_received {:ssh_font_size, _}

      # Late :pty with changed cell pixels also emits {:ssh_font_size, ...} BEFORE {:ex_ratatui_resize, ...}
      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 20, true, {~c"xterm-kitty", 80, 24, 640, 384, []}}},
          state
        )

      assert {:ssh_font_size, {8, 16}} == receive_next_msg()
      assert {:ex_ratatui_resize, 80, 24} == receive_next_msg()
      assert_receive {:replied, :conn, true, :success, 20}

      # 3. :exec while shell is running replies :failure and keeps channel alive
      assert {:ok, state} =
               Channel.handle_ssh_msg({:ssh_cm, :conn, {:exec, 20, true, ~c"id"}}, state)

      assert_receive {:replied, :conn, true, :failure, 20}

      {:stop, 20, state} = Channel.handle_msg({:EXIT, self(), :normal}, state)
      assert Channel.terminate(:normal, state) == :ok

      # 4. :exec before shell replies :failure and stops channel cleanly
      {:ok, exec_state} = Channel.init(fake_channel_opts())
      {:ok, exec_state} = Channel.handle_msg({:ssh_channel_up, 21, :conn}, exec_state)

      assert {:stop, 21, _} =
               Channel.handle_ssh_msg({:ssh_cm, :conn, {:exec, 21, true, ~c"whoami"}}, exec_state)

      assert_receive {:replied, :conn, true, :failure, 21}
    end

    test "terminate/2 awaits fast graceful server exit synchronously and closes session immediately (T5-S10)" do
      fast_server =
        spawn(fn ->
          Process.flag(:trap_exit, true)

          receive do
            {:EXIT, _from, :shutdown} -> :ok
          end
        end)

      {:ok, state} =
        Channel.init(
          fake_channel_opts(
            stop_grace_ms: 500,
            starter: fn _opts -> {:ok, fast_server} end
          )
        )

      {:ok, state} = Channel.handle_msg({:ssh_channel_up, 22, :conn}, state)

      {:ok, state} =
        Channel.handle_ssh_msg(
          {:ssh_cm, :conn, {:pty, 22, true, {~c"xterm-256color", 80, 24, 0, 0, []}}},
          state
        )

      {:ok, state} = Channel.handle_ssh_msg({:ssh_cm, :conn, {:shell, 22, true}}, state)

      assert Channel.terminate(:normal, state) == :ok
      # Immediately closed synchronously on return — zero polling needed
      refute Process.alive?(fast_server)
      assert {:error, "session is closed"} = Session.draw(state.session, [])
    end
  end

  defp receive_next_msg do
    receive do
      msg -> msg
    after
      200 -> flunk("expected message in mailbox")
    end
  end

  defp assert_eventually_closed(session, attempts \\ 50)

  defp assert_eventually_closed(session, attempts) when attempts > 0 do
    case Session.draw(session, []) do
      {:error, "session is closed"} ->
        :ok

      :ok ->
        Process.sleep(10)
        assert_eventually_closed(session, attempts - 1)
    end
  end

  defp assert_eventually_closed(_session, 0) do
    flunk("expected ExRatatui.Session to be closed by reaper")
  end
end
