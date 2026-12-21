defmodule Freechat.Chat.AttachmentBlob do
  @moduledoc """
  Raw binary payload storage for `Freechat.Chat.MessageAttachment`, isolated in a
  dedicated table so timeline reads never load image blobs into memory.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Freechat.Chat.MessageAttachment
  alias Freechat.UUID

  @primary_key {:attachment_id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{
          attachment_id: binary() | nil,
          data: binary() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "attachment_blobs" do
    field :data, :binary

    belongs_to :attachment, MessageAttachment,
      foreign_key: :attachment_id,
      define_field: false

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc """
  Builds a changeset validating `attachment_id` and non-empty binary `data`.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(blob, attrs) do
    blob
    |> cast(attrs, [:attachment_id, :data])
    |> validate_required([:attachment_id, :data])
    |> validate_uuid(:attachment_id)
    |> validate_non_empty_data()
    |> foreign_key_constraint(:attachment_id)
    |> unique_constraint(:attachment_id)
  end

  defp validate_uuid(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      case UUID.cast(value) do
        {:ok, _uuid} -> []
        :error -> [{field, "is invalid"}]
      end
    end)
  end

  defp validate_non_empty_data(changeset) do
    validate_change(changeset, :data, fn :data, data ->
      if is_binary(data) and byte_size(data) > 0 do
        []
      else
        [data: "can't be blank"]
      end
    end)
  end
end
