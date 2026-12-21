defmodule Freechat.Accounts.UserSSHKey do
  @moduledoc """
  OpenSSH public key schema using OTP 28's `:ssh_file.decode/2` and
  `:ssh.hostkey_fingerprint/2`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{
          id: binary() | nil,
          title: String.t() | nil,
          public_key: String.t() | nil,
          fingerprint: String.t() | nil,
          last_used_at: DateTime.t() | nil,
          user_id: binary() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "user_ssh_keys" do
    field :title, :string
    field :public_key, :string
    field :fingerprint, :string
    field :last_used_at, :utc_datetime_usec

    belongs_to :user, Freechat.Accounts.User

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Builds a changeset validating and fingerprinting a single OpenSSH public key.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(ssh_key, attrs) do
    ssh_key
    |> cast(attrs, [:title, :public_key])
    |> validate_utf8(:title)
    |> validate_utf8(:public_key)
    |> trim_field(:title)
    |> trim_field(:public_key)
    |> validate_required([:title, :public_key])
    |> validate_length(:title, min: 1, max: 80)
    |> validate_length(:public_key, max: 16_384, count: :bytes)
    |> validate_and_fingerprint_public_key()
    |> unique_constraint(:fingerprint, message: "this SSH public key is already registered")
  end

  @doc """
  Decodes an OpenSSH `authorized_keys`-format single key line and returns its
  OTP public key term and canonical `SHA256:...` fingerprint.
  """
  @spec decode_public_key(String.t()) :: {:ok, term(), String.t()} | :error
  def decode_public_key(raw_key) when is_binary(raw_key) do
    if String.valid?(raw_key) do
      trimmed = String.trim(raw_key)
      if trimmed == "", do: :error, else: do_decode_public_key(trimmed)
    else
      :error
    end
  end

  def decode_public_key(_), do: :error

  @doc """
  Computes the canonical `SHA256:...` fingerprint string for a decoded OTP public key.
  """
  @spec fingerprint_for_key(term()) :: String.t()
  def fingerprint_for_key(pubkey) do
    :sha256
    |> :ssh.hostkey_fingerprint(pubkey)
    |> to_string()
  end

  defp do_decode_public_key(trimmed) do
    case :ssh_file.decode(trimmed, :auth_keys) do
      [{decoded_pubkey, _attrs}] ->
        {:ok, decoded_pubkey, fingerprint_for_key(decoded_pubkey)}

      _ ->
        :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp validate_and_fingerprint_public_key(changeset) do
    case get_change(changeset, :public_key) do
      raw_key when is_binary(raw_key) ->
        if String.valid?(raw_key),
          do: decode_and_put_fingerprint(changeset, raw_key),
          else: changeset

      _ ->
        changeset
    end
  end

  defp decode_and_put_fingerprint(changeset, raw_key) do
    case decode_public_key(raw_key) do
      {:ok, _decoded, fingerprint} ->
        put_change(changeset, :fingerprint, fingerprint)

      :error ->
        add_error(
          changeset,
          :public_key,
          "must be a valid single OpenSSH public key (e.g. ssh-ed25519 or ssh-rsa)"
        )
    end
  end

  defp validate_utf8(changeset, field) do
    case fetch_change(changeset, field) do
      {:ok, value} when is_binary(value) ->
        if String.valid?(value),
          do: changeset,
          else: add_error(changeset, field, "must be valid UTF-8")

      _ ->
        changeset
    end
  end

  defp trim_field(changeset, field) do
    update_change(changeset, field, fn
      val when is_binary(val) -> String.trim(val)
      other -> other
    end)
  end
end
