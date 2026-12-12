defmodule Freechat.TUI.ChatApp do
  @moduledoc """
  Interactive SSH Terminal UI built with `ExRatatui.App` sharing `Freechat.Chat`,
  `Freechat.Accounts`, `Phoenix.PubSub`, and `FreechatWeb.Presence` with the web UI.
  """

  use ExRatatui.App

  alias ExRatatui.Event.{Key, Paste}
  alias ExRatatui.Widgets.SlashCommands.Command
  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.TUI.Renderer
  alias FreechatWeb.Presence

  @type focus_pane :: :composer | :rooms | :users

  @page_limit 50
  @typing_throttle_ms 2_000
  @typing_ttl_ms 4_000

  @commands [
    %Command{name: "help", description: "Show keyboard shortcuts and commands", aliases: ["h"]},
    %Command{name: "join", description: "Join a public #channel"},
    %Command{name: "create", description: "Create a public #channel [topic]"},
    %Command{name: "private", description: "Create a private #channel [topic]"},
    %Command{name: "invite", description: "Invite @user to the current channel"},
    %Command{name: "dm", description: "Open or create a 1:1 DM with @user"},
    %Command{name: "topic", description: "Update the active channel topic"},
    %Command{name: "search", description: "Full-text search across your rooms"},
    %Command{name: "older", description: "Load older message history"},
    %Command{name: "edit", description: "Edit your latest message in this room"},
    %Command{name: "delete", description: "Delete your latest message in this room"},
    %Command{name: "members", description: "List members of the active room"},
    %Command{name: "leave", description: "Leave the active channel"},
    %Command{name: "rooms", description: "List unjoined public channels"},
    %Command{name: "quit", description: "Disconnect from SSH TUI", aliases: ["q"]}
  ]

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
          rooms: rooms,
          active_room_id: active_room_id,
          active_room: active_room,
          messages: messages,
          has_more_messages: has_more?,
          online_users: Presence.list_online_users(),
          input: ExRatatui.text_input_new(),
          input_value: "",
          focus: :composer,
          selected_room_idx: 0,
          selected_user_idx: 0,
          scroll_back: 0,
          typing_users: %{},
          last_typing_sent_at: nil,
          notice: "Welcome to Freechat SSH! Type /help or press F1 for commands.",
          popup: nil,
          autocomplete_idx: 0,
          autocomplete_dismissed: false
        }

        {:ok, state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def render(state, frame) do
    Renderer.render_frame(state, frame, @commands)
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

  def handle_event(%Key{kind: kind} = key, state) when kind in ["press", "repeat"] do
    route_key_event(key, state)
  end

  def handle_event(%Paste{content: content}, %{popup: nil, focus: :composer} = state) do
    :ok = ExRatatui.text_input_insert_str(state.input, content)
    {:noreply, sync_input(state)}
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

  defp route_key_event(%Key{code: code}, %{popup: %{}} = state)
       when code in ["esc", "q", "enter", "f1"] do
    {:noreply, %{state | popup: nil}}
  end

  defp route_key_event(_key, %{popup: %{}} = state), do: {:noreply, state}

  defp route_key_event(%Key{code: "f1"}, state), do: {:noreply, open_help_popup(state)}

  defp route_key_event(%Key{code: "tab", kind: "press"}, state) do
    case Renderer.matching_commands(state, @commands) do
      [] -> {:noreply, cycle_focus(state, :forward)}
      matches -> {:noreply, complete_slash_command(state, matches)}
    end
  end

  defp route_key_event(%Key{code: "back_tab", kind: "press"}, state) do
    {:noreply, cycle_focus(state, :backward)}
  end

  defp route_key_event(%Key{} = key, state), do: handle_focused_key(key, state)

  defp cycle_focus(state, :forward) do
    next_focus =
      case state.focus do
        :composer -> :rooms
        :rooms -> :users
        :users -> :composer
      end

    %{state | focus: next_focus}
  end

  defp cycle_focus(state, :backward) do
    prev_focus =
      case state.focus do
        :composer -> :users
        :users -> :rooms
        :rooms -> :composer
      end

    %{state | focus: prev_focus}
  end

  defp complete_slash_command(state, matches) do
    idx = min(state.autocomplete_idx, length(matches) - 1)
    cmd = Enum.at(matches, idx) || hd(matches)
    completed = "/#{cmd.name} "
    :ok = ExRatatui.text_input_set_value(state.input, completed)

    %{state | input_value: completed, autocomplete_idx: 0, autocomplete_dismissed: false}
  end

  defp handle_autocomplete_key("up", _matches, state) do
    %{state | autocomplete_idx: max(state.autocomplete_idx - 1, 0)}
  end

  defp handle_autocomplete_key("down", matches, state) do
    %{state | autocomplete_idx: min(state.autocomplete_idx + 1, length(matches) - 1)}
  end

  defp handle_autocomplete_key("esc", _matches, state) do
    %{state | autocomplete_dismissed: true}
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
    matches = Renderer.matching_commands(state, @commands)

    if matches != [] and key.code in ["up", "down", "esc"] do
      {:noreply, handle_autocomplete_key(key.code, matches, state)}
    else
      handle_composer_key(key, state)
    end
  end

  defp handle_composer_key(%Key{} = key, state) do
    case key.code do
      "page_up" ->
        handle_page_up(state)

      "page_down" ->
        {:noreply, %{state | scroll_back: max(state.scroll_back - 5, 0)}}

      "enter" ->
        submit_composer(state)

      code when code in ["backspace", "delete", "left", "right", "home", "end"] ->
        :ok = ExRatatui.text_input_handle_key(state.input, code)
        {:noreply, sync_input(state)}

      code ->
        handle_composer_char(code, key.modifiers, state)
    end
  end

  defp handle_composer_char(code, modifiers, state) do
    if printable_key?(code, modifiers) do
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
      state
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
    case Chat.send_message(state.scope, state.active_room_id, text, :ssh) do
      {:ok, message} ->
        messages = append_unique_message(state.messages, message)
        rooms = Chat.list_sidebar_rooms(state.scope)
        {:noreply, %{state | messages: messages, rooms: rooms, scroll_back: 0, notice: nil}}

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

  defp dispatch_command("/edit", body, state) when body != "",
    do: handle_edit_command(state, body)

  defp dispatch_command("/delete", _arg, state), do: handle_delete_command(state)
  defp dispatch_command("/members", _arg, state), do: handle_members_command(state)
  defp dispatch_command("/leave", _arg, state), do: handle_leave_command(state)

  defp dispatch_command(_cmd, _arg, state) do
    {:noreply, %{state | notice: "Unknown or incomplete command. Type /help or press F1."}}
  end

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

    - **Tab / Shift+Tab**: Cycle focus between Composer, Rooms, and Online Users
    - **j / k** or **Up / Down**: Navigate lists or slash-command autocomplete
    - **PageUp / PageDown**: Scroll timeline history (`/older` loads earlier history)
    - **F1**: Open this help overlay (`Esc`, `q`, or `Enter` to close)
    - **Ctrl+Q** or **Ctrl+C**: Disconnect cleanly

    ## Slash Commands

    - `/join #room` · `/create #room [topic]` · `/private #room [topic]`
    - `/invite @user` · `/dm @user` · `/topic <text>`
    - `/search <query>` · `/older` · `/edit <text>` · `/delete`
    - `/members` · `/leave` · `/rooms` · `/quit`
    """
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
    hits = Chat.search_messages(state.scope, query, limit: 10)

    {notice, markdown} =
      case hits do
        [] ->
          {"No results for '#{query}'.", "No messages matched `#{query}` across your rooms."}

        results ->
          summary = Enum.map_join(results, " | ", &"#{&1.room_label}: #{&1.snippet}")

          md_lines =
            Enum.map_join(results, "\n", fn hit ->
              username = (hit.message.user && hit.message.user.username) || "unknown"
              ts = Calendar.strftime(hit.message.inserted_at, "%Y-%m-%d %H:%M")
              "- **#{hit.room_label}** (`@#{username}` · #{ts}): #{hit.snippet}"
            end)

          {"Search (#{length(results)}): #{summary}",
           "### Results for `#{query}` (#{length(results)})\n\n#{md_lines}"}
      end

    {:noreply, %{state | notice: notice, popup: %{title: "Search: #{query}", markdown: markdown}}}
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

        md_lines =
          Enum.map_join(members, "\n", fn entry ->
            role_tag = if entry.role == :owner, do: " **(owner)**", else: ""
            display = if entry.user.display_name, do: " — #{entry.user.display_name}", else: ""
            "- `@#{entry.user.username}`#{role_tag}#{display}"
          end)

        {:noreply,
         %{
           state
           | notice: "Members [#{length(members)}]: #{names}",
             popup: %{title: "Room Members (#{length(members)})", markdown: md_lines}
         }}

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
