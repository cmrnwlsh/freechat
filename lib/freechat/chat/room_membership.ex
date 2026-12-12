defmodule Freechat.Chat.RoomMembership do
  @moduledoc """
  Membership link between a user and a room, tracking role and cross-transport `last_read_at`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{
          id: binary() | nil,
          room_id: binary() | nil,
          user_id: binary() | nil,
          role: :owner | :member,
          last_read_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "room_memberships" do
    field :role, Ecto.Enum, values: [:owner, :member], default: :member
    field :last_read_at, :utc_datetime_usec

    belongs_to :room, Freechat.Chat.Room
    belongs_to :user, Freechat.Accounts.User

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Builds a membership changeset.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(membership, attrs) do
    membership
    |> cast(attrs, [:room_id, :user_id, :role, :last_read_at])
    |> validate_required([:room_id, :user_id, :role])
    |> unique_constraint([:room_id, :user_id])
  end
end
