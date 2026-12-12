defmodule Freechat.Chat.Queries do
  @moduledoc """
  Database query layer for `Freechat.Chat`, executed via `Freechat.DB`.
  """

  import Ecto.Query

  alias Freechat.Accounts.User
  alias Freechat.Chat.{Mentions, Message, Room, RoomMembership}
  alias Freechat.Repo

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

  @spec ensure_user_default_memberships(binary()) :: :ok
  def ensure_user_default_memberships(user_id) do
    rooms = ensure_default_rooms!()
    now = DateTime.utc_now()

    Enum.each(rooms, fn room ->
      %RoomMembership{}
      |> RoomMembership.changeset(%{
        room_id: room.id,
        user_id: user_id,
        role: :member,
        last_read_at: now
      })
      |> Repo.insert(on_conflict: :nothing)
    end)

    :ok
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
    mentions_by_room = unread_mention_counts(user_id, room_ids)

    memberships
    |> Enum.map(fn membership ->
      room = membership.room
      peer = Map.get(peers_by_room, room.id)
      latest_at = Map.get(latest_by_room, room.id)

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
        unread?: unread?(latest_at, membership.last_read_at),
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
    with {:ok, valid_room_id} <- cast_uuid(room_id),
         %Room{} = room <- Repo.get(Room, valid_room_id),
         %RoomMembership{} <- Repo.get_by(RoomMembership, room_id: room.id, user_id: user_id) do
      {:ok, room}
    else
      :error -> {:error, :not_found}
      nil -> {:error, :unauthorized}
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
    with {:ok, _room} <- get_member_room(user_id, room_id) do
      members =
        from(rm in RoomMembership,
          join: u in assoc(rm, :user),
          where: rm.room_id == ^room_id,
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
    end
  end

  @spec leave_room(binary(), binary()) ::
          :ok
          | {:error, :not_found | :unauthorized | :cannot_leave_general | :cannot_leave_dm}
  def leave_room(user_id, room_id) do
    with {:ok, room} <- get_member_room(user_id, room_id),
         :ok <- ensure_leavable_room(room) do
      Repo.transaction(fn ->
        membership = Repo.get_by!(RoomMembership, room_id: room.id, user_id: user_id)
        Repo.delete!(membership)
        maybe_promote_next_owner(room.id, membership.role)
        :ok
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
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

        Repo.transaction(fn ->
          room = find_or_insert_dm_room!(dm_key, requester_id)
          insert_membership!(room.id, requester_id, :member)
          insert_membership!(room.id, target.id, :member)
          {room, target}
        end)
        |> case do
          {:ok, {room, target_user}} -> {:ok, room, target_user}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @spec update_room_topic(binary(), binary(), String.t() | nil) ::
          {:ok, Room.t()} | {:error, :not_found | :unauthorized | Ecto.Changeset.t()}
  def update_room_topic(user_id, room_id, topic) do
    with {:ok, room} <- get_member_room(user_id, room_id) do
      room
      |> Room.topic_changeset(%{topic: topic})
      |> Repo.update()
    end
  end

  @spec list_messages(binary(), binary(), keyword()) ::
          {:ok, [Message.t()]} | {:error, :not_found | :unauthorized}
  def list_messages(user_id, room_id, opts \\ []) do
    with {:ok, page} <- list_messages_page(user_id, room_id, opts) do
      {:ok, page.messages}
    end
  end

  @spec list_messages_page(binary(), binary(), keyword()) ::
          {:ok, %{messages: [Message.t()], has_more?: boolean()}}
          | {:error, :not_found | :unauthorized}
  def list_messages_page(user_id, room_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 50) |> max(1)
    before_id = Keyword.get(opts, :before_id)

    with {:ok, _room} <- get_member_room(user_id, room_id) do
      base_query =
        from(m in Message,
          where: m.room_id == ^room_id,
          order_by: [desc: m.inserted_at, desc: m.id],
          limit: ^(limit + 1),
          preload: [:user]
        )

      query = apply_before_cursor(base_query, room_id, before_id)
      rows = Repo.all(query)
      has_more? = length(rows) > limit
      messages = rows |> Enum.take(limit) |> Enum.reverse()

      {:ok, %{messages: messages, has_more?: has_more?}}
    end
  end

  @spec search_messages(binary(), String.t(), keyword()) :: [map()]
  def search_messages(user_id, raw_query, opts \\ []) do
    case build_fts_query(raw_query) do
      nil ->
        []

      fts_match ->
        limit = opts |> Keyword.get(:limit, 25) |> min(100) |> max(1)
        room_filter = opts |> Keyword.get(:room_id) |> valid_uuid_or_nil()
        execute_fts_search(user_id, fts_match, room_filter, limit)
    end
  end

  @spec send_message(binary(), binary(), String.t(), Message.origin()) ::
          {:ok, Message.t(), [binary()]}
          | {:error, :not_found | :unauthorized | Ecto.Changeset.t()}
  def send_message(user_id, room_id, body, origin) do
    with {:ok, _room} <- get_member_room(user_id, room_id) do
      Repo.transaction(fn ->
        changeset =
          Message.changeset(%Message{}, %{
            room_id: room_id,
            user_id: user_id,
            body: body,
            origin: origin
          })

        case Repo.insert(changeset) do
          {:ok, message} ->
            touch_last_read(room_id, user_id, message.inserted_at)
            loaded = Repo.preload(message, :user)
            member_ids = room_member_ids(room_id)
            {loaded, member_ids}

          {:error, failed_changeset} ->
            Repo.rollback(failed_changeset)
        end
      end)
      |> case do
        {:ok, {message, member_ids}} -> {:ok, message, member_ids}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @spec edit_message(binary(), binary(), String.t()) ::
          {:ok, Message.t()}
          | {:error, :not_found | :unauthorized | :forbidden | Ecto.Changeset.t()}
  def edit_message(user_id, message_id, new_body) do
    with {:ok, valid_id} <- cast_uuid(message_id),
         %Message{} = message <- Repo.get(Message, valid_id),
         {:ok, _room} <- get_member_room(user_id, message.room_id),
         :ok <- ensure_author(message, user_id) do
      case message |> Message.edit_changeset(%{body: new_body}) |> Repo.update() do
        {:ok, updated} -> {:ok, Repo.preload(updated, :user)}
        {:error, changeset} -> {:error, changeset}
      end
    else
      :error -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec delete_message(binary(), binary()) ::
          {:ok, %{id: binary(), room_id: binary()}}
          | {:error, :not_found | :unauthorized | :forbidden}
  def delete_message(user_id, message_id) do
    with {:ok, valid_id} <- cast_uuid(message_id),
         %Message{} = message <- Repo.get(Message, valid_id),
         %RoomMembership{} = membership <-
           Repo.get_by(RoomMembership, room_id: message.room_id, user_id: user_id),
         :ok <- ensure_deletable(message, membership) do
      {:ok, deleted} = Repo.delete(message)
      {:ok, %{id: deleted.id, room_id: deleted.room_id}}
    else
      :error -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec mark_room_read(binary(), binary()) :: :ok | {:error, :not_found | :unauthorized}
  def mark_room_read(user_id, room_id) do
    with {:ok, _room} <- get_member_room(user_id, room_id) do
      latest =
        from(m in Message,
          where: m.room_id == ^room_id,
          select: type(max(m.inserted_at), :utc_datetime_usec)
        )
        |> Repo.one()

      now = DateTime.utc_now()
      read_at = max_datetime(now, latest)
      touch_last_read(room_id, user_id, read_at)
      :ok
    end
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
        preload: [:user, :room]
      )
      |> Repo.all()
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
    tokens =
      ~r/[[:alnum:]_]+/u
      |> Regex.scan(raw_query)
      |> List.flatten()
      |> Enum.take(10)

    case tokens do
      [] -> nil
      list -> Enum.map_join(list, " AND ", fn tok -> ~s("#{tok}"*) end)
    end
  end

  defp build_fts_query(_), do: nil

  defp apply_before_cursor(query, _room_id, nil), do: query

  defp apply_before_cursor(query, room_id, before_id) do
    with {:ok, valid_id} <- cast_uuid(before_id),
         %Message{} = cursor <- Repo.get_by(Message, id: valid_id, room_id: room_id) do
      from(m in query,
        where:
          m.inserted_at < ^cursor.inserted_at or
            (m.inserted_at == ^cursor.inserted_at and m.id < ^cursor.id)
      )
    else
      _ -> query
    end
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

  defp insert_membership!(room_id, user_id, role) do
    now = DateTime.utc_now()

    %RoomMembership{}
    |> RoomMembership.changeset(%{
      room_id: room_id,
      user_id: user_id,
      role: role,
      last_read_at: now
    })
    |> Repo.insert!(on_conflict: :nothing)
  end

  defp touch_last_read(room_id, user_id, timestamp) do
    from(rm in RoomMembership,
      where: rm.room_id == ^room_id and rm.user_id == ^user_id
    )
    |> Repo.update_all(set: [last_read_at: timestamp])
  end

  defp room_member_ids(room_id) do
    from(rm in RoomMembership,
      where: rm.room_id == ^room_id,
      select: rm.user_id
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
    case Ecto.UUID.cast(room_id_or_name) do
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

  defp cast_uuid(id) when is_binary(id), do: Ecto.UUID.cast(id)
  defp cast_uuid(_), do: :error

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

  defp unread?(nil, _last_read_at), do: false
  defp unread?(_latest_at, nil), do: true

  defp unread?(latest_at, last_read_at) do
    DateTime.compare(latest_at, last_read_at) == :gt
  end

  defp max_datetime(dt, nil), do: dt

  defp max_datetime(dt_a, dt_b) do
    if DateTime.compare(dt_a, dt_b) == :lt, do: dt_b, else: dt_a
  end
end
