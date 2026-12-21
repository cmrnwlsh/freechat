defmodule Freechat.Chat.Queries do
  @moduledoc """
  Database query layer for `Freechat.Chat`, executed via `Freechat.DB`.
  """

  import Ecto.Query

  alias Freechat.Accounts.User

  alias Freechat.Chat.{
    AttachmentBlob,
    Emojis,
    Mentions,
    Message,
    MessageAttachment,
    MessageReaction,
    Room,
    RoomMembership
  }

  alias Freechat.{Repo, UUID}

  @max_distinct_reactions 20
  @default_page_limit 50
  @max_page_limit 200
  @default_search_limit 25
  @max_search_limit 100
  @max_edit_reply_refresh 200

  @default_rooms [
    %{name: "general", topic: "General discussion across Web and SSH"},
    %{name: "random", topic: "Off-topic hangout and watercooler chat"}
  ]

  @spec ensure_default_rooms!() :: [Room.t()]
  def ensure_default_rooms! do
    Enum.map(@default_rooms, fn attrs ->
      %Room{}
      |> Room.channel_changeset(Map.put(attrs, :kind, :public))
      |> Repo.insert(on_conflict: :nothing)

      Repo.get_by!(Room, name: attrs.name, kind: :public)
    end)
  end

  @spec ensure_user_default_memberships(binary()) :: [binary()]
  def ensure_user_default_memberships(user_id) do
    rooms = ensure_default_rooms!()
    now = DateTime.utc_now()

    rooms
    |> Enum.filter(fn room -> insert_default_membership?(room.id, user_id, now) end)
    |> Enum.map(& &1.id)
  end

  defp insert_default_membership?(room_id, user_id, now) do
    {count, _} =
      Repo.insert_all(
        RoomMembership,
        [
          %{
            id: Ecto.UUID.generate(),
            room_id: room_id,
            user_id: user_id,
            role: :member,
            last_read_at: now,
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: :nothing
      )

    count == 1
  end

  @spec list_sidebar_rooms(binary()) :: [map()]
  def list_sidebar_rooms(user_id) do
    memberships =
      from(rm in RoomMembership,
        join: r in assoc(rm, :room),
        where: rm.user_id == ^user_id,
        preload: [room: r]
      )
      |> Repo.all()

    room_ids = Enum.map(memberships, & &1.room_id)
    dm_room_ids = memberships |> Enum.filter(&(&1.room.kind == :dm)) |> Enum.map(& &1.room_id)

    latest_by_room = latest_message_timestamps(room_ids)
    peers_by_room = dm_peers(dm_room_ids, user_id)
    unread_by_room = unread_message_counts(user_id, room_ids)
    mentions_by_room = unread_mention_counts(user_id, room_ids)

    memberships
    |> Enum.map(fn membership ->
      room = membership.room
      peer = Map.get(peers_by_room, room.id)
      latest_at = Map.get(latest_by_room, room.id)
      unread_count = Map.get(unread_by_room, room.id, 0)

      %{
        id: room.id,
        room: room,
        kind: room.kind,
        name: room.name,
        topic: room.topic,
        label: sidebar_label(room, peer),
        peer_user: peer,
        role: membership.role,
        last_read_at: membership.last_read_at,
        latest_message_at: latest_at,
        unread?: unread_count > 0,
        unread_count: unread_count,
        mention_count: Map.get(mentions_by_room, room.id, 0)
      }
    end)
    |> Enum.sort_by(&sidebar_sort_key/1)
  end

  @spec list_discoverable_public_rooms(binary()) :: [Room.t()]
  def list_discoverable_public_rooms(user_id) do
    joined_ids =
      from(rm in RoomMembership,
        where: rm.user_id == ^user_id,
        select: rm.room_id
      )

    from(r in Room,
      where: r.kind == :public and r.id not in subquery(joined_ids),
      order_by: [asc: r.name]
    )
    |> Repo.all()
  end

  @spec get_member_room(binary(), binary()) ::
          {:ok, Room.t()} | {:error, :not_found | :unauthorized}
  def get_member_room(user_id, room_id) do
    case fetch_member_room(user_id, room_id) do
      {:ok, room, _membership} -> {:ok, room}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec get_message(binary(), term()) ::
          {:ok, Message.t()} | {:error, :not_found | :unauthorized}
  def get_message(user_id, message_id) do
    with {:ok, message} <- fetch_message(message_id),
         {:ok, _membership} <- fetch_membership(message.room_id, user_id) do
      {:ok, hydrate_message(message)}
    end
  end

  @spec get_attachment_metadata(binary(), term()) ::
          {:ok, MessageAttachment.t()} | {:error, :not_found | :unauthorized}
  def get_attachment_metadata(user_id, attachment_id) do
    with {:ok, attachment} <- fetch_attachment(attachment_id),
         {:ok, _membership} <- fetch_membership(attachment.room_id, user_id) do
      {:ok, attachment}
    end
  end

  @spec get_attachment_with_blob(binary(), term()) ::
          {:ok, MessageAttachment.t(), binary()} | {:error, :not_found | :unauthorized}
  def get_attachment_with_blob(user_id, attachment_id) do
    with {:ok, attachment} <- fetch_attachment(attachment_id),
         {:ok, _membership} <- fetch_membership(attachment.room_id, user_id),
         {:ok, blob} <- fetch_attachment_blob(attachment.id) do
      {:ok, attachment, blob.data}
    end
  end

  @spec create_channel(binary(), map()) :: {:ok, Room.t()} | {:error, Ecto.Changeset.t()}
  def create_channel(user_id, attrs) do
    normalized_attrs =
      attrs
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.put_new("kind", "public")
      |> Map.put("created_by_id", user_id)

    Repo.transaction(fn ->
      case %Room{} |> Room.channel_changeset(normalized_attrs) |> Repo.insert() do
        {:ok, room} ->
          insert_membership!(room.id, user_id, :owner)
          room

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  @spec join_public_room(binary(), String.t()) ::
          {:ok, Room.t()} | {:error, :not_found | :private_room}
  def join_public_room(user_id, room_id_or_name) do
    case find_channel(room_id_or_name) do
      nil ->
        {:error, :not_found}

      %Room{kind: :public} = room ->
        insert_membership!(room.id, user_id, :member)
        {:ok, room}

      %Room{} ->
        {:error, :private_room}
    end
  end

  @spec invite_to_room(binary(), binary(), String.t()) ::
          {:ok, Room.t(), User.t()}
          | {:error, :not_found | :unauthorized | :dm_not_invitable | :user_not_found}
  def invite_to_room(requester_id, room_id, target_username) do
    with {:ok, room} <- get_member_room(requester_id, room_id),
         :ok <- ensure_channel_invitable(room),
         %User{} = target <- find_user_by_handle(target_username) do
      insert_membership!(room.id, target.id, :member)
      {:ok, room, target}
    end
  end

  @spec list_room_members(binary(), binary()) ::
          {:ok, [map()]} | {:error, :not_found | :unauthorized}
  def list_room_members(user_id, room_id) do
    case get_member_room(user_id, room_id) do
      {:ok, room} ->
        members =
          from(rm in RoomMembership,
            join: u in assoc(rm, :user),
            where: rm.room_id == ^room.id,
            preload: [user: u]
          )
          |> Repo.all()
          |> Enum.map(fn rm ->
            %{user: rm.user, role: rm.role, joined_at: rm.inserted_at}
          end)
          |> Enum.sort_by(fn entry ->
            {if(entry.role == :owner, do: 0, else: 1), entry.user.username}
          end)

        {:ok, members}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec leave_room(binary(), term()) ::
          {:ok, binary()}
          | {:error, :not_found | :unauthorized | :cannot_leave_general | :cannot_leave_dm}
  def leave_room(user_id, room_id) do
    case cast_uuid_or_not_found(room_id) do
      {:ok, valid_room_id} ->
        Repo.transaction(
          fn -> do_leave_room(user_id, valid_room_id) end,
          mode: :immediate
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec get_or_create_dm(binary(), String.t()) ::
          {:ok, Room.t(), User.t()} | {:error, :user_not_found | :cannot_dm_self}
  def get_or_create_dm(requester_id, target_username) do
    case find_user_by_handle(target_username) do
      {:error, :user_not_found} ->
        {:error, :user_not_found}

      %User{id: ^requester_id} ->
        {:error, :cannot_dm_self}

      %User{} = target ->
        dm_key = Room.dm_key_for(requester_id, target.id)

        Repo.transaction(
          fn ->
            room = find_or_insert_dm_room!(dm_key, requester_id)
            insert_membership!(room.id, requester_id, :member)
            insert_membership!(room.id, target.id, :member, nil)
            {room, target}
          end,
          mode: :immediate
        )
        |> case do
          {:ok, {room, target_user}} -> {:ok, room, target_user}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @spec update_room_topic(binary(), binary(), String.t() | nil) ::
          {:ok, Room.t()} | {:error, :not_found | :unauthorized | Ecto.Changeset.t()}
  def update_room_topic(user_id, room_id, topic) do
    case get_member_room(user_id, room_id) do
      {:ok, room} ->
        room
        |> Room.topic_changeset(%{topic: topic})
        |> Repo.update()

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec list_messages(binary(), binary(), keyword()) ::
          {:ok, [Message.t()]} | {:error, :not_found | :unauthorized}
  def list_messages(user_id, room_id, opts \\ []) do
    case list_messages_page(user_id, room_id, opts) do
      {:ok, page} -> {:ok, page.messages}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec list_messages_page(binary(), binary(), keyword()) ::
          {:ok,
           %{messages: [Message.t()], has_more?: boolean(), last_read_at: DateTime.t() | nil}}
          | {:error, :not_found | :unauthorized}
  def list_messages_page(user_id, room_id, opts \\ []) do
    opts = normalize_opts(opts)

    limit =
      opts
      |> Keyword.get(:limit, @default_page_limit)
      |> normalize_limit(@default_page_limit, @max_page_limit)

    before_id = Keyword.get(opts, :before_id)
    before_inserted_at = Keyword.get(opts, :before_inserted_at)

    case fetch_member_room(user_id, room_id) do
      {:ok, room, membership} ->
        base_query =
          from(m in Message,
            where: m.room_id == ^room.id,
            order_by: [desc: m.inserted_at, desc: m.id],
            limit: ^(limit + 1)
          )

        query = apply_before_cursor(base_query, room.id, before_id, before_inserted_at)
        rows = Repo.all(query)
        has_more? = length(rows) > limit
        messages = rows |> Enum.take(limit) |> Enum.reverse() |> hydrate_messages()

        {:ok, %{messages: messages, has_more?: has_more?, last_read_at: membership.last_read_at}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec search_messages(binary(), String.t(), keyword()) :: [map()]
  def search_messages(user_id, raw_query, opts \\ []) do
    case build_fts_query(raw_query) do
      nil ->
        []

      fts_match ->
        opts = normalize_opts(opts)

        limit =
          opts
          |> Keyword.get(:limit, @default_search_limit)
          |> normalize_limit(@default_search_limit, @max_search_limit)

        room_filter = opts |> Keyword.get(:room_id) |> valid_uuid_or_nil()
        execute_fts_search(user_id, fts_match, room_filter, limit)
    end
  end

  @spec send_message(binary(), term(), String.t() | nil, Message.origin(), keyword()) ::
          {:ok, Message.t(), Room.t(), [map()]}
          | {:error, :not_found | :unauthorized | :invalid_reply_target | Ecto.Changeset.t()}
  def send_message(user_id, room_id, body, origin, opts \\ []) do
    case cast_uuid_or_not_found(room_id) do
      {:ok, valid_room_id} ->
        Repo.transaction(
          fn -> do_send_message(user_id, valid_room_id, body, origin, opts) end,
          mode: :immediate
        )
        |> unwrap_send_result()

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec edit_message(binary(), term(), String.t() | nil) ::
          {:ok, Message.t(), [Message.t()]}
          | {:error, :not_found | :unauthorized | :forbidden | Ecto.Changeset.t()}
  def edit_message(user_id, message_id, new_body) do
    case cast_uuid_or_not_found(message_id) do
      {:ok, valid_id} ->
        Repo.transaction(
          fn -> do_edit_message(user_id, valid_id, new_body) end,
          mode: :immediate
        )
        |> unwrap_edit_result()

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec delete_message(binary(), term()) ::
          {:ok, Message.t(), [Message.t()], [map()]}
          | {:error, :not_found | :unauthorized | :forbidden}
  def delete_message(user_id, message_id) do
    case cast_uuid_or_not_found(message_id) do
      {:ok, valid_id} ->
        Repo.transaction(
          fn -> do_delete_message(user_id, valid_id) end,
          mode: :immediate
        )
        |> unwrap_delete_result()

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec toggle_reaction(binary(), term(), term()) ::
          {:ok, Message.t(), :added | :removed}
          | {:error,
             :not_found
             | :unauthorized
             | :invalid_emoji
             | :too_many_reactions
             | Ecto.Changeset.t()}
  def toggle_reaction(user_id, message_id, raw_emoji) do
    with {:ok, valid_id} <- cast_uuid_or_not_found(message_id),
         {:ok, emoji} <- Emojis.normalize(raw_emoji) do
      Repo.transaction(
        fn -> do_toggle_reaction(user_id, valid_id, emoji) end,
        mode: :immediate
      )
      |> unwrap_reaction_result()
    end
  end

  @spec mark_room_read(binary(), binary()) ::
          {:ok, binary()} | {:error, :not_found | :unauthorized}
  def mark_room_read(user_id, room_id) do
    case get_member_room(user_id, room_id) do
      {:ok, room} ->
        latest =
          from(m in Message,
            where: m.room_id == ^room.id,
            select: type(max(m.inserted_at), :utc_datetime_usec)
          )
          |> Repo.one()

        now = DateTime.utc_now()
        read_at = max_datetime(now, latest)
        touch_last_read(room.id, user_id, read_at)
        {:ok, room.id}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec hydrate_messages([Message.t()]) :: [Message.t()]
  def hydrate_messages([]), do: []

  def hydrate_messages(messages) when is_list(messages) do
    preloaded =
      Repo.preload(messages, [
        :user,
        {:attachments, attachments_preload_query()},
        reply_to: [:user, {:attachments, attachments_preload_query()}]
      ])

    summaries_by_msg =
      preloaded
      |> Enum.map(& &1.id)
      |> reaction_summaries_by_message()

    Enum.map(preloaded, fn msg ->
      %{msg | reaction_summaries: Map.get(summaries_by_msg, msg.id, [])}
    end)
  end

  @spec hydrate_message(Message.t()) :: Message.t()
  def hydrate_message(%Message{} = message) do
    [hydrated] = hydrate_messages([message])
    hydrated
  end

  defp do_leave_room(user_id, room_id) do
    with {:ok, room, membership} <- fetch_member_room(user_id, room_id),
         :ok <- ensure_leavable_room(room),
         {:ok, _deleted} <- Repo.delete(membership) do
      maybe_promote_next_owner(room.id, membership.role)
      room.id
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp do_send_message(user_id, room_id, body, origin, opts) do
    opts = normalize_opts(opts)
    reply_to_id = Keyword.get(opts, :reply_to_id)
    attachments = Keyword.get(opts, :attachments, [])

    with {:ok, room, _membership} <- fetch_member_room(user_id, room_id),
         {:ok, reply_target} <- validate_reply_target(room.id, reply_to_id),
         {:ok, message} <-
           insert_message_record(user_id, room.id, body, origin, reply_target, attachments != []) do
      insert_message_attachments!(message, attachments)
      touch_last_read(room.id, user_id, message.inserted_at)
      loaded = hydrate_message(message)
      members = room_members_summary(room.id)
      {loaded, room, members}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp unwrap_send_result({:ok, {message, room, members}}), do: {:ok, message, room, members}
  defp unwrap_send_result({:error, reason}), do: {:error, reason}

  defp validate_reply_target(_room_id, nil), do: {:ok, nil}

  defp validate_reply_target(room_id, reply_to_id) do
    with {:ok, valid_id} <- cast_uuid(reply_to_id),
         %Message{} = target <- Repo.get_by(Message, id: valid_id, room_id: room_id) do
      {:ok, target}
    else
      _ -> {:error, :invalid_reply_target}
    end
  end

  defp insert_message_record(user_id, room_id, body, origin, reply_target, has_attachments?) do
    reply_to_id = if reply_target, do: reply_target.id, else: nil

    %Message{}
    |> Message.changeset(
      %{
        room_id: room_id,
        user_id: user_id,
        body: body,
        origin: origin,
        reply_to_id: reply_to_id
      },
      has_attachments?: has_attachments?
    )
    |> Repo.insert()
  end

  defp insert_message_attachments!(_message, []), do: :ok

  defp insert_message_attachments!(%Message{} = message, attachments) do
    Enum.each(attachments, &insert_single_attachment!(message, &1))
  end

  defp insert_single_attachment!(%Message{} = message, att) do
    attachment_attrs = %{
      message_id: message.id,
      room_id: message.room_id,
      user_id: message.user_id,
      filename: att.filename,
      content_type: att.content_type,
      byte_size: att.byte_size,
      width: att.width,
      height: att.height,
      sha256: att.sha256
    }

    case %MessageAttachment{} |> MessageAttachment.changeset(attachment_attrs) |> Repo.insert() do
      {:ok, %MessageAttachment{} = inserted} ->
        insert_attachment_blob!(inserted.id, att.data)

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  defp insert_attachment_blob!(attachment_id, data) do
    case %AttachmentBlob{}
         |> AttachmentBlob.changeset(%{attachment_id: attachment_id, data: data})
         |> Repo.insert() do
      {:ok, _blob} -> :ok
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp do_edit_message(user_id, message_id, new_body) do
    with {:ok, message} <- fetch_message(message_id),
         {:ok, _membership} <- fetch_membership(message.room_id, user_id),
         :ok <- ensure_author(message, user_id),
         {:ok, updated} <- update_message_body(message, new_body) do
      hydrated = hydrate_message(updated)

      affected_children =
        updated.id |> bounded_child_reply_ids() |> load_hydrated_messages_by_ids()

      {hydrated, affected_children}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp unwrap_edit_result({:ok, {updated, affected_children}}),
    do: {:ok, updated, affected_children}

  defp unwrap_edit_result({:error, reason}), do: {:error, reason}

  defp bounded_child_reply_ids(parent_id) do
    from(m in Message,
      where: m.reply_to_id == ^parent_id,
      order_by: [desc: m.inserted_at, desc: m.id],
      limit: @max_edit_reply_refresh,
      select: m.id
    )
    |> Repo.all()
  end

  defp update_message_body(message, new_body) do
    has_attachments? = message_has_attachments?(message.id)

    message
    |> Message.edit_changeset(%{body: new_body}, has_attachments?: has_attachments?)
    |> Repo.update()
  end

  defp do_delete_message(user_id, message_id) do
    with {:ok, message} <- fetch_message(message_id),
         {:ok, membership} <- fetch_membership(message.room_id, user_id),
         :ok <- ensure_deletable(message, membership) do
      perform_message_delete(message)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp perform_message_delete(message) do
    child_ids = child_reply_ids(message.id)
    mark_all_replies_deleted(message.id)
    {:ok, deleted} = Repo.delete(message)
    affected_children = load_hydrated_messages_by_ids(child_ids)
    members = room_members_summary(deleted.room_id)
    {deleted, affected_children, members}
  end

  defp unwrap_delete_result({:ok, {deleted, affected_children, members}}),
    do: {:ok, deleted, affected_children, members}

  defp unwrap_delete_result({:error, reason}), do: {:error, reason}

  defp child_reply_ids(parent_id) do
    from(m in Message,
      where: m.reply_to_id == ^parent_id,
      order_by: [asc: m.inserted_at, asc: m.id],
      limit: @max_edit_reply_refresh,
      select: m.id
    )
    |> Repo.all()
  end

  defp mark_all_replies_deleted(parent_id) do
    from(m in Message, where: m.reply_to_id == ^parent_id)
    |> Repo.update_all(set: [reply_to_deleted: true, reply_to_id: nil])

    :ok
  end

  defp load_hydrated_messages_by_ids([]), do: []

  defp load_hydrated_messages_by_ids(ids) do
    from(m in Message,
      where: m.id in ^ids,
      order_by: [asc: m.inserted_at, asc: m.id]
    )
    |> Repo.all()
    |> hydrate_messages()
  end

  defp do_toggle_reaction(user_id, message_id, emoji) do
    with {:ok, message} <- fetch_message(message_id),
         {:ok, _membership} <- fetch_membership(message.room_id, user_id) do
      apply_reaction_toggle(message, user_id, emoji)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp unwrap_reaction_result({:ok, {message, action}}), do: {:ok, message, action}
  defp unwrap_reaction_result({:error, reason}), do: {:error, reason}

  defp apply_reaction_toggle(message, user_id, emoji) do
    {deleted_count, _} =
      from(r in MessageReaction,
        where: r.message_id == ^message.id and r.user_id == ^user_id and r.emoji == ^emoji
      )
      |> Repo.delete_all()

    if deleted_count > 0 do
      {hydrate_message(message), :removed}
    else
      insert_reaction_within_limit(message, user_id, emoji)
    end
  end

  defp insert_reaction_within_limit(message, user_id, emoji) do
    distinct_emojis = distinct_message_emojis(message.id)

    if emoji in distinct_emojis or length(distinct_emojis) < @max_distinct_reactions do
      insert_reaction_row(message, user_id, emoji)
    else
      Repo.rollback(:too_many_reactions)
    end
  end

  defp insert_reaction_row(message, user_id, emoji) do
    changeset =
      MessageReaction.changeset(%MessageReaction{}, %{
        message_id: message.id,
        user_id: user_id,
        emoji: emoji
      })

    case Repo.insert(changeset) do
      {:ok, _reaction} ->
        {hydrate_message(message), :added}

      {:error, changeset} ->
        handle_reaction_insert_error(message, changeset)
    end
  end

  defp handle_reaction_insert_error(message, changeset) do
    if unique_constraint_error?(changeset) do
      {hydrate_message(message), :added}
    else
      Repo.rollback(changeset)
    end
  end

  defp distinct_message_emojis(message_id) do
    from(r in MessageReaction,
      where: r.message_id == ^message_id,
      distinct: true,
      select: r.emoji
    )
    |> Repo.all()
  end

  defp unique_constraint_error?(%Ecto.Changeset{errors: errors}) do
    Enum.any?(errors, fn {_field, {_msg, opts}} -> opts[:constraint] == :unique end)
  end

  defp attachments_preload_query do
    from(a in MessageAttachment, order_by: [asc: a.inserted_at, asc: a.id])
  end

  defp reaction_summaries_by_message([]), do: %{}

  defp reaction_summaries_by_message(message_ids) do
    from(r in MessageReaction,
      join: u in assoc(r, :user),
      where: r.message_id in ^message_ids,
      order_by: [asc: r.inserted_at, asc: r.id],
      select: {r.message_id, r.emoji, r.user_id, u.username}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {msg_id, rows} -> {msg_id, build_reaction_summaries(rows)} end)
  end

  defp build_reaction_summaries(rows) do
    {order_rev, grouped} = Enum.reduce(rows, {[], %{}}, &accumulate_reaction_row/2)

    order_rev
    |> Enum.reverse()
    |> Enum.map(fn emoji ->
      entry = Map.fetch!(grouped, emoji)

      %{
        entry
        | user_ids: Enum.reverse(entry.user_ids),
          usernames: Enum.reverse(entry.usernames)
      }
    end)
  end

  defp accumulate_reaction_row({_msg_id, emoji, user_id, username}, {order, acc}) do
    case Map.fetch(acc, emoji) do
      {:ok, entry} ->
        updated = %{
          entry
          | count: entry.count + 1,
            user_ids: [user_id | entry.user_ids],
            usernames: [username | entry.usernames]
        }

        {order, Map.put(acc, emoji, updated)}

      :error ->
        entry = %{emoji: emoji, count: 1, user_ids: [user_id], usernames: [username]}
        {[emoji | order], Map.put(acc, emoji, entry)}
    end
  end

  defp fetch_member_room(user_id, room_id) do
    with {:ok, room} <- fetch_room(room_id),
         {:ok, membership} <- fetch_membership(room.id, user_id) do
      {:ok, room, membership}
    end
  end

  defp fetch_room(room_id) do
    with {:ok, valid_id} <- cast_uuid(room_id),
         %Room{} = room <- Repo.get(Room, valid_id) do
      {:ok, room}
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_message(message_id) do
    with {:ok, valid_id} <- cast_uuid(message_id),
         %Message{} = message <- Repo.get(Message, valid_id) do
      {:ok, message}
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_attachment(attachment_id) do
    with {:ok, valid_id} <- cast_uuid(attachment_id),
         %MessageAttachment{} = attachment <- Repo.get(MessageAttachment, valid_id) do
      {:ok, attachment}
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_attachment_blob(attachment_id) do
    case Repo.get_by(AttachmentBlob, attachment_id: attachment_id) do
      %AttachmentBlob{} = blob -> {:ok, blob}
      nil -> {:error, :not_found}
    end
  end

  defp fetch_membership(room_id, user_id) do
    case Repo.get_by(RoomMembership, room_id: room_id, user_id: user_id) do
      %RoomMembership{} = membership -> {:ok, membership}
      nil -> {:error, :unauthorized}
    end
  end

  defp message_has_attachments?(message_id) do
    from(a in MessageAttachment, where: a.message_id == ^message_id)
    |> Repo.exists?()
  end

  defp execute_fts_search(user_id, fts_match, room_filter, limit) do
    {room_sql, params} =
      if room_filter do
        {"AND m.room_id = ?3", [fts_match, user_id, room_filter, limit]}
      else
        {"", [fts_match, user_id, limit]}
      end

    limit_placeholder = if room_filter, do: "?4", else: "?3"

    sql = """
    SELECT messages_fts.message_id, snippet(messages_fts, 2, '[', ']', '...', 12)
    FROM messages_fts
    JOIN messages m ON m.id = messages_fts.message_id
    JOIN room_memberships rm ON rm.room_id = m.room_id AND rm.user_id = ?2
    WHERE messages_fts MATCH ?1 #{room_sql}
    ORDER BY bm25(messages_fts), m.inserted_at DESC
    LIMIT #{limit_placeholder}
    """

    %{rows: rows} = Repo.query!(sql, params)
    hydrate_search_results(rows, user_id)
  end

  defp hydrate_search_results([], _user_id), do: []

  defp hydrate_search_results(rows, user_id) do
    message_ids = Enum.map(rows, fn [id, _snippet] -> id end)

    messages_by_id =
      from(m in Message,
        where: m.id in ^message_ids,
        preload: [:room]
      )
      |> Repo.all()
      |> hydrate_messages()
      |> Map.new(&{&1.id, &1})

    dm_room_ids =
      messages_by_id
      |> Map.values()
      |> Enum.filter(&(&1.room && &1.room.kind == :dm))
      |> Enum.map(& &1.room_id)
      |> Enum.uniq()

    peers_by_room = dm_peers(dm_room_ids, user_id)

    Enum.flat_map(rows, fn [id, snippet] ->
      case Map.get(messages_by_id, id) do
        %Message{room: %Room{} = room} = message ->
          peer = Map.get(peers_by_room, room.id)

          [
            %{
              message: message,
              room: room,
              room_label: sidebar_label(room, peer),
              snippet: snippet
            }
          ]

        _ ->
          []
      end
    end)
  end

  defp build_fts_query(raw_query) when is_binary(raw_query) do
    if String.valid?(raw_query) do
      tokens =
        ~r/[[:alnum:]_]+/u
        |> Regex.scan(raw_query)
        |> List.flatten()
        |> Enum.take(10)

      case tokens do
        [] -> nil
        list -> Enum.map_join(list, " AND ", fn tok -> ~s("#{tok}"*) end)
      end
    else
      nil
    end
  end

  defp build_fts_query(_), do: nil

  defp apply_before_cursor(query, _room_id, nil, nil), do: query

  defp apply_before_cursor(query, room_id, before_id, before_inserted_at) do
    case fetch_cursor_message(room_id, before_id) do
      %Message{inserted_at: inserted_at, id: cursor_id} ->
        filter_before_timestamp_and_id(query, inserted_at, cursor_id)

      nil ->
        apply_deleted_before_cursor(query, before_id, before_inserted_at)
    end
  end

  defp fetch_cursor_message(_room_id, nil), do: nil

  defp fetch_cursor_message(room_id, before_id) do
    case cast_uuid(before_id) do
      {:ok, valid_id} -> Repo.get_by(Message, id: valid_id, room_id: room_id)
      :error -> nil
    end
  end

  defp apply_deleted_before_cursor(query, before_id, %DateTime{} = before_inserted_at) do
    case cast_uuid(before_id) do
      {:ok, valid_id} ->
        filter_before_timestamp_and_id(query, before_inserted_at, valid_id)

      :error ->
        from(m in query, where: m.inserted_at < ^before_inserted_at)
    end
  end

  defp apply_deleted_before_cursor(query, _before_id, _before_inserted_at) do
    from(m in query, where: false)
  end

  defp filter_before_timestamp_and_id(query, inserted_at, cursor_id) do
    from(m in query,
      where:
        m.inserted_at < ^inserted_at or
          (m.inserted_at == ^inserted_at and m.id < ^cursor_id)
    )
  end

  defp unread_message_counts(_user_id, []), do: %{}

  defp unread_message_counts(user_id, room_ids) do
    from(m in Message,
      join: rm in RoomMembership,
      on: rm.room_id == m.room_id and rm.user_id == ^user_id,
      where: m.room_id in ^room_ids and m.user_id != ^user_id,
      where: is_nil(rm.last_read_at) or m.inserted_at > rm.last_read_at,
      group_by: m.room_id,
      select: {m.room_id, count(m.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp unread_mention_counts(_user_id, []), do: %{}

  defp unread_mention_counts(user_id, room_ids) do
    case Repo.get(User, user_id) do
      %User{username: username} ->
        pattern = "%@#{username}%"

        from(m in Message,
          join: rm in RoomMembership,
          on: rm.room_id == m.room_id and rm.user_id == ^user_id,
          where: m.room_id in ^room_ids and m.user_id != ^user_id,
          where: is_nil(rm.last_read_at) or m.inserted_at > rm.last_read_at,
          where: like(m.body, ^pattern),
          select: {m.room_id, m.body}
        )
        |> Repo.all()
        |> Enum.filter(fn {_room_id, body} -> Mentions.mentions_user?(body, username) end)
        |> Enum.frequencies_by(fn {room_id, _body} -> room_id end)

      nil ->
        %{}
    end
  end

  defp maybe_promote_next_owner(room_id, :owner) do
    owners_count =
      from(rm in RoomMembership,
        where: rm.room_id == ^room_id and rm.role == :owner,
        select: count(rm.id)
      )
      |> Repo.one()

    if owners_count == 0 do
      next_member =
        from(rm in RoomMembership,
          where: rm.room_id == ^room_id,
          order_by: [asc: rm.inserted_at, asc: rm.id],
          limit: 1
        )
        |> Repo.one()

      if next_member do
        next_member
        |> RoomMembership.changeset(%{role: :owner})
        |> Repo.update!()
      end
    end
  end

  defp maybe_promote_next_owner(_room_id, _role), do: :ok

  defp ensure_leavable_room(%Room{kind: :dm}), do: {:error, :cannot_leave_dm}

  defp ensure_leavable_room(%Room{kind: :public, name: "general"}),
    do: {:error, :cannot_leave_general}

  defp ensure_leavable_room(%Room{}), do: :ok

  defp ensure_author(%Message{user_id: user_id}, user_id), do: :ok
  defp ensure_author(_message, _user_id), do: {:error, :forbidden}

  defp ensure_deletable(%Message{user_id: uid}, %RoomMembership{user_id: uid}), do: :ok
  defp ensure_deletable(_msg, %RoomMembership{role: :owner}), do: :ok
  defp ensure_deletable(_msg, _membership), do: {:error, :forbidden}

  defp find_or_insert_dm_room!(dm_key, creator_id) do
    case Repo.get_by(Room, dm_key: dm_key) do
      %Room{} = existing ->
        existing

      nil ->
        %Room{}
        |> Room.dm_changeset(%{name: "dm", kind: :dm, dm_key: dm_key, created_by_id: creator_id})
        |> Repo.insert(on_conflict: :nothing)

        Repo.get_by!(Room, dm_key: dm_key)
    end
  end

  defp insert_membership!(room_id, user_id, role, last_read_at \\ DateTime.utc_now()) do
    %RoomMembership{}
    |> RoomMembership.changeset(%{
      room_id: room_id,
      user_id: user_id,
      role: role,
      last_read_at: last_read_at
    })
    |> Repo.insert!(on_conflict: :nothing)
  end

  defp touch_last_read(room_id, user_id, timestamp) do
    from(rm in RoomMembership,
      where: rm.room_id == ^room_id and rm.user_id == ^user_id
    )
    |> Repo.update_all(set: [last_read_at: timestamp])
  end

  defp room_members_summary(room_id) do
    from(rm in RoomMembership,
      join: u in assoc(rm, :user),
      where: rm.room_id == ^room_id,
      select: %{id: u.id, username: u.username}
    )
    |> Repo.all()
  end

  defp latest_message_timestamps([]), do: %{}

  defp latest_message_timestamps(room_ids) do
    from(m in Message,
      where: m.room_id in ^room_ids,
      group_by: m.room_id,
      select: {m.room_id, type(max(m.inserted_at), :utc_datetime_usec)}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp dm_peers([], _user_id), do: %{}

  defp dm_peers(dm_room_ids, user_id) do
    from(rm in RoomMembership,
      join: u in assoc(rm, :user),
      where: rm.room_id in ^dm_room_ids and rm.user_id != ^user_id,
      select: {rm.room_id, u}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp find_channel(room_id_or_name) when is_binary(room_id_or_name) do
    case cast_uuid(room_id_or_name) do
      {:ok, uuid} ->
        Repo.get(Room, uuid)

      :error ->
        slug = Room.normalize_channel_name(room_id_or_name)

        from(r in Room,
          where: r.name == ^slug and r.kind in [:public, :private]
        )
        |> Repo.one()
    end
  end

  defp find_channel(_), do: nil

  defp find_user_by_handle(raw) when is_binary(raw) do
    normalized =
      raw
      |> String.trim()
      |> String.trim_leading("@")
      |> User.normalize_username()

    case Repo.get_by(User, username: normalized) do
      %User{} = user -> user
      nil -> {:error, :user_not_found}
    end
  end

  defp find_user_by_handle(_), do: {:error, :user_not_found}

  defp ensure_channel_invitable(%Room{kind: kind}) when kind in [:public, :private], do: :ok
  defp ensure_channel_invitable(%Room{kind: :dm}), do: {:error, :dm_not_invitable}

  defp cast_uuid(id), do: UUID.cast(id)

  defp cast_uuid_or_not_found(id) do
    case cast_uuid(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp valid_uuid_or_nil(id) do
    case cast_uuid(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp sidebar_label(%Room{kind: :dm}, %User{username: username}), do: "@#{username}"
  defp sidebar_label(%Room{kind: :dm}, nil), do: "@dm"
  defp sidebar_label(%Room{name: name}, _peer), do: "##{name}"

  defp sidebar_sort_key(%{kind: :dm, label: label}), do: {3, label}
  defp sidebar_sort_key(%{name: "general"}), do: {0, "general"}
  defp sidebar_sort_key(%{name: "random"}), do: {1, "random"}
  defp sidebar_sort_key(%{name: name}), do: {2, name}

  defp normalize_opts(opts) do
    if Keyword.keyword?(opts), do: opts, else: []
  end

  defp normalize_limit(limit, _default, max_limit) when is_integer(limit) do
    limit |> max(1) |> min(max_limit)
  end

  defp normalize_limit(_invalid, default, _max_limit), do: default

  defp max_datetime(dt, nil), do: dt

  defp max_datetime(dt_a, dt_b) do
    if DateTime.compare(dt_a, dt_b) == :lt, do: dt_b, else: dt_a
  end
end
