defmodule Freechat.TUI.ChatApp.Input do
  @moduledoc """
  Keyboard routing, paste sanitization, focus cycling, autocomplete navigation,
  pane key handlers, and composer submission for `Freechat.TUI.ChatApp`.
  """

  alias ExRatatui.Event.Key
  alias Freechat.Chat
  alias Freechat.Chat.{Emojis, Message}
  alias Freechat.TUI.ChatApp.{CommandHandlers, Media, Rooms}
  alias Freechat.TUI.{Autocomplete, Commands, Renderer, TextWrap, Timeline}

  @typing_throttle_ms 2_000
  @max_composer_chars 4_000
  @max_composer_bytes 16_384
  @quick_reaction_keys %{"1" => 0, "2" => 1, "3" => 2, "4" => 3, "5" => 4, "6" => 5}

  @doc """
  Routes a key press/repeat event according to popup, autocomplete, and focus state.
  """
  def route_key_event(%Key{code: code}, %{popup: %{}} = state)
      when code in ["esc", "q", "enter", "f1"] do
    {:noreply, %{state | popup: nil}}
  end

  def route_key_event(_key, %{popup: %{}} = state), do: {:noreply, state}

  def route_key_event(%Key{code: "f1"}, state),
    do: {:noreply, CommandHandlers.open_help_popup(state)}

  def route_key_event(%Key{code: "tab", kind: "press"}, state) do
    case Autocomplete.match(state, Commands.commands()) do
      {:slash, matches} ->
        {:noreply, complete_slash_command(state, matches)}

      {:mention, ctx, candidates} ->
        {:noreply, complete_mention(state, ctx, candidates)}

      :none ->
        {:noreply, cycle_focus(state, :forward)}
    end
  end

  def route_key_event(%Key{code: "back_tab", kind: "press"}, state) do
    {:noreply, cycle_focus(state, :backward)}
  end

  def route_key_event(%Key{} = key, state), do: handle_focused_key(key, state)

  @doc """
  Sanitizes and inserts pasted text into the composer when within size limits.
  """
  def handle_paste(content, state) do
    remaining_chars = max(@max_composer_chars - String.length(state.input_value), 0)
    remaining_bytes = max(@max_composer_bytes - byte_size(state.input_value), 0)
    clean = TextWrap.sanitize_paste(content, remaining_chars, remaining_bytes)

    if clean != "" do
      :ok = ExRatatui.text_input_insert_str(state.input, clean)
      {:noreply, state |> sync_input() |> maybe_broadcast_typing()}
    else
      {:noreply, state}
    end
  end

  defp cycle_focus(state, :forward) do
    users_visible? = Renderer.users_pane_visible?(state.viewport_width)

    next_focus =
      case state.focus do
        :composer -> :rooms
        :rooms -> :timeline
        :timeline -> if(users_visible?, do: :users, else: :composer)
        :users -> :composer
      end

    apply_focus_change(state, next_focus)
  end

  defp cycle_focus(state, :backward) do
    users_visible? = Renderer.users_pane_visible?(state.viewport_width)

    prev_focus =
      case state.focus do
        :composer -> if(users_visible?, do: :users, else: :timeline)
        :users -> :timeline
        :timeline -> :rooms
        :rooms -> :composer
      end

    apply_focus_change(state, prev_focus)
  end

  defp apply_focus_change(%{messages: []} = state, :timeline) do
    %{state | focus: :timeline, selected_message_idx: nil}
  end

  defp apply_focus_change(state, :timeline) do
    idx = length(state.messages) - 1
    select_timeline_message(%{state | focus: :timeline}, idx)
  end

  defp apply_focus_change(state, target) do
    %{state | focus: target, selected_message_idx: nil}
  end

  defp complete_slash_command(state, matches) do
    idx = min(state.autocomplete_idx, length(matches) - 1)
    cmd = Enum.at(matches, idx) || hd(matches)
    completed = "/#{cmd.name} "
    :ok = ExRatatui.text_input_set_value(state.input, completed)

    %{state | input_value: completed, autocomplete_idx: 0, autocomplete_dismissed: false}
  end

  defp complete_mention(state, ctx, candidates) do
    idx = min(state.autocomplete_idx, max(length(candidates) - 1, 0))
    candidate = Enum.at(candidates, idx) || hd(candidates)

    {new_val, new_cursor} =
      Autocomplete.apply_mention_completion(state.input_value, ctx, candidate)

    set_input_with_cursor(state.input, new_val, new_cursor)
    %{state | input_value: new_val, autocomplete_idx: 0, autocomplete_dismissed: false}
  end

  defp set_input_with_cursor(input_ref, value, cursor_cp) do
    :ok = ExRatatui.text_input_set_value(input_ref, value)
    total_cps = length(String.to_charlist(value))
    steps_left = max(total_cps - cursor_cp, 0)

    if steps_left > 0 do
      Enum.each(1..steps_left, fn _ ->
        :ok = ExRatatui.text_input_handle_key(input_ref, "left")
      end)
    end
  end

  defp handle_autocomplete_key("up", _items, state) do
    %{state | autocomplete_idx: max(state.autocomplete_idx - 1, 0)}
  end

  defp handle_autocomplete_key("down", items, state) do
    %{state | autocomplete_idx: min(state.autocomplete_idx + 1, max(length(items) - 1, 0))}
  end

  defp handle_autocomplete_key("esc", _items, state) do
    %{state | autocomplete_dismissed: true}
  end

  defp handle_focused_key(%Key{modifiers: mods} = key, %{focus: focus} = state)
       when focus in [:rooms, :users, :timeline] do
    if is_list(mods) and ("ctrl" in mods or "alt" in mods) do
      {:noreply, state}
    else
      dispatch_pane_key(focus, key.code, state)
    end
  end

  defp handle_focused_key(%Key{} = key, %{focus: :composer} = state) do
    case Autocomplete.match(state, Commands.commands()) do
      {:slash, matches} when key.code in ["up", "down", "esc"] ->
        {:noreply, handle_autocomplete_key(key.code, matches, state)}

      {:mention, _ctx, candidates} when key.code in ["up", "down", "esc"] ->
        {:noreply, handle_autocomplete_key(key.code, candidates, state)}

      {:mention, ctx, candidates} when key.code == "enter" ->
        handle_mention_enter(key, ctx, candidates, state)

      _ ->
        handle_composer_key(key, state)
    end
  end

  defp handle_mention_enter(key, ctx, candidates, state) do
    idx = min(state.autocomplete_idx, max(length(candidates) - 1, 0))
    selected = Enum.at(candidates, idx) || hd(candidates)

    if String.downcase(selected.username) == ctx.query do
      handle_composer_key(key, state)
    else
      {:noreply, complete_mention(state, ctx, candidates)}
    end
  end

  defp dispatch_pane_key(:rooms, code, state), do: handle_rooms_key(code, state)
  defp dispatch_pane_key(:users, code, state), do: handle_users_key(code, state)
  defp dispatch_pane_key(:timeline, code, state), do: handle_timeline_key(code, state)

  defp handle_rooms_key(code, state) when code in ["up", "k"] do
    {:noreply, %{state | selected_room_idx: max(state.selected_room_idx - 1, 0)}}
  end

  defp handle_rooms_key(code, state) when code in ["down", "j"] do
    max_idx = max(length(state.rooms) - 1, 0)
    {:noreply, %{state | selected_room_idx: min(state.selected_room_idx + 1, max_idx)}}
  end

  defp handle_rooms_key("enter", state) do
    case Enum.at(state.rooms, state.selected_room_idx) do
      nil -> {:noreply, %{state | focus: :composer}}
      entry -> {:noreply, state |> Rooms.switch_room(entry.id) |> Map.put(:focus, :composer)}
    end
  end

  defp handle_rooms_key("esc", state), do: {:noreply, %{state | focus: :composer}}
  defp handle_rooms_key(_code, state), do: {:noreply, state}

  defp handle_users_key(code, state) when code in ["up", "k"] do
    {:noreply, %{state | selected_user_idx: max(state.selected_user_idx - 1, 0)}}
  end

  defp handle_users_key(code, state) when code in ["down", "j"] do
    max_idx = max(length(state.online_users) - 1, 0)
    {:noreply, %{state | selected_user_idx: min(state.selected_user_idx + 1, max_idx)}}
  end

  defp handle_users_key("enter", state) do
    {:noreply, state |> Rooms.open_selected_user_dm() |> Map.put(:focus, :composer)}
  end

  defp handle_users_key("esc", state), do: {:noreply, %{state | focus: :composer}}
  defp handle_users_key(_code, state), do: {:noreply, state}

  defp handle_timeline_key("esc", state) do
    {:noreply, %{state | focus: :composer, selected_message_idx: nil}}
  end

  defp handle_timeline_key("page_up", state), do: Rooms.handle_page_up(state)
  defp handle_timeline_key("page_down", state), do: Rooms.handle_page_down(state)
  defp handle_timeline_key(_code, %{messages: []} = state), do: {:noreply, state}

  defp handle_timeline_key(code, state) when code in ["down", "j"] do
    last_idx = length(state.messages) - 1
    cur = state.selected_message_idx || last_idx
    {:noreply, select_timeline_message(state, min(cur + 1, last_idx))}
  end

  defp handle_timeline_key(code, state) when code in ["up", "k"] do
    cur = state.selected_message_idx || length(state.messages) - 1
    {:noreply, move_timeline_up(state, cur)}
  end

  defp handle_timeline_key("r", state) do
    case selected_timeline_message(state) do
      nil -> {:noreply, state}
      msg -> {:noreply, Rooms.enter_reply_mode(state, msg)}
    end
  end

  defp handle_timeline_key("e", state) do
    case selected_timeline_message(state) do
      nil -> {:noreply, state}
      msg -> Rooms.toggle_reaction_on_message(state, msg, "👍")
    end
  end

  defp handle_timeline_key(digit, state) when is_map_key(@quick_reaction_keys, digit) do
    emoji_idx = Map.fetch!(@quick_reaction_keys, digit)
    emoji = Enum.at(Emojis.quick_reactions(), emoji_idx)

    case {selected_timeline_message(state), emoji} do
      {%Message{} = msg, raw} when is_binary(raw) ->
        Rooms.toggle_reaction_on_message(state, msg, raw)

      _ ->
        {:noreply, state}
    end
  end

  defp handle_timeline_key(code, state) when code in ["v", "enter"] do
    case selected_timeline_message(state) do
      nil -> {:noreply, state}
      msg -> {:noreply, Media.open_lightbox(state, msg)}
    end
  end

  defp handle_timeline_key("d", state) do
    case selected_timeline_message(state) do
      nil -> {:noreply, state}
      msg -> Rooms.delete_target_message(state, msg)
    end
  end

  defp handle_timeline_key(_code, state), do: {:noreply, state}

  defp move_timeline_up(state, 0) when state.has_more_messages do
    old_len = length(state.messages)
    loaded = Rooms.load_older_messages(state)
    added = length(loaded.messages) - old_len
    next_idx = if added > 0, do: added - 1, else: 0
    select_timeline_message(loaded, next_idx)
  end

  defp move_timeline_up(state, cur) do
    select_timeline_message(state, max(cur - 1, 0))
  end

  defp select_timeline_message(state, idx) do
    next_state = %{state | selected_message_idx: idx}

    timeline_rect =
      Renderer.timeline_rect_for_frame(next_state, state.viewport_width, state.viewport_height)

    scroll_back = Timeline.compute_scroll_back_for_message(next_state, idx, timeline_rect)
    unread_below_ids = if scroll_back == 0, do: MapSet.new(), else: state.unread_below_ids
    msg = Enum.at(next_state.messages, idx)

    {cache, pending} =
      if msg do
        Media.prefetch_and_queue(state.image_cache, state.pending_image_ids, [msg], next_state)
      else
        {state.image_cache, state.pending_image_ids}
      end

    %{
      next_state
      | scroll_back: scroll_back,
        unread_below_ids: unread_below_ids,
        unread_below_count: MapSet.size(unread_below_ids),
        image_cache: cache,
        pending_image_ids: pending
    }
  end

  defp selected_timeline_message(%{messages: messages, selected_message_idx: idx})
       when is_integer(idx) and idx >= 0 do
    Enum.at(messages, idx)
  end

  defp selected_timeline_message(_state), do: nil

  defp handle_composer_key(%Key{code: "esc"}, %{reply_to: %{}} = state) do
    {:noreply, %{state | reply_to: nil, notice: "Reply cancelled."}}
  end

  defp handle_composer_key(%Key{code: "page_up"}, state), do: Rooms.handle_page_up(state)
  defp handle_composer_key(%Key{code: "page_down"}, state), do: Rooms.handle_page_down(state)
  defp handle_composer_key(%Key{code: "enter"}, state), do: submit_composer(state)

  defp handle_composer_key(%Key{code: code}, state)
       when code in ["backspace", "delete", "left", "right", "home", "end"] do
    :ok = ExRatatui.text_input_handle_key(state.input, code)
    {:noreply, sync_input(state)}
  end

  defp handle_composer_key(%Key{code: code, modifiers: mods}, state) do
    handle_composer_char(code, mods, state)
  end

  defp handle_composer_char(code, modifiers, state) do
    within_limits? =
      String.length(state.input_value) < @max_composer_chars and
        byte_size(state.input_value) + byte_size(code) <= @max_composer_bytes

    if printable_key?(code, modifiers) and within_limits? do
      :ok = ExRatatui.text_input_handle_key(state.input, code)
      {:noreply, state |> sync_input() |> maybe_broadcast_typing()}
    else
      {:noreply, state}
    end
  end

  defp sync_input(state) do
    new_val = ExRatatui.text_input_get_value(state.input)

    if new_val != state.input_value do
      %{state | input_value: new_val, autocomplete_idx: 0, autocomplete_dismissed: false}
    else
      %{state | autocomplete_idx: 0}
    end
  end

  defp maybe_broadcast_typing(%{active_room_id: nil} = state), do: state

  defp maybe_broadcast_typing(state) do
    current_val = state.input_value
    now_ms = System.monotonic_time(:millisecond)

    should_send? =
      not String.starts_with?(current_val, "/") and
        (is_nil(state.last_typing_sent_at) or
           now_ms - state.last_typing_sent_at >= @typing_throttle_ms)

    if should_send? do
      :ok = Chat.broadcast_typing(state.scope, state.active_room_id)
      %{state | last_typing_sent_at: now_ms}
    else
      state
    end
  end

  defp printable_key?(code, modifiers) when is_binary(code) and is_list(modifiers) do
    Enum.all?(modifiers, &(&1 == "shift")) and TextWrap.safe_printable_key?(code)
  end

  defp printable_key?(_, _), do: false

  defp submit_composer(state) do
    raw = ExRatatui.text_input_get_value(state.input)
    :ok = ExRatatui.text_input_set_value(state.input, "")
    state = %{state | input_value: "", autocomplete_idx: 0, autocomplete_dismissed: false}
    text = String.trim(raw)

    cond do
      text == "" ->
        {:noreply, state}

      String.starts_with?(text, "/") ->
        CommandHandlers.run(text, state)

      is_binary(state.active_room_id) ->
        Rooms.send_active_message(state, text)

      true ->
        {:noreply, %{state | notice: "Select a room before sending a message."}}
    end
  end
end
