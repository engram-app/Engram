defmodule Engram.CasefoldTest do
  # The stored keys (name_ci_hmac, name_key, basename_hmac, path_ci_hmac,
  # type_hmac) hash the lowercased text, so the lowercasing must not move when
  # Elixir's Unicode tables do (15.1 -> 17.0 in Elixir 1.20).
  use ExUnit.Case, async: true

  alias Engram.Casefold

  test "55 letters new since Unicode 15.1 are left as they are" do
    assert length(Casefold.frozen()) == 55

    for cp <- Casefold.frozen() do
      s = <<cp::utf8>>
      assert Casefold.downcase(s) == s
      assert Casefold.downcase("A" <> s <> "B") == "a" <> s <> "b"
    end
  end

  test "everything else is String.downcase" do
    for s <- ["", "README.md", "Ünï Çode", "ǅ", "İstanbul", "ΑΣ", "ΑΣ Β", "日本語", "😀A"] do
      assert Casefold.downcase(s) == String.downcase(s)
    end
  end

  test "each run between frozen letters is lowercased on its own" do
    for s <- ["ΑΣ", "ΑΣΑ", "Ab Cd"] do
      assert Casefold.downcase(s <> "\u{10D50}") == String.downcase(s) <> "\u{10D50}"
      assert Casefold.downcase("\u{10D50}" <> s) == "\u{10D50}" <> String.downcase(s)
      both = String.downcase(s) <> "\u{10D50}" <> String.downcase(s)
      assert Casefold.downcase(s <> "\u{10D50}" <> s) == both
    end
  end

  test "the keys that hash a lowercased name use it" do
    fk = :crypto.strong_rand_bytes(32)
    name = "Garay \u{10D50}"

    assert Engram.Crypto.NameKeys.ci_hmac(fk, "d\0", name) ==
             Engram.Crypto.hmac_field(fk, "d\0" <> "garay \u{10D50}")

    assert Engram.Links.basename_key("a/#{name}.md") == "garay \u{10D50}"
    assert Engram.Notes.OkfFields.normalize_type("T\u{A7CE}") == "t\u{A7CE}"
  end
end
