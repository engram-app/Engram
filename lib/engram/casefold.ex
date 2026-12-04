defmodule Engram.Casefold do
  @moduledoc """
  `String.downcase/1` and `String.normalize/2` (NFKC, NFKD) as the release
  that wrote the stored keys computed them: case mappings frozen at Unicode
  15.1 (Elixir 1.17), normalization at Unicode 15.0 (OTP 27). Every string a
  stored or compared key is computed from goes through here
  (`NameKeys.ci_hmac/3`, the link keys, `OkfFields.normalize_type/1` and so
  the type and frontmatter hmacs, vault slugs, normalized emails).

  A key is an HMAC (or a copy) of the folded text, so a runtime whose Unicode
  tables fold a character the old one left alone gives a different key for
  the same name: a stored row is then missed by the new code and a new row by
  the old code (a rolling deploy, a rollback). Elixir 1.20 / OTP 29 move both
  to Unicode 17.0. Only characters assigned after 15.0/15.1 changed (no
  existing mapping, decomposition or combining class moved), and the old
  runtime treated those as unassigned: no case mapping, no decomposition,
  combining class 0, never composing. So each is left as it is and the text
  between two of them is folded on its own, which is exactly what the old
  tables did. `Engram.CasefoldTest` checks every code point and a few
  thousand strings against Elixir 1.17.3 / OTP 27 output.
  """

  # Cased letters assigned after Unicode 15.1 (UnicodeData 15.1.0 vs 17.0.0,
  # field 13 differs): Cyrillic Tje, Latin Extended-D, Garay, Medefaidrin.
  @lower [0x1C89, 0xA7CB, 0xA7CC, 0xA7CE, 0xA7D2, 0xA7D4, 0xA7DA, 0xA7DC] ++
           Enum.to_list(0x10D50..0x10D65) ++ Enum.to_list(0x16EA0..0x16EB8)

  # Code points assigned after Unicode 15.0 (OTP 27's tables) that 17.0 gives
  # a decomposition, a nonzero combining class, or the first place in a
  # canonical composition (UnicodeData 15.0.0 vs 17.0.0). The rest of the new
  # ones normalize to themselves either way.
  @normal [0x0897, 0xA7F1, 0x105C9, 0x105D2, 0x105DA, 0x105E4, 0x1138B, 0x1138E] ++
            [0x113B8, 0x113BB, 0x113C2, 0x113C5, 0x1612F, 0x16D63, 0x1E6E3, 0x1E6E6] ++
            [0x1E6F5] ++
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

  # A `:binary.compile_pattern/1` reference cannot be a module attribute, and
  # a plain list is compiled again on every call, so each is compiled once
  # per node and kept in `:persistent_term`.
  @lower_letters Enum.map(@lower, &<<&1::utf8>>)
  @normal_letters Enum.map(@normal, &<<&1::utf8>>)

  @doc "The code points `downcase/1` leaves alone (cased letters new since 15.1)."
  def frozen, do: @lower

  @doc "The code points `normalize/2` leaves alone (new since 15.0, not inert)."
  def frozen_normal, do: @normal

  @spec downcase(String.t()) :: String.t()
  def downcase(text) when is_binary(text) do
    case :binary.matches(text, pattern(:lower, @lower_letters)) do
      [] -> String.downcase(text)
      found -> by_runs(text, found, &String.downcase/1)
    end
  end

  @doc """
  `String.normalize/2` for `:nfkc` or `:nfkd`. Invalid bytes pass through and
  split runs, as in `String.normalize/2`.
  """
  @spec normalize(String.t(), :nfkc | :nfkd) :: String.t()
  def normalize(text, form) when is_binary(text) and form in [:nfkc, :nfkd] do
    case :binary.matches(text, pattern(:normal, @normal_letters)) do
      [] -> String.normalize(text, form)
      found -> by_runs(text, found, &String.normalize(&1, form))
    end
  end

  defp pattern(name, letters) do
    key = {__MODULE__, name}

    case :persistent_term.get(key, nil) do
      nil ->
        compiled = :binary.compile_pattern(letters)
        :persistent_term.put(key, compiled)
        compiled

      compiled ->
        compiled
    end
  end

  # Each run between two frozen code points is folded on its own.
  defp by_runs(text, found, fun) do
    {parts, from} =
      Enum.reduce(found, {[], 0}, fn {pos, len}, {acc, from} ->
        run = fun.(binary_part(text, from, pos - from))
        {[binary_part(text, pos, len), run | acc], pos + len}
      end)

    tail = fun.(binary_part(text, from, byte_size(text) - from))
    IO.iodata_to_binary(Enum.reverse([tail | parts]))
  end
end
