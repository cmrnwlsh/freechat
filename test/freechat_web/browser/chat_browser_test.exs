defmodule FreechatWeb.Browser.ChatBrowserTest do
  use FreechatWeb.BrowserCase, async: false

  alias Freechat.Accounts
  alias Freechat.Chat
  alias FreechatWeb.Presence

  @password "super_secret_password_123"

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
  end

  defp assert_eventually(fun, attempts \\ 30) do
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
