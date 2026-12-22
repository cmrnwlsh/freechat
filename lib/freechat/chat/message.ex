defmodule Freechat.Chat.Message do
  @moduledoc """
  Persisted chat message with origin transport tag (`:web` or `:ssh`), edit
  timestamp, optional reply reference, reactions, and image attachments.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Freechat.Accounts.User
  alias Freechat.Chat.{MessageAttachment, MessageReaction, Room}
  alias Freechat.UUID

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type origin :: :web | :ssh

  @type reaction_summary :: %{
          emoji: String.t(),
          count: pos_integer(),
          user_ids: [binary()],
          usernames: [String.t()]
        }

  @type t :: %__MODULE__{
          id: binary() | nil,
          room_id: binary() | nil,
          user_id: binary() | nil,
          reply_to_id: binary() | nil,
          reply_to_deleted: boolean(),
          body: String.t() | nil,
          origin: origin(),
          edited_at: DateTime.t() | nil,
          reaction_summaries: [reaction_summary()],
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "messages" do
    field :body, :string
    field :origin, Ecto.Enum, values: [:web, :ssh], default: :web
    field :edited_at, :utc_datetime_usec
    field :reply_to_deleted, :boolean, default: false
    field :reaction_summaries, {:array, :map}, virtual: true, default: []

    belongs_to :room, Room
    belongs_to :user, User
    belongs_to :reply_to, __MODULE__

    has_many :reactions, MessageReaction
    has_many :attachments, MessageAttachment

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Builds a message changeset for creation.

  ## Options

    * `:has_attachments?` - when `true`, allows an empty or whitespace-only
      `body` normalized to `""` (never `nil`). Defaults to `false`.
  """
  @spec changeset(t(), map(), keyword()) :: Ecto.Changeset.t()
  def changeset(message, attrs, opts \\ []) do
    has_attachments? = has_attachments_opt?(opts)

    message
    |> cast(attrs, [:room_id, :user_id, :origin, :reply_to_id])
    |> cast(attrs, [:body], empty_values: [])
    |> validate_required([:room_id, :user_id, :origin])
    |> validate_uuid(:room_id)
    |> validate_uuid(:user_id)
    |> validate_uuid(:reply_to_id)
    |> validate_body(has_attachments?)
    |> foreign_key_constraint(:room_id)
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:reply_to_id)
  end

  @doc """
  Builds a changeset for editing an existing message's body and stamping `edited_at`.

  ## Options

    * `:has_attachments?` - when `true` (or when omitted and `message.attachments`
      is preloaded and non-empty), allows clearing the caption to `""` (never `nil`).
      Text-only messages require a non-empty `body` of `1..4000` characters.
  """
  @spec edit_changeset(t(), map(), keyword()) :: Ecto.Changeset.t()
  def edit_changeset(message, attrs, opts \\ []) do
    has_attachments? = resolve_edit_has_attachments?(message, opts)

    message
    |> cast(attrs, [:body], empty_values: [])
    |> validate_body(has_attachments?)
    |> put_change(:edited_at, DateTime.utc_now())
  end

  defp has_attachments_opt?(opts) do
    Keyword.keyword?(opts) and Keyword.get(opts, :has_attachments?, false) === true
  end

  defp resolve_edit_has_attachments?(message, opts) do
    if Keyword.keyword?(opts) do
      case Keyword.fetch(opts, :has_attachments?) do
        {:ok, value} -> value === true
        :error -> match?(%__MODULE__{attachments: [_ | _]}, message)
      end
    else
      false
    end
  end

  defp validate_body(changeset, has_attachments?) do
    if Keyword.has_key?(changeset.errors, :body) do
      changeset
    else
      do_validate_body(changeset, has_attachments?)
    end
  end

  defp do_validate_body(changeset, has_attachments?) do
    case get_field(changeset, :body) do
      value when is_binary(value) ->
        validate_binary_body(changeset, value, has_attachments?)

      nil when has_attachments? ->
        put_change(changeset, :body, "")

      nil ->
        add_error(changeset, :body, "can't be blank", validation: :required)
    end
  end

  defp validate_binary_body(changeset, value, has_attachments?) do
    if String.valid?(value) do
      trimmed = String.trim(value)
      apply_trimmed_body(changeset, trimmed, has_attachments?)
    else
      add_error(changeset, :body, "must be valid UTF-8")
    end
  end

  defp apply_trimmed_body(changeset, "", false) do
    changeset
    |> delete_change(:body)
    |> add_error(:body, "can't be blank", validation: :required)
  end

  defp apply_trimmed_body(changeset, "", true) do
    put_change(changeset, :body, "")
  end

  defp apply_trimmed_body(changeset, trimmed, _has_attachments?) do
    changeset
    |> put_change(:body, trimmed)
    |> validate_length(:body, min: 1, max: 4000)
    |> validate_length(:body, max: 16_384, count: :bytes)
  end

  defp validate_uuid(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      case UUID.cast(value) do
        {:ok, _uuid} -> []
        :error -> [{field, "is invalid"}]
      end
    end)
  end
end
