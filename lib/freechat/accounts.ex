defmodule Freechat.Accounts do
  @moduledoc """
  The Accounts context managing user registration, sessions, and SSH public keys.

  All database operations route through `Freechat.DB` for `:single`, `:rpc`, and `:litefs`
  cluster compatibility.
  """

  alias Freechat.Accounts.{Queries, Scope, User, UserSSHKey, UserToken}
  alias Freechat.DB
  alias Phoenix.PubSub

  @pubsub Freechat.PubSub
  @profiles_topic "users:profiles"

  @doc """
  Returns the global PubSub topic for live user profile updates.
  """
  @spec profiles_topic() :: String.t()
  def profiles_topic, do: @profiles_topic

  @doc """
  Gets a single user by id, or `nil` if not found.
  """
  @spec get_user(term()) :: User.t() | nil
  def get_user(id) when is_binary(id), do: DB.read(Queries, :get_user, [id])
  def get_user(_), do: nil

  @doc """
  Gets a single user by id, raising if not found.
  """
  @spec get_user!(binary()) :: User.t()
  def get_user!(id) when is_binary(id), do: DB.read(Queries, :get_user!, [id])

  @doc """
  Gets a user by normalized username.
  """
  @spec get_user_by_username(String.t()) :: User.t() | nil
  def get_user_by_username(username) when is_binary(username) do
    DB.read(Queries, :get_user_by_username, [username])
  end

  def get_user_by_username(_), do: nil

  @doc """
  Authenticates a user by username and plaintext password.
  """
  @spec get_user_by_username_and_password(String.t(), String.t()) :: User.t() | nil
  def get_user_by_username_and_password(username, password)
      when is_binary(username) and is_binary(password) do
    user = get_user_by_username(username)
    if User.valid_password?(user, password), do: user, else: nil
  end

  def get_user_by_username_and_password(_, _), do: nil

  @doc """
  Authenticates a user for SSH password login, returning `nil` if the user
  has disabled SSH password authentication (key-only mode).
  """
  @spec authenticate_ssh_password(String.t(), String.t()) :: User.t() | nil
  def authenticate_ssh_password(username, password)
      when is_binary(username) and is_binary(password) do
    if String.valid?(username) and String.valid?(password) do
      do_authenticate_ssh_password(username, password)
    else
      Bcrypt.no_user_verify()
      nil
    end
  end

  def authenticate_ssh_password(_, _) do
    Bcrypt.no_user_verify()
    nil
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking user registration changes.
  """
  @spec change_user_registration(User.t(), map(), keyword()) :: Ecto.Changeset.t()
  def change_user_registration(%User{} = user \\ %User{}, attrs \\ %{}, opts \\ []) do
    User.registration_changeset(user, attrs, Keyword.put_new(opts, :hash_password, false))
  end

  @doc """
  Registers a new user and joins them to default public channels.
  """
  @spec register_user(map()) :: {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def register_user(attrs) do
    case DB.write(Queries, :register_user, [attrs]) do
      {:ok, %User{} = user, joined_room_ids} ->
        Enum.each(joined_room_ids, fn room_id ->
          PubSub.broadcast(@pubsub, "room:#{room_id}", {:room_members_updated, room_id})
        end)

        {:ok, user}

      error ->
        error
    end
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user password.
  """
  @spec change_user_password(User.t(), map()) :: Ecto.Changeset.t()
  def change_user_password(%User{} = user, attrs \\ %{}) do
    User.password_changeset(user, attrs, hash_password: false)
  end

  @doc """
  Updates the user password if the current password is valid, revoking old session tokens
  and disconnecting active LiveView WebSockets.

  Pass `exclude_token: token` when the caller will disconnect its own session via re-login
  or LiveView termination so an in-flight `phx-trigger-action` submission is not raced.
  """
  @spec update_user_password(User.t(), String.t(), map(), keyword()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def update_user_password(%User{} = user, current_password, attrs, opts \\ [])
      when is_binary(current_password) and is_map(attrs) and is_list(opts) do
    case DB.write(Queries, :update_user_password, [user, current_password, attrs]) do
      {:ok, %User{} = updated_user, revoked_tokens} ->
        exclude_token = Keyword.get(opts, :exclude_token)
        disconnect_revoked_sessions(revoked_tokens, exclude_token)
        broadcast_disconnect_ssh(updated_user.id)
        {:ok, updated_user}

      error ->
        error
    end
  end

  @doc """
  Generates and persists a session token for the user.
  """
  @spec generate_user_session_token(User.t()) :: binary()
  def generate_user_session_token(%User{} = user) do
    {token, user_token} = UserToken.build_session_token(user)
    {:ok, _} = DB.write(Queries, :insert_session_token, [user_token])
    token
  end

  @doc """
  Gets the user associated with a valid session token.
  """
  @spec get_user_by_session_token(binary()) :: User.t() | nil
  def get_user_by_session_token(token) when is_binary(token) do
    DB.read(Queries, :get_user_by_session_token, [token])
  end

  @doc """
  Deletes a single session token.
  """
  @spec delete_user_session_token(binary()) :: :ok
  def delete_user_session_token(token) when is_binary(token) do
    DB.write(Queries, :delete_user_session_token, [token])
  end

  @doc """
  Lists all SSH public keys belonging to the scoped user.
  """
  @spec list_user_ssh_keys(Scope.t()) :: [UserSSHKey.t()]
  def list_user_ssh_keys(%Scope{user: %User{id: user_id}}) do
    DB.read(Queries, :list_user_ssh_keys, [user_id])
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking SSH key changes.
  """
  @spec change_user_ssh_key(UserSSHKey.t(), map()) :: Ecto.Changeset.t()
  def change_user_ssh_key(%UserSSHKey{} = ssh_key \\ %UserSSHKey{}, attrs \\ %{}) do
    UserSSHKey.changeset(ssh_key, attrs)
  end

  @doc """
  Adds an OpenSSH public key for the scoped user.
  """
  @spec create_user_ssh_key(Scope.t(), map()) ::
          {:ok, UserSSHKey.t()} | {:error, Ecto.Changeset.t()}
  def create_user_ssh_key(%Scope{user: %User{id: user_id}}, attrs) do
    DB.write(Queries, :create_user_ssh_key, [user_id, attrs])
  end

  @doc """
  Deletes an SSH public key owned by the scoped user.
  """
  @spec delete_user_ssh_key(Scope.t(), term()) ::
          {:ok, UserSSHKey.t()} | {:error, :not_found}
  def delete_user_ssh_key(%Scope{user: %User{id: user_id}}, key_id) when is_binary(key_id) do
    case DB.write(Queries, :delete_user_ssh_key, [user_id, key_id]) do
      {:ok, %UserSSHKey{}} = ok ->
        broadcast_disconnect_ssh(user_id)
        ok

      error ->
        error
    end
  end

  def delete_user_ssh_key(%Scope{}, _), do: {:error, :not_found}

  @doc """
  Enables or disables SSH password authentication for the scoped user.
  Requires at least one registered SSH public key to disable password login.
  """
  @spec update_ssh_password_enabled(Scope.t(), boolean()) ::
          {:ok, User.t()} | {:error, :not_found | :requires_ssh_key | Ecto.Changeset.t()}
  def update_ssh_password_enabled(%Scope{user: %User{id: user_id}}, enabled?)
      when is_boolean(enabled?) do
    case DB.write(Queries, :update_ssh_password_enabled, [user_id, enabled?]) do
      {:ok, %User{}} = ok when not enabled? ->
        broadcast_disconnect_ssh(user_id)
        ok

      other ->
        other
    end
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking user profile changes.
  """
  @spec change_user_profile(User.t(), map()) :: Ecto.Changeset.t()
  def change_user_profile(%User{} = user, attrs \\ %{}) do
    User.profile_changeset(user, attrs)
  end

  @doc """
  Updates the scoped user's profile (`display_name`, `status`, and `ssh_bell_mode`)
  and broadcasts `{:user_profile_updated, user}` to connected sessions.
  """
  @spec update_user_profile(Scope.t(), map()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_user_profile(%Scope{user: %User{id: user_id}}, attrs) when is_map(attrs) do
    case DB.write(Queries, :update_user_profile, [user_id, attrs]) do
      {:ok, %User{} = updated_user} ->
        broadcast_profile_updated(updated_user)
        {:ok, updated_user}

      error ->
        error
    end
  end

  @doc """
  Updates the scoped user's SSH terminal bell preference (`:off`, `:mentions`, or `:all`).
  """
  @spec update_ssh_bell_mode(Scope.t(), User.ssh_bell_mode() | String.t()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_ssh_bell_mode(%Scope{user: %User{id: user_id}}, mode) do
    case DB.write(Queries, :update_ssh_bell_mode, [user_id, mode]) do
      {:ok, %User{} = updated_user} ->
        PubSub.broadcast(
          @pubsub,
          user_rooms_topic(user_id),
          {:user_profile_updated, updated_user}
        )

        {:ok, updated_user}

      error ->
        error
    end
  end

  @doc """
  Authenticates an incoming OTP `:ssh` public key against `username`'s stored keys,
  updating `last_used_at` on success.
  """
  @spec authenticate_ssh_public_key(String.t(), term()) :: boolean()
  def authenticate_ssh_public_key(username, incoming_pubkey) when is_binary(username) do
    if String.valid?(username) do
      normalized = User.normalize_username(username)
      if normalized == "", do: false, else: verify_ssh_key(normalized, incoming_pubkey)
    else
      false
    end
  end

  def authenticate_ssh_public_key(_, _), do: false

  defp do_authenticate_ssh_password(username, password) do
    case get_user_by_username(username) do
      %User{ssh_password_enabled: false} ->
        Bcrypt.no_user_verify()
        nil

      user ->
        if User.valid_password?(user, password), do: user, else: nil
    end
  end

  defp disconnect_revoked_sessions(tokens, exclude_token) do
    Enum.each(tokens, fn token ->
      if token != exclude_token do
        topic = "users_sessions:#{Base.url_encode64(token)}"
        FreechatWeb.Endpoint.broadcast(topic, "disconnect", %{})
      end
    end)
  end

  defp verify_ssh_key(normalized_username, incoming_pubkey) do
    fingerprint = UserSSHKey.fingerprint_for_key(incoming_pubkey)

    case DB.read(Queries, :find_ssh_key_for_user, [normalized_username, fingerprint]) do
      %UserSSHKey{id: key_id, public_key: stored_raw} ->
        case UserSSHKey.decode_public_key(stored_raw) do
          {:ok, stored_pubkey, ^fingerprint} when stored_pubkey == incoming_pubkey ->
            :ok = DB.write(Queries, :touch_ssh_key_last_used, [key_id])
            true

          _ ->
            false
        end

      nil ->
        false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp broadcast_disconnect_ssh(user_id) do
    PubSub.broadcast(@pubsub, user_rooms_topic(user_id), {:disconnect_ssh_sessions, user_id})
    :ok
  end

  defp broadcast_profile_updated(%User{id: user_id} = user) do
    public_user = %{user | hashed_password: nil, ssh_password_enabled: true, ssh_bell_mode: :off}
    PubSub.broadcast(@pubsub, @profiles_topic, {:user_profile_updated, public_user})
    PubSub.broadcast(@pubsub, user_rooms_topic(user_id), {:user_profile_updated, user})
    :ok
  end

  defp user_rooms_topic(user_id), do: "user:#{user_id}:rooms"
end
