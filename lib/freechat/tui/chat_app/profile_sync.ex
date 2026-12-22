defmodule Freechat.TUI.ChatApp.ProfileSync do
  @moduledoc """
  Bounded user-profile version tracking, staleness/deduplication guards, and
  conflict-free state patching for `Freechat.TUI.ChatApp`.
  """

  alias Freechat.Accounts.{Scope, User}
  alias Freechat.Chat
  alias Freechat.Chat.Message
  alias Freechat.TUI.ChatApp.Notifications
  alias FreechatWeb.Presence

  @default_max_entries 500

  @doc """
  Builds the initial `%{user_id => snapshot}` version map for a mounted session.
  """
  def initial_versions(current_user, rooms, members, messages) do
    %{}
    |> seed_user_version(current_user)
    |> seed_rooms_map(rooms)
    |> seed_members_map(members)
    |> seed_messages_map(messages)
  end

  @doc """
  Collects user IDs referenced by active TUI state that must stay pinned during pruning.
  """
  @spec pinned_user_ids(map()) :: MapSet.t()
  def pinned_user_ids(state) do
    MapSet.new()
    |> maybe_put_user_id(Map.get(state, :user))
    |> put_rooms_peer_ids(Map.get(state, :rooms) || [])
    |> put_member_user_ids(Map.get(state, :room_members) || [])
    |> put_online_user_ids(Map.get(state, :online_users) || [])
    |> put_messages_user_ids(Map.get(state, :messages) || [])
    |> maybe_put_reply_author_id(Map.get(state, :reply_to))
  end

  @doc """
  Prunes `versions` to at most `max_entries`, always retaining `pinned_ids` and
  keeping the most recently updated remaining entries.
  """
  @spec prune_versions(map(), MapSet.t(), non_neg_integer()) :: map()
  def prune_versions(versions, pinned_ids, max_entries \\ @default_max_entries) do
    if map_size(versions) <= max_entries do
      versions
    else
      {pinned, unpinned} =
        Enum.split_with(versions, fn {id, _snap} -> MapSet.member?(pinned_ids, id) end)

      remaining_slots = max(0, max_entries - length(pinned))

      kept_unpinned =
        unpinned
        |> Enum.sort(&newer_snapshot?/2)
        |> Enum.take(remaining_slots)

      Map.new(pinned ++ kept_unpinned)
    end
  end

  @doc """
  Preserves private fields from `current` when a scrubbed public profile payload
  (`hashed_password: nil`) arrives for the same user.
  """
  @spec preserve_own_private_fields(term(), term()) :: term()
  def preserve_own_private_fields(
        %User{id: id, hashed_password: nil} = updated,
        %User{id: id} = current
      ) do
    %{
      updated
      | hashed_password: current.hashed_password,
        ssh_password_enabled: current.ssh_password_enabled,
        ssh_bell_mode: current.ssh_bell_mode
    }
  end

  def preserve_own_private_fields(updated, _current), do: updated

  @doc """
  Seeds profile versions from sidebar `rooms` and prunes the map.
  """
  def seed_rooms(state, rooms, max_entries \\ @default_max_entries) do
    versions =
      state.user_profile_versions
      |> seed_rooms_map(rooms)
      |> prune_versions(pinned_user_ids(state), max_entries)

    %{state | user_profile_versions: versions}
  end

  @doc """
  Seeds profile versions from room `members` and prunes the map.
  """
  def seed_members(state, members, max_entries \\ @default_max_entries) do
    versions =
      state.user_profile_versions
      |> seed_members_map(members)
      |> prune_versions(pinned_user_ids(state), max_entries)

    %{state | user_profile_versions: versions}
  end

  @doc """
  Seeds profile versions from `messages` (and their reply authors) and prunes the map.
  """
  def seed_messages(state, messages, max_entries \\ @default_max_entries) do
    versions =
      state.user_profile_versions
      |> seed_messages_map(messages)
      |> prune_versions(pinned_user_ids(state), max_entries)

    %{state | user_profile_versions: versions}
  end

  @doc """
  Seeds profile versions from a single `message` (and its reply author) and prunes the map.
  """
  def seed_message(state, message, max_entries \\ @default_max_entries) do
    versions =
      state.user_profile_versions
      |> seed_message_map(message)
      |> prune_versions(pinned_user_ids(state), max_entries)

    %{state | user_profile_versions: versions}
  end

  @doc """
  Records an applied user profile snapshot in `state.user_profile_versions` and prunes it.
  """
  def record_applied(state, user, max_entries \\ @default_max_entries)

  def record_applied(state, %User{id: id, updated_at: %DateTime{}} = user, max_entries)
      when is_binary(id) do
    versions =
      state.user_profile_versions
      |> Map.put(id, profile_snapshot(user))
      |> prune_versions(pinned_user_ids(state), max_entries)

    %{state | user_profile_versions: versions}
  end

  def record_applied(state, _user, _max_entries), do: state

  @doc """
  Applies a live profile update unless it is stale or a duplicate echo.
  """
  def apply_update(state, %User{} = updated) do
    updated = preserve_own_private_fields(updated, state.user)

    cond do
      stale_profile_update?(updated, state) ->
        state

      duplicate_profile_update?(updated, state) ->
        state

      true ->
        do_apply_update(state, updated)
    end
  end

  defp do_apply_update(state, %User{} = updated) do
    state = maybe_update_self_user(state, updated)
    messages = Enum.map(state.messages, &refresh_message_user(&1, updated))
    members = Enum.map(state.room_members, &refresh_member_user(&1, updated))
    online = Enum.map(state.online_users, &refresh_online_user(&1, updated))
    reply_to = refresh_reply_author(state.reply_to, updated)
    rooms = maybe_refresh_dm_rooms(state, updated)

    state
    |> Notifications.put_rooms(rooms)
    |> Map.merge(%{
      messages: messages,
      room_members: members,
      online_users: online,
      reply_to: reply_to
    })
    |> record_applied(updated)
    |> Notifications.maybe_emit_osc_title()
  end

  defp maybe_update_self_user(state, %User{id: id} = updated) when id == state.user.id do
    profile_changed? =
      updated.display_name != state.user.display_name or updated.status != state.user.status

    if profile_changed? do
      _ = Presence.update_session(self(), updated, :ssh)
    end

    new_bell_mode = updated.ssh_bell_mode || state.bell_mode

    activity_bell_ts =
      if new_bell_mode != state.bell_mode, do: %{}, else: state.activity_bell_ts

    %{
      state
      | user: updated,
        scope: Scope.for_user(updated),
        bell_mode: new_bell_mode,
        activity_bell_ts: activity_bell_ts
    }
  end

  defp maybe_update_self_user(state, _updated), do: state

  defp refresh_message_user(%Message{} = msg, %User{id: uid} = updated) do
    msg = if msg.user_id == uid, do: %{msg | user: updated}, else: msg

    case msg.reply_to do
      %Message{user_id: ^uid} = parent -> %{msg | reply_to: %{parent | user: updated}}
      _ -> msg
    end
  end

  defp refresh_member_user(%{user: %User{id: uid}} = entry, %User{id: uid} = updated) do
    %{entry | user: updated}
  end

  defp refresh_member_user(entry, _updated), do: entry

  defp refresh_online_user(%{user_id: uid} = entry, %User{id: uid} = updated) do
    %{entry | display_name: updated.display_name, status: updated.status}
  end

  defp refresh_online_user(entry, _updated), do: entry

  defp refresh_reply_author(%{author_id: uid} = reply, %User{id: uid} = updated) do
    %{reply | author: updated.username}
  end

  defp refresh_reply_author(reply, _updated), do: reply

  defp maybe_refresh_dm_rooms(state, %User{id: uid}) do
    if Enum.any?(state.rooms, &match?(%{peer_user: %{id: ^uid}}, &1)) do
      Chat.list_sidebar_rooms(state.scope)
    else
      state.rooms
    end
  end

  defp maybe_put_user_id(set, %User{id: id}) when is_binary(id), do: MapSet.put(set, id)
  defp maybe_put_user_id(set, _user), do: set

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
      _entry, acc -> acc
    end)
  end

  defp put_messages_user_ids(set, messages) do
    Enum.reduce(messages, set, fn
      %Message{} = msg, acc ->
        reply_user =
          case msg.reply_to do
            %Message{user: %User{} = user} -> user
            _ -> nil
          end

        acc
        |> maybe_put_user_id(msg.user)
        |> maybe_put_user_id(reply_user)

      _msg, acc ->
        acc
    end)
  end

  defp maybe_put_reply_author_id(set, %{author_id: id}) when is_binary(id),
    do: MapSet.put(set, id)

  defp maybe_put_reply_author_id(set, _reply), do: set

  defp newer_snapshot?(
         {id_a, %{updated_at: %DateTime{} = ts_a}},
         {id_b, %{updated_at: %DateTime{} = ts_b}}
       ) do
    case DateTime.compare(ts_a, ts_b) do
      :gt -> true
      :lt -> false
      :eq -> id_a >= id_b
    end
  end

  defp newer_snapshot?({_id_a, %{updated_at: %DateTime{}}}, _b), do: true
  defp newer_snapshot?(_a, {_id_b, %{updated_at: %DateTime{}}}), do: false
  defp newer_snapshot?({id_a, _}, {id_b, _}), do: id_a >= id_b

  defp seed_rooms_map(versions, rooms) do
    Enum.reduce(rooms, versions, fn entry, acc ->
      seed_user_version(acc, Map.get(entry, :peer_user))
    end)
  end

  defp seed_members_map(versions, members) do
    Enum.reduce(members, versions, fn entry, acc ->
      seed_user_version(acc, Map.get(entry, :user))
    end)
  end

  defp seed_messages_map(versions, messages) do
    Enum.reduce(messages, versions, &seed_message_map(&2, &1))
  end

  defp seed_message_map(versions, %Message{} = message) do
    reply_user =
      case message.reply_to do
        %Message{user: %User{} = user} -> user
        _ -> nil
      end

    versions
    |> seed_user_version(message.user)
    |> seed_user_version(reply_user)
  end

  defp seed_message_map(versions, _message), do: versions

  defp seed_user_version(versions, %User{id: id, updated_at: %DateTime{} = dt} = user)
       when is_binary(id) do
    snap = profile_snapshot(user)

    Map.update(versions, id, snap, fn existing ->
      if DateTime.compare(dt, existing.updated_at) == :gt, do: snap, else: existing
    end)
  end

  defp seed_user_version(versions, _user), do: versions

  defp profile_snapshot(%User{} = user) do
    %{
      updated_at: user.updated_at,
      display_name: user.display_name,
      status: user.status,
      ssh_bell_mode: user.ssh_bell_mode
    }
  end

  defp stale_profile_update?(%User{id: id, updated_at: %DateTime{} = incoming}, state) do
    stale_vs_tracked? =
      case Map.get(state.user_profile_versions, id) do
        %{updated_at: %DateTime{} = tracked} -> DateTime.compare(incoming, tracked) == :lt
        _ -> false
      end

    stale_vs_self? =
      id == state.user.id and match?(%DateTime{}, state.user.updated_at) and
        DateTime.compare(incoming, state.user.updated_at) == :lt

    stale_vs_tracked? or stale_vs_self?
  end

  defp stale_profile_update?(_updated, _state), do: false

  defp duplicate_profile_update?(%User{id: id} = updated, %{user: %User{id: id} = current}) do
    updated.display_name == current.display_name and
      updated.status == current.status and
      updated.ssh_bell_mode == current.ssh_bell_mode and
      same_optional_timestamp?(updated.updated_at, current.updated_at)
  end

  defp duplicate_profile_update?(%User{id: id} = updated, state) do
    case Map.get(state.user_profile_versions, id) do
      %{updated_at: tracked_at, display_name: dn, status: st} ->
        same_optional_timestamp?(updated.updated_at, tracked_at) and
          updated.display_name == dn and
          updated.status == st

      _ ->
        false
    end
  end

  defp same_optional_timestamp?(%DateTime{} = a, %DateTime{} = b),
    do: DateTime.compare(a, b) == :eq

  defp same_optional_timestamp?(nil, nil), do: true
  defp same_optional_timestamp?(_a, _b), do: false
end
