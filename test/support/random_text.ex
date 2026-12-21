defmodule Engram.Test.RandomText do
  @moduledoc """
  Random text bodies for tests. Base64 of random bytes packs to about 3/4:
  every segment really compresses, well inside the 32x ratio cap.

  They start with a fixed plain-text head, because bare base64 begins with
  "MZ" once in 4,096 draws, which `Engram.Attachments.Sniff` (correctly)
  refuses as a Windows executable (#3119).
  """

  @head "text "

  @doc "`n` bytes of text. `raw` (at least `n` bytes) is for this module's own test."
  @spec random_text(non_neg_integer(), binary() | nil) :: binary()
  def random_text(n, raw \\ nil),
    do: binary_part(@head <> Base.encode64(raw || :crypto.strong_rand_bytes(n)), 0, n)
end
