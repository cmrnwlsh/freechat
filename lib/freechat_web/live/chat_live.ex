defmodule FreechatWeb.ChatLive do
  @moduledoc """
  3-column real-time Phoenix LiveView chat workspace sharing channels, DMs,
  unread state, FTS5 search, edits/deletes, typing indicators, and
  `Phoenix.Presence` (`web` / `ssh`) with the SSH TUI.
  """

  use FreechatWeb, :live_view

  alias Freechat.Chat
  alias FreechatWeb.Presence

  @page_limit 50
  @typing_throttle_ms 2_000
  @typing_ttl_ms 4_000

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    :ok = Chat.ensure_user_default_memberships(scope)

    if connected?(socket) do
      :ok = Chat.subscribe_user(scope, nil)
      :ok = Phoenix.PubSub.subscribe(Freechat.PubSub, Presence.topic())
      {:ok, _} = Presence.track_session(self(), scope.user, :web)
    end

    rooms = Chat.list_sidebar_rooms(scope)
    discoverable_rooms = Chat.list_discoverable_public_rooms(scope)

    {:ok,
     socket
     |> assign(:page_title, "Chat")
     |> assign(:current_user, scope.user)
     |> assign(:rooms, rooms)
     |> assign(:discoverable_rooms, discoverable_rooms)
     |> assign(:online_users, Presence.list_online_users())
     |> assign(:active_room_id, nil)
     |> assign(:active_room, nil)
     |> assign(:active_entry, nil)
     |> assign(:has_more_messages, false)
     |> assign(:oldest_message_id, nil)
     |> assign(:editing_message, nil)
     |> assign(:typing_users, %{})
     |> assign(:last_typing_sent_at, nil)
     |> assign(:room_members, [])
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
        {:noreply, assign(socket, :rooms, rooms)}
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

        <section class="flex-1 flex flex-col min-w-0 min-h-0 overflow-hidden bg-zinc-950">
          <.room_header active_room={@active_room} active_entry={@active_entry} />

          <div
            id="messages-scroll-container"
            phx-hook="ChatScroll"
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
              <div
                :for={{dom_id, message} <- @streams.messages}
                id={dom_id}
                class="flex items-start gap-3.5 group rounded-xl px-2 py-1 -mx-2 hover:bg-zinc-900/50 transition-colors"
              >
                <div class="size-9 rounded-xl bg-indigo-600/20 border border-indigo-500/30 flex items-center justify-center text-sm font-bold text-indigo-300 shrink-0">
                  {avatar_initial(message.user)}
                </div>

                <div class="min-w-0 flex-1">
                  <div class="flex flex-wrap items-center justify-between gap-2">
                    <div class="flex flex-wrap items-center gap-2">
                      <span class="font-semibold text-sm text-white">
                        {sender_name(message.user)}
                      </span>
                      <span class="text-xs text-zinc-500">
                        @{sender_username(message.user)}
                      </span>
                      <.origin_badge origin={message.origin} />
                      <time class="text-[11px] text-zinc-500 font-mono">
                        {Calendar.strftime(message.inserted_at, "%H:%M")}
                      </time>
                      <span :if={message.edited_at} class="text-[11px] text-zinc-500 italic">
                        (edited)
                      </span>
                    </div>

                    <div class="flex items-center gap-1 opacity-0 group-hover:opacity-100 focus-within:opacity-100 transition-opacity">
                      <button
                        :if={message.user_id == @current_user.id}
                        type="button"
                        id={"edit-msg-#{message.id}"}
                        phx-click="start_edit_message"
                        phx-value-id={message.id}
                        title="Edit message"
                        class="rounded px-1.5 py-0.5 text-[11px] text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100 cursor-pointer"
                      >
                        Edit
                      </button>
                      <button
                        :if={can_delete_message?(message, @current_user, @active_entry)}
                        type="button"
                        id={"delete-msg-#{message.id}"}
                        phx-click="delete_message"
                        phx-value-id={message.id}
                        title="Delete message"
                        class="rounded px-1.5 py-0.5 text-[11px] text-rose-400 hover:bg-rose-950/70 hover:text-rose-200 cursor-pointer"
                      >
                        Delete
                      </button>
                    </div>
                  </div>
                  <div
                    phx-no-format
                    class="mt-0.5 text-sm text-zinc-200 whitespace-pre-wrap break-words"
                  >{format_message_body(message, @current_user)}</div>
                </div>
              </div>
            </div>
          </div>

          <footer
            :if={@active_room}
            class="shrink-0 border-t border-zinc-800/90 bg-zinc-900/40 px-3 sm:px-6 pt-3 pb-safe space-y-2"
          >
            <div
              :if={map_size(@typing_users) > 0}
              id="typing-indicator"
              class="text-xs text-emerald-400 font-mono"
            >
              {format_typing_users(@typing_users)}
            </div>

            <div
              :if={@editing_message}
              class="rounded-xl border border-indigo-500/30 bg-indigo-950/25 p-3 space-y-2"
            >
              <div class="flex items-center justify-between text-xs text-indigo-300">
                <span>Editing message</span>
                <button
                  type="button"
                  phx-click="cancel_edit_message"
                  class="text-zinc-400 hover:text-white cursor-pointer"
                >
                  Cancel
                </button>
              </div>
              <.form
                for={@edit_form}
                id="edit-message-form"
                phx-submit="save_edit_message"
                class="flex items-center gap-2"
              >
                <input
                  type="text"
                  name={@edit_form[:body].name}
                  id={@edit_form[:body].id}
                  value={@edit_form[:body].value}
                  autocomplete="off"
                  class="flex-1 min-w-0 rounded-lg border border-zinc-700 bg-zinc-900 px-3 py-1.5 text-sm text-zinc-100 focus:border-indigo-500 focus:outline-none"
                />
                <.button type="submit">Save</.button>
              </.form>
            </div>

            <.form
              for={@message_form}
              id="message-form"
              phx-submit="send_message"
              phx-change="typing"
              class="flex items-center gap-2 sm:gap-3"
            >
              <input
                type="text"
                name={@message_form[:body].name}
                id={@message_form[:body].id}
                value={@message_form[:body].value}
                placeholder={"Message #{@active_entry && @active_entry.label}"}
                autocomplete="off"
                autofocus
                phx-debounce="250"
                class="flex-1 min-w-0 rounded-xl border border-zinc-700/80 bg-zinc-900 px-4 py-2.5 text-sm text-zinc-100 placeholder-zinc-500 focus:border-indigo-500 focus:outline-none focus:ring-1 focus:ring-indigo-500"
              />
              <.button type="submit" phx-disable-with="Sending..." class="shrink-0">
                <.icon name="hero-paper-airplane-mini" class="size-4" />
                <span>Send</span>
              </.button>
            </.form>
          </footer>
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
    </div>
    """
  end

  attr :rooms, :list, required: true
  attr :active_room_id, :string, default: nil
  attr :current_user, :map, required: true
  attr :mobile_open, :boolean, default: false

  defp sidebar_nav(assigns) do
    channels = Enum.filter(assigns.rooms, &(&1.kind in [:public, :private]))
    dms = Enum.filter(assigns.rooms, &(&1.kind == :dm))

    assigns =
      assigns
      |> assign(:channels, channels)
      |> assign(:dms, dms)

    ~H"""
    <aside class={[
      "border-r border-zinc-800 flex-col min-h-0",
      if(@mobile_open,
        do:
          "fixed inset-y-0 left-0 z-40 flex w-72 max-w-[85vw] bg-zinc-900 shadow-2xl md:static md:z-auto md:w-64 md:max-w-none md:bg-zinc-900/70 md:shadow-none",
        else: "hidden md:flex w-64 shrink-0 bg-zinc-900/70"
      )
    ]}>
      <div class="px-4 py-3.5 border-b border-zinc-800 flex items-center justify-between gap-2">
        <div class="flex items-center gap-2">
          <span class="size-2.5 rounded-full bg-emerald-400"></span>
          <span class="font-bold tracking-tight text-white">Freechat</span>
        </div>
        <div class="flex items-center gap-1.5">
          <span
            class="rounded-md bg-zinc-800 px-2 py-0.5 font-mono text-[10px] text-zinc-400 truncate max-w-[110px]"
            title={Atom.to_string(node())}
          >
            {Freechat.DB.mode()}
          </span>
          <button
            type="button"
            id="close-nav-drawer-btn"
            phx-click="close_overlays"
            title="Close navigation drawer"
            class="md:hidden rounded p-1 text-zinc-400 hover:bg-zinc-800 hover:text-white cursor-pointer"
          >
            <.icon name="hero-x-mark-mini" class="size-4" />
          </button>
        </div>
      </div>

      <div class="flex-1 overflow-y-auto px-3 py-4 space-y-6 chat-scroll">
        <div>
          <div class="flex items-center justify-between px-2 mb-1.5">
            <span class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400">
              Channels
            </span>
            <div class="flex items-center gap-1">
              <button
                type="button"
                id="browse-channels-btn"
                phx-click="open_modal"
                phx-value-modal="browse_channels"
                title="Browse public channels"
                class="rounded p-1 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100 cursor-pointer"
              >
                <.icon name="hero-globe-alt-mini" class="size-4" />
              </button>
              <button
                type="button"
                id="new-channel-btn"
                phx-click="open_modal"
                phx-value-modal="new_channel"
                title="Create channel"
                class="rounded p-1 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100 cursor-pointer"
              >
                <.icon name="hero-plus-mini" class="size-4" />
              </button>
            </div>
          </div>

          <ul class="space-y-0.5">
            <li :for={entry <- @channels} id={"sidebar-room-#{entry.id}"}>
              <.link
                patch={~p"/rooms/#{entry.id}"}
                class={[
                  "flex items-center justify-between rounded-lg px-2.5 py-1.5 text-sm transition-colors",
                  entry.id == @active_room_id && "bg-indigo-600/25 text-white font-semibold",
                  entry.id != @active_room_id && entry.unread? &&
                    "text-white font-semibold hover:bg-zinc-800/70",
                  entry.id != @active_room_id && !entry.unread? &&
                    "text-zinc-400 hover:bg-zinc-800/70 hover:text-zinc-200"
                ]}
              >
                <span class="flex items-center gap-1.5 truncate">
                  <.icon
                    :if={entry.kind == :private}
                    name="hero-lock-closed-mini"
                    class="size-3.5 shrink-0 text-amber-400"
                  />
                  <.icon
                    :if={entry.kind == :public}
                    name="hero-hashtag-mini"
                    class="size-3.5 shrink-0 text-zinc-500"
                  />
                  <span class="truncate">{entry.name}</span>
                </span>
                <.room_badges unread?={entry.unread?} mention_count={entry.mention_count} />
              </.link>
            </li>
          </ul>
        </div>

        <div>
          <div class="flex items-center justify-between px-2 mb-1.5">
            <span class="text-[11px] font-semibold uppercase tracking-wider text-zinc-400">
              Direct Messages
            </span>
            <button
              type="button"
              id="new-dm-btn"
              phx-click="open_modal"
              phx-value-modal="new_dm"
              title="New direct message"
              class="rounded p-1 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100 cursor-pointer"
            >
              <.icon name="hero-plus-mini" class="size-4" />
            </button>
          </div>

          <p :if={@dms == []} class="px-2.5 py-1 text-xs text-zinc-600">
            No DMs yet
          </p>

          <ul class="space-y-0.5">
            <li :for={entry <- @dms} id={"sidebar-room-#{entry.id}"}>
              <.link
                patch={~p"/rooms/#{entry.id}"}
                class={[
                  "flex items-center justify-between rounded-lg px-2.5 py-1.5 text-sm transition-colors",
                  entry.id == @active_room_id && "bg-indigo-600/25 text-white font-semibold",
                  entry.id != @active_room_id && entry.unread? &&
                    "text-white font-semibold hover:bg-zinc-800/70",
                  entry.id != @active_room_id && !entry.unread? &&
                    "text-zinc-400 hover:bg-zinc-800/70 hover:text-zinc-200"
                ]}
              >
                <span class="truncate">{entry.label}</span>
                <.room_badges unread?={entry.unread?} mention_count={entry.mention_count} />
              </.link>
            </li>
          </ul>
        </div>
      </div>

      <div class="border-t border-zinc-800 p-3 flex items-center justify-between gap-2 bg-zinc-900/90">
        <div class="min-w-0">
          <p class="text-sm font-semibold text-white truncate">@{@current_user.username}</p>
          <p class="text-[11px] text-emerald-400 font-mono">web connected</p>
        </div>

        <div class="flex items-center gap-1 shrink-0">
          <.link
            navigate={~p"/settings"}
            title="SSH & Account Settings"
            class="rounded-lg p-1.5 text-zinc-400 hover:bg-zinc-800 hover:text-white"
          >
            <.icon name="hero-cog-6-tooth-mini" class="size-4" />
          </.link>
          <.link
            href={~p"/logout"}
            method="delete"
            title="Log out"
            class="rounded-lg p-1.5 text-zinc-400 hover:bg-zinc-800 hover:text-rose-400"
          >
            <.icon name="hero-arrow-right-on-rectangle-mini" class="size-4" />
          </.link>
        </div>
      </div>
    </aside>
    """
  end

  attr :unread?, :boolean, required: true
  attr :mention_count, :integer, default: 0

  defp room_badges(assigns) do
    ~H"""
    <span class="flex items-center gap-1 shrink-0">
      <span
        :if={@mention_count > 0}
        class="rounded-full bg-rose-500/25 border border-rose-500/40 px-1.5 py-0.5 text-[10px] font-bold text-rose-200"
      >
        @{@mention_count}
      </span>
      <span
        :if={@unread?}
        class="size-2 rounded-full bg-indigo-400 shrink-0"
        title="Unread"
      />
    </span>
    """
  end

  attr :active_room, :map, default: nil
  attr :active_entry, :map, default: nil

  defp room_header(assigns) do
    ~H"""
    <header class="h-14 shrink-0 border-b border-zinc-800 px-3 sm:px-6 flex items-center justify-between gap-2 sm:gap-3 bg-zinc-900/30">
      <div class="flex items-center gap-2 sm:gap-3 min-w-0">
        <button
          type="button"
          id="mobile-nav-btn"
          phx-click="toggle_drawer"
          phx-value-drawer="nav"
          title="Open channels and DMs"
          class="md:hidden rounded-lg p-1.5 text-zinc-400 hover:bg-zinc-800 hover:text-white cursor-pointer shrink-0"
        >
          <.icon name="hero-bars-3-mini" class="size-5" />
        </button>
        <h1 class="font-bold text-white truncate">
          {(@active_entry && @active_entry.label) || "Freechat"}
        </h1>
        <span
          :if={@active_room && @active_room.kind == :private}
          class="rounded-full bg-amber-500/15 border border-amber-500/30 px-2 py-0.5 text-[11px] font-medium text-amber-300"
        >
          private
        </span>
        <span
          :if={@active_room && @active_room.topic}
          class="text-xs text-zinc-400 truncate hidden sm:inline"
        >
          — {@active_room.topic}
        </span>
      </div>

      <div :if={@active_room} class="flex items-center gap-1.5 shrink-0">
        <button
          type="button"
          id="open-search-btn"
          phx-click="open_modal"
          phx-value-modal="search"
          title="Search messages (Cmd/Ctrl+K)"
          class="inline-flex items-center gap-1.5 rounded-lg border border-zinc-700/80 bg-zinc-900 px-2.5 py-1.5 text-xs font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white cursor-pointer"
        >
          <.icon name="hero-magnifying-glass-mini" class="size-3.5" />
          <span class="hidden sm:inline">Search</span>
        </button>

        <button
          type="button"
          id="open-members-btn"
          phx-click="open_modal"
          phx-value-modal="members"
          class="inline-flex items-center gap-1.5 rounded-lg border border-zinc-700/80 bg-zinc-900 px-2.5 py-1.5 text-xs font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white cursor-pointer"
        >
          <.icon name="hero-users-mini" class="size-3.5" />
          <span class="hidden sm:inline">Members</span>
        </button>

        <button
          type="button"
          id="edit-topic-btn"
          phx-click="open_modal"
          phx-value-modal="edit_topic"
          class="inline-flex items-center gap-1.5 rounded-lg border border-zinc-700/80 bg-zinc-900 px-2.5 py-1.5 text-xs font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white cursor-pointer"
        >
          <.icon name="hero-pencil-square-mini" class="size-3.5" />
          <span class="hidden sm:inline">Topic</span>
        </button>

        <button
          :if={@active_room.kind in [:public, :private]}
          type="button"
          id="invite-member-btn"
          phx-click="open_modal"
          phx-value-modal="invite"
          class="inline-flex items-center gap-1.5 rounded-lg border border-zinc-700/80 bg-zinc-900 px-2.5 py-1.5 text-xs font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white cursor-pointer"
        >
          <.icon name="hero-user-plus-mini" class="size-3.5" />
          <span class="hidden sm:inline">Invite</span>
        </button>

        <button
          :if={@active_room.kind in [:public, :private] && @active_room.name != "general"}
          type="button"
          id="leave-room-btn"
          phx-click="leave_room"
          class="inline-flex items-center gap-1.5 rounded-lg border border-rose-500/30 bg-rose-950/30 px-2.5 py-1.5 text-xs font-medium text-rose-300 hover:bg-rose-900/50 cursor-pointer"
        >
          <span>Leave</span>
        </button>

        <button
          type="button"
          id="mobile-users-btn"
          phx-click="toggle_drawer"
          phx-value-drawer="users"
          title="Open online users"
          class="lg:hidden inline-flex items-center gap-1 rounded-lg border border-zinc-700/80 bg-zinc-900 px-2 py-1.5 text-xs font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white cursor-pointer"
        >
          <.icon name="hero-user-group-mini" class="size-3.5" />
        </button>
      </div>
    </header>
    """
  end

  attr :online_users, :list, required: true
  attr :current_user, :map, required: true
  attr :mobile_open, :boolean, default: false

  defp presence_sidebar(assigns) do
    ~H"""
    <aside class={[
      "border-l border-zinc-800 flex-col min-h-0",
      if(@mobile_open,
        do:
          "fixed inset-y-0 right-0 z-40 flex w-64 max-w-[85vw] bg-zinc-900 shadow-2xl lg:static lg:z-auto lg:w-56 lg:max-w-none lg:bg-zinc-900/50 lg:shadow-none",
        else: "hidden lg:flex w-56 shrink-0 bg-zinc-900/50"
      )
    ]}>
      <div class="h-14 px-4 border-b border-zinc-800 flex items-center justify-between gap-2">
        <span class="text-xs font-semibold uppercase tracking-wider text-zinc-400">
          Online
        </span>
        <div class="flex items-center gap-1.5">
          <span class="rounded-full bg-emerald-500/15 px-2 py-0.5 text-xs font-semibold text-emerald-300">
            {length(@online_users)}
          </span>
          <button
            type="button"
            id="close-users-drawer-btn"
            phx-click="close_overlays"
            title="Close online users drawer"
            class="lg:hidden rounded p-1 text-zinc-400 hover:bg-zinc-800 hover:text-white cursor-pointer"
          >
            <.icon name="hero-x-mark-mini" class="size-4" />
          </button>
        </div>
      </div>

      <ul class="flex-1 overflow-y-auto p-3 space-y-1.5 chat-scroll">
        <li
          :for={entry <- @online_users}
          id={"presence-user-#{entry.user_id}"}
          class="flex items-center justify-between gap-2 rounded-lg px-2 py-1.5 hover:bg-zinc-800/60"
        >
          <div class="min-w-0 flex items-center gap-2">
            <span class="size-2 rounded-full bg-emerald-400 shrink-0"></span>
            <span class="text-sm text-zinc-200 truncate">@{entry.username}</span>
          </div>

          <div class="flex items-center gap-1 shrink-0">
            <span
              :for={transport <- entry.transports}
              class={[
                "rounded px-1.5 py-0.5 font-mono text-[10px] font-semibold uppercase",
                transport == :ssh && "bg-emerald-500/15 text-emerald-300",
                transport == :web && "bg-indigo-500/15 text-indigo-300"
              ]}
            >
              {transport}
            </span>

            <button
              :if={entry.user_id != @current_user.id}
              type="button"
              phx-click="start_dm_user"
              phx-value-username={entry.username}
              title={"DM @#{entry.username}"}
              class="rounded p-1 text-zinc-400 hover:bg-zinc-700 hover:text-white cursor-pointer"
            >
              <.icon name="hero-chat-bubble-left-right-mini" class="size-3.5" />
            </button>
          </div>
        </li>
      </ul>
    </aside>
    """
  end

  attr :origin, :atom, required: true

  defp origin_badge(assigns) do
    ~H"""
    <span class={[
      "rounded px-1.5 py-0.5 font-mono text-[10px] font-semibold uppercase",
      @origin == :ssh && "bg-emerald-500/15 text-emerald-300 border border-emerald-500/20",
      @origin == :web && "bg-indigo-500/15 text-indigo-300 border border-indigo-500/20"
    ]}>
      {@origin}
    </span>
    """
  end

  attr :modal, :atom, required: true
  attr :modal_error, :string, default: nil
  attr :channel_form, :any, required: true
  attr :dm_form, :any, required: true
  attr :invite_form, :any, required: true
  attr :topic_form, :any, required: true
  attr :search_form, :any, required: true
  attr :search_results, :list, required: true
  attr :room_members, :list, required: true
  attr :discoverable_rooms, :list, required: true
  attr :active_room, :map, default: nil

  defp chat_modal(assigns) do
    ~H"""
    <div
      id="chat-modal"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/70 backdrop-blur-sm p-4"
    >
      <div class="w-full max-w-lg rounded-2xl border border-zinc-800 bg-zinc-900 p-6 shadow-2xl space-y-5 max-h-[85vh] overflow-y-auto">
        <div class="flex items-center justify-between">
          <h2 class="text-lg font-bold text-white">{modal_title(@modal, @active_room)}</h2>
          <button
            type="button"
            phx-click="close_modal"
            class="rounded-lg p-1 text-zinc-400 hover:bg-zinc-800 hover:text-white cursor-pointer"
          >
            <.icon name="hero-x-mark-mini" class="size-5" />
          </button>
        </div>

        <div
          :if={@modal_error}
          class="rounded-lg border border-rose-500/40 bg-rose-950/60 px-3 py-2 text-xs text-rose-200"
        >
          {@modal_error}
        </div>

        <.form
          :if={@modal == :new_channel}
          for={@channel_form}
          id="new-channel-form"
          phx-submit="create_channel"
          class="space-y-4"
        >
          <.input
            field={@channel_form[:name]}
            type="text"
            label="Channel Name"
            placeholder="engineering"
            required
          />
          <.input
            field={@channel_form[:topic]}
            type="text"
            label="Topic (optional)"
            placeholder="Architecture and deployments"
          />
          <.input
            field={@channel_form[:kind]}
            type="select"
            label="Visibility"
            options={[
              {"Public (discoverable by everyone)", "public"},
              {"Private (invite only)", "private"}
            ]}
          />
          <div class="flex justify-end gap-2">
            <.button type="button" variant="secondary" phx-click="close_modal">Cancel</.button>
            <.button type="submit">Create Channel</.button>
          </div>
        </.form>

        <div :if={@modal == :browse_channels} class="space-y-3">
          <p :if={@discoverable_rooms == []} class="text-sm text-zinc-400">
            You have already joined every public channel.
          </p>
          <div
            :for={room <- @discoverable_rooms}
            class="flex items-center justify-between gap-3 rounded-xl border border-zinc-800 bg-zinc-950/60 p-3"
          >
            <div class="min-w-0">
              <p class="font-semibold text-sm text-white truncate">#{room.name}</p>
              <p :if={room.topic} class="text-xs text-zinc-400 truncate">{room.topic}</p>
            </div>
            <.button
              type="button"
              phx-click="join_channel"
              phx-value-room-id={room.id}
            >
              Join
            </.button>
          </div>
        </div>

        <.form
          :if={@modal == :new_dm}
          for={@dm_form}
          id="new-dm-form"
          phx-submit="start_dm"
          class="space-y-4"
        >
          <.input field={@dm_form[:username]} type="text" label="Username" placeholder="bob" required />
          <div class="flex justify-end gap-2">
            <.button type="button" variant="secondary" phx-click="close_modal">Cancel</.button>
            <.button type="submit">Open DM</.button>
          </div>
        </.form>

        <.form
          :if={@modal == :invite}
          for={@invite_form}
          id="invite-member-form"
          phx-submit="invite_member"
          class="space-y-4"
        >
          <.input
            field={@invite_form[:username]}
            type="text"
            label="Username to Invite"
            placeholder="bob"
            required
          />
          <div class="flex justify-end gap-2">
            <.button type="button" variant="secondary" phx-click="close_modal">Cancel</.button>
            <.button type="submit">Send Invite</.button>
          </div>
        </.form>

        <.form
          :if={@modal == :edit_topic}
          for={@topic_form}
          id="edit-topic-form"
          phx-submit="update_topic"
          class="space-y-4"
        >
          <.input
            field={@topic_form[:topic]}
            type="text"
            label="Room Topic"
            placeholder="What is this room about?"
          />
          <div class="flex justify-end gap-2">
            <.button type="button" variant="secondary" phx-click="close_modal">Cancel</.button>
            <.button type="submit">Save Topic</.button>
          </div>
        </.form>

        <div :if={@modal == :search} class="space-y-4">
          <.form
            for={@search_form}
            id="search-messages-form"
            phx-submit="search_messages"
            class="flex items-end gap-2"
          >
            <div class="flex-1">
              <.input
                field={@search_form[:query]}
                type="text"
                label="Search Query"
                placeholder="Search across your rooms..."
                required
              />
            </div>
            <.button type="submit">Search</.button>
          </.form>

          <div id="search-results" class="space-y-2">
            <p :if={@search_results == []} class="text-xs text-zinc-500">
              No matching messages yet.
            </p>
            <button
              :for={hit <- @search_results}
              type="button"
              phx-click="jump_to_room"
              phx-value-room-id={hit.room.id}
              class="w-full text-left rounded-xl border border-zinc-800 bg-zinc-950/70 p-3 hover:border-indigo-500/50 cursor-pointer space-y-1"
            >
              <div class="flex items-center justify-between text-xs">
                <span class="font-semibold text-indigo-300">{hit.room_label}</span>
                <span class="text-zinc-500">
                  @{hit.message.user && hit.message.user.username} · {Calendar.strftime(
                    hit.message.inserted_at,
                    "%Y-%m-%d %H:%M"
                  )}
                </span>
              </div>
              <p class="text-sm text-zinc-200">{hit.snippet}</p>
            </button>
          </div>
        </div>

        <div :if={@modal == :members} class="space-y-2">
          <div
            :for={entry <- @room_members}
            class="flex items-center justify-between rounded-xl border border-zinc-800 bg-zinc-950/60 px-3 py-2"
          >
            <div class="min-w-0">
              <p class="text-sm font-semibold text-white truncate">@{entry.user.username}</p>
              <p :if={entry.user.display_name} class="text-xs text-zinc-400 truncate">
                {entry.user.display_name}
              </p>
            </div>
            <span class={[
              "rounded-full px-2 py-0.5 text-[11px] font-semibold uppercase",
              entry.role == :owner && "bg-indigo-500/20 text-indigo-300",
              entry.role != :owner && "bg-zinc-800 text-zinc-400"
            ]}>
              {entry.role}
            </span>
          </div>
        </div>
      </div>
    </div>
    """
  end

  @impl true
  def handle_event("send_message", %{"message" => %{"body" => body}}, socket) do
    scope = socket.assigns.current_scope
    room_id = socket.assigns.active_room_id

    if is_binary(room_id) and String.trim(body) != "" do
      case Chat.send_message(scope, room_id, body, :web) do
        {:ok, message} ->
          {:noreply,
           socket
           |> stream_insert(:messages, message)
           |> assign(:rooms, Chat.list_sidebar_rooms(scope))
           |> assign(:message_form, to_form(%{"body" => ""}, as: "message"))}

        {:error, :rate_limited} ->
          {:noreply,
           put_flash(socket, :error, "You are sending messages too fast. Slow down a moment.")}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, "Could not send message.")}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("typing", %{"message" => %{"body" => body}}, socket) do
    room_id = socket.assigns.active_room_id
    now_ms = System.monotonic_time(:millisecond)
    last_sent = socket.assigns.last_typing_sent_at

    should_send? =
      connected?(socket) and is_binary(room_id) and String.trim(body) != "" and
        (is_nil(last_sent) or now_ms - last_sent >= @typing_throttle_ms)

    socket =
      if should_send? do
        :ok = Chat.broadcast_typing(socket.assigns.current_scope, room_id)
        assign(socket, :last_typing_sent_at, now_ms)
      else
        socket
      end

    {:noreply, assign(socket, :message_form, to_form(%{"body" => body}, as: "message"))}
  end

  def handle_event("load_older_messages", _params, socket) do
    scope = socket.assigns.current_scope
    room_id = socket.assigns.active_room_id
    before_id = socket.assigns.oldest_message_id

    if is_binary(room_id) and is_binary(before_id) do
      {:ok, %{messages: older, has_more?: has_more?}} =
        Chat.list_messages_page(scope, room_id, limit: @page_limit, before_id: before_id)

      next_oldest = (List.first(older) && List.first(older).id) || before_id

      socket =
        older
        |> Enum.reverse()
        |> Enum.reduce(socket, fn msg, acc -> stream_insert(acc, :messages, msg, at: 0) end)
        |> assign(:has_more_messages, has_more?)
        |> assign(:oldest_message_id, next_oldest)

      {:noreply, socket}
    else
      {:noreply, assign(socket, :has_more_messages, false)}
    end
  end

  def handle_event("start_edit_message", %{"id" => message_id}, socket) do
    scope = socket.assigns.current_scope

    case Enum.find(
           elem(Chat.list_messages(scope, socket.assigns.active_room_id, limit: 200), 1),
           &(&1.id == message_id)
         ) do
      %{user_id: uid} = msg when uid == scope.user.id ->
        {:noreply,
         socket
         |> assign(:editing_message, msg)
         |> assign(:edit_form, to_form(%{"body" => msg.body}, as: "edit"))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel_edit_message", _params, socket) do
    {:noreply,
     assign(socket, editing_message: nil, edit_form: to_form(%{"body" => ""}, as: "edit"))}
  end

  def handle_event("save_edit_message", %{"edit" => %{"body" => body}}, socket) do
    scope = socket.assigns.current_scope

    case socket.assigns.editing_message do
      %{id: message_id} ->
        case Chat.edit_message(scope, message_id, body) do
          {:ok, updated} ->
            {:noreply,
             socket
             |> stream_insert(:messages, updated)
             |> assign(:editing_message, nil)
             |> assign(:edit_form, to_form(%{"body" => ""}, as: "edit"))}

          {:error, _reason} ->
            {:noreply, put_flash(socket, :error, "Could not update message.")}
        end

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("delete_message", %{"id" => message_id}, socket) do
    scope = socket.assigns.current_scope

    case Chat.delete_message(scope, message_id) do
      {:ok, %{id: id}} ->
        {:noreply,
         socket
         |> stream_delete_by_dom_id(:messages, "messages-#{id}")
         |> assign(:rooms, Chat.list_sidebar_rooms(scope))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not delete message.")}
    end
  end

  def handle_event("open_modal", %{"modal" => modal}, socket) do
    scope = socket.assigns.current_scope
    modal_atom = parse_modal_name(modal)
    topic_val = (socket.assigns.active_room && socket.assigns.active_room.topic) || ""

    members =
      if modal_atom == :members and is_binary(socket.assigns.active_room_id) do
        case Chat.list_room_members(scope, socket.assigns.active_room_id) do
          {:ok, list} -> list
          _ -> []
        end
      else
        []
      end

    {:noreply,
     socket
     |> assign(:modal, modal_atom)
     |> assign(:modal_error, nil)
     |> assign(:mobile_drawer, nil)
     |> assign(:room_members, members)
     |> assign(:discoverable_rooms, Chat.list_discoverable_public_rooms(scope))
     |> assign(:topic_form, to_form(%{"topic" => topic_val}, as: "topic"))}
  end

  def handle_event("close_modal", _params, socket) do
    {:noreply, assign(socket, modal: nil, modal_error: nil)}
  end

  def handle_event("toggle_drawer", %{"drawer" => drawer}, socket) do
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
    {:noreply,
     assign(socket,
       modal: nil,
       modal_error: nil,
       mobile_drawer: nil,
       editing_message: nil
     )}
  end

  def handle_event("search_messages", %{"search" => %{"query" => query}}, socket) do
    scope = socket.assigns.current_scope
    results = Chat.search_messages(scope, query, limit: 20)

    {:noreply,
     socket
     |> assign(:search_form, to_form(%{"query" => query}, as: "search"))
     |> assign(:search_results, results)}
  end

  def handle_event("jump_to_room", %{"room-id" => room_id}, socket) do
    {:noreply,
     socket
     |> assign(:modal, nil)
     |> assign(:modal_error, nil)
     |> push_patch(to: ~p"/rooms/#{room_id}")}
  end

  def handle_event("leave_room", _params, socket) do
    scope = socket.assigns.current_scope
    room_id = socket.assigns.active_room_id

    case Chat.leave_room(scope, room_id) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "Left channel.")
         |> push_patch(to: ~p"/")}

      {:error, :cannot_leave_general} ->
        {:noreply, put_flash(socket, :error, "Cannot leave #general.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not leave channel.")}
    end
  end

  def handle_event("create_channel", %{"channel" => params}, socket) do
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

  def handle_event("join_channel", %{"room-id" => room_id}, socket) do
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

  def handle_event("start_dm", %{"dm" => %{"username" => username}}, socket) do
    open_dm_and_patch(socket, username)
  end

  def handle_event("start_dm_user", %{"username" => username}, socket) do
    open_dm_and_patch(socket, username)
  end

  def handle_event("invite_member", %{"invite" => %{"username" => username}}, socket) do
    scope = socket.assigns.current_scope
    room_id = socket.assigns.active_room_id

    case Chat.invite_to_room(scope, room_id, username) do
      {:ok, _room, target} ->
        {:noreply,
         socket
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

  def handle_event("update_topic", %{"topic" => %{"topic" => topic}}, socket) do
    scope = socket.assigns.current_scope
    room_id = socket.assigns.active_room_id

    case Chat.update_room_topic(scope, room_id, topic) do
      {:ok, room} ->
        {:noreply,
         socket
         |> assign(:modal, nil)
         |> assign(:modal_error, nil)
         |> assign(:active_room, room)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :modal_error, format_changeset_errors(changeset))}

      {:error, reason} ->
        {:noreply, assign(socket, :modal_error, "Update failed: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_info({:new_message, message}, socket) do
    scope = socket.assigns.current_scope

    if message.room_id == socket.assigns.active_room_id do
      _ = Chat.mark_room_read(scope, message.room_id)
      typing_users = Map.delete(socket.assigns.typing_users, message.user_id)

      {:noreply,
       socket
       |> stream_insert(:messages, message)
       |> assign(:typing_users, typing_users)
       |> assign(:rooms, Chat.list_sidebar_rooms(scope))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:message_updated, message}, socket) do
    if message.room_id == socket.assigns.active_room_id do
      {:noreply, stream_insert(socket, :messages, message)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:message_deleted, %{id: id, room_id: room_id}}, socket) do
    if room_id == socket.assigns.active_room_id do
      {:noreply,
       socket
       |> stream_delete_by_dom_id(:messages, "messages-#{id}")
       |> assign(:rooms, Chat.list_sidebar_rooms(socket.assigns.current_scope))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:user_typing, %{room_id: room_id, user_id: uid, username: uname}}, socket) do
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

  def handle_info({:clear_typing, uid}, socket) do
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

  def handle_info({:room_activity, _room_id, _inserted_at}, socket) do
    {:noreply, assign(socket, :rooms, Chat.list_sidebar_rooms(socket.assigns.current_scope))}
  end

  def handle_info({:room_added, _room}, socket) do
    scope = socket.assigns.current_scope

    {:noreply,
     socket
     |> assign(:rooms, Chat.list_sidebar_rooms(scope))
     |> assign(:discoverable_rooms, Chat.list_discoverable_public_rooms(scope))}
  end

  def handle_info({:room_removed, room_id}, socket) do
    scope = socket.assigns.current_scope
    rooms = Chat.list_sidebar_rooms(scope)

    if socket.assigns.active_room_id == room_id do
      {:noreply, socket |> assign(:rooms, rooms) |> push_patch(to: ~p"/")}
    else
      {:noreply, assign(socket, :rooms, rooms)}
    end
  end

  def handle_info({:room_updated, room}, socket) do
    scope = socket.assigns.current_scope

    active_room =
      if socket.assigns.active_room_id == room.id, do: room, else: socket.assigns.active_room

    {:noreply,
     socket
     |> assign(:active_room, active_room)
     |> assign(:rooms, Chat.list_sidebar_rooms(scope))}
  end

  def handle_info({:public_room_created, _room}, socket) do
    {:noreply,
     assign(
       socket,
       :discoverable_rooms,
       Chat.list_discoverable_public_rooms(socket.assigns.current_scope)
     )}
  end

  def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, socket) do
    {:noreply, assign(socket, :online_users, Presence.list_online_users())}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp resolve_target_room(_scope, nil, []), do: :empty
  defp resolve_target_room(_scope, nil, [first | _]), do: {:ok, first.id}

  defp resolve_target_room(scope, room_id, _rooms) do
    case Chat.get_member_room(scope, room_id) do
      {:ok, room} -> {:ok, room.id}
      {:error, _reason} -> {:error, :redirect_home}
    end
  end

  defp activate_room(socket, scope, room_id) do
    old_id = socket.assigns.active_room_id

    if connected?(socket) do
      :ok = Chat.switch_room_subscription(old_id, room_id)
    end

    {:ok, %{messages: messages, has_more?: has_more?}} =
      Chat.list_messages_page(scope, room_id, limit: @page_limit)

    :ok = Chat.mark_room_read(scope, room_id)
    rooms = Chat.list_sidebar_rooms(scope)
    active_entry = Enum.find(rooms, &(&1.id == room_id))

    socket
    |> assign(:active_room_id, room_id)
    |> assign(:active_entry, active_entry)
    |> assign(:active_room, active_entry && active_entry.room)
    |> assign(:rooms, rooms)
    |> assign(:has_more_messages, has_more?)
    |> assign(:oldest_message_id, List.first(messages) && List.first(messages).id)
    |> assign(:editing_message, nil)
    |> assign(:mobile_drawer, nil)
    |> assign(:typing_users, %{})
    |> assign(:page_title, (active_entry && active_entry.label) || "Chat")
    |> stream(:messages, messages, reset: true)
  end

  defp open_dm_and_patch(socket, username) do
    scope = socket.assigns.current_scope

    case Chat.get_or_create_dm(scope, username) do
      {:ok, room} ->
        {:noreply,
         socket
         |> assign(:modal, nil)
         |> assign(:modal_error, nil)
         |> assign(:mobile_drawer, nil)
         |> assign(:dm_form, to_form(%{"username" => ""}, as: "dm"))
         |> push_patch(to: ~p"/rooms/#{room.id}")}

      {:error, :cannot_dm_self} ->
        {:noreply, assign(socket, :modal_error, "You cannot open a DM with yourself.")}

      {:error, :user_not_found} ->
        {:noreply, assign(socket, :modal_error, "User not found.")}
    end
  end

  defp parse_modal_name("new_channel"), do: :new_channel
  defp parse_modal_name("browse_channels"), do: :browse_channels
  defp parse_modal_name("new_dm"), do: :new_dm
  defp parse_modal_name("invite"), do: :invite
  defp parse_modal_name("edit_topic"), do: :edit_topic
  defp parse_modal_name("search"), do: :search
  defp parse_modal_name("members"), do: :members
  defp parse_modal_name(_), do: nil

  defp can_delete_message?(message, current_user, active_entry) do
    message.user_id == current_user.id or (active_entry != nil and active_entry.role == :owner)
  end

  defp format_typing_users(typing_users) do
    names =
      typing_users
      |> Map.values()
      |> Enum.map(&"@#{&1.username}")
      |> Enum.sort()

    case names do
      [one] -> "#{one} is typing..."
      [a, b] -> "#{a} and #{b} are typing..."
      many -> "#{Enum.join(Enum.take(many, 2), ", ")} and others are typing..."
    end
  end

  defp modal_title(:new_channel, _), do: "Create a Channel"
  defp modal_title(:browse_channels, _), do: "Browse Public Channels"
  defp modal_title(:new_dm, _), do: "Start a Direct Message"
  defp modal_title(:invite, %{name: name}), do: "Invite to ##{name}"
  defp modal_title(:invite, _), do: "Invite Member"
  defp modal_title(:edit_topic, _), do: "Edit Room Topic"
  defp modal_title(:search, _), do: "Search Messages"
  defp modal_title(:members, %{name: name}), do: "##{name} Members"
  defp modal_title(:members, _), do: "Room Members"

  defp sender_name(%{display_name: name}) when is_binary(name) and name != "", do: name
  defp sender_name(%{username: username}), do: username
  defp sender_name(_), do: "Unknown"

  defp sender_username(%{username: username}), do: username
  defp sender_username(_), do: "unknown"

  defp avatar_initial(user) do
    user
    |> sender_username()
    |> String.first()
    |> Kernel.||("?")
    |> String.upcase()
  end

  defp format_message_body(message, current_user) do
    FreechatWeb.MessageFormatter.format(message.body, current_username: current_user.username)
  end

  defp format_changeset_errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
    |> Enum.map_join("; ", fn {field, errs} -> "#{field}: #{Enum.join(errs, ", ")}" end)
  end
end
