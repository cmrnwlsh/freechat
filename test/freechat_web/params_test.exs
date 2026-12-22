defmodule FreechatWeb.ParamsTest do
  use ExUnit.Case, async: true

  alias FreechatWeb.Params

  describe "valid_utf8?/1" do
    test "accepts valid UTF-8 strings, nested maps, lists, and scalars" do
      assert Params.valid_utf8?("hello world")
      assert Params.valid_utf8?("emoji 👍 café")
      assert Params.valid_utf8?(%{"user" => %{"name" => "Alice", "tags" => ["a", "b"]}})
      assert Params.valid_utf8?([1, true, nil, :atom, %{"ok" => "yes"}])
      assert Params.valid_utf8?(42)
      assert Params.valid_utf8?(nil)
    end

    test "rejects invalid UTF-8 bytes in strings, map keys, map values, and lists" do
      bad = <<0xFF, 0xFE, 0x80>>

      refute Params.valid_utf8?(bad)
      refute Params.valid_utf8?(%{"name" => bad})
      refute Params.valid_utf8?(%{bad => "ok"})
      refute Params.valid_utf8?(%{"nested" => [%{"deep" => bad}]})
      refute Params.valid_utf8?(["valid", bad])
    end
  end
end
