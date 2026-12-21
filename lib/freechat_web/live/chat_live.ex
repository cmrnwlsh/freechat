defmodule FreechatWeb.ChatLive do
  @moduledoc """
  3-column real-time Phoenix LiveView chat workspace sharing channels, DMs,
  reactions, threaded replies, unread tracking, browser notifications, live
  profile/status sync, FTS5 search, edits/deletes with two-step confirmation,
  auto-growing composer with `@username` mention autocomplete, image uploads
  with full-screen lightbox, typing indicators, and `Phoenix.Presence`
  (`web` / `ssh`) with the SSH TUI.
  """

  use FreechatWeb, :live_view

  import FreechatWeb.ChatComponents
  import FreechatWeb.ComposerComponents
  import FreechatWeb.MessageComponents

  alias Ecto.Changeset
  alias Freechat.Accounts
  alias Freechat.Accounts.User
  alias Freechat.Chat
  alias Freechat.Chat.Message
  alias Freechat.Chat.MessageAttachment
  alias Freechat.Chat.Room
  alias FreechatWeb.Presence
  alias Phoenix.PubSub
  alias Phoenix.Socket.Broadcast

  @page_limit 50
  @typing_throttle_ms 2_000
  @typing_ttl_ms 4_000

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    :ok = Chat.ensure_user_default_memberships(scope)

    if connected?(socket) do
      :ok = Chat.subscribe_user(scope, nil)
      :ok = PubSub.subscribe(Freechat.PubSub, Presence.topic())
      :ok = PubSub.subscribe(Freechat.PubSub, Accounts.profiles_topic())
      {:ok, _} = Presence.track_session(self(), scope.user, :web)
    end

    rooms = Chat.list_sidebar_rooms(scope)
    discoverable_rooms = Chat.list_discoverable_public_rooms(scope)

    {:ok,
     socket
     |> assign(:current_user, scope.user)
     |> assign(:discoverable_rooms, discoverable_rooms)
     |> assign(:online_users, Presence.list_online_users())
     |> assign(:active_room_id, nil)
     |> assign(:active_room, nil)
     |> assign(:active_entry, nil)
     |> assign(:tab_visible, initial_tab_visible(socket))
     |> assign(:has_more_messages, false)
     |> assign(:oldest_message_id, nil)
     |> assign(:oldest_message_inserted_at, nil)
     |> assign(:editing_message, nil)
     |> assign(:replying_to, nil)
     |> assign(:reaction_picker_message_id, nil)
     |> assign(:confirming_delete_message_id, nil)
     |> assign(:lightbox_attachment, nil)
     |> assign(:unread_divider_message_id, nil)
     |> assign(:typing_users, %{})
     |> assign(:last_typing_sent_at, nil)
     |> assign(:room_members, [])
     |> assign(:mention_candidates, [])
     |> assign(:mention_candidates_json, "[]")
     |> assign(:composer_reset_seq, 0)
     |> assign(:consumed_upload_refs, MapSet.new())
     |> assign(:user_profile_versions, initial_profile_versions(scope.user, rooms))
     |> assign(:search_results, [])
     |> assign(:modal, nil)
     |> assign(:modal_error, nil)
     |> assign(:mobile_drawer, nil)
     |> assign(:message_form, to_form(%{"body" => ""}, as: "message"))
     |> assign(:edit_form, to_form(%{"body" => ""}, as: "edit"))
     |> assign(:search_form, to_form(%{"query" => ""}, as: "search"))
     |> assign(
       :channel_form,
       to_form(%{"name" => "", "topic" => "", "kind" => "public"}, as: "channel")
     )
     |> assign(:dm_form, to_form(%{"username" => ""}, as: "dm"))
     |> assign(:invite_form, to_form(%{"username" => ""}, as: "invite"))
     |> assign(:topic_form, to_form(%{"topic" => ""}, as: "topic"))
     |> allow_upload(:images,
       accept: ~w(.png .jpg .jpeg .gif .webp),
       max_entries: 4,
       max_file_size: max_image_upload_bytes(),
       auto_upload: true,
       validator: &validate_upload_entry/1
     )
     |> assign_rooms_and_title(rooms)
     |> stream(:messages, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    scope = socket.assigns.current_scope
    rooms = Chat.list_sidebar_rooms(scope)

    case resolve_target_room(scope, params["room_id"], rooms) do
      {:ok, room_id} ->
        {:noreply, activate_room(socket, scope, room_id)}

      {:error, :redirect_home} ->
        {:noreply,
         socket
         |> put_flash(:error, "Room not found or access denied.")
         |> push_patch(to: ~p"/")}

      :empty ->
        {:noreply, socket |> clear_active_room() |> assign_rooms_and_title(rooms)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id="chat-workspace"
      phx-hook="GlobalShortcuts"
      class="fixed inset-0 flex flex-col bg-zinc-950 text-zinc-100 overflow-hidden overscroll-none"
    >
      <div
        id="tab-visibility-tracker"
        phx-hook="TabVisibility"
        class="hidden"
        aria-hidden="true"
      >
      </div>

      <Layouts.flash_group flash={@flash} />

      <div class="flex-1 flex min-h-0 relative">
        <div
          :if={@mobile_drawer}
          id="mobile-drawer-backdrop"
          phx-click="close_overlays"
          class="fixed inset-0 z-30 bg-black/60 backdrop-blur-xs lg:hidden"
        />

        <.sidebar_nav
          rooms={@rooms}
          active_room_id={@active_room_id}
          current_user={@current_user}
          mobile_open={@mobile_drawer == :nav}
        />

        <section
          phx-drop-target={@active_room && @uploads.images.ref}
          class="flex-1 flex flex-col min-w-0 min-h-0 overflow-hidden bg-zinc-950"
        >
          <.room_header active_room={@active_room} active_entry={@active_entry} />

          <div class="relative flex-1 min-h-0 flex flex-col">
            <div
              id="messages-scroll-container"
              phx-hook="ChatScroll"
              data-room-id={@active_room_id || ""}
              data-oldest-id={@oldest_message_id || ""}
              class="flex-1 min-h-0 overflow-y-auto overscroll-contain px-4 sm:px-6 py-4 space-y-4 chat-scroll"
            >
              <div :if={@has_more_messages} class="flex justify-center pb-2">
                <.button
                  type="button"
                  id="load-older-btn"
                  variant="secondary"
                  phx-click="load_older_messages"
                >
                  Load older messages
                </.button>
              </div>

              <div id="messages-timeline" phx-update="stream" class="space-y-4">
                <.message_item
                  :for={{dom_id, message} <- @streams.messages}
                  id={dom_id}
                  message={message}
                  current_user={@current_user}
                  active_entry={@active_entry}
                  show_unread_divider={@unread_divider_message_id == message.id}
                  reaction_picker_open={@reaction_picker_message_id == message.id}
                  confirming_delete={@confirming_delete_message_id == message.id}
                />
              </div>
            </div>

            <button
              type="button"
              id="jump-to-bottom-btn"
              phx-update="ignore"
              hidden
              aria-label="Jump to bottom"
              class={[
                "absolute bottom-3 right-4 sm:right-6 z-20 inline-flex items-center gap-1.5",
                "min-h-9 rounded-full border border-indigo-500/40 bg-zinc-900/95 px-3 py-1.5",
                "text-xs font-medium text-indigo-200 shadow-lg backdrop-blur",
                "hover:bg-zinc-800 hover:text-white cursor-pointer"
              ]}
            >
              <.icon name="hero-arrow-down-mini" class="size-3.5" />
              <span>Jump to bottom</span>
            </button>
          </div>

          <.chat_composer
            :if={@active_room}
            active_entry={@active_entry}
            typing_users={@typing_users}
            replying_to={@replying_to}
            editing_message={@editing_message}
            edit_form={@edit_form}
            message_form={@message_form}
            mention_candidates_json={@mention_candidates_json}
            composer_reset_seq={@composer_reset_seq}
            image_upload={@uploads.images}
            consumed_upload_refs={@consumed_upload_refs}
          />
        </section>

        <.presence_sidebar
          online_users={@online_users}
          current_user={@current_user}
          mobile_open={@mobile_drawer == :users}
        />
      </div>

      <.chat_modal
        :if={@modal}
        modal={@modal}
        modal_error={@modal_error}
        channel_form={@channel_form}
        dm_form={@dm_form}
        invite_form={@invite_form}
        topic_form={@topic_form}
        search_form={@search_form}
        search_results={@search_results}
        room_members={@room_members}
        discoverable_rooms={@discoverable_rooms}
        active_room={@active_room}
      />

      <.image_lightbox :if={@lightbox_attachment} lightbox={@lightbox_attachment} />
    </div>
    """
  end

  @impl true
  def handle_event("send_message", %{"message" => %{"body" => body}}, socket)
      when is_binary(body) do
    room_id = socket.assigns.active_room_id

    if is_binary(room_id) and String.valid?(body) do
      handle_send_message_submit(socket, room_id, body)
    else
      {:noreply, socket}
    end
  end

  def handle_event("send_message", _params, socket), do: {:noreply, socket}

  def handle_event("typing", %{"message" => %{"body" => body}} = params, socket)
      when is_binary(body) do
    if String.valid?(body) do
      upload_target? = params["_target"] == ["images"]
      handle_valid_typing(socket, body, upload_target?)
    else
      {:noreply, socket}
    end
  end

  def handle_event("typing", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_upload", %{"ref" => ref}, socket) when is_binary(ref) do
    {:noreply, safe_cancel_upload(socket, ref)}
  end

  def handle_event("cancel_upload", _params, socket), do: {:noreply, socket}

  def handle_event("load_older_messages", _params, socket) do
    scope = socket.assigns.current_scope
    room_id = socket.assigns.active_room_id
    before_id = socket.assigns.oldest_message_id
    before_inserted_at = socket.assigns.oldest_message_inserted_at

    if is_binary(room_id) and (is_binary(before_id) or match?(%DateTime{}, before_inserted_at)) do
      do_load_older_messages(socket, scope, room_id, before_id, before_inserted_at)
    else
      {:noreply, assign(socket, :has_more_messages, false)}
    end
  end

  def handle_event("start_edit_message", %{"id" => message_id}, socket)
      when is_binary(message_id) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    with true <- is_binary(active_room_id) and String.valid?(message_id),
         {:ok, %Message{room_id: ^active_room_id, user_id: uid} = msg}
         when uid == scope.user.id <- Chat.get_message(scope, message_id) do
      {:noreply,
       socket
       |> clear_confirming_delete(scope)
       |> merge_message_profile_versions(msg)
       |> assign(:editing_message, msg)
       |> assign(:edit_form, to_form(%{"body" => msg.body}, as: "edit"))}
    else
      {:error, :unauthorized} ->
        {:noreply, maybe_recover_inaccessible_room(socket, scope, active_room_id)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("start_edit_message", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_edit_message", _params, socket) do
    {:noreply,
     assign(socket, editing_message: nil, edit_form: to_form(%{"body" => ""}, as: "edit"))}
  end

  def handle_event("save_edit_message", %{"edit" => %{"body" => body}}, socket)
      when is_binary(body) do
    with true <- String.valid?(body),
         %{id: message_id} <- socket.assigns.editing_message do
      do_save_edit_message(socket, message_id, body)
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("save_edit_message", _params, socket), do: {:noreply, socket}

  def handle_event("request_delete_message", %{"id" => message_id}, socket)
      when is_binary(message_id) do
    if String.valid?(message_id) do
      do_request_delete_message(socket, message_id)
    else
      {:noreply, socket}
    end
  end

  def handle_event("request_delete_message", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_delete_message", _params, socket) do
    scope = socket.assigns.current_scope
    prev_id = socket.assigns.confirming_delete_message_id

    {:noreply,
     socket
     |> assign(:confirming_delete_message_id, nil)
     |> refresh_stream_messages_or_recover(scope, [prev_id])}
  end

  def handle_event("confirm_delete_message", %{"id" => message_id}, socket)
      when is_binary(message_id) do
    if String.valid?(message_id) do
      do_confirm_delete_message(socket, message_id)
    else
      {:noreply, socket}
    end
  end

  def handle_event("confirm_delete_message", _params, socket), do: {:noreply, socket}

  def handle_event("delete_message", _params, socket), do: {:noreply, socket}

  def handle_event("start_reply", %{"id" => message_id}, socket) when is_binary(message_id) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    with true <- is_binary(active_room_id) and String.valid?(message_id),
         {:ok, %Message{room_id: ^active_room_id} = msg} <- Chat.get_message(scope, message_id) do
      {:noreply,
       socket
       |> clear_confirming_delete(scope)
       |> merge_message_profile_versions(msg)
       |> assign(:replying_to, msg)}
    else
      {:error, :unauthorized} ->
        {:noreply, maybe_recover_inaccessible_room(socket, scope, active_room_id)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("start_reply", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_reply", _params, socket) do
    {:noreply, assign(socket, :replying_to, nil)}
  end

  def handle_event("toggle_reaction_picker", %{"id" => message_id}, socket)
      when is_binary(message_id) do
    if String.valid?(message_id) do
      do_toggle_reaction_picker(socket, message_id)
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_reaction_picker", _params, socket), do: {:noreply, socket}

  def handle_event("close_reaction_picker", _params, socket) do
    {:noreply, set_reaction_picker(socket, socket.assigns.current_scope, nil)}
  end

  def handle_event("toggle_reaction", params, socket) when is_map(params) do
    message_id = params["id"] || params["message-id"] || params["message_id"]
    emoji = params["emoji"]

    if is_binary(message_id) and is_binary(emoji) and String.valid?(message_id) and
         String.valid?(emoji) do
      do_toggle_reaction(socket, message_id, emoji)
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_reaction", _params, socket), do: {:noreply, socket}

  def handle_event("tab_visibility", %{"visible" => visible}, socket) when is_boolean(visible) do
    was_visible = socket.assigns.tab_visible
    socket = assign(socket, :tab_visible, visible)
    scope = socket.assigns.current_scope

    cond do
      visible and connected?(socket) and should_mark_visible_room_read?(socket, was_visible) ->
        _ = Chat.mark_room_read(scope, socket.assigns.active_room_id)
        {:noreply, assign_rooms_and_title(socket, Chat.list_sidebar_rooms(scope))}

      not visible and was_visible ->
        {:noreply, dismiss_unread_divider(socket, scope)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("tab_visibility", _params, socket), do: {:noreply, socket}

  def handle_event("open_modal", %{"modal" => modal}, socket) when is_binary(modal) do
    scope = socket.assigns.current_scope
    modal_atom = parse_modal_name(modal)

    case dismiss_stream_overlays_or_recover(socket, scope) do
      {:recovered, recovered_socket} ->
        {:noreply, recovered_socket}

      {:ok, socket} ->
        {:noreply, open_modal_after_dismiss(socket, scope, modal_atom)}
    end
  end

  def handle_event("open_modal", _params, socket), do: {:noreply, socket}

  def handle_event("close_modal", _params, socket) do
    {:noreply, assign(socket, modal: nil, modal_error: nil)}
  end

  def handle_event("open_lightbox", params, socket) when is_map(params) do
    message_id = params["message-id"] || params["message_id"]
    attachment_id = params["attachment-id"] || params["attachment_id"]

    if is_binary(message_id) and is_binary(attachment_id) and String.valid?(message_id) and
         String.valid?(attachment_id) do
      do_open_lightbox(socket, message_id, attachment_id)
    else
      {:noreply, socket}
    end
  end

  def handle_event("open_lightbox", _params, socket), do: {:noreply, socket}

  def handle_event("close_lightbox", _params, socket) do
    {:noreply, assign(socket, :lightbox_attachment, nil)}
  end

  def handle_event("toggle_drawer", %{"drawer" => drawer}, socket) when is_binary(drawer) do
    target =
      case drawer do
        "nav" -> :nav
        "users" -> :users
        _ -> nil
      end

    next = if socket.assigns.mobile_drawer == target, do: nil, else: target
    {:noreply, assign(socket, :mobile_drawer, next)}
  end

  def handle_event("toggle_drawer", _params, socket), do: {:noreply, socket}

  def handle_event("close_overlays", _params, socket) do
    scope = socket.assigns.current_scope
    prev_picker_id = socket.assigns.reaction_picker_message_id
    prev_confirm_id = socket.assigns.confirming_delete_message_id

    {:noreply,
     socket
     |> assign(
       reaction_picker_message_id: nil,
       confirming_delete_message_id: nil,
       lightbox_attachment: nil,
       modal: nil,
       modal_error: nil,
       mobile_drawer: nil,
       editing_message: nil,
       edit_form: to_form(%{"body" => ""}, as: "edit"),
       replying_to: nil
     )
     |> refresh_stream_messages_or_recover(scope, [prev_picker_id, prev_confirm_id])}
  end

  def handle_event("search_messages", %{"search" => %{"query" => query}}, socket)
      when is_binary(query) do
    if String.valid?(query) do
      scope = socket.assigns.current_scope
      results = Chat.search_messages(scope, query, limit: 20)

      {:noreply,
       socket
       |> merge_messages_profile_versions(Enum.map(results, & &1.message))
       |> assign(:search_form, to_form(%{"query" => query}, as: "search"))
       |> assign(:search_results, results)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("search_messages", _params, socket), do: {:noreply, socket}

  def handle_event("jump_to_room", params, socket) when is_map(params) do
    room_id = params["room_id"] || params["room-id"]
    scope = socket.assigns.current_scope

    with true <- is_binary(room_id) and String.valid?(room_id),
         {:ok, room} <- Chat.get_member_room(scope, room_id) do
      {:noreply,
       socket
       |> assign(:modal, nil)
       |> assign(:modal_error, nil)
       |> assign(:lightbox_attachment, nil)
       |> assign(:mobile_drawer, nil)
       |> push_patch(to: ~p"/rooms/#{room.id}")}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("jump_to_room", _params, socket), do: {:noreply, socket}

  def handle_event("leave_room", _params, socket) do
    scope = socket.assigns.current_scope
    room_id = socket.assigns.active_room_id

    case Chat.leave_room(scope, room_id) do
      :ok ->
        {:noreply,
         socket
         |> clear_active_room()
         |> put_flash(:info, "Left channel.")
         |> push_patch(to: ~p"/")}

      {:error, :cannot_leave_general} ->
        {:noreply, put_flash(socket, :error, "Cannot leave #general.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not leave channel.")}
    end
  end

  def handle_event("create_channel", %{"channel" => params}, socket) when is_map(params) do
    if valid_utf8_params?(params) do
      do_create_channel(socket, params)
    else
      {:noreply, socket}
    end
  end

  def handle_event("create_channel", _params, socket), do: {:noreply, socket}

  def handle_event("join_channel", %{"room-id" => room_id}, socket) when is_binary(room_id) do
    if String.valid?(room_id) do
      do_join_channel(socket, room_id)
    else
      {:noreply, socket}
    end
  end

  def handle_event("join_channel", _params, socket), do: {:noreply, socket}

  def handle_event("start_dm", %{"dm" => %{"username" => username}}, socket)
      when is_binary(username) do
    open_dm_and_patch(socket, username)
  end

  def handle_event("start_dm", _params, socket), do: {:noreply, socket}

  def handle_event("start_dm_user", %{"username" => username}, socket) when is_binary(username) do
    open_dm_and_patch(socket, username)
  end

  def handle_event("start_dm_user", _params, socket), do: {:noreply, socket}

  def handle_event("invite_member", %{"invite" => %{"username" => username}}, socket)
      when is_binary(username) do
    if String.valid?(username) do
      do_invite_member(socket, username)
    else
      {:noreply, socket}
    end
  end

  def handle_event("invite_member", _params, socket), do: {:noreply, socket}

  def handle_event("update_topic", %{"topic" => %{"topic" => topic}}, socket)
      when is_binary(topic) do
    if String.valid?(topic) do
      do_update_topic(socket, topic)
    else
      {:noreply, socket}
    end
  end

  def handle_event("update_topic", _params, socket), do: {:noreply, socket}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(
        {:new_message, %Message{id: id, room_id: room_id, inserted_at: %DateTime{}} = message},
        socket
      )
      when is_binary(id) and is_binary(room_id) do
    if room_id == socket.assigns.active_room_id do
      {:noreply, handle_active_room_message(socket, message)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(
        {:reactions_updated,
         %{room_id: room_id, message: %Message{id: id, inserted_at: %DateTime{}} = message}},
        socket
      )
      when is_binary(room_id) and is_binary(id) do
    if room_id == socket.assigns.active_room_id do
      {:noreply,
       socket
       |> merge_message_profile_versions(message)
       |> stream_insert(:messages, message, update_only: true)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(
        {:message_updated,
         %Message{id: id, room_id: room_id, inserted_at: %DateTime{}} = message},
        socket
      )
      when is_binary(id) and is_binary(room_id) do
    if room_id == socket.assigns.active_room_id do
      {:noreply,
       socket
       |> merge_message_profile_versions(message)
       |> maybe_update_replying_to(message)
       |> stream_insert(:messages, message, update_only: true)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:message_deleted, %{id: id, room_id: room_id}}, socket)
      when is_binary(id) and is_binary(room_id) do
    if room_id == socket.assigns.active_room_id do
      {:noreply,
       socket
       |> clear_deleted_message_refs(id)
       |> stream_delete_by_dom_id(:messages, "messages-#{id}")
       |> assign_rooms_and_title(Chat.list_sidebar_rooms(socket.assigns.current_scope))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:user_typing, %{room_id: room_id, user_id: uid, username: uname}}, socket)
      when is_binary(room_id) and is_binary(uid) and is_binary(uname) do
    if room_id == socket.assigns.active_room_id and uid != socket.assigns.current_user.id do
      Process.send_after(self(), {:clear_typing, uid}, @typing_ttl_ms)

      typing =
        Map.put(socket.assigns.typing_users, uid, %{
          username: uname,
          at: System.monotonic_time(:millisecond)
        })

      {:noreply, assign(socket, :typing_users, typing)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:clear_typing, uid}, socket) when is_binary(uid) do
    now_ms = System.monotonic_time(:millisecond)

    typing =
      case Map.get(socket.assigns.typing_users, uid) do
        %{at: at} when now_ms - at >= @typing_ttl_ms - 100 ->
          Map.delete(socket.assigns.typing_users, uid)

        _ ->
          socket.assigns.typing_users
      end

    {:noreply, assign(socket, :typing_users, typing)}
  end

  def handle_info(
        {:user_notification, %{sender_id: sender_id, room_id: room_id} = payload},
        socket
      )
      when is_binary(sender_id) and is_binary(room_id) do
    current_user_id = socket.assigns.current_user.id

    inactive_or_hidden? =
      room_id != socket.assigns.active_room_id or not socket.assigns.tab_visible

    if sender_id != current_user_id and inactive_or_hidden? do
      {:noreply, push_event(socket, "browser_notify", payload)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(
        {:user_profile_updated, %User{id: id, username: username} = updated_user},
        socket
      )
      when is_binary(id) and is_binary(username) do
    if updated_user.id == socket.assigns.current_user.id do
      {:noreply, handle_own_profile_update(socket, updated_user)}
    else
      {:noreply, handle_other_profile_update(socket, updated_user)}
    end
  end

  def handle_info({:room_members_updated, room_id}, socket) when is_binary(room_id) do
    if room_id == socket.assigns.active_room_id do
      {:noreply, handle_active_room_members_updated(socket, room_id)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:room_activity, room_id, _inserted_at}, socket) when is_binary(room_id) do
    rooms = Chat.list_sidebar_rooms(socket.assigns.current_scope)
    {:noreply, assign_rooms_and_title(socket, rooms)}
  end

  def handle_info({:room_unread_updated, room_id}, socket) when is_binary(room_id) do
    rooms = Chat.list_sidebar_rooms(socket.assigns.current_scope)
    {:noreply, assign_rooms_and_title(socket, rooms)}
  end

  def handle_info({:room_added, %Room{id: id}}, socket) when is_binary(id) do
    scope = socket.assigns.current_scope
    rooms = Chat.list_sidebar_rooms(scope)

    {:noreply,
     socket
     |> merge_profile_versions(rooms, socket.assigns.room_members)
     |> assign_rooms_and_title(rooms)
     |> assign(:discoverable_rooms, Chat.list_discoverable_public_rooms(scope))}
  end

  def handle_info({:room_removed, room_id}, socket) when is_binary(room_id) do
    scope = socket.assigns.current_scope
    rooms = Chat.list_sidebar_rooms(scope)

    if socket.assigns.active_room_id == room_id do
      {:noreply,
       socket
       |> clear_active_room()
       |> assign_rooms_and_title(rooms)
       |> push_patch(to: ~p"/")}
    else
      {:noreply, assign_rooms_and_title(socket, rooms)}
    end
  end

  def handle_info({:room_updated, %Room{id: id}}, socket) when is_binary(id) do
    rooms = Chat.list_sidebar_rooms(socket.assigns.current_scope)
    {:noreply, assign_rooms_and_title(socket, rooms)}
  end

  def handle_info({:public_room_created, %Room{id: id}}, socket) when is_binary(id) do
    {:noreply,
     assign(
       socket,
       :discoverable_rooms,
       Chat.list_discoverable_public_rooms(socket.assigns.current_scope)
     )}
  end

  def handle_info(%Broadcast{event: "presence_diff"}, socket) do
    {:noreply,
     socket
     |> assign(:online_users, Presence.list_online_users())
     |> assign_mention_candidates()}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp handle_valid_typing(socket, body, upload_target?) do
    room_id = socket.assigns.active_room_id
    now_ms = System.monotonic_time(:millisecond)
    last_sent = socket.assigns.last_typing_sent_at

    should_send? =
      not upload_target? and connected?(socket) and is_binary(room_id) and
        String.trim(body) != "" and
        (is_nil(last_sent) or now_ms - last_sent >= @typing_throttle_ms)

    socket =
      if should_send? do
        :ok = Chat.broadcast_typing(socket.assigns.current_scope, room_id)
        assign(socket, :last_typing_sent_at, now_ms)
      else
        socket
      end

    {:noreply,
     socket
     |> prune_socket_consumed_upload_refs()
     |> assign(:message_form, to_form(%{"body" => body}, as: "message"))}
  end

  defp do_load_older_messages(socket, scope, room_id, before_id, before_inserted_at) do
    opts = [limit: @page_limit, before_id: before_id, before_inserted_at: before_inserted_at]

    case Chat.list_messages_page(scope, room_id, opts) do
      {:ok, %{messages: older, has_more?: has_more?}} ->
        first_older = List.first(older)
        next_oldest = (first_older && first_older.id) || before_id
        next_oldest_at = (first_older && first_older.inserted_at) || before_inserted_at

        socket =
          older
          |> Enum.reverse()
          |> Enum.reduce(socket, fn msg, acc -> stream_insert(acc, :messages, msg, at: 0) end)
          |> merge_messages_profile_versions(older)
          |> assign(:has_more_messages, has_more?)
          |> assign(:oldest_message_id, next_oldest)
          |> assign(:oldest_message_inserted_at, next_oldest_at)

        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, recover_inaccessible_room(socket, scope, room_id)}
    end
  end

  defp do_save_edit_message(socket, message_id, body) do
    scope = socket.assigns.current_scope

    case Chat.edit_message(scope, message_id, body) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> merge_message_profile_versions(updated)
         |> maybe_update_replying_to(updated)
         |> stream_insert(:messages, updated, update_only: true)
         |> assign(:editing_message, nil)
         |> assign(:edit_form, to_form(%{"body" => ""}, as: "edit"))}

      {:error, :unauthorized} ->
        {:noreply, recover_inaccessible_room(socket, scope, socket.assigns.active_room_id)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not update message.")}
    end
  end

  defp do_toggle_reaction_picker(socket, message_id) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    if socket.assigns.reaction_picker_message_id == message_id do
      {:noreply, set_reaction_picker(socket, scope, nil)}
    else
      case Chat.get_message(scope, message_id) do
        {:ok, %Message{room_id: ^active_room_id} = msg} when is_binary(active_room_id) ->
          {:noreply,
           socket
           |> merge_message_profile_versions(msg)
           |> set_reaction_picker(scope, message_id)}

        {:error, :unauthorized} when is_binary(active_room_id) ->
          {:noreply, maybe_recover_inaccessible_room(socket, scope, active_room_id)}

        _ ->
          {:noreply, socket}
      end
    end
  end

  defp do_create_channel(socket, params) do
    scope = socket.assigns.current_scope

    case Chat.create_channel(scope, params) do
      {:ok, room} ->
        {:noreply,
         socket
         |> assign(:modal, nil)
         |> assign(:modal_error, nil)
         |> assign(
           :channel_form,
           to_form(%{"name" => "", "topic" => "", "kind" => "public"}, as: "channel")
         )
         |> push_patch(to: ~p"/rooms/#{room.id}")}

      {:error, changeset} ->
        {:noreply, assign(socket, :modal_error, format_changeset_errors(changeset))}
    end
  end

  defp do_join_channel(socket, room_id) do
    scope = socket.assigns.current_scope

    case Chat.join_public_room(scope, room_id) do
      {:ok, room} ->
        {:noreply,
         socket
         |> assign(:modal, nil)
         |> assign(:modal_error, nil)
         |> push_patch(to: ~p"/rooms/#{room.id}")}

      {:error, reason} ->
        {:noreply, assign(socket, :modal_error, "Unable to join channel: #{inspect(reason)}")}
    end
  end

  defp do_invite_member(socket, username) do
    scope = socket.assigns.current_scope
    room_id = socket.assigns.active_room_id

    case Chat.invite_to_room(scope, room_id, username) do
      {:ok, _room, target} ->
        {:noreply,
         socket
         |> put_profile_version(target)
         |> assign(:modal, nil)
         |> assign(:modal_error, nil)
         |> assign(:invite_form, to_form(%{"username" => ""}, as: "invite"))
         |> put_flash(:info, "Invited @#{target.username} to this channel.")}

      {:error, :user_not_found} ->
        {:noreply, assign(socket, :modal_error, "User not found.")}

      {:error, reason} ->
        {:noreply, assign(socket, :modal_error, "Invite failed: #{inspect(reason)}")}
    end
  end

  defp do_update_topic(socket, topic) do
    scope = socket.assigns.current_scope
    room_id = socket.assigns.active_room_id

    case Chat.update_room_topic(scope, room_id, topic) do
      {:ok, room} ->
        {:noreply,
         socket
         |> assign(:modal, nil)
         |> assign(:modal_error, nil)
         |> assign(:active_room, room)}

      {:error, %Changeset{} = changeset} ->
        {:noreply, assign(socket, :modal_error, format_changeset_errors(changeset))}

      {:error, reason} ->
        {:noreply, assign(socket, :modal_error, "Update failed: #{inspect(reason)}")}
    end
  end

  defp handle_send_message_submit(socket, room_id, body) do
    socket = prune_socket_consumed_upload_refs(socket)
    upload = socket.assigns.uploads.images

    active_entries =
      active_upload_entries(upload, upload.entries, socket.assigns.consumed_upload_refs)

    cond do
      upload.errors != [] ->
        {:noreply,
         socket
         |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
         |> put_flash(:error, first_upload_error_message(upload))}

      Enum.any?(active_entries, &(not &1.done?)) ->
        {:noreply,
         socket
         |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
         |> put_flash(:error, "Images are still uploading. Please wait a moment.")}

      active_entries != [] ->
        send_image_message(socket, room_id, body, active_entries)

      String.trim(body) != "" ->
        send_text_message(socket, room_id, body)

      true ->
        {:noreply, socket}
    end
  end

  defp send_text_message(socket, room_id, body) do
    scope = socket.assigns.current_scope
    reply_to_id = socket.assigns.replying_to && socket.assigns.replying_to.id
    opts = maybe_put_opt([], :reply_to_id, reply_to_id)

    Chat.send_message(scope, room_id, body, :web, opts)
    |> handle_send_result(socket, room_id, body, [])
  end

  defp send_image_message(socket, room_id, body, active_entries) do
    scope = socket.assigns.current_scope
    reply_to_id = socket.assigns.replying_to && socket.assigns.replying_to.id
    loader = fn -> read_postponed_attachments(socket, active_entries) end

    opts =
      [attachments: loader, attachment_count: length(active_entries)]
      |> maybe_put_opt(:reply_to_id, reply_to_id)

    Chat.send_message(scope, room_id, body, :web, opts)
    |> handle_send_result(socket, room_id, body, active_entries)
  end

  defp handle_send_result({:ok, message}, socket, _room_id, _body, image_entries) do
    scope = socket.assigns.current_scope
    socket = consume_image_entries(socket, image_entries)

    {:noreply,
     socket
     |> clear_flash(:error)
     |> merge_message_profile_versions(message)
     |> clear_confirming_delete(scope)
     |> assign(:replying_to, nil)
     |> dismiss_unread_divider(scope)
     |> stream_insert(:messages, message)
     |> assign_rooms_and_title(Chat.list_sidebar_rooms(scope))
     |> assign(:message_form, to_form(%{"body" => ""}, as: "message"))
     |> update(:composer_reset_seq, &(&1 + 1))}
  end

  defp handle_send_result({:error, reason}, socket, room_id, body, image_entries) do
    handle_send_error(reason, socket, room_id, body, image_entries)
  end

  defp handle_send_error(:invalid_reply_target, socket, _room_id, body, _image_entries) do
    {:noreply,
     socket
     |> assign(:replying_to, nil)
     |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
     |> put_flash(:error, "The message you were replying to was deleted.")}
  end

  defp handle_send_error(:rate_limited, socket, _room_id, body, image_entries) do
    msg =
      if image_entries != [] do
        "You are uploading images too fast. Slow down a moment."
      else
        "You are sending messages too fast. Slow down a moment."
      end

    {:noreply,
     socket
     |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
     |> put_flash(:error, msg)}
  end

  defp handle_send_error(reason, socket, room_id, _body, _image_entries)
       when reason in [:not_found, :unauthorized] do
    {:noreply, recover_inaccessible_room(socket, socket.assigns.current_scope, room_id)}
  end

  defp handle_send_error(%Changeset{} = changeset, socket, _room_id, body, _image_entries) do
    {:noreply,
     socket
     |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
     |> put_flash(:error, format_changeset_errors(changeset))}
  end

  defp handle_send_error(reason, socket, _room_id, body, image_entries) do
    socket = consume_image_entries(socket, image_entries)

    {:noreply,
     socket
     |> assign(:message_form, to_form(%{"body" => body}, as: "message"))
     |> put_flash(:error, send_error_message(reason))}
  end

  defp read_postponed_attachments(socket, entries) do
    upload = socket.assigns.uploads.images
    results = Enum.map(entries, &read_postponed_entry(socket, upload, &1))

    case {results, Enum.find(results, &match?({:error, _}, &1))} do
      {[], _} -> {:error, :invalid_image}
      {_, {:error, reason}} -> {:error, reason}
      {_, nil} -> {:ok, Enum.map(results, fn {:ok, att} -> att end)}
    end
  end

  defp read_postponed_entry(socket, upload, entry) do
    if live_upload_entry?(upload, entry) do
      consume_uploaded_entry(socket, entry, fn %{path: path} ->
        read_uploaded_file(path, entry.client_name)
      end)
    else
      {:error, :invalid_image}
    end
  end

  defp read_uploaded_file(path, client_name) do
    case File.read(path) do
      {:ok, bytes} ->
        {:postpone, {:ok, %{filename: safe_client_name(client_name), data: bytes}}}

      {:error, _reason} ->
        {:postpone, {:error, :invalid_image}}
    end
  end

  defp consume_image_entries(socket, []), do: socket

  defp consume_image_entries(socket, entries) do
    upload = socket.assigns.uploads.images

    consumed_refs =
      Enum.reduce(entries, socket.assigns.consumed_upload_refs, fn entry, acc ->
        consume_single_entry(socket, upload, entry, acc)
      end)

    assign(
      socket,
      :consumed_upload_refs,
      prune_consumed_upload_refs(consumed_refs, upload.entries)
    )
  end

  defp consume_single_entry(socket, upload, entry, consumed_refs) do
    if not consumed_upload_entry?(entry, consumed_refs) and live_upload_entry?(upload, entry) do
      _ = consume_uploaded_entry(socket, entry, fn _meta -> {:ok, :consumed} end)
    end

    MapSet.put(consumed_refs, upload_entry_key(entry))
  end

  defp first_upload_error_message(%{errors: [{_ref, reason} | _], max_file_size: max_size}) do
    upload_error_message(reason, max_size)
  end

  defp first_upload_error_message(_upload), do: "Invalid image upload."

  defp send_error_message(:unsupported_format),
    do: "Unsupported image format. Only PNG, JPEG, GIF, and WebP images are allowed."

  defp send_error_message(:dimensions_too_large),
    do: "Image dimensions are too large (max 4096×4096 pixels)."

  defp send_error_message(:too_many_frames),
    do: "Animated image has too many frames (max 300)."

  defp send_error_message(:invalid_image),
    do: "The uploaded file is not a valid or readable image."

  defp send_error_message(:too_large),
    do: "Image exceeds the maximum upload size."

  defp send_error_message(:empty),
    do: "Image file is empty and cannot be uploaded."

  defp send_error_message(:too_many_attachments),
    do: "You can attach up to 4 images per message."

  defp send_error_message(:invalid_attachment),
    do: "Invalid image attachment."

  defp send_error_message(_reason),
    do: "Could not send message."

  defp safe_client_name(name) when is_binary(name) do
    if String.valid?(name) and String.trim(name) != "", do: name, else: "image"
  end

  defp safe_client_name(_name), do: "image"

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, _key, []), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp max_image_upload_bytes do
    case Application.get_env(:freechat, :max_image_upload_bytes) do
      value when is_integer(value) and value > 0 -> value
      _ -> 5_000_000
    end
  end

  defp validate_upload_entry(%{client_size: size}) when is_integer(size) and size > 0, do: :ok
  defp validate_upload_entry(_entry), do: {:error, :empty}

  defp upload_entry_key(entry), do: {entry.ref, entry.uuid}

  defp consumed_upload_entry?(entry, consumed_refs) do
    MapSet.member?(consumed_refs, upload_entry_key(entry))
  end

  defp prune_consumed_upload_refs(consumed_refs, entries) do
    if MapSet.size(consumed_refs) == 0 do
      consumed_refs
    else
      current_keys = MapSet.new(entries, &upload_entry_key/1)
      MapSet.intersection(consumed_refs, current_keys)
    end
  end

  defp prune_socket_consumed_upload_refs(socket) do
    case get_in(socket.assigns, [:uploads, :images]) do
      %{entries: entries} ->
        pruned = prune_consumed_upload_refs(socket.assigns.consumed_upload_refs, entries)
        assign(socket, :consumed_upload_refs, pruned)

      _ ->
        socket
    end
  end

  defp active_upload_entries(upload, entries, consumed_refs) do
    Enum.reject(entries, fn entry ->
      entry.cancelled? or consumed_upload_entry?(entry, consumed_refs) or
        dead_upload_channel?(upload, entry)
    end)
  end

  defp live_upload_entry?(upload, entry) do
    entry.done? and not entry.cancelled? and
      case Map.get(upload.entry_refs_to_pids, entry.ref) do
        pid when is_pid(pid) -> node(pid) == node() and Process.alive?(pid)
        _ -> false
      end
  end

  defp dead_upload_channel?(upload, entry) do
    case Map.get(upload.entry_refs_to_pids, entry.ref) do
      pid when is_pid(pid) -> node(pid) == node() and not Process.alive?(pid)
      _ -> false
    end
  end

  defp cancellable_entry?(upload, entry, consumed_refs) do
    not entry.cancelled? and
      not consumed_upload_entry?(entry, consumed_refs) and
      not dead_upload_channel?(upload, entry)
  end

  defp safe_cancel_upload(socket, ref) do
    socket = prune_socket_consumed_upload_refs(socket)

    if String.valid?(ref) and cancellable_upload_entry?(socket, ref) do
      cancel_upload(socket, :images, ref)
    else
      socket
    end
  end

  defp cancellable_upload_entry?(socket, ref) do
    consumed_refs = socket.assigns.consumed_upload_refs

    case get_in(socket.assigns, [:uploads, :images]) do
      %{entries: entries} = upload ->
        Enum.any?(entries, fn entry ->
          entry.ref === ref and cancellable_entry?(upload, entry, consumed_refs)
        end)

      _ ->
        false
    end
  end

  defp cancel_pending_uploads(socket) do
    socket = prune_socket_consumed_upload_refs(socket)
    consumed_refs = socket.assigns.consumed_upload_refs

    case get_in(socket.assigns, [:uploads, :images]) do
      %{entries: entries} = upload ->
        {dead_entries, live_entries} =
          Enum.split_with(entries, &dead_upload_channel?(upload, &1))

        socket =
          if dead_entries == [] do
            socket
          else
            updated_refs =
              Enum.reduce(dead_entries, consumed_refs, fn entry, acc ->
                MapSet.put(acc, upload_entry_key(entry))
              end)

            assign(socket, :consumed_upload_refs, updated_refs)
          end

        live_entries
        |> Enum.filter(&cancellable_entry?(upload, &1, consumed_refs))
        |> Enum.reduce(socket, fn entry, acc -> cancel_upload(acc, :images, entry.ref) end)

      _ ->
        socket
    end
  end

  defp do_request_delete_message(socket, message_id) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    with true <- is_binary(active_room_id),
         {:ok, %Message{room_id: ^active_room_id} = msg} <- Chat.get_message(scope, message_id),
         true <- can_delete_message?(msg, scope.user, socket.assigns.active_entry) do
      {:noreply,
       socket
       |> merge_message_profile_versions(msg)
       |> set_confirming_delete(scope, msg.id)}
    else
      {:error, :unauthorized} ->
        {:noreply, maybe_recover_inaccessible_room(socket, scope, active_room_id)}

      _ ->
        {:noreply, socket}
    end
  end

  defp do_confirm_delete_message(socket, message_id) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    if is_binary(active_room_id) and socket.assigns.confirming_delete_message_id == message_id do
      execute_confirmed_delete(socket, scope, active_room_id, message_id)
    else
      {:noreply, socket}
    end
  end

  defp execute_confirmed_delete(socket, scope, active_room_id, message_id) do
    case Chat.get_message(scope, message_id) do
      {:ok, %Message{room_id: ^active_room_id} = msg} ->
        do_delete_message(
          merge_message_profile_versions(socket, msg),
          scope,
          active_room_id,
          message_id
        )

      {:error, :not_found} ->
        {:noreply,
         socket
         |> clear_deleted_message_refs(message_id)
         |> stream_delete_by_dom_id(:messages, "messages-#{message_id}")}

      {:error, :unauthorized} ->
        {:noreply, recover_inaccessible_room(socket, scope, active_room_id)}

      _ ->
        {:noreply, clear_confirming_delete(socket, scope)}
    end
  end

  defp do_delete_message(socket, scope, active_room_id, message_id) do
    case Chat.delete_message(scope, message_id) do
      {:ok, %{id: id}} ->
        {:noreply,
         socket
         |> clear_deleted_message_refs(id)
         |> stream_delete_by_dom_id(:messages, "messages-#{id}")
         |> assign_rooms_and_title(Chat.list_sidebar_rooms(scope))}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> clear_deleted_message_refs(message_id)
         |> stream_delete_by_dom_id(:messages, "messages-#{message_id}")}

      {:error, :unauthorized} ->
        {:noreply, recover_inaccessible_room(socket, scope, active_room_id)}

      {:error, _reason} ->
        {:noreply,
         socket
         |> clear_confirming_delete(scope)
         |> put_flash(:error, "Could not delete message.")}
    end
  end

  defp do_open_lightbox(socket, message_id, attachment_id) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    with true <- is_binary(active_room_id),
         {:ok, %Message{room_id: ^active_room_id} = msg} <- Chat.get_message(scope, message_id),
         %MessageAttachment{} = att <- Enum.find(msg.attachments, &(&1.id == attachment_id)) do
      prev_picker_id = socket.assigns.reaction_picker_message_id
      prev_confirm_id = socket.assigns.confirming_delete_message_id

      {:noreply,
       socket
       |> merge_message_profile_versions(msg)
       |> assign(
         modal: nil,
         modal_error: nil,
         mobile_drawer: nil,
         reaction_picker_message_id: nil,
         confirming_delete_message_id: nil,
         lightbox_attachment: %{message_id: msg.id, room_id: msg.room_id, attachment: att}
       )
       |> refresh_stream_messages(scope, [prev_picker_id, prev_confirm_id])}
    else
      {:error, :unauthorized} ->
        {:noreply, maybe_recover_inaccessible_room(socket, scope, active_room_id)}

      _ ->
        {:noreply, socket}
    end
  end

  defp do_toggle_reaction(socket, message_id, emoji) do
    scope = socket.assigns.current_scope
    active_room_id = socket.assigns.active_room_id

    with true <- is_binary(active_room_id),
         {:ok, %Message{room_id: ^active_room_id} = msg} <- Chat.get_message(scope, message_id) do
      apply_reaction_toggle(merge_message_profile_versions(socket, msg), scope, message_id, emoji)
    else
      {:error, :unauthorized} ->
        {:noreply, maybe_recover_inaccessible_room(socket, scope, active_room_id)}

      _ ->
        {:noreply, socket}
    end
  end

  defp apply_reaction_toggle(socket, scope, message_id, emoji) do
    case Chat.toggle_reaction(scope, message_id, emoji) do
      {:ok, updated_msg, _action} ->
        prev_picker_id = socket.assigns.reaction_picker_message_id

        {:noreply,
         socket
         |> merge_message_profile_versions(updated_msg)
         |> assign(:reaction_picker_message_id, nil)
         |> maybe_refresh_other_picker(scope, prev_picker_id, updated_msg.id)
         |> stream_insert(:messages, updated_msg, update_only: true)}

      {:error, :rate_limited} ->
        {:noreply, put_flash(socket, :error, "You are reacting too fast. Slow down a moment.")}

      {:error, :too_many_reactions} ->
        {:noreply,
         put_flash(socket, :error, "Maximum number of unique reactions reached on this message.")}

      {:error, :unauthorized} ->
        {:noreply, recover_inaccessible_room(socket, scope, socket.assigns.active_room_id)}

      {:error, _reason} ->
        {:noreply, socket}
    end
  end

  defp handle_active_room_message(socket, message) do
    scope = socket.assigns.current_scope
    typing_users = Map.delete(socket.assigns.typing_users, message.user_id)

    socket =
      cond do
        socket.assigns.tab_visible and message.user_id == scope.user.id ->
          dismiss_unread_divider(socket, scope)

        socket.assigns.tab_visible ->
          _ = Chat.mark_room_read(scope, message.room_id)
          socket

        true ->
          maybe_set_unread_divider(socket, message, scope.user.id)
      end

    socket
    |> merge_message_profile_versions(message)
    |> stream_insert(:messages, message)
    |> assign(:typing_users, typing_users)
    |> assign_rooms_and_title(Chat.list_sidebar_rooms(scope))
  end

  defp handle_active_room_members_updated(socket, room_id) do
    scope = socket.assigns.current_scope
    prev_role = socket.assigns.active_entry && socket.assigns.active_entry.role
    rooms = Chat.list_sidebar_rooms(scope)
    room_members = load_room_members(scope, room_id)

    socket =
      socket
      |> assign(:room_members, room_members)
      |> assign_mention_candidates()
      |> merge_profile_versions(rooms, room_members)
      |> assign_rooms_and_title(rooms)

    next_role = socket.assigns.active_entry && socket.assigns.active_entry.role

    if next_role != prev_role and not is_nil(next_role) do
      reload_stream_for_role_change(socket, scope, room_id)
    else
      socket
    end
  end

  defp reload_stream_for_role_change(socket, scope, room_id) do
    case Chat.list_messages_page(scope, room_id, limit: @page_limit) do
      {:ok, %{messages: messages, has_more?: has_more?}} ->
        first_msg = List.first(messages)

        socket
        |> assign(:reaction_picker_message_id, nil)
        |> assign(:confirming_delete_message_id, nil)
        |> assign(:has_more_messages, has_more?)
        |> assign(:oldest_message_id, first_msg && first_msg.id)
        |> assign(:oldest_message_inserted_at, first_msg && first_msg.inserted_at)
        |> merge_messages_profile_versions(messages)
        |> stream(:messages, messages, reset: true)

      {:error, _reason} ->
        socket
    end
  end

  defp maybe_set_unread_divider(
         %{assigns: %{unread_divider_message_id: nil}} = socket,
         %{id: msg_id, user_id: user_id},
         current_user_id
       )
       when user_id != current_user_id do
    assign(socket, :unread_divider_message_id, msg_id)
  end

  defp maybe_set_unread_divider(socket, _message, _current_user_id), do: socket

  defp dismiss_unread_divider(%{assigns: %{unread_divider_message_id: nil}} = socket, _scope) do
    socket
  end

  defp dismiss_unread_divider(socket, scope) do
    old_id = socket.assigns.unread_divider_message_id

    socket
    |> assign(:unread_divider_message_id, nil)
    |> refresh_stream_message(scope, old_id)
  end

  defp set_reaction_picker(socket, scope, nil) do
    prev_id = socket.assigns.reaction_picker_message_id

    if is_nil(prev_id) do
      socket
    else
      socket
      |> assign(:reaction_picker_message_id, nil)
      |> refresh_stream_messages_or_recover(scope, [prev_id])
    end
  end

  defp set_reaction_picker(socket, scope, next_id) do
    prev_picker_id = socket.assigns.reaction_picker_message_id
    prev_confirm_id = socket.assigns.confirming_delete_message_id

    if prev_picker_id == next_id and is_nil(prev_confirm_id) do
      socket
    else
      socket
      |> assign(:reaction_picker_message_id, next_id)
      |> assign(:confirming_delete_message_id, nil)
      |> refresh_stream_messages(scope, [prev_picker_id, prev_confirm_id, next_id])
    end
  end

  defp clear_confirming_delete(%{assigns: %{confirming_delete_message_id: nil}} = socket, _scope),
    do: socket

  defp clear_confirming_delete(socket, scope) do
    prev_id = socket.assigns.confirming_delete_message_id

    socket
    |> assign(:confirming_delete_message_id, nil)
    |> refresh_stream_message(scope, prev_id)
  end

  defp set_confirming_delete(socket, scope, message_id) do
    prev_confirm_id = socket.assigns.confirming_delete_message_id
    prev_picker_id = socket.assigns.reaction_picker_message_id

    if prev_confirm_id == message_id and is_nil(prev_picker_id) do
      socket
    else
      socket
      |> assign(:confirming_delete_message_id, message_id)
      |> assign(:reaction_picker_message_id, nil)
      |> refresh_stream_messages(scope, [prev_confirm_id, prev_picker_id, message_id])
    end
  end

  defp maybe_refresh_other_picker(socket, _scope, nil, _updated_id), do: socket
  defp maybe_refresh_other_picker(socket, _scope, id, id), do: socket

  defp maybe_refresh_other_picker(socket, scope, prev_id, _updated_id) do
    refresh_stream_message(socket, scope, prev_id)
  end

  defp refresh_stream_messages(socket, scope, message_ids) do
    message_ids
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.reduce(socket, fn id, acc -> refresh_stream_message(acc, scope, id) end)
  end

  defp open_modal_after_dismiss(socket, scope, modal_atom) do
    case fetch_modal_room_members(socket, scope, modal_atom) do
      {:ok, members} ->
        topic_val = (socket.assigns.active_room && socket.assigns.active_room.topic) || ""

        socket
        |> assign(:modal, modal_atom)
        |> assign(:modal_error, nil)
        |> assign(:lightbox_attachment, nil)
        |> assign(:mobile_drawer, nil)
        |> assign(:room_members, members)
        |> assign_mention_candidates()
        |> merge_profile_versions(socket.assigns.rooms, members)
        |> assign(:discoverable_rooms, Chat.list_discoverable_public_rooms(scope))
        |> assign(:topic_form, to_form(%{"topic" => topic_val}, as: "topic"))

      {:error, _reason} ->
        recover_inaccessible_room(socket, scope, socket.assigns.active_room_id)
    end
  end

  defp fetch_modal_room_members(socket, scope, :members) do
    case socket.assigns.active_room_id do
      room_id when is_binary(room_id) -> Chat.list_room_members(scope, room_id)
      _ -> {:ok, socket.assigns.room_members}
    end
  end

  defp fetch_modal_room_members(socket, _scope, _modal_atom) do
    {:ok, socket.assigns.room_members}
  end

  defp dismiss_stream_overlays_or_recover(socket, scope) do
    prev_picker_id = socket.assigns.reaction_picker_message_id
    prev_confirm_id = socket.assigns.confirming_delete_message_id

    socket
    |> assign(reaction_picker_message_id: nil, confirming_delete_message_id: nil)
    |> reduce_refresh_or_recover(scope, [prev_picker_id, prev_confirm_id])
  end

  defp refresh_stream_messages_or_recover(socket, scope, message_ids) do
    case reduce_refresh_or_recover(socket, scope, message_ids) do
      {:ok, next_socket} -> next_socket
      {:recovered, next_socket} -> next_socket
    end
  end

  defp reduce_refresh_or_recover(socket, scope, message_ids) do
    message_ids
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, socket}, fn id, {:ok, acc} ->
      case refresh_or_recover_step(acc, scope, id) do
        {:ok, next_socket} -> {:cont, {:ok, next_socket}}
        {:recovered, next_socket} -> {:halt, {:recovered, next_socket}}
      end
    end)
  end

  defp refresh_or_recover_step(socket, scope, message_id) do
    active_room_id = socket.assigns.active_room_id

    case Chat.get_message(scope, message_id) do
      {:ok, %{room_id: ^active_room_id} = message} when is_binary(active_room_id) ->
        {:ok,
         socket
         |> merge_message_profile_versions(message)
         |> stream_insert(:messages, message, update_only: true)}

      {:error, :not_found} ->
        {:ok,
         socket
         |> clear_deleted_message_refs(message_id)
         |> stream_delete_by_dom_id(:messages, "messages-#{message_id}")}

      {:error, :unauthorized} when is_binary(active_room_id) ->
        {:recovered, recover_inaccessible_room(socket, scope, active_room_id)}

      _ ->
        {:ok, socket}
    end
  end

  defp refresh_stream_message(socket, _scope, nil), do: socket

  defp refresh_stream_message(socket, scope, message_id) do
    case Chat.get_message(scope, message_id) do
      {:ok, %{room_id: room_id} = message} when room_id == socket.assigns.active_room_id ->
        socket
        |> merge_message_profile_versions(message)
        |> stream_insert(:messages, message, update_only: true)

      {:error, :not_found} ->
        socket
        |> clear_deleted_message_refs(message_id)
        |> stream_delete_by_dom_id(:messages, "messages-#{message_id}")

      _ ->
        socket
    end
  end

  defp maybe_update_replying_to(
         %{assigns: %{replying_to: %{id: id}}} = socket,
         %{id: id} = message
       ) do
    assign(socket, :replying_to, message)
  end

  defp maybe_update_replying_to(socket, _message), do: socket

  defp clear_deleted_message_refs(socket, deleted_id) do
    socket
    |> maybe_clear_assign(:replying_to, deleted_id)
    |> maybe_clear_editing(deleted_id)
    |> maybe_clear_id_assign(:reaction_picker_message_id, deleted_id)
    |> maybe_clear_id_assign(:confirming_delete_message_id, deleted_id)
    |> maybe_clear_id_assign(:unread_divider_message_id, deleted_id)
    |> maybe_clear_lightbox(deleted_id)
  end

  defp maybe_clear_lightbox(
         %{assigns: %{lightbox_attachment: %{message_id: deleted_id}}} = socket,
         deleted_id
       ) do
    assign(socket, :lightbox_attachment, nil)
  end

  defp maybe_clear_lightbox(socket, _deleted_id), do: socket

  defp maybe_clear_assign(socket, key, deleted_id) do
    case Map.get(socket.assigns, key) do
      %{id: ^deleted_id} -> assign(socket, key, nil)
      _ -> socket
    end
  end

  defp maybe_clear_editing(%{assigns: %{editing_message: %{id: deleted_id}}} = socket, deleted_id) do
    assign(socket, editing_message: nil, edit_form: to_form(%{"body" => ""}, as: "edit"))
  end

  defp maybe_clear_editing(socket, _deleted_id), do: socket

  defp maybe_clear_id_assign(socket, key, deleted_id) do
    if Map.get(socket.assigns, key) == deleted_id do
      assign(socket, key, nil)
    else
      socket
    end
  end

  defp handle_own_profile_update(socket, updated_user) do
    current_user = socket.assigns.current_user

    cond do
      stale_user_update?(updated_user, current_user) or
          stale_against_version?(updated_user, socket.assigns.user_profile_versions) ->
        socket

      updated_user == current_user ->
        put_profile_version(socket, updated_user)

      true ->
        if connected?(socket) do
          _ = Presence.update_session(self(), updated_user, :web)
        end

        scope = %{socket.assigns.current_scope | user: updated_user}

        socket
        |> assign(:current_user, updated_user)
        |> assign(:current_scope, scope)
        |> put_profile_version(updated_user)
        |> patch_user_in_assigns(updated_user)
    end
  end

  defp handle_other_profile_update(socket, updated_user) do
    if stale_against_version?(updated_user, socket.assigns.user_profile_versions) do
      socket
    else
      socket
      |> put_profile_version(updated_user)
      |> patch_user_in_assigns(updated_user)
    end
  end

  defp patch_user_in_assigns(socket, updated_user) do
    rooms = patch_rooms_peer_user(socket.assigns.rooms, updated_user)
    room_members = patch_room_members(socket.assigns.room_members, updated_user)
    online_users = patch_online_users(socket.assigns.online_users, updated_user)
    replying_to = patch_message_user(socket.assigns.replying_to, updated_user)
    editing_message = patch_message_user(socket.assigns.editing_message, updated_user)

    socket
    |> assign(:room_members, room_members)
    |> assign(:online_users, online_users)
    |> assign(:replying_to, replying_to)
    |> assign(:editing_message, editing_message)
    |> assign_mention_candidates()
    |> assign_rooms_and_title(rooms)
  end

  defp patch_rooms_peer_user(rooms, updated_user) do
    Enum.map(rooms, fn
      %{peer_user: %User{id: id} = peer} = entry when id == updated_user.id ->
        if stale_user_update?(updated_user, peer),
          do: entry,
          else: %{entry | peer_user: updated_user}

      entry ->
        entry
    end)
  end

  defp patch_room_members(members, updated_user) do
    Enum.map(members, fn
      %{user: %User{id: id} = member} = entry when id == updated_user.id ->
        if stale_user_update?(updated_user, member),
          do: entry,
          else: %{entry | user: updated_user}

      entry ->
        entry
    end)
  end

  defp patch_online_users(online_users, updated_user) do
    Enum.map(online_users, fn
      %{user_id: id} = entry when id == updated_user.id ->
        %{entry | display_name: updated_user.display_name, status: updated_user.status}

      entry ->
        entry
    end)
  end

  defp patch_message_user(%{user: %User{id: id} = author} = message, updated_user)
       when id == updated_user.id do
    if stale_user_update?(updated_user, author),
      do: message,
      else: %{message | user: updated_user}
  end

  defp patch_message_user(message, _updated_user), do: message

  defp initial_profile_versions(current_user, rooms) do
    %{}
    |> track_user_version(current_user)
    |> track_rooms_versions(rooms)
  end

  defp merge_profile_versions(socket, rooms, room_members) do
    versions =
      socket.assigns.user_profile_versions
      |> track_rooms_versions(rooms)
      |> track_members_versions(room_members)

    assign(socket, :user_profile_versions, versions)
  end

  defp merge_messages_profile_versions(socket, messages) do
    versions = track_messages_versions(socket.assigns.user_profile_versions, messages)
    assign(socket, :user_profile_versions, versions)
  end

  defp merge_message_profile_versions(socket, message) do
    versions = track_message_versions(socket.assigns.user_profile_versions, message)
    assign(socket, :user_profile_versions, versions)
  end

  defp put_profile_version(socket, user) do
    versions = track_user_version(socket.assigns.user_profile_versions, user)
    assign(socket, :user_profile_versions, versions)
  end

  defp track_rooms_versions(versions, rooms) do
    Enum.reduce(rooms, versions, fn entry, acc ->
      track_user_version(acc, Map.get(entry, :peer_user))
    end)
  end

  defp track_members_versions(versions, members) do
    Enum.reduce(members, versions, fn entry, acc ->
      track_user_version(acc, Map.get(entry, :user))
    end)
  end

  defp track_messages_versions(versions, messages) do
    Enum.reduce(messages, versions, fn message, acc ->
      track_message_versions(acc, message)
    end)
  end

  defp track_message_versions(versions, %Message{} = message) do
    reply_user =
      case message.reply_to do
        %Message{user: %User{} = user} -> user
        _ -> nil
      end

    versions
    |> track_user_version(message.user)
    |> track_user_version(reply_user)
  end

  defp track_message_versions(versions, _message), do: versions

  defp track_user_version(versions, %User{id: id, updated_at: updated_at})
       when is_binary(id) and not is_nil(updated_at) do
    Map.update(versions, id, updated_at, fn existing ->
      if DateTime.compare(updated_at, existing) == :gt, do: updated_at, else: existing
    end)
  end

  defp track_user_version(versions, _user), do: versions

  defp stale_against_version?(%User{id: id, updated_at: incoming}, versions)
       when is_binary(id) and not is_nil(incoming) do
    case Map.get(versions, id) do
      nil -> false
      tracked -> DateTime.compare(incoming, tracked) == :lt
    end
  end

  defp stale_against_version?(_user, _versions), do: false

  defp stale_user_update?(%User{updated_at: incoming}, %User{updated_at: current})
       when not is_nil(incoming) and not is_nil(current) do
    DateTime.compare(incoming, current) == :lt
  end

  defp stale_user_update?(_incoming, _current), do: false

  defp resolve_target_room(_scope, nil, []), do: :empty
  defp resolve_target_room(_scope, nil, [first | _]), do: {:ok, first.id}

  defp resolve_target_room(scope, room_id, _rooms) do
    with true <- is_binary(room_id) and String.valid?(room_id),
         {:ok, room} <- Chat.get_member_room(scope, room_id) do
      {:ok, room.id}
    else
      _ -> {:error, :redirect_home}
    end
  end

  defp activate_room(socket, scope, room_id) do
    case Chat.list_messages_page(scope, room_id, limit: @page_limit) do
      {:ok, %{messages: messages, has_more?: has_more?, last_read_at: last_read_at}} ->
        apply_active_room(socket, scope, room_id, messages, has_more?, last_read_at)

      {:error, _reason} ->
        recover_inaccessible_room(socket, scope, room_id)
    end
  end

  defp apply_active_room(socket, scope, room_id, messages, has_more?, last_read_at) do
    old_id = socket.assigns.active_room_id

    if connected?(socket) do
      :ok = Chat.switch_room_subscription(old_id, room_id)
    end

    unread_divider_id = first_unread_message_id(messages, last_read_at, scope.user.id)
    _ = maybe_mark_room_read(socket, scope, room_id)

    rooms = Chat.list_sidebar_rooms(scope)
    room_members = load_room_members(scope, room_id)

    first_msg = List.first(messages)

    socket
    |> cancel_pending_uploads()
    |> assign(:active_room_id, room_id)
    |> assign(:room_members, room_members)
    |> assign_mention_candidates()
    |> assign(:has_more_messages, has_more?)
    |> assign(:oldest_message_id, first_msg && first_msg.id)
    |> assign(:oldest_message_inserted_at, first_msg && first_msg.inserted_at)
    |> assign(:editing_message, nil)
    |> assign(:edit_form, to_form(%{"body" => ""}, as: "edit"))
    |> assign(:replying_to, nil)
    |> assign(:reaction_picker_message_id, nil)
    |> assign(:confirming_delete_message_id, nil)
    |> assign(:lightbox_attachment, nil)
    |> assign(:unread_divider_message_id, unread_divider_id)
    |> assign(:mobile_drawer, nil)
    |> assign(:typing_users, %{})
    |> merge_profile_versions(rooms, room_members)
    |> merge_messages_profile_versions(messages)
    |> assign_rooms_and_title(rooms)
    |> stream(:messages, messages, reset: true)
  end

  defp clear_active_room(socket) do
    if connected?(socket) and is_binary(socket.assigns.active_room_id) do
      :ok = Chat.switch_room_subscription(socket.assigns.active_room_id, nil)
    end

    socket
    |> cancel_pending_uploads()
    |> assign(:active_room_id, nil)
    |> assign(:active_room, nil)
    |> assign(:active_entry, nil)
    |> assign(:room_members, [])
    |> assign_mention_candidates()
    |> assign(:has_more_messages, false)
    |> assign(:oldest_message_id, nil)
    |> assign(:oldest_message_inserted_at, nil)
    |> assign(:editing_message, nil)
    |> assign(:edit_form, to_form(%{"body" => ""}, as: "edit"))
    |> assign(:replying_to, nil)
    |> assign(:reaction_picker_message_id, nil)
    |> assign(:confirming_delete_message_id, nil)
    |> assign(:lightbox_attachment, nil)
    |> assign(:unread_divider_message_id, nil)
    |> assign(:modal, nil)
    |> assign(:modal_error, nil)
    |> assign(:mobile_drawer, nil)
    |> assign(:typing_users, %{})
    |> stream(:messages, [], reset: true)
  end

  defp recover_inaccessible_room(socket, scope, room_id) do
    rooms = Chat.list_sidebar_rooms(scope)

    socket =
      socket
      |> clear_active_room()
      |> assign_rooms_and_title(rooms)
      |> put_flash(:error, "Room not found or access denied.")

    if rooms != [] and not Enum.any?(rooms, &(&1.id == room_id)) do
      push_patch(socket, to: ~p"/")
    else
      socket
    end
  end

  defp maybe_recover_inaccessible_room(socket, scope, active_room_id)
       when is_binary(active_room_id) do
    case Chat.get_member_room(scope, active_room_id) do
      {:ok, _room} -> socket
      {:error, _reason} -> recover_inaccessible_room(socket, scope, active_room_id)
    end
  end

  defp maybe_recover_inaccessible_room(socket, _scope, _active_room_id), do: socket

  defp assign_rooms_and_title(socket, rooms) do
    active_room_id = socket.assigns.active_room_id
    active_entry = Enum.find(rooms, &(&1.id == active_room_id))
    active_room = active_entry && active_entry.room
    page_title = compute_page_title(active_entry, rooms)

    socket
    |> merge_profile_versions(rooms, [])
    |> assign(:rooms, rooms)
    |> assign(:active_entry, active_entry)
    |> assign(:active_room, active_room)
    |> assign(:page_title, page_title)
  end

  defp compute_page_title(active_entry, rooms) do
    base = (active_entry && active_entry.label) || "Chat"

    total_unread =
      Enum.reduce(rooms, 0, fn room, acc -> acc + Map.get(room, :unread_count, 0) end)

    if total_unread > 0 do
      "(#{total_unread}) #{base}"
    else
      base
    end
  end

  defp first_unread_message_id(messages, last_read_at, current_user_id) do
    case Enum.find(messages, &unread_message?(&1, last_read_at, current_user_id)) do
      %{id: id} -> id
      nil -> nil
    end
  end

  defp unread_message?(%{user_id: user_id}, _last_read_at, current_user_id)
       when user_id == current_user_id do
    false
  end

  defp unread_message?(_message, nil, _current_user_id), do: true

  defp unread_message?(%{inserted_at: inserted_at}, last_read_at, _current_user_id) do
    DateTime.compare(inserted_at, last_read_at) == :gt
  end

  defp maybe_mark_room_read(socket, scope, room_id) do
    if connected?(socket) and socket.assigns.tab_visible do
      Chat.mark_room_read(scope, room_id)
    else
      :ok
    end
  end

  defp should_mark_visible_room_read?(socket, was_visible) do
    active_room_id = socket.assigns.active_room_id
    active_entry = socket.assigns.active_entry
    has_unread? = active_entry != nil and Map.get(active_entry, :unread_count, 0) > 0

    is_binary(active_room_id) and (not was_visible or has_unread?)
  end

  defp initial_tab_visible(socket) do
    case get_connect_params(socket) do
      %{"tab_visible" => false} -> false
      _ -> true
    end
  end

  defp load_room_members(scope, room_id) do
    case Chat.list_room_members(scope, room_id) do
      {:ok, list} -> list
      _ -> []
    end
  end

  defp open_dm_and_patch(socket, username) do
    if String.valid?(username) do
      do_open_dm_and_patch(socket, username)
    else
      {:noreply, socket}
    end
  end

  defp assign_mention_candidates(socket) do
    candidates =
      build_mention_candidates(
        socket.assigns.room_members,
        socket.assigns.online_users,
        socket.assigns.current_user.id
      )

    socket
    |> assign(:mention_candidates, candidates)
    |> assign(:mention_candidates_json, Jason.encode!(candidates))
  end

  defp build_mention_candidates(room_members, online_users, current_user_id) do
    online_ids = MapSet.new(online_users, & &1.user_id)

    room_members
    |> Enum.reject(&(&1.user.id == current_user_id))
    |> Enum.map(fn %{user: user} ->
      %{
        username: user.username,
        display_name: user.display_name,
        status: user.status,
        online: MapSet.member?(online_ids, user.id)
      }
    end)
    |> Enum.sort_by(fn candidate ->
      {if(candidate.online, do: 0, else: 1), String.downcase(candidate.username)}
    end)
  end

  defp do_open_dm_and_patch(socket, username) do
    scope = socket.assigns.current_scope

    case Chat.get_or_create_dm(scope, username) do
      {:ok, room} ->
        {:noreply,
         socket
         |> assign(:modal, nil)
         |> assign(:modal_error, nil)
         |> assign(:lightbox_attachment, nil)
         |> assign(:mobile_drawer, nil)
         |> assign(:dm_form, to_form(%{"username" => ""}, as: "dm"))
         |> push_patch(to: ~p"/rooms/#{room.id}")}

      {:error, :cannot_dm_self} ->
        {:noreply, assign(socket, :modal_error, "You cannot open a DM with yourself.")}

      {:error, :user_not_found} ->
        {:noreply, assign(socket, :modal_error, "User not found.")}
    end
  end

  defp valid_utf8_params?(value) when is_binary(value), do: String.valid?(value)

  defp valid_utf8_params?(value) when is_map(value) do
    Enum.all?(value, fn {k, v} -> valid_utf8_params?(k) and valid_utf8_params?(v) end)
  end

  defp valid_utf8_params?(value) when is_list(value) do
    Enum.all?(value, &valid_utf8_params?/1)
  end

  defp valid_utf8_params?(_value), do: true

  defp parse_modal_name("new_channel"), do: :new_channel
  defp parse_modal_name("browse_channels"), do: :browse_channels
  defp parse_modal_name("new_dm"), do: :new_dm
  defp parse_modal_name("invite"), do: :invite
  defp parse_modal_name("edit_topic"), do: :edit_topic
  defp parse_modal_name("search"), do: :search
  defp parse_modal_name("members"), do: :members
  defp parse_modal_name(_), do: nil

  defp format_changeset_errors(changeset) do
    changeset
    |> Changeset.traverse_errors(&translate_error/1)
    |> Enum.map_join("; ", fn {field, errs} -> "#{field}: #{Enum.join(errs, ", ")}" end)
  end
end
