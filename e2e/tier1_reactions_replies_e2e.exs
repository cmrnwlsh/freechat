Code.require_file("support/e2e_case.exs", __DIR__)

defmodule Freechat.E2E.Tier1ReactionsRepliesTest do
  @moduledoc """
  Tier 1 (Feature Coverage) opaque-box E2E tests for:
  - FA-01: Message Reactions (Domain, Emojis shortcodes, Web ChatLive, SSH TUI `/react` & `:timeline`)
  - FA-02: Threaded / Quoted Replies (Domain, Web ChatLive, SSH TUI `/reply`, `/edit [#N]`, `/delete [#N]` & `:timeline`)
  """

  use Freechat.E2ECase, async: false

  alias Freechat.Chat
  alias Freechat.Chat.Emojis

  # ===========================================================================
  # FA-01: Message Reactions
  # ===========================================================================

  describe "FA-01: Message Reactions" do
    test "FA-01.1: Emojis.quick_reactions/0 and Emojis.normalize/1 map ASCII shortcodes and valid Unicode" do
      quick = Emojis.quick_reactions()
      assert is_list(quick)
      assert length(quick) >= 6

      for emoji <- ["👍", "❤️", "😂", "🎉", "👀", "🔥"] do
        assert emoji in quick,
               "Expected #{inspect(emoji)} in Emojis.quick_reactions/0, got: #{inspect(quick)}"
      end

      expected_mappings = [
        {"+1", "👍"},
        {":+1:", "👍"},
        {"thumbsup", "👍"},
        {":THUMBSUP:", "👍"},
        {"heart", "❤️"},
        {"<3", "❤️"},
        {"laugh", "😂"},
        {":joy:", "😂"},
        {"tada", "🎉"},
        {"eyes", "👀"},
        {"fire", "🔥"},
        {"rocket", "🚀"},
        {"100", "💯"},
        {"check", "✅"},
        {"thinking", "🤔"},
        {"👍", "👍"},
        {"✨", "✨"}
      ]

      for {input, expected} <- expected_mappings do
        assert {:ok, ^expected} = Emojis.normalize(input)
      end
    end

    test "FA-01.2: Chat.toggle_reaction/3 adds, orders stably, removes, hydrates, and broadcasts {:reactions_updated, ...}" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "React to this message", :web)
      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.room_topic(general.id))
      flush_mailbox()

      # Alice adds +1 via ASCII shortcode
      assert {:ok, updated1, :added} = Chat.toggle_reaction(alice_scope, msg.id, "+1")

      assert [%{emoji: "👍", count: 1, user_ids: [alice_id], usernames: [alice_u]}] =
               updated1.reaction_summaries

      assert alice_id == alice.id
      assert alice_u == alice.username

      room_id = general.id
      msg_id = msg.id

      assert_receive {:reactions_updated,
                      %{
                        room_id: ^room_id,
                        message_id: ^msg_id,
                        message: %{id: ^msg_id, reaction_summaries: [%{emoji: "👍", count: 1}]}
                      }},
                     1_000

      # Bob adds 👍 and then fire; order must stay stable by first-reacted timestamp
      monotonic_tick()
      assert {:ok, _updated2, :added} = Chat.toggle_reaction(bob_scope, msg.id, "👍")
      monotonic_tick()
      assert {:ok, updated3, :added} = Chat.toggle_reaction(bob_scope, msg.id, "fire")

      assert [
               %{emoji: "👍", count: 2, user_ids: thumbs_ids, usernames: thumbs_names},
               %{emoji: "🔥", count: 1, user_ids: [bob_id], usernames: [bob_u]}
             ] = updated3.reaction_summaries

      assert Enum.sort(thumbs_ids) == Enum.sort([alice.id, bob.id])
      assert Enum.sort(thumbs_names) == Enum.sort([alice.username, bob.username])
      assert bob_id == bob.id
      assert bob_u == bob.username

      # Alice removes 👍; count drops to 1 and persists across list_messages_page/3
      assert {:ok, updated4, :removed} = Chat.toggle_reaction(alice_scope, msg.id, "👍")

      assert [
               %{emoji: "👍", count: 1, user_ids: [^bob_id]},
               %{emoji: "🔥", count: 1, user_ids: [^bob_id]}
             ] = updated4.reaction_summaries

      assert {:ok, %{messages: [reloaded]}} = Chat.list_messages_page(alice_scope, general.id)
      assert reloaded.id == msg.id
      assert length(reloaded.reaction_summaries) == 2
    end

    test "FA-01.3: Web ChatLive renders reaction pills, picker popover, and real-time peer sync",
         %{
           conn: conn
         } do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "Web reaction target", :web)

      {:ok, alice_lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      {:ok, bob_lv, _html} = build_conn() |> log_in_user(bob) |> live("/rooms/#{general.id}")

      # Alice opens picker and reacts with 👍
      WebHelpers.open_reaction_picker_and_react(alice_lv, msg.id, "👍")

      alice_pill = reaction_pill_text(render(alice_lv), msg.id, "👍")
      assert alice_pill != nil
      assert alice_pill =~ "👍"
      assert Regex.match?(~r/\b1\b/, alice_pill)

      # Bob receives live PubSub update and sees the reaction pill with count 1
      bob_pill =
        wait_until(fn ->
          pill = reaction_pill_text(render(bob_lv), msg.id, "👍")
          if pill && pill =~ "👍" && Regex.match?(~r/\b1\b/, pill), do: pill
        end)

      assert Regex.match?(~r/\b1\b/, bob_pill)

      # Bob clicks the 👍 pill to increment count to 2
      WebHelpers.click_reaction_pill(bob_lv, msg.id, "👍")

      alice_pill_two =
        wait_until(fn ->
          pill = reaction_pill_text(render(alice_lv), msg.id, "👍")
          if pill && pill =~ "👍" && Regex.match?(~r/\b2\b/, pill), do: pill
        end)

      assert Regex.match?(~r/\b2\b/, alice_pill_two)

      # Alice clicks 👍 pill again to toggle off her reaction (count returns to 1)
      WebHelpers.click_reaction_pill(alice_lv, msg.id, "👍")

      bob_pill_after =
        wait_until(fn ->
          pill = reaction_pill_text(render(bob_lv), msg.id, "👍")

          if pill && pill =~ "👍" && Regex.match?(~r/\b1\b/, pill) &&
               not Regex.match?(~r/\b2\b/, pill),
             do: pill
        end)

      assert Regex.match?(~r/\b1\b/, bob_pill_after)
      refute Regex.match?(~r/\b2\b/, bob_pill_after)
    end

    test "FA-01.4: SSH TUI /react [#N] <emoji|shortcode> adds and toggles reactions on latest and tagged messages" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, msg1} = Chat.send_message(alice_scope, general.id, "First tagged message", :web)
      monotonic_tick()
      {:ok, msg2} = Chat.send_message(bob_scope, general.id, "Second tagged message", :web)

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)

      # /react without #N targets latest message (#2)
      TuiSshHelpers.submit_line(tui, "/react +1")
      TuiSshHelpers.sync_tui(tui)

      {:ok, %{messages: msgs_after_first}} = Chat.list_messages_page(alice_scope, general.id)
      reloaded_msg2 = Enum.find(msgs_after_first, &(&1.id == msg2.id))
      assert Enum.any?(reloaded_msg2.reaction_summaries, &(&1.emoji == "👍" and &1.count == 1))
      assert TuiSshHelpers.screen_text(tui) =~ "👍"

      # /react #1 fire targets explicit #1 message
      TuiSshHelpers.submit_line(tui, "/react #1 fire")
      TuiSshHelpers.sync_tui(tui)

      {:ok, %{messages: msgs_after_second}} = Chat.list_messages_page(alice_scope, general.id)
      reloaded_msg1 = Enum.find(msgs_after_second, &(&1.id == msg1.id))
      assert Enum.any?(reloaded_msg1.reaction_summaries, &(&1.emoji == "🔥" and &1.count == 1))
      assert TuiSshHelpers.screen_text(tui) =~ "🔥"

      # Toggling /react #1 fire again removes it
      TuiSshHelpers.submit_line(tui, "/react #1 fire")
      TuiSshHelpers.sync_tui(tui)

      {:ok, %{messages: msgs_after_toggle}} = Chat.list_messages_page(alice_scope, general.id)
      reloaded_msg1_again = Enum.find(msgs_after_toggle, &(&1.id == msg1.id))
      refute Enum.any?(reloaded_msg1_again.reaction_summaries, &(&1.emoji == "🔥"))
    end

    test "FA-01.5: SSH TUI :timeline focus pane navigates with j/k, quick-reacts, and returns on Esc" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, _m1} = Chat.send_message(alice_scope, general.id, "Timeline msg one", :web)
      monotonic_tick()
      {:ok, _m2} = Chat.send_message(bob_scope, general.id, "Timeline msg two", :web)

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)

      # Cycle Tab across non-composer panes until :timeline handles j/k + quick-react '1'
      reacted_emoji =
        Enum.find_value(1..3, fn _step ->
          TuiSshHelpers.press_key(tui, "tab")
          TuiSshHelpers.press_key(tui, "k")
          TuiSshHelpers.press_key(tui, "j")
          TuiSshHelpers.press_key(tui, "1")
          TuiSshHelpers.sync_tui(tui)

          {:ok, %{messages: msgs}} = Chat.list_messages_page(alice_scope, general.id)

          Enum.find_value(msgs, fn m ->
            case Map.get(m, :reaction_summaries, []) do
              [%{emoji: emoji, count: c} | _] when c >= 1 -> emoji
              _ -> nil
            end
          end)
        end)

      assert is_binary(reacted_emoji),
             "Expected :timeline focus pane (via Tab + j/k + quick-react '1') to persist a reaction"

      assert TuiSshHelpers.screen_text(tui) =~ reacted_emoji

      # Esc returns focus to :composer cleanly
      TuiSshHelpers.press_key(tui, "esc")
      TuiSshHelpers.submit_line(tui, "Back in composer after timeline")
      TuiSshHelpers.sync_tui(tui)

      {:ok, %{messages: final_msgs}} = Chat.list_messages_page(alice_scope, general.id)
      assert Enum.any?(final_msgs, &(&1.body == "Back in composer after timeline"))
    end

    test "FA-01.6: Web ChatLive and SSH TUI stay in real-time sync on message reactions", %{
      conn: conn
    } do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "Cross transport react", :web)

      {:ok, alice_lv, _html} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 110, height: 30)

      # Bob reacts via SSH TUI -> Alice sees it live in Web
      TuiSshHelpers.submit_line(bob_tui, "/react heart")

      assert wait_until(fn ->
               h = WebHelpers.find_message_html(render(alice_lv), msg.id)
               h && h =~ "❤️"
             end)

      # Alice reacts via Web using one of the 6 core quick emojis -> Bob sees it live in SSH TUI
      WebHelpers.open_reaction_picker_and_react(alice_lv, msg.id, "🔥")

      assert wait_until(fn ->
               TuiSshHelpers.screen_text(bob_tui) =~ "🔥"
             end)
    end
  end

  # ===========================================================================
  # FA-02: Threaded / Quoted Replies
  # ===========================================================================

  describe "FA-02: Threaded / Quoted Replies" do
    test "FA-02.1: Chat.send_message/5 persists reply_to_id, preloads reply_to: [:user], and Chat.get_message/2 fetches it" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, parent} = Chat.send_message(alice_scope, general.id, "Parent announcement", :web)
      parent_id = parent.id
      alice_username = alice.username

      assert {:ok, %{id: ^parent_id, body: "Parent announcement"}} =
               Chat.get_message(alice_scope, parent.id)

      assert {:ok, reply} =
               Chat.send_message(bob_scope, general.id, "Child reply body", :web,
                 reply_to_id: parent.id
               )

      assert %{
               reply_to_id: ^parent_id,
               reply_to_deleted: false,
               reply_to: %{
                 id: ^parent_id,
                 body: "Parent announcement",
                 user: %{username: ^alice_username}
               }
             } = reply

      assert {:ok, %{messages: msgs}} = Chat.list_messages_page(alice_scope, general.id)
      reloaded_reply = Enum.find(msgs, &(&1.id == reply.id))

      assert %{
               reply_to_id: ^parent_id,
               reply_to_deleted: false,
               reply_to: %{
                 id: ^parent_id,
                 body: "Parent announcement",
                 user: %{username: ^alice_username}
               }
             } = reloaded_reply
    end

    test "FA-02.2: Deleting parent message transactionally sets reply_to_deleted: true and broadcasts {:message_updated, child}" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, parent} = Chat.send_message(alice_scope, general.id, "Will be deleted", :web)

      {:ok, child} =
        Chat.send_message(bob_scope, general.id, "Replying to soon-deleted", :web,
          reply_to_id: parent.id
        )

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.room_topic(general.id))
      flush_mailbox()

      parent_id = parent.id
      child_id = child.id
      room_id = general.id

      assert {:ok, _deleted} = Chat.delete_message(alice_scope, parent.id)

      assert_receive {:message_deleted, %{id: ^parent_id, room_id: ^room_id}}, 1_000
      assert_receive {:message_updated, %{id: ^child_id, reply_to_deleted: true}}, 1_000

      assert {:ok, %{messages: [reloaded_child]}} = Chat.list_messages_page(bob_scope, general.id)
      assert reloaded_child.id == child.id
      assert reloaded_child.reply_to_deleted == true
      assert is_nil(reloaded_child.reply_to_id)
    end

    test "FA-02.3: Web ChatLive shows reply banner, supports cancel, renders quote bar, and updates on deleted parent",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, parent} = Chat.send_message(alice_scope, general.id, "Original web parent", :web)

      {:ok, bob_lv, initial_html} = conn |> log_in_user(bob) |> live("/rooms/#{general.id}")
      refute outside_message_text(initial_html, parent.id) =~ "Original web parent"

      # Open reply banner and verify preview outside #messages-<parent.id> (e.g. composer footer)
      banner_html = WebHelpers.click_reply_button(bob_lv, parent.id)
      banner_text = outside_message_text(banner_html, parent.id)
      assert banner_text =~ "Original web parent"
      assert banner_text =~ alice.username or banner_text =~ alice.display_name
      assert Regex.match?(~r/reply/i, banner_text)

      # Cancel reply banner cleanly and verify banner + cancel button disappear
      after_cancel_html = WebHelpers.click_cancel_reply_button(bob_lv)
      refute outside_message_text(after_cancel_html, parent.id) =~ "Original web parent"
      refute has_cancel_reply_button?(after_cancel_html)

      # Re-open reply banner and submit a quoted reply
      WebHelpers.click_reply_button(bob_lv, parent.id)

      bob_lv
      |> form("#message-form", message: %{body: "Bob's quoted web reply"})
      |> render_submit()

      {:ok, %{messages: msgs}} = Chat.list_messages_page(bob_scope, general.id)
      reply = Enum.find(msgs, &(&1.body == "Bob's quoted web reply"))
      assert reply != nil
      assert reply.reply_to_id == parent.id

      reply_text = message_text(render(bob_lv), reply.id)
      assert reply_text != nil
      assert reply_text =~ "Original web parent"
      assert reply_text =~ "Bob's quoted web reply"

      # Alice deletes parent -> Bob's live quote bar switches to deleted-parent fallback
      {:ok, _} = Chat.delete_message(alice_scope, parent.id)

      updated_reply_text =
        wait_until(fn ->
          t = message_text(render(bob_lv), reply.id)
          if t && Regex.match?(~r/deleted/i, t), do: t
        end)

      assert updated_reply_text =~ "Bob's quoted web reply"
      refute WebHelpers.find_message_html(render(bob_lv), parent.id)
    end

    test "FA-02.4: SSH TUI /reply [#N] [text] sends inline quoted reply and supports interactive reply banner" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, msg1} = Chat.send_message(alice_scope, general.id, "Parent one from Alice", :web)
      monotonic_tick()
      {:ok, msg2} = Chat.send_message(alice_scope, general.id, "Parent two from Alice", :web)

      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 110, height: 30)

      # Immediate inline reply targeting #1
      TuiSshHelpers.submit_line(bob_tui, "/reply #1 Quick inline SSH reply")
      TuiSshHelpers.sync_tui(bob_tui)

      {:ok, %{messages: msgs1}} = Chat.list_messages_page(bob_scope, general.id)
      inline_reply = Enum.find(msgs1, &(&1.body == "Quick inline SSH reply"))
      assert inline_reply != nil
      assert inline_reply.reply_to_id == msg1.id
      assert TuiSshHelpers.screen_text(bob_tui) =~ "Quick inline SSH reply"

      # Interactive reply banner targeting #2 (no inline text)
      before_screen = TuiSshHelpers.screen_text(bob_tui)
      TuiSshHelpers.submit_line(bob_tui, "/reply #2")
      TuiSshHelpers.sync_tui(bob_tui)

      banner_screen = TuiSshHelpers.screen_text(bob_tui)
      assert banner_screen != before_screen
      assert Regex.match?(~r/reply|↩/i, banner_screen)
      assert banner_screen =~ "Parent two from Alice" or banner_screen =~ alice.username

      TuiSshHelpers.submit_line(bob_tui, "Sent via interactive reply banner")
      TuiSshHelpers.sync_tui(bob_tui)

      {:ok, %{messages: msgs2}} = Chat.list_messages_page(bob_scope, general.id)
      banner_reply = Enum.find(msgs2, &(&1.body == "Sent via interactive reply banner"))
      assert banner_reply != nil
      assert banner_reply.reply_to_id == msg2.id
    end

    test "FA-02.5: SSH TUI /edit [#N], /delete [#N], and :timeline 'r' key target explicit message tags" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, msg1} = Chat.send_message(alice_scope, general.id, "First editable line", :web)
      monotonic_tick()
      {:ok, msg2} = Chat.send_message(alice_scope, general.id, "Second deletable line", :web)

      alice_tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)

      # /edit #1 updates msg1 without touching msg2
      TuiSshHelpers.submit_line(alice_tui, "/edit #1 Edited first line")
      TuiSshHelpers.sync_tui(alice_tui)

      assert {:ok, %{body: "Edited first line"}} = Chat.get_message(alice_scope, msg1.id)
      assert {:ok, %{body: "Second deletable line"}} = Chat.get_message(alice_scope, msg2.id)

      # /delete #2 removes msg2 while preserving msg1
      TuiSshHelpers.submit_line(alice_tui, "/delete #2")
      TuiSshHelpers.sync_tui(alice_tui)

      assert {:ok, %{body: "Edited first line"}} = Chat.get_message(alice_scope, msg1.id)
      assert {:error, :not_found} = Chat.get_message(alice_scope, msg2.id)

      # Bob cycles to :timeline, presses 'r' on msg1, and sends reply
      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 110, height: 30)

      entered_reply? =
        Enum.any?(1..3, fn _step ->
          TuiSshHelpers.press_key(bob_tui, "tab")
          before_r = TuiSshHelpers.screen_text(bob_tui)
          TuiSshHelpers.press_key(bob_tui, "r")
          after_r = TuiSshHelpers.screen_text(bob_tui)
          after_r != before_r and Regex.match?(~r/reply|↩/i, after_r)
        end)

      assert entered_reply?,
             "Expected pressing 'r' in :timeline pane to open interactive reply mode"

      TuiSshHelpers.submit_line(bob_tui, "Replied from timeline pane")
      TuiSshHelpers.sync_tui(bob_tui)

      {:ok, %{messages: msgs}} = Chat.list_messages_page(bob_scope, general.id)
      reply = Enum.find(msgs, &(&1.body == "Replied from timeline pane"))
      assert reply != nil
      assert reply.reply_to_id == msg1.id
    end

    test "FA-02.6: Backwards-compatible SSH /edit <text> and /delete without #N still target latest own message" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, old_msg} = Chat.send_message(alice_scope, general.id, "Older Alice message", :web)
      monotonic_tick()
      {:ok, latest_msg} = Chat.send_message(alice_scope, general.id, "Latest Alice message", :web)
      monotonic_tick()
      {:ok, bob_msg} = Chat.send_message(bob_scope, general.id, "Bob message after Alice", :web)

      alice_tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)

      TuiSshHelpers.submit_line(alice_tui, "/edit Updated latest own")
      TuiSshHelpers.sync_tui(alice_tui)

      assert {:ok, %{body: "Older Alice message"}} = Chat.get_message(alice_scope, old_msg.id)
      assert {:ok, %{body: "Updated latest own"}} = Chat.get_message(alice_scope, latest_msg.id)
      assert {:ok, %{body: "Bob message after Alice"}} = Chat.get_message(alice_scope, bob_msg.id)

      TuiSshHelpers.submit_line(alice_tui, "/delete")
      TuiSshHelpers.sync_tui(alice_tui)

      assert {:ok, %{body: "Older Alice message"}} = Chat.get_message(alice_scope, old_msg.id)
      assert {:error, :not_found} = Chat.get_message(alice_scope, latest_msg.id)
      assert {:ok, %{body: "Bob message after Alice"}} = Chat.get_message(alice_scope, bob_msg.id)
    end
  end

  defp reaction_pill_text(html, message_id, emoji) do
    buttons =
      html
      |> Floki.parse_document!()
      |> Floki.find("#messages-#{message_id} button")
      |> Enum.filter(fn btn ->
        Floki.attribute(btn, "phx-value-emoji") == [emoji] or
          String.contains?(Floki.text(btn), emoji)
      end)
      |> Enum.map(fn btn ->
        btn |> Floki.text() |> String.replace(~r/\s+/, " ") |> String.trim()
      end)

    Enum.find(buttons, &Regex.match?(~r/\b\d+\b/, &1)) || List.first(buttons)
  end

  defp message_text(html, message_id) do
    case html |> Floki.parse_document!() |> Floki.find("#messages-#{message_id}") do
      [] -> nil
      nodes -> Floki.text(nodes, sep: " ")
    end
  end

  defp outside_message_text(html, message_id) do
    html
    |> Floki.parse_document!()
    |> Floki.filter_out("#messages-#{message_id}")
    |> Floki.text()
  end

  defp has_cancel_reply_button?(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("button[phx-click]")
    |> Enum.any?(fn node ->
      phx_click = node |> Floki.attribute("phx-click") |> List.first() || ""
      id = node |> Floki.attribute("id") |> List.first() || ""
      label = node |> Floki.text() |> String.trim()
      aria = node |> Floki.attribute("aria-label") |> List.first() || ""

      Regex.match?(~r/(cancel|clear).*reply/i, phx_click) or
        Regex.match?(~r/(cancel|clear).*reply/i, id) or
        Regex.match?(~r/cancel\s+reply/i, "#{aria} #{label}")
    end)
  end
end
