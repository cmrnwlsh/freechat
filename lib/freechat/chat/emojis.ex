defmodule Freechat.Chat.Emojis do
  @moduledoc """
  Shared emoji reaction palette, ASCII shortcode normalization, and safe Unicode
  emoji validation shared across backend, Web UI, and SSH TUI.
  """

  @max_input_bytes 256
  @max_emoji_bytes 32

  @quick_reactions ["👍", "❤️", "😂", "🎉", "👀", "🔥", "🚀", "💯"]

  @shortcodes %{
    "+1" => "👍",
    "thumbsup" => "👍",
    "thumbs_up" => "👍",
    "-1" => "👎",
    "thumbsdown" => "👎",
    "thumbs_down" => "👎",
    "heart" => "❤️",
    "<3" => "❤️",
    "laugh" => "😂",
    "joy" => "😂",
    "tada" => "🎉",
    "party" => "🎉",
    "eyes" => "👀",
    "fire" => "🔥",
    "rocket" => "🚀",
    "100" => "💯",
    "check" => "✅",
    "white_check_mark" => "✅",
    "thinking" => "🤔",
    "clap" => "👏",
    "wave" => "👋",
    "pray" => "🙏",
    "smile" => "😄",
    "cry" => "😢",
    "sob" => "😭",
    "star" => "⭐",
    "sparkles" => "✨",
    "ship" => "🚢",
    "bug" => "🐛",
    "coffee" => "☕"
  }

  @control_regex ~r/\p{Cc}/u
  @whitespace_regex ~r/\s/u

  @emoji_ranges [
    0x1F000..0x1FAFF,
    0x2600..0x27BF,
    0x2300..0x23FF,
    0x2B00..0x2BFF,
    0x2190..0x21FF,
    0x3030..0x303D,
    0x3297..0x3299
  ]

  @emoji_singles [
    0x00A9,
    0x00AE,
    0x203C,
    0x2049,
    0x2122,
    0x2139,
    0x24C2,
    0x25AA,
    0x25AB,
    0x25B6,
    0x25C0,
    0x25FB,
    0x25FC,
    0x25FD,
    0x25FE,
    0x2934,
    0x2935
  ]

  @doc """
  Returns the default quick-reaction emoji palette.
  """
  @spec quick_reactions() :: [String.t()]
  def quick_reactions, do: @quick_reactions

  @doc """
  Returns the map of supported lowercase ASCII shortcodes to canonical emojis.
  """
  @spec shortcodes() :: %{String.t() => String.t()}
  def shortcodes, do: @shortcodes

  @doc """
  Normalizes an ASCII shortcode (with or without wrapping `:colons:`, case-insensitive)
  or validates a single-grapheme Unicode emoji string (`<= 32` bytes).
  """
  @spec normalize(term()) :: {:ok, String.t()} | {:error, :invalid_emoji}
  def normalize(raw) when is_binary(raw) do
    if valid_raw_input?(raw) do
      raw
      |> String.trim(" ")
      |> normalize_trimmed()
    else
      {:error, :invalid_emoji}
    end
  end

  def normalize(_), do: {:error, :invalid_emoji}

  defp valid_raw_input?(raw) do
    byte_size(raw) > 0 and byte_size(raw) <= @max_input_bytes and String.valid?(raw) and
      not Regex.match?(@control_regex, raw)
  end

  defp normalize_trimmed(""), do: {:error, :invalid_emoji}

  defp normalize_trimmed(trimmed) do
    if byte_size(trimmed) <= @max_emoji_bytes and not Regex.match?(@whitespace_regex, trimmed) do
      lookup_or_validate_emoji(trimmed)
    else
      {:error, :invalid_emoji}
    end
  end

  defp lookup_or_validate_emoji(trimmed) do
    case Map.fetch(@shortcodes, shortcode_key(trimmed)) do
      {:ok, emoji} ->
        {:ok, emoji}

      :error ->
        if valid_unicode_emoji?(trimmed), do: {:ok, trimmed}, else: {:error, :invalid_emoji}
    end
  end

  defp shortcode_key(trimmed) do
    trimmed
    |> strip_shortcode_colons()
    |> String.downcase()
  end

  defp strip_shortcode_colons(str) do
    if String.starts_with?(str, ":") and String.ends_with?(str, ":") and byte_size(str) > 2 do
      String.slice(str, 1..-2//1)
    else
      str
    end
  end

  defp valid_unicode_emoji?(str) do
    case String.graphemes(str) do
      [_single] ->
        cps = String.to_charlist(str)
        keycap_sequence?(cps) or tag_sequence?(cps) or valid_emoji_codepoints?(cps)

      _ ->
        false
    end
  end

  defp keycap_sequence?([base, 0x20E3]), do: keycap_base?(base)
  defp keycap_sequence?([base, 0xFE0F, 0x20E3]), do: keycap_base?(base)
  defp keycap_sequence?(_), do: false

  defp keycap_base?(cp), do: cp in ?0..?9 or cp in [?#, ?*]

  defp tag_sequence?([0x1F3F4, first | rest]) do
    tag_char?(first) and valid_tag_tail?(rest)
  end

  defp tag_sequence?(_), do: false

  defp valid_tag_tail?([0xE007F]), do: true

  defp valid_tag_tail?([cp | rest]) do
    tag_char?(cp) and valid_tag_tail?(rest)
  end

  defp valid_tag_tail?(_), do: false

  defp tag_char?(cp), do: cp in 0xE0030..0xE0039 or cp in 0xE0061..0xE007A

  defp valid_emoji_codepoints?([first | _] = cps) do
    emoji_base_codepoint?(first) and valid_zwj_and_vs_usage?(cps) and
      Enum.all?(cps, &allowed_emoji_codepoint?/1)
  end

  defp valid_emoji_codepoints?([]), do: false

  defp emoji_base_codepoint?(cp) do
    cp in @emoji_singles or Enum.any?(@emoji_ranges, &(cp in &1))
  end

  defp allowed_emoji_codepoint?(cp) do
    emoji_base_codepoint?(cp) or cp in [0x200D, 0xFE0F]
  end

  defp valid_zwj_and_vs_usage?([first | _] = cps) do
    first != 0x200D and List.last(cps) != 0x200D and not invalid_zwj_or_vs_pair?(cps)
  end

  defp invalid_zwj_or_vs_pair?([0x200D, 0x200D | _]), do: true
  defp invalid_zwj_or_vs_pair?([0xFE0F, 0xFE0F | _]), do: true
  defp invalid_zwj_or_vs_pair?([0x200D, 0xFE0F | _]), do: true
  defp invalid_zwj_or_vs_pair?([_ | rest]), do: invalid_zwj_or_vs_pair?(rest)
  defp invalid_zwj_or_vs_pair?([]), do: false
end
