defmodule Freechat.TUI.Commands do
  @moduledoc """
  Slash command registry and strict `#N` / mode argument parsers for
  `Freechat.TUI.ChatApp`.

  Preserves `"help"` at index `0` and `"join"` at index `1` for backwards
  compatibility with slash autocomplete navigation.
  """

  alias ExRatatui.Widgets.SlashCommands.Command
  alias Freechat.TUI.MessageTags

  @type tag_target :: {:tag, pos_integer()}

  @commands [
    %Command{name: "help", description: "Show keyboard shortcuts and commands", aliases: ["h"]},
    %Command{name: "join", description: "Join a public #channel"},
    %Command{name: "react", description: "Toggle reaction on [#N] or latest message"},
    %Command{name: "reply", description: "Reply to [#N] or latest message [text]"},
    %Command{name: "bell", description: "Set terminal bell: off | mentions | all"},
    %Command{name: "nick", description: "Update or clear your display name"},
    %Command{name: "status", description: "Update or clear your status message"},
    %Command{name: "view", description: "Open image lightbox for [#N] or latest image"},
    %Command{
      name: "imgproto",
      description: "Switch image protocol: auto|halfblocks|kitty|sixel|iterm2|off"
    },
    %Command{name: "create", description: "Create a public #channel [topic]"},
    %Command{name: "private", description: "Create a private #channel [topic]"},
    %Command{name: "invite", description: "Invite @user to the current channel"},
    %Command{name: "dm", description: "Open or create a 1:1 DM with @user"},
    %Command{name: "topic", description: "Update the active channel topic"},
    %Command{name: "search", description: "Full-text search across your rooms"},
    %Command{name: "older", description: "Load older message history"},
    %Command{name: "edit", description: "Edit [#N] or your latest message"},
    %Command{name: "delete", description: "Delete [#N] or your latest message"},
    %Command{name: "members", description: "List members of the active room"},
    %Command{name: "leave", description: "Leave the active channel"},
    %Command{name: "rooms", description: "List unjoined public channels"},
    %Command{name: "quit", description: "Disconnect from SSH TUI", aliases: ["q"]}
  ]

  @doc """
  Returns the canonical ordered list of registered TUI slash commands.
  """
  @spec commands() :: [Command.t()]
  def commands, do: @commands

  @doc """
  Parses `/react [#N] <emoji|shortcode>` arguments.

  Invalid numeric tags such as `#0` or `#-1` return `{:error, :invalid_tag, token}`
  and never fall back to `:latest`.
  """
  @spec parse_react(String.t() | nil) ::
          {:ok, tag_target() | :latest, String.t()}
          | {:error, :usage}
          | {:error, :invalid_tag, String.t()}
  def parse_react(args) do
    case trim_arg(args) do
      "" ->
        {:error, :usage}

      trimmed ->
        {first, rest} = split_first_token(trimmed)
        parse_react_tokens(first, rest)
    end
  end

  @doc """
  Parses `/reply [#N] [text]` arguments.

  Returns `{:ok, target, nil}` to enter interactive reply mode or
  `{:ok, target, text}` to send a reply immediately. Invalid numeric tags never
  fall back to `:latest`.
  """
  @spec parse_reply(String.t() | nil) ::
          {:ok, tag_target() | :latest, String.t() | nil}
          | {:error, :invalid_tag, String.t()}
  def parse_reply(args) do
    case trim_arg(args) do
      "" ->
        {:ok, :latest, nil}

      trimmed ->
        {first, rest} = split_first_token(trimmed)
        parse_reply_tokens(first, rest, trimmed)
    end
  end

  @doc """
  Parses `/edit [#N] <text>` arguments while preserving backwards compatibility
  with `/edit <text>` (including text beginning with `#general`).

  Invalid numeric tags such as `#0` or `#-1` return `{:error, :invalid_tag, token}`
  and never edit the latest own message.
  """
  @spec parse_edit(String.t() | nil) ::
          {:ok, tag_target() | :latest_own, String.t()}
          | {:error, :usage}
          | {:error, :invalid_tag, String.t()}
  def parse_edit(args) do
    case trim_arg(args) do
      "" ->
        {:error, :usage}

      trimmed ->
        {first, rest} = split_first_token(trimmed)
        parse_edit_tokens(first, rest, trimmed)
    end
  end

  @doc """
  Parses `/delete [#N]` arguments while preserving backwards compatibility with
  zero-argument `/delete`.

  Unexpected or invalid arguments never silently fall back to deleting the
  latest own message.
  """
  @spec parse_delete(String.t() | nil) ::
          {:ok, tag_target() | :latest_own}
          | {:error, :usage}
          | {:error, :invalid_tag, String.t()}
  def parse_delete(args) do
    case trim_arg(args) do
      "" ->
        {:ok, :latest_own}

      trimmed ->
        parse_single_tag_arg(trimmed)
    end
  end

  @doc """
  Parses `/view [#N]` arguments to open the image lightbox.
  """
  @spec parse_view(String.t() | nil) ::
          {:ok, tag_target() | :latest_with_attachment}
          | {:error, :usage}
          | {:error, :invalid_tag, String.t()}
  def parse_view(args) do
    case trim_arg(args) do
      "" ->
        {:ok, :latest_with_attachment}

      trimmed ->
        parse_single_tag_arg(trimmed)
    end
  end

  @doc """
  Parses `/bell [on|off|mentions|all]` arguments (`on` maps to `:mentions`).
  """
  @spec parse_bell(String.t() | nil) ::
          {:ok, :show | :off | :mentions | :all}
          | {:error, :invalid_mode, String.t()}
  def parse_bell(args) do
    trimmed = trim_arg(args)

    case String.downcase(trimmed) do
      "" -> {:ok, :show}
      "on" -> {:ok, :mentions}
      "off" -> {:ok, :off}
      "mentions" -> {:ok, :mentions}
      "all" -> {:ok, :all}
      _other -> {:error, :invalid_mode, trimmed}
    end
  end

  @doc """
  Parses `/nick <display_name|clear>` arguments.
  """
  @spec parse_nick(String.t() | nil) :: {:ok, :show | nil | String.t()}
  def parse_nick(args), do: parse_clearable_text(args)

  @doc """
  Parses `/status <text|clear>` arguments.
  """
  @spec parse_status(String.t() | nil) :: {:ok, :show | nil | String.t()}
  def parse_status(args), do: parse_clearable_text(args)

  @doc """
  Parses `/imgproto [auto|halfblocks|kitty|sixel|iterm2|off]` arguments.
  """
  @spec parse_imgproto(String.t() | nil) ::
          {:ok, :show | :auto | :halfblocks | :kitty | :sixel | :iterm2 | :off}
          | {:error, :invalid_protocol, String.t()}
  def parse_imgproto(args) do
    trimmed = trim_arg(args)

    case String.downcase(trimmed) do
      "" -> {:ok, :show}
      "auto" -> {:ok, :auto}
      "halfblocks" -> {:ok, :halfblocks}
      "kitty" -> {:ok, :kitty}
      "sixel" -> {:ok, :sixel}
      "iterm2" -> {:ok, :iterm2}
      "off" -> {:ok, :off}
      _other -> {:error, :invalid_protocol, trimmed}
    end
  end

  defp parse_react_tokens(first, rest) do
    cond do
      MessageTags.numeric_tag_token?(first) ->
        parse_tagged_react(first, rest)

      rest == "" ->
        {:ok, :latest, first}

      String.starts_with?(first, "#") ->
        {:error, :invalid_tag, first}

      true ->
        {:error, :usage}
    end
  end

  defp parse_tagged_react(token, rest) do
    case MessageTags.parse_tag(token) do
      {:ok, n} when rest != "" -> {:ok, {:tag, n}, rest}
      {:ok, _n} -> {:error, :usage}
      :error -> {:error, :invalid_tag, token}
    end
  end

  defp parse_reply_tokens(first, rest, trimmed) do
    if MessageTags.numeric_tag_token?(first) do
      case MessageTags.parse_tag(first) do
        {:ok, n} -> {:ok, {:tag, n}, blank_to_nil(rest)}
        :error -> {:error, :invalid_tag, first}
      end
    else
      {:ok, :latest, trimmed}
    end
  end

  defp parse_edit_tokens(first, rest, trimmed) do
    if MessageTags.numeric_tag_token?(first) do
      case MessageTags.parse_tag(first) do
        {:ok, n} when rest != "" -> {:ok, {:tag, n}, rest}
        {:ok, _n} -> {:error, :usage}
        :error -> {:error, :invalid_tag, first}
      end
    else
      {:ok, :latest_own, trimmed}
    end
  end

  defp parse_single_tag_arg(trimmed) do
    case split_first_token(trimmed) do
      {first, ""} ->
        if MessageTags.numeric_tag_token?(first) do
          parse_positive_tag(first)
        else
          {:error, :usage}
        end

      _ ->
        {:error, :usage}
    end
  end

  defp parse_positive_tag(token) do
    case MessageTags.parse_tag(token) do
      {:ok, n} -> {:ok, {:tag, n}}
      :error -> {:error, :invalid_tag, token}
    end
  end

  defp parse_clearable_text(args) do
    trimmed = trim_arg(args)

    cond do
      trimmed == "" -> {:ok, :show}
      String.downcase(trimmed) == "clear" -> {:ok, nil}
      true -> {:ok, trimmed}
    end
  end

  defp trim_arg(args) when is_binary(args), do: String.trim(args)
  defp trim_arg(_), do: ""

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(text), do: text

  defp split_first_token(text) do
    case String.split(text, ~r/\s+/, parts: 2) do
      [first] -> {first, ""}
      [first, rest] -> {first, String.trim(rest)}
    end
  end
end
