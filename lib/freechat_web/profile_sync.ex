defmodule FreechatWeb.ProfileSync do
  @moduledoc """
  Bounded user-profile version tracking and conflict-free LiveView assign patching.

  Prevents stale profile broadcasts from overwriting newer state while keeping
  `:user_profile_versions` bounded by retaining pinned active-context users plus
  the most recently updated remaining entries.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Freechat.Accounts.User
  alias Freechat.Chat.Message
  alias FreechatWeb.Presence

  @default_max_entries 500

  @doc """
  Returns true when `incoming`'s `updated_at` timestamp is strictly older than `current`'s.
  """
  @spec stale_user_update?(term(), term()) :: boolean()
  def stale_user_update?(%User{updated_at: incoming}, %User{updated_at: current})
      when not is_nil(incoming) and not is_nil(current) do
    DateTime.compare(incoming, current) == :lt
  end

  def stale_user_update?(_incoming, _current), do: false

  @doc """
  Builds the initial `%{user_id => updated_at}` version map from `current_user` and `rooms`.
  """
  @spec initial_versions(User.t() | nil, [map()]) :: %{optional(binary()) => DateTime.t()}
  def initial_versions(current_user, rooms) do
    %{}
    |> track_user_version(current_user)
    |> track_rooms_versions(rooms)
  end

  @doc """
  Prunes `versions` to at most `max_entries` while always retaining every ID in `pinned_ids`.
  When pruning is needed, keeps the most recently updated non-pinned entries.
  """
  @spec prune_versions(map(), MapSet.t(), non_neg_integer()) :: map()
  def prune_versions(versions, pinned_ids, max_entries \\ @default_max_entries) do
    if map_size(versions) <= max_entries do
      versions
    else
      {pinned, unpinned} =
        Enum.split_with(versions, fn {id, _ts} -> MapSet.member?(pinned_ids, id) end)

      remaining_slots = max(0, max_entries - length(pinned))

      kept_unpinned =
        unpinned
        |> Enum.sort(&newer_entry?/2)
        |> Enum.take(remaining_slots)

      Map.new(pinned ++ kept_unpinned)
    end
  end

  @doc """
  Collects active user IDs that must remain pinned in `:user_profile_versions`.
  """
  @spec pinned_user_ids(map()) :: MapSet.t()
  def pinned_user_ids(assigns) do
    MapSet.new()
    |> maybe_put_user_id(Map.get(assigns, :current_user))
    |> put_rooms_peer_ids(Map.get(assigns, :rooms) || [])
    |> put_member_user_ids(Map.get(assigns, :room_members) || [])
    |> put_online_user_ids(Map.get(assigns, :online_users) || [])
    |> maybe_put_message_user_id(Map.get(assigns, :replying_to))
    |> maybe_put_message_user_id(Map.get(assigns, :editing_message))
  end

  @doc """
  Returns true when `user_id` is currently referenced by any room, member,
  presence entry, or active composer target in `assigns`.
  """
  @spec user_referenced?(map(), binary()) :: boolean()
  def user_referenced?(assigns, user_id) when is_binary(user_id) do
    rooms_reference_user?(Map.get(assigns, :rooms) || [], user_id) or
      members_reference_user?(Map.get(assigns, :room_members) || [], user_id) or
      online_users_reference?(Map.get(assigns, :online_users) || [], user_id) or
      message_references_user?(Map.get(assigns, :replying_to), user_id) or
      message_references_user?(Map.get(assigns, :editing_message), user_id)
  end

  @doc """
  Merges profile versions from `rooms` and `room_members` and prunes the map.
  """
  def merge_rooms_and_members(socket, rooms, room_members, max_entries \\ @default_max_entries) do
    versions =
      socket.assigns.user_profile_versions
      |> track_rooms_versions(rooms)
      |> track_members_versions(room_members)
      |> prune_versions(pinned_user_ids(socket.assigns), max_entries)

    assign(socket, :user_profile_versions, versions)
  end

  @doc """
  Merges profile versions from a list of messages and prunes the map.
  """
  def merge_messages(socket, messages, max_entries \\ @default_max_entries) do
    versions =
      socket.assigns.user_profile_versions
      |> track_messages_versions(messages)
      |> prune_versions(pinned_user_ids(socket.assigns), max_entries)

    assign(socket, :user_profile_versions, versions)
  end

  @doc """
  Merges profile versions from a single message (and its reply author) and prunes the map.
  """
  def merge_message(socket, message, max_entries \\ @default_max_entries) do
    versions =
      socket.assigns.user_profile_versions
      |> track_message_versions(message)
      |> prune_versions(pinned_user_ids(socket.assigns), max_entries)

    assign(socket, :user_profile_versions, versions)
  end

  @doc """
  Records a user's `updated_at` timestamp in `:user_profile_versions` and prunes the map.
  """
  def put_version(socket, user, max_entries \\ @default_max_entries) do
    versions =
      socket.assigns.user_profile_versions
      |> track_user_version(user)
      |> prune_versions(pinned_user_ids(socket.assigns), max_entries)

    assign(socket, :user_profile_versions, versions)
  end

  @doc """
  Preserves private fields from `current` when a scrubbed public profile
  payload (`hashed_password: nil`) arrives for the same user.
  """
  @spec preserve_own_private_fields(term(), term()) :: term()
  def preserve_own_private_fields(%User{hashed_password: nil} = updated, %User{} = current) do
    %{
      updated
      | hashed_password: current.hashed_password,
        ssh_password_enabled: current.ssh_password_enabled,
        ssh_bell_mode: current.ssh_bell_mode
    }
  end

  def preserve_own_private_fields(updated, _current), do: updated

  @doc """
  Applies a profile update for the current user unless stale, refreshing presence
  when connected and invoking `patch_fn.(socket, updated_user)`.
  """
  def handle_own_update(socket, updated_user, connected?, patch_fn) do
    current_user = socket.assigns.current_user
    updated_user = preserve_own_private_fields(updated_user, current_user)

    cond do
      stale_user_update?(updated_user, current_user) or
          stale_against_version?(updated_user, socket.assigns.user_profile_versions) ->
        socket

      updated_user == current_user ->
        put_version(socket, updated_user)

      true ->
        if connected? do
          _ = Presence.update_session(self(), updated_user, :web)
        end

        scope = %{socket.assigns.current_scope | user: updated_user}

        socket
        |> assign(:current_user, updated_user)
        |> assign(:current_scope, scope)
        |> put_version(updated_user)
        |> patch_fn.(updated_user)
    end
  end

  @doc """
  Applies a profile update for another user unless stale. Always records the
  bounded version entry, and invokes `patch_fn.(socket, updated_user)` only when
  that user is currently referenced by the socket's active assigns.
  """
  def handle_other_update(socket, updated_user, patch_fn) do
    if stale_against_version?(updated_user, socket.assigns.user_profile_versions) do
      socket
    else
      socket = put_version(socket, updated_user)

      if user_referenced?(socket.assigns, updated_user.id) do
        patch_fn.(socket, updated_user)
      else
        socket
      end
    end
  end

  @doc """
  Updates matching DM `peer_user` entries in `rooms` when not stale.
  """
  def patch_rooms_peer_user(rooms, updated_user) do
    Enum.map(rooms, fn
      %{peer_user: %User{id: id} = peer} = entry when id == updated_user.id ->
        if stale_user_update?(updated_user, peer),
          do: entry,
          else: %{entry | peer_user: updated_user}

      entry ->
        entry
    end)
  end

  @doc """
  Updates matching `user` entries in `members` when not stale.
  """
  def patch_room_members(members, updated_user) do
    Enum.map(members, fn
      %{user: %User{id: id} = member} = entry when id == updated_user.id ->
        if stale_user_update?(updated_user, member),
          do: entry,
          else: %{entry | user: updated_user}

      entry ->
        entry
    end)
  end

  @doc """
  Updates display metadata for matching entries in `online_users`.
  """
  def patch_online_users(online_users, updated_user) do
    Enum.map(online_users, fn
      %{user_id: id} = entry when id == updated_user.id ->
        %{entry | display_name: updated_user.display_name, status: updated_user.status}

      entry ->
        entry
    end)
  end

  @doc """
  Updates `message.user` and `message.reply_to.user` when matching `updated_user` and not stale.
  """
  def patch_message_user(%Message{} = message, %User{} = updated_user) do
    message
    |> patch_direct_author(updated_user)
    |> patch_reply_author(updated_user)
  end

  def patch_message_user(message, _updated_user), do: message

  defp patch_direct_author(
         %Message{user: %User{id: id} = author} = message,
         %User{id: id} = updated
       ) do
    if stale_user_update?(updated, author), do: message, else: %{message | user: updated}
  end

  defp patch_direct_author(message, _updated), do: message

  defp patch_reply_author(
         %Message{reply_to: %Message{user: %User{id: id} = author} = reply} = message,
         %User{id: id} = updated
       ) do
    if stale_user_update?(updated, author) do
      message
    else
      %{message | reply_to: %{reply | user: updated}}
    end
  end

  defp patch_reply_author(message, _updated), do: message

  defp newer_entry?({id_a, ts_a}, {id_b, ts_b}) do
    case DateTime.compare(ts_a, ts_b) do
      :gt -> true
      :lt -> false
      :eq -> id_a >= id_b
    end
  end

  defp maybe_put_user_id(set, %User{id: id}) when is_binary(id), do: MapSet.put(set, id)
  defp maybe_put_user_id(set, _), do: set

  defp put_rooms_peer_ids(set, rooms) do
    Enum.reduce(rooms, set, fn entry, acc ->
      maybe_put_user_id(acc, Map.get(entry, :peer_user))
    end)
  end

  defp put_member_user_ids(set, members) do
    Enum.reduce(members, set, fn entry, acc ->
      maybe_put_user_id(acc, Map.get(entry, :user))
    end)
  end

  defp put_online_user_ids(set, online_users) do
    Enum.reduce(online_users, set, fn
      %{user_id: id}, acc when is_binary(id) -> MapSet.put(acc, id)
      _, acc -> acc
    end)
  end

  defp maybe_put_message_user_id(set, %Message{} = message) do
    reply_user =
      case message.reply_to do
        %Message{user: %User{} = user} -> user
        _ -> nil
      end

    set
    |> maybe_put_user_id(message.user)
    |> maybe_put_user_id(reply_user)
  end

  defp maybe_put_message_user_id(set, _), do: set

  defp rooms_reference_user?(rooms, user_id) do
    Enum.any?(rooms, fn
      %{peer_user: %User{id: ^user_id}} -> true
      _ -> false
    end)
  end

  defp members_reference_user?(members, user_id) do
    Enum.any?(members, fn
      %{user: %User{id: ^user_id}} -> true
      _ -> false
    end)
  end

  defp online_users_reference?(online_users, user_id) do
    Enum.any?(online_users, fn
      %{user_id: ^user_id} -> true
      _ -> false
    end)
  end

  defp message_references_user?(%Message{user: %User{id: user_id}}, user_id), do: true

  defp message_references_user?(%Message{reply_to: %Message{user: %User{id: user_id}}}, user_id),
    do: true

  defp message_references_user?(_, _), do: false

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
end
