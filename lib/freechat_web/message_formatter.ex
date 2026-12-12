defmodule FreechatWeb.MessageFormatter do
  @moduledoc """
  XSS-safe formatter converting chat message text into HTML with support for
  fenced code blocks, inline code, bold, italic, safe `http(s)` links, and
  `@username` mention badges.
  """

  alias Freechat.Accounts.User

  @fenced_code_regex ~r/```[a-zA-Z0-9_+-]*\r?\n([\s\S]*?)```/
  @inline_code_regex ~r/`([^`\n]+)`/
  @url_regex ~r/https?:\/\/[^\s<>"'\)]+/
  @bold_regex ~r/\*\*([^\*\n]+)\*\*/
  @italic_regex ~r/(^|[^\*])\*([^\*\n]+)\*(?!\*)/
  @mention_regex ~r/(^|[^a-zA-Z0-9_-])@([a-z0-9][a-z0-9_-]{1,23})/i

  @doc """
  Formats a plaintext/markdown chat message body into an HTML-safe `Phoenix.HTML.safe()` tuple.
  """
  @spec format(String.t() | nil, keyword()) :: Phoenix.HTML.safe()
  def format(body, opts \\ [])

  def format(body, opts) when is_binary(body) do
    current_username =
      opts
      |> Keyword.get(:current_username, "")
      |> User.normalize_username()

    html =
      body
      |> split_fenced_blocks()
      |> Enum.map_join("", fn
        {:code_block, code} ->
          escaped = escape_html(String.trim_trailing(code, "\n"))

          ~s(<pre class="mt-1.5 rounded-lg border border-zinc-800 bg-zinc-900/90 p-3 font-mono text-xs text-zinc-200 overflow-x-auto"><code>#{escaped}</code></pre>)

        {:text, text} ->
          format_inline(text, current_username)
      end)

    Phoenix.HTML.raw(html)
  end

  def format(_, _opts), do: Phoenix.HTML.raw("")

  defp split_fenced_blocks(body) do
    parts = Regex.split(@fenced_code_regex, body, include_captures: true)

    Enum.map(parts, fn part ->
      case Regex.run(@fenced_code_regex, part) do
        [_, code] -> {:code_block, code}
        _ -> {:text, part}
      end
    end)
  end

  defp format_inline(text, current_username) do
    @inline_code_regex
    |> Regex.split(text, include_captures: true)
    |> Enum.map_join("", fn segment ->
      case Regex.run(@inline_code_regex, segment) do
        [_, code] ->
          ~s(<code class="rounded bg-zinc-800/90 px-1.5 py-0.5 font-mono text-xs text-emerald-300">#{escape_html(code)}</code>)

        _ ->
          format_plain_segment(segment, current_username)
      end
    end)
  end

  defp format_plain_segment("", _current_username), do: ""

  defp format_plain_segment(segment, current_username) do
    @url_regex
    |> Regex.split(segment, include_captures: true)
    |> Enum.map_join("", fn chunk ->
      if Regex.match?(@url_regex, chunk) do
        escaped_url = escape_html(chunk)

        ~s(<a href="#{escaped_url}" target="_blank" rel="noopener noreferrer" class="text-indigo-400 underline hover:text-indigo-300">#{escaped_url}</a>)
      else
        chunk
        |> escape_html()
        |> apply_bold()
        |> apply_italic()
        |> apply_mentions(current_username)
      end
    end)
  end

  defp apply_bold(escaped) do
    Regex.replace(@bold_regex, escaped, fn _, inner ->
      ~s(<strong class="font-semibold text-white">#{inner}</strong>)
    end)
  end

  defp apply_italic(escaped) do
    Regex.replace(@italic_regex, escaped, fn _, prefix, inner ->
      ~s(#{prefix}<em class="italic text-zinc-100">#{inner}</em>)
    end)
  end

  defp apply_mentions(escaped, current_username) do
    Regex.replace(@mention_regex, escaped, fn _, prefix, username ->
      normalized = User.normalize_username(username)

      classes =
        if current_username != "" and normalized == current_username do
          "rounded bg-amber-500/20 border border-amber-400/40 px-1 py-0.5 font-semibold text-amber-200"
        else
          "rounded bg-indigo-500/15 px-1 py-0.5 font-medium text-indigo-300"
        end

      ~s(#{prefix}<span class="#{classes}">@#{username}</span>)
    end)
  end

  defp escape_html(text) do
    text
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
  end
end
