Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.NotesFillfactorExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  phase/expand (SQL phase 2, T1a, spec A8): `notes` fillfactor 70.

  `notes` rows average ~1.5 KB, so a full page has no room for a new row
  version and an update that touches no indexed column still cannot be HOT:
  HOT ratio 37% in prod (5.70M updates, 2.11M HOT), 61% of the non-HOT ones
  "page full". 30% free space per page leaves room for the embed stamps
  that make up most updates. Expected HOT ratio ~55-60% (est).

  Metadata only: SHARE UPDATE EXCLUSIVE (reads and writes go on), through
  `LockTimeoutRetry`'s 5 s `lock_timeout`. Applies to pages written from now
  on; the existing heap takes it at the W3 `notes` repack. 0.113.0 never
  reads it. `NotesFillfactorTest` pins it.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), ["ALTER TABLE notes SET (fillfactor = 70)"])
  end

  def down do
    LockTimeoutRetry.with_lock_timeout(repo(), ["ALTER TABLE notes RESET (fillfactor)"])
  end
end
