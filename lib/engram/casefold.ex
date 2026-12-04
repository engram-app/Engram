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
  """

  # Cased letters assigned after Unicode 15.1 (UnicodeData 15.1.0 vs 17.0.0,
  # field 13 differs): Cyrillic Tje, Latin Extended-D, Garay, Medefaidrin.
  @frozen [0x1C89, 0xA7CB, 0xA7CC, 0xA7CE, 0xA7D2, 0xA7D4, 0xA7DA, 0xA7DC] ++
            Enum.to_list(0x10D50..0x10D65) ++ Enum.to_list(0x16EA0..0x16EB8)

  @letters Enum.map(@frozen, &<<&1::utf8>>)

  @doc "The code points `downcase/1` leaves alone (cased letters new since 15.1)."
  def frozen, do: @frozen

  @spec downcase(String.t()) :: String.t()
  def downcase(text) when is_binary(text) do
    case :binary.matches(text, @letters) do
      [] -> String.downcase(text)
      found -> fold(text, found)
    end
  end

  # Each run between two frozen letters is lowercased on its own.
  defp fold(text, found) do
    {parts, from} =
      Enum.reduce(found, {[], 0}, fn {pos, len}, {acc, from} ->
        run = String.downcase(binary_part(text, from, pos - from))
        {[binary_part(text, pos, len), run | acc], pos + len}
      end)

    tail = String.downcase(binary_part(text, from, byte_size(text) - from))
    IO.iodata_to_binary(Enum.reverse([tail | parts]))
  end
end
