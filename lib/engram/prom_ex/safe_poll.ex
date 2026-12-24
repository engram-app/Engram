defmodule Engram.PromEx.SafePoll do
  @moduledoc """
  Guards a polled gauge's DB read.

  telemetry_poller PERMANENTLY removes a measurement that raises, so a failed
  read skips the tick and the next poll retries. Only the exception module is
  logged: connection errors can carry secrets.

  PromEx starts before the repos (it must see their init event), so the first
  poll of every boot finds none. That is the start order, not a fault: the tick
  is skipped with no read and no warning.

  Known gap, unconfirmed: this catches raises, not `exit`s. If a read can exit
  at boot (a dead pool supervisor), add a `catch :exit, _` clause.
  """

  require Logger

  @spec run(String.t(), (-> term()), [module()]) :: {:ok, term()} | :skip
  def run(label, read, repos \\ [Engram.Repo, Engram.Repo.maintenance()]) do
    if Enum.all?(repos, &Process.whereis/1), do: {:ok, read.()}, else: :skip
  rescue
    e ->
      Logger.warning("#{label} gauge poll skipped: #{inspect(e.__struct__)}")
      :skip
  end
end
