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
  alias Freechat.TUI.ChatApp.{Input, Media, Notifications, ProfileSync, Rooms}
  alias Freechat.TUI.{Commands, ImageCache, MessageTags, Renderer, Timeline}
  alias FreechatWeb.Presence

  @type focus_pane :: :composer | :rooms | :timeline | :users

  @typing_ttl_ms 4_000
  @default_bell_cooldown_ms 1_500
  @default_font_size {10, 20}
  @concrete_protocols [:halfblocks, :kitty, :sixel, :iterm2]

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
      Input.route_key_event(%Key{code: code, kind: kind, modifiers: mods}, state)
    end
  end

  def handle_event(%Resize{width: w, height: h}, state) do
    {:noreply, Rooms.update_viewport(state, w, h)}
  end

  def handle_event(%Key{kind: kind} = key, state) when kind in ["press", "repeat"] do
    Input.route_key_event(key, state)
  end

  def handle_event(%Paste{content: content}, %{popup: nil, focus: :composer} = state)
      when is_binary(content) do
    Input.handle_paste(content, state)
  end

  def handle_event(_event, state), do: {:noreply, state}

  @impl true
  def handle_info({:new_message, message}, state) do
    {:noreply, Rooms.handle_incoming_message(state, message)}
  end

  def handle_info({:reactions_updated, %{room_id: room_id, message: updated}}, state) do
    if room_id == state.active_room_id do
      {:noreply,
       %{state | messages: Rooms.replace_message(state.messages, updated)}
       |> ProfileSync.seed_message(updated)
       |> Rooms.clamp_scroll_back()}
    else
      {:noreply, state}
    end
  end

  def handle_info({:message_updated, message}, state) do
    if message.room_id == state.active_room_id do
      messages = Rooms.replace_message(state.messages, message)
      reply_to = Rooms.maybe_refresh_reply_target(state.reply_to, message)

      {:noreply,
       %{state | messages: messages, reply_to: reply_to}
       |> ProfileSync.seed_message(message)
       |> Rooms.clamp_scroll_back()}
    else
      {:noreply, state}
    end
  end

  def handle_info({:message_deleted, %{id: id, room_id: room_id}}, state) do
    if room_id == state.active_room_id do
      {:noreply, Rooms.apply_message_deletion(state, id)}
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

    {:noreply, %{state | typing_users: typing} |> Rooms.clamp_scroll_back()}
  end

  def handle_info({:room_activity, room_id, inserted_at}, state) do
    {:noreply, Notifications.handle_room_activity(state, room_id, inserted_at)}
  end

  def handle_info({:room_unread_updated, room_id}, state) when is_binary(room_id) do
    {:noreply, Notifications.handle_room_unread_updated(state, room_id)}
  end

  def handle_info({:user_notification, payload}, state) when is_map(payload) do
    {:noreply, Notifications.handle_user_notification(state, payload)}
  end

  def handle_info(
        {:user_profile_updated, %User{id: id, username: username} = updated_user},
        state
      )
      when is_binary(id) and is_binary(username) do
    {:noreply, ProfileSync.apply_update(state, updated_user)}
  end

  def handle_info({:room_members_updated, room_id}, state) do
    if room_id == state.active_room_id do
      members = Rooms.load_room_members(state.scope, room_id)

      {:noreply,
       %{state | room_members: members}
       |> ProfileSync.seed_members(members)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:image_cache_result, attachment_id, generation, result}, state) do
    {cache, pending} = Media.apply_cache_result(state, attachment_id, generation, result)
    {:noreply, %{state | image_cache: cache, pending_image_ids: pending}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    {cache, pending} = Media.apply_cache_down(state, ref, reason)
    {:noreply, %{state | image_cache: cache, pending_image_ids: pending}}
  end

  def handle_info({:ssh_font_size, font_size}, state) do
    next_font = normalize_font_size(font_size)

    if next_font == state.font_size do
      {:noreply, state}
    else
      {:noreply, %{state | font_size: next_font} |> Rooms.clamp_scroll_back()}
    end
  end

  def handle_info({:ex_ratatui_resize, width, height}, state) do
    {:noreply, Rooms.update_viewport(state, width, height)}
  end

  def handle_info({:room_added, _room}, state) do
    rooms = Chat.list_sidebar_rooms(state.scope)

    {:noreply,
     state
     |> Notifications.put_rooms(rooms)
     |> ProfileSync.seed_rooms(rooms)
     |> Notifications.maybe_emit_osc_title()}
  end

  def handle_info({:room_removed, room_id}, state) do
    rooms = Chat.list_sidebar_rooms(state.scope)
    {:noreply, Rooms.handle_room_removed(state, rooms, room_id)}
  end

  def handle_info({:room_updated, room}, state) do
    rooms = Chat.list_sidebar_rooms(state.scope)
    active_room = if state.active_room_id == room.id, do: room, else: state.active_room

    state =
      state
      |> Notifications.put_rooms(rooms)
      |> Map.put(:active_room, active_room)
      |> Notifications.maybe_emit_osc_title()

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

  defp build_initial_state(user, opts) do
    scope = Scope.for_user(user)
    :ok = Chat.ensure_user_default_memberships(scope)
    initial_rooms = Chat.list_sidebar_rooms(scope)
    active_entry = List.first(initial_rooms)
    active_room_id = active_entry && active_entry.id

    {messages, has_more?, last_read_at} = Rooms.load_page_without_marking(scope, active_room_id)
    unread_divider_active? = Rooms.has_unread_messages?(messages, user.id, last_read_at)

    if is_binary(active_room_id), do: _ = Chat.mark_room_read(scope, active_room_id)
    rooms = Chat.list_sidebar_rooms(scope)
    active_idx = Enum.find_index(rooms, &(&1.id == active_room_id)) || 0
    active_room = Rooms.room_from_sidebar(rooms, active_idx, active_entry)
    room_members = Rooms.load_room_members(scope, active_room_id)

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
      user_profile_versions: ProfileSync.initial_versions(user, rooms, room_members, messages),
      viewport_width: vw,
      viewport_height: vh
    }
    |> Notifications.maybe_emit_osc_title()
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

  defp normalize_concrete_protocol(proto) when proto in @concrete_protocols, do: proto
  defp normalize_concrete_protocol(_), do: :halfblocks

  defp normalize_font_size({w, h}) when is_integer(w) and w > 0 and is_integer(h) and h > 0,
    do: {w, h}

  defp normalize_font_size(_), do: @default_font_size

  defp normalize_non_neg_int(n, _default) when is_integer(n) and n >= 0, do: n
  defp normalize_non_neg_int(_other, default), do: default
end
