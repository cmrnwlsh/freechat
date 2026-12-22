defmodule FreechatWeb.ChatLive.ModalComponent do
  @moduledoc """
  Stateful LiveComponent owning all workspace modal forms, validation, and
  error states for `FreechatWeb.ChatLive`.
  """

  use FreechatWeb, :live_component

  alias Ecto.Changeset
  alias Freechat.Chat
  alias Freechat.Chat.Room
  alias FreechatWeb.Params

  @impl true
  def update(assigns, socket) do
    prev_modal = socket.assigns[:modal]
    prev_room_id = room_id_of(socket.assigns[:active_room])
    next_room_id = room_id_of(assigns[:active_room])
    modal_changed? = prev_modal != assigns.modal
    room_changed? = prev_room_id != next_room_id

    socket =
      socket
      |> assign(assigns)
      |> ensure_default_forms()

    socket =
      if modal_changed? or room_changed? do
        reset_modal_state(socket, assigns.active_room)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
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

        <.new_channel_modal
          :if={@modal == :new_channel}
          channel_form={@channel_form}
          myself={@myself}
        />
        <.browse_channels_modal
          :if={@modal == :browse_channels}
          discoverable_rooms={@discoverable_rooms}
          myself={@myself}
        />
        <.new_dm_modal :if={@modal == :new_dm} dm_form={@dm_form} myself={@myself} />
        <.invite_modal :if={@modal == :invite} invite_form={@invite_form} myself={@myself} />
        <.edit_topic_modal :if={@modal == :edit_topic} topic_form={@topic_form} myself={@myself} />
        <.search_modal
          :if={@modal == :search}
          search_form={@search_form}
          search_results={@search_results}
          myself={@myself}
        />
        <.members_modal :if={@modal == :members} room_members={@room_members} />
      </div>
    </div>
    """
  end

  @impl true
  def handle_event("create_channel", %{"channel" => params}, socket) when is_map(params) do
    if Params.valid_utf8?(params) do
      do_create_channel(socket, params)
    else
      {:noreply, socket}
    end
  end

  def handle_event("join_channel", %{"room-id" => room_id}, socket) when is_binary(room_id) do
    if String.valid?(room_id) do
      do_join_channel(socket, room_id)
    else
      {:noreply, socket}
    end
  end

  def handle_event("start_dm", %{"dm" => %{"username" => username}}, socket)
      when is_binary(username) do
    if String.valid?(username) do
      do_start_dm(socket, username)
    else
      {:noreply, socket}
    end
  end

  def handle_event("invite_member", %{"invite" => %{"username" => username}}, socket)
      when is_binary(username) do
    if String.valid?(username) and public_or_private_room?(socket.assigns.active_room) do
      do_invite_member(socket, username)
    else
      {:noreply, socket}
    end
  end

  def handle_event("update_topic", %{"topic" => %{"topic" => topic}}, socket)
      when is_binary(topic) do
    if String.valid?(topic) and public_or_private_room?(socket.assigns.active_room) do
      do_update_topic(socket, topic)
    else
      {:noreply, socket}
    end
  end

  def handle_event("search_messages", %{"search" => %{"query" => query}}, socket)
      when is_binary(query) do
    if String.valid?(query) do
      scope = socket.assigns.current_scope
      results = Chat.search_messages(scope, query, limit: 20)
      send(self(), {:chat_modal, :search_profiles, Enum.map(results, & &1.message)})

      {:noreply,
       socket
       |> assign(:search_form, to_form(%{"query" => query}, as: "search"))
       |> assign(:search_results, results)}
    else
      {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp ensure_default_forms(socket) do
    socket
    |> assign_new(:modal_error, fn -> nil end)
    |> assign_new(:search_results, fn -> [] end)
    |> assign_new(:channel_form, fn -> blank_channel_form() end)
    |> assign_new(:dm_form, fn -> to_form(%{"username" => ""}, as: "dm") end)
    |> assign_new(:invite_form, fn -> to_form(%{"username" => ""}, as: "invite") end)
    |> assign_new(:topic_form, fn -> to_form(%{"topic" => ""}, as: "topic") end)
    |> assign_new(:search_form, fn -> to_form(%{"query" => ""}, as: "search") end)
  end

  defp reset_modal_state(socket, active_room) do
    topic_val = (active_room && active_room.topic) || ""

    socket
    |> assign(:modal_error, nil)
    |> assign(:search_results, [])
    |> assign(:channel_form, blank_channel_form())
    |> assign(:dm_form, to_form(%{"username" => ""}, as: "dm"))
    |> assign(:invite_form, to_form(%{"username" => ""}, as: "invite"))
    |> assign(:topic_form, to_form(%{"topic" => topic_val}, as: "topic"))
    |> assign(:search_form, to_form(%{"query" => ""}, as: "search"))
  end

  defp room_id_of(%Room{id: id}), do: id
  defp room_id_of(_room), do: nil

  defp blank_channel_form do
    to_form(%{"name" => "", "topic" => "", "kind" => "public"}, as: "channel")
  end

  defp public_or_private_room?(%Room{kind: kind}) when kind in [:public, :private], do: true
  defp public_or_private_room?(_room), do: false

  defp do_create_channel(socket, params) do
    scope = socket.assigns.current_scope

    case Chat.create_channel(scope, params) do
      {:ok, room} ->
        send(self(), {:chat_modal, :patch_room, room.id})

        {:noreply,
         socket
         |> assign(:modal_error, nil)
         |> assign(:channel_form, blank_channel_form())}

      {:error, changeset} ->
        {:noreply, assign(socket, :modal_error, format_changeset_errors(changeset))}
    end
  end

  defp do_join_channel(socket, room_id) do
    scope = socket.assigns.current_scope

    case Chat.join_public_room(scope, room_id) do
      {:ok, room} ->
        send(self(), {:chat_modal, :patch_room, room.id})
        {:noreply, assign(socket, :modal_error, nil)}

      {:error, :private_room} ->
        {:noreply, assign(socket, :modal_error, "This channel is private.")}

      {:error, :not_found} ->
        {:noreply, assign(socket, :modal_error, "Channel not found.")}

      {:error, _reason} ->
        {:noreply, assign(socket, :modal_error, "Unable to join channel.")}
    end
  end

  defp do_start_dm(socket, username) do
    scope = socket.assigns.current_scope

    case Chat.get_or_create_dm(scope, username) do
      {:ok, room} ->
        send(self(), {:chat_modal, :patch_room, room.id})

        {:noreply,
         socket
         |> assign(:modal_error, nil)
         |> assign(:dm_form, to_form(%{"username" => ""}, as: "dm"))}

      {:error, :cannot_dm_self} ->
        {:noreply, assign(socket, :modal_error, "You cannot open a DM with yourself.")}

      {:error, :user_not_found} ->
        {:noreply, assign(socket, :modal_error, "User not found.")}
    end
  end

  defp do_invite_member(socket, username) do
    scope = socket.assigns.current_scope
    room = socket.assigns.active_room

    case Chat.invite_to_room(scope, room.id, username) do
      {:ok, _room, target} ->
        send(self(), {:chat_modal, :member_invited, target})

        {:noreply,
         socket
         |> assign(:modal_error, nil)
         |> assign(:invite_form, to_form(%{"username" => ""}, as: "invite"))}

      {:error, :user_not_found} ->
        {:noreply, assign(socket, :modal_error, "User not found.")}

      {:error, :dm_not_invitable} ->
        {:noreply, assign(socket, :modal_error, "You cannot invite members to a direct message.")}

      {:error, reason} when reason in [:unauthorized, :not_found] ->
        send(self(), {:chat_modal, :recover_inaccessible_room, room.id})
        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, assign(socket, :modal_error, "Could not invite member.")}
    end
  end

  defp do_update_topic(socket, topic) do
    scope = socket.assigns.current_scope
    room = socket.assigns.active_room

    case Chat.update_room_topic(scope, room.id, topic) do
      {:ok, updated_room} ->
        send(self(), {:chat_modal, :topic_updated, updated_room})
        {:noreply, assign(socket, :modal_error, nil)}

      {:error, %Changeset{} = changeset} ->
        {:noreply, assign(socket, :modal_error, format_changeset_errors(changeset))}

      {:error, reason} when reason in [:unauthorized, :not_found] ->
        send(self(), {:chat_modal, :recover_inaccessible_room, room.id})
        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, assign(socket, :modal_error, "Could not update room topic.")}
    end
  end

  attr :channel_form, :any, required: true
  attr :myself, :any, required: true

  defp new_channel_modal(assigns) do
    ~H"""
    <.form
      for={@channel_form}
      id="new-channel-form"
      phx-submit="create_channel"
      phx-target={@myself}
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
  attr :myself, :any, required: true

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
          phx-target={@myself}
        >
          Join
        </.button>
      </div>
    </div>
    """
  end

  attr :dm_form, :any, required: true
  attr :myself, :any, required: true

  defp new_dm_modal(assigns) do
    ~H"""
    <.form
      for={@dm_form}
      id="new-dm-form"
      phx-submit="start_dm"
      phx-target={@myself}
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
  attr :myself, :any, required: true

  defp invite_modal(assigns) do
    ~H"""
    <.form
      for={@invite_form}
      id="invite-member-form"
      phx-submit="invite_member"
      phx-target={@myself}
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
  attr :myself, :any, required: true

  defp edit_topic_modal(assigns) do
    ~H"""
    <.form
      for={@topic_form}
      id="edit-topic-form"
      phx-submit="update_topic"
      phx-target={@myself}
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
  attr :myself, :any, required: true

  defp search_modal(assigns) do
    ~H"""
    <div class="space-y-4">
      <.form
        for={@search_form}
        id="search-messages-form"
        phx-submit="search_messages"
        phx-target={@myself}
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

  defp username_classes(display_name) do
    if non_empty?(display_name) do
      "text-xs text-zinc-400 truncate"
    else
      "text-sm font-semibold text-white truncate"
    end
  end

  defp non_empty?(value) when is_binary(value), do: String.trim(value) != ""
  defp non_empty?(_value), do: false

  defp modal_title(:new_channel, _), do: "Create a Channel"
  defp modal_title(:browse_channels, _), do: "Browse Public Channels"
  defp modal_title(:new_dm, _), do: "Start a Direct Message"
  defp modal_title(:invite, %{name: name}), do: "Invite to ##{name}"
  defp modal_title(:invite, _), do: "Invite Member"
  defp modal_title(:edit_topic, _), do: "Edit Room Topic"
  defp modal_title(:search, _), do: "Search Messages"
  defp modal_title(:members, %Room{kind: :dm}), do: "Direct Message Members"
  defp modal_title(:members, %{name: name}), do: "##{name} Members"
  defp modal_title(:members, _), do: "Room Members"

  defp format_changeset_errors(changeset) do
    changeset
    |> Changeset.traverse_errors(&translate_error/1)
    |> Enum.map_join("; ", fn {field, errs} -> "#{field}: #{Enum.join(errs, ", ")}" end)
  end
end
