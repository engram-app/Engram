defmodule Engram.UnicodeScalars do
  @moduledoc """
  Every Unicode scalar value (every code point but the surrogates
  U+D800..U+DFFF), for exhaustive tests.

  Lazy and built at run time on purpose: as a module attribute the 1.1 M
  integers became a literal the compiler pasted into every test that read
  it, and compiling one such file pushed a CI test partition past 4 GB
  (#2876). Never put `Enum.to_list(stream())` in a module attribute.
  """

  @low 0..0xD7FF
  @high 0xE000..0x10FFFF

  @doc "Every scalar value, ascending, as a stream."
  def stream, do: Stream.concat(@low, @high)

  @doc "How many scalar values there are (1,112,064)."
  def count, do: Range.size(@low) + Range.size(@high)
end
