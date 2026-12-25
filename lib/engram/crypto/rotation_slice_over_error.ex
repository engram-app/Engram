defmodule Engram.Crypto.RotationSliceOverError do
  @moduledoc """
  Raised at the start of a DEK rotation's next transaction once the slice has
  used its time and saved a position (`Engram.Crypto.RotationLock.hold/4`).
  Nothing is lost: the transaction has not begun its work.
  """
  defexception message: "dek rotation slice used its time"
end
