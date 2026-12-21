defmodule Freechat.Accounts.User do
  @moduledoc """
  User account schema with normalized lowercase usernames and bcrypt password hashing.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @username_regex ~r/^[a-z0-9][a-z0-9_-]{1,23}$/
  @ssh_bell_modes [:off, :mentions, :all]
  @control_chars_regex ~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F\x{0080}-\x{009F}\x{202A}-\x{202E}\x{2066}-\x{2069}]/u
  @line_whitespace_regex ~r/[\r\n\t\x{2028}\x{2029}]+/u

  @type ssh_bell_mode :: :off | :mentions | :all

  @type t :: %__MODULE__{
          id: binary() | nil,
          username: String.t() | nil,
          display_name: String.t() | nil,
          status: String.t() | nil,
          password: String.t() | nil,
          hashed_password: String.t() | nil,
          ssh_password_enabled: boolean(),
          ssh_bell_mode: ssh_bell_mode(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "users" do
    field :username, :string
    field :display_name, :string
    field :status, :string
    field :password, :string, virtual: true, redact: true
    field :hashed_password, :string, redact: true
    field :ssh_password_enabled, :boolean, default: true
    field :ssh_bell_mode, Ecto.Enum, values: @ssh_bell_modes, default: :mentions

    has_many :ssh_keys, Freechat.Accounts.UserSSHKey

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Normalizes a username by trimming whitespace and lowercasing.
  """
  @spec normalize_username(String.t() | nil) :: String.t()
  def normalize_username(username) when is_binary(username) do
    username |> String.trim() |> String.downcase()
  end

  def normalize_username(_), do: ""

  @doc """
  Returns the preferred label to display for a user.
  """
  @spec display_label(t()) :: String.t()
  def display_label(%__MODULE__{display_name: name, username: username})
      when is_binary(name) and name != "" do
    "#{name} (@#{username})"
  end

  def display_label(%__MODULE__{username: username}), do: "@#{username}"

  @doc """
  A user changeset for registration.
  """
  @spec registration_changeset(t(), map(), keyword()) :: Ecto.Changeset.t()
  def registration_changeset(user, attrs, opts \\ []) do
    user
    |> cast(attrs, [:username, :display_name, :password])
    |> validate_username(opts)
    |> validate_display_name()
    |> validate_password(opts)
  end

  @doc """
  A user changeset for updating password.
  """
  @spec password_changeset(t(), map(), keyword()) :: Ecto.Changeset.t()
  def password_changeset(user, attrs, opts \\ []) do
    user
    |> cast(attrs, [:password])
    |> validate_password(opts)
  end

  @doc """
  A user changeset for updating SSH authentication preferences.
  """
  @spec ssh_settings_changeset(t(), map()) :: Ecto.Changeset.t()
  def ssh_settings_changeset(user, attrs) do
    user
    |> cast(attrs, [:ssh_password_enabled])
    |> validate_required([:ssh_password_enabled])
  end

  @doc """
  A user changeset for updating display name, status, and SSH bell preference.
  """
  @spec profile_changeset(t(), map()) :: Ecto.Changeset.t()
  def profile_changeset(user, attrs) do
    user
    |> cast(attrs, [:display_name, :status])
    |> cast(attrs, [:ssh_bell_mode], empty_values: [])
    |> validate_display_name()
    |> validate_status()
    |> validate_required([:ssh_bell_mode])
  end

  @doc """
  A user changeset for updating user preferences such as `ssh_bell_mode`.
  """
  @spec preferences_changeset(t(), map()) :: Ecto.Changeset.t()
  def preferences_changeset(user, attrs) do
    user
    |> cast(attrs, [:ssh_bell_mode], empty_values: [])
    |> validate_required([:ssh_bell_mode])
  end

  @doc """
  Verifies the plaintext password against the stored bcrypt hash.
  """
  @spec valid_password?(t(), String.t()) :: boolean()
  def valid_password?(%__MODULE__{hashed_password: hashed_password}, password)
      when is_binary(hashed_password) and is_binary(password) do
    Bcrypt.verify_pass(password, hashed_password)
  end

  def valid_password?(_user, _password) do
    Bcrypt.no_user_verify()
    false
  end

  @doc """
  Validates the current password or records a changeset error.
  """
  @spec validate_current_password(Ecto.Changeset.t(), String.t()) :: Ecto.Changeset.t()
  def validate_current_password(changeset, current_password) do
    if valid_password?(changeset.data, current_password) do
      changeset
    else
      add_error(changeset, :current_password, "is not valid")
    end
  end

  defp validate_username(changeset, opts) do
    changeset
    |> update_change(:username, &normalize_username/1)
    |> validate_required([:username])
    |> validate_length(:username, min: 2, max: 24)
    |> validate_format(:username, @username_regex,
      message: "must start with a letter or digit and use only lowercase letters, numbers, - or _"
    )
    |> maybe_unsafe_validate_unique_username(opts)
    |> unique_constraint(:username)
  end

  defp maybe_unsafe_validate_unique_username(changeset, opts) do
    if Keyword.get(opts, :validate_unique, true) and Freechat.DB.local_repo?() do
      unsafe_validate_unique(changeset, :username, Freechat.Repo)
    else
      changeset
    end
  end

  defp validate_display_name(changeset) do
    validate_single_line_field(changeset, :display_name, 40)
  end

  defp validate_status(changeset) do
    validate_single_line_field(changeset, :status, 80)
  end

  defp validate_single_line_field(changeset, field, max_length) do
    case fetch_change(changeset, field) do
      {:ok, value} when is_binary(value) ->
        if String.valid?(value) do
          changeset
          |> put_change(field, sanitize_single_line(value))
          |> validate_length(field, max: max_length)
        else
          add_error(changeset, field, "must be valid UTF-8")
        end

      _ ->
        validate_length(changeset, field, max: max_length)
    end
  end

  defp sanitize_single_line(value) when is_binary(value) do
    cleaned =
      value
      |> String.replace(@control_chars_regex, "")
      |> String.replace(@line_whitespace_regex, " ")
      |> String.trim()

    if cleaned == "", do: nil, else: cleaned
  end

  defp validate_password(changeset, opts) do
    changeset
    |> validate_required([:password])
    |> validate_utf8(:password)
    |> validate_length(:password, min: 8, max: 72)
    |> maybe_hash_password(opts)
  end

  defp validate_utf8(changeset, field) do
    case fetch_change(changeset, field) do
      {:ok, value} when is_binary(value) ->
        if String.valid?(value) do
          changeset
        else
          add_error(changeset, field, "must be valid UTF-8")
        end

      _ ->
        changeset
    end
  end

  defp maybe_hash_password(changeset, opts) do
    hash_password? = Keyword.get(opts, :hash_password, true)
    password = get_change(changeset, :password)

    if hash_password? && password && changeset.valid? do
      changeset
      |> validate_length(:password, max: 72, count: :bytes)
      |> put_change(:hashed_password, Bcrypt.hash_pwd_salt(password))
      |> delete_change(:password)
    else
      changeset
    end
  end
end
