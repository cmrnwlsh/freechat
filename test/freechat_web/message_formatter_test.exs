defmodule FreechatWeb.MessageFormatterTest do
  use ExUnit.Case, async: true

  alias FreechatWeb.MessageFormatter

  defp render_html(body, opts \\ []) do
    body
    |> MessageFormatter.format(opts)
    |> Phoenix.HTML.safe_to_string()
  end

  test "formats markdown, safe links, fenced code, inline code, and mentions" do
    html =
      render_html(
        "Hey @alice and @bob, check **deploy** *notes* and `mix test` at https://example.com/docs",
        current_username: "alice"
      )

    assert html =~ ~s(<strong class="font-semibold text-white">deploy</strong>)
    assert html =~ ~s(<em class="italic text-zinc-100">notes</em>)

    assert html =~
             ~s(<code class="rounded bg-zinc-800/90 px-1.5 py-0.5 font-mono text-xs text-emerald-300">mix test</code>)

    assert html =~ ~s(href="https://example.com/docs")
    assert html =~ ~s(rel="noopener noreferrer")
    assert html =~ ~s(text-amber-200">@alice</span>)
    assert html =~ ~s(text-indigo-300">@bob</span>)

    fenced = render_html("Look:\n```elixir\nIO.puts(\"hi\")\n```")
    assert fenced =~ "<pre "
    assert fenced =~ "<code>"
    assert fenced =~ "IO.puts(&quot;hi&quot;)"
  end

  test "escapes XSS payloads and refuses javascript: URLs" do
    xss =
      render_html(
        "<script>alert(1)</script> <img src=x onerror=alert(1)> javascript:alert(1) `<b>code</b>`",
        current_username: "alice"
      )

    refute xss =~ "<script>"
    refute xss =~ "<img"
    refute xss =~ "<a "
    refute xss =~ "<b>"
    assert xss =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    assert xss =~ "&lt;b&gt;code&lt;/b&gt;"
  end
end
