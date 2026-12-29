defmodule Engram.Notes.Location do
  @moduledoc """
  Where a note is, read from its folder row and its own name (O(1) folder
  rename plan, S3 read switch, Engram#2523). The one module every by-path
  lookup and every derived output path goes through.

  A note row stores `folder_ref_id` plus its name (`Engram.Notes.Name`, S2).
  Writers still cascade in S3, so the STORED path stays the truth: it is
  what the plugin holds and what the unique `notes_path_live` slot names.
  With `on?/0`:

    * **by-path lookup** (`at_any/7`): in a vault `named?/2`
      finds moved, ONE statement, `(path_key AND here) OR id = <name match>`.
      A live note whose stored path key is the asked path is that path's
      note unless a folder on its own chain was renamed without a cascade
      (`here`, S5: such a note keeps its old stored path, and must not
      answer for it;
      `Engram.Notes.free_stale_slot/3` frees that key for a writer that
      wants it). Only in a vault holding a
      folder moved without a cascade (from S5 on, so never in S3 alone) and
      only when no row holds the path does the name answer: the folder part
      of the path is walked on `folders_live_name_ids` (`Engram.Folders.WalkSql`,
      one index-only probe per segment), then the note is probed on
      `notes_name_key_live` by `(vault_id, name_key)`, the stored
      `name_ci_hmac || folder_ref_id` the `notes_set_name_key` trigger keeps
      (NULL unless the name stamp is current), with the exact `name_hmac`.
      Only a note whose own chain moved answers by name (the output rule
      below, so a drift row answers only at its stored path); several give
      the lowest id, never two rows. Every
      qual compares a plain column to a bound value or an InitPlan result,
      so each drives its index under FORCE RLS
      (docs/context/rls-leakproof-index-quals.md). The caller decides
      moved-ness first (`named?/2`, one probe of `folders_moved_live`), so
      an unmoved vault sends 0.83.0's statement as is: planning the arms
      cost 7 ms a call as `engram_app`. A moved vault adds depth + 2 index
      probes. Never a scan of a folder or a vault.
    * **output paths** (`chains/1`, `put_paths/3`, `paths/3`, the
      listings): release M reads every live note's path from its folder
      row plus its name (`shown/3`, the one rule), in every vault: one chain
      statement per batch. The derived path is used when the note's own
      chain moved without a cascade (S5), when it has no stored path
      (release N's write shape: M is N's rollback target), or, while
      `on?/0`, when it equals the stored path (the decrypted path or
      `path_hmac`). A row whose derived path disagrees (drift) is shown at
      its stored path, as release L shows it, so L and M never disagree on
      a row L can read; it and every other fallback (no name address, a
      broken chain) is counted (`[:engram, :location, :read]` and a
      `location fallback` log line).

  A name is trusted only while `name_stamp` is `stamp(path_nonce)` or
  `stamp(name_nonce)` (`NameKeys.current?/3`)
  (`Engram.Crypto.NameKeys`): the previous release (a rolling deploy, a
  rollback) rewrites the path without the name, which stales the stamp.
  Rows with no `folder_ref_id` (the root, or an unresolved folder), rows at
  the root row (`Rows.root_id/1`, S6 step 1: never under a moved folder) and
  tombstones are read and shown by their stored path.

  Gate (`on?/0`): the S2 `note_name` ledger is done (read from the ledger
  row, cached a minute per node, so `DataMigrations.reopen/2` turns names
  off within the minute), or release P's drop has run (no stored path key
  is left to read, `PathWrites.contracted?/0`). Off, a vault with no
  folder moved without a cascade is read exactly as the path read did.

  Latch: a vault holding a folder moved without a cascade (`named?/2`,
  `WalkSql.moved/0`, one `folders_moved_live` probe per operation, no vault
  scan) ALWAYS reads names, whatever `on?/0` says. Its moved notes' stored
  paths are their OLD paths, so a path-only read would serve them at the old
  place and let a create at the shown path mint a second row with the same
  folder row and name: two notes at one shown path once names come back.
  Per row, a name is still trusted only while its stamp is current
  (`derivable?/1`, the `name_key` trigger), so a reopened or bumped
  `note_name` ledger only drops the rows it has not refilled back to their
  stored paths. `on?/0` still gates the S3 wire extras and new folder
  moves (`Engram.Folders.WriteStop.on?/0`: off, a folder move is refused).

  Release M lookups: a note with no stored path key is found by name only
  (`at_any/7`'s name arm, the root's included): `named?/2` and the in-statement
  gate (`WalkSql.named/0`) also probe for such a note, so a vault without
  one (every vault before release N) sends exactly L's lookup. Every other
  row is found by its stored key, which for a row shown at its derived path
  IS the derived path's key.

  Not read here: `notes.folder_hmac` (release E stops writing it).
  """

  import Ecto.Query

  alias Engram.Crypto
  alias Engram.Crypto.{Envelope, NameKeys, PathCrypto}
  alias Engram.DataMigrations.{Entry, NoteName, NoteNameKey}
  alias Engram.Folders.{Rows, WalkSql}
  alias Engram.Logger.Metadata
  alias Engram.Notes.{Helpers, Keys, Name, PathWrites}
  alias Engram.Repo

  require Logger
  require NameKeys
  require WalkSql

  @doc """
  The S5 readers' capability level (Engram#2523): a node answering 1 reads,
  writes next to, deletes and restores notes under a folder moved without
  a cascade correctly; 2 also serves such a move to plugins older than S4
  (the moved-folder feed, `Engram.Notes.list_moved_changes/4`, the manifest's
  moved seq, shown-path announces). This build no longer asks peers for it,
  but every release from the rollback floor up to T1e does (over `:erpc`,
  `Engram.Cluster.Readiness.peers_report/4`, which counts a missing function
  as behind and falls back to the cascade), so it stays until the floor
  passes the first release without the asking side.
  """
  @spec s5_reads() :: 2
  def s5_reads, do: 2

  @doc """
  The columns `paths/2` reads from a row, beside `id`, `vault_id`,
  `deleted_at` and the path ciphertext: the name address, and the stored
  path key a derived path is checked against (release M, `shown/3`).
  """
  @spec fields() :: [
          :folder_ref_id
          | :name_ciphertext
          | :name_nonce
          | :name_stamp
          | :path_hmac
          | :path_nonce,
          ...
        ]
  def fields,
    do: [:folder_ref_id, :name_ciphertext, :name_nonce, :name_stamp, :path_hmac, :path_nonce]

  @doc """
  THE field list of every partial `notes` select that shows or derives a
  note's location (`with_keyless_path/3`, `paths/3`, `shown_path/3`, `put_paths/3`,
  `chains/1`): the row's identity and AAD inputs, its stored path envelope,
  and `fields/0`, plus the caller's `extra` fields. A list without
  `fields/0` makes a keyless note (release N) look unanchored: no derived
  path, an error log, a wrong extension. Every such select goes through
  this; `test/lint/location_select_fields_lint_test.exs` fails on a field
  list naming the stored path that does not.

  `lean: true` leaves out what only a struct read needs (`kind`,
  `user_id`, the folder envelope): a vault-wide read that only derives
  paths (`Engram.Notes.NameIndex`), 60-120 B a row less.
  """
  @spec select_fields([atom()], keyword()) :: [atom()]
  def select_fields(extra \\ [], opts \\ []) do
    struct_only =
      if opts[:lean], do: [], else: [:kind, :user_id, :folder_ciphertext, :folder_nonce]

    Enum.uniq(
      [:id, :vault_id, :deleted_at, :dek_version, :path_ciphertext, :path_nonce] ++
        struct_only ++ fields() ++ extra
    )
  end

  # Names off (the `note_name` ledger not done; release P retired the
  # `name_reads` kill switch, and once P's drop has run names are always
  # on) is exactly release L's reads, with two exceptions:
  #   (a) reads L already had (S3/S5): a note under a folder moved without a
  #       cascade is shown and found by name, and its chain read; the
  #       moved-folder latch (`named?/2`) still sends the name arms;
  #   (b) a note with no stored path (release N's shape) stays derived and
  #       found by name: it has no stored path to fall back to.
  # Every read release M added is gated here: the chain read of a keyed
  # row (`chains/1`, `page_chains/2`), the derived shown path of a keyed row
  # (`shown/3` `:off`, `shown_path/3`), and the whole-vault location read of
  # the listings (`listing_moves/3`, `vault_moves/2`).
  @doc "Whether readers use names (the `note_name` ledger is done, or the stored path keys are gone)."
  @spec on?() :: boolean()
  def on?, do: PathWrites.contracted?() or ledger_done?()

  # Read from the ledger row itself, not `NoteName.done?/0`, whose `true` is
  # kept for the node's lifetime (`Engram.Notes.Keys.ids?/0` does the same).
  # `:name_reads_ledger` is unset in prod (the row is read); the test suite
  # sets `:done`, prod's state, since its DB never completes the ledger
  # (`config/test.exs`).
  defp ledger_done? do
    Engram.ServiceConfig.get(:name_reads_ledger, :read) == :done or
      ledger_row_done?(NoteName.name(), NoteName.version())
  end

  # `NoteNameKey`'s ledger, read the same way: every legacy live note keyed.
  defp name_keys_done? do
    Engram.ServiceConfig.get(:note_name_key_ledger, :read) == :done or
      ledger_row_done?(NoteNameKey.name(), NoteNameKey.version())
  end

  @doc """
  Drops this node's cached ledger answer for `name` (`ledger_row_done?/2`).
  `Engram.DataMigrations.forget/2` calls it on every node a reopen reaches.
  """
  @spec forget_done(String.t()) :: :ok
  def forget_done(name), do: Engram.Cache.evict_local(:note_name, {:done, name})

  @doc """
  Drops the cached ledger answer for `name` on every node, after the commit
  that completed it (`Engram.DataMigrations.mark_done/2`), so a node that
  cached "not done" reads the row again now instead of after the TTL.
  """
  @spec done_everywhere(String.t()) :: :ok
  def done_everywhere(name), do: Engram.Cache.evict(:note_name, {:done, name})

  defp ledger_row_done?(name, version) do
    Engram.Cache.fetch(:note_name, {:done, name}, fn ->
      Repo.exists?(
        from(e in Entry,
          where: e.name == ^name and e.version >= ^version and not is_nil(e.completed_at)
        )
      )
    end)
  end

  @doc """
  What a by-path lookup in `vault_id` passes `at_any/7` as
  `named?`: names are on AND the vault holds a folder moved without a
  cascade. One statement, a single probe of `folders_moved_live` (empty
  everywhere until S5), in `user_id`'s tenant transaction (the caller's
  when it is in one, else its own).

  Why a statement of its own: the lookup runs unnamed (`Keys.lookup?/1`),
  so Postgres plans it on every call, and planning the walk and name-match
  arms as `engram_app` took 7.1-7.5 ms against 1.0 ms without them
  (staging 2026-11-13, MCP get_notes 40 ms median against 0.83.0's 21).
  The probe is a named statement with a cached plan; an unmoved vault then
  sends exactly 0.83.0's lookup (docs/context/notes-generic-plan-mis-pick.md,
  "send fewer parts").

  One answer per operation: a caller that looks up more than once (a
  rename's claim and row checks, a read-modify-write's read and write)
  probes once and passes the answer down. A retry in a new transaction,
  or an upsert's snapshot retry, probes again.

  Race: a folder moved between this probe and the lookup is missed by that
  one lookup, which then answers as it would have just before the move
  (stored paths, which an uncascaded move does not change). Only S5 writes
  such a move; the next lookup sees it. And a request that names the NEW
  path always comes after the move committed (the client learns that path
  from the move), so its probe already sees the move; only a guess of a
  path no one was told can land in the window, and 0.83.0 misses that one
  too. The same holds the other way: a stale `true` sends arms whose own
  in-statement probe (`WalkSql.moved/0`) turns them off.
  """
  @spec named?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def named?(user_id, vault_id) do
    # Release M: also a vault holding a live note with no stored path key
    # (release N's write shape), which only its name finds (`WalkSql.named/0`,
    # one more index probe).
    Repo.with_tenant!(user_id, fn ->
      Repo.one(
        from(_ in fragment("(SELECT)"),
          select: WalkSql.named_probe(type(^vault_id, Ecto.UUID))
        )
      )
    end)
  end

  @doc """
  The filter for the live notes at any of `paths` (sanitized, a few dozen at
  most) in `vault_id`, under the user's `filter_key`. `ids?` (`Keys.ids?/0`)
  and `named?` (`named?/2`) are read once by the caller, so the filter and the
  partial-index predicates agree. Not `named?`: 0.83.0's path-key filter,
  nothing more.

  Release O: once names are the only address (`names_only?/0`), by folder row
  and name alone (`by_name/4`), never a stored path key, whose live indexes
  release P drops. Otherwise release N's lookup, unchanged. A caller that
  shapes its query by `names_only?/0` passes the answer it read, so a cached
  answer that turns over in between cannot pair one lookup's filter with the
  other's scope.
  """
  @spec at_any(map(), binary(), Ecto.UUID.t(), [String.t()], boolean(), boolean(), boolean()) ::
          Ecto.Query.dynamic_expr()
  def at_any(user, filter_key, vault_id, paths, ids?, named?, by_name? \\ names_only?()) do
    if by_name?,
      do: by_name(user, filter_key, vault_id, paths),
      else: stored_or_named(filter_key, vault_id, paths, ids?, named?)
  end

  defp stored_or_named(filter_key, _vault_id, [path], ids?, false),
    do: Keys.eq(:path, Crypto.hmac_field(filter_key, path), ids?)

  defp stored_or_named(filter_key, _vault_id, paths, ids?, false),
    do: Keys.in_any(:path, Enum.map(paths, &Crypto.hmac_field(filter_key, &1)), ids?)

  defp stored_or_named(filter_key, vault_id, paths, ids?, true) do
    paths
    |> Enum.uniq()
    |> Enum.map(fn path ->
      named(
        filter_key,
        vault_id,
        path,
        Keys.eq(:path, Crypto.hmac_field(filter_key, path), ids?),
        ids?
      )
    end)
    |> Enum.reduce(dynamic(false), &dynamic(^&2 or ^&1))
  end

  @doc """
  Whether names are a live note's only address (release O): the
  `note_name` ledger is done and names are on (`on?/0`), the
  `note_name_key` ledger is done (no live note the `notes_set_name_key`
  trigger would key is unkeyed; a note it cannot key, with no folder
  reference or name hash or a stale name, is `NoteName`'s and `RootRefs`'
  work, gated by `on?/0` and P's own count; until then an unkeyed note is
  found at no path), and `notes_name_live` is valid
  (`Engram.Notes.PathWrites.name_guard_valid?/0`), so a folder row and exact
  name name at most one live note. Prod's install
  is; a self-host or fresh one whose backfill or guard is not done keeps
  release N's reads (stored keys, drift at its stored path), and release
  P's drop waits for both. Once that drop has run, always (no stored key
  is left to read).
  """
  @spec names_only?() :: boolean()
  def names_only?,
    do:
      PathWrites.contracted?() or
        (on?() and name_keys_done?() and PathWrites.name_guard_valid?())

  # Names only: ONE resolution of the distinct folder parts in their own
  # `folders` statement, then one bound `notes_by_name_key_live` probe per
  # path (`WalkSql.note_id_by_key/0`), so nothing is walked or planned in
  # the `notes` statement. A path whose folder did not exist when this was
  # built (a write creates it, then reruns the query it built first) walks
  # in the statement (`WalkSql.note_by_name/0`).
  defp by_name(user, filter_key, vault_id, paths) do
    keys = Repo.with_tenant!(user.id, fn -> name_keys(user, filter_key, vault_id, paths) end)
    resolved = MapSet.new(keys, &elem(&1, 0))

    walked =
      paths
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(resolved, &1))
      |> Enum.map(&walked(filter_key, vault_id, &1))
      |> Enum.reduce(dynamic(false), &dynamic(^&2 or ^&1))

    Enum.reduce(keys, walked, fn {_path, key, exact}, acc ->
      dynamic(
        [n],
        ^acc or
          n.id ==
            fragment(
              WalkSql.note_id_by_key(),
              type(^vault_id, Ecto.UUID),
              type(^key, :binary),
              type(^exact, :binary)
            )
      )
    end)
  end

  defp walked(filter_key, vault_id, path) do
    {folders, [name]} = path |> String.split("/") |> Enum.split(-1)
    segs = Enum.map(folders, &Rows.name_hmac(filter_key, &1))

    dynamic(
      [n],
      n.id ==
        fragment(
          WalkSql.note_by_name(),
          type(^vault_id, Ecto.UUID),
          type(^vault_id, Ecto.UUID),
          type(^segs, {:array, :binary}),
          type(^vault_id, Ecto.UUID),
          type(^segs, {:array, :binary}),
          type(^Name.ci_hmac(filter_key, name), :binary),
          ^length(segs),
          type(^Name.hmac(filter_key, name), :binary)
        )
    )
  end

  @doc """
  `%{path => exact name hash <> folder row id (16 bytes)}` for the `paths`
  whose folder row exists: what a live note's `name_hmac || uuid_send(folder_ref_id)`
  is when it sits at that path (one `folders` read). Unique per live note
  (`notes_name_live`), so it orders keyless rows by the asked path exactly
  where two asked paths share a name.
  """
  @spec name_folder_keys(map(), binary(), Ecto.UUID.t(), [String.t()]) :: %{
          String.t() => binary()
        }
  def name_folder_keys(user, fk, vault_id, paths) do
    Repo.with_tenant!(user.id, fn ->
      for {path, key, exact} <- name_keys(user, fk, vault_id, paths),
          into: %{},
          do: {path, exact <> binary_part(key, byte_size(key) - 16, 16)}
    end)
  end

  # `[{path, name_key, name_hmac}]` for the `paths` whose folder row exists
  # (a root path is the vault's root row, no walk). Call inside the tenant.
  defp name_keys(user, fk, vault_id, paths) do
    split = folder_split(paths)
    folders = for {_, f, _} <- split, f != "", uniq: true, do: f
    ids = if folders == [], do: %{}, else: Rows.ids_by_path(user, vault_id, folders)

    for {path, folder, name} <- split,
        fid = if(folder == "", do: Rows.root_id(vault_id), else: ids[folder]),
        fid != nil,
        do: {path, Name.ci_hmac(fk, name) <> Ecto.UUID.dump!(fid), Name.hmac(fk, name)}
  end

  @doc """
  `%{path => id}` for the live notes SHOWN at `paths` by name alone: under
  a folder moved without a cascade, on their own chain (the output rule),
  which no stored path key names. For a batch (a cascade claim, a restore)
  where `at_any/7`'s walk per path is too many: ONE walk of the distinct
  folder parts (`Rows.ids_by_path/3`) and ONE probe set on
  `notes_name_key_live`, so O(distinct folders + paths) index probes in two
  statements. The lowest id per path. Callers merge their stored-key
  holders over it (a holder wins, as in the lookup).
  """
  @spec named_ids_at(map(), Ecto.UUID.t(), [String.t()], :notes | :attachments) ::
          %{String.t() => Ecto.UUID.t()}
  def named_ids_at(user, vault_id, paths, table \\ :notes) do
    # A key that does not load raises: %{} says that no note is there.
    with split when split != [] <- folder_split(paths),
         fk when is_binary(fk) <- Crypto.filter_key_or_nil!(user) do
      Repo.with_tenant!(user.id, fn ->
        folders = for {_, f, _} <- split, f != "", uniq: true, do: f
        ids = if folders == [], do: %{}, else: Rows.ids_by_path(user, vault_id, folders)

        # One entry per PATH: case variants share a name key, not an entry.
        wanted =
          for {path, folder, name} <- split,
              fid = if(folder == "", do: Rows.root_id(vault_id), else: ids[folder]),
              fid != nil,
              do: {path, Name.ci_hmac(fk, name) <> Ecto.UUID.dump!(fid), Name.hmac(fk, name)}

        if wanted == [], do: %{}, else: name_holders(table, vault_id, wanted)
      end)
    else
      _ -> %{}
    end
  end

  # A root path has the folder part "": its folder is the vault's root row
  # (`Rows.root_id/1`), which only a note with no stored path key (release
  # M) answers by name at, so no walk is sent for it.
  defp folder_split(paths) do
    for path <- Enum.uniq(paths),
        {folders, [name]} <- [path |> String.split("/") |> Enum.split(-1)],
        do: {path, Enum.join(folders, "/"), name}
  end

  # `name_key` is trigger-kept and not on the schema, so the row is read
  # schemaless. One `notes_name_key_live` probe per key (a LATERAL, LIMIT 1,
  # lowest id): a plain join or `= ANY(...)` plans as a vault read under
  # FORCE RLS (the RLS plan spec).
  defp name_holders(table, vault_id, wanted) do
    paths = Enum.map(wanted, &elem(&1, 0))

    from(
      k in fragment(
        "SELECT * FROM unnest(?::int4[], ?::bytea[], ?::bytea[]) AS t(i, key, exact)",
        ^Enum.to_list(0..(length(wanted) - 1)),
        ^Enum.map(wanted, &elem(&1, 1)),
        ^Enum.map(wanted, &elem(&1, 2))
      ),
      as: :k,
      inner_lateral_join: n in subquery(holder_probe(table, vault_id)),
      on: true,
      select: {k.i, type(n.id, Ecto.UUID)}
    )
    |> Repo.all()
    |> Map.new(fn {i, id} -> {Enum.at(paths, i), id} end)
  end

  # One `*_name_key_live` probe (S6 step 6: attachments carry the same key).
  # A note with a stored key answers by name only under a folder moved
  # without a cascade (its key answers elsewhere), except once names are the
  # only address (release O, `names_only?/0`): then every live note answers
  # by name, keyed or not (`notes_name_live` makes the match unique), since
  # the stored-key reads are off (a welcome seed is keyed).
  defp holder_probe(:notes, vault_id) do
    query = from(n in "notes", where: n.kind == "note")

    if names_only?(),
      do: holder_probe(query, vault_id, dynamic(true)),
      else: holder_probe(query, vault_id, keyed_only_moved())
  end

  defp holder_probe(:attachments, vault_id),
    do: holder_probe(from(n in "attachments"), vault_id, keyed_only_moved())

  defp keyed_only_moved,
    do: dynamic([n], is_nil(n.path_hmac) or fragment(WalkSql.moved_chain(), n.folder_ref_id))

  defp holder_probe(query, vault_id, own) do
    from(n in query,
      where:
        n.vault_id == type(^vault_id, Ecto.UUID) and n.name_key == parent_as(:k).key and
          not is_nil(n.name_key) and is_nil(n.deleted_at) and
          n.name_hmac == parent_as(:k).exact,
      where: ^own,
      order_by: n.id,
      limit: 1,
      select: %{id: n.id}
    )
  end

  @doc """
  How many stale stored path slots a writer frees in a chain (a slot held by
  a row whose own slot is held, and so on) before it gives up: notes
  (`Engram.Notes.free_stale_slot/5`) and attachments
  (`Engram.Attachments.settle/3`).
  """
  @spec stale_chain_depth() :: 64
  def stale_chain_depth, do: 64

  # The stored path's row, or the row the path's folder row and name name
  # (`WalkSql.name_match_by_id/0`): `path_key OR id = <name match>`. Both
  # arms compare a plain column to a bound value or an InitPlan parameter,
  # so under FORCE RLS each drives its own index (`notes_path_live`, the
  # primary key); a qual applying a non-leakproof function to a column would
  # drive none, and the lookup would read the whole vault
  # (docs/context/rls-leakproof-index-quals.md). Sent only for a vault
  # holding a folder moved without a cascade (`named?/2`), and matches only
  # when no live note holds the path (a holder whose own chain moved holds
  # only a stale key, `WalkSql`). In a vault with no such folder,
  # every lookup, push, delete and CRDT create reads stored paths exactly as
  # 0.83.0 did.
  defp named(filter_key, vault_id, path, path_key, ids?) do
    case path |> String.split("/") |> Enum.split(-1) do
      {[], [name]} ->
        key = Name.ci_hmac(filter_key, name) <> Ecto.UUID.dump!(Rows.root_id(vault_id))
        hmac = Crypto.hmac_field(filter_key, path)

        dynamic(
          [n],
          ^path_key or n.id == ^root_match(vault_id, key, Name.hmac(filter_key, name), hmac, ids?)
        )

      {folders, [name]} ->
        segs = Enum.map(folders, &Rows.name_hmac(filter_key, &1))
        hmac = Crypto.hmac_field(filter_key, path)
        ci = Name.ci_hmac(filter_key, name)
        exact = Name.hmac(filter_key, name)

        dynamic(
          [n],
          (^path_key and ^here()) or
            n.id == ^name_match(vault_id, segs, ci, exact, hmac, ids?)
        )
    end
  end

  @doc """
  S5: a row found by its stored path key is at that path unless a folder
  on its own chain was renamed without a cascade (then its stored path is
  the old one, and it is shown, and found by name, where its folder row
  puts it). Drift rows, rows with no folder reference and rows whose name
  stamp is not current keep their stored path, as in S3: the display's
  rule (`derivable?/1`), so a stale row (a `note_name` refill, a
  previous-release rename) is found where it is shown. A filter on the
  rows the path key matched: no index, O(depth) primary-key probes for
  them only. Every by-path reader uses it (`at_any/7`, `Notes` batch lookups).
  """
  @spec here() :: Ecto.Query.dynamic_expr()
  def here do
    dynamic(
      [n],
      is_nil(n.folder_ref_id) or
        fragment(NameKeys.not_current_sql(), n.name_stamp, n.path_nonce, ^NameKeys.version()) or
        not fragment(WalkSql.moved_chain(), n.folder_ref_id)
    )
  end

  defp name_match(vault_id, segs, ci, exact, hmac, true) do
    dynamic(
      fragment(
        WalkSql.name_match_by_id(),
        type(^vault_id, Ecto.UUID),
        type(^vault_id, Ecto.UUID),
        type(^vault_id, Ecto.UUID),
        type(^vault_id, Ecto.UUID),
        type(^segs, {:array, :binary}),
        type(^vault_id, Ecto.UUID),
        type(^segs, {:array, :binary}),
        type(^ci, :binary),
        ^length(segs),
        type(^exact, :binary),
        type(^vault_id, Ecto.UUID),
        type(^Keys.id(hmac), Ecto.UUID)
      )
    )
  end

  defp name_match(vault_id, segs, ci, exact, hmac, false) do
    dynamic(
      fragment(
        WalkSql.name_match_by_hmac(),
        type(^vault_id, Ecto.UUID),
        type(^vault_id, Ecto.UUID),
        type(^vault_id, Ecto.UUID),
        type(^vault_id, Ecto.UUID),
        type(^segs, {:array, :binary}),
        type(^vault_id, Ecto.UUID),
        type(^segs, {:array, :binary}),
        type(^ci, :binary),
        ^length(segs),
        type(^exact, :binary),
        type(^vault_id, Ecto.UUID),
        type(^hmac, :binary)
      )
    )
  end

  defp root_match(vault_id, key, exact, hmac, true) do
    dynamic(
      fragment(
        WalkSql.root_match_by_id(),
        type(^vault_id, Ecto.UUID),
        type(^vault_id, Ecto.UUID),
        type(^key, :binary),
        type(^exact, :binary),
        type(^vault_id, Ecto.UUID),
        type(^Keys.id(hmac), Ecto.UUID)
      )
    )
  end

  defp root_match(vault_id, key, exact, hmac, false) do
    dynamic(
      fragment(
        WalkSql.root_match_by_hmac(),
        type(^vault_id, Ecto.UUID),
        type(^vault_id, Ecto.UUID),
        type(^key, :binary),
        type(^exact, :binary),
        type(^vault_id, Ecto.UUID),
        type(^hmac, :binary)
      )
    )
  end

  @doc """
  The folder rows `put_paths/3` needs to show `rows` where their folders
  are: `Rows.chain_rows/3` for the folders of the rows `derivable?/1`
  picks, one statement per vault among them, O(distinct folders x depth)
  primary-key probes. Release M reads them in every vault (the derived path
  is the primary read, `shown/3`). Call it inside the tenant transaction
  that read `rows`; nil when no row has a name address.
  """
  @spec chains([map()]) :: [map()] | nil
  def chains(rows) do
    case Enum.filter(rows, &derivable?/1) do
      [] ->
        nil

      rows ->
        # Names off is release L: a keyed row's chain is read only in
        # a vault holding a folder moved without a cascade (`moved_only`);
        # a keyless row (exception b) still has its chain read.
        {keyless, keyed} =
          if on?(), do: {rows, []}, else: Enum.split_with(rows, &(stored_key(&1) == :none))

        group_chains(keyless, []) ++ group_chains(keyed, moved_only: true)
    end
  end

  defp group_chains([], _opts), do: []

  defp group_chains(rows, opts) do
    rows
    |> Enum.group_by(& &1.vault_id, & &1.folder_ref_id)
    |> Enum.flat_map(fn {vault_id, ids} -> Rows.chain_rows(vault_id, Enum.uniq(ids), opts) end)
  end

  @doc """
  The chains a page read with `moved_column/1` needs (`chains/1`): with
  names on, always; off (release L), only when the page says its
  vault holds a folder moved without a cascade or a note with no stored
  path (exception b), so an unmoved vault sends no chain statement, as L did.
  """
  @spec page_chains([map()], [map()] | nil) :: [map()] | nil
  def page_chains(probed_rows, rows \\ nil) do
    # Keyless rows need `moved__`, not `folders_moved__`: names off, it alone derives them.
    if on?() or moved?(probed_rows), do: chains(rows || probed_rows)
  end

  @doc """
  The select extra a page query of `vault_id` carries: whether the vault
  holds a folder moved without a cascade. Release M derives every page
  whatever it says (`chains/1`); it still gates the attachment listing.
  """
  @spec moved_column(Ecto.UUID.t()) :: map()
  def moved_column(vault_id),
    do: %{
      moved__: dynamic(WalkSql.named_probe(type(^vault_id, Ecto.UUID))),
      folders_moved__: dynamic(fragment(WalkSql.moved(), type(^vault_id, Ecto.UUID)))
    }

  @doc "Whether rows read with `moved_column/1` say the vault holds a folder moved without a cascade."
  @spec moved?([map()]) :: boolean()
  def moved?(rows), do: Enum.any?(rows, &(Map.get(&1, :moved__) == true))

  @doc """
  Whether rows read with `moved_column/1` say a FOLDER of the vault moved
  without a cascade (`moved?/1` also counts a keyless note, release N).
  What gates the attachments' derived locations: an attachment is never
  keyless, so only a moved folder changes where one is shown.
  """
  @spec folders_moved?([map()]) :: boolean()
  def folders_moved?(rows), do: Enum.any?(rows, &(Map.get(&1, :folders_moved__) == true))

  @doc "`folders_moved?/1` as a probe of its own (one `folders_moved_live` probe)."
  @spec folders_moved?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def folders_moved?(user_id, vault_id) do
    Repo.with_tenant!(user_id, fn ->
      Repo.one(
        from(_ in fragment("(SELECT)"),
          select: fragment(WalkSql.moved(), type(^vault_id, Ecto.UUID))
        )
      )
    end)
  end

  @doc """
  `%{id => path}`: where each row IS. A row gets its folder row's path plus
  its name by `shown/3`'s rule (one chain read, in its own tenant block
  unless the caller is in one); any other row, or one whose name or chain
  does not open, its stored path: the decrypted `:path` it carries, else its
  `path_ciphertext` decrypted here. Rows are notes of one user, from any of
  their vaults. `derive?` false reads stored paths only. A key that does not
  load raises: with no path, a note that is there answers no path at all.
  """
  @spec paths(map(), [map()], boolean()) :: %{Ecto.UUID.t() => String.t() | nil}
  def paths(user, rows, derive? \\ true)
  def paths(_user, [], _derive?), do: %{}

  def paths(user, rows, derive?),
    do: paths_with(user, Crypto.dek_or_nil!(user), rows, derive?)

  @doc """
  `paths/3` under an explicit `dek`: a DEK rotation reads rows under the
  new key before its flip makes it the user's (`Engram.Crypto.UserDekRotation`).
  """
  @spec paths_with(map(), binary() | nil, [map()], boolean()) ::
          %{Ecto.UUID.t() => String.t() | nil}
  def paths_with(user, dek, rows, derive? \\ true)
  def paths_with(_user, _dek, [], _derive?), do: %{}

  def paths_with(user, dek, rows, derive?) do
    derived =
      if dek && derive? do
        chains = Repo.with_tenant!(user.id, fn -> chains(rows) end)
        shown(dek, rows, chains)
      else
        %{}
      end

    Map.new(rows, &{&1.id, Map.get_lazy(derived, &1.id, fn -> stored(&1, dek) end)})
  end

  @doc """
  THE shown path of one note row: what every write decides old and new
  paths by (rename, relocate, re-create, the stale-key free). `paths/3`'s
  rule. nil when it does not decrypt.
  """
  @spec shown_path(map(), map(), boolean() | :probe) :: String.t() | nil
  def shown_path(user, row, moved? \\ :probe)

  def shown_path(user, row, moved?) do
    derive? =
      on?() or stored_key(row) == :none or
        (derivable?(row) and
           (moved? == true or (moved? == :probe and named?(user.id, row.vault_id))))

    Map.get(paths(user, [row], derive?), row.id)
  end

  @doc """
  A decrypted note that has no path (release N's write shape: no stored
  path; M is N's rollback target) with its `path` and `folder` set to its
  derived path (`paths_with/4`, one chain read). Any other note is returned
  as is, so a caller pays nothing for a note with a stored path. `dek`: an
  explicit key (a DEK rotation), else the user's. The one fallback every
  reader of a single decrypted note goes through (the index workers, the
  CRDT bind, delete by id, the rotation's fingerprint remap).
  """
  @spec with_keyless_path(map(), struct(), binary() | nil) :: struct()
  def with_keyless_path(user, note, dek \\ nil)

  def with_keyless_path(user, %{path: nil, kind: kind} = note, dek) when kind in ["note", nil] do
    dek =
      dek ||
        case Crypto.get_dek(user) do
          {:ok, dek} -> dek
          _ -> nil
        end

    case Map.get(paths_with(user, dek, [note]), note.id) do
      path when is_binary(path) -> %{note | path: path, folder: Helpers.extract_folder(path)}
      _ -> note
    end
  end

  def with_keyless_path(_user, note, _dek), do: note

  @doc """
  `note` (decrypted, with its location columns) at the path it is SHOWN at
  (`shown_path/3`): a note under a folder moved without a cascade keeps its
  old stored path, and `with_keyless_path/3` only fills a nil one. For a
  response that hands a note back (a version conflict). Any other note is
  returned as is.
  """
  @spec with_shown_path(map(), struct()) :: struct()
  def with_shown_path(user, %{kind: kind} = note) when kind in ["note", nil] do
    case shown_path(user, note) do
      path when is_binary(path) and path != note.path ->
        %{note | path: path, folder: Helpers.extract_folder(path)}

      _ ->
        note
    end
  end

  def with_shown_path(_user, note), do: note

  @doc """
  `with_keyless_path/3` for a list: the notes with no path (and only those) get
  their derived paths in one chain read (`put_paths/3`). Nothing is read
  for a list with none.
  """
  @spec with_paths(map(), [struct()]) :: [struct()]
  def with_paths(user, notes) do
    case Enum.filter(notes, &(&1.path == nil and Map.get(&1, :kind) in ["note", nil])) do
      [] ->
        notes

      bare ->
        shown = Map.new(put_paths(user, bare), &{&1.id, &1})
        Enum.map(notes, &Map.get(shown, &1.id, &1))
    end
  end

  @doc """
  `notes` (distinct encrypted `%Note{}` rows of one user) decrypted in one
  batch (`Crypto.decrypt_notes_batch/2`), in order: each `{:ok, note}`
  located, or its own decrypt error, so one bad row never fails the batch.
  `:keyless` fills only a missing path (`with_paths/2`), as the index
  workers read a note; `{:shown, chains}` puts every note where it is shown
  (`put_paths/3`). For batch readers that tolerate a bad row: search hits
  and the kwsearch bulk load.
  """
  @spec decrypt_located(
          Engram.Accounts.User.t(),
          [Engram.Notes.Note.t()],
          :keyless | {:shown, [map()] | nil | :read}
        ) :: [{:ok, Engram.Notes.Note.t()} | term()]
  def decrypt_located(user, notes, mode) do
    results = Crypto.decrypt_notes_batch(notes, user)
    plain = for {:ok, note} <- results, do: note

    located =
      case mode do
        :keyless -> with_paths(user, plain)
        {:shown, chains} -> put_paths(user, plain, chains)
      end

    by_id = Map.new(located, &{&1.id, {:ok, &1}})
    Enum.zip_with(notes, results, &Map.get(by_id, &1.id, &2))
  end

  @doc """
  `notes` (decrypted `%Note{}`s of one user) with `path` and `folder` set to
  where `shown/3` puts them (`chains/1`'s result, read with the notes;
  `:read` reads it here). A note that falls back keeps its stored path. A
  key that does not load raises: the stored path of a note under a moved
  folder is where it was, so a cascade would miss it and a device misplace it.
  """
  @spec put_paths(map(), [struct()], [map()] | nil | :read) :: [struct()]
  def put_paths(user, notes, chains \\ :read)
  def put_paths(_user, [], _chains), do: []

  def put_paths(user, notes, chains) do
    chains =
      if chains == :read,
        do: Repo.with_tenant!(user.id, fn -> chains(notes) end),
        else: chains

    case Crypto.dek_or_nil!(user) do
      nil ->
        notes

      dek ->
        shown = shown(dek, notes, chains)

        Enum.map(notes, fn note ->
          case Map.fetch(shown, note.id) do
            {:ok, path} when path != note.path ->
              %{note | path: path, folder: Helpers.extract_folder(path)}

            _ ->
              note
          end
        end)
    end
  end

  @doc """
  What a whole-vault listing (`/sync/manifest`; `/vault/tree` has its folder
  rows already and takes `listing_moves_from/3`) reads, in
  its own tenant transaction, to serve its notes at their derived paths:
  the vault's live notes' location columns (one O(notes) read of small
  columns, no content; `notes_manifest_name` covers it) and their chains.
  Release M reads it for every vault; `probed_rows` (rows read with
  `moved_column/1`) no longer gates it.
  """
  @spec listing_moves(map(), map(), [map()] | nil) :: {[map()], [map()]} | nil
  def listing_moves(user, vault, probed_rows) do
    # Keyless rows need `moved__`, not `folders_moved__`: names off, it alone derives them.
    if on?() or moved?(probed_rows || []), do: read_moves(user, vault)
  end

  @doc """
  `listing_moves/3` for a listing that read the location columns itself,
  in its own one statement (`rows`: maps with `id`, `vault_id`,
  `deleted_at`, `fields/0`, `path_ciphertext`, `dek_version` and
  `moved__`, `moved_column/1`): only the chain read is added, and none
  when no row is derivable. Call it inside the tenant transaction that
  read `rows`. `/sync/manifest` (release N): M read the vault's location
  columns in a second statement.
  """
  @spec listing_from([map()]) :: {[map()], [map()]} | nil
  # Keyless rows need `moved__`, not `folders_moved__`: names off, it alone derives them.
  def listing_from(rows), do: if(on?() or moved?(rows), do: {rows, chains(rows) || []})

  @doc """
  `vault_moves/2` with names on (`on?/0`), for a listing that already read
  `folder_rows`, every live folder row of the vault: the chains are picked
  out of them (`Rows.on_chains/2`), with no recursive read.
  """
  @spec listing_moves_from(map(), map(), [map()]) :: {[map()], [map()]}
  def listing_moves_from(user, vault, folder_rows) do
    rows = move_rows(user, vault)
    ids = for row <- rows, derivable?(row), uniq: true, do: row.folder_ref_id
    {rows, Rows.on_chains(folder_rows, ids)}
  end

  @doc "`listing_moves/3` for a listing that read no rows with `moved_column/1`."
  @spec vault_moves(map(), map()) :: {[map()], [map()]} | nil
  def vault_moves(user, vault) do
    # Keyless rows need `named?/2` (moved OR keyless), not `folders_moved?/2`.
    if on?() or named?(user.id, vault.id), do: read_moves(user, vault)
  end

  defp read_moves(user, vault) do
    rows = move_rows(user, vault)
    {rows, chains(rows) || []}
  end

  defp move_rows(user, vault) do
    Repo.all(
      from(n in Engram.Notes.Note,
        where:
          n.user_id == ^user.id and n.vault_id == ^vault.id and is_nil(n.deleted_at) and
            n.kind == "note",
        select: map(n, ^[:id, :vault_id, :deleted_at | fields()])
      )
    )
  end

  @doc """
  `%{id => path}` for the notes of `listing_moves/3`'s answer that `shown/3`
  derives: a listing serves those at that path and every other note at its
  stored path. One name decrypt and one HMAC per derivable note.

  A listing passes the DEK it holds. Given the user, a key that does not load
  derives nothing: for a path that is only a hint.
  """
  @spec listing_paths(map() | <<_::256>>, {[map()], [map()]} | nil) ::
          %{Ecto.UUID.t() => String.t()}
  def listing_paths(_user_or_dek, nil), do: %{}

  def listing_paths(dek, {rows, chains}) when is_binary(dek), do: shown(dek, rows, chains)

  def listing_paths(user, {rows, chains}) do
    case Crypto.get_dek(user) do
      {:ok, dek} -> shown(dek, rows, chains)
      _ -> %{}
    end
  end

  @doc """
  `%{id => seq}` for the notes of `listing_moves/3`'s answer shown under a
  folder moved without a cascade: the highest such folder's seq on the
  note's chain. A listing serves a note's seq as the later of its own and
  this one, so a client comparing the manifest against its seq cursor (the
  plugin's manifest validator) sees a moved note as changed when the move
  was, not at its older own seq. CPU only, over the chains already read.
  """
  @spec listing_seqs({[map()], [map()] | nil} | nil) :: %{Ecto.UUID.t() => integer()}
  def listing_seqs({rows, [_ | _] = chains}) do
    named = Enum.filter(rows, &derivable?/1)
    by_folder = Rows.moved_seqs(chains, named |> Enum.map(& &1.folder_ref_id) |> Enum.uniq())

    for r <- named, seq = by_folder[r.folder_ref_id], seq != nil, into: %{}, do: {r.id, seq}
  end

  def listing_seqs(_moves), do: %{}

  @doc """
  The listing's additive folder fields (O(1) folder rename plan, Engram#2523),
  from the vault's live folder rows (`Rows.live_rows/2`, read in the
  listing's transaction): each of `notes` (maps with the `path` they are
  served at) gains `folder_id` (nil at the root or for a folder with no row)
  and `name` (its last segment), and `folders` is `[%{id, parent_id, name}]`,
  parents first. A note's folder is found by its served path in the
  decrypted tree, so `folder_id` always agrees with `path`. Cost: one batch
  decrypt of O(folders) names; nothing per note but a map lookup.
  """
  @spec place([map()], [map()], <<_::256>>) :: {[map()], [map()]}
  def place(notes, folder_rows, dek) do
    tree = Rows.decrypt_tree(dek, folder_rows)
    id_of = Map.new(tree, &{&1.path, &1.id})

    notes =
      Enum.map(notes, fn n ->
        Map.merge(n, %{folder_id: id_of[Rows.parent_path(n.path)], name: Name.of_path(n.path)})
      end)

    {notes, Enum.map(tree, &Map.take(&1, [:id, :parent_id, :name]))}
  end

  @doc """
  `note`, found by `at_any/7` at `path`, shown at that path: the folder chain
  and the name it matched ARE its location, whatever its stored path still
  says. (Found by its path key, the two are the same path.)
  """
  @spec found_at(struct(), String.t()) :: struct()
  def found_at(%{path: path} = note, path), do: note
  def found_at(note, path), do: %{note | path: path, folder: Helpers.extract_folder(path)}

  @doc """
  The feed's additive fields for a live note while `on?/0`: its `folder_id`
  (nil at the root, its row's or none, `Rows.public_ref/2`, or when unresolved) and its `name` (the last segment of
  the path it is served at). Off, or a tombstone: none.
  """
  @spec wire_fields(struct(), boolean()) :: map()
  def wire_fields(%{deleted_at: nil, path: path} = note, true) when is_binary(path),
    do: %{folder_id: Rows.public_ref(note.folder_ref_id, note.vault_id), name: Name.of_path(path)}

  def wire_fields(_note, _on?), do: %{}

  @doc "Whether `row`'s location comes from its folder row and name (see the moduledoc)."
  @spec derivable?(map()) :: boolean()
  def derivable?(row) do
    is_nil(row.deleted_at) and is_binary(row.folder_ref_id) and is_binary(row.name_ciphertext) and
      NameKeys.current?(row.name_stamp, row.path_nonce, row.name_nonce)
  end

  # Release M's one output rule: `%{id => derived path}` for the `rows` (of
  # one user) shown at their folder row's path plus their name; every other
  # row falls back to its stored path (the caller's `stored/2`). A
  # `derivable?/1` row whose chain resolves (`chains`, `Rows.chain_info/3`)
  # is shown at its derived path when its own chain moved without a cascade
  # (S5), when it has no stored path (release N's write shape), or, while
  # `on?/0`, when the derived path IS its stored path (the decrypted `:path`
  # it carries, else its `path_hmac`). A row whose derived path disagrees
  # (drift) keeps its stored path, as release L shows it, so M and L never
  # disagree on a row L can read. Counted per call
  # (`[:engram, :location, :read]`; a log line when anything fell back), so
  # staging reads the fallback rate. CPU: one batch name decrypt, one HMAC
  # per derived row that carries only a stored key.
  defp shown(dek, rows, chains) do
    {named, unnamed} = Enum.split_with(rows, &derivable?/1)

    info =
      Rows.chain_info(dek, chains || [], named |> Enum.map(& &1.folder_ref_id) |> Enum.uniq())

    derived =
      derive(dek, named, fn _ids -> Map.new(info, fn {id, {path, _}} -> {id, path} end) end)

    # One filter key per call, only when a row is checked by its HMAC.
    fk = if Enum.any?(named, &hmac_only?/1), do: Crypto.dek_filter_key_from_bytes(dek)
    on? = on?()
    # Drift is retired only where names are the only address (release O).
    mode = if on? and PathWrites.name_guard_valid?(), do: :names_only, else: on?

    {kept, tally} =
      Enum.reduce(named, {%{}, %{drift: 0, names_off: 0}}, fn row, {kept, tally} = acc ->
        case Map.fetch(derived, row.id) do
          {:ok, path} ->
            {_, moved?} = info[row.folder_ref_id]

            case if(moved?, do: :yes, else: agrees?(row, path, dek, mode, fk)) do
              :yes -> {Map.put(kept, row.id, path), tally}
              :no -> {kept, Map.update!(tally, :drift, &(&1 + 1))}
              :off -> {kept, Map.update!(tally, :names_off, &(&1 + 1))}
            end

          :error ->
            acc
        end
      end)

    # Names off (release L) reads a keyed row's chain only under a moved
    # folder, so a keyed row with no derived path is `names_off`, not broken.
    {broken, off} =
      named
      |> Enum.reject(&is_map_key(derived, &1.id))
      |> Enum.split_with(&(on? or stored_key(&1) == :none))

    :ok = log_keyless_unanchored(unnamed)

    count(
      Map.merge(tally, %{
        derived: map_size(kept),
        not_derivable: length(unnamed),
        reasons: Enum.frequencies_by(unnamed, &not_derivable_reason/1),
        chain_broken: length(broken),
        names_off: tally.names_off + length(off)
      })
    )

    # A note with no stored path whose chain does not resolve has no path
    # at all: every listing of its vault fails until it is fixed. Named at
    # error, so the failure has a cause an alert can key on.
    case for(r <- named, not is_map_key(derived, r.id), stored_key(r) == :none, do: r.id) do
      [] -> :ok
      ids -> log_keyless_broken(ids)
    end

    kept
  end

  # Why a row is not `derivable?/1`, for the `location fallback` line.
  defp not_derivable_reason(row) do
    cond do
      not is_nil(row.deleted_at) -> :tombstone
      not is_binary(row.folder_ref_id) -> :no_folder_ref
      not is_binary(row.name_ciphertext) -> :no_name
      true -> :stale_stamp
    end
  end

  # A live note with no stored path whose name stamp is not current has no
  # path at all (no derived one, no stored one): every listing of its vault
  # fails. Release N writes the stamp in the statement that strips the path
  # (`Engram.Notes.PathWrites`), so this is a writer bug or a rollback
  # writer: named at error and counted
  # (`[:engram, :location, :keyless_unanchored]`) so an alert can key on it.
  defp log_keyless_unanchored(unnamed) do
    case for(r <- unnamed, is_nil(r.deleted_at), stored_key(r) == :none, do: r.id) do
      [] ->
        :ok

      ids ->
        :telemetry.execute([:engram, :location, :keyless_unanchored], %{count: length(ids)}, %{})

        Logger.error(
          "location keyless stamp not anchored",
          Metadata.with_category(:error, :sync, note_ids: ids, not_derivable: length(ids))
        )
    end
  end

  defp log_keyless_broken(ids) do
    Logger.error(
      "location keyless chain broken",
      Metadata.with_category(:error, :sync, note_ids: ids, chain_broken: length(ids))
    )
  end

  @doc """
  Where a tombstone records a note with no stored path and no shown path
  (its chain does not resolve): its name, with its id, under the root,
  `<stem> (<id>)<ext>`. A tombstone is outside the live unique index, so
  this collides with nothing; it keeps the note removable (review of
  eeecf151e). The id makes it a path no device holds a file at: the
  plugin applies a catch-up delete by PATH, so the bare name would trash
  an unrelated root note of that name (review of dce319e34). Logged at
  error. Raises when the name itself does not decrypt (a DEK rotation in
  flight): the delete is retried.
  """
  @spec tombstone_path(map(), map()) :: String.t()
  def tombstone_path(user, row) do
    with {:ok, dek} <- Crypto.get_dek(user),
         {:ok, name} <- Name.decrypt(:notes, dek, row.id, row.name_ciphertext, row.name_nonce) do
      log_keyless_broken([row.id])
      "#{Path.rootname(name)} (#{row.id})#{Path.extname(name)}"
    else
      _ -> raise "note #{row.id} has no shown path and its name does not decrypt"
    end
  end

  defp hmac_only?(row), do: is_nil(Map.get(row, :path)) and is_binary(Map.get(row, :path_hmac))

  defp stored_key(row) do
    # `path_nonce` too: a keyed row read without its stored path columns
    # (the manifest) still carries it, a keyless one never does.
    case {Map.get(row, :path), Map.get(row, :path_hmac), Map.get(row, :path_ciphertext),
          Map.get(row, :path_nonce)} do
      {nil, nil, nil, nil} -> :none
      _ -> :some
    end
  end

  # Whether a derived path may be shown for a row that carries a stored
  # path: `:yes` when it IS the stored path (the decrypted `:path` the row
  # carries, else its `path_hmac`, else its `path_ciphertext` decrypted on a
  # narrow select), `:no` when it disagrees (drift), `:off` while names are
  # off (`on?/0`). A row with no stored path at all (release N's) is `:yes`.
  defp agrees?(row, path, dek, on?, fk) do
    cond do
      stored_key(row) == :none -> :yes
      # Release O: names are the only address, so the derived path IS the
      # path (no second note can derive it); drift is retired.
      on? == :names_only -> :yes
      not on? -> :off
      true -> if(stored_is?(row, path, dek, fk), do: :yes, else: :no)
    end
  end

  defp stored_is?(row, path, dek, fk) do
    case {Map.get(row, :path), Map.get(row, :path_hmac)} do
      {stored, _} when is_binary(stored) -> stored == path
      {_, hmac} when is_binary(hmac) -> is_binary(fk) and Crypto.hmac_field(fk, path) == hmac
      _ -> anchored_on_path?(row) or stored(row, dek) == path
    end
  end

  # A row read with no stored path at hand (the manifest's index-only read
  # of `notes_manifest_name`, release N) whose name stamp is anchored on its
  # path nonce: its name was derived from that very stored path, and every
  # path writer puts the folder reference in the same statement, so the
  # derived path is the stored one. Prod 2026-11-29: no `location fallback`
  # line in 24 h, so no drift row.
  defp anchored_on_path?(row) do
    is_nil(Map.get(row, :path_ciphertext)) and is_binary(row.path_nonce) and
      row.name_stamp == NameKeys.stamp(row.path_nonce)
  end

  # `names_off` (the kill switch, L's output) rides the telemetry only: it
  # is no fallback, so the log line's fallback rate stays honest.
  # `reason`: the not-derivable rows by cause (`not_derivable_reason/1`),
  # plus `broken_chain` for `chain_broken`, as `cause:count,...`, so a
  # prod count can be proven to be tombstones.
  defp count(counts) do
    {reasons, counts} = Map.pop(counts, :reasons, %{})
    :telemetry.execute([:engram, :location, :read], counts, %{})
    %{derived: d, not_derivable: n, chain_broken: c, drift: x} = counts

    if n + c + x > 0,
      do:
        Logger.info(
          "location fallback",
          Metadata.with_category(:info, :sync,
            derived: d,
            not_derivable: n,
            chain_broken: c,
            drift: x,
            reason: reason_line(reasons, c)
          )
        )

    :ok
  end

  defp reason_line(reasons, chain_broken) do
    reasons
    |> Map.put(:broken_chain, chain_broken)
    |> Enum.filter(fn {_, n} -> n > 0 end)
    |> Enum.sort()
    |> Enum.map_join(",", fn {cause, n} -> "#{cause}:#{n}" end)
  end

  # `rows`' folder paths (`folder_paths`, given their folder ids) joined
  # with their decrypted names; a row whose folder has no path there is left
  # out (it keeps its stored path), and its name is never decrypted: only
  # the rows a path is derived for pay a name decrypt.
  defp derive(dek, rows, folder_paths), do: derive(:notes, dek, rows, folder_paths)

  @doc """
  `%{id => folder path <> "/" <> name}` for the `table` rows (`:notes` or
  `:attachments`, S6 step 6) whose folder `folder_paths` (given their folder
  ids) places; any other row is left out and keeps its stored path. One
  batch name decrypt, for the placed rows only.
  """
  @spec derive(:notes | :attachments, binary(), [map()], ([Ecto.UUID.t()] -> map())) ::
          %{Ecto.UUID.t() => String.t()}
  def derive(_table, _dek, [], _folder_paths), do: %{}

  def derive(table, dek, rows, folder_paths) do
    folders = folder_paths.(rows |> Enum.map(& &1.folder_ref_id) |> Enum.uniq())

    case Enum.filter(rows, &Map.has_key?(folders, &1.folder_ref_id)) do
      [] ->
        %{}

      rows ->
        for {row, {:ok, name}} <- Enum.zip(rows, decrypt_names(table, dek, rows)),
            into: %{},
            do: {row.id, join(folders[row.folder_ref_id], name)}
    end
  end

  # The root row's chain path is "" (`Rows.root_id/1`): a root note is its name.
  defp join("", name), do: name
  defp join(folder, name), do: folder <> "/" <> name

  # One native call for the batch (`Envelope.decrypt_many/3`); it is
  # all-or-nothing, so a row that will not open sends the batch through the
  # per-row decrypt, which fails just that row (it falls back to its path).
  defp decrypt_names(table, dek, rows) do
    fields =
      Enum.map(rows, &{Ecto.UUID.dump!(&1.id), true, &1.name_ciphertext, &1.name_nonce})

    case Envelope.decrypt_many(dek, Crypto.aad_prefix(table, :name), fields) do
      {:ok, names} ->
        Enum.map(names, &{:ok, &1})

      :error ->
        Enum.map(rows, &Name.decrypt(table, dek, &1.id, &1.name_ciphertext, &1.name_nonce))
    end
  end

  defp stored(%{path: path}, _dek) when is_binary(path), do: path
  defp stored(%{path_ciphertext: nil}, _dek), do: nil
  defp stored(_row, nil), do: nil

  defp stored(row, dek) do
    case Envelope.decrypt(
           row.path_ciphertext,
           row.path_nonce,
           dek,
           PathCrypto.aad(:notes, row.id, row.dek_version)
         ) do
      {:ok, path} -> path
      :error -> nil
    end
  end
end
