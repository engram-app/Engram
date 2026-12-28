defmodule Engram.Email.UntrustedNameTest do
  use ExUnit.Case, async: true

  alias Engram.Email.UntrustedName

  @zwsp "\u200B"

  test "an ordinary name is untouched" do
    for name <- ["ChatGPT", "Ada's MacBook Pro", "開発用ノート", "CI key (staging)"],
        do: assert(UntrustedName.clean(name) == name)
  end

  test "nothing to show is nil" do
    for name <- [nil, "", "  ", "\n\t", "\u200B\u202E"],
        do: assert(UntrustedName.clean(name) == nil)
  end

  test "one line, no control, direction or private-use characters" do
    assert UntrustedName.clean("a\r\nBcc:  x\u2028y") == "a Bcc: x y"
    assert UntrustedName.clean("safe\u202Eexe\uE000link\uE000") == "safeexelink"
  end

  test "nothing a mail app turns into a link" do
    clean = UntrustedName.clean("Go to https://evil.example/a or me@evil.example")
    for link <- ["https://", "evil.example", "me@evil"], do: refute(clean =~ link)
    assert String.replace(clean, @zwsp, "") == "Go to https://evil.example/a or me@evil.example"
  end

  test "capped, whatever a character is made of" do
    assert UntrustedName.clean(String.duplicate("a", 200)) == String.duplicate("a", 64) <> "…"
    zalgo = "a" <> String.duplicate("\u0301", 5_000)
    assert zalgo |> UntrustedName.clean() |> String.codepoints() |> length() <= 129
  end
end
