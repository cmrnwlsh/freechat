defmodule FreechatWeb.ChatComponents do
  @moduledoc """
  Workspace chrome components for `FreechatWeb.ChatLive`, including the
  channel/DM sidebar, room header with browser notifications toggle,
  online presence sidebar, typing indicator, and workspace modals.
  """

  use FreechatWeb, :html

  alias Freechat.DB

  attr :rooms, :list, required: true
  attr :active_room_id, :string, default: nil
  attr :current_user, :map, required: true
  attr :mobile_open, :boolean, default: false

  def sidebar_nav(assigns) do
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
          "fixed inset-y-0 left-0 z-40 flex w-72 max-w-[85vw] bg-zinc-900 shadow-2xl " <>
            "md:static md:z-auto md:w-64 md:max-w-none md:bg-zinc-900/70 md:shadow-none",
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
            {DB.mode()}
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
            <.sidebar_room_item
              :for={entry <- @channels}
              entry={entry}
              active_room_id={@active_room_id}
            />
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
            <.sidebar_room_item
              :for={entry <- @dms}
              entry={entry}
              active_room_id={@active_room_id}
            />
          </ul>
        </div>
      </div>

      <.sidebar_user_footer current_user={@current_user} />
    </aside>
    """
  end

  attr :entry, :map, required: true
  attr :active_room_id, :string, default: nil

  defp sidebar_room_item(assigns) do
    ~H"""
    <li id={"sidebar-room-#{@entry.id}"}>
      <.link
        patch={~p"/rooms/#{@entry.id}"}
        class={room_link_classes(@entry, @active_room_id)}
      >
        <span :if={@entry.kind in [:public, :private]} class="flex items-center gap-1.5 min-w-0">
          <.icon
            :if={@entry.kind == :private}
            name="hero-lock-closed-mini"
            class="size-3.5 shrink-0 text-amber-400"
          />
          <.icon
            :if={@entry.kind == :public}
            name="hero-hashtag-mini"
            class="size-3.5 shrink-0 text-zinc-500"
          />
          <span class="truncate">{@entry.name}</span>
        </span>

        <span :if={@entry.kind == :dm} class="min-w-0">
          <span class="block truncate">{@entry.label}</span>
          <span
            :if={dm_peer_display_name(@entry)}
            class="block text-[11px] font-normal text-zinc-500 truncate"
          >
            {dm_peer_display_name(@entry)}
          </span>
        </span>

        <.room_badges
          unread_count={Map.get(@entry, :unread_count, 0)}
          unread?={@entry.unread?}
          mention_count={@entry.mention_count}
        />
      </.link>
    </li>
    """
  end

  attr :current_user, :map, required: true

  defp sidebar_user_footer(assigns) do
    ~H"""
    <div
      id="sidebar-user-footer"
      class="border-t border-zinc-800 p-3 flex items-center justify-between gap-2 bg-zinc-900/90"
    >
      <div class="min-w-0">
        <p
          :if={non_empty?(@current_user.display_name)}
          class="text-sm font-semibold text-white truncate"
        >
          {@current_user.display_name}
        </p>
        <p class={username_classes(@current_user.display_name)}>
          @{@current_user.username}
        </p>
        <p
          :if={non_empty?(@current_user.status)}
          class="text-[11px] text-zinc-400 truncate"
          title={@current_user.status}
        >
          {@current_user.status}
        </p>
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
    """
  end

  attr :unread?, :boolean, required: true
  attr :unread_count, :integer, default: 0
  attr :mention_count, :integer, default: 0

  defp room_badges(assigns) do
    ~H"""
    <span class="flex items-center gap-1 shrink-0">
      <span
        :if={@mention_count > 0}
        class={[
          "rounded-full bg-rose-500/25 border border-rose-500/40",
          "px-1.5 py-0.5 text-[10px] font-bold text-rose-200"
        ]}
      >
        @{@mention_count}
      </span>
      <span
        :if={@unread_count > 0}
        data-role="unread-badge"
        class={[
          "rounded-full bg-indigo-500/25 border border-indigo-400/40",
          "px-1.5 py-0.5 text-[10px] font-bold text-indigo-200 tabular-nums"
        ]}
        title={"#{@unread_count} unread"}
      >
        {@unread_count}
      </span>
      <span
        :if={@unread? and @unread_count == 0}
        class="size-2 rounded-full bg-indigo-400 shrink-0"
        title="Unread"
      />
    </span>
    """
  end

  attr :active_room, :map, default: nil
  attr :active_entry, :map, default: nil

  def room_header(assigns) do
    ~H"""
    <header class={[
      "h-14 shrink-0 border-b border-zinc-800 px-3 sm:px-6",
      "flex items-center justify-between gap-2 sm:gap-3 bg-zinc-900/30"
    ]}>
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
          class={[
            "rounded-full bg-amber-500/15 border border-amber-500/30",
            "px-2 py-0.5 text-[11px] font-medium text-amber-300"
          ]}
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

      <div class="flex items-center gap-1.5 shrink-0">
        <button
          type="button"
          id="browser-notifications-btn"
          phx-hook="BrowserNotifications"
          phx-update="ignore"
          aria-pressed="false"
          aria-label="Enable browser notifications"
          title="Enable browser notifications"
          data-notify-state="off"
          class={[
            "inline-flex items-center gap-1.5 rounded-lg border border-zinc-700/80 bg-zinc-900",
            "px-2.5 py-1.5 text-xs font-medium text-zinc-400 hover:bg-zinc-800 hover:text-white cursor-pointer"
          ]}
        >
          <.icon name="hero-bell-mini" class="size-3.5" />
          <span data-notify-label class="hidden md:inline">Alerts</span>
        </button>

        <div :if={@active_room} class="flex items-center gap-1.5">
          <button
            type="button"
            id="open-search-btn"
            phx-click="open_modal"
            phx-value-modal="search"
            title="Search messages (Cmd/Ctrl+K)"
            class={[
              "inline-flex items-center gap-1.5 rounded-lg border border-zinc-700/80 bg-zinc-900",
              "px-2.5 py-1.5 text-xs font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white cursor-pointer"
            ]}
          >
            <.icon name="hero-magnifying-glass-mini" class="size-3.5" />
            <span class="hidden sm:inline">Search</span>
          </button>

          <button
            type="button"
            id="open-members-btn"
            phx-click="open_modal"
            phx-value-modal="members"
            class={[
              "inline-flex items-center gap-1.5 rounded-lg border border-zinc-700/80 bg-zinc-900",
              "px-2.5 py-1.5 text-xs font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white cursor-pointer"
            ]}
          >
            <.icon name="hero-users-mini" class="size-3.5" />
            <span class="hidden sm:inline">Members</span>
          </button>

          <button
            type="button"
            id="edit-topic-btn"
            phx-click="open_modal"
            phx-value-modal="edit_topic"
            class={[
              "inline-flex items-center gap-1.5 rounded-lg border border-zinc-700/80 bg-zinc-900",
              "px-2.5 py-1.5 text-xs font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white cursor-pointer"
            ]}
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
            class={[
              "inline-flex items-center gap-1.5 rounded-lg border border-zinc-700/80 bg-zinc-900",
              "px-2.5 py-1.5 text-xs font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white cursor-pointer"
            ]}
          >
            <.icon name="hero-user-plus-mini" class="size-3.5" />
            <span class="hidden sm:inline">Invite</span>
          </button>

          <button
            :if={@active_room.kind in [:public, :private] && @active_room.name != "general"}
            type="button"
            id="leave-room-btn"
            phx-click="leave_room"
            class={[
              "inline-flex items-center gap-1.5 rounded-lg border border-rose-500/30 bg-rose-950/30",
              "px-2.5 py-1.5 text-xs font-medium text-rose-300 hover:bg-rose-900/50 cursor-pointer"
            ]}
          >
            <span>Leave</span>
          </button>

          <button
            type="button"
            id="mobile-users-btn"
            phx-click="toggle_drawer"
            phx-value-drawer="users"
            title="Open online users"
            class={[
              "lg:hidden inline-flex items-center gap-1 rounded-lg border border-zinc-700/80 bg-zinc-900",
              "px-2 py-1.5 text-xs font-medium text-zinc-300 hover:bg-zinc-800 hover:text-white cursor-pointer"
            ]}
          >
            <.icon name="hero-user-group-mini" class="size-3.5" />
          </button>
        </div>
      </div>
    </header>
    """
  end

  attr :online_users, :list, required: true
  attr :current_user, :map, required: true
  attr :mobile_open, :boolean, default: false

  def presence_sidebar(assigns) do
    ~H"""
    <aside class={[
      "border-l border-zinc-800 flex-col min-h-0",
      if(@mobile_open,
        do:
          "fixed inset-y-0 right-0 z-40 flex w-64 max-w-[85vw] bg-zinc-900 shadow-2xl " <>
            "lg:static lg:z-auto lg:w-56 lg:max-w-none lg:bg-zinc-900/50 lg:shadow-none",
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
          class="flex items-start justify-between gap-2 rounded-lg px-2 py-1.5 hover:bg-zinc-800/60"
        >
          <div class="min-w-0 flex items-start gap-2">
            <span class="mt-1.5 size-2 rounded-full bg-emerald-400 shrink-0"></span>
            <div class="min-w-0">
              <p
                :if={non_empty?(entry.display_name)}
                class="text-sm font-medium text-zinc-100 truncate"
              >
                {entry.display_name}
              </p>
              <p class={presence_username_classes(entry.display_name)}>
                @{entry.username}
              </p>
              <p
                :if={non_empty?(entry.status)}
                class="text-[11px] text-zinc-400 truncate"
                title={entry.status}
              >
                {entry.status}
              </p>
            </div>
          </div>

          <div class="flex items-center gap-1 shrink-0 pt-0.5">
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

  def chat_modal(assigns) do
    ~H"""
    <div
      id="chat-modal"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/70 backdrop-blur-sm p-4"
    >
      <div class={[
        "w-full max-w-lg rounded-2xl border border-zinc-800 bg-zinc-900",
        "p-6 shadow-2xl space-y-5 max-h-[85vh] overflow-y-auto"
      ]}>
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

        <.new_channel_modal :if={@modal == :new_channel} channel_form={@channel_form} />
        <.browse_channels_modal
          :if={@modal == :browse_channels}
          discoverable_rooms={@discoverable_rooms}
        />
        <.new_dm_modal :if={@modal == :new_dm} dm_form={@dm_form} />
        <.invite_modal :if={@modal == :invite} invite_form={@invite_form} />
        <.edit_topic_modal :if={@modal == :edit_topic} topic_form={@topic_form} />
        <.search_modal
          :if={@modal == :search}
          search_form={@search_form}
          search_results={@search_results}
        />
        <.members_modal :if={@modal == :members} room_members={@room_members} />
      </div>
    </div>
    """
  end

  attr :channel_form, :any, required: true

  defp new_channel_modal(assigns) do
    ~H"""
    <.form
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
    """
  end

  attr :discoverable_rooms, :list, required: true

  defp browse_channels_modal(assigns) do
    ~H"""
    <div class="space-y-3">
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
    """
  end

  attr :dm_form, :any, required: true

  defp new_dm_modal(assigns) do
    ~H"""
    <.form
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
    """
  end

  attr :invite_form, :any, required: true

  defp invite_modal(assigns) do
    ~H"""
    <.form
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
    """
  end

  attr :topic_form, :any, required: true

  defp edit_topic_modal(assigns) do
    ~H"""
    <.form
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
    """
  end

  attr :search_form, :any, required: true
  attr :search_results, :list, required: true

  defp search_modal(assigns) do
    ~H"""
    <div class="space-y-4">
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
          class={[
            "w-full text-left rounded-xl border border-zinc-800 bg-zinc-950/70 p-3",
            "hover:border-indigo-500/50 cursor-pointer space-y-1"
          ]}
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
    """
  end

  attr :room_members, :list, required: true

  defp members_modal(assigns) do
    ~H"""
    <div class="space-y-2">
      <div
        :for={entry <- @room_members}
        class="flex items-center justify-between gap-3 rounded-xl border border-zinc-800 bg-zinc-950/60 px-3 py-2"
      >
        <div class="min-w-0">
          <p
            :if={non_empty?(entry.user.display_name)}
            class="text-sm font-semibold text-white truncate"
          >
            {entry.user.display_name}
          </p>
          <p class={username_classes(entry.user.display_name)}>
            @{entry.user.username}
          </p>
          <p
            :if={non_empty?(entry.user.status)}
            class="text-xs text-zinc-400 truncate mt-0.5"
            title={entry.user.status}
          >
            {entry.user.status}
          </p>
        </div>
        <span class={[
          "rounded-full px-2 py-0.5 text-[11px] font-semibold uppercase shrink-0",
          entry.role == :owner && "bg-indigo-500/20 text-indigo-300",
          entry.role != :owner && "bg-zinc-800 text-zinc-400"
        ]}>
          {entry.role}
        </span>
      </div>
    </div>
    """
  end

  defp room_link_classes(%{id: active_id}, active_id) do
    "flex items-center justify-between gap-2 rounded-lg px-2.5 py-1.5 text-sm " <>
      "transition-colors bg-indigo-600/25 text-white font-semibold"
  end

  defp room_link_classes(%{unread?: true}, _active_room_id) do
    "flex items-center justify-between gap-2 rounded-lg px-2.5 py-1.5 text-sm " <>
      "transition-colors text-white font-semibold hover:bg-zinc-800/70"
  end

  defp room_link_classes(_entry, _active_room_id) do
    "flex items-center justify-between gap-2 rounded-lg px-2.5 py-1.5 text-sm " <>
      "transition-colors text-zinc-400 hover:bg-zinc-800/70 hover:text-zinc-200"
  end

  defp username_classes(display_name) do
    if non_empty?(display_name) do
      "text-xs text-zinc-400 truncate"
    else
      "text-sm font-semibold text-white truncate"
    end
  end

  defp presence_username_classes(display_name) do
    if non_empty?(display_name) do
      "text-xs text-zinc-400 truncate"
    else
      "text-sm text-zinc-200 truncate"
    end
  end

  defp dm_peer_display_name(%{peer_user: %{display_name: name}})
       when is_binary(name) and name != "",
       do: name

  defp dm_peer_display_name(_entry), do: nil

  defp non_empty?(value) when is_binary(value), do: String.trim(value) != ""
  defp non_empty?(_value), do: false

  defp modal_title(:new_channel, _), do: "Create a Channel"
  defp modal_title(:browse_channels, _), do: "Browse Public Channels"
  defp modal_title(:new_dm, _), do: "Start a Direct Message"
  defp modal_title(:invite, %{name: name}), do: "Invite to ##{name}"
  defp modal_title(:invite, _), do: "Invite Member"
  defp modal_title(:edit_topic, _), do: "Edit Room Topic"
  defp modal_title(:search, _), do: "Search Messages"
  defp modal_title(:members, %{name: name}), do: "##{name} Members"
  defp modal_title(:members, _), do: "Room Members"
end
