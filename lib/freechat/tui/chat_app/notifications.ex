defmodule Freechat.TUI.ChatApp.Notifications do
  @moduledoc """
  Room unread tracking, terminal bell coalescing/deduplication, and OSC window
  title updates for `Freechat.TUI.ChatApp`.
  """

  alias Freechat.Chat
  alias Freechat.TUI.TextWrap

  @max_belled_message_ids 32

  @doc """
  Stores updated sidebar rooms while clamping `:selected_room_idx` to valid bounds.
  """
  def put_rooms(state, rooms) do
    max_idx = max(length(rooms) - 1, 0)
    %{state | rooms: rooms, selected_room_idx: min(state.selected_room_idx, max_idx)}
  end

  @doc """
  Returns the unread count for `room_id` from a sidebar room list, or `0`.
  """
  def room_unread_count(rooms, room_id) do
    case Enum.find(rooms, &(&1.id == room_id)) do
      %{unread_count: count} when is_integer(count) -> count
      _ -> 0
    end
  end

  @doc """
  Returns the active room's display label, defaulting to `"#freechat"`.
  """
  def current_room_label(state) do
    case Enum.find(state.rooms, &(&1.id == state.active_room_id)) do
      nil -> "#freechat"
      entry -> entry.label
    end
  end

  @doc """
  Emits a sanitized terminal OSC window title when it changes.
  """
  def maybe_emit_osc_title(state) do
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

  @doc """
  Rings the bell for an incoming message in the active room when in `:all` mode.
  """
  def maybe_bell_on_active_message(state, message) do
    if state.bell_mode == :all and message.user_id != state.user.id and
         not already_belled?(state, message.id) do
      state
      |> maybe_ring_bell()
      |> record_belled_message(message.id)
    else
      state
    end
  end

  @doc """
  Refreshes sidebar rooms on `{:room_activity, room_id, inserted_at}` and rings
  the bell for new unread activity in inactive rooms when in `:all` mode.
  """
  def handle_room_activity(state, room_id, inserted_at) do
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

  @doc """
  Refreshes sidebar rooms on `{:room_unread_updated, room_id}` and clears the
  room's activity bell timestamp once its unread count returns to zero.
  """
  def handle_room_unread_updated(state, room_id) do
    rooms = Chat.list_sidebar_rooms(state.scope)

    activity_bell_ts =
      if room_unread_count(rooms, room_id) == 0 do
        Map.delete(state.activity_bell_ts, room_id)
      else
        state.activity_bell_ts
      end

    state
    |> put_rooms(rooms)
    |> Map.put(:activity_bell_ts, activity_bell_ts)
    |> maybe_emit_osc_title()
  end

  @doc """
  Handles `{:user_notification, payload}` according to the session's bell mode,
  deduplicating messages already rung via active-room or room-activity events.
  """
  def handle_user_notification(%{bell_mode: :off} = state, _payload), do: state

  def handle_user_notification(state, payload) do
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

  @doc """
  Invokes `state.bell_fn` when bell mode is not `:off` and the cooldown elapsed.
  """
  def maybe_ring_bell(%{bell_mode: :off} = state), do: state

  def maybe_ring_bell(state) do
    now = System.monotonic_time(:millisecond)

    if is_nil(state.last_bell_at) or now - state.last_bell_at >= state.bell_cooldown_ms do
      _ = state.bell_fn.()
      %{state | last_bell_at: now}
    else
      state
    end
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
end
