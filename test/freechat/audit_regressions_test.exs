defmodule Freechat.AuditRegressionsTest do
  use FreechatWeb.ConnCase, async: false

  import Freechat.DataCase, only: [errors_on: 1]
  import Phoenix.LiveViewTest

  alias ExRatatui.Event.Key
  alias ExRatatui.Widgets.Image, as: ImageWidget
  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.Chat.Message
  alias Freechat.RateLimiter
  alias Freechat.TUI.{ChatApp, ImageCache, TextWrap, Timeline}

  @png_3x2_b64 "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP8zwAFTDAGAwATKQED8NgHhAAAAABJRU5ErkJggg=="
  @password "super_secret_password_123"

  defp valid_png, do: Base.decode64!(@png_3x2_b64, ignore: :whitespace)

  defp register_user!(username, display_name \\ nil) do
    {:ok, user} =
      Accounts.register_user(%{
        "username" => username,
        "display_name" => display_name || username,
        "password" => @password
      })

    user
  end

  describe "RateLimiter rollback & global-first ordering" do
    test "rolled-back high-cardinality bucket is deleted instead of leaking a 0-count row" do
      RateLimiter.reset!()

      assert :ok =
               RateLimiter.check_rate(:ssh_pubkey_global, :global, limit: 1, window_ms: 60_000)

      assert {:error, :rate_limited} =
               RateLimiter.check_rates([
                 {:ssh_pubkey, "random_probe_user", [limit: 5, window_ms: 60_000]},
                 {:ssh_pubkey_global, :global, [limit: 1, window_ms: 60_000]}
               ])

      rows = :ets.tab2list(:freechat_rate_limiter)

      refute Enum.any?(rows, fn {{action, subject, _win}, _count, _exp} ->
               action == :ssh_pubkey and subject == "random_probe_user"
             end)
    end
  end

  describe "Message byte cap (combining-mark DoS)" do
    test "rejects bodies exceeding 16 KiB even when grapheme length is 1" do
      zalgo = "a" <> String.duplicate("\u0301", 9_000)
      assert String.length(zalgo) == 1
      assert byte_size(zalgo) > 16_384

      changeset =
        Message.changeset(%Message{}, %{
          body: zalgo,
          room_id: Ecto.UUID.generate(),
          user_id: Ecto.UUID.generate(),
          origin: :web
        })

      refute changeset.valid?
      assert %{body: errors} = errors_on(changeset)
      assert Enum.any?(errors, &(&1 =~ "at most 16384 byte"))
    end

    test "TextWrap.sanitize_paste enforces byte cap and strips bidi/line separators" do
      zalgo = "a" <> String.duplicate("\u0301", 10_000)
      sanitized = TextWrap.sanitize_paste(zalgo, 4_000, 128)
      assert byte_size(sanitized) <= 128

      dirty = "hi\u202Eevil\u2028line\u2029sep"

      assert TextWrap.sanitize_single_line(dirty) == "hievil linesep" or
               TextWrap.sanitize_single_line(dirty) == "hievillinesep"
    end
  end

  describe "Image upload rate limiting charges per attachment" do
    test "charging length(attachments) blocks 4-image bursts beyond image_upload limit" do
      RateLimiter.reset!()
      prev = Application.get_env(:freechat, :rate_limits, [])
      Application.put_env(:freechat, :rate_limits, Keyword.put(prev, :image_upload, {5, 60_000}))
      on_exit(fn -> Application.put_env(:freechat, :rate_limits, prev) end)

      [general | _] = Chat.ensure_default_rooms!()
      user = register_user!("quota_user")
      scope = Scope.for_user(user)
      att = %{filename: "a.png", data: valid_png()}

      assert {:ok, _msg} =
               Chat.send_message(scope, general.id, "batch1", :web,
                 attachments: [att, att, att, att]
               )

      assert {:error, :rate_limited} =
               Chat.send_message(scope, general.id, "batch2", :web, attachments: [att, att])
    end
  end

  describe "Accounts profile broadcast sanitization" do
    test "global users:profiles broadcast never exposes hashed_password" do
      user = register_user!("pub_profile_user")
      scope = Scope.for_user(user)
      Phoenix.PubSub.subscribe(Freechat.PubSub, Accounts.profiles_topic())

      assert {:ok, _updated} = Accounts.update_user_profile(scope, %{"status" => "online"})
      assert_receive {:user_profile_updated, broadcast_user}
      assert broadcast_user.id == user.id
      assert is_nil(broadcast_user.hashed_password)
      assert broadcast_user.status == "online"
    end
  end

  describe "ImageCache byte budget eviction" do
    test "evicts LRU decoded images when total RGBA bytes exceed max_bytes" do
      {:ok, img1} = ExRatatui.Image.new(valid_png(), protocol: :auto, resize: :fit)
      {:ok, img2} = ExRatatui.Image.new(valid_png(), protocol: :auto, resize: :fit)
      assert %ImageWidget{} = img1
      assert %ImageWidget{} = img2

      # 3x2 RGBA = 24 bytes each; cap at 30 bytes so inserting img2 evicts img1
      cache =
        ImageCache.new(max_entries: 8, max_bytes: 30)
        |> ImageCache.put_result("a1", 0, {:ok, img1})
        |> ImageCache.put_result("a2", 0, {:ok, img2})

      assert :miss = ImageCache.lookup(cache, "a1")
      assert {:ok, ^img2} = ImageCache.lookup(cache, "a2")
    end
  end

  describe "TUI safety: Ctrl+D guard, SSH disconnect, /imgproto off, Timeline parsing" do
    test "Ctrl+D in timeline pane does not delete the selected message" do
      [general | _] = Chat.ensure_default_rooms!()
      alice = register_user!("tui_ctrl_d")
      scope = Scope.for_user(alice)
      {:ok, msg} = Chat.send_message(scope, general.id, "keep me", :web)

      {:ok, state} = ChatApp.mount(user: alice)
      state = %{state | focus: :timeline, selected_message_idx: 0}

      {:noreply, next_state} =
        ChatApp.handle_event(%Key{code: "d", kind: "press", modifiers: ["ctrl"]}, state)

      assert Enum.any?(next_state.messages, &(&1.id == msg.id))
      assert {:ok, _} = Chat.get_message(scope, msg.id)
    end

    test "disconnect_ssh_sessions stops matching ChatApp process" do
      Chat.ensure_default_rooms!()
      alice = register_user!("tui_revoke")
      {:ok, state} = ChatApp.mount(user: alice)

      assert {:stop, ^state} = ChatApp.handle_info({:disconnect_ssh_sessions, alice.id}, state)
      assert {:noreply, ^state} = ChatApp.handle_info({:disconnect_ssh_sessions, "other"}, state)
    end

    test "/imgproto off resets ImageCache" do
      Chat.ensure_default_rooms!()
      alice = register_user!("tui_img_off")
      {:ok, img} = ExRatatui.Image.new(valid_png(), protocol: :auto, resize: :fit)
      {:ok, state} = ChatApp.mount(user: alice)

      populated =
        ImageCache.put_result(
          state.image_cache,
          "att-1",
          state.image_cache.generation,
          {:ok, img}
        )

      state = %{state | image_cache: populated}

      assert {:noreply, next_state} =
               ChatApp.handle_info(:noop, state)

      ExRatatui.text_input_set_value(next_state.input, "/imgproto off")

      {:noreply, after_cmd} =
        ChatApp.handle_event(%Key{code: "enter", kind: "press", modifiers: []}, next_state)

      assert ImageCache.size(after_cmd.image_cache) == 0
    end

    test "Timeline renders unmatched backticks/bold literally and ignores emails as mentions" do
      [general | _] = Chat.ensure_default_rooms!()
      alice = register_user!("tl_alice")
      scope = Scope.for_user(alice)

      {:ok, _} =
        Chat.send_message(scope, general.id, "`unclosed **open contact alice@bob", :web)

      {:ok, state} = ChatApp.mount(user: alice)
      rect = %ExRatatui.Layout.Rect{x: 0, y: 0, width: 100, height: 30}
      widget = Timeline.render_widgets(state, rect)
      rendered = inspect(widget)

      assert rendered =~ "`unclosed"
      assert rendered =~ "**open"
      # Email local@domain must not split out "@bob" as a highlighted cyan mention span
      refute rendered =~ ~s|content: "@bob", style: %ExRatatui.Style{fg: :cyan|
    end
  end

  describe "UserSettingsLive & UserRegistrationLive security fixes" do
    test "wrong current_password shows inline error and update_password is rate limited", %{
      conn: conn
    } do
      Chat.ensure_default_rooms!()
      user = register_user!("settings_pw_user")
      conn = log_in_user(conn, user)

      {:ok, lv, _html} = live(conn, ~p"/settings")

      html =
        lv
        |> form("#password_form", %{
          "current_password" => "wrong_password",
          "user" => %{"password" => "brand_new_password_123"}
        })
        |> render_submit()

      assert html =~ "is not valid"

      prev = Application.get_env(:freechat, :rate_limits, [])

      Application.put_env(
        :freechat,
        :rate_limits,
        Keyword.put(prev, :web_password_update, {2, 60_000})
      )

      on_exit(fn -> Application.put_env(:freechat, :rate_limits, prev) end)
      RateLimiter.reset!()

      _ =
        lv
        |> form("#password_form", %{
          "current_password" => "wrong_password",
          "user" => %{"password" => "brand_new_password_123"}
        })
        |> render_submit()

      _ =
        lv
        |> form("#password_form", %{
          "current_password" => "wrong_password",
          "user" => %{"password" => "brand_new_password_123"}
        })
        |> render_submit()

      throttled =
        lv
        |> form("#password_form", %{
          "current_password" => "wrong_password",
          "user" => %{"password" => "brand_new_password_123"}
        })
        |> render_submit()

      assert throttled =~ "Too many password change attempts"
    end

    test "invite-only registration validate does not leak taken usernames", %{conn: conn} do
      Chat.ensure_default_rooms!()
      _existing = register_user!("taken_user")

      prev = Application.get_env(:freechat, :registration, [])
      Application.put_env(:freechat, :registration, enabled: true, invite_code: "SECRET-123")
      on_exit(fn -> Application.put_env(:freechat, :registration, prev) end)

      {:ok, lv, _html} = live(conn, ~p"/register")

      html =
        lv
        |> element("#registration_form")
        |> render_change(%{"user" => %{"username" => "taken_user", "password" => "password123"}})

      refute html =~ "has already been taken"
    end
  end
end
