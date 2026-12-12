defmodule Freechat.Chat.Mentions do
  @moduledoc """
  Extracts and matches `@username` mentions in message bodies.
  """

  alias Freechat.Accounts.User

  @mention_regex ~r/(?:^|[^a-zA-Z0-9_-])@([a-z0-9][a-z0-9_-]{1,23})/i

  @doc """
  Extracts unique lowercase usernames mentioned in `body`.
  """
  @spec extract_usernames(String.t() | nil) :: [String.t()]
  def extract_usernames(body) when is_binary(body) do
    @mention_regex
    |> Regex.scan(body)
    |> Enum.map(fn [_full, username] -> User.normalize_username(username) end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def extract_usernames(_), do: []

  @doc """
  Returns `true` if `body` explicitly mentions `username`.
  """
  @spec mentions_user?(String.t() | nil, String.t() | nil) :: boolean()
  def mentions_user?(body, username) when is_binary(body) and is_binary(username) do
    normalized = User.normalize_username(username)
    normalized != "" and normalized in extract_usernames(body)
  end

  def mentions_user?(_, _), do: false
end
