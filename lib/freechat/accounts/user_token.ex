defmodule Freechat.Accounts.UserToken do
  @moduledoc """
  Session token schema and queries for Phoenix browser sessions.
  """

  use Ecto.Schema
  import Ecto.Query

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @rand_size 32
  @session_validity_in_days 60

  @type t :: %__MODULE__{
          id: binary() | nil,
          token: binary() | nil,
          context: String.t() | nil,
          user_id: binary() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "users_tokens" do
    field :token, :binary
    field :context, :string

    belongs_to :user, Freechat.Accounts.User

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc """
  Generates a random session token struct and raw binary token.
  """
  @spec build_session_token(Freechat.Accounts.User.t()) :: {binary(), t()}
  def build_session_token(user) do
    token = :crypto.strong_rand_bytes(@rand_size)
    {token, %__MODULE__{token: token, context: "session", user_id: user.id}}
  end

  @doc """
  Builds a query returning the associated user if the session token is valid.
  """
  @spec verify_session_token_query(binary()) :: Ecto.Query.t()
  def verify_session_token_query(token) do
    from t in __MODULE__,
      join: u in assoc(t, :user),
      where: t.token == ^token and t.context == "session",
      where: t.inserted_at > ago(@session_validity_in_days, "day"),
      select: u
  end
end
