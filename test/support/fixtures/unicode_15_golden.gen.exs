# One-off generator for test/support/fixtures/unicode_15_golden.json.gz, the
# text folding every stored key was computed with before Elixir 1.20: Elixir
# 1.17.3 (String.downcase/1, Unicode 15.1) on OTP 27.3.4.14 (:unicode
# normalization, Unicode 15.0), the release that wrote the keys in prod.
# `Engram.CasefoldTest` checks `Engram.Casefold` against it on whatever
# toolchain CI runs, so a Unicode bump that would move a key fails there.
# Plain Elixir, no deps: run it with the OLD toolchain only (it refuses any
# other), never regenerate it on a newer one.
#
#   mise exec elixir@1.17.3-otp-27 erlang@27.3.4.14 -- \
#     elixir test/support/fixtures/unicode_15_golden.gen.exs \
#     | gzip -9n > test/support/fixtures/unicode_15_golden.json.gz
#
# Output, every string as a list of code points:
#   toolchain: the versions it ran on;
#   downcase / nfkc / nfkd / type: for every scalar value whose single code
#     point output differs from itself, `{hex => output}` (type is
#     `OkfFields.normalize_type/1`: NFKC, then downcase);
#   strings: `[input, downcase, nfkc, nfkd, type]` for a fixed list, every
#     code point Unicode 16.0 or 17.0 changed between neighbours, and a seeded
#     random sample.

{15, 1, 0} = String.Unicode.version()
{15, 0} = :unicode_util.spec_version()
"27" = System.otp_release()

nfkc = &:unicode.characters_to_nfkc_binary/1
nfkd = &:unicode.characters_to_nfkd_binary/1
type = &(&1 |> String.normalize(:nfkc) |> String.downcase())

scalars = Enum.concat(0..0xD7FF, 0xE000..0x10FFFF)

# okf_fields used String.normalize/2, vaults :unicode: the same tables here.
for cp <- scalars, s = <<cp::utf8>> do
  true = String.normalize(s, :nfkc) == nfkc.(s) and String.normalize(s, :nfkd) == nfkd.(s)
end

# The code points whose case mapping, decomposition, combining class or
# composition Unicode 16.0/17.0 changed (UnicodeData.txt 15.x vs 17.0.0,
# the same lists `Engram.Casefold` freezes), plus a combining mark old and new.
changed =
  [0x1C89, 0xA7CB, 0xA7CC, 0xA7CE, 0xA7D2, 0xA7D4, 0xA7DA, 0xA7DC] ++
    Enum.to_list(0x10D50..0x10D65) ++
    Enum.to_list(0x16EA0..0x16EB8) ++
    [0x0897, 0xA7F1, 0x105C9, 0x105D2, 0x105DA, 0x105E4, 0x1138B, 0x1138E, 0x113B8] ++
    [0x113BB, 0x113C2, 0x113C5, 0x1612F, 0x16D63, 0x1E6E3, 0x1E6E6, 0x1E6F5] ++
    Enum.concat([
      0x1ACF..0x1ADD,
      0x1AE0..0x1AEB,
      0x10D69..0x10D6D,
      0x10EFA..0x10EFB,
      0x11382..0x11385,
      0x11390..0x11391,
      0x113C7..0x113C9,
      0x113CE..0x113D0,
      0x1611E..0x16129,
      0x16D67..0x16D6A,
      0x1CCD6..0x1CCF9,
      0x1E5EE..0x1E5EF,
      0x1E6EE..0x1E6EF
    ])

fixed = [
  "",
  "README.md",
  "Ünï Çode",
  "ǅ",
  "İstanbul",
  "ΑΣ",
  "ΑΣ Β",
  "ΣΑΣ.md",
  "日本語",
  "😀A",
  "ﬁle Ⅻ ①",
  "ẹ́",
  "각",
  "Zürich Notes",
  "Ørsted",
  "\u{105D2}̇",
  "Garay \u{10D50}",
  "T\u{A7CE}"
]

around =
  Enum.flat_map(changed, fn cp ->
    c = <<cp::utf8>>
    ["A" <> c <> "B", c <> "̇", "á" <> c <> "̣b", "ΑΣ" <> c <> "Σ", c <> c]
  end)

:rand.seed(:exsss, {15, 1, 0})
pool = changed ++ [0x0301, 0x0307, 0x0323, 0x0345, 0x1100, 0x1161, 0x11A8, 0x03A3]

pick = fn ->
  if :rand.uniform(2) == 1,
    do: Enum.random(pool),
    else: Enum.random(scalars)
end

random = for _ <- 1..3000, do: for(_ <- 1..:rand.uniform(6), into: "", do: <<pick.()::utf8>>)

json_list = fn s -> "[" <> (s |> String.to_charlist() |> Enum.join(",")) <> "]" end

table = fn fun ->
  body =
    for cp <- scalars, s = <<cp::utf8>>, r = fun.(s), r != s do
      ~s("#{Integer.to_string(cp, 16)}":) <> json_list.(r)
    end

  "{" <> Enum.join(body, ",\n") <> "}"
end

rows =
  for s <- fixed ++ around ++ random do
    "[" <>
      Enum.map_join([s, String.downcase(s), nfkc.(s), nfkd.(s), type.(s)], ",", json_list) <> "]"
  end

IO.puts("""
{"toolchain": {"elixir": "#{System.version()}", "otp": "#{System.otp_release()}", \
"elixir_unicode": "15.1.0", "otp_unicode": "15.0"},
"downcase": #{table.(&String.downcase/1)},
"nfkc": #{table.(nfkc)},
"nfkd": #{table.(nfkd)},
"type": #{table.(type)},
"strings": [#{Enum.join(rows, ",\n")}]}\
""")
