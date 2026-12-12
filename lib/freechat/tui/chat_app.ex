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

        messages =
          if active_room_id do
            {:ok, msgs} = Chat.list_messages(scope, active_room_id, limit: 100)
            :ok = Chat.mark_room_read(scope, active_room_id)
            msgs
          else
            []
          end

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
          online_users: Presence.list_online_users(),
          input: ExRatatui.text_input_new(),
          focus: :composer,
          selected_room_idx: 0,
          selected_user_idx: 0,
          scroll_back: 0,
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
    {center_widgets} = render_center_pane(state, panes.center)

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
      {:noreply, %{state | messages: messages, rooms: rooms, scroll_back: 0}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:room_activity, _room_id, _inserted_at}, state) do
    {:noreply, %{state | rooms: Chat.list_sidebar_rooms(state.scope)}}
  end

  def handle_info({:room_added, _room}, state) do
    {:noreply, %{state | rooms: Chat.list_sidebar_rooms(state.scope)}}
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
        {:noreply, %{state | scroll_back: state.scroll_back + 5}}

      "page_down" ->
        {:noreply, %{state | scroll_back: max(state.scroll_back - 5, 0)}}

      "enter" ->
        submit_composer(state)

      code when code in ["backspace", "delete", "left", "right", "home", "end"] ->
        :ok = ExRatatui.text_input_handle_key(state.input, code)
        {:noreply, state}

      code ->
        if printable_key?(code, key.modifiers) do
          :ok = ExRatatui.text_input_handle_key(state.input, code)
        end

        {:noreply, state}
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
    command
    |> String.split(~r/\s+/, parts: 3)
    |> dispatch_command(state)
  end

  defp dispatch_command(["/quit" | _], state), do: {:stop, state}

  defp dispatch_command(["/help" | _], state) do
    {:noreply,
     %{
       state
       | notice:
           "/join #room | /create #room [topic] | /private #room [topic] | /invite @user | /dm @user | /topic <text> | /rooms | /quit"
     }}
  end

  defp dispatch_command(["/rooms" | _], state) do
    discoverable = Chat.list_discoverable_public_rooms(state.scope)

    msg =
      case discoverable do
        [] -> "No unjoined public channels."
        list -> "Discoverable: " <> Enum.map_join(list, ", ", &"##{&1.name}")
      end

    {:noreply, %{state | notice: msg}}
  end

  defp dispatch_command(["/join", target | _], state), do: handle_join_command(state, target)

  defp dispatch_command(["/create", name | rest], state) do
    handle_create_command(state, name, Enum.join(rest, " "), :public)
  end

  defp dispatch_command(["/private", name | rest], state) do
    handle_create_command(state, name, Enum.join(rest, " "), :private)
  end

  defp dispatch_command(["/invite", target | _], state), do: handle_invite_command(state, target)
  defp dispatch_command(["/dm", target | _], state), do: {:noreply, open_dm(state, target)}

  defp dispatch_command(["/topic" | rest], state) do
    handle_topic_command(state, Enum.join(rest, " "))
  end

  defp dispatch_command(_parts, state) do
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
    :ok = Chat.mark_room_read(state.scope, new_room_id)
    rooms = Chat.list_sidebar_rooms(state.scope)
    {:ok, messages} = Chat.list_messages(state.scope, new_room_id, limit: 100)
    idx = Enum.find_index(rooms, &(&1.id == new_room_id)) || 0
    active_entry = Enum.at(rooms, idx)

    %{
      state
      | rooms: rooms,
        active_room_id: new_room_id,
        active_room: active_entry && active_entry.room,
        messages: messages,
        selected_room_idx: idx,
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
        active? = room.id == state.active_room_id

        style =
          cond do
            active? -> %Style{fg: :cyan, modifiers: [:bold]}
            room.unread? -> %Style{fg: :yellow, modifiers: [:bold]}
            true -> %Style{fg: :gray}
          end

        Line.new([Span.new("#{marker}#{prefix}#{room.label}", style: style)])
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
    if state.notice do
      [timeline_rect, notice_rect, composer_rect] =
        Layout.split(center_rect, :vertical, [{:fill, 1}, {:length, 1}, {:length, 3}])

      notice_widget = %Paragraph{
        text: [Line.new([Span.new(" " <> state.notice, style: %Style{fg: :yellow})])]
      }

      {[
         {render_timeline(state, timeline_rect), timeline_rect},
         {notice_widget, notice_rect},
         {render_composer(state), composer_rect}
       ]}
    else
      [timeline_rect, composer_rect] =
        Layout.split(center_rect, :vertical, [{:fill, 1}, {:length, 3}])

      {[
         {render_timeline(state, timeline_rect), timeline_rect},
         {render_composer(state), composer_rect}
       ]}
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

    Line.new([
      Span.new("[#{ts}] ", style: %Style{fg: :dark_gray}),
      Span.new("<#{username}", style: %Style{fg: :cyan, modifiers: [:bold]}),
      Span.new("·#{origin_tag}", style: %Style{fg: origin_color}),
      Span.new("> ", style: %Style{fg: :cyan, modifiers: [:bold]}),
      Span.new(message.body, style: %Style{fg: :white})
    ])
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
