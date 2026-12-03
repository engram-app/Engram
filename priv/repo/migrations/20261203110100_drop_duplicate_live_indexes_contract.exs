defmodule Engram.Repo.Migrations.DropDuplicateLiveIndexesContract do
  use Ecto.Migration

  # phase/contract: drops two indexes no query needs (scale audit
  # 2026-12-03, F9 c and e).
  #
  #   * `notes_folder_ref_live` (20261106100000): `(vault_id, folder_ref_id)
  #     INCLUDE (id, user_id) WHERE deleted_at IS NULL AND kind = 'note'`.
  #     `notes_folder_ref_live_id` (20261111020300) has the same predicate
  #     and leading keys, with `id` moved into the key and `user_id`
  #     included, so it serves every scan this one does (its moduledoc
  #     already calls this one redundant).
  #   * `notes_reconcile_due` (20261021090200): superseded by
  #     `notes_reconcile_due_v2` (20261102130000), whose predicate is this
  #     one's plus the budget-park clause. The only reader of this
  #     predicate, `ReconcileEmbeddings`, states that clause (`due_only/3`)
  #     on every unwindowed sweep; its windowed and per-vault sweeps carry
  #     the version term (a parameter in the OR), which neither index can
  #     serve. Last scanned in prod 2026-11-04.
  #
  # Kept: `attachments_folder_ref_live`, the same shape as the first. Its
  # `_id` twin covers its keys, but without it the folder-delete release
  # (`folders_release_refs`) plans the attachments UPDATE on the non-partial
  # `attachments_folder_ref` and reads every deleted attachment of the folder
  # (FolderRefReleaseTest, "with trashed history ...": 200 fetches, not 0).
  #
  # Nothing in lib/ names an index. DROP INDEX CONCURRENTLY cannot run in a
  # transaction: one pinned connection so the statement_timeout lands on the
  # dropping session, as in 20261125100000. A boot that meets a long
  # transaction fails after 60 s and the next boot reruns IF EXISTS.

  @disable_ddl_transaction true
  @disable_migration_lock true

  @indexes [
    {"notes_folder_ref_live",
     "ON notes (vault_id, folder_ref_id) INCLUDE (id, user_id) " <>
       "WHERE deleted_at IS NULL AND kind = 'note'"},
    {"notes_reconcile_due",
     "ON notes (updated_at) WHERE kind = 'note' AND deleted_at IS NULL AND " <>
       "(embed_hash IS NULL OR embed_hash <> content_hash OR dense_indexed_hash IS NULL)"}
  ]

  def up do
    for {name, _spec} <- @indexes, do: bounded("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
  end

  def down do
    for {name, spec} <- @indexes,
        do: bounded("CREATE INDEX CONCURRENTLY IF NOT EXISTS #{name} #{spec}")
  end

  defp bounded(sql) do
    repo().checkout(
      fn ->
        repo().query!("SET statement_timeout = '60s'")

        try do
          repo().query!(sql, [], timeout: 65_000)
        after
          repo().query!("RESET statement_timeout")
        end
      end,
      timeout: 70_000
    )
  end
end
