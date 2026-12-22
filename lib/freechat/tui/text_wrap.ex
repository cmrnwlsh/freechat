defmodule Freechat.TUI.TextWrap do
  @moduledoc """
  Pure-Elixir terminal display width, sanitization, width-safe truncation, and
  word-wrapped row count helpers calibrated to Ratatui 0.30.2
  `Paragraph(wrap: true)` (`Wrap { trim: true }`) and `unicode-width 0.2.3`.
  """

  alias ExRatatui.Text.Line

  @zero_width_ranges [
    0x0000..0x001F,
    0x007F..0x009F,
    0x0300..0x036F,
    0x1AB0..0x1AFF,
    0x1DC0..0x1DFF,
    0x200B..0x200F,
    0x202A..0x202E,
    0x2060..0x206F,
    0x20D0..0x20FF,
    0xFE00..0xFE0F,
    0xFE20..0xFE2F,
    0xFEFF..0xFEFF,
    0xE0100..0xE01EF
  ]

  @wide_ranges [
    0x1100..0x115F,
    0x231A..0x231B,
    0x2329..0x232A,
    0x23E9..0x23EC,
    0x25FD..0x25FE,
    0x2614..0x2615,
    0x2648..0x2653,
    0x26AA..0x26AB,
    0x26BD..0x26BE,
    0x26C4..0x26C5,
    0x26F2..0x26F3,
    0x270A..0x270B,
    0x2753..0x2755,
    0x2795..0x2797,
    0x2B1B..0x2B1C,
    0x2E80..0x303E,
    0x3041..0x33FF,
    0x3400..0x4DBF,
    0x4E00..0xA4CF,
    0xA960..0xA97C,
    0xAC00..0xD7A3,
    0xF900..0xFAFF,
    0xFE10..0xFE19,
    0xFE30..0xFE6F,
    0xFF01..0xFF60,
    0xFFE0..0xFFE6,
    0x1F191..0x1F19A,
    0x1F1E6..0x1F1FF,
    0x1F200..0x1F2FF,
    0x1F300..0x1F64F,
    0x1F680..0x1F6FF,
    0x1F7E0..0x1F7EB,
    0x1F900..0x1FAFF,
    0x20000..0x3FFFD
  ]

  @wide_singles MapSet.new([
                  0x23F0,
                  0x23F3,
                  0x267F,
                  0x2693,
                  0x26A1,
                  0x26CE,
                  0x26D4,
                  0x26EA,
                  0x26F5,
                  0x26FA,
                  0x26FD,
                  0x2705,
                  0x2728,
                  0x274C,
                  0x274E,
                  0x2757,
                  0x27B0,
                  0x27BF,
                  0x2B50,
                  0x2B55,
                  0x1F004,
                  0x1F0CF,
                  0x1F18E
                ])

  @doc """
  Normalizes line endings (`\\r\\n` -> `\\n`), strips stray `\\r` and control
  characters, expands tabs (`\\t` -> two spaces), and splits into a non-empty
  list of newline-free strings safe for `ExRatatui.Text.Span.new/2`.
  """
  @spec split_lines(String.t() | nil) :: [String.t()]
  def split_lines(nil), do: [""]

  def split_lines(text) when is_binary(text) do
    text
    |> drop_invalid_utf8()
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "")
    |> String.replace("\t", "  ")
    |> strip_controls_keeping_newline()
    |> String.split("\n")
  end

  def split_lines(_other), do: [""]

  @doc """
  Sanitizes text into a single newline-free, control-character-free line safe
  for headers, reply quotes, and sidebar entries.
  """
  @spec sanitize_single_line(String.t() | nil) :: String.t()
  def sanitize_single_line(nil), do: ""

  def sanitize_single_line(text) when is_binary(text) do
    text
    |> drop_invalid_utf8()
    |> String.replace(~r/[\r\n\t]+/, " ")
    |> strip_all_controls()
    |> String.trim()
  end

  def sanitize_single_line(_other), do: ""

  @doc """
  Sanitizes bracketed-paste text for the TUI composer: drops invalid UTF-8,
  collapses newlines and tabs into spaces, strips C0/DEL/C1 and Unicode bidi
  control characters, and caps length at `max_chars` graphemes.
  """
  @spec sanitize_paste(term(), integer(), integer() | nil) :: String.t()
  def sanitize_paste(content, max_chars, max_bytes \\ 16_384)

  def sanitize_paste(content, max_chars, max_bytes)
      when is_binary(content) and is_integer(max_chars) and max_chars > 0 do
    capped =
      if is_integer(max_bytes) and max_bytes > 0 and byte_size(content) > max_bytes do
        truncate_utf8_bytes(content, max_bytes)
      else
        content
      end

    if is_integer(max_bytes) and max_bytes <= 0 do
      ""
    else
      capped
      |> drop_invalid_utf8()
      |> String.replace(~r/(?:\r\n|\r|\n|\t)+/, " ")
      |> strip_input_controls()
      |> String.slice(0, max_chars)
    end
  end

  def sanitize_paste(_content, _max_chars, _max_bytes), do: ""

  @doc """
  Returns `true` when `code` is a valid UTF-8 single-grapheme key free of
  C0/DEL/C1 and Unicode bidi control codepoints.
  """
  @spec safe_printable_key?(term()) :: boolean()
  def safe_printable_key?(code) when is_binary(code) do
    String.valid?(code) and String.length(code) == 1 and not contains_input_control?(code)
  end

  def safe_printable_key?(_code), do: false

  @doc """
  Truncates `text` on grapheme boundaries so `display_width(result) <= max_cols`,
  appending `"…"` when truncated and `max_cols >= 2`.
  """
  @spec truncate_width(String.t() | nil, integer()) :: String.t()
  def truncate_width(nil, _max_cols), do: ""
  def truncate_width(_text, max_cols) when not is_integer(max_cols) or max_cols <= 0, do: ""

  def truncate_width(text, max_cols) when is_binary(text) do
    clean = drop_invalid_utf8(text)

    if display_width(clean) <= max_cols do
      clean
    else
      do_truncate_width(clean, max_cols)
    end
  end

  def truncate_width(_other, _max_cols), do: ""

  @doc "Returns the terminal cell width of `str` (summing UAX #29 grapheme cluster widths)."
  @spec display_width(String.t()) :: non_neg_integer()
  def display_width(str) when is_binary(str) do
    str
    |> drop_invalid_utf8()
    |> String.graphemes()
    |> Enum.reduce(0, &(&2 + grapheme_width(&1)))
  end

  @doc "Returns the terminal cell width (0, 1, or 2) of a single grapheme cluster."
  @spec grapheme_width(String.t()) :: 0 | 1 | 2
  def grapheme_width(<<c>>) when c in 0x20..0x7E, do: 1
  def grapheme_width(<<c>>) when c < 0x20 or c == 0x7F, do: 0

  def grapheme_width(grapheme) when is_binary(grapheme) do
    case String.to_charlist(grapheme) do
      [] -> 0
      [cp] -> codepoint_width(cp)
      [first | rest] -> cluster_width(first, rest)
    end
  end

  @doc "Counts rendered rows for a list of `%ExRatatui.Text.Line{}` wrapped at `max_width`."
  @spec wrapped_lines_rows([Line.t()], pos_integer()) :: non_neg_integer()
  def wrapped_lines_rows(lines, max_width) when is_list(lines) do
    w = max(max_width, 1)
    Enum.reduce(lines, 0, &(&2 + wrapped_line_rows(&1, w)))
  end

  @doc "Counts rendered rows for a single `%ExRatatui.Text.Line{}` wrapped at `max_width`."
  @spec wrapped_line_rows(Line.t(), pos_integer()) :: pos_integer()
  def wrapped_line_rows(%Line{spans: spans}, max_width) do
    spans
    |> Enum.map_join("", & &1.content)
    |> wrapped_string_rows(max(max_width, 1))
  end

  @doc "Counts rendered rows for a plain (possibly multi-line) string wrapped at `max_width`."
  @spec wrapped_text_rows(String.t(), pos_integer()) :: pos_integer()
  def wrapped_text_rows(text, max_width) when is_binary(text) do
    w = max(max_width, 1)

    text
    |> split_lines()
    |> Enum.reduce(0, &(&2 + wrapped_string_rows(&1, w)))
  end

  @doc "Counts rendered rows for a single newline-free string wrapped at `max_width`."
  @spec wrapped_string_rows(String.t(), pos_integer()) :: pos_integer()
  def wrapped_string_rows(str, max_width) when is_binary(str) do
    w = max(max_width, 1)

    str
    |> drop_invalid_utf8()
    |> String.graphemes()
    |> tokenize_graphemes()
    |> place_tokens(w, 1, 0, 0)
  end

  defp do_truncate_width(clean, max_cols) when max_cols >= 2 do
    prefix = take_within_width(String.graphemes(clean), max_cols - 1, 0, [])
    prefix <> "…"
  end

  defp do_truncate_width(clean, _max_cols) do
    take_within_width(String.graphemes(clean), 1, 0, [])
  end

  defp take_within_width([], _limit, _used, acc) do
    acc |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp take_within_width([grapheme | rest], limit, used, acc) do
    gw = grapheme_width(grapheme)

    if used + gw <= limit do
      take_within_width(rest, limit, used + gw, [grapheme | acc])
    else
      acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp drop_invalid_utf8(bin) do
    if String.valid?(bin) do
      bin
    else
      bin
      |> String.chunk(:valid)
      |> Enum.filter(&String.valid?/1)
      |> IO.iodata_to_binary()
    end
  end

  defp strip_controls_keeping_newline(str) do
    for <<cp::utf8 <- str>>,
        cp == ?\n or not bidi_or_line_control?(cp),
        into: "",
        do: <<cp::utf8>>
  end

  defp strip_all_controls(str) do
    for <<cp::utf8 <- str>>,
        not bidi_or_line_control?(cp),
        into: "",
        do: <<cp::utf8>>
  end

  defp strip_input_controls(str) do
    for <<cp::utf8 <- str>>,
        not input_control_codepoint?(cp),
        into: "",
        do: <<cp::utf8>>
  end

  defp contains_input_control?(<<cp::utf8, rest::binary>>) do
    input_control_codepoint?(cp) or contains_input_control?(rest)
  end

  defp contains_input_control?(<<>>), do: false

  defp bidi_or_line_control?(cp) do
    cp <= 0x1F or
      (cp >= 0x7F and cp <= 0x9F) or
      cp in [0x061C, 0x200E, 0x200F, 0x2028, 0x2029] or
      cp in 0x202A..0x202E or
      cp in 0x2066..0x2069
  end

  defp input_control_codepoint?(cp), do: bidi_or_line_control?(cp)

  defp truncate_utf8_bytes(bin, max_bytes) do
    slice = binary_part(bin, 0, max_bytes)

    if String.valid?(slice) do
      slice
    else
      slice |> String.chunk(:valid) |> Enum.filter(&String.valid?/1) |> IO.iodata_to_binary()
    end
  end

  defp cluster_width(first, rest) do
    cond do
      0xFE0E in rest -> if wide_codepoint?(first), do: 2, else: 1
      emoji_cluster_modifier?(first, rest) -> 2
      true -> codepoint_width(first)
    end
  end

  defp emoji_cluster_modifier?(first, rest) do
    0x200D in rest or 0x20E3 in rest or
      (0xFE0F in rest and emoji_vs16_base?(first)) or
      Enum.any?(rest, &(&1 in 0x1F3FB..0x1F3FF))
  end

  defp emoji_vs16_base?(cp), do: cp >= 0x2000 or cp in [0x00A9, 0x00AE]

  defp codepoint_width(cp) do
    cond do
      Enum.any?(@zero_width_ranges, &(cp in &1)) -> 0
      wide_codepoint?(cp) -> 2
      true -> 1
    end
  end

  defp wide_codepoint?(cp) do
    MapSet.member?(@wide_singles, cp) or Enum.any?(@wide_ranges, &(cp in &1))
  end

  defp tokenize_graphemes(graphemes) do
    graphemes
    |> Enum.chunk_by(&whitespace_grapheme?/1)
    |> Enum.map(&build_token/1)
  end

  defp build_token(chunk) do
    widths = Enum.map(chunk, &grapheme_width/1)

    if whitespace_grapheme?(hd(chunk)) do
      {:ws, Enum.sum(widths)}
    else
      {:word, widths}
    end
  end

  # NBSP (U+00A0) is intentionally excluded to match Ratatui WordWrapper.
  defp whitespace_grapheme?(g) when g in [" ", "\t", "\r"], do: true

  defp whitespace_grapheme?(<<cp::utf8>>),
    do: cp in 0x2000..0x200A or cp in [0x1680, 0x202F, 0x205F, 0x3000]

  defp whitespace_grapheme?(_), do: false

  defp place_tokens([], _max_w, rows, _cur_w, _pending_ws), do: rows

  defp place_tokens([{:ws, w} | rest], max_w, rows, cur_w, pending_ws) do
    place_ws(w, rest, max_w, rows, cur_w, pending_ws)
  end

  defp place_tokens([{:word, gws} | rest], max_w, rows, cur_w, pending_ws) do
    place_word(gws, rest, max_w, rows, cur_w, pending_ws)
  end

  defp place_ws(w, rest, max_w, rows, 0, pending_ws) do
    place_tokens(rest, max_w, rows, 0, rem(pending_ws + w, max_w))
  end

  defp place_ws(w, rest, max_w, rows, cur_w, pending_ws) do
    total = cur_w + pending_ws + w

    cond do
      total <= max_w ->
        place_tokens(rest, max_w, rows, cur_w, pending_ws + w)

      rest == [] and total == max_w + 1 ->
        rows

      true ->
        leftover = rem(total - max_w - 1, max_w)
        place_tokens(rest, max_w, rows + 1, 0, leftover)
    end
  end

  defp place_word(gws, rest, max_w, rows, 0, pending_ws) do
    word_w = Enum.sum(gws)

    cond do
      pending_ws + word_w <= max_w ->
        place_tokens(rest, max_w, rows, word_w, 0)

      word_w <= max_w ->
        place_tokens(rest, max_w, rows + 1, word_w, 0)

      true ->
        start_rows = if pending_ws > 0, do: rows + 1, else: rows
        {rows2, cur_w2} = break_long_word(gws, max_w, start_rows, 0)
        place_tokens(rest, max_w, rows2, cur_w2, 0)
    end
  end

  defp place_word(gws, rest, max_w, rows, cur_w, pending_ws) do
    word_w = Enum.sum(gws)

    cond do
      cur_w + pending_ws + word_w <= max_w ->
        place_tokens(rest, max_w, rows, cur_w + pending_ws + word_w, 0)

      word_w <= max_w ->
        place_tokens(rest, max_w, rows + 1, word_w, 0)

      true ->
        {rows2, cur_w2} = break_long_word(gws, max_w, rows + 1, 0)
        place_tokens(rest, max_w, rows2, cur_w2, 0)
    end
  end

  defp break_long_word([], _max_w, rows, cur_w), do: {rows, cur_w}

  defp break_long_word([gw | rest], max_w, rows, cur_w) do
    cond do
      gw > max_w -> break_long_word(rest, max_w, rows, cur_w)
      cur_w > 0 and cur_w + gw > max_w -> break_long_word(rest, max_w, rows + 1, gw)
      true -> break_long_word(rest, max_w, rows, cur_w + gw)
    end
  end
end
