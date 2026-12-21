defmodule Freechat.Chat do
  @moduledoc """
  Shared Chat domain context powering both `FreechatWeb.ChatLive` and
  `Freechat.TUI.ChatApp` across Web, SSH, and clustered BEAM nodes.
  """

  alias Freechat.Accounts.{Scope, User}

  alias Freechat.Chat.{
    Emojis,
    ImageValidator,
    Mentions,
    Message,
    MessageAttachment,
    Queries,
    Room
  }

  alias Freechat.{DB, RateLimiter, UUID}

  @pubsub Freechat.PubSub
  @max_attachments_per_message 4
  @body_preview_max_length 120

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
    case DB.write(Queries, :ensure_user_default_memberships, [user_id]) do
      joined_room_ids when is_list(joined_room_ids) ->
        Enum.each(joined_room_ids, fn room_id ->
          broadcast(room_topic(room_id), {:room_members_updated, room_id})
        end)

        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Lists all joined channels and 1:1 DMs annotated with peer user, latest activity,
  unread status, exact `unread_count`, and unread `@mention` count for the scoped user.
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
  Fetches a single hydrated message if the scoped user belongs to its room.
  """
  @spec get_message(Scope.t(), binary()) ::
          {:ok, Message.t()} | {:error, :not_found | :unauthorized}
  def get_message(%Scope{user: %User{id: user_id}}, message_id) do
    DB.read(Queries, :get_message, [user_id, message_id])
  end

  @doc """
  Fetches an image attachment's metadata without loading its raw binary blob if
  the scoped user belongs to the attachment's room.
  """
  @spec get_attachment_metadata(Scope.t(), binary()) ::
          {:ok, MessageAttachment.t()} | {:error, :not_found | :unauthorized}
  def get_attachment_metadata(%Scope{user: %User{id: user_id}}, attachment_id) do
    DB.read(Queries, :get_attachment_metadata, [user_id, attachment_id])
  end

  @doc """
  Fetches an image attachment's metadata and raw binary payload if the scoped
  user belongs to the attachment's room.
  """
  @spec get_attachment_with_blob(Scope.t(), binary()) ::
          {:ok, MessageAttachment.t(), binary()} | {:error, :not_found | :unauthorized}
  def get_attachment_with_blob(%Scope{user: %User{id: user_id}}, attachment_id) do
    DB.read(Queries, :get_attachment_with_blob, [user_id, attachment_id])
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
        broadcast(room_topic(room.id), {:room_members_updated, room.id})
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
        broadcast(room_topic(room.id), {:room_members_updated, room.id})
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
      {:ok, canonical_room_id} ->
        broadcast(user_rooms_topic(user_id), {:room_removed, canonical_room_id})
        broadcast(room_topic(canonical_room_id), {:room_members_updated, canonical_room_id})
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
        broadcast(room_topic(room.id), {:room_updated, room})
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
  Lists a page of hydrated messages in chronological order along with `:has_more?`
  and the caller's current membership `:last_read_at` watermark.
  """
  @spec list_messages_page(Scope.t(), binary(), keyword()) ::
          {:ok,
           %{messages: [Message.t()], has_more?: boolean(), last_read_at: DateTime.t() | nil}}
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
  Sends a chat message from `:web` or `:ssh` with optional `:reply_to_id` and
  image `:attachments`, broadcasting real-time room and notification events.
  """
  @spec send_message(Scope.t(), binary(), String.t() | nil, Message.origin(), keyword()) ::
          {:ok, Message.t()}
          | {:error,
             :invalid_opts
             | :too_many_attachments
             | :invalid_attachment
             | :rate_limited
             | :not_found
             | :unauthorized
             | :invalid_reply_target
             | ImageValidator.error_reason()
             | Ecto.Changeset.t()}
  def send_message(%Scope{user: %User{id: user_id}}, room_id, body, origin \\ :web, opts \\ [])
      when origin in [:web, :ssh] do
    with {:ok, reply_to_id, raw_attachments} <- parse_send_opts(opts),
         :ok <- check_send_rate_limits(user_id, raw_attachments, opts),
         {:ok, resolved_attachments} <- resolve_lazy_attachments(raw_attachments),
         {:ok, validated_attachments} <- validate_attachments(resolved_attachments),
         {:ok, %Message{} = message, %Room{} = room, members} <-
           DB.write(Queries, :send_message, [
             user_id,
             room_id,
             body,
             origin,
             [reply_to_id: reply_to_id, attachments: validated_attachments]
           ]) do
      broadcast_new_message(message, room, members)
      {:ok, message}
    end
  end

  @doc """
  Edits a message authored by the scoped user and broadcasts `{:message_updated, message}`.
  """
  @spec edit_message(Scope.t(), binary(), String.t() | nil) ::
          {:ok, Message.t()}
          | {:error, :not_found | :unauthorized | :forbidden | Ecto.Changeset.t()}
  def edit_message(%Scope{user: %User{id: user_id}}, message_id, new_body) do
    case DB.write(Queries, :edit_message, [user_id, message_id, new_body]) do
      {:ok, %Message{room_id: room_id} = message, affected_children} ->
        topic = room_topic(room_id)
        broadcast(topic, {:message_updated, message})
        Enum.each(affected_children, &broadcast(topic, {:message_updated, &1}))
        {:ok, message}

      error ->
        error
    end
  end

  @doc """
  Deletes a message (allowed for the message author or room `:owner`),
  transactionally marks child replies as deleted, and broadcasts
  `{:message_deleted, %{id: id, room_id: room_id}}`, `{:message_updated, child}`,
  and `{:room_unread_updated, room_id}` to room members.
  """
  @spec delete_message(Scope.t(), binary()) ::
          {:ok, Message.t()}
          | {:error, :not_found | :unauthorized | :forbidden}
  def delete_message(%Scope{user: %User{id: user_id}}, message_id) do
    case DB.write(Queries, :delete_message, [user_id, message_id]) do
      {:ok, %Message{id: id, room_id: room_id} = deleted, affected_children, members} ->
        topic = room_topic(room_id)
        broadcast(topic, {:message_deleted, %{id: id, room_id: room_id}})
        Enum.each(affected_children, &broadcast(topic, {:message_updated, &1}))
        Enum.each(members, &broadcast(user_rooms_topic(&1.id), {:room_unread_updated, room_id}))
        {:ok, deleted}

      error ->
        error
    end
  end

  @doc """
  Toggles an emoji reaction (Unicode emoji or ASCII shortcode) on a message and
  broadcasts `{:reactions_updated, %{room_id: ..., message_id: ..., message: ...}}`.
  """
  @spec toggle_reaction(Scope.t(), binary(), String.t()) ::
          {:ok, Message.t(), :added | :removed}
          | {:error,
             :invalid_emoji
             | :not_found
             | :unauthorized
             | :rate_limited
             | :too_many_reactions
             | Ecto.Changeset.t()}
  def toggle_reaction(%Scope{user: %User{id: user_id}}, message_id, raw_emoji) do
    with {:ok, emoji} <- Emojis.normalize(raw_emoji),
         {:ok, valid_id} <- cast_uuid_or_not_found(message_id),
         :ok <- RateLimiter.check_rate(:chat_reaction, user_id),
         {:ok, %Message{} = message, action} <-
           DB.write(Queries, :toggle_reaction, [user_id, valid_id, emoji]) do
      broadcast(
        room_topic(message.room_id),
        {:reactions_updated,
         %{room_id: message.room_id, message_id: message.id, message: message}}
      )

      {:ok, message, action}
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
    case DB.write(Queries, :mark_room_read, [user_id, room_id]) do
      {:ok, canonical_room_id} ->
        broadcast(user_rooms_topic(user_id), {:room_unread_updated, canonical_room_id})
        :ok

      error ->
        error
    end
  end

  defp parse_send_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      reply_to_id = Keyword.get(opts, :reply_to_id)

      case extract_raw_attachments(Keyword.get(opts, :attachments, [])) do
        {:ok, raw_attachments} -> {:ok, reply_to_id, raw_attachments}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid_opts}
    end
  end

  defp parse_send_opts(_opts), do: {:error, :invalid_opts}

  defp extract_raw_attachments(nil), do: {:ok, []}
  defp extract_raw_attachments([]), do: {:ok, []}
  defp extract_raw_attachments(loader) when is_function(loader, 0), do: {:ok, loader}

  defp extract_raw_attachments(attachments) when is_list(attachments) do
    walk_raw_attachments(attachments, 0, [])
  end

  defp extract_raw_attachments(_invalid), do: {:error, :invalid_attachment}

  defp walk_raw_attachments([], _count, acc), do: {:ok, Enum.reverse(acc)}

  defp walk_raw_attachments([_item | _rest], count, _acc)
       when count >= @max_attachments_per_message,
       do: {:error, :too_many_attachments}

  defp walk_raw_attachments([item | rest], count, acc) do
    if valid_attachment_shape?(item) do
      walk_raw_attachments(rest, count + 1, [item | acc])
    else
      {:error, :invalid_attachment}
    end
  end

  defp walk_raw_attachments(_improper_tail, _count, _acc), do: {:error, :invalid_attachment}

  defp valid_attachment_shape?(%{filename: filename, data: data})
       when is_binary(filename) and is_binary(data),
       do: true

  defp valid_attachment_shape?(%{filename: filename, reader: reader})
       when is_binary(filename) and is_function(reader, 0),
       do: true

  defp valid_attachment_shape?(_entry), do: false

  defp resolve_lazy_attachments(loader) when is_function(loader, 0) do
    case loader.() do
      {:ok, attachments} when is_list(attachments) ->
        extract_raw_attachments(attachments)

      {:error, reason} ->
        {:error, reason}

      _other ->
        {:error, :invalid_attachment}
    end
  end

  defp resolve_lazy_attachments(attachments) when is_list(attachments) do
    {:ok, attachments}
  end

  defp check_send_rate_limits(user_id, [], _opts),
    do: RateLimiter.check_rate(:chat_message, user_id)

  defp check_send_rate_limits(user_id, loader, opts) when is_function(loader, 0) do
    count =
      case Keyword.get(opts, :attachment_count, 1) do
        n when is_integer(n) and n > 0 -> min(n, @max_attachments_per_message)
        _ -> 1
      end

    upload_checks = List.duplicate({:image_upload, user_id}, count)
    RateLimiter.check_rates([{:chat_message, user_id} | upload_checks])
  end

  defp check_send_rate_limits(user_id, raw_attachments, _opts) when is_list(raw_attachments) do
    upload_checks = List.duplicate({:image_upload, user_id}, length(raw_attachments))
    RateLimiter.check_rates([{:chat_message, user_id} | upload_checks])
  end

  defp validate_attachments([]), do: {:ok, []}

  defp validate_attachments(raw_attachments) do
    raw_attachments
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case validate_single_attachment(entry) do
        {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, validated} -> {:ok, Enum.reverse(validated)}
      error -> error
    end
  end

  defp validate_single_attachment(%{filename: filename, reader: reader})
       when is_binary(filename) and is_function(reader, 0) do
    case reader.() do
      {:ok, data} when is_binary(data) ->
        validate_single_attachment(%{filename: filename, data: data})

      {:error, reason} ->
        {:error, reason}

      _other ->
        {:error, :invalid_attachment}
    end
  end

  defp validate_single_attachment(%{filename: filename, data: data})
       when is_binary(filename) and is_binary(data) do
    case ImageValidator.validate_and_sanitize(data) do
      {:ok, sanitized_data, metadata} ->
        sanitized = MessageAttachment.sanitize_filename(filename, metadata.content_type)
        {:ok, Map.merge(metadata, %{filename: sanitized, data: sanitized_data})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp validate_single_attachment(_invalid), do: {:error, :invalid_attachment}

  defp broadcast_new_message(%Message{} = message, %Room{} = room, members) do
    broadcast(room_topic(room.id), {:new_message, message})

    Enum.each(members, fn member ->
      broadcast(
        user_rooms_topic(member.id),
        {:room_activity, room.id, message.inserted_at}
      )
    end)

    broadcast_user_notifications(message, room, members)
  end

  defp broadcast_user_notifications(%Message{} = message, %Room{} = room, members) do
    ctx = %{
      sender_id: message.user_id,
      room_kind: room.kind,
      mentioned: message.body |> Mentions.extract_usernames() |> MapSet.new(),
      reply_target_user_id: reply_target_user_id(message)
    }

    base = build_notification_base(message, room)

    Enum.each(members, fn member ->
      case notification_reason(member, ctx) do
        nil ->
          :ok

        reason ->
          payload = Map.put(base, :reason, reason)
          broadcast(user_rooms_topic(member.id), {:user_notification, payload})
      end
    end)
  end

  defp build_notification_base(%Message{user: %User{} = sender} = message, %Room{} = room) do
    %{
      room_id: room.id,
      room_kind: room.kind,
      room_label: notification_room_label(room, sender),
      message_id: message.id,
      sender_id: sender.id,
      sender_username: sender.username,
      sender_display_name: sender.display_name,
      body_preview: build_body_preview(message.body, message.attachments)
    }
  end

  defp notification_room_label(%Room{kind: :dm}, %User{username: username}), do: "@#{username}"
  defp notification_room_label(%Room{name: name}, _sender), do: "##{name}"

  defp reply_target_user_id(%Message{reply_to: %Message{user_id: user_id}}), do: user_id
  defp reply_target_user_id(_message), do: nil

  defp notification_reason(%{id: sender_id}, %{sender_id: sender_id}), do: nil
  defp notification_reason(_member, %{room_kind: :dm}), do: :dm

  defp notification_reason(%{id: member_id, username: username}, ctx) do
    cond do
      MapSet.member?(ctx.mentioned, User.normalize_username(username)) -> :mention
      ctx.reply_target_user_id == member_id -> :reply
      true -> nil
    end
  end

  defp build_body_preview(body, attachments) when is_binary(body) do
    collapsed = body |> String.replace(~r/\s+/u, " ") |> String.trim()

    if collapsed == "" do
      attachment_preview(attachments)
    else
      truncate_preview(collapsed)
    end
  end

  defp build_body_preview(_body, attachments), do: attachment_preview(attachments)

  defp attachment_preview([%MessageAttachment{filename: filename}]),
    do: truncate_preview("[image] #{filename}")

  defp attachment_preview([_ | _] = attachments),
    do: "[#{length(attachments)} images]"

  defp attachment_preview(_), do: "[image]"

  defp truncate_preview(text) do
    if String.length(text) > @body_preview_max_length do
      String.slice(text, 0, @body_preview_max_length - 3) <> "..."
    else
      text
    end
  end

  defp cast_uuid_or_not_found(id) do
    case UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp broadcast(topic, payload) do
    Phoenix.PubSub.broadcast(@pubsub, topic, payload)
  end
end
