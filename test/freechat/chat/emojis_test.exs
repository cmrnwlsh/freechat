defmodule Freechat.Chat.EmojisTest do
  use ExUnit.Case, async: true

  alias Freechat.Chat.Emojis

  describe "quick_reactions/0 and shortcodes/0" do
    test "returns default quick reaction palette and every entry normalizes cleanly" do
      palette = Emojis.quick_reactions()
      assert palette == ["👍", "❤️", "😂", "🎉", "👀", "🔥", "🚀", "💯"]

      for emoji <- palette do
        assert {:ok, ^emoji} = Emojis.normalize(emoji)
      end
    end

    test "exposes shortcode map whose values all normalize cleanly" do
      shortcodes = Emojis.shortcodes()
      assert is_map(shortcodes)
      assert map_size(shortcodes) >= 13

      for {code, emoji} <- shortcodes do
        assert {:ok, ^emoji} = Emojis.normalize(code)
        assert {:ok, ^emoji} = Emojis.normalize(":#{code}:")
        assert {:ok, ^emoji} = Emojis.normalize(emoji)
      end
    end
  end

  describe "normalize/1 shortcodes" do
    test "normalizes all documented shortcodes with or without colons, case-insensitively" do
      expected = [
        {"+1", "👍"},
        {"thumbsup", "👍"},
        {"heart", "❤️"},
        {"<3", "❤️"},
        {"laugh", "😂"},
        {"joy", "😂"},
        {"tada", "🎉"},
        {"eyes", "👀"},
        {"fire", "🔥"},
        {"rocket", "🚀"},
        {"100", "💯"},
        {"check", "✅"},
        {"thinking", "🤔"}
      ]

      for {code, emoji} <- expected do
        assert {:ok, ^emoji} = Emojis.normalize(code)
        assert {:ok, ^emoji} = Emojis.normalize(":#{code}:")
        assert {:ok, ^emoji} = Emojis.normalize(String.upcase(code))
        assert {:ok, ^emoji} = Emojis.normalize("  :#{String.upcase(code)}:  ")
      end

      assert {:ok, "👍"} = Emojis.normalize(":ThumbsUp:")
      assert {:ok, "❤️"} = Emojis.normalize("Heart")
    end

    test "rejects unbalanced, double, or bare colons" do
      for invalid <- [":fire", "fire:", "::fire::", ":", "::", ":::"] do
        assert {:error, :invalid_emoji} = Emojis.normalize(invalid)
      end
    end
  end

  describe "normalize/1 direct Unicode emojis" do
    test "accepts single-codepoint, VS16, skin-tone, keycap, flag, and ZWJ emojis" do
      valid_emojis = [
        "👍",
        "😂",
        "✅",
        "⭐",
        "☕",
        "🫧",
        "❤️",
        "❤",
        "✌️",
        "👍🏽",
        "1️⃣",
        "#️⃣",
        "*️⃣",
        "1⃣",
        "🇺🇸",
        "🏴󠁧󠁢󠁥󠁮󠁧󠁿",
        "🏴󠁧󠁢󠁳󠁣󠁴󠁿",
        "🏴󠁧󠁢󠁷󠁬󠁳󠁿",
        "👨‍💻",
        "👨‍👩‍👧‍👦",
        "🏳️‍🌈",
        "🐦‍🔥",
        "©",
        "™"
      ]

      for emoji <- valid_emojis do
        assert {:ok, ^emoji} = Emojis.normalize(emoji)
      end

      assert {:ok, "🔥"} = Emojis.normalize("  🔥  ")
    end
  end

  describe "normalize/1 rejections" do
    test "rejects empty, whitespace-only, non-binary, and invalid UTF-8 inputs" do
      for invalid <- ["", "   ", "\t", "\n", nil, 123, :fire, %{}, <<0xFF, 0xFE>>] do
        assert {:error, :invalid_emoji} = Emojis.normalize(invalid)
      end
    end

    test "rejects control characters and internal or non-ASCII whitespace" do
      for invalid <- [
            "👍\n",
            "👍\r\n",
            "👍\t",
            "👍\x00",
            "\e[31m🔥",
            "\a",
            "👍\u0085",
            "👍 🔥",
            "👍\u00A0🔥",
            "\u00A0👍\u00A0"
          ] do
        assert {:error, :invalid_emoji} = Emojis.normalize(invalid)
      end
    end

    test "rejects strings exceeding byte limit, multiple graphemes, plain text, and spoofing chars" do
      too_long_compound = "👩🏽‍❤️‍💋‍👨🏻"
      assert byte_size(too_long_compound) > 32

      for invalid <- [
            String.duplicate("👍", 9),
            too_long_compound,
            String.duplicate(" ", 260) <> "🔥",
            "👍👍",
            "👍a",
            "a👍",
            "hello",
            "x",
            "1",
            "!",
            ":unknown:",
            "<script>",
            "@alice",
            "é",
            "日",
            "\u200B",
            "\u200D",
            "\uFE0F",
            "\u202E",
            "👍\u202E",
            "👍\u200D",
            "\u200D👍",
            "👍\u200D\u200D🔥"
          ] do
        assert {:error, :invalid_emoji} = Emojis.normalize(invalid)
      end
    end

    test "rejects invisible Unicode tag smuggling and consecutive or misplaced VS16" do
      smuggled_and_bad_vs16 = [
        "👍" <> <<0xE0020::utf8>>,
        "👍" <> <<0xE0061::utf8>>,
        "👍" <> <<0xE0050::utf8, 0xE0057::utf8, 0xE004E::utf8, 0xE007F::utf8>>,
        "🏴" <> <<0xE003C::utf8, 0xE0073::utf8, 0xE007F::utf8>>,
        "🏴" <> <<0xE0050::utf8, 0xE0057::utf8, 0xE004E::utf8, 0xE007F::utf8>>,
        "🏴" <> <<0xE0067::utf8, 0xE0062::utf8>>,
        "🏴" <> <<0xE007F::utf8>>,
        "🏴" <> <<0xE0067::utf8, 0xE007F::utf8, 0xE007F::utf8>>,
        "👍\uFE0F\uFE0F",
        "👍\uFE0F\uFE0F\uFE0F",
        "👍\u200D\uFE0F🔥",
        "👍\uFE0F\uFE0F\u200D🔥",
        "👍\u200D\uFE0F"
      ]

      for invalid <- smuggled_and_bad_vs16 do
        assert {:error, :invalid_emoji} = Emojis.normalize(invalid)
      end
    end
  end
end
