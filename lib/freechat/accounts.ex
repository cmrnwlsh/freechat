defmodule Freechat.Accounts do
  @moduledoc """
  The Accounts context managing user registration, sessions, and SSH public keys.

  All database operations route through `Freechat.DB` for `:single`, `:rpc`, and `:litefs`
  cluster compatibility.
  """

  alias Freechat.Accounts.{Queries, Scope, User, UserSSHKey, UserToken}
  alias Freechat.DB

  @doc """
  Gets a single user by id, or `nil` if not found.
  """
  @spec get_user(binary()) :: User.t() | nil
  def get_user(id) when is_binary(id), do: DB.read(Queries, :get_user, [id])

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
    case get_user_by_username(username) do
      %User{ssh_password_enabled: false} ->
        nil

      user ->
        if User.valid_password?(user, password), do: user, else: nil
    end
  end

  def authenticate_ssh_password(_, _), do: nil

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking user registration changes.
  """
  @spec change_user_registration(User.t(), map()) :: Ecto.Changeset.t()
  def change_user_registration(%User{} = user \\ %User{}, attrs \\ %{}) do
    User.registration_changeset(user, attrs, hash_password: false)
  end

  @doc """
  Registers a new user and joins them to default public channels.
  """
  @spec register_user(map()) :: {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def register_user(attrs) do
    DB.write(Queries, :register_user, [attrs])
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user password.
  """
  @spec change_user_password(User.t(), map()) :: Ecto.Changeset.t()
  def change_user_password(%User{} = user, attrs \\ %{}) do
    User.password_changeset(user, attrs, hash_password: false)
  end

  @doc """
  Updates the user password if the current password is valid, revoking old session tokens.
  """
  @spec update_user_password(User.t(), String.t(), map()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def update_user_password(%User{} = user, current_password, attrs)
      when is_binary(current_password) do
    DB.write(Queries, :update_user_password, [user, current_password, attrs])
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
  @spec delete_user_ssh_key(Scope.t(), binary()) ::
          {:ok, UserSSHKey.t()} | {:error, :not_found}
  def delete_user_ssh_key(%Scope{user: %User{id: user_id}}, key_id) when is_binary(key_id) do
    DB.write(Queries, :delete_user_ssh_key, [user_id, key_id])
  end

  @doc """
  Enables or disables SSH password authentication for the scoped user.
  Requires at least one registered SSH public key to disable password login.
  """
  @spec update_ssh_password_enabled(Scope.t(), boolean()) ::
          {:ok, User.t()} | {:error, :not_found | :requires_ssh_key | Ecto.Changeset.t()}
  def update_ssh_password_enabled(%Scope{user: %User{id: user_id}}, enabled?)
      when is_boolean(enabled?) do
    DB.write(Queries, :update_ssh_password_enabled, [user_id, enabled?])
  end

  @doc """
  Authenticates an incoming OTP `:ssh` public key against `username`'s stored keys,
  updating `last_used_at` on success.
  """
  @spec authenticate_ssh_public_key(String.t(), term()) :: boolean()
  def authenticate_ssh_public_key(username, incoming_pubkey) when is_binary(username) do
    normalized = User.normalize_username(username)

    if normalized == "" do
      false
    else
      verify_ssh_key(normalized, incoming_pubkey)
    end
  end

  def authenticate_ssh_public_key(_, _), do: false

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
end
