defmodule Freechat.TUI.ChatApp.CommandHandlers do
  @moduledoc """
  Slash command dispatch, handler implementations, and help overlay rendering
  for `Freechat.TUI.ChatApp`.
  """

  alias Freechat.Accounts
  alias Freechat.Accounts.Scope
  alias Freechat.Chat
  alias Freechat.TUI.ChatApp.{Media, Notifications, ProfileSync, Rooms}
  alias Freechat.TUI.{Commands, TextWrap, Timeline}

  @doc """
  Parses and executes a slash command string against `state`.
  """
  def run(command, state) do
    case String.split(command, ~r/\s+/, parts: 2) do
      [cmd] -> dispatch_command(cmd, "", state)
      [cmd, rest] -> dispatch_command(cmd, String.trim(rest), state)
    end
  end

  @doc """
  Opens the Freechat SSH help overlay popup.
  """
  def open_help_popup(state) do
    %{
      state
      | popup: %{title: "Freechat SSH Help", markdown: help_markdown()},
        notice: "Help overlay open (press Esc, q, or Enter to close)."
    }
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
    do: {:noreply, Rooms.open_dm(state, first_token(target))}

  defp dispatch_command("/topic", topic, state), do: handle_topic_command(state, topic)

  defp dispatch_command("/search", query, state) when query != "",
    do: handle_search_command(state, query)

  defp dispatch_command("/older", _arg, state), do: {:noreply, Rooms.load_older_messages(state)}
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
    case Rooms.resolve_target_message(state, target) do
      {:ok, msg} -> Rooms.toggle_reaction_on_message(state, msg, raw_emoji)
      {:error, notice} -> {:noreply, %{state | notice: notice}}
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
    case Rooms.resolve_target_message(state, target) do
      {:ok, msg} -> {:noreply, Rooms.enter_reply_mode(state, msg)}
      {:error, notice} -> {:noreply, %{state | notice: notice}}
    end
  end

  defp send_immediate_reply(state, target, text) do
    case Rooms.resolve_target_message(state, target) do
      {:ok, msg} ->
        reply_ref = Rooms.build_reply_ref(msg, state.message_tags)
        Rooms.send_active_message(%{state | reply_to: reply_ref}, text)

      {:error, notice} ->
        {:noreply, %{state | notice: notice}}
    end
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
    case Rooms.resolve_target_message(state, target) do
      {:ok, msg} -> Rooms.edit_target_message(state, msg, new_body)
      {:error, notice} -> {:noreply, %{state | notice: notice}}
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
    case Rooms.resolve_target_message(state, target) do
      {:ok, msg} -> Rooms.delete_target_message(state, msg)
      {:error, notice} -> {:noreply, %{state | notice: notice}}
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

        next_state =
          %{
            state
            | user: updated_user,
              scope: Scope.for_user(updated_user),
              bell_mode: new_mode,
              activity_bell_ts: activity_bell_ts,
              notice: "Terminal bell mode set to #{new_mode}."
          }
          |> ProfileSync.record_applied(updated_user)

        {:noreply, next_state}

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
        {:noreply, state |> ProfileSync.apply_update(updated_user) |> Map.put(:notice, notice)}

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
    case Media.latest_attachment_message(state.messages) do
      nil -> {:noreply, %{state | notice: "No image attachments in this room to view."}}
      msg -> {:noreply, Media.open_lightbox(state, msg)}
    end
  end

  defp resolve_and_view(state, target) do
    case Rooms.resolve_target_message(state, target) do
      {:ok, msg} -> {:noreply, Media.open_lightbox(state, msg)}
      {:error, notice} -> {:noreply, %{state | notice: notice}}
    end
  end

  defp handle_imgproto_command(state, args) do
    case Commands.parse_imgproto(args) do
      {:ok, :show} ->
        eff = Timeline.effective_image_protocol(state)

        {:noreply,
         %{
           state
           | notice:
               "Image protocol: #{state.image_protocol_mode} (effective: #{eff}). " <>
                 "Options: auto|halfblocks|kitty|sixel|iterm2|off."
         }}

      {:ok, mode} ->
        {:noreply, Media.apply_imgproto_mode(state, mode)}

      {:error, :invalid_protocol, raw} ->
        {:noreply,
         %{
           state
           | notice:
               "Invalid image protocol '#{raw}'. Use: auto, halfblocks, kitty, sixel, iterm2, or off."
         }}
    end
  end

  defp handle_join_command(state, target) do
    case Chat.join_public_room(state.scope, target) do
      {:ok, room} ->
        {:noreply,
         state
         |> Rooms.switch_room(room.id)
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
         |> Rooms.switch_room(room.id)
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
         |> ProfileSync.seed_members(members)}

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
           state
           |> Notifications.put_rooms(rooms)
           |> Rooms.switch_room(next_id)
           |> Map.put(:notice, "Left channel.")}
        else
          {:noreply,
           state
           |> Notifications.put_rooms(rooms)
           |> Rooms.clear_active_room()
           |> Map.put(:notice, "Left channel.")}
        end

      {:error, :cannot_leave_general} ->
        {:noreply, %{state | notice: "Cannot leave #general."}}

      {:error, :cannot_leave_dm} ->
        {:noreply, %{state | notice: "Cannot leave a 1:1 DM."}}

      {:error, reason} ->
        {:noreply, %{state | notice: "Could not leave room: #{inspect(reason)}"}}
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

  defp first_token(text) do
    text |> String.split(~r/\s+/, parts: 2) |> List.first("")
  end

  defp split_first_token(text) do
    case String.split(text, ~r/\s+/, parts: 2) do
      [first] -> {first, ""}
      [first, rest] -> {first, String.trim(rest)}
    end
  end

  defp format_errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _opts} -> msg end)
    |> Enum.map_join("; ", fn {field, errs} -> "#{field}: #{Enum.join(errs, ", ")}" end)
  end
end
