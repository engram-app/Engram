defmodule Engram.Casefold do
  @moduledoc """
  `String.downcase/1` with the case mappings frozen at Unicode 15.1, for every
  string a stored key is computed from (`NameKeys.ci_hmac/3`, the link keys,
  `OkfFields.normalize_type/1`).

  A key is an HMAC of the lowercased text, so a runtime whose Unicode tables
  lowercase a character the old one left alone gives a different key for the
  same name: a stored row is then missed by the new code and a new row by the
  old code (a rolling deploy, a rollback). Elixir 1.20 moves Unicode from 15.1
  to 17.0; the only change to lowercase is 55 uppercase letters that did not
  exist in 15.1 (no existing mapping moved, `SpecialCasing` is identical).
  Leaving those 55 as they are makes the key the same on every Elixir.

  Final-sigma context is kept: each run between two frozen letters is
  lowercased on its own, and a 15.1 runtime treats those letters as uncased.
  """

  # Cased letters assigned after Unicode 15.1 (UnicodeData 15.1.0 vs 17.0.0,
  # field 13 differs): Cyrillic Tje, Latin Extended-D, Garay, Medefaidrin.
  @frozen [0x1C89, 0xA7CB, 0xA7CC, 0xA7CE, 0xA7D2, 0xA7D4, 0xA7DA, 0xA7DC] ++
            Enum.to_list(0x10D50..0x10D65) ++ Enum.to_list(0x16EA0..0x16EB8)

  @letters Enum.map(@frozen, &<<&1::utf8>>)
  @pattern :binary.compile_pattern(@letters)

  @doc "The code points `downcase/1` leaves alone (cased letters new since 15.1)."
  @spec frozen() :: [non_neg_integer()]
  def frozen, do: @frozen

  @spec downcase(String.t()) :: String.t()
  def downcase(text) when is_binary(text) do
    if :binary.match(text, @pattern) == :nomatch do
      String.downcase(text)
    else
      text
      |> String.split(@pattern, include_captures: true)
      |> Enum.map_join(fn part -> if part in @letters, do: part, else: String.downcase(part) end)
    end
  end
end
