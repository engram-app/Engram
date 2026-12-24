defmodule Engram.Accounts.Export.InterruptedError do
  @moduledoc """
  Raised out of the zip stream to end an export attempt. `reason`:

    * `:gone`: the export row or its owner is no longer there to write for;
    * `:disabled`: the kill switch was turned off;
    * `:rotation_in_progress`: the user's key is being rotated, wait for it;
    * `:out_of_time`: the attempt must end before Oban kills it;
    * `:needs_zip64`: this zip outgrew the plain layout;
    * anything else: something that should pass (storage or the key service is
      down), so the job runs again.
  """
  defexception [:reason]

  @impl true
  def message(%{reason: reason}),
    do: "account export interrupted: #{Engram.Logger.Metadata.safe_reason(reason)}"
end
