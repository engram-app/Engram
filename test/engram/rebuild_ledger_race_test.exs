defmodule Engram.RebuildLedgerRaceTest do
  @moduledoc """
  `Rebuild.debit/1` on REAL, separately committing connections: the sandbox
  serializes every task on one connection, so a read-then-write debit would
  pass there and overspend in prod.

  Determinism from a row lock, as in `Engram.OAuthRotationRaceTest`: a holder
  takes `FOR UPDATE` on the ledger row, every debit blocks on its UPDATE, and
  only once all of them wait does the holder commit.
  """
  use ExUnit.Case, async: false

  import Engram.RealConnections

  alias Engram.Rebuild
  alias Engram.Repo

  @debits 8

  setup do
    checkout!()
    Repo.query!("DELETE FROM rebuild_ledger")

    on_exit(fn ->
      checkout!()
      Repo.query!("DELETE FROM rebuild_ledger")
    end)

    :ok
  end

  test "concurrent debits never overspend and never lose a token" do
    :ok = Rebuild.set_budget(500)
    holder = hold(fn -> Repo.query!("SELECT 1 FROM rebuild_ledger FOR UPDATE") end)

    debits = for _ <- 1..@debits, do: async(fn -> Rebuild.debit(100) end)

    await_lock_waiters(@debits)
    release(holder)

    results = Enum.map(debits, &Task.await/1)

    # 500 / 100: exactly five fit, every later one halts.
    assert Enum.frequencies(results) == %{ok: 5, halt: @debits - 5}
    assert Rebuild.ledger() == %{budget_tokens: 500, spent_tokens: 100 * @debits, halted?: true}
  end
end
