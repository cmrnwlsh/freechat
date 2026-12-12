defmodule Freechat.Chat.Message do
  @moduledoc """
  Persisted chat message with origin transport tag (`:web` or `:ssh`) and edit timestamp.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type origin :: :web | :ssh

  @type t :: %__MODULE__{
          id: binary() | nil,
          room_id: binary() | nil,
          user_id: binary() | nil,
          body: String.t() | nil,
          origin: origin(),
          edited_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "messages" do
    field :body, :string
    field :origin, Ecto.Enum, values: [:web, :ssh], default: :web
    field :edited_at, :utc_datetime_usec

    belongs_to :room, Freechat.Chat.Room
    belongs_to :user, Freechat.Accounts.User

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Builds a message changeset for creation.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(message, attrs) do
    message
    |> cast(attrs, [:room_id, :user_id, :body, :origin])
    |> trim_body()
    |> validate_required([:room_id, :user_id, :body, :origin])
    |> validate_length(:body, min: 1, max: 4000)
  end

  @doc """
  Builds a changeset for editing an existing message's body and stamping `edited_at`.
  """
  @spec edit_changeset(t(), map()) :: Ecto.Changeset.t()
  def edit_changeset(message, attrs) do
    message
    |> cast(attrs, [:body])
    |> trim_body()
    |> validate_required([:body])
    |> validate_length(:body, min: 1, max: 4000)
    |> put_change(:edited_at, DateTime.utc_now())
  end

  defp trim_body(changeset) do
    update_change(changeset, :body, fn
      value when is_binary(value) -> String.trim(value)
      other -> other
    end)
  end
end
