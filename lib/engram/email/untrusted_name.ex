defmodule Engram.Email.UntrustedName do
  @moduledoc """
  Makes a name chosen by an app, a device or whoever created an API key safe to
  show in an email. Such a name must not be able to pose as our own text.

  This is not HTML escaping: the caller still passes the result through
  `Engram.Email.Template.esc/1`.
  """

  @max_graphemes 64
  # One grapheme can hold any number of combining marks.
  @max_codepoints 128

  # Invisible after a character that would let a mail app turn the text into a
  # link ("evil.com", "https://", "a@b.com").
  @zero_width_space "\u200B"

  @doc """
  `name` on one line, at most #{@max_graphemes} characters, without control or
  text-direction characters, and in a form mail apps do not turn into a link.
  Nil when nothing is left to show.
  """
  @spec clean(String.t() | nil) :: String.t() | nil
  def clean(nil), do: nil

  def clean(name) when is_binary(name) do
    name
    |> String.replace(~r/[\p{Z}\p{Cc}]+/u, " ")
    # Direction overrides, zero-width characters, private use.
    |> String.replace(~r/[\p{Cf}\p{Co}]/u, "")
    |> String.trim()
    |> cap()
    |> String.replace(~r{([.:@])(?=[^\s])}u, "\\1" <> @zero_width_space)
    |> case do
      "" -> nil
      clean -> clean
    end
  end

  defp cap(name) do
    capped =
      name
      |> String.slice(0, @max_graphemes)
      |> String.codepoints()
      |> Enum.take(@max_codepoints)
      |> Enum.join()

    if capped == name, do: name, else: String.trim(capped) <> "…"
  end
end
