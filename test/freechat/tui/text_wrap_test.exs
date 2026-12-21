defmodule Freechat.TUI.TextWrapTest do
  use ExUnit.Case, async: true

  alias ExRatatui.CellSession
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.Paragraph
  alias Freechat.Chat.Emojis
  alias Freechat.TUI.TextWrap

  describe "grapheme_width/1 and display_width/1" do
    test "measures ASCII, controls, combining marks, NBSP, CJK, and emojis accurately" do
      assert TextWrap.display_width("") == 0
      assert TextWrap.display_width("hello") == 5
      assert TextWrap.display_width("\t\r\e") == 0
      assert TextWrap.grapheme_width("\u00A0") == 1
      assert TextWrap.display_width("e\u{0301}") == 1
      assert TextWrap.display_width("│ ↳ ● ▸ · —") == 11

      # Wide CJK / Hangul / Fullwidth
      assert TextWrap.display_width("你好") == 4
      assert TextWrap.display_width("한글") == 4
      assert TextWrap.display_width("Ａ！") == 4

      # Emojis: quick reactions, VS16, ZWJ, skin-tone, flags, keycaps, VS15
      for emoji <- Emojis.quick_reactions() do
        assert TextWrap.grapheme_width(emoji) == 2, "expected width 2 for #{inspect(emoji)}"
      end

      assert TextWrap.grapheme_width("👨‍👩‍👧‍👦") == 2
      assert TextWrap.grapheme_width("👩‍💻") == 2
      assert TextWrap.grapheme_width("👍🏽") == 2
      assert TextWrap.grapheme_width("🇺🇸") == 2
      assert TextWrap.grapheme_width("1️⃣") == 2
      assert TextWrap.grapheme_width("❤\u{FE0E}") == 1
      assert TextWrap.grapheme_width("❤️") == 2
    end
  end

  describe "split_lines/1 and sanitize_single_line/1" do
    test "normalizes CRLF/CR/tabs, strips control bytes, and produces Span-safe lines" do
      assert TextWrap.split_lines(nil) == [""]
      assert TextWrap.split_lines("") == [""]
      assert TextWrap.split_lines("a\r\nb\nc\rd\te") == ["a", "b", "cd  e"]
      assert TextWrap.split_lines("safe\e[31m\x07\nnext\x7fline") == ["safe[31m", "nextline"]
      assert TextWrap.split_lines(<<0xFF, "ok\nline2">>) == ["ok", "line2"]

      # Every output line is guaranteed safe for ExRatatui.Text.Span.new/2
      for line <- TextWrap.split_lines("first\r\nsecond\n\tthird\e[0m\n") do
        assert %Span{} = Span.new(line)
      end
    end

    test "sanitizes single-line strings for headers, quotes, and sidebars" do
      assert TextWrap.sanitize_single_line(nil) == ""
      assert TextWrap.sanitize_single_line("  hello\r\nworld\t!\e[31m\a  ") == "hello world ![31m"
      assert TextWrap.sanitize_single_line("Alice · 🚀 你好") == "Alice · 🚀 你好"
    end
  end

  describe "truncate_width/2" do
    test "truncates strictly within display width on grapheme boundaries" do
      assert TextWrap.truncate_width(nil, 10) == ""
      assert TextWrap.truncate_width("hello", 0) == ""
      assert TextWrap.truncate_width("hello", -1) == ""
      assert TextWrap.truncate_width("hello", 5) == "hello"
      assert TextWrap.truncate_width("hello world", 5) == "hell…"
      assert TextWrap.truncate_width("hello world", 1) == "h"

      # Wide characters & emojis never exceed max_cols
      trunc_cjk = TextWrap.truncate_width("你好世界测试", 5)
      assert TextWrap.display_width(trunc_cjk) <= 5
      assert String.ends_with?(trunc_cjk, "…")

      trunc_emoji = TextWrap.truncate_width("👍👍👍👍", 5)
      assert TextWrap.display_width(trunc_emoji) <= 5
      assert trunc_emoji == "👍👍…"

      assert TextWrap.truncate_width("👍", 1) == ""
    end
  end

  describe "wrapped row counting" do
    test "counts word-wrapped, multi-line, wide-char, and cross-span rows accurately" do
      assert TextWrap.wrapped_string_rows("", 10) == 1
      assert TextWrap.wrapped_string_rows("   ", 10) == 1
      assert TextWrap.wrapped_string_rows("hello world", 11) == 1
      assert TextWrap.wrapped_string_rows("hello world", 10) == 2
      assert TextWrap.wrapped_string_rows("https://example.com/very/long/path", 10) == 4
      assert TextWrap.wrapped_string_rows("你好世界", 4) == 2
      assert TextWrap.wrapped_string_rows("👍👍👍", 4) == 2
      assert TextWrap.wrapped_text_rows("line 1\r\nline 2\nline 3", 20) == 3

      # Cross-span wrapping matches Ratatui
      line = Line.new([Span.new("hello"), Span.new("world!")])
      assert TextWrap.wrapped_line_rows(line, 8) == 2
      assert TextWrap.wrapped_lines_rows([line, Line.new([Span.new("ok")])], 8) == 3
      assert TextWrap.wrapped_lines_rows([], 8) == 0
    end

    test "never undercounts rows rendered by real Ratatui Paragraph(wrap: true)" do
      samples = [
        "short text",
        "hello world from freechat ssh tui",
        "👍👍👍👍👍 emoji reaction row",
        "你好世界测试多字节字符换行",
        "│ ↳ alice: quoted preview with https://example.com/really-long-url-segment"
      ]

      for sample <- samples, width <- [8, 12, 20] do
        line = Line.new([Span.new(sample)])
        estimated = TextWrap.wrapped_line_rows(line, width)
        session = CellSession.new(width, 20)
        para = %Paragraph{text: [line], wrap: true}
        :ok = CellSession.draw(session, [{para, %Rect{x: 0, y: 0, width: width, height: 20}}])
        snap = CellSession.take_cells(session)
        :ok = CellSession.close(session)

        rendered_rows =
          snap.cells
          |> Enum.chunk_every(width)
          |> Enum.reverse()
          |> Enum.drop_while(fn row -> Enum.all?(row, &(&1.symbol == " ")) end)
          |> length()
          |> max(1)

        assert estimated >= rendered_rows,
               "undercounted #{inspect(sample)} at width=#{width}: est=#{estimated} < rendered=#{rendered_rows}"
      end
    end

    test "never undercounts real Ratatui Paragraph(wrap: true) on leading, interior, and trailing whitespace" do
      assert TextWrap.wrapped_string_rows("   leading spaces   and trailing   ", 4) == 9
      assert TextWrap.wrapped_string_rows("   leading spaces   and trailing   ", 6) == 7
      assert TextWrap.wrapped_string_rows("   leading spaces   and trailing   ", 8) == 6
      assert TextWrap.wrapped_string_rows("   leading spaces   and trailing   ", 10) == 4

      samples = [
        "   leading spaces   and trailing   ",
        "   abcd",
        "   abcde",
        "     hi",
        "       hi",
        "         hi",
        "  hello world",
        "    hello world",
        "      hello world",
        "a    abcd",
        "a     abcd",
        "a       hi",
        "a       ",
        "a          ",
        "a   b   ",
        "  你好世界",
        "   👍👍👍"
      ]

      for sample <- samples, width <- [4, 6, 8, 10, 12] do
        line = Line.new([Span.new(sample)])
        estimated = TextWrap.wrapped_line_rows(line, width)
        session = CellSession.new(width, 25)

        para = %Paragraph{
          text: [line, Line.new([Span.new("X")])],
          wrap: true
        }

        :ok = CellSession.draw(session, [{para, %Rect{x: 0, y: 0, width: width, height: 25}}])
        snap = CellSession.take_cells(session)
        :ok = CellSession.close(session)

        rows =
          snap.cells
          |> Enum.chunk_every(width)
          |> Enum.map(fn row -> Enum.map_join(row, "", & &1.symbol) end)

        rendered_rows = Enum.find_index(rows, &(String.trim(&1) == "X"))

        assert is_integer(rendered_rows)

        assert estimated >= rendered_rows,
               "undercounted #{inspect(sample)} at width=#{width}: est=#{estimated} < rendered=#{rendered_rows}"
      end
    end
  end
end
