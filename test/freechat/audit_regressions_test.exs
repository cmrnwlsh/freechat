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

  describe "Image sanitization and animation frame cap integration" do
    test "Chat.send_message strips JPEG/PNG metadata before persisting and rejects over-frame GIFs" do
      [general | _] = Chat.ensure_default_rooms!()
      alice = register_user!("img_sanitize_user")
      scope = Scope.for_user(alice)

      jpeg_orig =
        Base.decode64!(
          """
          /9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIs
          IxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAACAAMBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcI
          CQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcY
          GRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKj
          pKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/ACv/2Q==
          """,
          ignore: :whitespace
        )

      <<0xFF, 0xD8, jpeg_rest::binary>> = jpeg_orig
      extra = "Canon GPS_SECRET_40.7128N\0"
      extra_offset = 8 + 2 + 24 + 4

      tiff =
        <<"MM", 42::16-big, 8::32-big, 2::16-big, 0x010E::16-big, 2::16-big,
          byte_size(extra)::32-big, extra_offset::32-big, 0x0112::16-big, 3::16-big, 1::32-big,
          6::16-big, 0::16-big, 0::32-big, extra::binary>>

      app1_payload = <<"Exif", 0, 0, tiff::binary>>
      app1 = <<0xFF, 0xE1, byte_size(app1_payload) + 2::16-big, app1_payload::binary>>
      com = <<0xFF, 0xFE, 12::16-big, "SECRET_COM">>
      dirty_jpeg = <<0xFF, 0xD8, app1::binary, com::binary, jpeg_rest::binary, "TRAILING">>

      assert {:ok, jpeg_msg} =
               Chat.send_message(scope, general.id, "", :web,
                 attachments: [%{filename: "photo.jpg", data: dirty_jpeg}]
               )

      [jpeg_att] = jpeg_msg.attachments

      assert {:ok, loaded_jpeg_att, stored_jpeg} =
               Chat.get_attachment_with_blob(scope, jpeg_att.id)

      refute stored_jpeg =~ "Canon"
      refute stored_jpeg =~ "GPS_SECRET"
      refute stored_jpeg =~ "SECRET_COM"
      refute stored_jpeg =~ "TRAILING"
      assert loaded_jpeg_att.byte_size == byte_size(stored_jpeg)

      assert loaded_jpeg_att.sha256 ==
               :crypto.hash(:sha256, stored_jpeg) |> Base.encode16(case: :lower)

      assert {:ok, _} = ExRatatui.Image.new(stored_jpeg)

      # PNG with tEXt + eXIf + trailing garbage
      sig = <<137, 80, 78, 71, 13, 10, 26, 10>>

      <<^sig::binary, ihdr_len::32-big, "IHDR", ihdr_body::binary-size(ihdr_len),
        ihdr_crc::32-big, png_rest::binary>> = valid_png()

      png_chunk = fn type, data ->
        crc = :erlang.crc32([type, data])
        <<byte_size(data)::32-big, type::4-binary, data::binary, crc::32-big>>
      end

      ihdr = <<ihdr_len::32-big, "IHDR", ihdr_body::binary, ihdr_crc::32-big>>

      dirty_png =
        IO.iodata_to_binary([
          sig,
          ihdr,
          png_chunk.("eXIf", tiff),
          png_chunk.("tEXt", <<"Comment", 0, "SecretPrompt">>),
          png_rest,
          "TRAILING"
        ])

      assert {:ok, png_msg} =
               Chat.send_message(scope, general.id, "", :web,
                 attachments: [%{filename: "snap.png", data: dirty_png}]
               )

      [png_att] = png_msg.attachments
      assert {:ok, loaded_png_att, stored_png} = Chat.get_attachment_with_blob(scope, png_att.id)
      refute stored_png =~ "Canon"
      refute stored_png =~ "GPS_SECRET"
      refute stored_png =~ "SecretPrompt"
      refute stored_png =~ "TRAILING"
      assert loaded_png_att.byte_size == byte_size(stored_png)

      assert loaded_png_att.sha256 ==
               :crypto.hash(:sha256, stored_png) |> Base.encode16(case: :lower)

      assert {:ok, _} = ExRatatui.Image.new(stored_png)

      # GIF exceeding 300-frame cap
      gif_frames =
        for _ <- 1..301, into: <<>> do
          <<0x2C, 0::16-little, 0::16-little, 4::16-little, 4::16-little, 0, 2, 1, 0, 0>>
        end

      huge_gif = <<"GIF89a", 4::16-little, 4::16-little, 0x00, 0, 0, gif_frames::binary, 0x3B>>

      assert {:error, :too_many_frames} =
               Chat.send_message(scope, general.id, "", :web,
                 attachments: [%{filename: "bomb.gif", data: huge_gif}]
               )
    end
  end
end
