defmodule Engram.Crypto.RotationTakenOverError do
  @moduledoc """
  Raised in a DEK rotation's sweep transaction when another run holds the
  rotation by now (`Engram.Crypto.RotationLock.hold/3`). Nothing of that
  transaction is written; the other run does the rest.
  """
  defexception message: "dek rotation taken over by another run"
end
