defmodule Freechat.Accounts.Queries do
  @moduledoc """
  Database query layer for `Freechat.Accounts`, executed via `Freechat.DB`.
  """

  import Ecto.Query

  alias Freechat.Accounts.{User, UserSSHKey, UserToken}
  alias Freechat.Chat.{Room, RoomMembership}
  alias Freechat.{Repo, UUID}

  @default_channel_names ["general", "random"]

  @spec get_user(term()) :: User.t() | nil
  def get_user(id) do
    case UUID.cast(id) do
      {:ok, valid_id} -> Repo.get(User, valid_id)
      :error -> nil
    end
  end

  @spec get_user!(term()) :: User.t()
  def get_user!(id) do
    case UUID.cast(id) do
      {:ok, valid_id} -> Repo.get!(User, valid_id)
      :error -> raise Ecto.NoResultsError, queryable: User
    end
  end

  @spec get_user_by_username(String.t()) :: User.t() | nil
  def get_user_by_username(username) when is_binary(username) do
    normalized = User.normalize_username(username)

    if normalized == "" do
      nil
    else
      Repo.get_by(User, username: normalized)
    end
  end

  @spec register_user(map()) :: {:ok, User.t(), [binary()]} | {:error, Ecto.Changeset.t()}
  def register_user(attrs) do
    changeset = User.registration_changeset(%User{}, attrs)

    if changeset.valid? do
      insert_registered_user(changeset)
    else
      {:error, %{changeset | action: :insert}}
    end
  end

  defp insert_registered_user(changeset) do
    Repo.transaction(fn -> do_insert_registered_user(changeset) end, mode: :immediate)
    |> case do
      {:ok, {user, joined_room_ids}} -> {:ok, user, joined_room_ids}
      {:error, failed_changeset} -> {:error, failed_changeset}
    end
  end

  defp do_insert_registered_user(changeset) do
    case Repo.insert(changeset) do
      {:ok, user} -> {user, join_default_rooms(user.id)}
      {:error, failed_changeset} -> Repo.rollback(failed_changeset)
    end
  end

  @spec update_user_password(User.t(), String.t(), map()) ::
          {:ok, User.t(), [binary()]} | {:error, Ecto.Changeset.t()}
  def update_user_password(%User{} = user, current_password, attrs) do
    verified_changeset =
      user
      |> User.password_changeset(attrs, hash_password: false)
      |> User.validate_current_password(current_password)

    if verified_changeset.valid? do
      persist_password_update(User.password_changeset(user, attrs))
    else
      {:error, %{verified_changeset | action: :update}}
    end
  end

  defp persist_password_update(changeset) do
    Repo.transaction(fn -> do_persist_password_update(changeset) end, mode: :immediate)
    |> case do
      {:ok, {updated_user, session_tokens}} -> {:ok, updated_user, session_tokens}
      {:error, failed_changeset} -> {:error, failed_changeset}
    end
  end

  defp do_persist_password_update(changeset) do
    case Repo.update(changeset) do
      {:ok, updated_user} ->
        session_tokens =
          from(t in UserToken,
            where: t.user_id == ^updated_user.id and t.context == "session",
            select: t.token
          )
          |> Repo.all()

        Repo.delete_all(from t in UserToken, where: t.user_id == ^updated_user.id)
        {updated_user, session_tokens}

      {:error, failed_changeset} ->
        Repo.rollback(failed_changeset)
    end
  end

  @spec insert_session_token(UserToken.t()) :: {:ok, UserToken.t()} | {:error, Ecto.Changeset.t()}
  def insert_session_token(%UserToken{} = user_token) do
    Repo.insert(user_token)
  end

  @spec get_user_by_session_token(binary()) :: User.t() | nil
  def get_user_by_session_token(token) when is_binary(token) do
    token
    |> UserToken.verify_session_token_query()
    |> Repo.one()
  end

  @spec delete_user_session_token(binary()) :: :ok
  def delete_user_session_token(token) when is_binary(token) do
    Repo.delete_all(from t in UserToken, where: t.token == ^token and t.context == "session")
    :ok
  end

  @spec list_user_ssh_keys(term()) :: [UserSSHKey.t()]
  def list_user_ssh_keys(user_id) do
    case UUID.cast(user_id) do
      {:ok, valid_user_id} ->
        from(k in UserSSHKey,
          where: k.user_id == ^valid_user_id,
          order_by: [desc: k.inserted_at]
        )
        |> Repo.all()

      :error ->
        []
    end
  end

  @spec create_user_ssh_key(binary(), map()) ::
          {:ok, UserSSHKey.t()} | {:error, Ecto.Changeset.t()}
  def create_user_ssh_key(user_id, attrs) do
    %UserSSHKey{user_id: user_id}
    |> UserSSHKey.changeset(attrs)
    |> Repo.insert()
  end

  @spec delete_user_ssh_key(term(), term()) ::
          {:ok, UserSSHKey.t()} | {:error, :not_found}
  def delete_user_ssh_key(user_id, key_id) do
    with {:ok, valid_user_id} <- UUID.cast(user_id),
         {:ok, valid_key_id} <- UUID.cast(key_id) do
      do_delete_user_ssh_key(valid_user_id, valid_key_id)
    else
      :error -> {:error, :not_found}
    end
  end

  defp do_delete_user_ssh_key(user_id, key_id) do
    Repo.transaction(
      fn ->
        case Repo.get_by(UserSSHKey, id: key_id, user_id: user_id) do
          nil ->
            Repo.rollback(:not_found)

          key ->
            {:ok, deleted} = Repo.delete(key)
            ensure_ssh_password_fallback(user_id)
            deleted
        end
      end,
      mode: :immediate
    )
  end

  @spec update_ssh_password_enabled(term(), boolean()) ::
          {:ok, User.t()} | {:error, :not_found | :requires_ssh_key | Ecto.Changeset.t()}
  def update_ssh_password_enabled(user_id, enabled?) when is_boolean(enabled?) do
    case UUID.cast(user_id) do
      {:ok, valid_user_id} ->
        Repo.transaction(
          fn ->
            case Repo.get(User, valid_user_id) do
              nil -> Repo.rollback(:not_found)
              %User{} = user -> do_update_ssh_password_enabled(user, enabled?)
            end
          end,
          mode: :immediate
        )

      :error ->
        {:error, :not_found}
    end
  end

  @spec update_user_profile(term(), map()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_user_profile(user_id, attrs) when is_map(attrs) do
    case UUID.cast(user_id) do
      {:ok, valid_user_id} ->
        case Repo.get(User, valid_user_id) do
          nil -> {:error, :not_found}
          %User{} = user -> user |> User.profile_changeset(attrs) |> Repo.update()
        end

      :error ->
        {:error, :not_found}
    end
  end

  @spec update_ssh_bell_mode(term(), term()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_ssh_bell_mode(user_id, mode) do
    case UUID.cast(user_id) do
      {:ok, valid_user_id} ->
        case Repo.get(User, valid_user_id) do
          nil ->
            {:error, :not_found}

          %User{} = user ->
            user |> User.preferences_changeset(%{ssh_bell_mode: mode}) |> Repo.update()
        end

      :error ->
        {:error, :not_found}
    end
  end

  defp do_update_ssh_password_enabled(user, false) do
    if ssh_key_count(user.id) == 0 do
      Repo.rollback(:requires_ssh_key)
    else
      apply_ssh_password_setting(user, false)
    end
  end

  defp do_update_ssh_password_enabled(user, true) do
    apply_ssh_password_setting(user, true)
  end

  defp apply_ssh_password_setting(user, enabled?) do
    case user
         |> User.ssh_settings_changeset(%{ssh_password_enabled: enabled?})
         |> Repo.update() do
      {:ok, updated_user} -> updated_user
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp ensure_ssh_password_fallback(user_id) do
    if ssh_key_count(user_id) == 0 do
      from(u in User, where: u.id == ^user_id and u.ssh_password_enabled == false)
      |> Repo.update_all(set: [ssh_password_enabled: true])
    end

    :ok
  end

  defp ssh_key_count(user_id) do
    from(k in UserSSHKey, where: k.user_id == ^user_id)
    |> Repo.aggregate(:count, :id)
  end

  @spec find_ssh_key_for_user(String.t(), String.t()) :: UserSSHKey.t() | nil
  def find_ssh_key_for_user(normalized_username, fingerprint) do
    from(k in UserSSHKey,
      join: u in assoc(k, :user),
      where: u.username == ^normalized_username and k.fingerprint == ^fingerprint
    )
    |> Repo.one()
  end

  @spec touch_ssh_key_last_used(term()) :: :ok
  def touch_ssh_key_last_used(key_id) do
    case UUID.cast(key_id) do
      {:ok, valid_key_id} ->
        now = DateTime.utc_now()

        from(k in UserSSHKey, where: k.id == ^valid_key_id)
        |> Repo.update_all(set: [last_used_at: now])

        :ok

      :error ->
        :ok
    end
  end

  defp join_default_rooms(user_id) do
    now = DateTime.utc_now()

    room_ids =
      from(r in Room,
        where: r.kind == :public and r.name in ^@default_channel_names,
        select: r.id
      )
      |> Repo.all()

    Enum.filter(room_ids, &insert_default_membership(&1, user_id, now))
  end

  defp insert_default_membership(room_id, user_id, now) do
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
end
