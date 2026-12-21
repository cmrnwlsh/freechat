Code.require_file("support/e2e_case.exs", __DIR__)

defmodule Freechat.E2E.Tier2ChatReactionsRepliesBoundariesTest do
  @moduledoc """
  Tier 2 (Boundary, Corner Case & Security) opaque-box E2E tests for:
  - FA-01: Message Reactions boundaries (emoji validation, 20-distinct cap, rate limit, auth, idempotency, SSH TUI errors)
  - FA-02: Threaded / Quoted Replies boundaries (cross-room IDOR, unknown target, multi-child parent delete, captionless image reply, unauthorized Web/SSH actions)
  """

  use Freechat.E2ECase, async: false

  alias Freechat.Chat
  alias Freechat.Chat.Emojis

  # ===========================================================================
  # FA-01: Message Reactions Boundaries
  # ===========================================================================

  describe "FA-01: Message Reactions Boundaries" do
    test "T2-FA01.1: Emojis.normalize/1 rejects empty, whitespace, control characters, > 32-byte strings, unknown ASCII, and XSS strings" do
      overlong_emoji = String.duplicate("👍", 10)
      assert byte_size(overlong_emoji) > 32

      invalid_inputs = [
        "",
        "   ",
        "\t\n",
        "\n",
        "\a",
        "👍\0",
        "👍\n",
        "👍\r",
        overlong_emoji,
        "notanemoji",
        ":unknown_shortcode:",
        "<script>alert(1)</script>",
        "<script>"
      ]

      for bad <- invalid_inputs do
        assert {:error, :invalid_emoji} = Emojis.normalize(bad),
               "Expected {:error, :invalid_emoji} for #{inspect(bad)}"
      end
    end

    test "T2-FA01.2: Message enforces max 20 distinct emojis while still allowing toggles on already-present emojis" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      put_rate_limit(:chat_reaction, {100, 60_000})

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "Twenty emoji cap test", :web)

      twenty_emojis = [
        "👍",
        "❤️",
        "😂",
        "🎉",
        "👀",
        "🔥",
        "🚀",
        "💯",
        "✅",
        "🤔",
        "👏",
        "🙌",
        "😎",
        "🥳",
        "🤯",
        "💡",
        "✨",
        "⚡",
        "🎯",
        "🧠"
      ]

      assert length(Enum.uniq(twenty_emojis)) == 20

      for emoji <- twenty_emojis do
        assert {:ok, _updated, :added} = Chat.toggle_reaction(alice_scope, msg.id, emoji)
      end

      # 21st distinct emoji must be rejected
      assert {:error, _reason} = Chat.toggle_reaction(alice_scope, msg.id, "🌟")
      assert {:error, _reason} = Chat.toggle_reaction(bob_scope, msg.id, "🌟")

      # Toggling an already-present emoji still works (both adding a 2nd user and removing)
      assert {:ok, updated_bob, :added} = Chat.toggle_reaction(bob_scope, msg.id, "👍")
      assert length(updated_bob.reaction_summaries) == 20
      assert Enum.find(updated_bob.reaction_summaries, &(&1.emoji == "👍")).count == 2

      assert {:ok, updated_alice, :removed} = Chat.toggle_reaction(alice_scope, msg.id, "👍")
      assert Enum.find(updated_alice.reaction_summaries, &(&1.emoji == "👍")).count == 1
    end

    test "T2-FA01.3: :chat_reaction rate limit blocks the 3rd reaction toggle" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      put_rate_limit(:chat_reaction, {2, 60_000})

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "Rate limited reactions", :web)

      assert {:ok, _m1, :added} = Chat.toggle_reaction(alice_scope, msg.id, "👍")
      assert {:ok, _m2, :added} = Chat.toggle_reaction(alice_scope, msg.id, "🔥")
      assert {:error, :rate_limited} = Chat.toggle_reaction(alice_scope, msg.id, "🎉")
    end

    test "T2-FA01.4: Non-members cannot toggle reactions in private channels or DMs and unknown UUID fails with :not_found" do
      ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, _bob_scope} = create_user_with_scope!(unique_username("bob"))
      {_outsider, outsider_scope} = create_user_with_scope!(unique_username("outsider"))

      private_room =
        create_channel!(alice_scope, "rx-priv-#{System.unique_integer([:positive])}",
          kind: :private
        )

      dm_room = create_dm!(alice_scope, bob.username)

      {:ok, priv_msg} = Chat.send_message(alice_scope, private_room.id, "Private msg", :web)
      {:ok, dm_msg} = Chat.send_message(alice_scope, dm_room.id, "DM msg", :web)

      assert {:error, _} = Chat.toggle_reaction(outsider_scope, priv_msg.id, "👍")
      assert {:error, _} = Chat.toggle_reaction(outsider_scope, dm_msg.id, "👍")

      assert {:ok, %{reaction_summaries: []}} = Chat.get_message(alice_scope, priv_msg.id)
      assert {:ok, %{reaction_summaries: []}} = Chat.get_message(alice_scope, dm_msg.id)

      assert {:error, :not_found} =
               Chat.toggle_reaction(alice_scope, Ecto.UUID.generate(), "👍")
    end

    test "T2-FA01.5: Rapid duplicate toggles are idempotent with exact count and deterministic first-reacted ordering" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      put_rate_limit(:chat_reaction, {50, 60_000})

      {:ok, msg} = Chat.send_message(alice_scope, general.id, "Deterministic ordering test", :web)

      # Rapid toggles for same user stay exact (:added -> :removed -> :added)
      assert {:ok, s1, :added} = Chat.toggle_reaction(alice_scope, msg.id, "🔥")
      assert [%{emoji: "🔥", count: 1}] = s1.reaction_summaries

      assert {:ok, s2, :removed} = Chat.toggle_reaction(alice_scope, msg.id, "🔥")
      assert [] = s2.reaction_summaries

      assert {:ok, s3, :added} = Chat.toggle_reaction(alice_scope, msg.id, "🔥")
      assert [%{emoji: "🔥", count: 1}] = s3.reaction_summaries

      # Distinct emojis remain ordered stably by earliest surviving reaction timestamp
      monotonic_tick()
      assert {:ok, _s4, :added} = Chat.toggle_reaction(bob_scope, msg.id, "🔥")
      monotonic_tick()
      assert {:ok, _s5, :added} = Chat.toggle_reaction(bob_scope, msg.id, "🎉")
      monotonic_tick()
      assert {:ok, s6, :added} = Chat.toggle_reaction(alice_scope, msg.id, "👀")

      assert Enum.map(s6.reaction_summaries, & &1.emoji) == ["🔥", "🎉", "👀"]

      fire = Enum.find(s6.reaction_summaries, &(&1.emoji == "🔥"))
      assert fire.count == 2
      assert Enum.sort(fire.user_ids) == Enum.sort([alice.id, bob.id])

      # Removing Alice's 🔥 leaves Bob's earlier 🔥 (predating 🎉 and 👀) in place, preserving exact order
      assert {:ok, s7, :removed} = Chat.toggle_reaction(alice_scope, msg.id, "🔥")
      assert Enum.map(s7.reaction_summaries, & &1.emoji) == ["🔥", "🎉", "👀"]
      assert Enum.find(s7.reaction_summaries, &(&1.emoji == "🔥")).count == 1
    end

    test "T2-FA01.6: SSH TUI /react boundary errors (empty room, invalid emoji, out-of-range #999) show notice without crashing or mutating DB" do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))

      tui = TuiSshHelpers.start_headless_tui(user: alice, width: 110, height: 30)

      # 1. /react in an empty room
      before_empty = TuiSshHelpers.screen_text(tui)
      TuiSshHelpers.submit_line(tui, "/react 👍")
      TuiSshHelpers.sync_tui(tui)

      assert Process.alive?(tui.pid)
      after_empty = TuiSshHelpers.screen_text(tui)
      assert after_empty != before_empty
      refute after_empty =~ "Unknown or incomplete command"
      assert {:ok, %{messages: []}} = Chat.list_messages_page(alice_scope, general.id)

      # 2. Seed one message, then test invalid emoji and out-of-range #999 tag
      {:ok, msg} = Chat.send_message(alice_scope, general.id, "Boundary sample note", :web)
      TuiSshHelpers.sync_tui(tui)
      before_invalid = TuiSshHelpers.screen_text(tui)

      TuiSshHelpers.submit_line(tui, "/react notanemoji")
      TuiSshHelpers.sync_tui(tui)

      assert Process.alive?(tui.pid)
      after_invalid = TuiSshHelpers.screen_text(tui)
      assert after_invalid != before_invalid
      refute after_invalid =~ "Unknown or incomplete command"
      assert Regex.match?(~r/(emoji|invalid|reaction|react|usage)/i, after_invalid)

      TuiSshHelpers.submit_line(tui, "/react #999 👍")
      TuiSshHelpers.sync_tui(tui)

      assert Process.alive?(tui.pid)
      after_oob = TuiSshHelpers.screen_text(tui)
      assert after_oob != after_invalid
      refute after_oob =~ "Unknown or incomplete command"

      assert Regex.match?(
               ~r/(#999|not found|no message|missing|invalid|target|range|react)/i,
               after_oob
             )

      assert {:ok, %{reaction_summaries: []}} = Chat.get_message(alice_scope, msg.id)
    end
  end

  # ===========================================================================
  # FA-02: Threaded / Quoted Replies Boundaries
  # ===========================================================================

  describe "FA-02: Threaded / Quoted Replies Boundaries" do
    test "T2-FA02.1: Cross-room reply_to_id IDOR guard rejects replies targeting a message in another room with :invalid_reply_target" do
      [general, random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      private_room =
        create_channel!(alice_scope, "idor-priv-#{System.unique_integer([:positive])}",
          kind: :private
        )

      {:ok, general_msg} = Chat.send_message(alice_scope, general.id, "Message in general", :web)

      {:ok, private_msg} =
        Chat.send_message(alice_scope, private_room.id, "Secret in private room", :web)

      # Cross-room reply from #random targeting #general must fail
      assert {:error, :invalid_reply_target} =
               Chat.send_message(bob_scope, random.id, "Cross-room public IDOR", :web,
                 reply_to_id: general_msg.id
               )

      # Cross-room reply from #general targeting a private channel message must fail
      assert {:error, :invalid_reply_target} =
               Chat.send_message(bob_scope, general.id, "Cross-room private IDOR", :web,
                 reply_to_id: private_msg.id
               )

      assert {:ok, %{messages: []}} = Chat.list_messages_page(bob_scope, random.id)
      assert {:ok, %{messages: [only_msg]}} = Chat.list_messages_page(alice_scope, general.id)
      assert only_msg.id == general_msg.id
    end

    test "T2-FA02.2: Unknown reply_to_id UUID fails cleanly and non-member Chat.get_message/2 on private room is denied" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_outsider, outsider_scope} = create_user_with_scope!(unique_username("outsider"))

      private_room =
        create_channel!(alice_scope, "getmsg-priv-#{System.unique_integer([:positive])}",
          kind: :private
        )

      {:ok, private_msg} = Chat.send_message(alice_scope, private_room.id, "Private secret", :web)

      assert {:error, reply_err} =
               Chat.send_message(alice_scope, general.id, "Reply to ghost", :web,
                 reply_to_id: Ecto.UUID.generate()
               )

      assert reply_err in [:invalid_reply_target, :not_found]
      assert {:ok, %{messages: []}} = Chat.list_messages_page(alice_scope, general.id)

      assert {:error, get_err} = Chat.get_message(outsider_scope, private_msg.id)
      assert get_err in [:unauthorized, :not_found]
    end

    test "T2-FA02.3: Deleting a parent with 3 child replies sets reply_to_deleted: true on all 3, preserves all child bodies, and broadcasts {:message_updated, child} for each" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {_bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, parent} = Chat.send_message(alice_scope, general.id, "Parent of three", :web)

      {:ok, c1} =
        Chat.send_message(bob_scope, general.id, "Child reply one", :web, reply_to_id: parent.id)

      monotonic_tick()

      {:ok, c2} =
        Chat.send_message(alice_scope, general.id, "Child reply two", :web,
          reply_to_id: parent.id
        )

      monotonic_tick()

      {:ok, c3} =
        Chat.send_message(bob_scope, general.id, "Child reply three", :web,
          reply_to_id: parent.id
        )

      Phoenix.PubSub.subscribe(Freechat.PubSub, Chat.room_topic(general.id))
      flush_mailbox()

      parent_id = parent.id
      room_id = general.id

      assert {:ok, _} = Chat.delete_message(alice_scope, parent.id)

      assert_receive {:message_deleted, %{id: ^parent_id, room_id: ^room_id}}, 1_000

      updated_ids =
        for _ <- 1..3 do
          assert_receive {:message_updated, %{id: child_id, reply_to_deleted: true}}, 1_000
          child_id
        end

      assert Enum.sort(updated_ids) == Enum.sort([c1.id, c2.id, c3.id])

      assert {:ok, %{messages: remaining}} = Chat.list_messages_page(bob_scope, general.id)
      assert length(remaining) == 3

      for {child, expected_body} <- [
            {c1, "Child reply one"},
            {c2, "Child reply two"},
            {c3, "Child reply three"}
          ] do
        found = Enum.find(remaining, &(&1.id == child.id))
        assert found != nil
        assert found.body == expected_body
        assert found.reply_to_deleted == true
        assert is_nil(found.reply_to_id)
      end
    end

    test "T2-FA02.4: Replying to a captionless image message renders gracefully in both Web ChatLive and SSH TUI",
         %{conn: conn} do
      [general, _random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      png = ImageFixtures.valid_png(8, 8)

      {:ok, img_parent} =
        Chat.send_message(alice_scope, general.id, "", :web,
          attachments: [%{filename: "diagram.png", data: png}]
        )

      monotonic_tick()

      # Seed an unrelated plain-text separator message between img_parent and child so
      # slicing strictly after it isolates child's reply quote block from img_parent's
      # own attachment filename/halfblocks in multi-line M5 image rendering.
      {:ok, _separator} =
        Chat.send_message(bob_scope, general.id, "Unrelated separator message", :web)

      monotonic_tick()

      {:ok, child} =
        Chat.send_message(bob_scope, general.id, "Love this captionless shot", :web,
          reply_to_id: img_parent.id
        )

      assert child.reply_to_id == img_parent.id

      # Web ChatLive renders quote bar cleanly without crash
      {:ok, bob_lv, _html} = conn |> log_in_user(bob) |> live("/rooms/#{general.id}")
      assert Process.alive?(bob_lv.pid)

      child_html = WebHelpers.find_message_html(render(bob_lv), child.id)
      assert child_html != nil
      assert child_html =~ "Love this captionless shot"

      assert child_html =~ alice.username or child_html =~ alice.display_name or
               Regex.match?(~r/(↩|↪|↳|reply)/iu, child_html)

      assert Regex.match?(~r/(image|photo|attachment|diagram\.png|<img|🖼|📷)/iu, child_html),
             "Expected Web reply quote for captionless image to render an image fallback, got: #{child_html}"

      # SSH TUI renders reply quote & captionless-image fallback cleanly without crash
      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 110, height: 30)
      assert Process.alive?(bob_tui.pid)
      screen = TuiSshHelpers.screen_text(bob_tui)
      assert screen =~ "Love this captionless shot"

      # Inspect strictly after the unrelated separator message in the center timeline so
      # img_parent's own author header, attachment filename, or halfblocks (and the composer
      # box below the timeline) cannot vacuously satisfy child's reply quote assertions.
      after_separator = timeline_slice_after_marker(screen, "Unrelated separator message")
      assert after_separator =~ "Love this captionless shot"

      assert Regex.match?(~r/(image|photo|attachment|diagram\.png|🖼|📷)/iu, after_separator),
             "Expected SSH TUI captionless-image reply fallback after separator message, got:\n#{after_separator}"

      assert Regex.match?(~r/(↩|↪|↳|reply|quoting)/iu, after_separator) or
               after_separator =~ alice.username or after_separator =~ alice.display_name,
             "Expected SSH TUI reply quote indicator after separator message, got:\n#{after_separator}"
    end

    test "T2-FA02.5: SSH TUI handles invalid #999 targets and denies /edit #1 and /delete #1 on another user's message" do
      [general, _random] = ensure_default_rooms!()
      {_alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_msg} =
        Chat.send_message(alice_scope, general.id, "Alice untouchable message", :web)

      monotonic_tick()

      # Seed Bob's own message (#2) so missing #N tag parsing cannot vacuously pass via latest_own_message == nil
      {:ok, bob_msg} = Chat.send_message(bob_scope, general.id, "Bob own message", :web)

      bob_tui = TuiSshHelpers.start_headless_tui(user: bob, width: 110, height: 30)

      for cmd <- [
            "/reply #999 ghost reply",
            "/edit #999 ghost edit",
            "/delete #999",
            "/edit #1 hacked by bob",
            "/delete #1"
          ] do
        TuiSshHelpers.submit_line(bob_tui, cmd)
        TuiSshHelpers.sync_tui(bob_tui)
        assert Process.alive?(bob_tui.pid)
        refute TuiSshHelpers.screen_text(bob_tui) =~ "Unknown or incomplete command"
      end

      assert {:ok, %{body: "Alice untouchable message"}} =
               Chat.get_message(alice_scope, alice_msg.id)

      assert {:ok, %{body: "Bob own message"}} =
               Chat.get_message(bob_scope, bob_msg.id)

      assert {:ok, %{messages: messages}} = Chat.list_messages_page(bob_scope, general.id)
      assert length(messages) == 2
      assert Enum.map(messages, & &1.id) == [alice_msg.id, bob_msg.id]
    end

    test "T2-FA02.6: Web ChatLive forged edit, delete, and cross-room reply attempts by another user do not mutate DB or crash LiveView",
         %{conn: conn} do
      [general, random] = ensure_default_rooms!()
      {alice, alice_scope} = create_user_with_scope!(unique_username("alice"))
      {bob, bob_scope} = create_user_with_scope!(unique_username("bob"))

      {:ok, alice_msg} =
        Chat.send_message(alice_scope, general.id, "Alice protected web message", :web)

      {:ok, alice_lv, _} = conn |> log_in_user(alice) |> live("/rooms/#{general.id}")
      {:ok, bob_lv, _} = build_conn() |> log_in_user(bob) |> live("/rooms/#{general.id}")

      # Discover real client wire events from Alice's rendered actions (opaque-box)
      alice_actions_html = WebHelpers.ensure_message_actions_open(alice_lv, alice_msg.id)

      {edit_event, edit_params} =
        extract_click_event!(alice_actions_html, "#edit-msg-#{alice_msg.id}")

      del_action =
        extract_optional_click_event!(alice_actions_html, "#delete-msg-#{alice_msg.id}")

      {reply_event, reply_params} =
        extract_reply_click_event!(alice_actions_html, alice_msg.id)

      # Trigger Alice's delete confirmation to discover confirm-delete wire event too
      alice_confirm_html = WebHelpers.trigger_delete_button(alice_lv, alice_msg.id)

      {confirm_event, confirm_params} =
        extract_confirm_click_event!(alice_confirm_html, alice_msg.id)

      # 1. Bob forges edit, delete, and confirm-delete events targeting Alice's message
      _ = render_hook(bob_lv, edit_event, edit_params)
      refute has_element?(bob_lv, "#edit-message-form")

      if match?({:ok, _, _}, del_action) do
        {:ok, del_event, del_params} = del_action
        _ = render_hook(bob_lv, del_event, del_params)
      end

      _ = render_hook(bob_lv, confirm_event, confirm_params)

      assert Process.alive?(bob_lv.pid)

      assert {:ok, %{body: "Alice protected web message"}} =
               Chat.get_message(alice_scope, alice_msg.id)

      # 2. Bob in #random forges reply targeting Alice's #general message (cross-room IDOR)
      {:ok, bob_random_lv, _} = build_conn() |> log_in_user(bob) |> live("/rooms/#{random.id}")
      _ = render_hook(bob_random_lv, reply_event, reply_params)

      bob_random_lv
      |> form("#message-form", message: %{body: "Attempted cross-room web reply"})
      |> render_submit()

      assert Process.alive?(bob_random_lv.pid)

      {:ok, %{messages: random_msgs}} = Chat.list_messages_page(bob_scope, random.id)

      refute Enum.any?(random_msgs, &(Map.get(&1, :reply_to_id) == alice_msg.id)),
             "Cross-room reply_to_id must never be persisted via forged LiveView event"
    end
  end

  defp timeline_slice_after_marker(screen, marker) do
    rows = String.split(screen, "\n")

    pane_header_idx =
      rows
      |> Enum.with_index()
      |> Enum.slice(1..6)
      |> Enum.find_value(3, fn {row, idx} ->
        if length(Regex.scan(~r/[╭┌┏╔]/u, row)) >= 2, do: idx
      end)

    pane_count = length(Regex.scan(~r/[╭┌┏╔]/u, Enum.at(rows, pane_header_idx, "")))

    center_lines =
      rows
      |> Enum.drop(pane_header_idx + 1)
      |> Enum.map(fn line ->
        rest =
          if pane_count >= 2 do
            Regex.replace(~r/^[│┃║][^│┃║]*[│┃║]/u, line, "")
          else
            line
          end

        mid =
          if pane_count >= 3 do
            Regex.replace(~r/[│┃║][^│┃║]*[│┃║]$/u, rest, "")
          else
            rest
          end

        mid
        |> String.replace(~r/^[│┃║]/u, "")
        |> String.replace(~r/[│┃║]$/u, "")
      end)
      |> Enum.take_while(fn line -> not Regex.match?(~r/^\s*[╰└┗╚]/u, line) end)

    case Enum.find_index(center_lines, &String.contains?(&1, marker)) do
      idx when is_integer(idx) -> center_lines |> Enum.drop(idx + 1) |> Enum.join("\n")
      nil -> ""
    end
  end

  defp extract_click_event!(html, selector) do
    doc = Floki.parse_document!(html)

    case Floki.find(doc, selector) do
      [node | _] -> parse_node_click_event!(node, selector)
      [] -> flunk("Expected #{selector} to be rendered to discover wire event")
    end
  end

  defp extract_optional_click_event!(html, selector) do
    doc = Floki.parse_document!(html)

    case Floki.find(doc, selector) do
      [node | _] -> parse_optional_node_click_event!(node, selector)
      [] -> flunk("Expected #{selector} to be rendered to discover wire event")
    end
  end

  defp extract_reply_click_event!(html, message_id) do
    doc = Floki.parse_document!(html)

    btn =
      doc
      |> Floki.find("#messages-#{message_id} button[phx-click]")
      |> Enum.find(fn node ->
        id = node |> Floki.attribute("id") |> List.first() || ""
        phx_click = node |> Floki.attribute("phx-click") |> List.first() || ""
        label = button_label(node)

        id == "reply-msg-#{message_id}" or
          (Regex.match?(~r/reply/i, phx_click) and
             not Regex.match?(~r/(cancel|clear|jump|scroll)/i, phx_click)) or
          Regex.match?(~r/\breply\b/i, label)
      end)

    case btn do
      nil -> flunk("Expected a Reply button inside #messages-#{message_id}")
      node -> parse_node_click_event!(node, "reply button on #messages-#{message_id}")
    end
  end

  defp extract_confirm_click_event!(html, message_id) do
    case WebHelpers.find_confirm_delete_button(html, message_id) do
      nil ->
        flunk(
          "Expected delete confirmation button after clicking #delete-msg-#{message_id} to discover wire event"
        )

      {_scope, btn} ->
        parse_node_click_event!(btn, "confirm delete button on #messages-#{message_id}")
    end
  end

  defp button_label(node) do
    [
      node |> Floki.attribute("aria-label") |> List.first(),
      node |> Floki.attribute("title") |> List.first(),
      Floki.text(node)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> String.trim()
  end

  defp parse_node_click_event!(node, label) do
    case parse_optional_node_click_event!(node, label) do
      {:ok, event_name, params} ->
        {event_name, params}

      :client_only ->
        flunk("Expected a server push event in phx-click on #{label}, got client-only JS command")
    end
  end

  defp parse_optional_node_click_event!({_tag, attrs, _children}, label) do
    phx_click =
      case List.keyfind(attrs, "phx-click", 0) do
        {_, val} -> val
        nil -> flunk("Expected phx-click attribute on #{label}")
      end

    params =
      for {"phx-value-" <> key, val} <- attrs, into: %{} do
        {key, val}
      end

    case extract_event_name_from_phx_click(phx_click) do
      {:ok, event_name, extra_params} ->
        {:ok, event_name, Map.merge(params, extra_params)}

      :client_only ->
        :client_only

      :error ->
        flunk(
          "Could not extract server event name from phx-click=#{inspect(phx_click)} on #{label}"
        )
    end
  end

  defp extract_event_name_from_phx_click(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if String.starts_with?(trimmed, "[") do
      case JSON.decode(trimmed) do
        {:ok, commands} when is_list(commands) ->
          Enum.find_value(commands, :client_only, fn
            ["push", %{"event" => ev} = opts] when is_binary(ev) ->
              {:ok, ev, Map.get(opts, "value") || %{}}

            _ ->
              nil
          end)

        _ ->
          :error
      end
    else
      {:ok, trimmed, %{}}
    end
  end
end
