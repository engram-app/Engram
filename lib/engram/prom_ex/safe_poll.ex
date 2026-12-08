defmodule Engram.PromEx.SafePoll do
  @moduledoc """
  Guards a polled gauge's DB read.

  telemetry_poller PERMANENTLY removes a measurement that raises. The first poll
  runs at boot before Engram.Repo is up (prod: "could not lookup Ecto repo
  Engram.Repo"), and that one raise used to kill the gauge until the next
  restart. Skip the tick instead and let the next poll retry. Only the
  exception module is logged: connection errors can carry secrets.

  Known gap, unconfirmed: this catches raises, not `exit`s. If a read can exit
  at boot (a dead pool supervisor), add a `catch :exit, _` clause.
  """

  require Logger

  @spec run(String.t(), (-> term())) :: {:ok, term()} | :skip
  def run(label, read) do
    {:ok, read.()}
  rescue
    e ->
      Logger.warning("#{label} gauge poll skipped: #{inspect(e.__struct__)}")
      :skip
  end
end
