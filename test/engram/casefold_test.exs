defmodule Engram.CasefoldTest do
  # The stored keys (name_ci_hmac, name_key, basename_hmac, path_ci_hmac,
  # type_hmac, frontmatter key/value hmacs, vault slugs) hash or store folded
  # text, so the folding must not move when the runtime's Unicode tables do
  # (Elixir 15.1 -> 17.0 and OTP 15.0 -> 17.0 in Elixir 1.20 / OTP 29).
  use ExUnit.Case, async: true

  alias Engram.Casefold
  alias Engram.Notes.OkfFields

  # What the release that wrote the keys computed (Elixir 1.17.3 / OTP 27);
  # how it was made: test/support/fixtures/unicode_15_golden.gen.exs.
  setup_all do
    golden =
      "test/support/fixtures/unicode_15_golden.json.gz"
      |> File.read!()
      |> :zlib.gunzip()
      |> :json.decode()

    %{golden: golden}
  end

  defp scalars, do: Enum.concat(0..0xD7FF, 0xE000..0x10FFFF)

  defp text(codepoints), do: List.to_string(codepoints)

  # Every scalar value against the golden table (absent means unchanged).
  defp exhaustive(golden, table, fun) do
    expected =
      Map.new(golden[table], fn {hex, cps} -> {String.to_integer(hex, 16), text(cps)} end)

    wrong =
      for cp <- scalars(),
          s = <<cp::utf8>>,
          fun.(s) != Map.get(expected, cp, s),
          do: Integer.to_string(cp, 16)

    assert wrong == [],
           "#{table} differs from Unicode 15 at #{Enum.join(Enum.take(wrong, 40), " ")}"
  end

  defp strings(golden, column, fun) do
    wrong =
      for row <- golden["strings"],
          [input | _] = row,
          s = text(input),
          fun.(s) != text(Enum.at(row, column)),
          do: s

    assert wrong == [], "#{length(wrong)} strings differ, first: #{inspect(Enum.take(wrong, 5))}"
  end

  test "the golden fixture is Elixir 1.17.3 / OTP 27 output", %{golden: golden} do
    assert golden["toolchain"]["elixir_unicode"] == "15.1.0"
    assert golden["toolchain"]["otp_unicode"] == "15.0"
    assert length(golden["strings"]) > 3000
  end

  test "downcase/1 is Unicode 15.1 String.downcase/1 for every code point", %{golden: golden} do
    exhaustive(golden, "downcase", &Casefold.downcase/1)
    strings(golden, 1, &Casefold.downcase/1)
  end

  test "normalize/2 is Unicode 15.0 NFKC and NFKD for every code point", %{golden: golden} do
    exhaustive(golden, "nfkc", &Casefold.normalize(&1, :nfkc))
    exhaustive(golden, "nfkd", &Casefold.normalize(&1, :nfkd))
    strings(golden, 2, &Casefold.normalize(&1, :nfkc))
    strings(golden, 3, &Casefold.normalize(&1, :nfkd))
  end

  test "OkfFields.normalize_type/1 (type and frontmatter hmacs) is the Unicode 15 one", %{
    golden: golden
  } do
    exhaustive(golden, "type", &OkfFields.normalize_type/1)
    strings(golden, 4, &OkfFields.normalize_type/1)
  end

  test "55 letters new since Unicode 15.1 are left as they are" do
    assert length(Casefold.frozen()) == 55

    for cp <- Casefold.frozen() do
      s = <<cp::utf8>>
      assert Casefold.downcase(s) == s
      assert Casefold.downcase("A" <> s <> "B") == "a" <> s <> "b"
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

  test "invalid bytes pass through, as String.normalize/2 passes them" do
    # Elixir 1.17 / OTP 27 output.
    assert Casefold.normalize(<<"ﬁ", 0xFF, "\u{1CCD6}ﬁ">>, :nfkc) == <<"fi", 0xFF, "\u{1CCD6}fi">>
    assert Casefold.normalize(<<"\u{1CCD6}", 0xC3>>, :nfkd) == <<"\u{1CCD6}", 0xC3>>
    assert Casefold.normalize(<<"Ab", 0xFF, "C">>, :nfkc) == <<"Ab", 0xFF, "C">>
  end

  test "the keys that hash a lowercased name use it" do
    fk = :crypto.strong_rand_bytes(32)
    name = "Garay \u{10D50}"

    assert Engram.Crypto.NameKeys.ci_hmac(fk, "d\0", name) ==
             Engram.Crypto.hmac_field(fk, "d\0" <> "garay \u{10D50}")

    assert Engram.Links.basename_key("a/#{name}.md") == "garay \u{10D50}"
    assert OkfFields.normalize_type("T\u{A7CE}") == "t\u{A7CE}"
    # Outlined letters (Unicode 16) decompose to ASCII under 17.0 NFKC.
    assert OkfFields.normalize_type("Draft\u{1CCD6}") == "draft\u{1CCD6}"

    assert Engram.Vector.FilterId.key_hmac(fk, "\u{A7F1}tatus") ==
             Engram.Crypto.hmac_field(fk, "fmk:\u{A7F1}tatus")
  end

  # The modules that compute or compare a stored key fold only through
  # `Engram.Casefold`; a direct call takes the runtime's tables. A text guard:
  # the behaviour itself is pinned by the golden tests above.
  @key_modules ~w(
    lib/engram/links.ex
    lib/engram/crypto/name_keys.ex
    lib/engram/notes/okf_fields.ex
    lib/engram/notes/flat_fields.ex
    lib/engram/notes/frontmatter_attrs.ex
    lib/engram/vaults.ex
    lib/engram/parsers/markdown.ex
    lib/engram/auth/email_normalizer.ex
    lib/engram/email/suppression.ex
    lib/engram/observability/posthog.ex
    lib/engram/release.ex
  )
  test "key modules fold only through Engram.Casefold" do
    direct =
      ~r/String\.(downcase|upcase|normalize)\b|:unicode\.characters_to_nf|:string\.(lowercase|casefold)/

    hits =
      for path <- @key_modules,
          {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          not String.starts_with?(String.trim_leading(line), "#"),
          Regex.match?(direct, line),
          do: "#{path}:#{n}"

    assert hits == []
  end
end
