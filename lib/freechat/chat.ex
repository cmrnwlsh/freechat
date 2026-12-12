defmodule Freechat.Chat do
  @moduledoc """
  Shared Chat domain context powering both `FreechatWeb.ChatLive` and
  `Freechat.TUI.ChatApp` across Web, SSH, and clustered BEAM nodes.
  """

  alias Freechat.Accounts.{Scope, User}
  alias Freechat.Chat.{Message, Queries, Room}
  alias Freechat.DB
  alias Freechat.RateLimiter

  @pubsub Freechat.PubSub

  @doc """
  Returns the PubSub topic for a room's messages and metadata updates.
  """
  @spec room_topic(binary()) :: String.t()
  def room_topic(room_id), do: "room:#{room_id}"

  @doc """
  Returns the PubSub topic for a user's sidebar room additions and unread activity.
  """
  @spec user_rooms_topic(binary()) :: String.t()
  def user_rooms_topic(user_id), do: "user:#{user_id}:rooms"

  @doc """
  Returns the PubSub topic for newly created public channels.
  """
  @spec public_rooms_topic() :: String.t()
  def public_rooms_topic, do: "rooms:public"

  @doc """
  Subscribes the current process to room, user sidebar, and public channel topics.
  """
  @spec subscribe_user(Scope.t(), binary() | nil) :: :ok
  def subscribe_user(%Scope{user: %User{id: user_id}}, active_room_id \\ nil) do
    Phoenix.PubSub.subscribe(@pubsub, user_rooms_topic(user_id))
    Phoenix.PubSub.subscribe(@pubsub, public_rooms_topic())

    if is_binary(active_room_id) do
      Phoenix.PubSub.subscribe(@pubsub, room_topic(active_room_id))
    end

    :ok
  end

  @doc """
  Switches a process's active room PubSub subscription from `old_room_id` to `new_room_id`.
  """
  @spec switch_room_subscription(binary() | nil, binary() | nil) :: :ok
  def switch_room_subscription(old_room_id, new_room_id) do
    if is_binary(old_room_id) and old_room_id != new_room_id do
      Phoenix.PubSub.unsubscribe(@pubsub, room_topic(old_room_id))
    end

    if is_binary(new_room_id) and new_room_id != old_room_id do
      Phoenix.PubSub.subscribe(@pubsub, room_topic(new_room_id))
    end

    :ok
  end

  @doc """
  Idempotently ensures `#general` and `#random` public rooms exist.
  """
  @spec ensure_default_rooms!() :: [Room.t()]
  def ensure_default_rooms! do
    DB.write(Queries, :ensure_default_rooms!, [])
  end

  @doc """
  Idempotently ensures the scoped user belongs to `#general` and `#random`.
  """
  @spec ensure_user_default_memberships(Scope.t()) :: :ok
  def ensure_user_default_memberships(%Scope{user: %User{id: user_id}}) do
    DB.write(Queries, :ensure_user_default_memberships, [user_id])
  end

  @doc """
  Lists all joined channels and 1:1 DMs annotated with peer user, latest activity,
  unread status, and unread `@mention` count for the scoped user.
  """
  @spec list_sidebar_rooms(Scope.t()) :: [map()]
  def list_sidebar_rooms(%Scope{user: %User{id: user_id}}) do
    DB.read(Queries, :list_sidebar_rooms, [user_id])
  end

  @doc """
  Lists public channels the scoped user has not joined yet.
  """
  @spec list_discoverable_public_rooms(Scope.t()) :: [Room.t()]
  def list_discoverable_public_rooms(%Scope{user: %User{id: user_id}}) do
    DB.read(Queries, :list_discoverable_public_rooms, [user_id])
  end

  @doc """
  Fetches a room if the scoped user is a member.
  """
  @spec get_member_room(Scope.t(), binary()) ::
          {:ok, Room.t()} | {:error, :not_found | :unauthorized}
  def get_member_room(%Scope{user: %User{id: user_id}}, room_id) do
    DB.read(Queries, :get_member_room, [user_id, room_id])
  end

  @doc """
  Creates a public or private channel and broadcasts creation events.
  """
  @spec create_channel(Scope.t(), map()) :: {:ok, Room.t()} | {:error, Ecto.Changeset.t()}
  def create_channel(%Scope{user: %User{id: user_id}}, attrs) when is_map(attrs) do
    case DB.write(Queries, :create_channel, [user_id, attrs]) do
      {:ok, %Room{} = room} ->
        broadcast(user_rooms_topic(user_id), {:room_added, room})

        if room.kind == :public do
          broadcast(public_rooms_topic(), {:public_room_created, room})
        end

        {:ok, room}

      error ->
        error
    end
  end

  @doc """
  Joins a public channel by room ID or channel name.
  """
  @spec join_public_room(Scope.t(), String.t()) ::
          {:ok, Room.t()} | {:error, :not_found | :private_room}
  def join_public_room(%Scope{user: %User{id: user_id}}, room_id_or_name)
      when is_binary(room_id_or_name) do
    case DB.write(Queries, :join_public_room, [user_id, room_id_or_name]) do
      {:ok, %Room{} = room} ->
        broadcast(user_rooms_topic(user_id), {:room_added, room})
        {:ok, room}

      error ->
        error
    end
  end

  @doc """
  Invites another user by username into a channel the requester belongs to.
  """
  @spec invite_to_room(Scope.t(), binary(), String.t()) ::
          {:ok, Room.t(), User.t()}
          | {:error, :not_found | :unauthorized | :dm_not_invitable | :user_not_found}
  def invite_to_room(%Scope{user: %User{id: user_id}}, room_id, target_username)
      when is_binary(target_username) do
    case DB.write(Queries, :invite_to_room, [user_id, room_id, target_username]) do
      {:ok, %Room{} = room, %User{} = target} ->
        broadcast(user_rooms_topic(target.id), {:room_added, room})
        {:ok, room, target}

      error ->
        error
    end
  end

  @doc """
  Lists members and roles of an authorized room.
  """
  @spec list_room_members(Scope.t(), binary()) ::
          {:ok, [map()]} | {:error, :not_found | :unauthorized}
  def list_room_members(%Scope{user: %User{id: user_id}}, room_id) do
    DB.read(Queries, :list_room_members, [user_id, room_id])
  end

  @doc """
  Removes the scoped user from a channel (promoting another owner if needed).
  """
  @spec leave_room(Scope.t(), binary()) ::
          :ok
          | {:error, :not_found | :unauthorized | :cannot_leave_general | :cannot_leave_dm}
  def leave_room(%Scope{user: %User{id: user_id}}, room_id) do
    case DB.write(Queries, :leave_room, [user_id, room_id]) do
      :ok ->
        broadcast(user_rooms_topic(user_id), {:room_removed, room_id})
        :ok

      error ->
        error
    end
  end

  @doc """
  Idempotently finds or creates a 1:1 DM room between the scoped user and `target_username`.
  """
  @spec get_or_create_dm(Scope.t(), String.t()) ::
          {:ok, Room.t()} | {:error, :user_not_found | :cannot_dm_self}
  def get_or_create_dm(%Scope{user: %User{id: user_id}}, target_username)
      when is_binary(target_username) do
    case DB.write(Queries, :get_or_create_dm, [user_id, target_username]) do
      {:ok, %Room{} = room, %User{} = target} ->
        broadcast(user_rooms_topic(user_id), {:room_added, room})
        broadcast(user_rooms_topic(target.id), {:room_added, room})
        {:ok, room}

      error ->
        error
    end
  end

  @doc """
  Updates the topic of a room the scoped user belongs to and broadcasts `{:room_updated, room}`.
  """
  @spec update_room_topic(Scope.t(), binary(), String.t() | nil) ::
          {:ok, Room.t()} | {:error, :not_found | :unauthorized | Ecto.Changeset.t()}
  def update_room_topic(%Scope{user: %User{id: user_id}}, room_id, topic) do
    case DB.write(Queries, :update_room_topic, [user_id, room_id, topic]) do
      {:ok, %Room{} = room} ->
        broadcast(room_topic(room_id), {:room_updated, room})
        {:ok, room}

      error ->
        error
    end
  end

  @doc """
  Lists recent messages for an authorized room member in chronological order.
  Supports `:limit` and `:before_id` cursor options.
  """
  @spec list_messages(Scope.t(), binary(), keyword()) ::
          {:ok, [Message.t()]} | {:error, :not_found | :unauthorized}
  def list_messages(%Scope{user: %User{id: user_id}}, room_id, opts \\ [limit: 50]) do
    DB.read(Queries, :list_messages, [user_id, room_id, opts])
  end

  @doc """
  Lists a page of messages in chronological order along with `:has_more?` cursor flag.
  """
  @spec list_messages_page(Scope.t(), binary(), keyword()) ::
          {:ok, %{messages: [Message.t()], has_more?: boolean()}}
          | {:error, :not_found | :unauthorized}
  def list_messages_page(%Scope{user: %User{id: user_id}}, room_id, opts \\ [limit: 50]) do
    DB.read(Queries, :list_messages_page, [user_id, room_id, opts])
  end

  @doc """
  Full-text searches messages across rooms the scoped user belongs to via SQLite FTS5.
  """
  @spec search_messages(Scope.t(), String.t(), keyword()) :: [map()]
  def search_messages(%Scope{user: %User{id: user_id}}, raw_query, opts \\ []) do
    DB.read(Queries, :search_messages, [user_id, raw_query, opts])
  end

  @doc """
  Sends a chat message from `:web` or `:ssh` and broadcasts real-time PubSub events.
  """
  @spec send_message(Scope.t(), binary(), String.t(), Message.origin()) ::
          {:ok, Message.t()}
          | {:error, :rate_limited | :not_found | :unauthorized | Ecto.Changeset.t()}
  def send_message(%Scope{user: %User{id: user_id}}, room_id, body, origin \\ :web)
      when origin in [:web, :ssh] do
    with :ok <- RateLimiter.check_rate(:chat_message, user_id),
         {:ok, %Message{} = message, member_ids} <-
           DB.write(Queries, :send_message, [user_id, room_id, body, origin]) do
      broadcast(room_topic(room_id), {:new_message, message})

      Enum.each(member_ids, fn member_id ->
        broadcast(
          user_rooms_topic(member_id),
          {:room_activity, room_id, message.inserted_at}
        )
      end)

      {:ok, message}
    end
  end

  @doc """
  Edits a message authored by the scoped user and broadcasts `{:message_updated, message}`.
  """
  @spec edit_message(Scope.t(), binary(), String.t()) ::
          {:ok, Message.t()}
          | {:error, :not_found | :unauthorized | :forbidden | Ecto.Changeset.t()}
  def edit_message(%Scope{user: %User{id: user_id}}, message_id, new_body)
      when is_binary(new_body) do
    case DB.write(Queries, :edit_message, [user_id, message_id, new_body]) do
      {:ok, %Message{} = message} ->
        broadcast(room_topic(message.room_id), {:message_updated, message})
        {:ok, message}

      error ->
        error
    end
  end

  @doc """
  Deletes a message (allowed for the message author or room `:owner`) and broadcasts
  `{:message_deleted, %{id: id, room_id: room_id}}`.
  """
  @spec delete_message(Scope.t(), binary()) ::
          {:ok, %{id: binary(), room_id: binary()}}
          | {:error, :not_found | :unauthorized | :forbidden}
  def delete_message(%Scope{user: %User{id: user_id}}, message_id) do
    case DB.write(Queries, :delete_message, [user_id, message_id]) do
      {:ok, %{room_id: room_id} = deleted} ->
        broadcast(room_topic(room_id), {:message_deleted, deleted})
        {:ok, deleted}

      error ->
        error
    end
  end

  @doc """
  Broadcasts an ephemeral typing notification on the room's PubSub topic.
  """
  @spec broadcast_typing(Scope.t(), binary()) :: :ok
  def broadcast_typing(%Scope{user: %User{id: user_id, username: username}}, room_id)
      when is_binary(room_id) do
    broadcast(
      room_topic(room_id),
      {:user_typing, %{room_id: room_id, user_id: user_id, username: username}}
    )
  end

  @doc """
  Marks a room as read up to the latest message or current time.
  """
  @spec mark_room_read(Scope.t(), binary()) :: :ok | {:error, :not_found | :unauthorized}
  def mark_room_read(%Scope{user: %User{id: user_id}}, room_id) do
    DB.write(Queries, :mark_room_read, [user_id, room_id])
  end

  defp broadcast(topic, payload) do
    Phoenix.PubSub.broadcast(@pubsub, topic, payload)
  end
end
