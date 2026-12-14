defmodule Freechat.Accounts.Queries do
  @moduledoc """
  Database query layer for `Freechat.Accounts`, executed via `Freechat.DB`.
  """

  import Ecto.Query

  alias Freechat.Accounts.{User, UserSSHKey, UserToken}
  alias Freechat.Chat.{Room, RoomMembership}
  alias Freechat.Repo

  @default_channel_names ["general", "random"]

  @spec get_user(binary()) :: User.t() | nil
  def get_user(id), do: Repo.get(User, id)

  @spec get_user!(binary()) :: User.t()
  def get_user!(id), do: Repo.get!(User, id)

  @spec get_user_by_username(String.t()) :: User.t() | nil
  def get_user_by_username(username) when is_binary(username) do
    normalized = User.normalize_username(username)

    if normalized == "" do
      nil
    else
      Repo.get_by(User, username: normalized)
    end
  end

  @spec register_user(map()) :: {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def register_user(attrs) do
    Repo.transaction(fn ->
      case %User{} |> User.registration_changeset(attrs) |> Repo.insert() do
        {:ok, user} ->
          join_default_rooms(user.id)
          user

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  @spec update_user_password(User.t(), String.t(), map()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def update_user_password(%User{} = user, current_password, attrs) do
    changeset =
      user
      |> User.password_changeset(attrs)
      |> User.validate_current_password(current_password)

    Repo.transaction(fn ->
      case Repo.update(changeset) do
        {:ok, updated_user} ->
          Repo.delete_all(from t in UserToken, where: t.user_id == ^updated_user.id)
          updated_user

        {:error, failed_changeset} ->
          Repo.rollback(failed_changeset)
      end
    end)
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

  @spec list_user_ssh_keys(binary()) :: [UserSSHKey.t()]
  def list_user_ssh_keys(user_id) do
    from(k in UserSSHKey,
      where: k.user_id == ^user_id,
      order_by: [desc: k.inserted_at]
    )
    |> Repo.all()
  end

  @spec create_user_ssh_key(binary(), map()) ::
          {:ok, UserSSHKey.t()} | {:error, Ecto.Changeset.t()}
  def create_user_ssh_key(user_id, attrs) do
    %UserSSHKey{user_id: user_id}
    |> UserSSHKey.changeset(attrs)
    |> Repo.insert()
  end

  @spec delete_user_ssh_key(binary(), binary()) ::
          {:ok, UserSSHKey.t()} | {:error, :not_found}
  def delete_user_ssh_key(user_id, key_id) do
    Repo.transaction(fn ->
      case Repo.get_by(UserSSHKey, id: key_id, user_id: user_id) do
        nil ->
          Repo.rollback(:not_found)

        key ->
          {:ok, deleted} = Repo.delete(key)
          ensure_ssh_password_fallback(user_id)
          deleted
      end
    end)
  end

  @spec update_ssh_password_enabled(binary(), boolean()) ::
          {:ok, User.t()} | {:error, :not_found | :requires_ssh_key | Ecto.Changeset.t()}
  def update_ssh_password_enabled(user_id, enabled?) when is_boolean(enabled?) do
    Repo.transaction(fn ->
      case Repo.get(User, user_id) do
        nil ->
          Repo.rollback(:not_found)

        %User{} = user ->
          do_update_ssh_password_enabled(user, enabled?)
      end
    end)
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

  @spec touch_ssh_key_last_used(binary()) :: :ok
  def touch_ssh_key_last_used(key_id) do
    now = DateTime.utc_now()

    from(k in UserSSHKey, where: k.id == ^key_id)
    |> Repo.update_all(set: [last_used_at: now])

    :ok
  end

  defp join_default_rooms(user_id) do
    now = DateTime.utc_now()

    room_ids =
      from(r in Room,
        where: r.kind == :public and r.name in ^@default_channel_names,
        select: r.id
      )
      |> Repo.all()

    Enum.each(room_ids, fn room_id ->
      %RoomMembership{}
      |> RoomMembership.changeset(%{
        room_id: room_id,
        user_id: user_id,
        role: :member,
        last_read_at: now
      })
      |> Repo.insert(on_conflict: :nothing)
    end)
  end
end
