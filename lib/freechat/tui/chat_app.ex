defmodule Freechat.TUI.ChatApp do
  @moduledoc """
  Interactive SSH Terminal UI built with `ExRatatui.App` sharing `Freechat.Chat`,
  `Freechat.Accounts`, `Phoenix.PubSub`, and `FreechatWeb.Presence` with the web UI.
  """

  use ExRatatui.App

  alias ExRatatui.Event.{Key, Paste}
  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.{Block, Paragraph, TextInput}
  alias ExRatatui.Widgets.List, as: TuiList
  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias FreechatWeb.Presence

  @type focus_pane :: :composer | :rooms | :users

  @page_limit 50
  @typing_throttle_ms 2_000
  @typing_ttl_ms 4_000

  @impl true
  def mount(opts) do
    case resolve_user(opts) do
      {:ok, user} ->
        scope = Scope.for_user(user)
        :ok = Chat.ensure_user_default_memberships(scope)
        rooms = Chat.list_sidebar_rooms(scope)
        active_entry = List.first(rooms)
        active_room_id = active_entry && active_entry.id
        active_room = active_entry && active_entry.room

        {messages, has_more?} = load_initial_page(scope, active_room_id)

        :ok = Chat.subscribe_user(scope, active_room_id)
        :ok = Phoenix.PubSub.subscribe(Freechat.PubSub, Presence.topic())
        {:ok, _} = Presence.track_session(self(), user, :ssh)

        state = %{
          user: user,
          scope: scope,
          rooms: Chat.list_sidebar_rooms(scope),
          active_room_id: active_room_id,
          active_room: active_room,
          messages: messages,
          has_more_messages: has_more?,
          online_users: Presence.list_online_users(),
          input: ExRatatui.text_input_new(),
          focus: :composer,
          selected_room_idx: 0,
          selected_user_idx: 0,
          scroll_back: 0,
          typing_users: %{},
          last_typing_sent_at: nil,
          notice: "Welcome to Freechat SSH! Type /help for commands."
        }

        {:ok, state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def render(state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [header_rect, body_rect] = Layout.split(area, :vertical, [{:length, 3}, {:min, 5}])

    panes = split_body_panes(body_rect, frame.width)
    center_widgets = render_center_pane(state, panes.center)

    base_widgets =
      [
        {render_header(state), header_rect},
        {render_rooms_sidebar(state), panes.rooms}
      ] ++ center_widgets

    if panes.users do
      base_widgets ++ [{render_users_sidebar(state), panes.users}]
    else
      base_widgets
    end
  end

  @impl true
  def handle_event(%Key{code: code, kind: kind, modifiers: mods}, state)
      when kind in ["press", "repeat"] and code in ["c", "q"] and is_list(mods) do
    if "ctrl" in mods do
      {:stop, state}
    else
      handle_focused_key(%Key{code: code, kind: kind, modifiers: mods}, state)
    end
  end

  def handle_event(%Key{code: "tab", kind: "press"}, state) do
    next_focus =
      case state.focus do
        :composer -> :rooms
        :rooms -> :users
        :users -> :composer
      end

    {:noreply, %{state | focus: next_focus}}
  end

  def handle_event(%Key{code: "back_tab", kind: "press"}, state) do
    prev_focus =
      case state.focus do
        :composer -> :users
        :users -> :rooms
        :rooms -> :composer
      end

    {:noreply, %{state | focus: prev_focus}}
  end

  def handle_event(%Paste{content: content}, state) do
    if state.focus == :composer do
      ExRatatui.text_input_insert_str(state.input, content)
    end

    {:noreply, state}
  end

  def handle_event(%Key{kind: kind} = key, state) when kind in ["press", "repeat"] do
    handle_focused_key(key, state)
  end

  def handle_event(_event, state), do: {:noreply, state}

  @impl true
  def handle_info({:new_message, message}, state) do
    if message.room_id == state.active_room_id do
      messages = append_unique_message(state.messages, message)
      _ = Chat.mark_room_read(state.scope, message.room_id)
      rooms = Chat.list_sidebar_rooms(state.scope)
      typing_users = Map.delete(state.typing_users, message.user_id)

      {:noreply,
       %{state | messages: messages, rooms: rooms, typing_users: typing_users, scroll_back: 0}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:message_updated, message}, state) do
    if message.room_id == state.active_room_id do
      messages =
        Enum.map(state.messages, fn m ->
          if m.id == message.id, do: message, else: m
        end)

      {:noreply, %{state | messages: messages}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:message_deleted, %{id: id, room_id: room_id}}, state) do
    if room_id == state.active_room_id do
      messages = Enum.reject(state.messages, &(&1.id == id))
      rooms = Chat.list_sidebar_rooms(state.scope)
      {:noreply, %{state | messages: messages, rooms: rooms}}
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

    {:noreply, %{state | typing_users: typing}}
  end

  def handle_info({:room_activity, _room_id, _inserted_at}, state) do
    {:noreply, %{state | rooms: Chat.list_sidebar_rooms(state.scope)}}
  end

  def handle_info({:room_added, _room}, state) do
    {:noreply, %{state | rooms: Chat.list_sidebar_rooms(state.scope)}}
  end

  def handle_info({:room_removed, room_id}, state) do
    rooms = Chat.list_sidebar_rooms(state.scope)

    if state.active_room_id == room_id do
      fallback_id = List.first(rooms) && List.first(rooms).id

      if fallback_id do
        {:noreply, switch_room(%{state | rooms: rooms}, fallback_id)}
      else
        {:noreply, %{state | rooms: rooms, active_room_id: nil, active_room: nil, messages: []}}
      end
    else
      {:noreply, %{state | rooms: rooms}}
    end
  end

  def handle_info({:room_updated, room}, state) do
    rooms = Chat.list_sidebar_rooms(state.scope)
    active_room = if state.active_room_id == room.id, do: room, else: state.active_room
    {:noreply, %{state | rooms: rooms, active_room: active_room}}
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

  def handle_info(_msg, state), do: {:noreply, state}

  defp load_initial_page(_scope, nil), do: {[], false}

  defp load_initial_page(scope, room_id) do
    {:ok, %{messages: msgs, has_more?: has_more?}} =
      Chat.list_messages_page(scope, room_id, limit: @page_limit)

    :ok = Chat.mark_room_read(scope, room_id)
    {msgs, has_more?}
  end

  defp resolve_user(opts) do
    case Keyword.get(opts, :user) do
      %Accounts.User{} = user ->
        {:ok, user}

      _ ->
        username = opts |> Keyword.get(:ssh_user, "") |> to_string()

        case Accounts.get_user_by_username(username) do
          %Accounts.User{} = user -> {:ok, user}
          nil -> {:error, :unknown_user}
        end
    end
  end

  defp handle_focused_key(%Key{} = key, %{focus: :rooms} = state) do
    case key.code do
      code when code in ["up", "k"] ->
        {:noreply, %{state | selected_room_idx: max(state.selected_room_idx - 1, 0)}}

      code when code in ["down", "j"] ->
        max_idx = max(length(state.rooms) - 1, 0)
        {:noreply, %{state | selected_room_idx: min(state.selected_room_idx + 1, max_idx)}}

      "enter" ->
        case Enum.at(state.rooms, state.selected_room_idx) do
          nil -> {:noreply, %{state | focus: :composer}}
          entry -> {:noreply, switch_room(state, entry.id) |> Map.put(:focus, :composer)}
        end

      "esc" ->
        {:noreply, %{state | focus: :composer}}

      _ ->
        {:noreply, state}
    end
  end

  defp handle_focused_key(%Key{} = key, %{focus: :users} = state) do
    case key.code do
      code when code in ["up", "k"] ->
        {:noreply, %{state | selected_user_idx: max(state.selected_user_idx - 1, 0)}}

      code when code in ["down", "j"] ->
        max_idx = max(length(state.online_users) - 1, 0)
        {:noreply, %{state | selected_user_idx: min(state.selected_user_idx + 1, max_idx)}}

      "enter" ->
        state = open_selected_user_dm(state)
        {:noreply, %{state | focus: :composer}}

      "esc" ->
        {:noreply, %{state | focus: :composer}}

      _ ->
        {:noreply, state}
    end
  end

  defp handle_focused_key(%Key{} = key, %{focus: :composer} = state) do
    case key.code do
      "page_up" ->
        handle_page_up(state)

      "page_down" ->
        {:noreply, %{state | scroll_back: max(state.scroll_back - 5, 0)}}

      "enter" ->
        submit_composer(state)

      code when code in ["backspace", "delete", "left", "right", "home", "end"] ->
        :ok = ExRatatui.text_input_handle_key(state.input, code)
        {:noreply, state}

      code ->
        handle_composer_char(code, key.modifiers, state)
    end
  end

  defp handle_composer_char(code, modifiers, state) do
    if printable_key?(code, modifiers) do
      :ok = ExRatatui.text_input_handle_key(state.input, code)
      {:noreply, maybe_broadcast_typing(state)}
    else
      {:noreply, state}
    end
  end

  defp maybe_broadcast_typing(%{active_room_id: nil} = state), do: state

  defp maybe_broadcast_typing(state) do
    current_val = ExRatatui.text_input_get_value(state.input)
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
    next_scroll = state.scroll_back + 5

    if state.has_more_messages and state.messages != [] and next_scroll >= length(state.messages) do
      {:noreply, %{load_older_messages(state) | scroll_back: next_scroll}}
    else
      {:noreply, %{state | scroll_back: next_scroll}}
    end
  end

  defp printable_key?(code, modifiers) when is_binary(code) and is_list(modifiers) do
    allowed_mods? = Enum.all?(modifiers, &(&1 == "shift"))
    allowed_mods? and String.length(code) == 1
  end

  defp printable_key?(_, _), do: false

  defp submit_composer(state) do
    raw = ExRatatui.text_input_get_value(state.input)
    :ok = ExRatatui.text_input_set_value(state.input, "")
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
    case Chat.send_message(state.scope, state.active_room_id, text, :ssh) do
      {:ok, message} ->
        messages = append_unique_message(state.messages, message)
        rooms = Chat.list_sidebar_rooms(state.scope)
        {:noreply, %{state | messages: messages, rooms: rooms, scroll_back: 0, notice: nil}}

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

  defp dispatch_command("/quit", _arg, state), do: {:stop, state}

  defp dispatch_command("/help", _arg, state) do
    help =
      "/join #room | /create #room [topic] | /private #room [topic] | /invite @user | /dm @user | /topic <text> | /search <q> | /older | /edit <text> | /delete | /members | /leave | /rooms | /quit"

    {:noreply, %{state | notice: help}}
  end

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

  defp dispatch_command("/edit", body, state) when body != "",
    do: handle_edit_command(state, body)

  defp dispatch_command("/delete", _arg, state), do: handle_delete_command(state)
  defp dispatch_command("/members", _arg, state), do: handle_members_command(state)
  defp dispatch_command("/leave", _arg, state), do: handle_leave_command(state)

  defp dispatch_command(_cmd, _arg, state) do
    {:noreply, %{state | notice: "Unknown or incomplete command. Type /help for usage."}}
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
    hits = Chat.search_messages(state.scope, query, limit: 5)

    notice =
      case hits do
        [] ->
          "No results for '#{query}'."

        results ->
          summary =
            Enum.map_join(results, " | ", fn hit ->
              "#{hit.room_label}: #{hit.snippet}"
            end)

          "Search (#{length(results)}): #{summary}"
      end

    {:noreply, %{state | notice: notice}}
  end

  defp handle_edit_command(state, new_body) do
    with %{} = msg <- latest_own_message(state),
         {:ok, updated} <- Chat.edit_message(state.scope, msg.id, new_body) do
      {:noreply,
       %{state | messages: replace_message(state.messages, updated), notice: "Message updated."}}
    else
      nil ->
        {:noreply, %{state | notice: "No authored message found in this room to edit."}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Edit failed: #{inspect(reason)}"}}
    end
  end

  defp replace_message(messages, updated) do
    Enum.map(messages, fn m -> if m.id == updated.id, do: updated, else: m end)
  end

  defp handle_delete_command(state) do
    case latest_own_message(state) do
      nil ->
        {:noreply, %{state | notice: "No authored message found in this room to delete."}}

      msg ->
        case Chat.delete_message(state.scope, msg.id) do
          {:ok, %{id: id}} ->
            messages = Enum.reject(state.messages, &(&1.id == id))
            rooms = Chat.list_sidebar_rooms(state.scope)
            {:noreply, %{state | messages: messages, rooms: rooms, notice: "Message deleted."}}

          {:error, reason} ->
            {:noreply, %{state | notice: "Delete failed: #{inspect(reason)}"}}
        end
    end
  end

  defp handle_members_command(state) do
    case Chat.list_room_members(state.scope, state.active_room_id) do
      {:ok, members} ->
        names =
          Enum.map_join(members, ", ", fn entry ->
            role_tag = if entry.role == :owner, do: " (owner)", else: ""
            "@#{entry.user.username}#{role_tag}"
          end)

        {:noreply, %{state | notice: "Members [#{length(members)}]: #{names}"}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Could not list members: #{inspect(reason)}"}}
    end
  end

  defp handle_leave_command(state) do
    case Chat.leave_room(state.scope, state.active_room_id) do
      :ok ->
        rooms = Chat.list_sidebar_rooms(state.scope)
        next_id = List.first(rooms) && List.first(rooms).id

        if next_id do
          {:noreply,
           state
           |> switch_room(next_id)
           |> Map.put(:notice, "Left channel.")}
        else
          {:noreply,
           %{
             state
             | rooms: rooms,
               active_room_id: nil,
               active_room: nil,
               messages: [],
               notice: "Left channel."
           }}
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
    {:ok, %{messages: older, has_more?: has_more?}} =
      Chat.list_messages_page(state.scope, state.active_room_id,
        limit: @page_limit,
        before_id: oldest.id
      )

    %{
      state
      | messages: older ++ state.messages,
        has_more_messages: has_more?,
        notice: "Loaded #{length(older)} older message(s)."
    }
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
    {messages, has_more?} = load_initial_page(state.scope, new_room_id)
    rooms = Chat.list_sidebar_rooms(state.scope)
    idx = Enum.find_index(rooms, &(&1.id == new_room_id)) || 0
    active_entry = Enum.at(rooms, idx)

    %{
      state
      | rooms: rooms,
        active_room_id: new_room_id,
        active_room: active_entry && active_entry.room,
        messages: messages,
        has_more_messages: has_more?,
        selected_room_idx: idx,
        typing_users: %{},
        scroll_back: 0
    }
  end

  defp split_body_panes(body_rect, width) when width >= 80 do
    [rooms, center, users] =
      Layout.split(body_rect, :horizontal, [{:length, 26}, {:fill, 1}, {:length, 24}])

    %{rooms: rooms, center: center, users: users}
  end

  defp split_body_panes(body_rect, _width) do
    [rooms, center] = Layout.split(body_rect, :horizontal, [{:length, 22}, {:fill, 1}])
    %{rooms: rooms, center: center, users: nil}
  end

  defp render_header(state) do
    active_label = current_room_label(state)
    topic = (state.active_room && state.active_room.topic) || "no topic"

    line =
      Line.new([
        Span.new(" Freechat ", style: %Style{fg: :black, bg: :cyan, modifiers: [:bold]}),
        Span.new(" @#{state.user.username} ", style: %Style{fg: :green, modifiers: [:bold]}),
        Span.new("· #{active_label} ", style: %Style{fg: :white, modifiers: [:bold]}),
        Span.new("(#{topic}) ", style: %Style{fg: :dark_gray}),
        Span.new("· node:#{node()} ", style: %Style{fg: :yellow}),
        Span.new("· Tab:pane Enter:send Ctrl+Q:quit", style: %Style{fg: :dark_gray})
      ])

    %Paragraph{
      text: [line],
      block: %Block{
        title: "Freechat SSH TUI",
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :cyan}
      }
    }
  end

  defp render_rooms_sidebar(state) do
    items =
      Enum.map(state.rooms, fn room ->
        marker = if room.unread?, do: "● ", else: "  "
        prefix = if room.kind == :private, do: "🔒 ", else: ""

        mention_tag =
          if Map.get(room, :mention_count, 0) > 0, do: " @#{room.mention_count}", else: ""

        active? = room.id == state.active_room_id

        style =
          cond do
            active? -> %Style{fg: :cyan, modifiers: [:bold]}
            room.unread? -> %Style{fg: :yellow, modifiers: [:bold]}
            true -> %Style{fg: :gray}
          end

        Line.new([Span.new("#{marker}#{prefix}#{room.label}#{mention_tag}", style: style)])
      end)

    %TuiList{
      items: items,
      selected: state.selected_room_idx,
      highlight_symbol: "▸ ",
      highlight_style: %Style{fg: :black, bg: :cyan, modifiers: [:bold]},
      block: %Block{
        title: "Rooms [#{length(state.rooms)}]",
        borders: [:all],
        border_type: :rounded,
        border_style: pane_border_style(state.focus == :rooms)
      }
    }
  end

  defp render_center_pane(state, center_rect) do
    status_line = status_banner_text(state)

    if status_line do
      [timeline_rect, notice_rect, composer_rect] =
        Layout.split(center_rect, :vertical, [{:fill, 1}, {:length, 1}, {:length, 3}])

      notice_widget = %Paragraph{
        text: [Line.new([Span.new(" " <> status_line, style: %Style{fg: :yellow})])]
      }

      [
        {render_timeline(state, timeline_rect), timeline_rect},
        {notice_widget, notice_rect},
        {render_composer(state), composer_rect}
      ]
    else
      [timeline_rect, composer_rect] =
        Layout.split(center_rect, :vertical, [{:fill, 1}, {:length, 3}])

      [
        {render_timeline(state, timeline_rect), timeline_rect},
        {render_composer(state), composer_rect}
      ]
    end
  end

  defp status_banner_text(state) do
    cond do
      map_size(state.typing_users) > 0 ->
        names = state.typing_users |> Map.values() |> Enum.map_join(", ", &"@#{&1.username}")
        "#{names} typing..."

      is_binary(state.notice) ->
        state.notice

      true ->
        nil
    end
  end

  defp render_timeline(state, rect) do
    lines =
      case state.messages do
        [] ->
          [
            Line.new([
              Span.new("No messages yet. Say hello or type /help!", style: %Style{fg: :dark_gray})
            ])
          ]

        msgs ->
          Enum.map(msgs, &format_message_line/1)
      end

    inner_width = max(rect.width - 2, 1)
    inner_height = max(rect.height - 2, 1)
    total_rows = Enum.reduce(lines, 0, fn line, acc -> acc + wrapped_rows(line, inner_width) end)
    max_scroll = max(total_rows - inner_height, 0)
    scroll_row = max(max_scroll - state.scroll_back, 0)

    %Paragraph{
      text: lines,
      wrap: true,
      scroll: {scroll_row, 0},
      block: %Block{
        title: current_room_label(state),
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :dark_gray}
      }
    }
  end

  defp render_composer(state) do
    %TextInput{
      state: state.input,
      placeholder: "Message #{current_room_label(state)} or /help...",
      placeholder_style: %Style{fg: :dark_gray},
      cursor_style: %Style{modifiers: [:reversed]},
      block: %Block{
        title: "Composer",
        borders: [:all],
        border_type: :rounded,
        border_style: pane_border_style(state.focus == :composer)
      }
    }
  end

  defp render_users_sidebar(state) do
    items =
      Enum.map(state.online_users, fn entry ->
        badges = Enum.map_join(entry.transports, ",", &Atom.to_string/1)

        Line.new([
          Span.new("● ", style: %Style{fg: :green}),
          Span.new(entry.username, style: %Style{fg: :white}),
          Span.new(" [#{badges}]", style: %Style{fg: :dark_gray})
        ])
      end)

    %TuiList{
      items: items,
      selected: state.selected_user_idx,
      highlight_symbol: "▸ ",
      highlight_style: %Style{fg: :black, bg: :green, modifiers: [:bold]},
      block: %Block{
        title: "Online [#{length(state.online_users)}]",
        borders: [:all],
        border_type: :rounded,
        border_style: pane_border_style(state.focus == :users)
      }
    }
  end

  defp format_message_line(message) do
    ts = Calendar.strftime(message.inserted_at, "%H:%M")
    username = (message.user && message.user.username) || "unknown"
    origin_tag = Atom.to_string(message.origin)
    origin_color = if message.origin == :ssh, do: :green, else: :magenta

    spans = [
      Span.new("[#{ts}] ", style: %Style{fg: :dark_gray}),
      Span.new("<#{username}", style: %Style{fg: :cyan, modifiers: [:bold]}),
      Span.new("·#{origin_tag}", style: %Style{fg: origin_color}),
      Span.new("> ", style: %Style{fg: :cyan, modifiers: [:bold]}),
      Span.new(message.body, style: %Style{fg: :white})
    ]

    spans =
      if message.edited_at do
        spans ++ [Span.new(" (edited)", style: %Style{fg: :dark_gray})]
      else
        spans
      end

    Line.new(spans)
  end

  defp latest_own_message(state) do
    state.messages
    |> Enum.reverse()
    |> Enum.find(&(&1.user_id == state.user.id))
  end

  defp first_token(text) do
    text |> String.split(~r/\s+/, parts: 2) |> List.first("")
  end

  defp split_first_token(text) do
    case String.split(text, ~r/\s+/, parts: 2) do
      [first] -> {first, ""}
      [first, rest] -> {first, String.trim(rest)}
    end
  end

  defp current_room_label(state) do
    case Enum.find(state.rooms, &(&1.id == state.active_room_id)) do
      nil -> "#freechat"
      entry -> entry.label
    end
  end

  defp pane_border_style(true), do: %Style{fg: :cyan, modifiers: [:bold]}
  defp pane_border_style(false), do: %Style{fg: :dark_gray}

  defp wrapped_rows(%Line{spans: spans}, inner_width) do
    char_len = Enum.reduce(spans, 0, fn span, acc -> acc + String.length(span.content) end)
    div(max(char_len - 1, 0), max(inner_width, 1)) + 1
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
