defmodule Engram.Folders.WalkSql do
  @moduledoc """
  The SQL text of the folder reads that run inside another statement, one
  copy each (O(1) folder rename plan, S3, Engram#2523). Ecto's `fragment/1`
  takes only a compile-time string, so each is a macro that expands to one:
  `require` this module, then `fragment(WalkSql.id_eq(), ...)`.

    * The walk: the live folder at the end of a path's segments (their
      `name_hmac`s, root first, as a `bytea[]`), one index-only probe of
      `folders_live_name_ids` per level (its key is the unique
      `folders_live_name`'s, so at most one row a level and the scalar
      subquery never sees two; none gives NULL, which matches nothing).
      Each level is a LATERAL probe keyed by the level above, so the
      planner cannot hash-join a whole vault's folders per level.
      Uncorrelated, so it runs once (an InitPlan). Params: vault id, segment
      hashes, vault id, segment hashes, then the depth. It reads `folders`
      in the statement's own tenant (FORCE RLS).
    * `walk_many/0`: the same walk for many paths at once, over their
      prefix trie (`Engram.Folders.Rows.ids_by_path/3`, Gap A).
    * `moved/0`: whether a vault has a live folder renamed without a cascade
      (`notes_cascaded = false`, written from S5 on), on
      `folders_moved_live`. Param: vault id.

  Under FORCE RLS a qual can drive an index only if every function it
  applies to a column is leakproof (docs/context/rls-leakproof-index-quals.md).
  So no predicate here applies one to a column: each compares a plain
  column to a bound value, a walk result or a subquery's (an InitPlan
  parameter).

  Every probe keys `(vault_id, parent_id, name_hmac)` and reads only `id`,
  `user_id` and `deleted_at`. The planner multiplies the vault and parent
  selectivities as independent and estimates about one row for a probe by
  parent alone, so any index keyed `(vault_id, parent_id)` ties the name
  probe and, picked, reads every sibling (staging 0.87.0 and 0.87.1;
  `Engram.Folders.WalkIndexCondTest`). An index-only margin does not hold
  that off on a table whose pages are not all-visible. So every
  non-partial parent index keys the name after `parent_id`
  (`folders_parent_name_ids`, INCLUDE `user_id, deleted_at`): whichever of
  it and `folders_live_name_ids` wins, the name is in the Index Cond.
  `folders_live_parent_id` (live, id order) still keys only the parent; it
  has not won the tie in the plan tests. A probe that selected another
  column would lose the index-only scan on both.
  """

  @walk """
  WITH RECURSIVE w(i, id) AS (
     SELECT 1, f.id FROM folders f
     WHERE f.vault_id = ? AND f.parent_id IS NULL AND f.name_hmac = (?)[1]
       AND f.deleted_at IS NULL
     UNION ALL
     SELECT w.i + 1, c.id FROM w CROSS JOIN LATERAL (
       SELECT f.id FROM folders f
       WHERE f.vault_id = ? AND f.parent_id = w.id AND f.name_hmac = (?)[w.i + 1]
         AND f.deleted_at IS NULL
       LIMIT 1
     ) c
   )
  """

  @moved "EXISTS (SELECT 1 FROM folders m WHERE m.vault_id = ? AND NOT m.notes_cascaded " <>
           "AND m.deleted_at IS NULL)"

  # Release M: a live note with no stored path key (release N's write
  # shape; L's v5 CHECK lets a live note lack `path_hmac` when it has a name
  # address). `path_id` is NULL exactly when `path_hmac` is (the
  # `notes_split` trigger). Read as the vault's FIRST entry of
  # `notes_path_live (vault_id, path_id)` in NULLS-first order, whose
  # predicate this states verbatim: one index entry, whatever the plan. A
  # plain `EXISTS ... path_id IS NULL` planned generic (a cached statement)
  # as a filter over the vault's `notes_user_vault_live` entries
  # (LocationRlsPlanTest). Param: vault id.
  #
  # Release O: once release P has dropped `notes_path_live` the probe would
  # sort the vault's notes, so it answers TRUE without reading (every vault
  # then derives its notes' paths). CASE fixes the order: the catalog check
  # runs first, the probe only while the index exists.
  @keyless "(CASE WHEN to_regclass('notes_path_live') IS NULL THEN TRUE ELSE " <>
             "EXISTS (SELECT 1 FROM (SELECT z.path_id FROM notes z WHERE z.vault_id = ? " <>
             "AND z.deleted_at IS NULL AND NOT z.is_folder " <>
             "ORDER BY z.path_id DESC NULLS FIRST LIMIT 1) zk WHERE zk.path_id IS NULL) END)"

  # Whether a note lookup in the vault needs the name arms: a folder moved
  # without a cascade, or a note found only by name. Params: vault id x2.
  @named "(" <> @moved <> " OR " <> @keyless <> ")"

  # Release O: `@named` unless names are the only address
  # (`Engram.Notes.Location.names_only?/0`, the first param), then the
  # moved-folder probe alone. Names answer every lookup there, so the
  # keyless probe is never needed, and it reads the vault's live index
  # until it meets a keyless row. A custom plan folds the CASE on the bound
  # flag, so the dropped arm is not even planned; a generic one never runs
  # it. Params: the flag, vault id x3.
  @named_probe "(CASE WHEN ? THEN " <> @moved <> " ELSE " <> @named <> " END)"

  # The deepest folder chain any walk follows: a cycle in `parent_id` (never
  # written, but a bad row must not pin a connection in an endless
  # recursion) is cut here. The one source for every chain walk, in SQL
  # (here, `Engram.DataMigrations.NotePathBlank`, `FolderTable`) and in
  # Elixir (`Engram.Folders.Rows`, `Engram.Notes` folder paths).
  @max_depth 512
  max_depth_sql = Integer.to_string(@max_depth)

  @doc "The deepest folder chain a walk follows (a cycle is cut there)."
  @spec max_depth() :: 512
  def max_depth, do: @max_depth

  # S5: whether a folder on the chain of `ref` (a folder id: a column or a
  # `?`) was renamed without a cascade, walking UP `parent_id` from it on the
  # primary key, O(depth), stopping at the first such folder. A note under
  # one keeps its OLD stored path, so its stored path key must not answer for
  # it: the path is shown where the folder row puts it (`Location`). Any
  # other row, drift included, is still at its stored path.
  moved_chain = fn ref ->
    "EXISTS (WITH RECURSIVE up(parent_id, moved, d) AS (" <>
      "SELECT f.parent_id, NOT f.notes_cascaded, 0 FROM folders f WHERE f.id = " <>
      ref <>
      " AND f.deleted_at IS NULL" <>
      " UNION ALL SELECT f.parent_id, NOT f.notes_cascaded, up.d + 1 FROM folders f " <>
      "JOIN up ON f.id = up.parent_id WHERE NOT up.moved AND up.d < " <>
      max_depth_sql <>
      " AND f.deleted_at IS NULL" <>
      ") SELECT 1 FROM up WHERE up.moved)"
  end

  # Whether the folder `?` or a live folder under it was made on purpose or
  # holds a live note or attachment, walking down breadth first and stopping
  # at the first that does (Postgres runs a recursive term only as far as its
  # reader asks). `OFFSET 0` keeps each level a probe by parent, and the scalar
  # `LIMIT 1` subqueries (not `EXISTS`, which may be hashed) keep each check a
  # probe by folder: neither can become a scan of the vault. The note probe's
  # order is `notes_folder_ref_live_id`'s, so it reads no note row. The attachment
  # test is `Engram.Folders.Rows.attachment_ref_current/0`.
  # Params: the folder id, vault id x3.
  @filled "EXISTS (WITH RECURSIVE down(id, explicit, d) AS (" <>
            "SELECT ?, false, 0 UNION ALL " <>
            "SELECT c.id, c.explicit, down.d + 1 FROM down CROSS JOIN LATERAL (" <>
            "SELECT f.id, f.explicit FROM folders f WHERE f.vault_id = ? " <>
            "AND f.parent_id = down.id AND f.deleted_at IS NULL OFFSET 0) c " <>
            "WHERE down.d < " <>
            max_depth_sql <>
            ") SELECT 1 FROM down WHERE down.explicit " <>
            "OR (SELECT 1 FROM notes n WHERE n.vault_id = ? AND n.folder_ref_id = down.id " <>
            "AND n.deleted_at IS NULL AND n.kind = 'note' " <>
            "ORDER BY n.vault_id, n.folder_ref_id, n.id LIMIT 1) IS NOT NULL " <>
            "OR (SELECT 1 FROM attachments a WHERE a.vault_id = ? AND a.folder_ref_id = down.id " <>
            "AND a.deleted_at IS NULL AND a.folder_ref_stamp = a.path_nonce LIMIT 1) IS NOT NULL)"

  # The note a path's folder row and name name: `notes.name_key` (the
  # casefolded name hash plus the folder row's id, kept by the
  # `notes_set_name_key` trigger, NULL unless the name keys are current)
  # against the walk's folder with the asked name's hash, on
  # `notes_name_key_live`, the exact name, and no live note holding the
  # path (`holder`), and only a note whose own chain moved (`moved_chain`):
  # the one rule the output paths use, so a drift row (folder ref and stored
  # path disagree, chain not moved) answers only at its stored path. The
  # lowest id of the matches, so one row, never two.
  # Only when the vault holds a folder moved without a cascade: otherwise
  # NULL, and neither the walk nor the probe runs.
  #
  # Params: vault id (moved), vault id, the walk's four, the casefolded
  # name hash, the depth, the exact name hash, then the holder's.
  # `table` is `notes` or `attachments` (S6 step 6: the same name key,
  # `attachments_set_name_key`), `kind` the extra predicate on `m`.
  #
  # `gate` and `own`: notes send `@named` (one more vault id param) and also
  # answer a note with no stored path key (release M, `@keyless`), whose
  # name is its only address; attachments send `@moved` and the moved chain.
  name_match = fn table, kind, holder, gate, own ->
    "(CASE WHEN " <>
      gate <>
      " THEN (SELECT m.id FROM " <>
      table <>
      " m WHERE m.vault_id = ? AND m.name_key = (" <>
      @walk <>
      " SELECT ? || uuid_send(w.id) FROM w WHERE w.i = ?) AND m.name_hmac = ? " <>
      "AND m.deleted_at IS NULL " <>
      kind <>
      " AND " <>
      own <>
      " AND NOT EXISTS (" <>
      holder <> ") ORDER BY m.id LIMIT 1) END)"
  end

  note_own = "(m.path_hmac IS NULL OR " <> moved_chain.("m.folder_ref_id") <> ")"

  @moved_chain moved_chain.("?")

  # `Engram.Crypto.NameKeys.stamp/1`'s version byte as a bytea literal, built
  # from that module at compile time (one source of truth; a fragment takes
  # only a compile-time string, so it cannot be a bound parameter here).
  @stamp_version "'\\x" <> Base.encode16(Engram.Crypto.NameKeys.version(), case: :lower) <> "'"

  # A holder whose own chain moved holds only a stale key (above), unless its
  # name stamp is not current: then it is still at its stored path
  # (`Engram.Notes.Location.here/0`).
  @here "AND (p.folder_ref_id IS NULL OR p.name_stamp IS DISTINCT FROM " <>
          Engram.Crypto.NameKeys.stamp_sql("p.path_nonce", @stamp_version) <>
          " OR NOT " <> moved_chain.("p.folder_ref_id") <> ")"

  @holder_by_id "SELECT 1 FROM notes p WHERE p.vault_id = ? AND p.path_id = ? " <>
                  "AND p.deleted_at IS NULL AND NOT p.is_folder " <> @here

  @holder_by_hmac "SELECT 1 FROM notes p WHERE p.vault_id = ? AND p.path_hmac = ? " <>
                    "AND p.deleted_at IS NULL AND p.kind = 'note' " <> @here

  @by_id name_match.("notes", "AND m.kind = 'note'", @holder_by_id, @named, note_own)

  @by_hmac name_match.("notes", "AND m.kind = 'note'", @holder_by_hmac, @named, note_own)

  # Release M: the note at a ROOT path found by name, a note with no stored
  # path key on the vault's root row (`Engram.Folders.Rows.root_id/1`): no
  # walk, one probe of `notes_name_key_live` by the bound key (the
  # casefolded name hash plus the root row's id), the exact name, and no
  # live note holding the path. NULL in a vault with no such note.
  # Params: vault id (keyless), vault id, name key, exact name hash, then
  # the holder's two.
  root_match = fn holder ->
    "(CASE WHEN " <>
      @keyless <>
      " THEN (SELECT m.id FROM notes m WHERE m.vault_id = ? AND m.name_key = ? " <>
      "AND m.name_hmac = ? AND m.deleted_at IS NULL AND m.kind = 'note' " <>
      "AND m.path_hmac IS NULL AND NOT EXISTS (" <>
      holder <> ") ORDER BY m.id LIMIT 1) END)"
  end

  @root_by_id root_match.(@holder_by_id)
  @root_by_hmac root_match.(@holder_by_hmac)

  # S6 step 6: an attachment is read at its stored path unless its name key
  # is current (`name_key`, kept by `attachments_set_name_key`: folder
  # reference and name both current) AND its own chain moved; a stale row
  # keeps answering at its stored path (`Engram.Attachments.Location`).
  @att_here "AND (p.name_key IS NULL OR NOT " <> moved_chain.("p.folder_ref_id") <> ")"

  @att_by_hmac name_match.(
                 "attachments",
                 "",
                 "SELECT 1 FROM attachments p WHERE p.vault_id = ? AND p.path_hmac = ? " <>
                   "AND p.deleted_at IS NULL " <> @att_here,
                 @moved,
                 moved_chain.("m.folder_ref_id")
               )

  # Many paths in one statement: their distinct prefixes as a trie, one row
  # each (`i`, its parent prefix `p`, 0 at the root, and its segment's
  # `name_hmac`), walked down level by level with the same LATERAL probe of
  # `folders_live_name_ids` per prefix. The recursion follows the trie, which
  # is finite and acyclic whatever `parent_id` holds. A prefix with no live
  # row ends its branch. Each probe also names the tenant as a bound value
  # (`f.user_id = ?`, beside the policy's own): the planner then costs the
  # tenant's real folder count from its statistics instead of the average,
  # so a probe of a large tenant is never planned as a scan of its
  # `folders_user` entries (the caller sends it unnamed, so no generic plan
  # replaces that estimate). Params: prefix ids, parent ids, segment
  # hashes, user id, vault id, user id, vault id.
  # Parenthesized: Ecto inlines a fragment source after FROM as is.
  @walk_many """
  (WITH RECURSIVE q(i, p, h) AS (
     SELECT * FROM unnest(?::int4[], ?::int4[], ?::bytea[])
   ), w(i, id) AS (
     SELECT q.i, c.id FROM q CROSS JOIN LATERAL (
       SELECT f.id FROM folders f
       WHERE f.user_id = ? AND f.vault_id = ? AND f.parent_id IS NULL
         AND f.name_hmac = q.h AND f.deleted_at IS NULL
       LIMIT 1
     ) c
     WHERE q.p = 0
     UNION ALL
     SELECT q.i, c.id FROM w JOIN q ON q.p = w.i CROSS JOIN LATERAL (
       SELECT f.id FROM folders f
       WHERE f.user_id = ? AND f.vault_id = ? AND f.parent_id = w.id
         AND f.name_hmac = q.h AND f.deleted_at IS NULL
       LIMIT 1
     ) c
   )
   SELECT w.i, w.id FROM w)
  """

  @doc """
  `(i, id)` for every prefix of a path trie that has a live folder row (see
  the comment above; params: prefix ids, parent ids, segment hashes, user
  id, vault id, user id, vault id). One probe of `folders_live_name_ids` per
  distinct prefix. Send it unnamed (`prepare: :unnamed`).
  """
  defmacro walk_many, do: @walk_many

  @doc "`? = (<walk>)`: a folder id column against the walk (params: column, then the walk's, then the depth)."
  defmacro id_eq, do: "? = (" <> @walk <> " SELECT w.id FROM w WHERE w.i = ?)"

  @doc """
  The id of the note the path's folder row and name name, or NULL
  (the name match above): the holder keyed on `path_id` (`note_split` done).
  Params: vault id x3, the walk's four, casefolded name hash, depth, exact
  name hash, vault id, path id.
  """
  defmacro name_match_by_id, do: @by_id

  @doc "`name_match_by_id/0` with the holder keyed on `path_hmac` (before `note_split`)."
  defmacro name_match_by_hmac, do: @by_hmac

  @doc """
  The id of the note with no stored path key at a ROOT path, found by name
  (release M), or NULL; the holder keyed on `path_id`. Params: vault id x2,
  name key, exact name hash, vault id, path id.
  """
  defmacro root_match_by_id, do: @root_by_id

  @doc "`root_match_by_id/0` with the holder keyed on `path_hmac` (before `note_split`)."
  defmacro root_match_by_hmac, do: @root_by_hmac

  # Release O, names-only lookups (`Engram.Notes.Location.names_only?/0`:
  # `notes_name_live` valid, so at most one live note per folder row and
  # exact name). The live note one BOUND `(name_key, name_hmac)` pair
  # names, a probe of `notes_by_name_key_live`; bound, not walked in the
  # statement, which cost 7 ms of planning a call as `engram_app` (MCP
  # get_notes 21 -> 40 ms on staging). Params: vault id, name key, exact
  # name hash.
  #
  # The vault is only CHECKED (`IS TRUE`, which no index can serve). As an
  # index condition it tied the probe with every vault-led index in a vault no
  # ANALYZE has seen, estimated at one row, and a first sync read the whole
  # vault once per created note (Engram#3170). The index leads with `name_key`,
  # which holds the folder row's id, so it names at most one vault anyway.
  # The exact name is checked too: as an index condition it drew a skip scan of
  # `notes_name_live (vault_id, folder_ref_id, name_hmac)`, every tenant's
  # folders, while few were in the statistics.
  @note_id_by_key "(SELECT m.id FROM notes m WHERE (m.vault_id = ?) IS TRUE AND m.name_key = ? " <>
                    "AND (m.name_hmac = ?) IS TRUE AND m.deleted_at IS NULL AND m.kind = 'note' " <>
                    "ORDER BY m.id LIMIT 1)"

  # The same, its folder walked in the statement: only for a path whose
  # folder did not exist when the lookup was built (a write that creates
  # the folder reruns the query it built first). Params: vault id, the
  # walk's four, the casefolded name hash, the depth, the exact name hash.
  @note_by_name "(SELECT m.id FROM notes m WHERE (m.vault_id = ?) IS TRUE AND m.name_key = (" <>
                  @walk <>
                  " SELECT ? || uuid_send(w.id) FROM w WHERE w.i = ?) AND (m.name_hmac = ?) IS TRUE " <>
                  "AND m.deleted_at IS NULL AND m.kind = 'note' ORDER BY m.id LIMIT 1)"

  @doc "The live note one bound `(name_key, name_hmac)` pair names, or NULL (see `@note_id_by_key`)."
  defmacro note_id_by_key, do: @note_id_by_key

  @doc "The live note a path's folder row and name name, walked in the statement, or NULL."
  defmacro note_by_name, do: @note_by_name

  @doc """
  `name_match_by_hmac/0` for an attachment (S6 step 6), same params: the
  live attachment a path's folder row and name name, or NULL.
  """
  defmacro attachment_name_match, do: @att_by_hmac

  @doc "`EXISTS` a live folder of the vault renamed without a cascade (param: vault id)."
  defmacro moved, do: @moved

  @doc "`EXISTS` a live note of the vault with no stored path key (release M; param: vault id)."
  defmacro keyless, do: @keyless

  @doc """
  Whether a note lookup in the vault needs the name arms (release M): a
  folder moved without a cascade, or a live note with no stored path key.
  Params: vault id x2.
  """
  defmacro named, do: @named

  @doc """
  `named/0` for the `moved__` column of a read of `vault` (an expression:
  `type(^id, Ecto.UUID)` or a row's `vault_id`), skipping its keyless probe
  once names are the only address (`Engram.Notes.Location.names_only?/0`).
  Use inside a query or `dynamic`.
  """
  defmacro named_probe(vault) do
    quote do
      fragment(
        unquote(@named_probe),
        type(^Engram.Notes.Location.names_only?(), :boolean),
        unquote(vault),
        unquote(vault),
        unquote(vault)
      )
    end
  end

  @doc """
  `EXISTS` a folder renamed without a cascade on the chain of the folder id
  given (param: the id, usually a note's `folder_ref_id` column): its notes'
  stored paths are stale (S5). O(depth) primary-key probes.
  """
  defmacro moved_chain, do: @moved_chain

  @doc """
  Whether a folder, or a live one under it, was made on purpose or holds a live
  note or attachment. Params: the folder id, vault id x3.
  """
  defmacro filled, do: @filled
end
