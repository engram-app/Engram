# safety_assured: "Raw SQL because Engram.Release.NotesPathContract runs these @statements as a boot step (up is a no-op), gated on floor release-v0.101.1, the note_name, root_refs and note_name_key ledgers, a valid notes_name_live and 0 unkeyed live notes. No lib/ code reads or writes notes.path_ci_hmac, path_ci_id, path_length or path_len: the Note schema has none of them, and the lib/ hits are the attachments columns of the same names (Engram.Links target lookup, Links.path_keys/3 for attachment rows) or comments."

# Shared helper (down only); see the file for why it is not in lib/.
Code.require_file("lock_timeout_retry.exs", __DIR__)

defmodule Engram.Repo.Migrations.DropNotesPathKeysDrops do
  @moduledoc """
  phase/contract, release P (retiring `notes.path_*`): drops the seven
  live-path indexes and the four link-key columns `path_ci_hmac`,
  `path_ci_id`, `path_length` and `path_len` (with them `notes_basename`,
  which indexes `path_len`). Release O stopped every read and write of
  them (and reads by name alone once `notes_name_live` is valid), and the
  step waits for the rollback floor to reach O
  (`Engram.Release.NotesPathContract.reads_release/0`).

  Kept: the tombstone path columns `path_ciphertext`, `path_nonce`,
  `path_hmac` and `path_id`, and their indexes `notes_path_tomb` and
  `notes_vault_path_tombstone_index`. Every delete freezes the shown path
  into them, and the feed, trash, restore and the delete-wins check read it.

  `up` is a no-op guard. The DDL is `@statements`, run AFTER the migrations
  by `Engram.Release.NotesPathContract` (from `Engram.Release.migrate/0`, on
  the same migrator connection), which never fails or blocks boot: a lock it
  cannot get in 5 s defers, its ledger stays open and the next boot retries
  (release K's pattern, `Engram.Release.BootStep`). The statements live
  here so the migration-gates contract-references check reads every dropped
  column. The step parses this file for them and never loads it.

  Order: the trigger first (its function names `NEW.path_ci_hmac` and
  `NEW.path_length`, and a column in its `UPDATE OF` list blocks the drop),
  then the indexes (CONCURRENTLY, no DML blocked), then the columns (a
  catalog change, no rewrite, ACCESS EXCLUSIVE for milliseconds). Every
  statement is idempotent, so a rerun from any point is safe.

  `down` re-adds the notes columns (nullable, empty: the trigger refills the
  derived ones on each row's next write), the previous trigger, and the
  indexes, CONCURRENTLY.
  """
  use Ecto.Migration

  alias Engram.Repo.Migrations.LockTimeoutRetry

  @disable_ddl_transaction true
  @disable_migration_lock true

  # Each element a plain string literal (no `<>`): the boot step parses them
  # (`Engram.Release.BootStep.migration_statements/1`).
  @statements [
    """
    CREATE OR REPLACE FUNCTION notes_derive_core_keys() RETURNS trigger
    LANGUAGE plpgsql SET search_path = '' AS $$
    BEGIN
      -- uuid of an HMAC's first 16 bytes.
      NEW.path_id := CASE WHEN length(NEW.path_hmac) >= 16
        THEN encode(substring(NEW.path_hmac FROM 1 FOR 16), 'hex')::uuid END;
      NEW.folder_id := CASE WHEN length(NEW.folder_hmac) >= 16
        THEN encode(substring(NEW.folder_hmac FROM 1 FOR 16), 'hex')::uuid END;
      NEW.basename_id := CASE WHEN length(NEW.basename_hmac) >= 16
        THEN encode(substring(NEW.basename_hmac FROM 1 FOR 16), 'hex')::uuid END;
      NEW.type_id := CASE WHEN length(NEW.type_hmac) >= 16
        THEN encode(substring(NEW.type_hmac FROM 1 FOR 16), 'hex')::uuid END;
      NEW.tag_ids := ARRAY(
        SELECT CASE WHEN length(t) >= 16 THEN encode(substring(t FROM 1 FOR 16), 'hex')::uuid END
        FROM unnest(NEW.tags_hmac) WITH ORDINALITY AS u(t, i) ORDER BY i);
      NEW.is_folder := NEW.kind = 'folder';
      NEW.key_version := CASE WHEN NEW.dek_version BETWEEN 0 AND 32767 THEN NEW.dek_version END;
      NEW.parse_code := CASE NEW.parse_status WHEN 'ok' THEN 0 WHEN 'degraded' THEN 1 END;
      -- link_keys_stamp = path_nonce || Unicode version ("15.1.0"): keys for
      -- THIS path under that version. major * 100 + minor for the current
      -- path, 0 for a stamp left from another path (stale).
      NEW.link_keys_v := CASE
        WHEN NEW.link_keys_stamp IS NULL OR NEW.path_nonce IS NULL THEN NULL
        WHEN substring(NEW.link_keys_stamp FROM 1 FOR length(NEW.path_nonce)) <> NEW.path_nonce THEN 0
        ELSE (SELECT (m[1]::int * 100 + m[2]::int)::smallint
              FROM regexp_match(
                encode(substring(NEW.link_keys_stamp FROM length(NEW.path_nonce) + 1), 'escape'),
                '^([0-9]{1,2})\\.([0-9]{1,2})') AS m)
      END;
      NEW.content_digest := CASE WHEN NEW.content_hash ~ '^([0-9a-f]{2})+$'
        THEN decode(NEW.content_hash, 'hex') END;
      RETURN NEW;
    END
    $$
    """,
    """
    CREATE OR REPLACE TRIGGER notes_derive_core_keys BEFORE INSERT OR UPDATE OF
      path_hmac, folder_hmac, basename_hmac, type_hmac, tags_hmac, kind, dek_version,
      parse_status, link_keys_stamp, path_nonce, content_hash
    ON notes FOR EACH ROW EXECUTE FUNCTION notes_derive_core_keys()
    """,
    "DROP INDEX CONCURRENTLY IF EXISTS notes_path_live",
    "DROP INDEX CONCURRENTLY IF EXISTS notes_user_vault_path_v2",
    "DROP INDEX CONCURRENTLY IF EXISTS notes_manifest",
    "DROP INDEX CONCURRENTLY IF EXISTS notes_manifest_long_path",
    "DROP INDEX CONCURRENTLY IF EXISTS notes_path_ci",
    "DROP INDEX CONCURRENTLY IF EXISTS notes_user_id_vault_id_path_ci_hmac_index",
    "DROP INDEX CONCURRENTLY IF EXISTS notes_user_id_vault_id_basename_hmac_path_length_index",
    "DROP INDEX CONCURRENTLY IF EXISTS notes_basename",
    # One statement: one ACCESS EXCLUSIVE wait (bounded by the 5 s
    # lock_timeout), not four stacked ones on a hot table.
    # A literal: the boot step reads string literals only.
    "ALTER TABLE notes DROP COLUMN IF EXISTS path_ci_hmac, DROP COLUMN IF EXISTS path_ci_id, DROP COLUMN IF EXISTS path_length, DROP COLUMN IF EXISTS path_len"
  ]

  @doc false
  def statements, do: @statements

  def up, do: :ok

  def down, do: LockTimeoutRetry.with_lock_timeout(repo(), restore_statements())

  @doc false
  # `down`'s statements, public for the boot step's test, which restores
  # the schema with them.
  def restore_statements do
    [
      "ALTER TABLE notes ADD COLUMN IF NOT EXISTS path_ci_hmac bytea",
      "ALTER TABLE notes ADD COLUMN IF NOT EXISTS path_ci_id uuid",
      "ALTER TABLE notes ADD COLUMN IF NOT EXISTS path_length bigint",
      "ALTER TABLE notes ADD COLUMN IF NOT EXISTS path_len smallint",
      previous_function(),
      "CREATE OR REPLACE TRIGGER notes_derive_core_keys BEFORE INSERT OR UPDATE OF " <>
        "path_hmac, folder_hmac, basename_hmac, path_ci_hmac, type_hmac, tags_hmac, kind, " <>
        "dek_version, path_length, parse_status, link_keys_stamp, path_nonce, content_hash " <>
        "ON notes FOR EACH ROW EXECUTE FUNCTION notes_derive_core_keys()",
      "CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS notes_path_live ON notes " <>
        "(vault_id, path_id) WHERE deleted_at IS NULL AND NOT is_folder",
      "CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS notes_user_vault_path_v2 ON notes " <>
        "(user_id, vault_id, path_hmac) WHERE deleted_at IS NULL AND kind = 'note'",
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS notes_manifest ON notes (user_id, vault_id, id) " <>
        "INCLUDE (dek_version, seq, content_hash, path_nonce, path_ciphertext) " <>
        "WHERE deleted_at IS NULL AND kind = 'note' AND octet_length(path_ciphertext) <= 2000",
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS notes_manifest_long_path ON notes " <>
        "(user_id, vault_id) WHERE deleted_at IS NULL AND kind = 'note' " <>
        "AND (octet_length(path_ciphertext) <= 2000) IS NOT TRUE",
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS notes_path_ci ON notes " <>
        "(vault_id, path_ci_id) WHERE deleted_at IS NULL AND NOT is_folder",
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS notes_user_id_vault_id_path_ci_hmac_index " <>
        "ON notes (user_id, vault_id, path_ci_hmac)",
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS " <>
        "notes_user_id_vault_id_basename_hmac_path_length_index " <>
        "ON notes (user_id, vault_id, basename_hmac, path_length)",
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS notes_basename ON notes " <>
        "(vault_id, basename_id, path_len) INCLUDE (link_keys_v) " <>
        "WHERE deleted_at IS NULL AND NOT is_folder"
    ]
  end

  # The function as 20261021110200 (and later bodies) left it: it also
  # derives `path_ci_id` and `path_len`.
  defp previous_function do
    [function | _] = @statements

    function
    |> String.replace(
      "  NEW.type_id :=",
      "  NEW.path_ci_id := CASE WHEN length(NEW.path_ci_hmac) >= 16\n" <>
        "    THEN encode(substring(NEW.path_ci_hmac FROM 1 FOR 16), 'hex')::uuid END;\n" <>
        "  NEW.type_id :="
    )
    |> String.replace(
      "  NEW.parse_code :=",
      "  NEW.path_len := CASE WHEN NEW.path_length BETWEEN 0 AND 32767 THEN NEW.path_length END;\n" <>
        "  NEW.parse_code :="
    )
  end
end
