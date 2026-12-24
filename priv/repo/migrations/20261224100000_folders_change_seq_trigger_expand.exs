defmodule Engram.Repo.Migrations.FoldersChangeSeqTriggerExpand do
  use Ecto.Migration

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
  rolled back savepoint takes the setting back with the bump.

  The folder trigger reads the vault row under the lock the writer already holds
  (LOCK ORDER in `Engram.Vaults`).

  Two triggers on `folders`, because an INSERT has no OLD to compare in `WHEN`.
  NULL is a row from before this migration: a client that walked the pages has
  it.

  Additive: a nullable column with no default (no rewrite), and the previous
  release never names it.
  """

  def up do
    # ADD COLUMN and CREATE TRIGGER lock `folders` and `vaults` briefly. Fail fast, the boot
    # migrator retries.
    execute "SET lock_timeout = '5s'"

    alter table(:folders) do
      add_if_not_exists :change_seq, :bigint
    end

    execute """
    CREATE OR REPLACE FUNCTION vaults_note_seq() RETURNS trigger
    LANGUAGE plpgsql SET search_path = '' AS $$
    BEGIN
      PERFORM pg_catalog.set_config('engram.vault_seq', NEW.id || ':' || NEW.change_seq, true);
      RETURN NULL;
    END
    $$
    """

    execute """
    CREATE OR REPLACE TRIGGER vaults_note_seq
      AFTER UPDATE OF change_seq ON vaults
      FOR EACH ROW EXECUTE FUNCTION vaults_note_seq()
    """

    execute """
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
    """

    execute """
    CREATE OR REPLACE TRIGGER folders_change_seq_insert
      BEFORE INSERT ON folders
      FOR EACH ROW EXECUTE FUNCTION folders_set_change_seq()
    """

    execute """
    CREATE OR REPLACE TRIGGER folders_change_seq_update
      BEFORE UPDATE OF parent_id, name_hmac, explicit, deleted_at ON folders
      FOR EACH ROW
      WHEN (OLD.parent_id IS DISTINCT FROM NEW.parent_id
        OR OLD.name_hmac IS DISTINCT FROM NEW.name_hmac
        OR OLD.explicit IS DISTINCT FROM NEW.explicit
        OR (OLD.deleted_at IS NULL) <> (NEW.deleted_at IS NULL))
      EXECUTE FUNCTION folders_set_change_seq()
    """

    execute "RESET lock_timeout"
  end

  def down do
    execute "DROP TRIGGER IF EXISTS folders_change_seq_update ON folders"
    execute "DROP TRIGGER IF EXISTS folders_change_seq_insert ON folders"
    execute "DROP FUNCTION IF EXISTS folders_set_change_seq()"
    execute "DROP TRIGGER IF EXISTS vaults_note_seq ON vaults"
    execute "DROP FUNCTION IF EXISTS vaults_note_seq()"

    alter table(:folders) do
      remove_if_exists :change_seq, :bigint
    end
  end
end
