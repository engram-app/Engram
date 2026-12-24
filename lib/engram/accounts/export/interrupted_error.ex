defmodule Engram.Accounts.Export.InterruptedError do
  @moduledoc """
  Raised out of the zip stream to end an export attempt. `reason`:

    * `:gone`: the export row or its owner is no longer there to write for;
    * `:disabled`: the kill switch was turned off;
    * anything else: something that should pass (storage or the key service is
      down), so the job runs again.
  """
  defexception [:reason]

  @impl true
  def message(%{reason: reason}),
    do: "account export interrupted: #{Engram.Logger.Metadata.safe_reason(reason)}"
end
