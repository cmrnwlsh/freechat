defmodule Freechat.TUI.ChatApp.Rooms do
  @moduledoc """
  Room loading, switching, message lifecycle, pagination, message actions, and
  viewport/scroll state transitions for `Freechat.TUI.ChatApp`.
  """

  alias Freechat.Chat
  alias Freechat.Chat.Message
  alias Freechat.TUI.ChatApp.{Media, Notifications, ProfileSync}
  alias Freechat.TUI.{ImageCache, MessageTags, Renderer, TextWrap, Timeline}

  @page_limit 50

  @doc """
  Loads the latest page of messages for `room_id` without marking it read.
  """
  def load_page_without_marking(_scope, nil), do: {[], false, nil}

  def load_page_without_marking(scope, room_id) do
    case Chat.list_messages_page(scope, room_id, limit: @page_limit) do
      {:ok, %{messages: msgs, has_more?: has_more?, last_read_at: last_read_at}} ->
        {msgs, has_more?, last_read_at}

      {:error, _reason} ->
        {[], false, nil}
    end
  end

  @doc """
  Loads the member list for `room_id`, returning `[]` when unavailable.
  """
  def load_room_members(_scope, nil), do: []

  def load_room_members(scope, room_id) do
    case Chat.list_room_members(scope, room_id) do
      {:ok, members} -> members
      {:error, _reason} -> []
    end
  end

  @doc """
  Returns true if any message in `messages` is unread relative to `last_read_at`.
  """
  def has_unread_messages?(messages, user_id, last_read_at) do
    Enum.any?(messages, &Timeline.unread_message?(&1, user_id, last_read_at))
  end

  @doc """
  Resolves the active room struct from a sidebar room list and index.
  """
  def room_from_sidebar(rooms, idx, fallback_entry) do
    case Enum.at(rooms, idx) do
      %{room: room} -> room
      _ -> fallback_entry && fallback_entry.room
    end
  end

  @doc """
  Switches the active room subscription, resets image cache, loads history, and
  seeds profile versions.
  """
  def switch_room(state, new_room_id) do
    :ok = Chat.switch_room_subscription(state.active_room_id, new_room_id)
    {messages, has_more?, last_read_at} = load_page_without_marking(state.scope, new_room_id)
    unread_divider_active? = has_unread_messages?(messages, state.user.id, last_read_at)

    if is_binary(new_room_id), do: _ = Chat.mark_room_read(state.scope, new_room_id)
    rooms = Chat.list_sidebar_rooms(state.scope)
    idx = Enum.find_index(rooms, &(&1.id == new_room_id)) || 0
    active_entry = Enum.at(rooms, idx)
    room_members = load_room_members(state.scope, new_room_id)
    proto = Timeline.effective_image_protocol(state)

    image_cache =
      state.image_cache
      |> ImageCache.reset()
      |> ImageCache.prefetch_messages(messages, state.scope, protocol: proto)

    %{
      state
      | rooms: rooms,
        active_room_id: new_room_id,
        active_room: active_entry && active_entry.room,
        room_members: room_members,
        messages: messages,
        message_tags: MessageTags.new(messages),
        has_more_messages: has_more?,
        selected_room_idx: idx,
        selected_message_idx: nil,
        reply_to: nil,
        popup: Media.maybe_close_image_popup(state.popup),
        typing_users: %{},
        scroll_back: 0,
        unread_watermark: last_read_at,
        unread_divider_active?: unread_divider_active?,
        unread_below_ids: MapSet.new(),
        unread_below_count: 0,
        activity_bell_ts: Map.delete(state.activity_bell_ts, new_room_id),
        image_cache: image_cache,
        pending_image_ids: []
    }
    |> ProfileSync.seed_rooms(rooms)
    |> ProfileSync.seed_members(room_members)
    |> ProfileSync.seed_messages(messages)
    |> Notifications.maybe_emit_osc_title()
  end

  @doc """
  Clears all active-room state and resets the image cache.
  """
  def clear_active_room(state) do
    %{
      state
      | active_room_id: nil,
        active_room: nil,
        room_members: [],
        messages: [],
        message_tags: MessageTags.new(),
        selected_message_idx: nil,
        reply_to: nil,
        popup: Media.maybe_close_image_popup(state.popup),
        scroll_back: 0,
        unread_below_ids: MapSet.new(),
        unread_below_count: 0,
        unread_watermark: nil,
        unread_divider_active?: false,
        activity_bell_ts: %{},
        image_cache: ImageCache.reset(state.image_cache),
        pending_image_ids: []
    }
    |> Notifications.maybe_emit_osc_title()
  end

  @doc """
  Handles `{:room_removed, room_id}`, switching to a fallback room or clearing state.
  """
  def handle_room_removed(state, rooms, room_id) do
    state = %{state | activity_bell_ts: Map.delete(state.activity_bell_ts, room_id)}

    if state.active_room_id == room_id do
      fallback_id = List.first(rooms) && List.first(rooms).id

      if fallback_id do
        switch_room(Notifications.put_rooms(state, rooms), fallback_id)
      else
        clear_active_room(Notifications.put_rooms(state, rooms))
      end
    else
      state |> Notifications.put_rooms(rooms) |> Notifications.maybe_emit_osc_title()
    end
  end

  @doc """
  Prepends an older page of messages into the active room timeline.
  """
  def load_older_messages(%{has_more_messages: false} = state) do
    %{state | notice: "Reached start of room history."}
  end

  def load_older_messages(%{messages: []} = state), do: state

  def load_older_messages(%{messages: [oldest | _]} = state) do
    case Chat.list_messages_page(state.scope, state.active_room_id,
           limit: @page_limit,
           before_id: oldest.id,
           before_inserted_at: oldest.inserted_at
         ) do
      {:ok, %{messages: older, has_more?: has_more?}} ->
        tags = MessageTags.assign_many(state.message_tags, older)
        cache = Media.maybe_prefetch_older(state.image_cache, older, state)
        selected_idx = shift_selected_message(state.selected_message_idx, length(older))

        %{
          state
          | messages: older ++ state.messages,
            message_tags: tags,
            image_cache: cache,
            selected_message_idx: selected_idx,
            has_more_messages: has_more?,
            notice: "Loaded #{length(older)} older message(s)."
        }
        |> ProfileSync.seed_messages(older)

      {:error, reason} ->
        %{state | notice: "Could not load older messages: #{inspect(reason)}"}
    end
  end

  @doc """
  Opens or creates a DM with `target` username and switches to it.
  """
  def open_dm(state, target) do
    case Chat.get_or_create_dm(state.scope, target) do
      {:ok, room} ->
        state
        |> switch_room(room.id)
        |> Map.put(:notice, "Opened DM with #{target}")

      {:error, :cannot_dm_self} ->
        %{state | notice: "Cannot open a DM with yourself."}

      {:error, :user_not_found} ->
        %{state | notice: "User #{target} not found."}
    end
  end

  @doc """
  Opens a DM with the currently selected user in the online users pane.
  """
  def open_selected_user_dm(state) do
    case Enum.at(state.online_users, state.selected_user_idx) do
      nil ->
        state

      entry ->
        if entry.user_id == state.user.id do
          %{state | notice: "Cannot open a DM with yourself."}
        else
          open_dm(state, entry.username)
        end
    end
  end

  @doc """
  Handles an incoming `{:new_message, message}` broadcast for the active room.
  """
  def handle_incoming_message(state, message) do
    if message.room_id != state.active_room_id do
      state
    else
      apply_active_room_message(state, message)
    end
  end

  @doc """
  Removes a deleted message, clears orphaned replies/lightbox, updates caches,
  and clamps scroll state.
  """
  def apply_message_deletion(state, id) do
    deleted_att_ids = Media.deleted_message_attachment_ids(state.messages, state.popup, id)
    deleted_idx = Enum.find_index(state.messages, &(&1.id == id))

    messages =
      state.messages
      |> Enum.reject(&(&1.id == id))
      |> mark_orphaned_replies(id)

    tags = MessageTags.delete(state.message_tags, id)
    rooms = Chat.list_sidebar_rooms(state.scope)
    selected_idx = adjust_selected_after_delete(messages, state.selected_message_idx, deleted_idx)
    {reply_to, reply_notice} = maybe_clear_deleted_reply(state.reply_to, id)
    {popup, popup_notice} = maybe_close_deleted_lightbox(state.popup, id)
    notice = popup_notice || reply_notice || state.notice
    unread_below_ids = MapSet.delete(state.unread_below_ids, id)
    pruned_pending = Enum.reject(state.pending_image_ids, &(&1 in deleted_att_ids))
    next_for_cache = %{state | messages: messages, popup: popup}

    {image_cache, pending_image_ids} =
      state.image_cache
      |> ImageCache.delete_many(deleted_att_ids)
      |> Media.maybe_retry_lightbox(next_for_cache)
      |> Media.drain_pending(pruned_pending, next_for_cache)

    unread_active? =
      state.unread_divider_active? and
        has_unread_messages?(messages, state.user.id, state.unread_watermark)

    state
    |> Notifications.put_rooms(rooms)
    |> Map.merge(%{
      messages: messages,
      message_tags: tags,
      image_cache: image_cache,
      pending_image_ids: pending_image_ids,
      selected_message_idx: selected_idx,
      reply_to: reply_to,
      popup: popup,
      unread_below_ids: unread_below_ids,
      unread_below_count: MapSet.size(unread_below_ids),
      unread_divider_active?: unread_active?,
      notice: notice
    })
    |> clamp_scroll_back()
    |> Notifications.maybe_emit_osc_title()
  end

  @doc """
  Sends `text` to the active room, preserving any active reply target.
  """
  def send_active_message(state, text) do
    opts = if state.reply_to, do: [reply_to_id: state.reply_to.id], else: []

    case Chat.send_message(state.scope, state.active_room_id, text, :ssh, opts) do
      {:ok, message} ->
        messages = append_unique_message(state.messages, message)
        tags = MessageTags.assign(state.message_tags, message.id)
        rooms = Chat.list_sidebar_rooms(state.scope)

        next_state =
          state
          |> Notifications.put_rooms(rooms)
          |> Map.merge(%{
            messages: messages,
            message_tags: tags,
            scroll_back: 0,
            unread_below_ids: MapSet.new(),
            unread_below_count: 0,
            reply_to: nil,
            notice: nil
          })
          |> Notifications.maybe_emit_osc_title()

        {:noreply, next_state}

      {:error, :invalid_reply_target} ->
        {:noreply,
         %{state | reply_to: nil, notice: "Reply target no longer exists in this room."}}

      {:error, :rate_limited} ->
        {:noreply, %{state | notice: "Rate limited: slow down a moment."}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Failed to send message: #{inspect(reason)}"}}
    end
  end

  @doc """
  Edits `msg` with `new_body` and refreshes matching message/reply state.
  """
  def edit_target_message(state, msg, new_body) do
    case Chat.edit_message(state.scope, msg.id, new_body) do
      {:ok, updated} ->
        messages = replace_message(state.messages, updated)
        reply_to = maybe_refresh_reply_target(state.reply_to, updated)

        {:noreply,
         %{state | messages: messages, reply_to: reply_to, notice: "Message updated."}
         |> clamp_scroll_back()}

      {:error, :forbidden} ->
        {:noreply, %{state | notice: "You can only edit your own messages."}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Edit failed: #{inspect(reason)}"}}
    end
  end

  @doc """
  Deletes `msg` and updates active room state when permitted.
  """
  def delete_target_message(state, msg) do
    case Chat.delete_message(state.scope, msg.id) do
      {:ok, %{id: id}} ->
        {:noreply, state |> apply_message_deletion(id) |> Map.put(:notice, "Message deleted.")}

      {:error, :forbidden} ->
        {:noreply, %{state | notice: "You do not have permission to delete that message."}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Delete failed: #{inspect(reason)}"}}
    end
  end

  @doc """
  Toggles `raw_emoji` reaction on `msg`.
  """
  def toggle_reaction_on_message(state, msg, raw_emoji) do
    case Chat.toggle_reaction(state.scope, msg.id, raw_emoji) do
      {:ok, updated, action} ->
        {:noreply,
         %{
           state
           | messages: replace_message(state.messages, updated),
             notice: "Reaction #{action}."
         }
         |> clamp_scroll_back()}

      {:error, :invalid_emoji} ->
        {:noreply, %{state | notice: "Invalid emoji or shortcode: #{raw_emoji}"}}

      {:error, :rate_limited} ->
        {:noreply, %{state | notice: "Rate limited: slow down a moment."}}

      {:error, :too_many_reactions} ->
        {:noreply, %{state | notice: "Maximum distinct reactions reached for that message."}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Reaction failed: #{inspect(reason)}"}}
    end
  end

  @doc """
  Activates reply mode targeting `msg` and moves focus to the composer.
  """
  def enter_reply_mode(state, msg) do
    reply_ref = build_reply_ref(msg, state.message_tags)
    tag_prefix = if reply_ref.tag, do: "##{reply_ref.tag} ", else: ""

    %{
      state
      | reply_to: reply_ref,
        focus: :composer,
        selected_message_idx: nil,
        notice: "Replying to #{tag_prefix}@#{reply_ref.author} (Esc to cancel)."
    }
  end

  @doc """
  Builds the compact reply reference map stored in `state.reply_to`.
  """
  def build_reply_ref(msg, tags) do
    author = (msg.user && msg.user.username) || "unknown"
    raw = String.trim(msg.body || "")
    preview = if raw == "", do: "[image]", else: TextWrap.sanitize_single_line(raw)

    %{
      id: msg.id,
      tag: MessageTags.tag_for(tags, msg.id),
      author_id: msg.user_id,
      author: author,
      preview: preview
    }
  end

  @doc """
  Replaces `updated` in `messages` and refreshes any nested `reply_to` copy.
  """
  def replace_message(messages, updated) do
    Enum.map(messages, &replace_or_refresh_reply(&1, updated))
  end

  @doc """
  Refreshes the composer's reply target preview if `updated` matches it.
  """
  def maybe_refresh_reply_target(%{id: id} = reply, %{id: id} = updated) do
    raw = String.trim(updated.body || "")
    preview = if raw == "", do: "[image]", else: TextWrap.sanitize_single_line(raw)
    %{reply | preview: preview}
  end

  def maybe_refresh_reply_target(reply, _updated), do: reply

  @doc """
  Resolves a command target (`{:tag, n}`, `:latest`, or `:latest_own`) to a message.
  """
  def resolve_target_message(state, {:tag, n}) do
    case MessageTags.resolve_message(state.message_tags, state.messages, n) do
      {:ok, msg} -> {:ok, msg}
      :error -> {:error, "Message ##{n} not found in this room."}
    end
  end

  def resolve_target_message(state, :latest) do
    case List.last(state.messages) do
      nil -> {:error, "No messages in this room."}
      msg -> {:ok, msg}
    end
  end

  def resolve_target_message(state, :latest_own) do
    case latest_own_message(state) do
      nil -> {:error, "No authored message found in this room."}
      msg -> {:ok, msg}
    end
  end

  @doc """
  Updates viewport dimensions, clamping focus if the users pane hides.
  """
  def update_viewport(state, w, h) when is_integer(w) and w > 0 and is_integer(h) and h > 0 do
    %{state | viewport_width: w, viewport_height: h, focus: clamp_focus_for_width(state.focus, w)}
    |> clamp_scroll_back()
  end

  def update_viewport(state, _w, _h), do: state

  @doc """
  Clamps `state.scroll_back` within valid bounds and clears unread-below at bottom.
  """
  def clamp_scroll_back(%{scroll_back: 0, unread_below_count: 0} = state), do: state

  def clamp_scroll_back(state) do
    scroll_back = state.scroll_back |> min(current_max_scroll(state)) |> max(0)
    unread_below_ids = if scroll_back == 0, do: MapSet.new(), else: state.unread_below_ids

    %{
      state
      | scroll_back: scroll_back,
        unread_below_ids: unread_below_ids,
        unread_below_count: MapSet.size(unread_below_ids)
    }
  end

  @doc """
  Computes the maximum scroll offset for the current viewport and timeline state.
  """
  def current_max_scroll(state) do
    timeline_rect =
      Renderer.timeline_rect_for_frame(state, state.viewport_width, state.viewport_height)

    Timeline.max_scroll(state, timeline_rect)
  end

  @doc """
  Scrolls the timeline upward by 5 lines, loading older history at the top.
  """
  def handle_page_up(state) do
    cur_max = current_max_scroll(state)
    desired = state.scroll_back + 5

    if state.has_more_messages and state.messages != [] and desired >= cur_max do
      loaded = load_older_messages(state)
      loaded_max = current_max_scroll(loaded)
      {:noreply, %{loaded | scroll_back: min(desired, loaded_max)}}
    else
      {:noreply, %{state | scroll_back: min(desired, cur_max)}}
    end
  end

  @doc """
  Scrolls the timeline downward by 5 lines, clearing unread-below at the bottom.
  """
  def handle_page_down(state) do
    next_scroll = max(state.scroll_back - 5, 0)
    unread_below_ids = if next_scroll == 0, do: MapSet.new(), else: state.unread_below_ids

    {:noreply,
     %{
       state
       | scroll_back: next_scroll,
         unread_below_ids: unread_below_ids,
         unread_below_count: MapSet.size(unread_below_ids)
     }}
  end

  defp apply_active_room_message(state, message) do
    already_present? = Enum.any?(state.messages, &(&1.id == message.id))

    if not already_present? and message.user_id != state.user.id do
      _ = Chat.mark_room_read(state.scope, message.room_id)
    end

    rooms = Chat.list_sidebar_rooms(state.scope)
    typing_users = Map.delete(state.typing_users, message.user_id)

    if already_present? do
      state
      |> Notifications.put_rooms(rooms)
      |> Map.put(:typing_users, typing_users)
      |> Notifications.maybe_emit_osc_title()
    else
      append_live_message(state, message, rooms, typing_users)
    end
  end

  defp append_live_message(state, message, rooms, typing_users) do
    messages = state.messages ++ [message]
    tags = MessageTags.assign(state.message_tags, message.id)

    {cache, pending} =
      Media.prefetch_and_queue(state.image_cache, state.pending_image_ids, [message], state)

    {scroll_back, unread_below_ids} =
      next_scroll_after_incoming(state, messages, message, tags, typing_users)

    state
    |> Notifications.put_rooms(rooms)
    |> Map.merge(%{
      messages: messages,
      message_tags: tags,
      image_cache: cache,
      pending_image_ids: pending,
      typing_users: typing_users,
      scroll_back: scroll_back,
      unread_below_ids: unread_below_ids,
      unread_below_count: MapSet.size(unread_below_ids)
    })
    |> ProfileSync.seed_message(message)
    |> Notifications.maybe_bell_on_active_message(message)
    |> Notifications.maybe_emit_osc_title()
  end

  defp next_scroll_after_incoming(state, messages, message, tags, typing_users) do
    if message.user_id == state.user.id or state.scroll_back == 0 do
      {0, MapSet.new()}
    else
      next_unread_ids = MapSet.put(state.unread_below_ids, message.id)

      next_state = %{
        state
        | messages: messages,
          message_tags: tags,
          typing_users: typing_users,
          unread_below_ids: next_unread_ids,
          unread_below_count: MapSet.size(next_unread_ids)
      }

      old_rect =
        Renderer.timeline_rect_for_frame(state, state.viewport_width, state.viewport_height)

      new_rect =
        Renderer.timeline_rect_for_frame(next_state, state.viewport_width, state.viewport_height)

      scroll_back = Timeline.preserve_scroll_back(state, old_rect, next_state, new_rect)
      final_ids = if scroll_back == 0, do: MapSet.new(), else: next_unread_ids
      {scroll_back, final_ids}
    end
  end

  defp mark_orphaned_replies(messages, deleted_id) do
    Enum.map(messages, fn
      %Message{reply_to_id: ^deleted_id} = msg ->
        %{msg | reply_to_id: nil, reply_to: nil, reply_to_deleted: true}

      msg ->
        msg
    end)
  end

  defp shift_selected_message(idx, added) when is_integer(idx), do: idx + added
  defp shift_selected_message(nil, _added), do: nil

  defp latest_own_message(state) do
    state.messages
    |> Enum.reverse()
    |> Enum.find(&(&1.user_id == state.user.id))
  end

  defp replace_or_refresh_reply(%Message{id: id}, %Message{id: id} = updated), do: updated

  defp replace_or_refresh_reply(
         %Message{reply_to_id: id, reply_to: %Message{} = parent} = msg,
         %Message{id: id} = updated
       ) do
    %{msg | reply_to: %{parent | body: updated.body, edited_at: updated.edited_at}}
  end

  defp replace_or_refresh_reply(msg, _updated), do: msg

  defp maybe_clear_deleted_reply(%{id: id}, id), do: {nil, "Reply target was deleted."}
  defp maybe_clear_deleted_reply(reply, _id), do: {reply, nil}

  defp maybe_close_deleted_lightbox(%{kind: :image, message_id: id}, id),
    do: {nil, "Viewed image message was deleted."}

  defp maybe_close_deleted_lightbox(popup, _id), do: {popup, nil}

  defp adjust_selected_after_delete([], _idx, _deleted_idx), do: nil
  defp adjust_selected_after_delete(_messages, nil, _deleted_idx), do: nil

  defp adjust_selected_after_delete(messages, idx, deleted_idx)
       when is_integer(idx) and is_integer(deleted_idx) and deleted_idx < idx do
    min(idx - 1, length(messages) - 1)
  end

  defp adjust_selected_after_delete(messages, idx, _deleted_idx) when is_integer(idx) do
    min(idx, length(messages) - 1)
  end

  defp clamp_focus_for_width(:users, width) do
    if Renderer.users_pane_visible?(width), do: :users, else: :composer
  end

  defp clamp_focus_for_width(focus, _width), do: focus

  defp append_unique_message(messages, message) do
    if Enum.any?(messages, &(&1.id == message.id)) do
      messages
    else
      messages ++ [message]
    end
  end
end
