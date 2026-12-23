defmodule Engram.DataMigrations.NotePathBlank do
  @moduledoc """
  T2d (Engram#2523 C7): every live note still carrying a stored path is
  rewritten to the keyless shape release N's writers already give every live
  note they touch (`Engram.Notes.PathWrites`, `keyless_kw` in
  `Engram.Notes`): `path_ciphertext`, `path_nonce`, `path_hmac` and
  `link_keys_stamp` NULL (the `notes_derive_core_keys` trigger NULLs
  `path_id`), the name stamp re-anchored from the path nonce onto the name's
  own nonce (`Engram.Crypto.NameKeys.current?/3` accepts either). Tombstones
  and folder markers keep their paths: the shape CHECK needs one on a
  deleted note, and markers are not `kind = 'note'`.

  Only a row that reads the same after the rewrite is touched, so a blanked
  row is indistinguishable from one an N writer wrote. All of these hold,
  re-checked under the row lock in the statement that writes:

    * live, `kind = 'note'`, a stored `path_hmac`;
    * AAD-bound (`dek_version` 2): a legacy row is left keyed;
    * its name is current and anchored on THIS path (`name_stamp =
      path_nonce || version`): the name was derived from the stored path,
      so the derived path is the stored one. A stale or parked stamp is
      `NoteName`'s work and stays keyed (it would have no path at all);
    * `name_key` set and `name_hmac` present (found by name; the
      `notes_kind_shape_v5_check` keyless arm);
    * its `folder_ref_id` chain is live up to a parentless row in the same
      vault within `Engram.Folders.WalkSql.max_depth/0` steps: a keyless
      note whose chain does not open has no path, and the manifest and the
      vault tree raise on it. A broken chain stays keyed;
    * its owner's `users` row is readable and not mid DEK rotation
      (`dek_rotation_locked_at` NULL): the rotation rewrites the path and
      name in separate sweeps. Such rows count as left, so the walk stays
      open until the rotation ends.

  Readers: none at or above the rollback floor needs a live note's stored
  path once names are the address (inventory on Engram#3047). The pass runs
  only after release P's drop (`PathWrites.contracted?/0`): names-only reads
  are latched there, whatever a ledger reopen says. Before that it reports
  `:more` and writes nothing (an install that turned the switch on early).

  Discovery and writes go through `Engram.Backfill.IdWindows.heal_pass/4`
  (`notes` primary-key windows of 200; the fleet walk on the maintenance pool
  on SaaS, per tenant on self-host). Each window is ONE statement under
  `SET LOCAL lock_timeout = '2s'` / `statement_timeout = '5s'`, `FOR NO KEY
  UPDATE ... SKIP LOCKED` (a row a writer holds is left for the next walk),
  no `seq`, `version` or `updated_at` move, no fan-out. Per row one non-HOT
  update (`path_nonce` and `name_stamp` are in `notes_manifest_name`), and
  one `note_counts_changed` notify per user per window (the trigger fires on
  `path_hmac`; Postgres folds duplicates in a transaction). Pace: at most
  `note_path_blank_max_fixed` rows a pass (service override, default
  10,000), one pass an hour. WAL projection: the PR body (Engram#3047).

  Kill switch: `enabled?/0` is the `note_path_blank` service override, and
  it SHIPS OFF (`DataMigrationsRunnerTest` `@ships_off`): the owner turns it
  on after a yes (T2d gate). Off, the runner skips it and holds its clock.
  Not re-verified: N's writers never write a keyed live row while the path
  write stop is on.
  """
  @behaviour Engram.DataMigration

  alias Engram.Backfill.IdWindows
  alias Engram.Crypto.NameKeys
  alias Engram.Logger.Metadata
  alias Engram.Notes.{Note, PathWrites}

  require Logger

  @batch 200
  @max_fixed 10_000
  # A chain longer than this never reaches a parentless row (a cycle), so
  # it does not open. The one cap every chain walk uses.
  @max_depth Engram.Folders.WalkSql.max_depth()
  # A name stamp on `nonce` at the version bound as $2 (`NameKeys.stamp_sql/2`).
  @stamp_on_path NameKeys.stamp_sql("n.path_nonce", "$2")
  @stamp_on_name NameKeys.stamp_sql("n.name_nonce", "$2")

  # The rows a window would blank, re-checked on `n` itself so the locking
  # read sees the latest version of each row (a writer that re-keyed,
  # deleted or blanked it first wins). $1: the window ids, $2: the stamp
  # version byte.
  @blankable """
  n.id = ANY($1) AND n.deleted_at IS NULL AND n.kind = 'note'
    AND n.path_hmac IS NOT NULL AND n.path_nonce IS NOT NULL
    AND n.name_ciphertext IS NOT NULL AND n.name_nonce IS NOT NULL
    AND n.name_hmac IS NOT NULL AND n.name_key IS NOT NULL
    AND n.folder_ref_id IS NOT NULL
    AND n.name_stamp = #{@stamp_on_path}
    AND n.dek_version >= #{Engram.Crypto.row_version_aad_bound()}
  """

  # cand: the window's blankable rows (snapshot), so `left` counts the rows
  # a writer holds. locked: the same rows, locked. up/opens: whose folder
  # chain is live to a parentless row in the same vault. Then the write, on
  # locked rows whose chain opens and whose owner is not rotating; `left`
  # is any blankable row with an open chain the write did not reach.
  @blank_sql """
  WITH RECURSIVE cand AS MATERIALIZED (
    SELECT n.id, n.vault_id, n.folder_ref_id FROM notes AS n WHERE #{@blankable}
  ),
  locked AS MATERIALIZED (
    SELECT n.id, n.user_id, n.vault_id, n.folder_ref_id FROM notes AS n
    WHERE #{@blankable}
    ORDER BY n.id
    FOR NO KEY UPDATE OF n SKIP LOCKED
  ),
  up(start, vault_id, parent_id, d) AS (
    SELECT f.id, f.vault_id, f.parent_id, 0 FROM folders AS f
    WHERE f.id IN (SELECT folder_ref_id FROM cand UNION SELECT folder_ref_id FROM locked)
      AND f.deleted_at IS NULL
    UNION ALL
    SELECT up.start, up.vault_id, f.parent_id, up.d + 1
    FROM up JOIN folders AS f
      ON f.id = up.parent_id AND f.vault_id = up.vault_id AND f.deleted_at IS NULL
    WHERE up.parent_id IS NOT NULL AND up.d < #{@max_depth}
  ),
  opens AS MATERIALIZED (
    SELECT DISTINCT start, vault_id FROM up WHERE parent_id IS NULL
  ),
  done AS (
    UPDATE notes AS n
    SET path_ciphertext = NULL, path_nonce = NULL, path_hmac = NULL,
        link_keys_stamp = NULL, name_stamp = #{@stamp_on_name}
    FROM locked AS l
    WHERE n.id = l.id
      AND EXISTS (SELECT 1 FROM opens AS o
                  WHERE o.start = l.folder_ref_id AND o.vault_id = l.vault_id)
      AND EXISTS (SELECT 1 FROM users AS u
                  WHERE u.id = l.user_id AND u.dek_rotation_locked_at IS NULL)
    RETURNING n.id
  )
  SELECT (SELECT count(*) FROM done),
         (SELECT count(*) FROM cand AS c
          WHERE EXISTS (SELECT 1 FROM opens AS o
                        WHERE o.start = c.folder_ref_id AND o.vault_id = c.vault_id))
  """

  @impl true
  def name, do: "note_path_blank"

  @impl true
  def version, do: 1

  @doc "Kill switch: the `note_path_blank` service override (ships off)."
  @impl true
  def enabled?, do: Engram.ServiceConfig.get(:note_path_blank, false) == true

  @impl true
  def run_pass, do: run_pass([])

  @doc false
  # `batch:` / `max_fixed:` override the window size and per-pass cap.
  def run_pass(opts) do
    if PathWrites.contracted?() do
      IdWindows.heal_pass(name(), Note, &blank/2,
        batch_size: Keyword.get(opts, :batch, @batch),
        max_fixed: Keyword.get_lazy(opts, :max_fixed, &max_fixed/0)
      )
    else
      Logger.warning(
        "note_path_blank waits for the notes path contract; nothing written",
        Metadata.with_category(:warning, :data)
      )

      {:more, contract_pending: 1}
    end
  end

  @doc false
  def max_fixed do
    case Engram.ServiceConfig.get(:note_path_blank_max_fixed, @max_fixed) do
      n when is_integer(n) and n > 0 ->
        n

      _ ->
        Logger.warning(
          "note_path_blank_max_fixed is not a positive integer, using #{@max_fixed}",
          Metadata.with_category(:warning, :data)
        )

        @max_fixed
    end
  end

  defp blank(ids, %{repo: repo}) do
    _ = repo.query!("SET LOCAL lock_timeout = '2s'", [])
    _ = repo.query!("SET LOCAL statement_timeout = '5s'", [])

    %{rows: [[blanked, blankable]]} =
      repo.query!(@blank_sql, [Enum.map(ids, &Ecto.UUID.dump!/1), NameKeys.version()])

    {blanked, blankable > blanked}
  end
end
