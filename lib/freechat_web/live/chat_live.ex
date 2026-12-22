defmodule FreechatWeb.ChatLive do
  @moduledoc """
  Unified real-time chat workspace LiveView supporting channels, DMs, FTS5
  search, keyset pagination, unread dividers, browser notifications toggle,
  typing indicators, emoji reactions, reply quotes, image uploads with
  full-screen lightbox, and `Phoenix.Presence` synchronized across Web and SSH.
  """

  use FreechatWeb, :live_view

  import FreechatWeb.ChatComponents
  import FreechatWeb.ComposerComponents
  import FreechatWeb.MessageComponents

  alias Freechat.Accounts
  alias Freechat.Accounts.User
  alias Freechat.Chat
  alias Freechat.Chat.Message
  alias Freechat.Chat.Room
  alias FreechatWeb.ChatLive.MessageActions
  alias FreechatWeb.ChatLive.ModalComponent
  alias FreechatWeb.ChatLive.Uploads
  alias FreechatWeb.Presence
  alias FreechatWeb.ProfileSync
  alias Phoenix.PubSub
  alias Phoenix.Socket.Broadcast

  @page_limit 50
  @typing_throttle_ms 2_000
  @typing_ttl_ms 4_000
  @max_sidebar_drain 500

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

    {:ok,
     socket
     |> assign(:current_user, scope.user)
     |> assign(:rooms, [])
     |> assign(:discoverable_rooms, Chat.list_discoverable_public_rooms(scope))
     |> assign(:online_users, Presence.list_online_users())
     |> assign(:active_room_id, nil)
     |> assign(:active_room, nil)
     |> assign(:active_entry, nil)
     |> assign(:page_title, "Chat")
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
     |> assign(:last_sent_message_id, nil)
     |> assign(:last_deleted_message_id, nil)
     |> assign(:room_members, [])
     |> assign(:mention_candidates, [])
     |> assign(:mention_candidates_json, "[]")
     |> assign(:composer_reset_seq, 0)
     |> assign(:consumed_upload_refs, MapSet.new())
     |> assign(:user_profile_versions, ProfileSync.initial_versions(scope.user, []))
     |> assign(:modal, nil)
     |> assign(:mobile_drawer, nil)
     |> assign(:message_form, to_form(%{"body" => ""}, as: "message"))
     |> assign(:edit_form, to_form(%{"body" => ""}, as: "edit"))
     |> allow_upload(:images, Uploads.upload_options())
     |> stream(:messages, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    scope = socket.assigns.current_scope
    room_id = params["room_id"]

    if active_room_repatch?(socket, room_id) do
      {:noreply, handle_active_room_repatch(socket, scope)}
    else
      rooms = Chat.list_sidebar_rooms(scope)
      handle_room_transition(socket, scope, room_id, rooms)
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

      <.live_component
        :if={@modal}
        module={ModalComponent}
        id="chat-modal-component"
        modal={@modal}
        current_scope={@current_scope}
        active_room={@active_room}
        room_members={@room_members}
        discoverable_rooms={@discoverable_rooms}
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
      dispatch_send_submit(socket, room_id, body)
    else
      {:noreply, socket}
    end
  end

  def handle_event("typing", %{"message" => %{"body" => body}} = params, socket)
      when is_binary(body) do
    if String.valid?(body) do
      upload_target? = params["_target"] == ["images"]
      handle_valid_typing(socket, body, upload_target?)
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel_upload", %{"ref" => ref}, socket) when is_binary(ref) do
    {:noreply, Uploads.safe_cancel(socket, ref)}
  end

  def handle_event("load_older_messages", _params, socket) do
    scope = socket.assigns.current_scope
    room_id = socket.assigns.active_room_id
    before_id = socket.assigns.oldest_message_id
    before_inserted_at = socket.assigns.oldest_message_inserted_at

    if is_binary(room_id) and (is_binary(before_id) or match?(%DateTime{}, before_inserted_at)) do
      {:noreply,
       MessageActions.load_older_messages(
         socket,
         scope,
         room_id,
         before_id,
         before_inserted_at,
         @page_limit,
         &recover_inaccessible_room(&1, scope, &2)
       )}
    else
      {:noreply, assign(socket, :has_more_messages, false)}
    end
  end

  def handle_event("start_edit_message", %{"id" => message_id}, socket)
      when is_binary(message_id) do
    {:noreply, MessageActions.start_edit(socket, message_id, &recover_fn/2)}
  end

  def handle_event("cancel_edit_message", _params, socket) do
    {:noreply, MessageActions.cancel_edit(socket)}
  end

  def handle_event("save_edit_message", %{"edit" => %{"body" => body}}, socket)
      when is_binary(body) do
    with true <- String.valid?(body),
         %{id: message_id} <- socket.assigns.editing_message do
      {:noreply, MessageActions.save_edit(socket, message_id, body, &recover_fn/2)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("request_delete_message", %{"id" => message_id}, socket)
      when is_binary(message_id) do
    if String.valid?(message_id) do
      {:noreply, MessageActions.request_delete(socket, message_id, &recover_fn/2)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel_delete_message", _params, socket) do
    {:noreply, MessageActions.cancel_delete(socket, &recover_fn/2)}
  end

  def handle_event("confirm_delete_message", %{"id" => message_id}, socket)
      when is_binary(message_id) do
    if String.valid?(message_id) do
      dispatch_confirm_delete(socket, message_id)
    else
      {:noreply, socket}
    end
  end

  def handle_event("start_reply", %{"id" => message_id}, socket) when is_binary(message_id) do
    {:noreply, MessageActions.start_reply(socket, message_id, &recover_fn/2)}
  end

  def handle_event("cancel_reply", _params, socket) do
    {:noreply, assign(socket, :replying_to, nil)}
  end

  def handle_event("toggle_reaction_picker", %{"id" => message_id}, socket)
      when is_binary(message_id) do
    if String.valid?(message_id) do
      {:noreply, MessageActions.toggle_reaction_picker(socket, message_id, &recover_fn/2)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_reaction_picker", _params, socket) do
    {:noreply, MessageActions.close_reaction_picker(socket, &recover_fn/2)}
  end

  def handle_event("toggle_reaction", params, socket) when is_map(params) do
    message_id = params["id"] || params["message-id"] || params["message_id"]
    emoji = params["emoji"]

    if is_binary(message_id) and is_binary(emoji) and String.valid?(message_id) and
         String.valid?(emoji) do
      {:noreply, MessageActions.toggle_reaction(socket, message_id, emoji, &recover_fn/2)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("tab_visibility", %{"visible" => visible}, socket) when is_boolean(visible) do
    was_visible = socket.assigns.tab_visible
    socket = assign(socket, :tab_visible, visible)
    scope = socket.assigns.current_scope

    cond do
      visible and connected?(socket) and should_mark_visible_room_read?(socket, was_visible) ->
        _ = Chat.mark_room_read(scope, socket.assigns.active_room_id)
        {:noreply, refresh_sidebar_rooms(socket)}

      not visible and was_visible ->
        {:noreply, MessageActions.dismiss_unread_divider(socket, scope)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event("open_modal", %{"modal" => modal}, socket) when is_binary(modal) do
    modal_atom = parse_modal_name(modal)

    if modal_allowed_for_room?(modal_atom, socket.assigns.active_room) do
      open_allowed_modal(socket, modal_atom)
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_modal", _params, socket) do
    {:noreply, assign(socket, :modal, nil)}
  end

  def handle_event("open_lightbox", params, socket) when is_map(params) do
    message_id = params["message-id"] || params["message_id"]
    attachment_id = params["attachment-id"] || params["attachment_id"]

    if is_binary(message_id) and is_binary(attachment_id) and String.valid?(message_id) and
         String.valid?(attachment_id) do
      {:noreply, MessageActions.open_lightbox(socket, message_id, attachment_id, &recover_fn/2)}
    else
      {:noreply, socket}
    end
  end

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
       mobile_drawer: nil,
       replying_to: nil
     )
     |> MessageActions.cancel_edit()
     |> MessageActions.refresh_stream_messages_or_recover(
       scope,
       [prev_picker_id, prev_confirm_id],
       &recover_fn/2
     )}
  end

  def handle_event("jump_to_room", params, socket) when is_map(params) do
    room_id = params["room_id"] || params["room-id"]
    scope = socket.assigns.current_scope

    with true <- is_binary(room_id) and String.valid?(room_id),
         {:ok, room} <- Chat.get_member_room(scope, room_id) do
      {:noreply,
       socket
       |> assign(:modal, nil)
       |> assign(:lightbox_attachment, nil)
       |> assign(:mobile_drawer, nil)
       |> push_patch(to: ~p"/rooms/#{room.id}")}
    else
      _ -> {:noreply, socket}
    end
  end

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

      {:error, reason} when reason in [:unauthorized, :not_found] ->
        {:noreply, recover_inaccessible_room(socket, scope, room_id)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not leave channel.")}
    end
  end

  def handle_event("start_dm_user", %{"username" => username}, socket) when is_binary(username) do
    if String.valid?(username) do
      do_start_dm_user(socket, username)
    else
      {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:chat_modal, :patch_room, room_id}, socket) do
    {:noreply,
     socket
     |> assign(:modal, nil)
     |> assign(:lightbox_attachment, nil)
     |> assign(:mobile_drawer, nil)
     |> push_patch(to: ~p"/rooms/#{room_id}")}
  end

  def handle_info({:chat_modal, :member_invited, target}, socket) do
    {:noreply,
     socket
     |> ProfileSync.put_version(target)
     |> assign(:modal, nil)
     |> put_flash(:info, "Invited @#{target.username} to this channel.")}
  end

  def handle_info({:chat_modal, :topic_updated, room}, socket) do
    {:noreply,
     socket
     |> assign(:modal, nil)
     |> assign(:active_room, room)
     |> refresh_sidebar_rooms()}
  end

  def handle_info({:chat_modal, :search_profiles, messages}, socket) do
    {:noreply, ProfileSync.merge_messages(socket, messages)}
  end

  def handle_info({:chat_modal, :recover_inaccessible_room, room_id}, socket) do
    {:noreply, recover_inaccessible_room(socket, socket.assigns.current_scope, room_id)}
  end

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
       |> ProfileSync.merge_message(message)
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
       |> ProfileSync.merge_message(message)
       |> MessageActions.maybe_update_replying_to(message)
       |> stream_insert(:messages, message, update_only: true)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:message_deleted, %{id: id, room_id: room_id}}, socket)
      when is_binary(id) and is_binary(room_id) do
    if room_id == socket.assigns.active_room_id do
      {:noreply, handle_active_room_delete(socket, id)}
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
    next =
      if updated_user.id == socket.assigns.current_user.id do
        ProfileSync.handle_own_update(
          socket,
          updated_user,
          connected?(socket),
          &patch_user_in_assigns/2
        )
      else
        ProfileSync.handle_other_update(socket, updated_user, &patch_user_in_assigns/2)
      end

    {:noreply, next}
  end

  def handle_info({:room_members_updated, room_id}, socket) when is_binary(room_id) do
    if room_id == socket.assigns.active_room_id do
      {:noreply, handle_active_room_members_updated(socket, room_id)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:room_activity, room_id, _inserted_at}, socket) when is_binary(room_id) do
    {:noreply, refresh_sidebar_rooms(socket)}
  end

  def handle_info({:room_unread_updated, room_id}, socket) when is_binary(room_id) do
    {:noreply, refresh_sidebar_rooms(socket)}
  end

  def handle_info({:room_added, %Room{id: id}}, socket) when is_binary(id) do
    scope = socket.assigns.current_scope
    rooms = Chat.list_sidebar_rooms(scope)

    {:noreply,
     socket
     |> assign_rooms_and_title(rooms, socket.assigns.room_members)
     |> assign(:discoverable_rooms, Chat.list_discoverable_public_rooms(scope))}
  end

  def handle_info({:room_removed, room_id}, socket) when is_binary(room_id) do
    scope = socket.assigns.current_scope
    rooms = Chat.list_sidebar_rooms(scope)

    socket =
      socket
      |> assign(:discoverable_rooms, Chat.list_discoverable_public_rooms(scope))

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
    {:noreply, refresh_sidebar_rooms(socket)}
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

  defp dispatch_send_submit(socket, room_id, body) do
    scope = socket.assigns.current_scope

    case Uploads.handle_send_submit(socket, room_id, body) do
      {:sent, next_socket, message} ->
        {:noreply,
         next_socket
         |> ProfileSync.merge_message(message)
         |> MessageActions.clear_confirming_delete(scope)
         |> MessageActions.dismiss_unread_divider(scope)
         |> stream_insert(:messages, message)
         |> assign(:last_sent_message_id, message.id)
         |> refresh_sidebar_rooms()}

      {:recover_room, next_socket, target_room_id} ->
        {:noreply, recover_inaccessible_room(next_socket, scope, target_room_id)}

      {:noreply, next_socket} ->
        {:noreply, next_socket}
    end
  end

  defp dispatch_confirm_delete(socket, message_id) do
    case MessageActions.confirm_delete(socket, message_id, &recover_fn/2) do
      {:deleted, next_socket, deleted_id} ->
        {:noreply,
         next_socket
         |> assign(:last_deleted_message_id, deleted_id)
         |> refresh_sidebar_rooms()}

      {:noreply, next_socket} ->
        {:noreply, next_socket}
    end
  end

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
     |> Uploads.prune_consumed_refs()
     |> assign(:message_form, to_form(%{"body" => body}, as: "message"))}
  end

  defp open_allowed_modal(socket, modal_atom) do
    scope = socket.assigns.current_scope

    case MessageActions.dismiss_stream_overlays_or_recover(socket, scope, &recover_fn/2) do
      {:recovered, recovered_socket} ->
        {:noreply, recovered_socket}

      {:ok, socket} ->
        {:noreply, open_modal_after_dismiss(socket, scope, modal_atom)}
    end
  end

  defp open_modal_after_dismiss(socket, scope, modal_atom) do
    case fetch_modal_room_members(socket, scope, modal_atom) do
      {:ok, members} ->
        socket
        |> assign(:modal, modal_atom)
        |> assign(:lightbox_attachment, nil)
        |> assign(:mobile_drawer, nil)
        |> assign(:room_members, members)
        |> assign_mention_candidates()
        |> ProfileSync.merge_rooms_and_members(socket.assigns.rooms, members)
        |> assign(:discoverable_rooms, Chat.list_discoverable_public_rooms(scope))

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

  defp fetch_modal_room_members(socket, _scope, _modal_atom),
    do: {:ok, socket.assigns.room_members}

  defp modal_allowed_for_room?(modal, _active_room)
       when modal in [:new_channel, :browse_channels, :new_dm, :search],
       do: true

  defp modal_allowed_for_room?(:members, active_room), do: not is_nil(active_room)

  defp modal_allowed_for_room?(modal, %Room{kind: kind})
       when modal in [:edit_topic, :invite] and kind in [:public, :private],
       do: true

  defp modal_allowed_for_room?(_modal, _active_room), do: false

  defp handle_active_room_message(socket, message) do
    scope = socket.assigns.current_scope
    typing_users = Map.delete(socket.assigns.typing_users, message.user_id)
    echo? = message.id == socket.assigns.last_sent_message_id

    socket =
      cond do
        socket.assigns.tab_visible and message.user_id == scope.user.id ->
          MessageActions.dismiss_unread_divider(socket, scope)

        socket.assigns.tab_visible ->
          _ = Chat.mark_room_read(scope, message.room_id)
          socket

        true ->
          maybe_set_unread_divider(socket, message, scope.user.id)
      end

    socket =
      socket
      |> ProfileSync.merge_message(message)
      |> stream_insert(:messages, message)
      |> assign(:typing_users, typing_users)

    if echo? do
      assign(socket, :last_sent_message_id, nil)
    else
      refresh_sidebar_rooms(socket)
    end
  end

  defp handle_active_room_delete(socket, id) do
    echo? = id == socket.assigns.last_deleted_message_id

    socket =
      socket
      |> MessageActions.clear_deleted_message_refs(id)
      |> stream_delete_by_dom_id(:messages, "messages-#{id}")

    if echo? do
      assign(socket, :last_deleted_message_id, nil)
    else
      refresh_sidebar_rooms(socket)
    end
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
      |> ProfileSync.merge_rooms_and_members(rooms, room_members)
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
        |> ProfileSync.merge_messages(messages)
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

  defp patch_user_in_assigns(socket, updated_user) do
    rooms = ProfileSync.patch_rooms_peer_user(socket.assigns.rooms, updated_user)
    room_members = ProfileSync.patch_room_members(socket.assigns.room_members, updated_user)
    online_users = ProfileSync.patch_online_users(socket.assigns.online_users, updated_user)
    replying_to = ProfileSync.patch_message_user(socket.assigns.replying_to, updated_user)
    editing_message = ProfileSync.patch_message_user(socket.assigns.editing_message, updated_user)

    socket
    |> assign(:room_members, room_members)
    |> assign(:online_users, online_users)
    |> assign(:replying_to, replying_to)
    |> assign(:editing_message, editing_message)
    |> assign_mention_candidates()
    |> assign_rooms_and_title(rooms)
  end

  defp active_room_repatch?(socket, room_id) do
    is_binary(room_id) and room_id == socket.assigns.active_room_id and
      not is_nil(socket.assigns.active_room)
  end

  defp handle_active_room_repatch(socket, scope) do
    socket = assign(socket, :mobile_drawer, nil)

    if connected?(socket) and socket.assigns.tab_visible and
         entry_has_unread?(socket.assigns.active_entry) do
      case Chat.mark_room_read(scope, socket.assigns.active_room_id) do
        :ok ->
          socket
          |> assign(:unread_divider_message_id, nil)
          |> refresh_sidebar_rooms()

        {:error, _reason} ->
          recover_inaccessible_room(socket, scope, socket.assigns.active_room_id)
      end
    else
      socket
    end
  end

  defp handle_room_transition(socket, scope, room_id, rooms) do
    case resolve_target_room(scope, room_id, rooms) do
      {:ok, target_room_id} ->
        {:noreply, activate_room(socket, scope, target_room_id, rooms)}

      {:error, :redirect_home} ->
        {:noreply,
         socket
         |> assign_rooms_and_title(rooms)
         |> put_flash(:error, "Room not found or access denied.")
         |> push_patch(to: ~p"/")}

      :empty ->
        {:noreply, socket |> clear_active_room() |> assign_rooms_and_title(rooms)}
    end
  end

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

  defp activate_room(socket, scope, room_id, rooms) do
    case Chat.list_messages_page(scope, room_id, limit: @page_limit) do
      {:ok, %{messages: messages, has_more?: has_more?, last_read_at: last_read_at}} ->
        apply_active_room(socket, scope, room_id, rooms, messages, has_more?, last_read_at)

      {:error, _reason} ->
        recover_inaccessible_room(socket, scope, room_id)
    end
  end

  defp apply_active_room(socket, scope, room_id, rooms, messages, has_more?, last_read_at) do
    old_id = socket.assigns.active_room_id

    if connected?(socket) do
      :ok = Chat.switch_room_subscription(old_id, room_id)
    end

    unread_divider_id = first_unread_message_id(messages, last_read_at, scope.user.id)
    marked_read? = maybe_mark_room_read(socket, scope, room_id)
    prev_entry = Enum.find(rooms, &(&1.id == room_id))

    rooms =
      if marked_read? and (is_nil(prev_entry) or entry_has_unread?(prev_entry)) do
        Chat.list_sidebar_rooms(scope)
      else
        rooms
      end

    room_members = load_room_members(scope, room_id)
    first_msg = List.first(messages)

    socket
    |> Uploads.cancel_pending()
    |> assign(:active_room_id, room_id)
    |> assign(:room_members, room_members)
    |> assign_mention_candidates()
    |> assign(:has_more_messages, has_more?)
    |> assign(:oldest_message_id, first_msg && first_msg.id)
    |> assign(:oldest_message_inserted_at, first_msg && first_msg.inserted_at)
    |> MessageActions.cancel_edit()
    |> assign(:replying_to, nil)
    |> assign(:reaction_picker_message_id, nil)
    |> assign(:confirming_delete_message_id, nil)
    |> assign(:lightbox_attachment, nil)
    |> assign(:unread_divider_message_id, unread_divider_id)
    |> assign(:modal, nil)
    |> assign(:mobile_drawer, nil)
    |> assign(:typing_users, %{})
    |> assign_rooms_and_title(rooms, room_members)
    |> ProfileSync.merge_messages(messages)
    |> stream(:messages, messages, reset: true)
  end

  defp clear_active_room(socket) do
    if connected?(socket) and is_binary(socket.assigns.active_room_id) do
      :ok = Chat.switch_room_subscription(socket.assigns.active_room_id, nil)
    end

    socket
    |> Uploads.cancel_pending()
    |> assign(:active_room_id, nil)
    |> assign(:active_room, nil)
    |> assign(:active_entry, nil)
    |> assign(:room_members, [])
    |> assign_mention_candidates()
    |> assign(:has_more_messages, false)
    |> assign(:oldest_message_id, nil)
    |> assign(:oldest_message_inserted_at, nil)
    |> MessageActions.cancel_edit()
    |> assign(:replying_to, nil)
    |> assign(:reaction_picker_message_id, nil)
    |> assign(:confirming_delete_message_id, nil)
    |> assign(:lightbox_attachment, nil)
    |> assign(:unread_divider_message_id, nil)
    |> assign(:modal, nil)
    |> assign(:mobile_drawer, nil)
    |> assign(:typing_users, %{})
    |> stream(:messages, [], reset: true)
  end

  defp recover_fn(socket, room_id) do
    recover_inaccessible_room(socket, socket.assigns.current_scope, room_id)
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

  defp refresh_sidebar_rooms(socket) do
    drain_pending_sidebar_signals(@max_sidebar_drain)
    rooms = Chat.list_sidebar_rooms(socket.assigns.current_scope)
    assign_rooms_and_title(socket, rooms)
  end

  defp drain_pending_sidebar_signals(0), do: :ok

  defp drain_pending_sidebar_signals(remaining) do
    receive do
      {:room_activity, room_id, _inserted_at} when is_binary(room_id) ->
        drain_pending_sidebar_signals(remaining - 1)

      {:room_unread_updated, room_id} when is_binary(room_id) ->
        drain_pending_sidebar_signals(remaining - 1)

      {:room_updated, %Room{id: id}} when is_binary(id) ->
        drain_pending_sidebar_signals(remaining - 1)
    after
      0 -> :ok
    end
  end

  defp assign_rooms_and_title(socket, rooms, room_members \\ []) do
    active_room_id = socket.assigns.active_room_id
    active_entry = Enum.find(rooms, &(&1.id == active_room_id))
    active_room = active_entry && active_entry.room
    page_title = compute_page_title(active_entry, rooms)

    socket
    |> assign(:rooms, rooms)
    |> assign(:active_entry, active_entry)
    |> assign(:active_room, active_room)
    |> assign(:page_title, page_title)
    |> ProfileSync.merge_rooms_and_members(rooms, room_members)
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

  defp entry_has_unread?(nil), do: false

  defp entry_has_unread?(entry) do
    Map.get(entry, :unread?, false) or Map.get(entry, :unread_count, 0) > 0 or
      Map.get(entry, :mention_count, 0) > 0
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
      _ = Chat.mark_room_read(scope, room_id)
      true
    else
      false
    end
  end

  defp should_mark_visible_room_read?(socket, was_visible) do
    active_room_id = socket.assigns.active_room_id

    is_binary(active_room_id) and
      (not was_visible or entry_has_unread?(socket.assigns.active_entry))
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

  defp do_start_dm_user(socket, username) do
    scope = socket.assigns.current_scope

    case Chat.get_or_create_dm(scope, username) do
      {:ok, room} ->
        {:noreply,
         socket
         |> assign(:modal, nil)
         |> assign(:lightbox_attachment, nil)
         |> assign(:mobile_drawer, nil)
         |> push_patch(to: ~p"/rooms/#{room.id}")}

      {:error, :cannot_dm_self} ->
        {:noreply, put_flash(socket, :error, "You cannot open a DM with yourself.")}

      {:error, :user_not_found} ->
        {:noreply, put_flash(socket, :error, "User not found.")}
    end
  end

  defp assign_mention_candidates(socket) do
    candidates =
      build_mention_candidates(
        socket.assigns.room_members,
        socket.assigns.online_users,
        socket.assigns.current_user.id
      )

    if candidates == socket.assigns.mention_candidates do
      socket
    else
      socket
      |> assign(:mention_candidates, candidates)
      |> assign(:mention_candidates_json, Jason.encode!(candidates))
    end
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

  defp parse_modal_name("new_channel"), do: :new_channel
  defp parse_modal_name("browse_channels"), do: :browse_channels
  defp parse_modal_name("new_dm"), do: :new_dm
  defp parse_modal_name("invite"), do: :invite
  defp parse_modal_name("edit_topic"), do: :edit_topic
  defp parse_modal_name("search"), do: :search
  defp parse_modal_name("members"), do: :members
  defp parse_modal_name(_), do: nil
end
