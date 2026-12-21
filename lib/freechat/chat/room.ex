defmodule Freechat.Chat.Room do
  @moduledoc """
  Room schema representing public channels, private invite-only channels, and 1:1 DMs.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @channel_name_regex ~r/^[a-z0-9][a-z0-9_-]{1,31}$/

  @type kind :: :public | :private | :dm

  @type t :: %__MODULE__{
          id: binary() | nil,
          name: String.t() | nil,
          topic: String.t() | nil,
          kind: kind() | nil,
          dm_key: String.t() | nil,
          created_by_id: binary() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "rooms" do
    field :name, :string
    field :topic, :string
    field :kind, Ecto.Enum, values: [:public, :private, :dm]
    field :dm_key, :string

    belongs_to :created_by, Freechat.Accounts.User
    has_many :memberships, Freechat.Chat.RoomMembership
    has_many :messages, Freechat.Chat.Message

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Normalizes a channel slug by stripping a leading `#`, trimming, and lowercasing.
  """
  @spec normalize_channel_name(String.t() | nil) :: String.t()
  def normalize_channel_name(name) when is_binary(name) do
    name
    |> String.trim()
    |> String.trim_leading("#")
    |> String.trim()
    |> String.downcase()
  end

  def normalize_channel_name(_), do: ""

  @doc """
  Computes the canonical deterministic key for a 1:1 DM room between two user IDs.
  """
  @spec dm_key_for(binary(), binary()) :: String.t()
  def dm_key_for(user_id_a, user_id_b) when is_binary(user_id_a) and is_binary(user_id_b) do
    [first, second] = Enum.sort([user_id_a, user_id_b])
    "#{first}:#{second}"
  end

  @doc """
  Changeset for creating public or private channels.
  """
  @spec channel_changeset(t(), map()) :: Ecto.Changeset.t()
  def channel_changeset(room, attrs) do
    room
    |> cast(attrs, [:name, :topic, :kind, :created_by_id])
    |> update_change(:name, &normalize_channel_name/1)
    |> validate_topic_utf8()
    |> normalize_topic()
    |> validate_required([:name, :kind])
    |> validate_inclusion(:kind, [:public, :private])
    |> validate_length(:name, min: 2, max: 32)
    |> validate_format(:name, @channel_name_regex,
      message: "must start with a letter or digit and use only lowercase letters, numbers, - or _"
    )
    |> validate_length(:topic, max: 200)
    |> unique_constraint(:name, name: :rooms_channel_name_index)
  end

  @doc """
  Changeset for creating an idempotent 1:1 DM room.
  """
  @spec dm_changeset(t(), map()) :: Ecto.Changeset.t()
  def dm_changeset(room, attrs) do
    room
    |> cast(attrs, [:name, :kind, :dm_key, :created_by_id])
    |> validate_required([:name, :kind, :dm_key])
    |> validate_inclusion(:kind, [:dm])
    |> unique_constraint(:dm_key)
  end

  @doc """
  Changeset for updating a room topic.
  """
  @spec topic_changeset(t(), map()) :: Ecto.Changeset.t()
  def topic_changeset(room, attrs) do
    room
    |> cast(attrs, [:topic])
    |> validate_topic_utf8()
    |> normalize_topic()
    |> validate_length(:topic, max: 200)
  end

  defp validate_topic_utf8(changeset) do
    case fetch_change(changeset, :topic) do
      {:ok, value} when is_binary(value) ->
        if String.valid?(value),
          do: changeset,
          else: add_error(changeset, :topic, "must be valid UTF-8")

      _ ->
        changeset
    end
  end

  defp normalize_topic(changeset) do
    update_change(changeset, :topic, fn
      value when is_binary(value) ->
        if String.valid?(value) do
          case String.trim(value) do
            "" -> nil
            trimmed -> trimmed
          end
        else
          value
        end

      other ->
        other
    end)
  end
end
