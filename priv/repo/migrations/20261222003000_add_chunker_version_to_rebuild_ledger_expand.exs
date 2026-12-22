Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.AddChunkerVersionToRebuildLedgerExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand. `rebuild_ledger.chunker_version`: the chunker the pass was
  budgeted for (`Engram.Rebuild`). A budget left over from one pass must not
  pay for the next: with `INDEX_REBUILD` left `on`, a later chunker would
  spend it without a dry run.

  Nullable add with no default on a table of one row: catalog-only, no
  rewrite. Its brief ACCESS EXCLUSIVE lock goes through `LockTimeoutRetry`
  (5 s, retried), since embed jobs write the row. NULL reads as 5, the only
  pass there has been. The previous release never reads the column, and its
  inserts leave it NULL.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE rebuild_ledger ADD COLUMN IF NOT EXISTS chunker_version integer"
    ])
  end

  def down do
    alter table(:rebuild_ledger) do
      remove_if_exists :chunker_version, :integer
    end
  end
end
