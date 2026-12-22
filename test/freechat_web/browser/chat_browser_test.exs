defmodule FreechatWeb.Browser.ChatBrowserTest do
  use FreechatWeb.BrowserCase, async: false

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias FreechatWeb.Presence

  @password "super_secret_password_123"
  @png_signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  @jump_highlight_classes ["ring-2", "ring-indigo-500/70", "bg-indigo-600/25"]

  defp register_user!(username, display_name) do
    {:ok, user} =
      Accounts.register_user(%{
        "username" => username,
        "display_name" => display_name,
        "password" => @password
      })

    user
  end

  defp login_as(session, username, password \\ @password) do
    session
    |> visit("/login")
    |> fill_in(Query.text_field("user[username]"), with: username)
    |> fill_in(Query.text_field("user[password]"), with: password)
    |> click(Query.button("Sign in"))
    |> assert_has(Query.css("#chat-workspace"))
    |> assert_has(Query.css("[data-phx-main].phx-connected"))
    |> assert_has(Query.css("#messages-scroll-container"))
  end

  defp eval_js(session, script) do
    ref = make_ref()
    parent = self()
    execute_script(session, script, fn value -> send(parent, {ref, value}) end)

    receive do
      {^ref, value} -> value
    after
      10_000 -> flunk("eval_js timed out waiting for script result")
    end
  end

  defp composer_value(session) do
    eval_js(session, "return document.querySelector('#message-form textarea').value;")
  end

  defp set_composer_text(session, text) do
    session
    |> click(Query.css("#message-form textarea"))
    |> execute_script("""
      const el = document.querySelector('#message-form textarea');
      el.focus();
      el.value = '';
      el.dispatchEvent(new Event('input', {bubbles: true}));
    """)
    |> send_keys(text)
  end

  defp active_mention_usernames(session) do
    eval_js(session, """
      return Array.from(document.querySelectorAll('#mention-autocomplete [role="option"]'))
        .map((el) => ({
          username: el.getAttribute('data-mention-username'),
          selected: el.getAttribute('aria-selected') === 'true'
        }));
    """)
  end

  describe "interactive chat workspace" do
    test "logs in, connects LiveView, submits message with Enter, and renders it", %{
      session: session
    } do
      Chat.ensure_default_rooms!()
      _alice = register_user!("alice_browser", "Alice Browser")

      session = login_as(session, "alice_browser")

      session
      |> set_composer_text("Hello from headless Chromium")
      |> send_keys([:enter])
      |> assert_has(Query.css("#messages-scroll-container", text: "Hello from headless Chromium"))

      assert_eventually(fn -> composer_value(session) == "" end)
    end

    test "mention autocomplete exact priority, query reset, Tab/ArrowDown/Enter, and Shift+Enter",
         %{session: session} do
      Chat.ensure_default_rooms!()
      _tester = register_user!("tester_browser", "Tester")
      _alice = register_user!("alice", "Alice")
      alice_ops = register_user!("alice_ops", "Alice Ops")
      _bob = register_user!("bob", "Robert Ops")

      # Keep alice_ops online so we prove exact offline match `alice` still ranks first
      parent = self()

      online_pid =
        spawn(fn ->
          {:ok, _} = Presence.track_session(self(), alice_ops, :web)
          send(parent, :tracked)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :tracked, 2_000
      on_exit(fn -> send(online_pid, :stop) end)

      session = login_as(session, "tester_browser")

      # 1. Typing @a -> @al -> @ali -> @alic -> @alice opens popover and ranks exact `alice` first
      session = set_composer_text(session, "hi @a")
      assert_has(session, Query.css("#mention-autocomplete", visible: true))

      session =
        session
        |> send_keys("l")
        |> send_keys("i")
        |> send_keys("c")
        |> send_keys("e")

      assert_eventually(fn ->
        active_mention_usernames(session) == [
          %{"username" => "alice", "selected" => true},
          %{"username" => "alice_ops", "selected" => false}
        ]
      end)

      # 2. Pressing Tab on exact @alice completes with trailing space and closes popover
      session
      |> send_keys([:tab])
      |> assert_has(Query.css("#mention-autocomplete", visible: false))

      assert composer_value(session) == "hi @alice "

      # 3. ArrowDown + Enter on @alice selects alice_ops instead of submitting
      session =
        session
        |> set_composer_text("hi @alice")
        |> send_keys([:down_arrow])

      assert_eventually(fn ->
        active_mention_usernames(session) == [
          %{"username" => "alice", "selected" => false},
          %{"username" => "alice_ops", "selected" => true}
        ]
      end)

      session
      |> send_keys([:enter])
      |> assert_has(Query.css("#mention-autocomplete", visible: false))

      assert composer_value(session) == "hi @alice_ops "

      # 4. Partial prefix (@al) and display-name query (@rob) + Enter complete instead of submit
      # On partial prefix "al", online prefix match `alice_ops` ranks ahead of offline `alice`.
      session
      |> set_composer_text("hi @al")
      |> assert_has(Query.css("#mention-autocomplete", visible: true))
      |> send_keys([:enter])

      assert composer_value(session) == "hi @alice_ops "

      session
      |> set_composer_text("hi @rob")
      |> assert_has(Query.css("#mention-autocomplete", visible: true))
      |> send_keys([:enter])

      assert composer_value(session) == "hi @bob "

      # 5. Shift+Enter inserts a newline rather than submitting (release Shift afterwards)
      session
      |> set_composer_text("line1")
      |> send_keys([:shift, :enter, :shift])
      |> send_keys("line2")

      assert composer_value(session) == "line1\nline2"

      # 6. Pressing Enter on exact @alice (index 0) submits the message
      session
      |> set_composer_text("hi @alice")
      |> assert_has(Query.css("#mention-autocomplete", visible: true))
      |> send_keys([:enter])
      |> assert_has(Query.css("#messages-scroll-container", text: "hi @alice"))

      assert_eventually(fn -> composer_value(session) == "" end)
    end

    test "mention popover click selects, right-click does not, and mousedown keeps textarea focused",
         %{session: session} do
      Chat.ensure_default_rooms!()
      _tester = register_user!("click_tester", "Click Tester")
      _alice = register_user!("alice_click", "Alice Click")

      session = login_as(session, "click_tester")

      session =
        session
        |> set_composer_text("hey @alice")
        |> assert_has(Query.css("#mention-autocomplete", visible: true))

      # mousedown on popover background keeps focus on the textarea and popover open
      execute_script(session, """
        const pop = document.getElementById('mention-autocomplete');
        const evt = new MouseEvent('mousedown', {bubbles: true, cancelable: true, button: 0});
        pop.dispatchEvent(evt);
      """)

      assert eval_js(
               session,
               "return document.activeElement === document.querySelector('#message-form textarea');"
             )

      assert_has(session, Query.css("#mention-autocomplete", visible: true))

      # Right-click (button 2) must NOT insert the mention
      execute_script(session, """
        const opt = document.querySelector('[data-mention-username="alice_click"]');
        const evt = new MouseEvent('click', {bubbles: true, cancelable: true, button: 2});
        opt.dispatchEvent(evt);
      """)

      assert composer_value(session) == "hey @alice"
      assert_has(session, Query.css("#mention-autocomplete", visible: true))

      # Primary click selects the mention
      session
      |> click(Query.css("[data-mention-username='alice_click']"))
      |> assert_has(Query.css("#mention-autocomplete", visible: false))

      assert composer_value(session) == "hey @alice_click "
    end

    test "wrong current_password on /settings displays visible error in browser", %{
      session: session
    } do
      Chat.ensure_default_rooms!()
      _alice = register_user!("settings_browser", "Settings Browser")

      session
      |> login_as("settings_browser")
      |> visit("/settings")
      |> fill_in(Query.css("#current_password"), with: "not_the_password")
      |> fill_in(Query.css("#password_form input[name='user[password]']"),
        with: "new_valid_password_123"
      )
      |> click(Query.button("Update Password"))
      |> assert_has(Query.css("#password_form", text: "is not valid"))
    end

    test "mobile 360px viewport preserves touch hit targets, layout bounds, and nav drawer", %{
      session: session
    } do
      Chat.ensure_default_rooms!()
      alice = register_user!("mobile_browser", "Mobile Browser")
      {scope, general} = general_room!(alice)
      {:ok, msg} = Chat.send_message(scope, general.id, "Mobile touch target check")

      session =
        session
        |> resize_window(360, 720)
        |> login_as("mobile_browser")

      assert_has(session, Query.css("#messages-#{msg.id}"))
      assert_eventually(fn -> eval_js(session, "return window.innerWidth <= 375;") end)

      layout = measure_mobile_layout(session, msg.id)
      assert_mobile_bounds!(layout)
      assert_mobile_action_buttons!(layout)
      assert_mobile_composer!(layout)

      session
      |> click(Query.css("#mobile-nav-btn"))
      |> assert_has(Query.css("#mobile-drawer-backdrop", visible: true))
      |> assert_has(Query.css("#close-nav-drawer-btn", visible: true))
      |> click(Query.css("#close-nav-drawer-btn"))
      |> refute_has(Query.css("#mobile-drawer-backdrop"))

      session
      |> click(Query.css("#delete-msg-#{msg.id}"))
      |> assert_has(Query.css("#delete-confirm-#{msg.id}", visible: true))

      confirm_layout = measure_delete_confirm(session, msg.id)
      assert_rect_within_width!(confirm_layout["cancel"], layout["innerWidth"], "cancel delete")
      assert_rect_within_width!(confirm_layout["confirm"], layout["innerWidth"], "confirm delete")
      assert confirm_layout["cancel"]["height"] >= 36
      assert confirm_layout["confirm"]["height"] >= 36

      session
      |> click(Query.css("#cancel-delete-msg-#{msg.id}"))
      |> refute_has(Query.css("#delete-confirm-#{msg.id}"))
      |> assert_has(Query.css("#messages-#{msg.id}"))
    end

    test "clicking a reply quote jumps to the original message, highlights it, and shows jump-to-bottom",
         %{session: session} do
      Chat.ensure_default_rooms!()
      alice = register_user!("jump_browser", "Jump Browser")
      {scope, general} = general_room!(alice)

      {:ok, orig_msg} =
        Chat.send_message(scope, general.id, "Original anchor message for jump test")

      Enum.each(1..25, fn i ->
        body =
          "Filler message #{i} — ensuring vertical scroll overflow for jump-to-message verification."

        {:ok, _} = Chat.send_message(scope, general.id, body)
      end)

      {:ok, reply_msg} =
        Chat.send_message(scope, general.id, "Replying from the bottom", :web,
          reply_to_id: orig_msg.id
        )

      target_dom_id = "messages-#{orig_msg.id}"
      session = login_as(session, "jump_browser")
      assert_has(session, Query.css("#messages-#{reply_msg.id}"))

      assert_eventually(fn ->
        state = measure_jump_state(session, target_dom_id)
        settled_at_bottom_with_target_above?(state)
      end)

      initial_scroll_top = measure_jump_state(session, target_dom_id)["scrollTop"]

      click(session, Query.css("#messages-#{reply_msg.id} [data-role='reply-quote']"))

      assert_eventually(
        fn ->
          state = measure_jump_state(session, target_dom_id)
          jumped_and_highlighted?(state, initial_scroll_top)
        end,
        50
      )

      assert_eventually(
        fn ->
          state = measure_jump_state(session, target_dom_id)
          state["highlighted"] == false
        end,
        60
      )

      click(session, Query.css("#jump-to-bottom-btn"))

      assert_eventually(
        fn ->
          state = measure_jump_state(session, target_dom_id)
          distance = state["scrollHeight"] - state["scrollTop"] - state["clientHeight"]
          distance <= 20 and state["jumpHidden"] == true
        end,
        50
      )
    end

    test "uploads an image through the composer, renders it, and opens/closes the lightbox", %{
      session: session
    } do
      Chat.ensure_default_rooms!()
      _alice = register_user!("upload_browser", "Upload Browser")
      png_path = write_temp_png!("browser-test-photo.png", 16, 12)

      session = login_as(session, "upload_browser")

      session
      |> attach_file(Query.css("#message-form input[type='file']", visible: :any), path: png_path)
      |> assert_has(Query.css("[data-role='upload-entry']", text: "browser-test-photo.png"))
      |> assert_has(Query.css("[data-role='upload-entry']", text: "100%"))

      session
      |> set_composer_text("Uploaded from headless Chromium")
      |> send_keys([:enter])
      |> assert_has(
        Query.css("#messages-scroll-container", text: "Uploaded from headless Chromium")
      )
      |> assert_has(Query.css("[data-role='attachment-thumbnail']"))

      assert_eventually(fn ->
        image_loaded_state(session, "[data-role='attachment-image']") == %{
          "complete" => true,
          "naturalWidth" => 16,
          "naturalHeight" => 12
        }
      end)

      session
      |> click(Query.css("[data-role='attachment-thumbnail']"))
      |> assert_has(Query.css("#image-lightbox", visible: true))
      |> assert_has(Query.css("#lightbox-filename", text: "browser-test-photo.png"))
      |> assert_has(Query.css("#lightbox-meta", text: "16×12"))

      assert_eventually(fn ->
        image_loaded_state(session, "#lightbox-image") == %{
          "complete" => true,
          "naturalWidth" => 16,
          "naturalHeight" => 12
        }
      end)

      download_info =
        eval_js(session, """
          const link = document.querySelector('#lightbox-download-link');
          return link ? {href: link.getAttribute('href'), download: link.getAttribute('download')} : null;
        """)

      assert download_info["href"] =~ "/attachments/"
      assert download_info["download"] == "browser-test-photo.png"

      session
      |> click(Query.css("#close-lightbox-btn"))
      |> refute_has(Query.css("#image-lightbox"))

      session
      |> click(Query.css("[data-role='attachment-thumbnail']"))
      |> assert_has(Query.css("#image-lightbox", visible: true))
      |> send_keys([:escape])
      |> refute_has(Query.css("#image-lightbox"))
    end
  end

  defp general_room!(user) do
    scope = Scope.for_user(user)
    :ok = Chat.ensure_user_default_memberships(scope)
    general = scope |> Chat.list_sidebar_rooms() |> Enum.find(&(&1.name == "general"))
    {scope, general}
  end

  defp write_temp_png!(filename, width, height) do
    dir = Path.join(System.tmp_dir!(), "freechat_browser_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, filename)
    File.write!(path, build_valid_png(width, height))
    on_exit(fn -> File.rm_rf(dir) end)
    path
  end

  defp build_valid_png(width, height) do
    ihdr = <<width::big-32, height::big-32, 8, 2, 0, 0, 0>>

    scanlines =
      for y <- 0..(height - 1), into: <<>> do
        r = div(220 * y, max(height - 1, 1))
        row = :binary.copy(<<r, 80, 255 - r>>, width)
        <<0, row::binary>>
      end

    @png_signature <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", :zlib.compress(scanlines)) <>
      png_chunk("IEND", <<>>)
  end

  defp png_chunk(type, data) do
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::big-32, type::binary, data::binary, crc::big-32>>
  end

  defp measure_mobile_layout(session, message_id) do
    eval_js(session, """
      const rectOf = (el) => {
        if (!el) return null;
        const r = el.getBoundingClientRect();
        return {left: r.left, right: r.right, top: r.top, bottom: r.bottom, width: r.width, height: r.height};
      };
      const actions = Array.from(
        document.querySelectorAll('#messages-#{message_id} [data-role="message-actions"] button')
      ).map((btn) => {
        const style = window.getComputedStyle(btn);
        return {
          id: btn.id,
          rect: rectOf(btn),
          opacity: parseFloat(style.opacity),
          visibility: style.visibility,
          pointerEvents: style.pointerEvents
        };
      });
      return {
        innerWidth: window.innerWidth,
        scrollWidth: document.documentElement.scrollWidth,
        workspace: rectOf(document.querySelector('#chat-workspace')),
        header: rectOf(document.querySelector('header')),
        scrollContainer: rectOf(document.querySelector('#messages-scroll-container')),
        form: rectOf(document.querySelector('#message-form')),
        mobileNavBtn: rectOf(document.querySelector('#mobile-nav-btn')),
        sidebar: rectOf(document.querySelector('aside')),
        actions,
        composer: {
          attachBtn: rectOf(document.querySelector('#attach-image-btn')),
          textarea: rectOf(document.querySelector('#message-form textarea')),
          submitBtn: rectOf(document.querySelector('#message-form button[type="submit"]'))
        }
      };
    """)
  end

  defp measure_delete_confirm(session, message_id) do
    eval_js(session, """
      const rectOf = (el) => {
        if (!el) return null;
        const r = el.getBoundingClientRect();
        return {left: r.left, right: r.right, top: r.top, bottom: r.bottom, width: r.width, height: r.height};
      };
      return {
        cancel: rectOf(document.querySelector('#cancel-delete-msg-#{message_id}')),
        confirm: rectOf(document.querySelector('#confirm-delete-msg-#{message_id}'))
      };
    """)
  end

  defp assert_mobile_bounds!(layout) do
    width = layout["innerWidth"]
    assert width <= 375
    assert layout["scrollWidth"] <= width

    for key <- ["workspace", "header", "scrollContainer", "form"] do
      assert_rect_within_width!(layout[key], width, key)
    end

    assert layout["mobileNavBtn"]["width"] > 0
    assert layout["mobileNavBtn"]["height"] > 0
    assert layout["sidebar"]["width"] == 0
  end

  defp assert_mobile_action_buttons!(layout) do
    width = layout["innerWidth"]
    actions = layout["actions"]
    assert length(actions) == 4

    for btn <- actions do
      assert btn["opacity"] > 0
      assert btn["visibility"] != "hidden"
      assert btn["pointerEvents"] != "none"
      assert btn["rect"]["width"] >= 36
      assert btn["rect"]["height"] >= 36
      assert_rect_within_width!(btn["rect"], width, btn["id"])
    end

    assert_no_rect_overlaps!(Enum.map(actions, &{&1["id"], &1["rect"]}))
  end

  defp assert_mobile_composer!(layout) do
    width = layout["innerWidth"]
    composer = layout["composer"]

    for key <- ["attachBtn", "textarea", "submitBtn"] do
      rect = composer[key]
      assert rect["height"] >= 36
      assert_rect_within_width!(rect, width, key)
    end

    assert composer["textarea"]["width"] >= 100
  end

  defp assert_rect_within_width!(rect, width, label) do
    assert rect != nil, "Expected #{label} rect to exist"
    assert rect["left"] >= 0, "Expected #{label} left (#{rect["left"]}) >= 0"

    assert rect["right"] <= width + 1,
           "Expected #{label} right (#{rect["right"]}) <= #{width + 1}"
  end

  defp assert_no_rect_overlaps!(rects) do
    for {id_a, a} <- rects, {id_b, b} <- rects, id_a < id_b do
      overlaps? =
        a["left"] < b["right"] and a["right"] > b["left"] and
          a["top"] < b["bottom"] and a["bottom"] > b["top"]

      refute overlaps?, "Expected #{id_a} and #{id_b} not to overlap"
    end
  end

  defp measure_jump_state(session, target_dom_id) do
    classes_json = Jason.encode!(@jump_highlight_classes)

    eval_js(session, """
      const container = document.querySelector('#messages-scroll-container');
      const target = document.getElementById(#{Jason.encode!(target_dom_id)});
      const jumpBtn = document.querySelector('#jump-to-bottom-btn');
      const highlightClasses = #{classes_json};
      const cRect = container.getBoundingClientRect();
      const tRect = target ? target.getBoundingClientRect() : null;
      return {
        scrollTop: container.scrollTop,
        scrollHeight: container.scrollHeight,
        clientHeight: container.clientHeight,
        containerTop: cRect.top,
        containerBottom: cRect.bottom,
        targetTop: tRect ? tRect.top : null,
        targetBottom: tRect ? tRect.bottom : null,
        jumpHidden: jumpBtn ? jumpBtn.hidden : true,
        highlighted: target ? highlightClasses.every((c) => target.classList.contains(c)) : false
      };
    """)
  end

  defp settled_at_bottom_with_target_above?(state) do
    state["scrollHeight"] > state["clientHeight"] + 250 and
      state["scrollTop"] > 100 and
      state["jumpHidden"] == true and
      state["targetBottom"] != nil and
      state["targetBottom"] <= state["containerTop"]
  end

  defp jumped_and_highlighted?(state, initial_scroll_top) do
    state["highlighted"] == true and
      state["scrollTop"] < initial_scroll_top - 100 and
      state["targetBottom"] != nil and
      state["targetBottom"] > state["containerTop"] and
      state["targetTop"] < state["containerBottom"] and
      state["jumpHidden"] == false
  end

  defp image_loaded_state(session, selector) do
    eval_js(session, """
      const img = document.querySelector(#{Jason.encode!(selector)});
      if (!img) return null;
      return {complete: img.complete, naturalWidth: img.naturalWidth, naturalHeight: img.naturalHeight};
    """)
  end

  defp assert_eventually(fun, attempts \\ 60) do
    if fun.() do
      :ok
    else
      if attempts > 1 do
        Process.sleep(50)
        assert_eventually(fun, attempts - 1)
      else
        flunk("Condition did not become true in time")
      end
    end
  end
end
