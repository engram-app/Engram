defmodule Engram.Repo.Migrations.AddChunkerVersionToRebuildLedgerExpand do
  @moduledoc """
  phase/expand. `rebuild_ledger.chunker_version`: the chunker the pass was
  budgeted for (`Engram.Rebuild`). A budget left over from one pass must not
  pay for the next: with `INDEX_REBUILD` left `on`, a later chunker would
  spend it without a dry run.

  Nullable add only, on a table of one row: no rewrite, no default. NULL
  reads as 5, the only pass there has been. The previous release never reads
  the column, and its inserts leave it NULL.
  """
  use Ecto.Migration

  def change do
    alter table(:rebuild_ledger) do
      add :chunker_version, :integer
    end
  end
end
