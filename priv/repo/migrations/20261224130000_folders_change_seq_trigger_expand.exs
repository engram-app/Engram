Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.FoldersChangeSeqTriggerExpand do
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  `folders.change_seq`: where a folder row sits in the vault's change order, so
  the paged tree's changes read finds it (spec 2026-12-24). Notes and
  attachments take a fresh seq on every write; `folders.seq` is set by an
  uncascaded move only, and its readers take a set one to mean "moved".

  Set by a trigger, not by each writer: folder rows are written in some twenty
  places, by the previous release too during a deploy, and a missed one would be
  a folder the browser never hears of. It fires when what the tree shows
  changes: the parent, the name, `explicit`, live or deleted.

  The value is the seq this transaction took for the vault, or a new one when it
  took none. `vaults_note_seq` notes each bump in a transaction-local setting,
  so the folder trigger can tell its own transaction's seq from a committed one:
  a row stamped with a committed seq would be behind a cursor already handed
  out, and a new seq for every row would write the vault row once per folder. A
  rolled back savepoint takes the setting back with the bump. A seq given back
  (`Vaults.return_seq!/2`) leaves the vault at a committed one, so that update
  is not noted.

  The folder trigger reads the vault row under the lock the writer already holds
  (LOCK ORDER in `Engram.Vaults`).

  `folders_release_refs` (20261106100200) clears the reference of the files
  still in a folder that dies: a file uploaded into it while a rename merged it
  away. What the tree shows of such a file changes, so it now takes the folder's
  seq too. The plugin's feed carries the file once more; its bytes match, so the
  plugin writes nothing.

  Two triggers on `folders`, because an INSERT has no OLD to compare in `WHEN`.
  NULL is a row from before this migration: a client that walked the pages has
  it.

  Additive: a nullable column with no default (no rewrite), and the previous
  release never names it.

  One statement at a time, outside a transaction: held together, the locks on
  `folders` and `vaults` are the reverse of a writer's (vault, then folder) and
  would deadlock with it. Every statement is rerun-safe.
  """

  def up do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      "ALTER TABLE folders ADD COLUMN IF NOT EXISTS change_seq bigint",
      """
      CREATE OR REPLACE FUNCTION vaults_note_seq() RETURNS trigger
      LANGUAGE plpgsql SET search_path = '' AS $$
      BEGIN
        PERFORM pg_catalog.set_config('engram.vault_seq', NEW.id || ':' || NEW.change_seq, true);
        RETURN NULL;
      END
      $$
      """,
      """
      CREATE OR REPLACE TRIGGER vaults_note_seq
        AFTER UPDATE OF change_seq ON vaults
        FOR EACH ROW
        WHEN (NEW.change_seq > OLD.change_seq)
        EXECUTE FUNCTION vaults_note_seq()
      """,
      """
      CREATE OR REPLACE FUNCTION folders_set_change_seq() RETURNS trigger
      LANGUAGE plpgsql SET search_path = '' AS $$
      DECLARE
        head bigint;
      BEGIN
        SELECT v.change_seq INTO head
          FROM public.vaults v WHERE v.id = NEW.vault_id FOR NO KEY UPDATE;
        IF pg_catalog.current_setting('engram.vault_seq', true)
           IS DISTINCT FROM NEW.vault_id || ':' || head THEN
          UPDATE public.vaults SET change_seq = change_seq + 1
            WHERE id = NEW.vault_id RETURNING change_seq INTO head;
        END IF;
        NEW.change_seq := head;
        RETURN NEW;
      END
      $$
      """,
      """
      CREATE OR REPLACE TRIGGER folders_change_seq_insert
        BEFORE INSERT ON folders
        FOR EACH ROW EXECUTE FUNCTION folders_set_change_seq()
      """,
      """
      CREATE OR REPLACE TRIGGER folders_change_seq_update
        BEFORE UPDATE OF parent_id, name_hmac, explicit, deleted_at ON folders
        FOR EACH ROW
        WHEN (OLD.parent_id IS DISTINCT FROM NEW.parent_id
          OR OLD.name_hmac IS DISTINCT FROM NEW.name_hmac
          OR OLD.explicit IS DISTINCT FROM NEW.explicit
          OR (OLD.deleted_at IS NULL) <> (NEW.deleted_at IS NULL))
        EXECUTE FUNCTION folders_set_change_seq()
      """,
      # Last: it reads the seq the trigger above sets.
      release_refs(", seq = NEW.change_seq")
    ])
  end

  def down do
    LockTimeoutRetry.with_lock_timeout(repo(), [
      release_refs(""),
      "DROP TRIGGER IF EXISTS folders_change_seq_update ON folders",
      "DROP TRIGGER IF EXISTS folders_change_seq_insert ON folders",
      "DROP FUNCTION IF EXISTS folders_set_change_seq()",
      "DROP TRIGGER IF EXISTS vaults_note_seq ON vaults",
      "DROP FUNCTION IF EXISTS vaults_note_seq()",
      "ALTER TABLE folders DROP COLUMN IF EXISTS change_seq"
    ])
  end

  # The function of 20261106100200, plus what a released file is also given.
  defp release_refs(also) do
    """
    CREATE OR REPLACE FUNCTION folders_release_refs() RETURNS trigger
    LANGUAGE plpgsql SET search_path = '' AS $$
    BEGIN
      UPDATE public.notes SET folder_ref_id = NULL
        WHERE vault_id = NEW.vault_id AND folder_ref_id = NEW.id
          AND deleted_at IS NULL AND kind = 'note';
      UPDATE public.attachments SET folder_ref_id = NULL, folder_ref_stamp = NULL#{also}
        WHERE vault_id = NEW.vault_id AND folder_ref_id = NEW.id AND deleted_at IS NULL;
      RETURN NULL;
    END
    $$
    """
  end
end
