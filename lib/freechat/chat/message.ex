defmodule Freechat.Chat.Message do
  @moduledoc """
  Persisted chat message with origin transport tag (`:web` or `:ssh`).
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
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "messages" do
    field :body, :string
    field :origin, Ecto.Enum, values: [:web, :ssh], default: :web

    belongs_to :room, Freechat.Chat.Room
    belongs_to :user, Freechat.Accounts.User

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Builds a message changeset.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(message, attrs) do
    message
    |> cast(attrs, [:room_id, :user_id, :body, :origin])
    |> update_change(:body, fn
      value when is_binary(value) -> String.trim(value)
      other -> other
    end)
    |> validate_required([:room_id, :user_id, :body, :origin])
    |> validate_length(:body, min: 1, max: 4000)
  end
end
