defmodule Freechat.TUI.ChatApp do
  @moduledoc """
  Interactive SSH Terminal UI built with `ExRatatui.App` sharing `Freechat.Chat`,
  `Freechat.Accounts`, `Phoenix.PubSub`, and `FreechatWeb.Presence` with the web UI.
  """

  use ExRatatui.App

  alias ExRatatui.Event.{Key, Paste, Resize}
  alias Freechat.Accounts
  alias Freechat.Accounts.{Scope, User}
  alias Freechat.Chat
  alias Freechat.Chat.{Emojis, Message}

  alias Freechat.TUI.{
    Autocomplete,
    Commands,
    ImageCache,
    MessageTags,
    Renderer,
    TextWrap,
    Timeline
  }

  alias FreechatWeb.Presence

  @type focus_pane :: :composer | :rooms | :timeline | :users

  @page_limit 50
  @typing_throttle_ms 2_000
  @typing_ttl_ms 4_000
  @default_bell_cooldown_ms 1_500
  @max_belled_message_ids 32
  @max_composer_chars 4_000
  @max_composer_bytes 16_384
  @default_font_size {10, 20}
  @concrete_protocols [:halfblocks, :kitty, :sixel, :iterm2]
  @quick_reaction_keys %{"1" => 0, "2" => 1, "3" => 2, "4" => 3, "5" => 4, "6" => 5}

  @doc """
  Returns the effective image rendering protocol for `state`.
  """
  @spec effective_image_protocol(map()) :: :off | :halfblocks | :kitty | :sixel | :iterm2
  def effective_image_protocol(state), do: Timeline.effective_image_protocol(state)

  @impl true
  def mount(opts) do
    case resolve_user(opts) do
      {:ok, user} ->
        {:ok, build_initial_state(user, opts)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def render(state, frame) do
    Renderer.render_frame(state, frame, Commands.commands())
  end

  @impl true
  def handle_event(%Key{code: code, kind: kind, modifiers: mods}, state)
      when kind in ["press", "repeat"] and code in ["c", "q"] and is_list(mods) do
    if "ctrl" in mods do
      {:stop, state}
    else
      route_key_event(%Key{code: code, kind: kind, modifiers: mods}, state)
    end
  end

  def handle_event(%Resize{width: w, height: h}, state) do
    {:noreply, update_viewport(state, w, h)}
  end

  def handle_event(%Key{kind: kind} = key, state) when kind in ["press", "repeat"] do
    route_key_event(key, state)
  end

  def handle_event(%Paste{content: content}, %{popup: nil, focus: :composer} = state)
      when is_binary(content) do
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

  def handle_event(_event, state), do: {:noreply, state}

  @impl true
  def handle_info({:new_message, message}, state) do
    {:noreply, handle_incoming_message(state, message)}
  end

  def handle_info({:reactions_updated, %{room_id: room_id, message: updated}}, state) do
    if room_id == state.active_room_id do
      {:noreply,
       %{state | messages: replace_message(state.messages, updated)}
       |> seed_message_version(updated)
       |> clamp_scroll_back()}
    else
      {:noreply, state}
    end
  end

  def handle_info({:message_updated, message}, state) do
    if message.room_id == state.active_room_id do
      messages = replace_message(state.messages, message)
      reply_to = maybe_refresh_reply_target(state.reply_to, message)

      {:noreply,
       %{state | messages: messages, reply_to: reply_to}
       |> seed_message_version(message)
       |> clamp_scroll_back()}
    else
      {:noreply, state}
    end
  end

  def handle_info({:message_deleted, %{id: id, room_id: room_id}}, state) do
    if room_id == state.active_room_id do
      {:noreply, apply_message_deletion(state, id)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:user_typing, %{room_id: room_id, user_id: uid, username: uname}}, state) do
    if room_id == state.active_room_id and uid != state.user.id do
      Process.send_after(self(), {:clear_typing, uid}, @typing_ttl_ms)

      typing =
        Map.put(state.typing_users, uid, %{
          username: uname,
          at: System.monotonic_time(:millisecond)
        })

      {:noreply, %{state | typing_users: typing}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:clear_typing, uid}, state) do
    now_ms = System.monotonic_time(:millisecond)

    typing =
      case Map.get(state.typing_users, uid) do
        %{at: at} when now_ms - at >= @typing_ttl_ms - 100 ->
          Map.delete(state.typing_users, uid)

        _ ->
          state.typing_users
      end

    {:noreply, %{state | typing_users: typing} |> clamp_scroll_back()}
  end

  def handle_info({:room_activity, room_id, inserted_at}, state) do
    {:noreply, handle_room_activity(state, room_id, inserted_at)}
  end

  def handle_info({:room_unread_updated, room_id}, state) when is_binary(room_id) do
    rooms = Chat.list_sidebar_rooms(state.scope)

    activity_bell_ts =
      if room_unread_count(rooms, room_id) == 0 do
        Map.delete(state.activity_bell_ts, room_id)
      else
        state.activity_bell_ts
      end

    {:noreply,
     state
     |> put_rooms(rooms)
     |> Map.put(:activity_bell_ts, activity_bell_ts)
     |> maybe_emit_osc_title()}
  end

  def handle_info({:user_notification, payload}, state) when is_map(payload) do
    {:noreply, handle_user_notification(state, payload)}
  end

  def handle_info(
        {:user_profile_updated, %User{id: id, username: username} = updated_user},
        state
      )
      when is_binary(id) and is_binary(username) do
    {:noreply, apply_user_profile_update(state, updated_user)}
  end

  def handle_info({:room_members_updated, room_id}, state) do
    if room_id == state.active_room_id do
      members = load_room_members(state.scope, room_id)

      {:noreply,
       %{state | room_members: members}
       |> seed_members_versions(members)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:image_cache_result, attachment_id, generation, result}, state) do
    {cache, pending} = apply_image_cache_result(state, attachment_id, generation, result)
    {:noreply, %{state | image_cache: cache, pending_image_ids: pending}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    {cache, pending} = apply_image_cache_down(state, ref, reason)
    {:noreply, %{state | image_cache: cache, pending_image_ids: pending}}
  end

  def handle_info({:ssh_font_size, font_size}, state) do
    next_font = normalize_font_size(font_size)

    if next_font == state.font_size do
      {:noreply, state}
    else
      {:noreply, %{state | font_size: next_font} |> clamp_scroll_back()}
    end
  end

  def handle_info({:ex_ratatui_resize, width, height}, state) do
    {:noreply, update_viewport(state, width, height)}
  end

  def handle_info({:room_added, _room}, state) do
    rooms = Chat.list_sidebar_rooms(state.scope)

    {:noreply,
     state
     |> put_rooms(rooms)
     |> seed_rooms_versions(rooms)
     |> maybe_emit_osc_title()}
  end

  def handle_info({:room_removed, room_id}, state) do
    rooms = Chat.list_sidebar_rooms(state.scope)
    {:noreply, handle_room_removed(state, rooms, room_id)}
  end

  def handle_info({:room_updated, room}, state) do
    rooms = Chat.list_sidebar_rooms(state.scope)
    active_room = if state.active_room_id == room.id, do: room, else: state.active_room

    state =
      state
      |> put_rooms(rooms)
      |> Map.put(:active_room, active_room)
      |> maybe_emit_osc_title()

    {:noreply, state}
  end

  def handle_info({:public_room_created, room}, state) do
    {:noreply,
     %{state | notice: "New public channel ##{room.name} created — use /join ##{room.name}"}}
  end

  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, state) do
    online = Presence.list_online_users()
    max_idx = max(length(online) - 1, 0)

    {:noreply,
     %{
       state
       | online_users: online,
         selected_user_idx: min(state.selected_user_idx, max_idx)
     }}
  end

  def handle_info({:disconnect_ssh_sessions, user_id}, %{user: %{id: user_id}} = state) do
    {:stop, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{image_cache: %ImageCache{} = image_cache}) do
    _ = ImageCache.cancel_in_flight(image_cache)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  ## Mount & room loading

  defp build_initial_state(user, opts) do
    scope = Scope.for_user(user)
    :ok = Chat.ensure_user_default_memberships(scope)
    initial_rooms = Chat.list_sidebar_rooms(scope)
    active_entry = List.first(initial_rooms)
    active_room_id = active_entry && active_entry.id

    {messages, has_more?, last_read_at} = load_page_without_marking(scope, active_room_id)
    unread_divider_active? = has_unread_messages?(messages, user.id, last_read_at)

    if is_binary(active_room_id), do: _ = Chat.mark_room_read(scope, active_room_id)
    rooms = Chat.list_sidebar_rooms(scope)
    active_idx = Enum.find_index(rooms, &(&1.id == active_room_id)) || 0
    active_room = room_from_sidebar(rooms, active_idx, active_entry)
    room_members = load_room_members(scope, active_room_id)

    subscribe_all(scope, active_room_id)
    track_presence(user)

    detected_proto =
      normalize_concrete_protocol(Keyword.get(opts, :initial_image_protocol, :halfblocks))

    font_size = normalize_font_size(Keyword.get(opts, :initial_font_size, @default_font_size))
    {vw, vh} = resolve_viewport(opts)

    image_cache =
      ImageCache.new()
      |> ImageCache.prefetch_messages(messages, scope, protocol: detected_proto)

    %{
      user: user,
      scope: scope,
      rooms: rooms,
      active_room_id: active_room_id,
      active_room: active_room,
      room_members: room_members,
      messages: messages,
      message_tags: MessageTags.new(messages),
      has_more_messages: has_more?,
      online_users: Presence.list_online_users(),
      input: ExRatatui.text_input_new(),
      input_value: "",
      focus: :composer,
      selected_room_idx: active_idx,
      selected_user_idx: 0,
      selected_message_idx: nil,
      reply_to: nil,
      scroll_back: 0,
      unread_watermark: last_read_at,
      unread_divider_active?: unread_divider_active?,
      unread_below_ids: MapSet.new(),
      unread_below_count: 0,
      typing_users: %{},
      last_typing_sent_at: nil,
      notice: "Welcome to Freechat SSH! Type /help or press F1 for commands.",
      popup: nil,
      autocomplete_idx: 0,
      autocomplete_dismissed: false,
      bell_mode: user.ssh_bell_mode || :mentions,
      bell_fn: Keyword.get(opts, :bell_fn, fn -> :ok end),
      bell_cooldown_ms:
        normalize_non_neg_int(Keyword.get(opts, :bell_cooldown_ms), @default_bell_cooldown_ms),
      last_bell_at: nil,
      belled_message_ids: [],
      activity_bell_ts: %{},
      osc_title_fn: Keyword.get(opts, :osc_title_fn, fn _ -> :ok end),
      last_osc_title: nil,
      set_image_protocol_fn: Keyword.get(opts, :set_image_protocol_fn, fn _ -> :ok end),
      detected_image_protocol: detected_proto,
      image_protocol_mode: :auto,
      font_size: font_size,
      image_cache: image_cache,
      pending_image_ids: [],
      user_profile_versions: initial_profile_versions(user, rooms, room_members, messages),
      viewport_width: vw,
      viewport_height: vh
    }
    |> maybe_emit_osc_title()
  end

  defp subscribe_all(scope, active_room_id) do
    :ok = Chat.subscribe_user(scope, active_room_id)
    :ok = Phoenix.PubSub.subscribe(Freechat.PubSub, Presence.topic())
    :ok = Phoenix.PubSub.subscribe(Freechat.PubSub, Accounts.profiles_topic())
  end

  defp track_presence(user) do
    case Presence.track_session(self(), user, :ssh) do
      {:ok, _ref} -> :ok
      {:error, {:already_tracked, _, _, _}} -> _ = Presence.update_session(self(), user, :ssh)
      {:error, _reason} -> :ok
    end
  end

  defp load_page_without_marking(_scope, nil), do: {[], false, nil}

  defp load_page_without_marking(scope, room_id) do
    case Chat.list_messages_page(scope, room_id, limit: @page_limit) do
      {:ok, %{messages: msgs, has_more?: has_more?, last_read_at: last_read_at}} ->
        {msgs, has_more?, last_read_at}

      {:error, _reason} ->
        {[], false, nil}
    end
  end

  defp load_room_members(_scope, nil), do: []

  defp load_room_members(scope, room_id) do
    case Chat.list_room_members(scope, room_id) do
      {:ok, members} -> members
      {:error, _reason} -> []
    end
  end

  defp has_unread_messages?(messages, user_id, last_read_at) do
    Enum.any?(messages, &Timeline.unread_message?(&1, user_id, last_read_at))
  end

  defp room_from_sidebar(rooms, idx, fallback_entry) do
    case Enum.at(rooms, idx) do
      %{room: room} -> room
      _ -> fallback_entry && fallback_entry.room
    end
  end

  defp resolve_user(opts) do
    case Keyword.get(opts, :user) do
      %User{} = user ->
        {:ok, user}

      _ ->
        username = opts |> Keyword.get(:ssh_user, "") |> to_string()

        case Accounts.get_user_by_username(username) do
          %User{} = user -> {:ok, user}
          nil -> {:error, :unknown_user}
        end
    end
  end

  defp resolve_viewport(opts) do
    case {Keyword.get(opts, :width), Keyword.get(opts, :height), Keyword.get(opts, :test_mode)} do
      {w, h, _} when is_integer(w) and w > 0 and is_integer(h) and h > 0 -> {w, h}
      {_, _, {w, h}} when is_integer(w) and w > 0 and is_integer(h) and h > 0 -> {w, h}
      _ -> {100, 30}
    end
  end

  defp update_viewport(state, w, h) when is_integer(w) and w > 0 and is_integer(h) and h > 0 do
    %{state | viewport_width: w, viewport_height: h, focus: clamp_focus_for_width(state.focus, w)}
    |> clamp_scroll_back()
  end

  defp update_viewport(state, _w, _h), do: state

  defp clamp_focus_for_width(:users, width) do
    if Renderer.users_pane_visible?(width), do: :users, else: :composer
  end

  defp clamp_focus_for_width(focus, _width), do: focus

  ## Incoming PubSub & Notifications

  defp handle_incoming_message(state, message) do
    if message.room_id != state.active_room_id do
      state
    else
      apply_active_room_message(state, message)
    end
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
      |> put_rooms(rooms)
      |> Map.put(:typing_users, typing_users)
      |> maybe_emit_osc_title()
    else
      append_live_message(state, message, rooms, typing_users)
    end
  end

  defp append_live_message(state, message, rooms, typing_users) do
    messages = state.messages ++ [message]
    tags = MessageTags.assign(state.message_tags, message.id)

    {cache, pending} =
      prefetch_and_queue_attachments(state.image_cache, state.pending_image_ids, [message], state)

    {scroll_back, unread_below_ids} =
      next_scroll_after_incoming(state, messages, message, tags, typing_users)

    state
    |> put_rooms(rooms)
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
    |> seed_message_version(message)
    |> maybe_bell_on_active_message(message)
    |> maybe_emit_osc_title()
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

  defp maybe_bell_on_active_message(state, message) do
    if state.bell_mode == :all and message.user_id != state.user.id and
         not already_belled?(state, message.id) do
      state
      |> maybe_ring_bell()
      |> record_belled_message(message.id)
    else
      state
    end
  end

  defp handle_room_activity(state, room_id, inserted_at) do
    old_unread = room_unread_count(state.rooms, room_id)
    new_rooms = Chat.list_sidebar_rooms(state.scope)
    new_unread = room_unread_count(new_rooms, room_id)

    state =
      if state.bell_mode == :all and room_id != state.active_room_id do
        apply_inactive_activity_bell(state, room_id, inserted_at, old_unread, new_unread)
      else
        state
      end

    state
    |> put_rooms(new_rooms)
    |> maybe_emit_osc_title()
  end

  defp apply_inactive_activity_bell(state, room_id, inserted_at, old_unread, new_unread)
       when new_unread > old_unread do
    state
    |> maybe_ring_bell()
    |> Map.put(:activity_bell_ts, Map.put(state.activity_bell_ts, room_id, inserted_at))
  end

  defp apply_inactive_activity_bell(state, room_id, _inserted_at, _old_unread, _new_unread) do
    %{state | activity_bell_ts: Map.delete(state.activity_bell_ts, room_id)}
  end

  defp handle_user_notification(%{bell_mode: :off} = state, _payload), do: state

  defp handle_user_notification(state, payload) do
    sender_id = Map.get(payload, :sender_id)
    message_id = Map.get(payload, :message_id)
    room_id = Map.get(payload, :room_id)

    cond do
      sender_id == state.user.id ->
        state

      state.bell_mode == :mentions ->
        maybe_ring_bell(state)

      state.bell_mode == :all ->
        handle_all_mode_notification(state, room_id, message_id)

      true ->
        state
    end
  end

  defp handle_all_mode_notification(state, room_id, message_id) do
    cond do
      already_belled?(state, message_id) ->
        state

      room_id == state.active_room_id ->
        state
        |> maybe_ring_bell()
        |> record_belled_message(message_id)

      true ->
        handle_inactive_all_mode_notification(state, room_id, message_id)
    end
  end

  defp handle_inactive_all_mode_notification(state, room_id, message_id) do
    old_unread = room_unread_count(state.rooms, room_id)
    new_rooms = Chat.list_sidebar_rooms(state.scope)
    room_entry = Enum.find(new_rooms, &(&1.id == room_id))
    last_ts = Map.get(state.activity_bell_ts, room_id)

    state =
      state
      |> put_rooms(new_rooms)
      |> Map.put(:activity_bell_ts, Map.delete(state.activity_bell_ts, room_id))
      |> maybe_emit_osc_title()

    if already_rang_via_activity?(room_entry, old_unread, last_ts) do
      record_belled_message(state, message_id)
    else
      state
      |> maybe_ring_bell()
      |> record_belled_message(message_id)
    end
  end

  defp already_rang_via_activity?(
         %{unread_count: unread, latest_message_at: latest_at},
         old_unread,
         last_ts
       )
       when is_integer(unread) and unread > 0 and unread <= old_unread and not is_nil(last_ts) do
    same_timestamp?(latest_at, last_ts)
  end

  defp already_rang_via_activity?(_room_entry, _old_unread, _last_ts), do: false

  defp same_timestamp?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq

  defp same_timestamp?(%NaiveDateTime{} = a, %NaiveDateTime{} = b),
    do: NaiveDateTime.compare(a, b) == :eq

  defp same_timestamp?(_a, _b), do: false

  defp record_belled_message(state, message_id) when is_binary(message_id) do
    ids =
      [message_id | Enum.reject(state.belled_message_ids, &(&1 == message_id))]
      |> Enum.take(@max_belled_message_ids)

    %{state | belled_message_ids: ids}
  end

  defp record_belled_message(state, _message_id), do: state

  defp already_belled?(state, message_id) when is_binary(message_id) do
    message_id in state.belled_message_ids
  end

  defp already_belled?(_state, _message_id), do: false

  defp maybe_ring_bell(%{bell_mode: :off} = state), do: state

  defp maybe_ring_bell(state) do
    now = System.monotonic_time(:millisecond)

    if is_nil(state.last_bell_at) or now - state.last_bell_at >= state.bell_cooldown_ms do
      _ = state.bell_fn.()
      %{state | last_bell_at: now}
    else
      state
    end
  end

  defp maybe_emit_osc_title(state) do
    total_unread = Enum.reduce(state.rooms, 0, &(&2 + Map.get(&1, :unread_count, 0)))
    label = current_room_label(state)

    raw_title =
      if total_unread > 0 do
        "(#{total_unread}) #{label} · Freechat"
      else
        "#{label} · Freechat"
      end

    title = TextWrap.sanitize_single_line(raw_title)

    if title != state.last_osc_title do
      _ = state.osc_title_fn.(title)
      %{state | last_osc_title: title}
    else
      state
    end
  end

  defp apply_message_deletion(state, id) do
    deleted_att_ids = deleted_message_attachment_ids(state.messages, state.popup, id)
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
      |> maybe_retry_lightbox_image(next_for_cache)
      |> drain_pending_images(pruned_pending, next_for_cache)

    unread_active? =
      state.unread_divider_active? and
        has_unread_messages?(messages, state.user.id, state.unread_watermark)

    state
    |> put_rooms(rooms)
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
    |> maybe_emit_osc_title()
  end

  defp mark_orphaned_replies(messages, deleted_id) do
    Enum.map(messages, fn
      %Message{reply_to_id: ^deleted_id} = msg ->
        %{msg | reply_to_id: nil, reply_to: nil, reply_to_deleted: true}

      msg ->
        msg
    end)
  end

  defp apply_user_profile_update(state, %User{} = updated) do
    updated = preserve_own_private_fields(updated, state.user)

    cond do
      stale_profile_update?(updated, state) ->
        state

      duplicate_profile_update?(updated, state) ->
        state

      true ->
        do_apply_user_profile_update(state, updated)
    end
  end

  defp preserve_own_private_fields(
         %User{id: id, hashed_password: nil} = updated,
         %User{id: id} = current
       ) do
    %{
      updated
      | hashed_password: current.hashed_password,
        ssh_password_enabled: current.ssh_password_enabled,
        ssh_bell_mode: current.ssh_bell_mode
    }
  end

  defp preserve_own_private_fields(updated, _current), do: updated

  defp do_apply_user_profile_update(state, %User{} = updated) do
    state = maybe_update_self_user(state, updated)
    messages = Enum.map(state.messages, &refresh_message_user(&1, updated))
    members = Enum.map(state.room_members, &refresh_member_user(&1, updated))
    online = Enum.map(state.online_users, &refresh_online_user(&1, updated))
    reply_to = refresh_reply_author(state.reply_to, updated)
    rooms = maybe_refresh_dm_rooms(state, updated)

    state
    |> put_rooms(rooms)
    |> Map.merge(%{
      messages: messages,
      room_members: members,
      online_users: online,
      reply_to: reply_to,
      user_profile_versions: record_applied_profile(state.user_profile_versions, updated)
    })
    |> maybe_emit_osc_title()
  end

  defp maybe_update_self_user(state, %User{id: id} = updated) when id == state.user.id do
    profile_changed? =
      updated.display_name != state.user.display_name or updated.status != state.user.status

    if profile_changed? do
      _ = Presence.update_session(self(), updated, :ssh)
    end

    new_bell_mode = updated.ssh_bell_mode || state.bell_mode

    activity_bell_ts =
      if new_bell_mode != state.bell_mode, do: %{}, else: state.activity_bell_ts

    %{
      state
      | user: updated,
        scope: Scope.for_user(updated),
        bell_mode: new_bell_mode,
        activity_bell_ts: activity_bell_ts
    }
  end

  defp maybe_update_self_user(state, _updated), do: state

  defp refresh_message_user(%Message{} = msg, %User{id: uid} = updated) do
    msg = if msg.user_id == uid, do: %{msg | user: updated}, else: msg

    case msg.reply_to do
      %Message{user_id: ^uid} = parent -> %{msg | reply_to: %{parent | user: updated}}
      _ -> msg
    end
  end

  defp refresh_member_user(%{user: %User{id: uid}} = entry, %User{id: uid} = updated) do
    %{entry | user: updated}
  end

  defp refresh_member_user(entry, _updated), do: entry

  defp refresh_online_user(%{user_id: uid} = entry, %User{id: uid} = updated) do
    %{entry | display_name: updated.display_name, status: updated.status}
  end

  defp refresh_online_user(entry, _updated), do: entry

  defp refresh_reply_author(%{author_id: uid} = reply, %User{id: uid} = updated) do
    %{reply | author: updated.username}
  end

  defp refresh_reply_author(reply, _updated), do: reply

  defp maybe_refresh_dm_rooms(state, %User{id: uid}) do
    if Enum.any?(state.rooms, &match?(%{peer_user: %{id: ^uid}}, &1)) do
      Chat.list_sidebar_rooms(state.scope)
    else
      state.rooms
    end
  end

  defp handle_room_removed(state, rooms, room_id) do
    state = %{state | activity_bell_ts: Map.delete(state.activity_bell_ts, room_id)}

    if state.active_room_id == room_id do
      fallback_id = List.first(rooms) && List.first(rooms).id

      if fallback_id do
        switch_room(put_rooms(state, rooms), fallback_id)
      else
        clear_active_room(put_rooms(state, rooms))
      end
    else
      state |> put_rooms(rooms) |> maybe_emit_osc_title()
    end
  end

  defp clear_active_room(state) do
    %{
      state
      | active_room_id: nil,
        active_room: nil,
        room_members: [],
        messages: [],
        message_tags: MessageTags.new(),
        selected_message_idx: nil,
        reply_to: nil,
        popup: maybe_close_image_popup(state.popup),
        scroll_back: 0,
        unread_below_ids: MapSet.new(),
        unread_below_count: 0,
        unread_watermark: nil,
        unread_divider_active?: false,
        activity_bell_ts: %{},
        image_cache: ImageCache.reset(state.image_cache),
        pending_image_ids: []
    }
    |> maybe_emit_osc_title()
  end

  ## Key Routing & Focus Panes

  defp route_key_event(%Key{code: code}, %{popup: %{}} = state)
       when code in ["esc", "q", "enter", "f1"] do
    {:noreply, %{state | popup: nil}}
  end

  defp route_key_event(_key, %{popup: %{}} = state), do: {:noreply, state}

  defp route_key_event(%Key{code: "f1"}, state), do: {:noreply, open_help_popup(state)}

  defp route_key_event(%Key{code: "tab", kind: "press"}, state) do
    case Autocomplete.match(state, Commands.commands()) do
      {:slash, matches} ->
        {:noreply, complete_slash_command(state, matches)}

      {:mention, ctx, candidates} ->
        {:noreply, complete_mention(state, ctx, candidates)}

      :none ->
        {:noreply, cycle_focus(state, :forward)}
    end
  end

  defp route_key_event(%Key{code: "back_tab", kind: "press"}, state) do
    {:noreply, cycle_focus(state, :backward)}
  end

  defp route_key_event(%Key{} = key, state), do: handle_focused_key(key, state)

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
      entry -> {:noreply, state |> switch_room(entry.id) |> Map.put(:focus, :composer)}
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
    {:noreply, state |> open_selected_user_dm() |> Map.put(:focus, :composer)}
  end

  defp handle_users_key("esc", state), do: {:noreply, %{state | focus: :composer}}
  defp handle_users_key(_code, state), do: {:noreply, state}

  defp handle_timeline_key("esc", state) do
    {:noreply, %{state | focus: :composer, selected_message_idx: nil}}
  end

  defp handle_timeline_key("page_up", state), do: handle_page_up(state)
  defp handle_timeline_key("page_down", state), do: handle_page_down(state)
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
      msg -> {:noreply, enter_reply_mode(state, msg)}
    end
  end

  defp handle_timeline_key("e", state) do
    case selected_timeline_message(state) do
      nil -> {:noreply, state}
      msg -> toggle_reaction_on_message(state, msg, "👍")
    end
  end

  defp handle_timeline_key(digit, state) when is_map_key(@quick_reaction_keys, digit) do
    emoji_idx = Map.fetch!(@quick_reaction_keys, digit)
    emoji = Enum.at(Emojis.quick_reactions(), emoji_idx)

    case {selected_timeline_message(state), emoji} do
      {%Message{} = msg, raw} when is_binary(raw) -> toggle_reaction_on_message(state, msg, raw)
      _ -> {:noreply, state}
    end
  end

  defp handle_timeline_key(code, state) when code in ["v", "enter"] do
    case selected_timeline_message(state) do
      nil -> {:noreply, state}
      msg -> {:noreply, open_image_lightbox(state, msg)}
    end
  end

  defp handle_timeline_key("d", state) do
    case selected_timeline_message(state) do
      nil -> {:noreply, state}
      msg -> delete_target_message(state, msg)
    end
  end

  defp handle_timeline_key(_code, state), do: {:noreply, state}

  defp move_timeline_up(state, 0) when state.has_more_messages do
    old_len = length(state.messages)
    loaded = load_older_messages(state)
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
        prefetch_and_queue_attachments(
          state.image_cache,
          state.pending_image_ids,
          [msg],
          next_state
        )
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

  defp handle_composer_key(%Key{code: "page_up"}, state), do: handle_page_up(state)
  defp handle_composer_key(%Key{code: "page_down"}, state), do: handle_page_down(state)
  defp handle_composer_key(%Key{code: "enter"}, state), do: submit_composer(state)

  defp handle_composer_key(%Key{code: code}, state)
       when code in ["backspace", "delete", "left", "right", "home", "end"] do
    :ok = ExRatatui.text_input_handle_key(state.input, code)
    {:noreply, sync_input(state)}
  end

  defp handle_composer_key(%Key{code: code, modifiers: mods}, state) do
    handle_composer_char(code, mods, state)
  end

  defp dispatch_pane_key(:rooms, code, state), do: handle_rooms_key(code, state)
  defp dispatch_pane_key(:users, code, state), do: handle_users_key(code, state)
  defp dispatch_pane_key(:timeline, code, state), do: handle_timeline_key(code, state)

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

  defp handle_page_up(state) do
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

  defp current_max_scroll(state) do
    timeline_rect =
      Renderer.timeline_rect_for_frame(state, state.viewport_width, state.viewport_height)

    Timeline.max_scroll(state, timeline_rect)
  end

  defp clamp_scroll_back(%{scroll_back: 0, unread_below_count: 0} = state), do: state

  defp clamp_scroll_back(state) do
    scroll_back = state.scroll_back |> min(current_max_scroll(state)) |> max(0)
    unread_below_ids = if scroll_back == 0, do: MapSet.new(), else: state.unread_below_ids

    %{
      state
      | scroll_back: scroll_back,
        unread_below_ids: unread_below_ids,
        unread_below_count: MapSet.size(unread_below_ids)
    }
  end

  defp handle_page_down(state) do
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

  defp printable_key?(code, modifiers) when is_binary(code) and is_list(modifiers) do
    Enum.all?(modifiers, &(&1 == "shift")) and TextWrap.safe_printable_key?(code)
  end

  defp printable_key?(_, _), do: false

  ## Composer submission & slash command dispatch

  defp submit_composer(state) do
    raw = ExRatatui.text_input_get_value(state.input)
    :ok = ExRatatui.text_input_set_value(state.input, "")
    state = %{state | input_value: "", autocomplete_idx: 0, autocomplete_dismissed: false}
    text = String.trim(raw)

    cond do
      text == "" ->
        {:noreply, state}

      String.starts_with?(text, "/") ->
        run_slash_command(text, state)

      is_binary(state.active_room_id) ->
        send_active_message(state, text)

      true ->
        {:noreply, %{state | notice: "Select a room before sending a message."}}
    end
  end

  defp send_active_message(state, text) do
    opts = if state.reply_to, do: [reply_to_id: state.reply_to.id], else: []

    case Chat.send_message(state.scope, state.active_room_id, text, :ssh, opts) do
      {:ok, message} ->
        messages = append_unique_message(state.messages, message)
        tags = MessageTags.assign(state.message_tags, message.id)
        rooms = Chat.list_sidebar_rooms(state.scope)

        next_state =
          state
          |> put_rooms(rooms)
          |> Map.merge(%{
            messages: messages,
            message_tags: tags,
            scroll_back: 0,
            unread_below_ids: MapSet.new(),
            unread_below_count: 0,
            reply_to: nil,
            notice: nil
          })
          |> maybe_emit_osc_title()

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

  defp run_slash_command(command, state) do
    case String.split(command, ~r/\s+/, parts: 2) do
      [cmd] -> dispatch_command(cmd, "", state)
      [cmd, rest] -> dispatch_command(cmd, String.trim(rest), state)
    end
  end

  defp dispatch_command(cmd, _arg, state) when cmd in ["/quit", "/q"], do: {:stop, state}

  defp dispatch_command(cmd, _arg, state) when cmd in ["/help", "/h"],
    do: {:noreply, open_help_popup(state)}

  defp dispatch_command("/rooms", _arg, state) do
    discoverable = Chat.list_discoverable_public_rooms(state.scope)

    msg =
      case discoverable do
        [] -> "No unjoined public channels."
        list -> "Discoverable: " <> Enum.map_join(list, ", ", &"##{&1.name}")
      end

    {:noreply, %{state | notice: msg}}
  end

  defp dispatch_command("/join", target, state) when target != "",
    do: handle_join_command(state, first_token(target))

  defp dispatch_command("/create", arg, state) when arg != "" do
    {name, topic} = split_first_token(arg)
    handle_create_command(state, name, topic, :public)
  end

  defp dispatch_command("/private", arg, state) when arg != "" do
    {name, topic} = split_first_token(arg)
    handle_create_command(state, name, topic, :private)
  end

  defp dispatch_command("/invite", target, state) when target != "",
    do: handle_invite_command(state, first_token(target))

  defp dispatch_command("/dm", target, state) when target != "",
    do: {:noreply, open_dm(state, first_token(target))}

  defp dispatch_command("/topic", topic, state), do: handle_topic_command(state, topic)

  defp dispatch_command("/search", query, state) when query != "",
    do: handle_search_command(state, query)

  defp dispatch_command("/older", _arg, state), do: {:noreply, load_older_messages(state)}
  defp dispatch_command("/react", args, state), do: handle_react_command(state, args)
  defp dispatch_command("/reply", args, state), do: handle_reply_command(state, args)
  defp dispatch_command("/edit", args, state), do: handle_edit_command(state, args)
  defp dispatch_command("/delete", args, state), do: handle_delete_command(state, args)
  defp dispatch_command("/bell", args, state), do: handle_bell_command(state, args)
  defp dispatch_command("/nick", args, state), do: handle_nick_command(state, args)
  defp dispatch_command("/status", args, state), do: handle_status_command(state, args)
  defp dispatch_command("/view", args, state), do: handle_view_command(state, args)
  defp dispatch_command("/imgproto", args, state), do: handle_imgproto_command(state, args)
  defp dispatch_command("/members", _arg, state), do: handle_members_command(state)
  defp dispatch_command("/leave", _arg, state), do: handle_leave_command(state)

  defp dispatch_command(_cmd, _arg, state) do
    {:noreply, %{state | notice: "Unknown or incomplete command. Type /help or press F1."}}
  end

  ## Command Handlers

  defp open_help_popup(state) do
    %{
      state
      | popup: %{title: "Freechat SSH Help", markdown: help_markdown()},
        notice: "Help overlay open (press Esc, q, or Enter to close)."
    }
  end

  defp help_markdown do
    """
    ## Keyboard Shortcuts

    - **Tab / Shift+Tab**: Cycle focus (Composer → Rooms → Timeline → Online Users)
    - **j / k** or **Up / Down**: Navigate rooms, timeline messages, users, or autocomplete
    - **Timeline Pane**: `r` reply · `e` 👍 · `1`–`6` quick reactions · `v`/`Enter` view image · `d` delete · `Esc` composer
    - **PageUp / PageDown**: Scroll timeline history (`/older` loads earlier history)
    - **@username**: Type `@` in composer for mention autocomplete (`Tab`/`Enter` to insert)
    - **F1**: Open this help overlay (`Esc`, `q`, or `Enter` to close)
    - **Ctrl+Q** or **Ctrl+C**: Disconnect cleanly

    ## Slash Commands

    - `/react [#N] <emoji|shortcode>` · `/reply [#N] [text]`
    - `/edit [#N] <text>` · `/delete [#N]` · `/view [#N]`
    - `/bell [on|off|mentions|all]` · `/imgproto [auto|halfblocks|kitty|sixel|iterm2|off]`
    - `/nick <display_name|clear>` · `/status <text|clear>`
    - `/join #room` · `/create #room [topic]` · `/private #room [topic]`
    - `/invite @user` · `/dm @user` · `/topic <text>`
    - `/search <query>` · `/older` · `/members` · `/leave` · `/rooms` · `/quit`
    """
  end

  defp handle_react_command(state, args) do
    case Commands.parse_react(args) do
      {:ok, target, raw_emoji} ->
        resolve_and_react(state, target, raw_emoji)

      {:error, :invalid_tag, token} ->
        {:noreply, %{state | notice: "Invalid message tag #{token}. Use a positive tag like #1."}}

      {:error, :usage} ->
        {:noreply, %{state | notice: "Usage: /react [#N] <emoji|shortcode>"}}
    end
  end

  defp resolve_and_react(state, target, raw_emoji) do
    case resolve_target_message(state, target) do
      {:ok, msg} -> toggle_reaction_on_message(state, msg, raw_emoji)
      {:error, notice} -> {:noreply, %{state | notice: notice}}
    end
  end

  defp toggle_reaction_on_message(state, msg, raw_emoji) do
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

  defp handle_reply_command(state, args) do
    case Commands.parse_reply(args) do
      {:ok, target, nil} ->
        enter_reply_for_target(state, target)

      {:ok, target, text} ->
        send_immediate_reply(state, target, text)

      {:error, :invalid_tag, token} ->
        {:noreply, %{state | notice: "Invalid message tag #{token}. Use a positive tag like #1."}}
    end
  end

  defp enter_reply_for_target(state, target) do
    case resolve_target_message(state, target) do
      {:ok, msg} -> {:noreply, enter_reply_mode(state, msg)}
      {:error, notice} -> {:noreply, %{state | notice: notice}}
    end
  end

  defp send_immediate_reply(state, target, text) do
    case resolve_target_message(state, target) do
      {:ok, msg} ->
        reply_ref = build_reply_ref(msg, state.message_tags)
        send_active_message(%{state | reply_to: reply_ref}, text)

      {:error, notice} ->
        {:noreply, %{state | notice: notice}}
    end
  end

  defp enter_reply_mode(state, msg) do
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

  defp build_reply_ref(msg, tags) do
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

  defp handle_edit_command(state, args) do
    case Commands.parse_edit(args) do
      {:ok, target, new_body} ->
        resolve_and_edit(state, target, new_body)

      {:error, :invalid_tag, token} ->
        {:noreply, %{state | notice: "Invalid message tag #{token}. Use a positive tag like #1."}}

      {:error, :usage} ->
        {:noreply, %{state | notice: "Usage: /edit [#N] <new text>"}}
    end
  end

  defp resolve_and_edit(state, target, new_body) do
    case resolve_target_message(state, target) do
      {:ok, msg} -> edit_target_message(state, msg, new_body)
      {:error, notice} -> {:noreply, %{state | notice: notice}}
    end
  end

  defp edit_target_message(state, msg, new_body) do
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

  defp handle_delete_command(state, args) do
    case Commands.parse_delete(args) do
      {:ok, target} ->
        resolve_and_delete(state, target)

      {:error, :invalid_tag, token} ->
        {:noreply, %{state | notice: "Invalid message tag #{token}. Use a positive tag like #1."}}

      {:error, :usage} ->
        {:noreply, %{state | notice: "Usage: /delete [#N]"}}
    end
  end

  defp resolve_and_delete(state, target) do
    case resolve_target_message(state, target) do
      {:ok, msg} -> delete_target_message(state, msg)
      {:error, notice} -> {:noreply, %{state | notice: notice}}
    end
  end

  defp delete_target_message(state, msg) do
    case Chat.delete_message(state.scope, msg.id) do
      {:ok, %{id: id}} ->
        {:noreply, state |> apply_message_deletion(id) |> Map.put(:notice, "Message deleted.")}

      {:error, :forbidden} ->
        {:noreply, %{state | notice: "You do not have permission to delete that message."}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Delete failed: #{inspect(reason)}"}}
    end
  end

  defp handle_bell_command(state, args) do
    case Commands.parse_bell(args) do
      {:ok, :show} ->
        {:noreply,
         %{state | notice: "Terminal bell mode: #{state.bell_mode} (/bell off|mentions|all)"}}

      {:ok, mode} ->
        persist_bell_mode(state, mode)

      {:error, :invalid_mode, raw} ->
        {:noreply,
         %{state | notice: "Invalid bell mode '#{raw}'. Use: on, off, mentions, or all."}}
    end
  end

  defp persist_bell_mode(state, mode) do
    case Accounts.update_ssh_bell_mode(state.scope, mode) do
      {:ok, updated_user} ->
        new_mode = updated_user.ssh_bell_mode
        activity_bell_ts = if new_mode != state.bell_mode, do: %{}, else: state.activity_bell_ts

        {:noreply,
         %{
           state
           | user: updated_user,
             scope: Scope.for_user(updated_user),
             bell_mode: new_mode,
             activity_bell_ts: activity_bell_ts,
             user_profile_versions:
               record_applied_profile(state.user_profile_versions, updated_user),
             notice: "Terminal bell mode set to #{new_mode}."
         }}

      {:error, reason} ->
        {:noreply, %{state | notice: "Could not update bell mode: #{inspect(reason)}"}}
    end
  end

  defp handle_nick_command(state, args) do
    case Commands.parse_nick(args) do
      {:ok, :show} ->
        current = state.user.display_name || "(none)"
        {:noreply, %{state | notice: "Display name: #{current} (/nick <name|clear>)"}}

      {:ok, value} ->
        update_profile_field(state, %{display_name: value}, :display_name)
    end
  end

  defp handle_status_command(state, args) do
    case Commands.parse_status(args) do
      {:ok, :show} ->
        current = state.user.status || "(none)"
        {:noreply, %{state | notice: "Status: #{current} (/status <text|clear>)"}}

      {:ok, value} ->
        update_profile_field(state, %{status: value}, :status)
    end
  end

  defp update_profile_field(state, attrs, field) do
    case Accounts.update_user_profile(state.scope, attrs) do
      {:ok, updated_user} ->
        notice = profile_update_notice(field, Map.get(updated_user, field))
        {:noreply, state |> apply_user_profile_update(updated_user) |> Map.put(:notice, notice)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, %{state | notice: "Profile update failed: #{format_errors(changeset)}"}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Profile update failed: #{inspect(reason)}"}}
    end
  end

  defp profile_update_notice(:display_name, nil), do: "Display name cleared."
  defp profile_update_notice(:display_name, value), do: "Display name updated to '#{value}'."
  defp profile_update_notice(:status, nil), do: "Status cleared."
  defp profile_update_notice(:status, value), do: "Status updated to '#{value}'."

  defp handle_view_command(state, args) do
    case Commands.parse_view(args) do
      {:ok, target} ->
        resolve_and_view(state, target)

      {:error, :invalid_tag, token} ->
        {:noreply, %{state | notice: "Invalid message tag #{token}. Use a positive tag like #1."}}

      {:error, :usage} ->
        {:noreply, %{state | notice: "Usage: /view [#N]"}}
    end
  end

  defp resolve_and_view(state, :latest_with_attachment) do
    case latest_attachment_message(state.messages) do
      nil -> {:noreply, %{state | notice: "No image attachments in this room to view."}}
      msg -> {:noreply, open_image_lightbox(state, msg)}
    end
  end

  defp resolve_and_view(state, target) do
    case resolve_target_message(state, target) do
      {:ok, msg} -> {:noreply, open_image_lightbox(state, msg)}
      {:error, notice} -> {:noreply, %{state | notice: notice}}
    end
  end

  defp open_image_lightbox(state, msg) do
    case message_attachments(msg) do
      [] ->
        %{state | notice: "Selected message has no image attachment."}

      [att | _] ->
        tag = MessageTags.tag_for(state.message_tags, msg.id)
        proto = effective_image_protocol(state)
        cache = maybe_request_attachment(state.image_cache, att.id, state.scope, proto)

        %{
          state
          | image_cache: cache,
            popup: %{kind: :image, message_id: msg.id, tag: tag, attachment: att},
            notice: "Viewing #{att.filename} (Esc to close)."
        }
    end
  end

  defp handle_imgproto_command(state, args) do
    case Commands.parse_imgproto(args) do
      {:ok, :show} ->
        eff = effective_image_protocol(state)

        {:noreply,
         %{
           state
           | notice:
               "Image protocol: #{state.image_protocol_mode} (effective: #{eff}). Options: auto|halfblocks|kitty|sixel|iterm2|off."
         }}

      {:ok, mode} ->
        apply_imgproto_mode(state, mode)

      {:error, :invalid_protocol, raw} ->
        {:noreply,
         %{
           state
           | notice:
               "Invalid image protocol '#{raw}'. Use: auto, halfblocks, kitty, sixel, iterm2, or off."
         }}
    end
  end

  defp apply_imgproto_mode(state, mode) do
    next_state = %{state | image_protocol_mode: mode}
    new_eff = effective_image_protocol(next_state)
    _ = state.set_image_protocol_fn.(new_eff)

    {cache, pending} =
      if new_eff == :off do
        {ImageCache.reset(state.image_cache), []}
      else
        {ImageCache.prefetch_messages(state.image_cache, state.messages, state.scope,
           protocol: new_eff
         ), state.pending_image_ids}
      end

    {:noreply,
     %{
       next_state
       | image_cache: cache,
         pending_image_ids: pending,
         notice: "Image protocol set to #{mode} (effective: #{new_eff})."
     }}
  end

  defp handle_join_command(state, target) do
    case Chat.join_public_room(state.scope, target) do
      {:ok, room} ->
        {:noreply,
         state
         |> switch_room(room.id)
         |> Map.put(:notice, "Joined ##{room.name}")}

      {:error, :private_room} ->
        {:noreply, %{state | notice: "Cannot join private channel without an invite."}}

      {:error, :not_found} ->
        {:noreply, %{state | notice: "Channel #{target} not found."}}
    end
  end

  defp handle_create_command(state, name, topic, kind) do
    attrs = %{name: name, topic: topic, kind: kind}

    case Chat.create_channel(state.scope, attrs) do
      {:ok, room} ->
        {:noreply,
         state
         |> switch_room(room.id)
         |> Map.put(:notice, "Created #{kind} channel ##{room.name}")}

      {:error, changeset} ->
        {:noreply, %{state | notice: "Could not create channel: #{format_errors(changeset)}"}}
    end
  end

  defp handle_invite_command(state, target) do
    case Chat.invite_to_room(state.scope, state.active_room_id, target) do
      {:ok, room, user} ->
        {:noreply, %{state | notice: "Invited @#{user.username} to ##{room.name}"}}

      {:error, :user_not_found} ->
        {:noreply, %{state | notice: "User #{target} not found."}}

      {:error, :dm_not_invitable} ->
        {:noreply, %{state | notice: "Cannot invite additional users to a 1:1 DM."}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Invite failed: #{inspect(reason)}"}}
    end
  end

  defp handle_search_command(state, query) do
    clean_query = TextWrap.sanitize_single_line(query)
    hits = Chat.search_messages(state.scope, query, limit: 10)

    {notice, markdown} =
      case hits do
        [] ->
          {"No results for '#{clean_query}'.",
           "No messages matched `#{clean_query}` across your rooms."}

        results ->
          summary = Enum.map_join(results, " | ", &format_search_summary/1)
          md_lines = Enum.map_join(results, "\n", &format_search_hit_markdown/1)

          {"Search (#{length(results)}): #{summary}",
           "### Results for `#{clean_query}` (#{length(results)})\n\n#{md_lines}"}
      end

    {:noreply,
     %{state | notice: notice, popup: %{title: "Search: #{clean_query}", markdown: markdown}}}
  end

  defp format_search_summary(hit) do
    "#{TextWrap.sanitize_single_line(hit.room_label)}: #{TextWrap.sanitize_single_line(hit.snippet)}"
  end

  defp format_search_hit_markdown(hit) do
    username =
      TextWrap.sanitize_single_line((hit.message.user && hit.message.user.username) || "unknown")

    room_label = TextWrap.sanitize_single_line(hit.room_label)
    snippet = TextWrap.sanitize_single_line(hit.snippet)
    ts = Calendar.strftime(hit.message.inserted_at, "%Y-%m-%d %H:%M")
    "- **#{room_label}** (`@#{username}` · #{ts}): #{snippet}"
  end

  defp handle_members_command(state) do
    case Chat.list_room_members(state.scope, state.active_room_id) do
      {:ok, members} ->
        names = Enum.map_join(members, ", ", &format_member_inline/1)
        md_lines = Enum.map_join(members, "\n", &format_member_markdown/1)

        {:noreply,
         %{
           state
           | room_members: members,
             notice: "Members [#{length(members)}]: #{names}",
             popup: %{title: "Room Members (#{length(members)})", markdown: md_lines}
         }
         |> seed_members_versions(members)}

      {:error, reason} ->
        {:noreply, %{state | notice: "Could not list members: #{inspect(reason)}"}}
    end
  end

  defp format_member_inline(entry) do
    role_tag = if entry.role == :owner, do: " (owner)", else: ""
    "@#{entry.user.username}#{role_tag}"
  end

  defp format_member_markdown(entry) do
    role_tag = if entry.role == :owner, do: " **(owner)**", else: ""
    display = format_optional_md_part(entry.user.display_name, " — ", "")
    status = format_optional_md_part(entry.user.status, " (", ")")
    "- `@#{entry.user.username}`#{role_tag}#{display}#{status}"
  end

  defp format_optional_md_part(value, prefix, suffix) when is_binary(value) do
    clean = TextWrap.sanitize_single_line(value)
    if clean == "", do: "", else: prefix <> clean <> suffix
  end

  defp format_optional_md_part(_value, _prefix, _suffix), do: ""

  defp handle_leave_command(state) do
    case Chat.leave_room(state.scope, state.active_room_id) do
      :ok ->
        rooms = Chat.list_sidebar_rooms(state.scope)
        next_id = List.first(rooms) && List.first(rooms).id

        if next_id do
          {:noreply,
           state |> put_rooms(rooms) |> switch_room(next_id) |> Map.put(:notice, "Left channel.")}
        else
          {:noreply,
           state |> put_rooms(rooms) |> clear_active_room() |> Map.put(:notice, "Left channel.")}
        end

      {:error, :cannot_leave_general} ->
        {:noreply, %{state | notice: "Cannot leave #general."}}

      {:error, :cannot_leave_dm} ->
        {:noreply, %{state | notice: "Cannot leave a 1:1 DM."}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Could not leave room: #{inspect(reason)}"}}
    end
  end

  defp load_older_messages(%{has_more_messages: false} = state) do
    %{state | notice: "Reached start of room history."}
  end

  defp load_older_messages(%{messages: []} = state), do: state

  defp load_older_messages(%{messages: [oldest | _]} = state) do
    case Chat.list_messages_page(state.scope, state.active_room_id,
           limit: @page_limit,
           before_id: oldest.id,
           before_inserted_at: oldest.inserted_at
         ) do
      {:ok, %{messages: older, has_more?: has_more?}} ->
        tags = MessageTags.assign_many(state.message_tags, older)
        cache = maybe_prefetch_older_images(state.image_cache, older, state)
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
        |> seed_messages_versions(older)

      {:error, reason} ->
        %{state | notice: "Could not load older messages: #{inspect(reason)}"}
    end
  end

  defp shift_selected_message(idx, added) when is_integer(idx), do: idx + added
  defp shift_selected_message(nil, _added), do: nil

  defp maybe_prefetch_older_images(cache, older, state) do
    proto = effective_image_protocol(state)

    if proto != :off and ImageCache.size(cache) < cache.max_entries do
      ImageCache.prefetch_messages(cache, older, state.scope, protocol: proto)
    else
      cache
    end
  end

  defp open_dm(state, target) do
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

  defp handle_topic_command(state, topic) do
    case Chat.update_room_topic(state.scope, state.active_room_id, topic) do
      {:ok, room} ->
        {:noreply, %{state | active_room: room, notice: "Updated topic."}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Could not update topic: #{inspect(reason)}"}}
    end
  end

  defp open_selected_user_dm(state) do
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

  defp switch_room(state, new_room_id) do
    :ok = Chat.switch_room_subscription(state.active_room_id, new_room_id)
    {messages, has_more?, last_read_at} = load_page_without_marking(state.scope, new_room_id)
    unread_divider_active? = has_unread_messages?(messages, state.user.id, last_read_at)

    if is_binary(new_room_id), do: _ = Chat.mark_room_read(state.scope, new_room_id)
    rooms = Chat.list_sidebar_rooms(state.scope)
    idx = Enum.find_index(rooms, &(&1.id == new_room_id)) || 0
    active_entry = Enum.at(rooms, idx)
    room_members = load_room_members(state.scope, new_room_id)
    proto = effective_image_protocol(state)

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
        popup: maybe_close_image_popup(state.popup),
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
    |> seed_rooms_versions(rooms)
    |> seed_members_versions(room_members)
    |> seed_messages_versions(messages)
    |> maybe_emit_osc_title()
  end

  ## Helpers

  defp resolve_target_message(state, {:tag, n}) do
    case MessageTags.resolve_message(state.message_tags, state.messages, n) do
      {:ok, msg} -> {:ok, msg}
      :error -> {:error, "Message ##{n} not found in this room."}
    end
  end

  defp resolve_target_message(state, :latest) do
    case List.last(state.messages) do
      nil -> {:error, "No messages in this room."}
      msg -> {:ok, msg}
    end
  end

  defp resolve_target_message(state, :latest_own) do
    case latest_own_message(state) do
      nil -> {:error, "No authored message found in this room."}
      msg -> {:ok, msg}
    end
  end

  defp latest_own_message(state) do
    state.messages
    |> Enum.reverse()
    |> Enum.find(&(&1.user_id == state.user.id))
  end

  defp latest_attachment_message(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find(&(message_attachments(&1) != []))
  end

  defp message_attachments(%{attachments: attachments}) when is_list(attachments), do: attachments
  defp message_attachments(_msg), do: []

  defp message_attachment_ids(msg) do
    for %{id: att_id} <- message_attachments(msg), is_binary(att_id), att_id != "", do: att_id
  end

  defp deleted_message_attachment_ids(messages, popup, deleted_id) do
    msg_ids =
      messages
      |> Enum.filter(&(&1.id == deleted_id))
      |> Enum.flat_map(&message_attachment_ids/1)

    popup_ids =
      case popup do
        %{kind: :image, message_id: ^deleted_id, attachment: %{id: att_id}}
        when is_binary(att_id) ->
          [att_id]

        _ ->
          []
      end

    Enum.uniq(msg_ids ++ popup_ids)
  end

  defp apply_image_cache_result(
         %{image_cache: %ImageCache{generation: gen}} = state,
         attachment_id,
         gen,
         result
       ) do
    cache =
      if attachment_present_in_room?(state, attachment_id) do
        ImageCache.put_result(state.image_cache, attachment_id, gen, result)
      else
        ImageCache.delete_many(state.image_cache, [attachment_id])
      end

    cache
    |> maybe_retry_lightbox_image(state)
    |> drain_pending_images(state.pending_image_ids, state)
  end

  defp apply_image_cache_result(state, _attachment_id, _generation, _result) do
    {state.image_cache, state.pending_image_ids}
  end

  defp apply_image_cache_down(%{image_cache: %ImageCache{} = image_cache} = state, ref, reason) do
    case ImageCache.handle_down(image_cache, ref, reason) do
      {:ok, attachment_id, cache} ->
        cache =
          if attachment_present_in_room?(state, attachment_id) do
            cache
          else
            ImageCache.delete_many(cache, [attachment_id])
          end

        cache
        |> maybe_retry_lightbox_image(state)
        |> drain_pending_images(state.pending_image_ids, state)

      :ignored ->
        {image_cache, state.pending_image_ids}
    end
  end

  defp apply_image_cache_down(state, _ref, _reason) do
    {state.image_cache, state.pending_image_ids}
  end

  defp attachment_present_in_room?(state, attachment_id) when is_binary(attachment_id) do
    in_messages? =
      Enum.any?(state.messages, fn msg ->
        Enum.any?(message_attachments(msg), &(Map.get(&1, :id) == attachment_id))
      end)

    in_messages? or lightbox_attachment_id?(state.popup, attachment_id)
  end

  defp attachment_present_in_room?(_state, _attachment_id), do: false

  defp lightbox_attachment_id?(%{kind: :image, attachment: %{id: id}}, id), do: true
  defp lightbox_attachment_id?(_popup, _id), do: false

  defp prefetch_and_queue_attachments(cache, pending_ids, messages, state) do
    proto = effective_image_protocol(state)

    if proto == :off do
      {cache, []}
    else
      next_cache = ImageCache.prefetch_messages(cache, messages, state.scope, protocol: proto)
      overflow = missed_attachment_ids(next_cache, messages)
      next_pending = merge_pending_image_ids(overflow, pending_ids, next_cache.max_entries)
      {next_cache, next_pending}
    end
  end

  defp missed_attachment_ids(cache, messages) do
    if MapSet.size(cache.in_flight) >= cache.max_entries do
      messages
      |> Enum.reverse()
      |> Enum.flat_map(&message_attachment_ids/1)
      |> Enum.uniq()
      |> Enum.filter(&(ImageCache.lookup(cache, &1) == :miss))
    else
      []
    end
  end

  defp merge_pending_image_ids([], existing, _max_entries), do: existing

  defp merge_pending_image_ids(new_ids, existing, max_entries) do
    (new_ids ++ existing)
    |> Enum.uniq()
    |> Enum.take(max_entries)
  end

  defp drain_pending_images(cache, [], _state), do: {cache, []}

  defp drain_pending_images(cache, pending_ids, state) do
    if effective_image_protocol(state) == :off do
      {cache, []}
    else
      do_drain_pending_images(cache, pending_ids, state, [])
    end
  end

  defp do_drain_pending_images(cache, [], _state, remaining_rev) do
    {cache, Enum.reverse(remaining_rev)}
  end

  defp do_drain_pending_images(cache, [att_id | rest], state, remaining_rev) do
    cond do
      not attachment_present_in_room?(state, att_id) ->
        do_drain_pending_images(cache, rest, state, remaining_rev)

      ImageCache.lookup(cache, att_id) != :miss ->
        do_drain_pending_images(cache, rest, state, remaining_rev)

      MapSet.size(cache.in_flight) < cache.max_entries ->
        next_cache = ImageCache.request(cache, att_id, state.scope)
        do_drain_pending_images(next_cache, rest, state, remaining_rev)

      true ->
        {cache, Enum.reverse(remaining_rev, [att_id | rest])}
    end
  end

  defp maybe_request_attachment(cache, _att_id, _scope, :off), do: cache

  defp maybe_request_attachment(cache, att_id, scope, _proto),
    do: ImageCache.request(cache, att_id, scope)

  defp maybe_retry_lightbox_image(
         cache,
         %{popup: %{kind: :image, attachment: %{id: id}}} = state
       ) do
    proto = effective_image_protocol(state)

    if proto != :off and ImageCache.lookup(cache, id) == :miss do
      ImageCache.request(cache, id, state.scope)
    else
      cache
    end
  end

  defp maybe_retry_lightbox_image(cache, _state), do: cache

  defp maybe_close_image_popup(%{kind: :image}), do: nil
  defp maybe_close_image_popup(popup), do: popup

  defp replace_message(messages, updated) do
    Enum.map(messages, &replace_or_refresh_reply(&1, updated))
  end

  defp replace_or_refresh_reply(%Message{id: id}, %Message{id: id} = updated), do: updated

  defp replace_or_refresh_reply(
         %Message{reply_to_id: id, reply_to: %Message{} = parent} = msg,
         %Message{id: id} = updated
       ) do
    %{msg | reply_to: %{parent | body: updated.body, edited_at: updated.edited_at}}
  end

  defp replace_or_refresh_reply(msg, _updated), do: msg

  defp maybe_refresh_reply_target(%{id: id} = reply, %{id: id} = updated) do
    raw = String.trim(updated.body || "")
    preview = if raw == "", do: "[image]", else: TextWrap.sanitize_single_line(raw)
    %{reply | preview: preview}
  end

  defp maybe_refresh_reply_target(reply, _updated), do: reply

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

  defp initial_profile_versions(current_user, rooms, members, messages) do
    %{}
    |> seed_user_version(current_user)
    |> seed_rooms_map(rooms)
    |> seed_members_map(members)
    |> seed_messages_map(messages)
  end

  defp seed_rooms_versions(state, rooms) do
    %{state | user_profile_versions: seed_rooms_map(state.user_profile_versions, rooms)}
  end

  defp seed_members_versions(state, members) do
    %{state | user_profile_versions: seed_members_map(state.user_profile_versions, members)}
  end

  defp seed_messages_versions(state, messages) do
    %{state | user_profile_versions: seed_messages_map(state.user_profile_versions, messages)}
  end

  defp seed_message_version(state, message) do
    %{state | user_profile_versions: seed_message_map(state.user_profile_versions, message)}
  end

  defp seed_rooms_map(versions, rooms) do
    Enum.reduce(rooms, versions, fn entry, acc ->
      seed_user_version(acc, Map.get(entry, :peer_user))
    end)
  end

  defp seed_members_map(versions, members) do
    Enum.reduce(members, versions, fn entry, acc ->
      seed_user_version(acc, Map.get(entry, :user))
    end)
  end

  defp seed_messages_map(versions, messages) do
    Enum.reduce(messages, versions, &seed_message_map(&2, &1))
  end

  defp seed_message_map(versions, %Message{} = message) do
    reply_user =
      case message.reply_to do
        %Message{user: %User{} = user} -> user
        _ -> nil
      end

    versions
    |> seed_user_version(message.user)
    |> seed_user_version(reply_user)
  end

  defp seed_message_map(versions, _message), do: versions

  defp seed_user_version(versions, %User{id: id, updated_at: %DateTime{} = dt} = user)
       when is_binary(id) do
    snap = profile_snapshot(user)

    Map.update(versions, id, snap, fn existing ->
      if DateTime.compare(dt, existing.updated_at) == :gt, do: snap, else: existing
    end)
  end

  defp seed_user_version(versions, _user), do: versions

  defp record_applied_profile(versions, %User{id: id, updated_at: %DateTime{}} = user)
       when is_binary(id) do
    Map.put(versions, id, profile_snapshot(user))
  end

  defp record_applied_profile(versions, _user), do: versions

  defp profile_snapshot(%User{} = user) do
    %{
      updated_at: user.updated_at,
      display_name: user.display_name,
      status: user.status,
      ssh_bell_mode: user.ssh_bell_mode
    }
  end

  defp stale_profile_update?(%User{id: id, updated_at: %DateTime{} = incoming}, state) do
    stale_vs_tracked? =
      case Map.get(state.user_profile_versions, id) do
        %{updated_at: %DateTime{} = tracked} -> DateTime.compare(incoming, tracked) == :lt
        _ -> false
      end

    stale_vs_self? =
      id == state.user.id and match?(%DateTime{}, state.user.updated_at) and
        DateTime.compare(incoming, state.user.updated_at) == :lt

    stale_vs_tracked? or stale_vs_self?
  end

  defp stale_profile_update?(_updated, _state), do: false

  defp duplicate_profile_update?(%User{id: id} = updated, %{user: %User{id: id} = current}) do
    updated.display_name == current.display_name and
      updated.status == current.status and
      updated.ssh_bell_mode == current.ssh_bell_mode and
      same_optional_timestamp?(updated.updated_at, current.updated_at)
  end

  defp duplicate_profile_update?(%User{id: id} = updated, state) do
    case Map.get(state.user_profile_versions, id) do
      %{updated_at: tracked_at, display_name: dn, status: st} ->
        same_optional_timestamp?(updated.updated_at, tracked_at) and
          updated.display_name == dn and
          updated.status == st

      _ ->
        false
    end
  end

  defp same_optional_timestamp?(%DateTime{} = a, %DateTime{} = b),
    do: DateTime.compare(a, b) == :eq

  defp same_optional_timestamp?(nil, nil), do: true
  defp same_optional_timestamp?(_a, _b), do: false

  defp put_rooms(state, rooms) do
    max_idx = max(length(rooms) - 1, 0)
    %{state | rooms: rooms, selected_room_idx: min(state.selected_room_idx, max_idx)}
  end

  defp room_unread_count(rooms, room_id) do
    case Enum.find(rooms, &(&1.id == room_id)) do
      %{unread_count: count} when is_integer(count) -> count
      _ -> 0
    end
  end

  defp current_room_label(state) do
    case Enum.find(state.rooms, &(&1.id == state.active_room_id)) do
      nil -> "#freechat"
      entry -> entry.label
    end
  end

  defp normalize_concrete_protocol(proto) when proto in @concrete_protocols, do: proto
  defp normalize_concrete_protocol(_), do: :halfblocks

  defp normalize_font_size({w, h}) when is_integer(w) and w > 0 and is_integer(h) and h > 0,
    do: {w, h}

  defp normalize_font_size(_), do: @default_font_size

  defp normalize_non_neg_int(n, _default) when is_integer(n) and n >= 0, do: n
  defp normalize_non_neg_int(_other, default), do: default

  defp first_token(text) do
    text |> String.split(~r/\s+/, parts: 2) |> List.first("")
  end

  defp split_first_token(text) do
    case String.split(text, ~r/\s+/, parts: 2) do
      [first] -> {first, ""}
      [first, rest] -> {first, String.trim(rest)}
    end
  end

  defp append_unique_message(messages, message) do
    if Enum.any?(messages, &(&1.id == message.id)) do
      messages
    else
      messages ++ [message]
    end
  end

  defp format_errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _opts} -> msg end)
    |> Enum.map_join("; ", fn {field, errs} -> "#{field}: #{Enum.join(errs, ", ")}" end)
  end
end
