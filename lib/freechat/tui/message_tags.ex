defmodule Freechat.TUI.MessageTags do
  @moduledoc """
  Pure bidirectional registry assigning stable, monotonic `#1`, `#2`, ... tags
  to message IDs in the active SSH TUI room.

  Tags never shift when messages are appended, edited, deleted, or prepended
  via `/older`, and deleted tag numbers are retired rather than reused.
  """

  @tag_regex ~r/\A#(\d+)\z/
  @numeric_tag_token_regex ~r/\A#-?\d+\z/

  @enforce_keys [:next_tag, :id_to_tag, :tag_to_id]
  defstruct next_tag: 1, id_to_tag: %{}, tag_to_id: %{}

  @type t :: %__MODULE__{
          next_tag: pos_integer(),
          id_to_tag: %{optional(binary()) => pos_integer()},
          tag_to_id: %{optional(pos_integer()) => binary()}
        }

  @doc """
  Creates a new tag registry, optionally pre-tagging `messages` sequentially
  starting from `#1`.
  """
  @spec new([map() | binary()]) :: t()
  def new(messages \\ []) when is_list(messages) do
    %__MODULE__{next_tag: 1, id_to_tag: %{}, tag_to_id: %{}}
    |> assign_many(messages)
  end

  @doc """
  Idempotently assigns the next monotonic tag number to `message_id`.
  """
  @spec assign(t(), term()) :: t()
  def assign(%__MODULE__{} = tags, message_id)
      when is_binary(message_id) and message_id != "" do
    if Map.has_key?(tags.id_to_tag, message_id) do
      tags
    else
      tag = tags.next_tag

      %{
        tags
        | next_tag: tag + 1,
          id_to_tag: Map.put(tags.id_to_tag, message_id, tag),
          tag_to_id: Map.put(tags.tag_to_id, tag, message_id)
      }
    end
  end

  def assign(%__MODULE__{} = tags, _other), do: tags

  @doc """
  Assigns monotonic tags to every untagged message (or binary message ID) in
  `messages` without shifting any already-assigned tags.
  """
  @spec assign_many(t(), [map() | binary()]) :: t()
  def assign_many(%__MODULE__{} = tags, messages) when is_list(messages) do
    Enum.reduce(messages, tags, fn
      %{id: id}, acc when is_binary(id) and id != "" -> assign(acc, id)
      id, acc when is_binary(id) and id != "" -> assign(acc, id)
      _other, acc -> acc
    end)
  end

  @doc """
  Removes `message_id` and retires its tag number without compacting or reusing
  earlier numbers.
  """
  @spec delete(t(), binary() | nil) :: t()
  def delete(%__MODULE__{} = tags, message_id) when is_binary(message_id) do
    case Map.pop(tags.id_to_tag, message_id) do
      {nil, _id_to_tag} ->
        tags

      {tag, id_to_tag} ->
        %{tags | id_to_tag: id_to_tag, tag_to_id: Map.delete(tags.tag_to_id, tag)}
    end
  end

  def delete(%__MODULE__{} = tags, _other), do: tags

  @doc """
  Returns the assigned positive integer tag for `message_id`, or `nil`.
  """
  @spec tag_for(t(), binary() | nil) :: pos_integer() | nil
  def tag_for(%__MODULE__{} = tags, message_id) when is_binary(message_id) do
    Map.get(tags.id_to_tag, message_id)
  end

  def tag_for(%__MODULE__{}, _other), do: nil

  @doc """
  Returns the message ID currently mapped to `tag`, or `nil`.
  """
  @spec id_for(t(), term()) :: binary() | nil
  def id_for(%__MODULE__{} = tags, tag) when is_integer(tag) and tag > 0 do
    Map.get(tags.tag_to_id, tag)
  end

  def id_for(%__MODULE__{}, _other), do: nil

  @doc """
  Strictly parses a `"#N"` message tag token where `N` is a positive integer.
  """
  @spec parse_tag(term()) :: {:ok, pos_integer()} | :error
  def parse_tag(token) when is_binary(token) do
    with [_, digits] <- Regex.run(@tag_regex, token),
         n when n > 0 <- String.to_integer(digits) do
      {:ok, n}
    else
      _ -> :error
    end
  end

  def parse_tag(_other), do: :error

  @doc """
  Returns `true` when `token` has the syntactic shape of a numeric message tag
  (`#0`, `#-1`, `#42`), distinguishing invalid numeric tags from normal text
  such as `#general`.
  """
  @spec numeric_tag_token?(term()) :: boolean()
  def numeric_tag_token?(token) when is_binary(token) do
    Regex.match?(@numeric_tag_token_regex, token)
  end

  def numeric_tag_token?(_other), do: false

  @doc """
  Resolves a positive integer `tag` (or `"#N"` token) to the matching message
  struct/map in `messages`.
  """
  @spec resolve_message(t(), [map()], pos_integer() | String.t()) :: {:ok, map()} | :error
  def resolve_message(%__MODULE__{} = tags, messages, tag)
      when is_list(messages) and is_integer(tag) and tag > 0 do
    with id when is_binary(id) <- id_for(tags, tag),
         %{} = message <- find_message_by_id(messages, id) do
      {:ok, message}
    else
      _ -> :error
    end
  end

  def resolve_message(%__MODULE__{} = tags, messages, token)
      when is_list(messages) and is_binary(token) do
    case parse_tag(token) do
      {:ok, tag} -> resolve_message(tags, messages, tag)
      :error -> :error
    end
  end

  def resolve_message(%__MODULE__{}, _messages, _tag), do: :error

  defp find_message_by_id(messages, id) do
    Enum.find(messages, fn
      %{id: msg_id} -> msg_id == id
      _other -> false
    end)
  end
end
