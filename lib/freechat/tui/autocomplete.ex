defmodule Freechat.TUI.Autocomplete do
  @moduledoc """
  Unified `/` slash-command and `@username` mention autocomplete matching and
  completion helpers for `Freechat.TUI.ChatApp`.
  """

  alias ExRatatui.Widgets.SlashCommands
  alias ExRatatui.Widgets.SlashCommands.Command
  alias Freechat.TUI.Commands

  @mention_regex ~r/(?:^|\s)(@([a-z0-9_-]{0,24}))$/i
  @max_mention_suggestions 8

  @type mention_context :: %{
          start: non_neg_integer(),
          end: non_neg_integer(),
          query: String.t()
        }

  @type mention_candidate :: %{
          user_id: binary(),
          username: String.t(),
          display_name: String.t() | nil,
          status: String.t() | nil,
          online?: boolean()
        }

  @type match_result ::
          :none
          | {:slash, [Command.t()]}
          | {:mention, mention_context(), [mention_candidate()]}

  @doc """
  Returns `true` when either slash-command or `@mention` autocomplete is open.
  """
  @spec active?(map(), [Command.t()]) :: boolean()
  def active?(state, commands \\ Commands.commands()) do
    match(state, commands) != :none
  end

  @doc """
  Computes the active autocomplete match for the current composer state.

  Returns `:none` unless the composer is focused, no modal popup is open, and
  autocomplete has not been dismissed.
  """
  @spec match(map(), [Command.t()]) :: match_result()
  def match(state, commands \\ Commands.commands()) do
    if eligible?(state) do
      input_value = state.input_value || ""
      trimmed = String.trim_leading(input_value)

      if String.starts_with?(trimmed, "/") do
        match_slash(trimmed, commands)
      else
        match_mention(state, input_value)
      end
    else
      :none
    end
  end

  @doc """
  Returns matching slash commands when slash autocomplete is active, or `[]`.
  """
  @spec matching_commands(map(), [Command.t()]) :: [Command.t()]
  def matching_commands(state, commands \\ Commands.commands()) do
    case match(state, commands) do
      {:slash, matched} -> matched
      _ -> []
    end
  end

  @doc """
  Applies a selected `@mention` candidate over `[ctx.start .. ctx.end)` in
  `input_value`, preserving surrounding text and returning `{new_value, new_cursor}`
  where `new_cursor` is a Unicode codepoint index matching `ExRatatui.text_input_cursor/1`.
  When `after_str` already starts with a space, no duplicate space is inserted and
  `new_cursor` advances past the existing space so autocomplete closes cleanly.
  """
  @spec apply_mention_completion(String.t(), mention_context(), mention_candidate()) ::
          {String.t(), non_neg_integer()}
  def apply_mention_completion(input_value, %{start: start_cp, end: end_cp}, %{username: username})
      when is_binary(input_value) and is_binary(username) do
    chars = String.to_charlist(input_value)
    before_str = chars |> Enum.take(start_cp) |> List.to_string()
    after_str = chars |> Enum.drop(end_cp) |> List.to_string()

    {trailing_space, cursor_advance} =
      if String.starts_with?(after_str, " "), do: {"", 1}, else: {" ", 0}

    inserted = "@" <> username <> trailing_space
    new_value = before_str <> inserted <> after_str
    new_cursor = start_cp + length(String.to_charlist(inserted)) + cursor_advance
    {new_value, new_cursor}
  end

  @doc """
  Reads the composer cursor position in Unicode codepoints, falling back to the
  end of `state.input_value` when tests mutate `state.input_value` directly.
  """
  @spec safe_cursor(map()) :: non_neg_integer()
  def safe_cursor(state) do
    val = state.input_value || ""
    cp_len = length(String.to_charlist(val))

    case Map.get(state, :input) do
      ref when is_reference(ref) ->
        if ExRatatui.text_input_get_value(ref) == val do
          min(ExRatatui.text_input_cursor(ref), cp_len)
        else
          cp_len
        end

      _ ->
        cp_len
    end
  end

  defp eligible?(state) do
    Map.get(state, :focus) == :composer and is_nil(Map.get(state, :popup)) and
      not Map.get(state, :autocomplete_dismissed, false)
  end

  defp match_slash(trimmed, commands) do
    if String.contains?(trimmed, " ") do
      :none
    else
      case SlashCommands.parse(trimmed) do
        {:command, prefix} ->
          wrap_slash_matches(SlashCommands.match_commands(commands, prefix))

        :no_command ->
          :none
      end
    end
  end

  defp wrap_slash_matches([]), do: :none
  defp wrap_slash_matches(matched), do: {:slash, matched}

  defp match_mention(state, input_value) do
    cursor_cp = safe_cursor(state)
    before_str = input_value |> String.to_charlist() |> Enum.take(cursor_cp) |> List.to_string()

    case Regex.run(@mention_regex, before_str) do
      [_, at_token, query] ->
        token_cp_len = length(String.to_charlist(at_token))
        ctx = %{start: cursor_cp - token_cp_len, end: cursor_cp, query: String.downcase(query)}
        wrap_mention_matches(ctx, mention_candidates(state, ctx.query))

      _ ->
        :none
    end
  end

  defp wrap_mention_matches(_ctx, []), do: :none
  defp wrap_mention_matches(ctx, candidates), do: {:mention, ctx, candidates}

  defp mention_candidates(state, query) do
    self_id = current_user_id(state)

    state
    |> merge_candidate_sources()
    |> Enum.filter(&matches_query?(&1, query))
    |> Enum.sort_by(&candidate_sort_key(&1, self_id, query))
    |> Enum.take(@max_mention_suggestions)
  end

  defp current_user_id(%{user: %{id: id}}), do: id
  defp current_user_id(_state), do: nil

  defp merge_candidate_sources(state) do
    online_map =
      (Map.get(state, :online_users) || [])
      |> Enum.reduce(%{}, &put_online_entry/2)

    (Map.get(state, :room_members) || [])
    |> Enum.reduce(%{}, &put_member_candidate(&1, &2, online_map))
    |> Map.values()
  end

  defp put_online_entry(%{user_id: uid} = entry, acc) when is_binary(uid) do
    Map.put(acc, uid, entry)
  end

  defp put_online_entry(_other, acc), do: acc

  defp put_member_candidate(%{user: %{id: uid, username: username} = user}, acc, online_map)
       when is_binary(uid) and is_binary(username) do
    case Map.get(online_map, uid) do
      nil ->
        Map.put(acc, uid, %{
          user_id: uid,
          username: username,
          display_name: Map.get(user, :display_name),
          status: Map.get(user, :status),
          online?: false
        })

      online_entry ->
        Map.put(acc, uid, %{
          user_id: uid,
          username: username,
          display_name: Map.get(online_entry, :display_name, Map.get(user, :display_name)),
          status: Map.get(online_entry, :status, Map.get(user, :status)),
          online?: true
        })
    end
  end

  defp put_member_candidate(_other, acc, _online_map), do: acc

  defp matches_query?(_candidate, ""), do: true

  defp matches_query?(%{username: username, display_name: display_name}, query) do
    String.starts_with?(String.downcase(username), query) or
      display_name_matches?(display_name, query)
  end

  defp display_name_matches?(name, query) when is_binary(name) and name != "" do
    name
    |> String.downcase()
    |> String.split(~r/\s+/, trim: true)
    |> Enum.any?(&String.starts_with?(&1, query))
  end

  defp display_name_matches?(_name, _query), do: false

  defp candidate_sort_key(candidate, self_id, query) do
    lower_username = String.downcase(candidate.username)
    exact_rank = if query != "" and lower_username == query, do: 0, else: 1

    tier =
      cond do
        candidate.user_id == self_id -> 2
        candidate.online? -> 0
        true -> 1
      end

    {exact_rank, tier, lower_username}
  end
end
