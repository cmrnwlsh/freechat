defmodule Freechat.Chat.MessageReaction do
  @moduledoc """
  Persisted per-user emoji reaction on a chat message.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Freechat.Accounts.User
  alias Freechat.Chat.{Emojis, Message}
  alias Freechat.UUID

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{
          id: binary() | nil,
          message_id: binary() | nil,
          user_id: binary() | nil,
          emoji: String.t() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "message_reactions" do
    field :emoji, :string

    belongs_to :message, Message
    belongs_to :user, User

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc """
  Builds a changeset for creating a message reaction, normalizing `emoji` via
  `Freechat.Chat.Emojis.normalize/1`.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(reaction, attrs) do
    reaction
    |> cast(attrs, [:message_id, :user_id, :emoji])
    |> validate_required([:message_id, :user_id, :emoji])
    |> validate_uuid(:message_id)
    |> validate_uuid(:user_id)
    |> normalize_and_validate_emoji()
    |> foreign_key_constraint(:message_id)
    |> foreign_key_constraint(:user_id)
    |> unique_constraint([:message_id, :user_id, :emoji])
  end

  defp validate_uuid(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      case UUID.cast(value) do
        {:ok, _uuid} -> []
        :error -> [{field, "is invalid"}]
      end
    end)
  end

  defp normalize_and_validate_emoji(changeset) do
    if Keyword.has_key?(changeset.errors, :emoji) do
      changeset
    else
      do_normalize_emoji(changeset)
    end
  end

  defp do_normalize_emoji(changeset) do
    case fetch_field(changeset, :emoji) do
      {_source, raw} when is_binary(raw) ->
        case Emojis.normalize(raw) do
          {:ok, normalized} -> put_change(changeset, :emoji, normalized)
          {:error, :invalid_emoji} -> add_error(changeset, :emoji, "is not a valid emoji")
        end

      _ ->
        changeset
    end
  end
end
