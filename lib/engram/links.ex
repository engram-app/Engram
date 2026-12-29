defmodule Engram.Links do
  @moduledoc """
  Persistence + resolution for wikilink/embed edges (issue #591).

  Consumes `Engram.Links.CanvasLinks.extract/2` output and turns it into
  `note_links` rows that keep each target's NAME (encrypted text plus HMAC
  keys). Reads resolve that name against the vault's live notes and
  attachments, the way Obsidian does: case-insensitive, and path-agnostic
  when the link omits a folder.

  ## Tenant scoping

  Every public function here opens `Repo.with_tenant/2`, because `note_links`
  (and the `notes`/`attachments` tables these reads join against) carry FORCE
  ROW LEVEL SECURITY. The in-query `user_id`/`vault_id` filters below are kept
  as belt-and-braces against a wrong or stale id — they are no longer the only
  thing narrowing a query.

  This module previously documented the opposite: that every query ran with
  `skip_tenant_check: true` because "callers are trusted internal pipelines",
  and that the hand-rolled filters were "the actual invariant". That reasoning
  does not survive contact with Postgres. `skip_tenant_check: true` suppresses
  only Engram's own guard in `Repo.prepare_query/3`; it sets no tenant, so
  under any role without SUPERUSER or BYPASSRLS the writes here raise 42501
  (`insert_all`) or silently match zero rows (`update_all`/`delete_all`), and
  the reads silently return nothing. A caller being trustworthy has no bearing
  on it.

  Nothing had ever failed because dev, CI and staging all connect as a
  superuser, which bypasses RLS even when FORCED — an accident of deployment,
  not a property of this code. The silent-read case was the more damaging half:
  `links_for_note/2` and `backlinks_for_note/2` would render a note with no
  edges at all, and `live_basename_count/3` returning 0 feeds rename-collision
  decisions.

  `with_tenant/2` is re-entrant for the same tenant, so the private helpers
  (`resolve_edges/4`, the candidate fetches) need no
  wrapping of their own, and a caller that already holds the tenant — e.g.
  `RewriteNoteLinks` — pays nothing.
  """

  import Ecto.Query

  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Location, as: AttLocation
  alias Engram.Batch
  alias Engram.Casefold
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Folders.WalkSql
  alias Engram.Links.CanvasLinks
  alias Engram.Links.LinkAge
  alias Engram.Links.NoteLink
  alias Engram.Links.PropertyLinks
  alias Engram.Logger.DecryptFailure
  alias Engram.Notes.Location
  alias Engram.Notes.Note
  alias Engram.Repo

  require WalkSql

  # The columns `note_paths/3` reads: the path envelope and the location
  # columns `Location.paths_with/4` derives a keyless note's path from.
  @path_fields Location.select_fields()

  @typedoc "A candidate set indexed by `index_candidates/1`."
  @type candidate_index :: %{
          sorted: [{binary(), String.t()}],
          by_path: %{String.t() => {non_neg_integer(), binary()}}
        }

  @note_exts Engram.Notes.PathSanitizer.note_extensions()

  # What the read paths need of an edge; the full row (17 columns, 5 uuids)
  # cost 28 us per edge to load against 7 for the decrypt.
  @edge_read_fields [
    :id,
    :vault_id,
    :source_note_id,
    :position,
    :link_type,
    :target_basename_hmac,
    :target_text_ciphertext,
    :target_text_nonce,
    :alias_ciphertext,
    :alias_nonce,
    :anchor_ciphertext,
    :anchor_nonce,
    :dek_version
  ]
  @backlink_read_fields [:link_keys_stamp, :target_key_hmac | @edge_read_fields]
  @backlinks_limit 200

  # Text `links_for_notes/2` parses per call (about 40-60 ms of link
  # scanning at prod speed); notes past it read their stored rows.
  @read_parse_budget 512 * 1024

  # Rows per `insert_all` statement. See replace_links/4: 17 binds per row
  # against the protocol's 65535 cap leaves room for 3855, so 2000 is a
  # deliberate half-margin — a new optional column must not silently re-arm
  # the overflow.
  @insert_chunk Batch.insert_rows()

  # `path_length` counts graphemes, which OTP's `:unicode_util` segments
  # (OTP 29 joins Indic conjuncts that OTP 27 split), so keys computed under
  # another runtime are not trusted. The stamp names Elixir's Unicode
  # version, which moves with the OTP pin today; `NoteKeysTest` fails if one
  # moves without the other. (`String.downcase/1` is frozen in
  # `Engram.Casefold` and no longer depends on it.)
  @link_keys_version String.Unicode.version() |> Tuple.to_list() |> Enum.join(".")

  # The stamp test as SQL, the version inlined as a literal rather than a
  # bind: the partial `*_link_keys_stale_index`es carry this same predicate,
  # and Postgres can only prove a query uses one when the text matches. A
  # Unicode upgrade changes the literal, so those indexes stop matching (the
  # reads stay correct, they scan the basename index) until a migration
  # rebuilds them; `link_keys_index_test.exs` fails until it does.
  @link_keys_literal "'\\x" <> Base.encode16(@link_keys_version, case: :lower) <> "'::bytea"
  @keys_stale_sql "? IS DISTINCT FROM (? || " <> @link_keys_literal <> ")"
  @keys_current_sql "? IS NOT DISTINCT FROM (? || " <> @link_keys_literal <> ")"

  defmacrop keys_stale(stamp, nonce) do
    quote do: fragment(unquote(@keys_stale_sql), unquote(stamp), unquote(nonce))
  end

  defmacrop keys_current(stamp, nonce) do
    quote do: fragment(unquote(@keys_current_sql), unquote(stamp), unquote(nonce))
  end

  # The trigger's smallint reading of the stamp (`notes.link_keys_v`,
  # major * 100 + minor).
  @link_keys_code @link_keys_version
                  |> String.split(".")
                  |> then(fn [major, minor | _] ->
                    String.to_integer(major) * 100 + String.to_integer(minor)
                  end)

  @doc false
  # The Unicode version code `notes.link_keys_v` holds for current keys.
  def link_keys_code, do: @link_keys_code

  @doc """
  The link resolution keys an attachment row stores for `path` (a note's
  are `note_keys/0` since release O):
  `path_ci_hmac` (lowercased path, the folder-qualified lookup),
  `path_length` (graphemes, the first tiebreak), and `link_keys_stamp`.

  The stamp is the `path_nonce` the path was just encrypted under plus the
  Unicode version. Readers trust the keys only while the stamp equals the
  row's current nonce and version, so any writer that re-encrypts the path
  without recomputing them (a previous release mid-deploy or after a
  rollback, AAD rebind) invalidates them, and the row is decrypted instead.
  """
  @spec path_keys(binary(), String.t(), binary()) :: keyword()
  def path_keys(filter_key, path, path_nonce) do
    [
      path_ci_hmac: ci_hmac(filter_key, path),
      path_length: String.length(path),
      link_keys_stamp: path_nonce <> @link_keys_version
    ]
  end

  @doc """
  What a note row stores for link resolution since release O: no key, and a
  NULL `link_keys_stamp`. Release O resolves notes by basename alone
  (`target_candidates/4`) and release P drops the note's `path_ci_hmac` and
  `path_length`. The stamp is NULL, never current, so a release that still
  reads the keys (N, after a rollback) counts the row stale and decrypts it
  instead of trusting keys O never wrote.
  """
  @spec note_keys() :: keyword()
  def note_keys, do: [link_keys_stamp: nil]

  @doc "`path_keys/3` for a link edge: its `target_key_hmac` and stamp."
  @spec target_keys(binary(), String.t(), binary()) :: keyword()
  def target_keys(filter_key, target, target_nonce),
    do: [
      target_key_hmac: target_key_hmac(filter_key, target),
      link_keys_stamp: target_nonce <> @link_keys_version
    ]

  @doc "The version suffix of every `link_keys_stamp`."
  @spec link_keys_version() :: String.t()
  def link_keys_version, do: @link_keys_version

  @doc """
  The `target_key_hmac` a link edge stores for its raw `target`: the same
  lowercased key `path_keys/3` writes for a path, so an edge naming a path
  and the row at that path share it.
  """
  @spec target_key_hmac(binary(), String.t()) :: binary()
  def target_key_hmac(filter_key, target), do: ci_hmac(filter_key, target)

  @doc """
  The hashes, as a rename's `old_path_hmac`, of the paths the links in `parsed`
  name: each folder-qualified target as written, and with each note extension.
  """
  @spec named_path_hmacs(map(), [map()]) :: [binary()]
  def named_path_hmacs(user, parsed) do
    case for(%{target: t} <- parsed, qualified?(t), uniq: true, do: t) do
      [] ->
        []

      targets ->
        {:ok, filter_key} = Crypto.dek_filter_key(user)
        for t <- targets, ext <- ["" | @note_exts], do: Crypto.hmac_field(filter_key, t <> ext)
    end
  end

  @doc """
  True when a link names its target by path (`[[Folder/Note]]`, `[[../Note]]`,
  `[x](Folder/Note.md)`) rather than by name alone (`[[Note]]`). `target` is
  the parser's DECODED target (`Engram.Links.Parser`), so alias, heading and
  percent-encoding never count. The path half of the rename rewrite's form
  rule (`Engram.Links.Rewriter`); `qualified_links_query/4` is the same rule
  read from stored rows.

  NOT a rewrite gate on its own: the rewriter also rewrites a BARE link when
  the moved note's basename collides with another live row (`collision?`),
  because shortest-path resolution could hand it to the sibling after the
  move. So S5's folder-rename gate is, per moved basename, "a link
  `qualified_links_query/4` returns OR the basename has more than one live
  row" (O(1) folder rename plan S5, Engram#2523).
  """
  @spec qualified?(String.t()) :: boolean()
  def qualified?(target), do: String.contains?(target, "/")

  @doc """
  The `target_key_hmac`s of the bare spellings of basename `key` (a
  `basename_key/1` result): `key`, `key.md` and `key.canvas`. A link's
  target is bare (`qualified?/1` false) exactly when its key is one of these:
  a bare target lowercases to its basename, and `basename_key/1` strips only
  a note extension; any `/` makes the key differ.
  """
  @spec bare_target_keys(binary(), String.t()) :: [binary()]
  def bare_target_keys(filter_key, key),
    do: Enum.map(bare_spellings(key), &target_key_hmac(filter_key, &1))

  defp bare_spellings(key), do: [key | Enum.map(@note_exts, &(key <> &1))]

  @doc """
  The `note_links` rows in `vault_id` to basename `basename_hmac` that are,
  or may be, path-qualified: S5's folder-rename gate arm 1 (Engram#2523).
  `bare_hmacs` is `bare_target_keys/2` of the basename.

  Derived from the stored keys, not a stored flag: a row is bare only when
  its key is current AND one of `bare_hmacs`. A NULL key (not computed) or a
  stale stamp (the `LinkResolutionKeys` ledger reopened, a Unicode bump) is
  not trusted, so the row counts as qualified and S5 queues its rewrite
  rather than skip it. One descent of `note_links_basename_source_idx`, the rest
  row filters on that basename's links (`QualifiedLinksPlanTest`).

  A query for the caller to select, page or wrap in EXISTS, inside its own
  `Repo.with_tenant/2` (`note_links` carries FORCE RLS).
  """
  @spec qualified_links_query(Ecto.UUID.t(), Ecto.UUID.t(), binary(), [binary()]) ::
          Ecto.Query.t()
  def qualified_links_query(user_id, vault_id, basename_hmac, bare_hmacs) do
    from(l in NoteLink,
      where:
        l.user_id == ^user_id and l.vault_id == ^vault_id and
          l.target_basename_hmac == ^basename_hmac and
          (fragment(
             "(? = ANY(?)) IS NOT TRUE",
             l.target_key_hmac,
             type(^bare_hmacs, {:array, :binary})
           ) or keys_stale(l.link_keys_stamp, l.target_text_nonce))
    )
  end

  defp keys_current?(stamp, nonce),
    do: is_binary(stamp) and is_binary(nonce) and stamp == nonce <> @link_keys_version

  # Own domain, so a lowercase path's key never equals its `path_hmac`.
  defp ci_hmac(filter_key, text),
    do: Crypto.hmac_field(filter_key, "ci\0" <> Casefold.downcase(text))

  @doc """
  Lowercased basename with `.md`/`.canvas` stripped (other extensions kept).
  Obsidian link resolution is case-insensitive and matches on basename
  alone unless the link includes a folder path.
  """
  @spec basename_key(String.t()) :: String.t()
  def basename_key(path_or_target) do
    base = path_or_target |> String.split("/") |> List.last() |> Casefold.downcase()
    ext = Path.extname(base)
    if ext in @note_exts, do: String.replace_suffix(base, ext, ""), else: base
  end

  @doc """
  Deletes all outgoing edges for `source_note_id` and inserts fresh ones
  from `parsed` (as produced by `Engram.Links.CanvasLinks.extract/2`).
  Idempotent — safe to call on every note write.
  """
  @spec replace_links(map(), map(), binary(), [map()], keyword()) :: :ok
  def replace_links(user, vault, source_note_id, parsed, opts \\ []) do
    {_changed?, _basenames} = sync_links(user, vault, source_note_id, parsed, opts)
    :ok
  end

  @doc """
  `replace_links/4`, returning the distinct `target_basename_hmac` of the
  written edges.

  When the new edges equal the stored ones (the common case: an edit that
  touched no link), the rows are left as they are instead of being deleted
  and re-inserted.
  """
  @spec replace_links_basenames(map(), map(), binary(), [map()], keyword()) :: [binary()]
  def replace_links_basenames(user, vault, source_note_id, parsed, opts \\ []) do
    {_changed?, basenames} = sync_links(user, vault, source_note_id, parsed, opts)
    basenames
  end

  # The most rows the "was the name taken and freed" read looks at. Above it the
  # answer is `:unknown` and the caller treats every name as taken.
  @deleted_names_limit 1_000

  @doc """
  `{basename_hmac, id}` of the `kind` rows of this vault deleted after the
  rename with change `seq`, or `:unknown` when more than
  `:link_deleted_names_limit` (1,000) rows changed since (or the job carries no
  `seq`). The caller then treats every name as taken.

  Reads the vault's rows with a higher `seq` on `(vault_id, seq, id)`: at most
  the limit plus one, whatever the vault or the other accounts hold. Sorts are
  off (`Repo.index_order_only/2`), or the planner, which takes the user and
  vault filters for independent and so expects few rows, may read the whole
  vault and sort it. A rename's own rows are at or below its `seq`. Rename tombstones of later renames are
  left out (their rename's job says who holds the name).
  """
  @spec names_deleted_since(map(), map(), :note | :attachment, integer() | nil) ::
          [{binary(), binary()}] | :unknown
  def names_deleted_since(_user, _vault, _kind, nil), do: :unknown

  def names_deleted_since(user, vault, kind, seq) do
    limit = deleted_names_limit()

    rows =
      Repo.with_tenant!(user.id, fn ->
        Repo.index_order_only(fn -> changed_since(user, vault, kind, seq, limit + 1) end)
      end)

    if length(rows) > limit,
      do: :unknown,
      else:
        for({hmac, id, %{} = _deleted_at, mark} <- rows, mark not in ["", nil], do: {hmac, id})
  end

  # `mark` is what only a user's delete keeps: a rename's tombstone has an empty
  # content hash (note) or no blob (attachment). No `kind` filter on notes: it
  # would let the read pass the limit, and a folder marker can only make a name
  # count as taken.
  defp changed_since(user, vault, :note, seq, limit) do
    changed(Note, user, vault, seq, limit)
    |> select([r], {r.basename_hmac, r.id, r.deleted_at, r.content_hash})
    |> Repo.all(prepare: :unnamed)
  end

  defp changed_since(user, vault, :attachment, seq, limit) do
    changed(Attachment, user, vault, seq, limit)
    |> select([r], {r.basename_hmac, r.id, r.deleted_at, r.storage_key})
    |> Repo.all(prepare: :unnamed)
  end

  defp changed(schema, user, vault, seq, limit) do
    from(r in schema,
      where: r.user_id == ^user.id and r.vault_id == ^vault.id and r.seq > ^seq,
      order_by: [desc: r.seq, desc: r.id],
      limit: ^limit
    )
  end

  defp deleted_names_limit,
    do: Application.get_env(:engram, :link_deleted_names_limit, @deleted_names_limit)

  @doc """
  `replace_links_basenames/4`, also saying whether the stored edges changed
  (false: they already matched `parsed` and nothing was written).

  `respelled: [{property?, old_target, new_target, name_left_at}]`: links a
  rename rewrite changed, which keep their age, or take `name_left_at` if that
  is newer (`Engram.Links.LinkAge`). `written_at: fun`
  gives the note's last write when the caller's own read already holds it.
  """
  @spec sync_links(map(), map(), binary(), [map()], keyword()) :: {boolean(), [binary()]}
  def sync_links(user, vault, source_note_id, parsed, opts \\ []) do
    {:ok, dek} = Crypto.get_dek(user)
    {:ok, filter_key} = Crypto.dek_filter_key(user)

    with_hmacs = Enum.map(parsed, &{&1, Crypto.hmac_field(filter_key, basename_key(&1.target))})

    # `with_tenant` rather than a bare transaction: `note_links` carries FORCE
    # ROW LEVEL SECURITY, and the `skip_tenant_check: true` below silences only
    # Engram's own `prepare_query/3` guard — it sets nothing in Postgres.
    # Unscoped, the `insert_all` raises 42501 and the `delete_all` silently
    # matches zero rows, which is the worse half: a stale edge set survives a
    # rewrite with no error anywhere.
    #
    # Scoped HERE and not at the callers, deliberately. Callers such as
    # `ExtractNoteLinks` and `Rewriter.finish/4` reach this with no tenant in
    # force, or after their own tenant block has committed (a real top-level
    # transaction whose SET LOCAL is discarded at commit). Relying on a
    # caller's tenant only appears to work under the test sandbox, where
    # everything shares one outer transaction and the setting leaks forward.
    #
    # Re-entrant for the same tenant, so `RewriteNoteLinks` (which already
    # holds `with_tenant(user_id, ...)`) pays nothing.
    Repo.with_tenant!(user.id, fn ->
      # Serialize concurrent extraction for one source note. Two writers
      # (overlapping ExtractNoteLinks runs, a Rewriter repair, or duplicate
      # bulk jobs) interleaving this delete+insert under READ
      # COMMITTED can violate unique_index([:source_note_id, :position]):
      # B's DELETE cannot see A's uncommitted inserts. Both runs write a
      # freshly-parsed row set, so strict last-writer-wins under this lock
      # converges. Single lock per txn, taken first — no deadlock ordering.
      lock_source_note!(source_note_id)

      edges =
        Enum.map(with_hmacs, fn {p, hmac} ->
          {p.position, p.link_type, hmac, target_key_hmac(filter_key, p.target), p.target,
           p.alias, p.anchor, Crypto.row_version_aad_bound()}
        end)

      links_query =
        from(l in NoteLink,
          where:
            l.source_note_id == ^source_note_id and l.user_id == ^user.id and
              l.vault_id == ^vault.id
        )

      stored = stored_edges(links_query, dek)
      changed? = stored |> Enum.map(&elem(&1, 0)) |> Enum.sort() != Enum.sort(edges)

      if changed? do
        Repo.delete_all(links_query, skip_tenant_check: true)

        # Chunked, not one statement: the wire protocol caps a query at 65535
        # bind parameters, and a NoteLink row binds up to 17 of them (13 base +
        # the optional alias/anchor envelopes). One MOC-style note with a few
        # thousand wikilinks therefore overflows the limit, and Postgrex
        # answers that by KILLING the connection ("can not handle N
        # parameters"), not by returning a query error — so a single oversized
        # note costs a pooled connection and takes the whole extraction down
        # with it. Observed on a real vault at 145792 params (8576 links).
        # @insert_chunk keeps the worst case at 34k.
        written_at =
          opts[:written_at] || fn -> last_write_at(user, vault, source_note_id) end

        times = link_times(edges, stored, filter_key, opts, written_at)

        edges
        |> Enum.zip(times)
        |> Enum.map(fn {edge, at} -> link_row(edge, user, vault, source_note_id, dek, at) end)
        |> Enum.chunk_every(@insert_chunk)
        |> Enum.each(&Repo.insert_all(NoteLink, &1, skip_tenant_check: true))
      end

      {changed?, for({_pos, _type, hmac, _key, _t, _a, _n, _v} <- edges, uniq: true, do: hmac)}
    end)
  end

  @doc """
  The `target_basename_hmac`s among `hmacs` that some link in `parsed`
  names without resolving: the danglers a recent rename may explain. A canvas
  file card (`form: :file`) is its exact path, letter case included, so it
  dangles when no file is there, even if its name finds one elsewhere.
  """
  @spec dangling_basenames(map(), map(), [map()], [binary()]) :: [binary()]
  def dangling_basenames(_user, _vault, _parsed, []), do: []

  def dangling_basenames(user, vault, parsed, hmacs) do
    user = reload_for_dek(user)
    {:ok, dek} = Crypto.get_dek(user)
    filter_key = Crypto.dek_filter_key_from_bytes(dek)
    wanted = MapSet.new(hmacs)

    targets =
      for p <- parsed,
          hmac = Crypto.hmac_field(filter_key, basename_key(p.target)),
          MapSet.member?(wanted, hmac),
          uniq: true,
          do: {hmac, p.target, p[:form]}

    Repo.with_tenant!(user.id, fn ->
      names = Enum.map(targets, fn {hmac, target, _form} -> {hmac, target} end)
      candidates = target_candidates(user, vault.id, names, dek)

      paths =
        for by_hmac <- [candidates.notes, candidates.attachments],
            {_id, path} <- candidate_paths(by_hmac),
            into: MapSet.new(),
            do: path

      dangling? = fn
        _hmac, path, :file -> not MapSet.member?(paths, path)
        hmac, target, _form -> resolve_prefetched(candidates, hmac, target) == :dangling
      end

      for {hmac, target, form} <- targets,
          dangling?.(hmac, target, form),
          uniq: true,
          do: hmac
    end)
  end

  # The stored edges in `replace_links_basenames/4`'s edge shape, sorted by
  # position (unique per source note). A field that fails to decrypt reads
  # :undecryptable, never nil: nil is an ABSENT alias/anchor, so a corrupt
  # envelope would compare equal to a link without one and survive every
  # re-extraction. The sentinel can only make the compare unequal.
  defp stored_edges(links_query, dek) do
    links_query
    |> Repo.all()
    |> Enum.map(fn l ->
      decrypt = fn
        nil, _nonce, _column ->
          nil

        ct, nonce, column ->
          decrypt_field(ct, nonce, dek, l.dek_version, :note_links, column, l.id) ||
            :undecryptable
      end

      # A key whose stamp no longer matches is not a key: compare unequal so
      # the next extraction rewrites the row with fresh ones.
      key =
        if keys_current?(l.link_keys_stamp, l.target_text_nonce),
          do: l.target_key_hmac,
          else: :stale

      {{
         l.position,
         l.link_type,
         l.target_basename_hmac,
         key,
         decrypt.(l.target_text_ciphertext, l.target_text_nonce, :target_text),
         decrypt.(l.alias_ciphertext, l.alias_nonce, :alias),
         decrypt.(l.anchor_ciphertext, l.anchor_nonce, :anchor),
         l.dek_version
       }, l.inserted_at}
    end)
  end

  # `inserted_at` of each new edge (`LinkAge.carry/4`). Spellings come from the
  # decrypted target, so a row with a stale or missing key still hands on.
  defp link_times(edges, stored, filter_key, opts, written_at) do
    property? = &PropertyLinks.property?(%{position: elem(&1, 0)})
    spelling = &{&1, target_key_hmac(filter_key, &2)}

    old =
      for {{_, _, _, _, target, _, _, _} = edge, at} <- stored,
          is_binary(target),
          do: {spelling.(property?.(edge), target), at}

    respelled =
      for {place, from, to, left_at} <- Keyword.get(opts, :respelled, []),
          do: {spelling.(place, from), spelling.(place, to), left_at}

    LinkAge.carry(Enum.map(edges, &{property?.(&1), elem(&1, 3)}), old, respelled, written_at)
  end

  # The note's last write: its row, or a newer CRDT update not yet checkpointed.
  # One read per note, and only when a link has no older row to take after.
  # Both sides are compared as UTC without a zone (`updated_at`'s type), so
  # the session time zone never shifts the answer.
  defp last_write_at(user, vault, note_id) do
    Repo.one(
      from(n in Note,
        where:
          n.kind == "note" and n.id == ^note_id and n.user_id == ^user.id and
            n.vault_id == ^vault.id,
        select:
          type(
            fragment(
              "GREATEST(?, (SELECT max(l.inserted_at) AT TIME ZONE 'UTC' FROM crdt_update_log l WHERE l.note_id = ? AND l.vault_id = ?))",
              n.updated_at,
              n.id,
              n.vault_id
            ),
            :utc_datetime_usec
          )
      )
    ) || DateTime.utc_now()
  end

  defp link_row(edge, user, vault, source_note_id, dek, written_at) do
    {position, link_type, hmac, key_hmac, target, alias_text, anchor_text, dek_version} = edge

    id = Engram.Notes.mint_id()

    {tct, tnonce} =
      Envelope.encrypt(target, dek, Crypto.aad_for_row(:note_links, :target_text, id))

    stamp = tnonce <> @link_keys_version

    %{
      id: id,
      user_id: user.id,
      vault_id: vault.id,
      source_note_id: source_note_id,
      target_text_ciphertext: tct,
      target_text_nonce: tnonce,
      target_basename_hmac: hmac,
      target_key_hmac: key_hmac,
      link_keys_stamp: stamp,
      link_type: link_type,
      position: position,
      dek_version: dek_version,
      inserted_at: written_at
    }
    |> put_optional_envelope(:alias, alias_text, dek, id)
    |> put_optional_envelope(:anchor, anchor_text, dek, id)
  end

  defp lock_source_note!(source_note_id), do: Repo.advisory_lock!(to_string(source_note_id))

  defp index_by_hmac(groups), do: Map.new(groups, fn {h, l} -> {h, index_candidates(l)} end)

  # Same extension-preference + cross-table-fallback rule as `resolve_target/4`,
  # reading from the prefetch instead of the DB.
  defp resolve_prefetched(candidates, hmac, target) do
    ext = target |> Path.basename() |> Path.extname() |> Casefold.downcase()

    route_resolution(
      ext,
      fn -> candidates.notes |> Map.get(hmac, []) |> resolve_from_candidates(target, :note) end,
      fn ->
        candidates.attachments
        |> Map.get(hmac, [])
        |> resolve_from_candidates(target, :attachment)
      end
    )
  end

  defp put_optional_envelope(row, field, nil, _dek, _id) do
    {ct_key, nonce_key} = envelope_keys(field)
    row |> Map.put(ct_key, nil) |> Map.put(nonce_key, nil)
  end

  defp put_optional_envelope(row, field, value, dek, id) do
    {ct_key, nonce_key} = envelope_keys(field)
    {ct, nonce} = Envelope.encrypt(value, dek, Crypto.aad_for_row(:note_links, field, id))
    row |> Map.put(ct_key, ct) |> Map.put(nonce_key, nonce)
  end

  defp envelope_keys(:alias), do: {:alias_ciphertext, :alias_nonce}
  defp envelope_keys(:anchor), do: {:anchor_ciphertext, :anchor_nonce}

  @doc """
  Resolves a raw link target to a note, an attachment, or `:dangling`.

  Extension decides which table to try FIRST: extensionless targets and
  `.md`/`.canvas` targets try notes first; any other extension tries
  attachments first — for both wikilinks and embeds (`link_type` does not
  gate this; `[[image.png]]` links to the attachment same as
  `![[image.png]]` does in Obsidian). A target can still have a real
  extension and be a note (`[[Node.js]]`, `[[Meeting 2026.08]]` — a bare
  wikilink target's "extension" is just whatever follows the last dot in
  its basename, and `Path.extname/1` doesn't know note titles from file
  extensions): when the extension-preferred table comes back dangling, the
  OTHER table is tried with the same hmac before giving up. Notes are the
  preferred table for the common case (extensionless/`.md`/`.canvas`
  targets), so this only ever falls back to attachments for those, and
  falls back to notes for everything else — it does not re-check the
  first table once it has a hit. Candidates are filtered to live rows
  (`deleted_at IS NULL`) matching the target's basename HMAC; a target
  containing `/` is further narrowed to candidates whose decrypted full
  path matches case-insensitively (trying the target as given and with
  `.md`/`.canvas` appended). Among the survivors, the shortest path wins;
  ties break lexicographically.
  """
  @spec resolve_target(map(), map(), String.t(), String.t()) ::
          {:note, binary()} | {:attachment, binary()} | :dangling
  def resolve_target(user, vault, target, link_type) do
    # Both keys derived BEFORE the tenant scope, and THREADED through every
    # helper below. `Crypto.get_dek/1` reaches the key provider on a DekCache
    # miss — under `KEY_PROVIDER=aws_kms` an HTTPS round trip to KMS, with
    # `:kms_throttled` an explicit outcome — and inside the transaction
    # `with_tenant/2` opens that would hold a pooled connection for its
    # duration. `rls-enforcement-testing-traps.md` states the rule;
    # `replace_links/4` has always followed it.
    #
    # Threaded rather than relying on the derivation warming the ETS cache.
    # Warming makes the inner calls *probable* hits, not certain ones: the
    # cache has a TTL (default 1h) and three eviction paths that can land in
    # between — `UserDekRotation`, `AadRebind`, and the cross-node
    # `{:dek_evict, user_id}` broadcast, which deletes regardless of TTL.
    # `decrypt_and_group/3` needs the raw DEK, not the filter key, so passing
    # only the latter would leave that gap open.
    #
    # `dek_filter_key_from_bytes/1` rather than `dek_filter_key/1`: same HMAC,
    # one `get_dek/1` instead of two.
    {:ok, dek} = Crypto.get_dek(user)
    filter_key = Crypto.dek_filter_key_from_bytes(dek)

    {:ok, result} =
      Repo.with_tenant(user.id, fn ->
        do_resolve_target(user, vault, target, link_type, filter_key, dek)
      end)

    result
  end

  defp do_resolve_target(user, vault, target, _link_type, filter_key, dek) do
    key = basename_key(target)
    hmac = Crypto.hmac_field(filter_key, key)
    ext = target |> Path.basename() |> Path.extname() |> Casefold.downcase()

    route_resolution(
      ext,
      fn -> resolve_note_target(user, vault, target, hmac, dek) end,
      fn -> resolve_attachment_target(user, vault, target, hmac, dek) end
    )
  end

  # Extension-preference + cross-table-fallback rule, shared by the
  # single-shot `resolve_target/4` path and the batch `resolve_prefetched/3`
  # path (#591 finding — was forked into two copies of this same if/else
  # before).
  # `note_resolver`/`attachment_resolver` are zero-arg thunks so the
  # single-shot caller keeps its lazy short-circuit (never queries the
  # second table unless the first came back dangling) while the batch
  # caller can pass thunks that just return already-fetched candidates.
  defp route_resolution(ext, note_resolver, attachment_resolver) do
    case first_table(ext) do
      :attachment ->
        with :dangling <- attachment_resolver.() do
          note_resolver.()
        end

      :note ->
        with :dangling <- note_resolver.() do
          attachment_resolver.()
        end
    end
  end

  # Which table a target's extension tries first. The one rule both
  # route_resolution/3 and exact_path_hit?/3 read.
  defp first_table(ext) when ext != "" and ext not in @note_exts, do: :attachment
  defp first_table(_ext), do: :note

  defp resolve_note_target(user, vault, target, hmac, dek) do
    fetch_decrypted_candidates(user, vault, hmac, :notes, dek)
    |> resolve_from_candidates(target, :note)
  end

  defp resolve_attachment_target(user, vault, target, hmac, dek) do
    fetch_decrypted_candidates(user, vault, hmac, :attachments, dek)
    |> resolve_from_candidates(target, :attachment)
  end

  # Query + decrypt only (no target-dependent filtering) — the part that's
  # IDENTICAL for every target sharing an hmac.
  defp fetch_decrypted_candidates(user, vault, hmac, table, dek) do
    user
    |> fetch_candidates_by_hmac(vault, [hmac], table, dek)
    |> Map.get(hmac, [])
  end

  # Batch form: `%{basename_hmac => [{id, decrypted_path}]}` for a set of
  # hmacs, one query per table. `fetch_decrypted_candidates/5` is the
  # single-hmac projection of this.
  defp fetch_candidates_by_hmac(user, vault, hmacs, :notes, dek) do
    user.id
    |> candidate_query(vault.id, hmacs)
    |> Repo.all(skip_tenant_check: true)
    |> then(&decrypt_and_group(&1, dek, :notes, shown_paths(user, &1)))
  end

  defp fetch_candidates_by_hmac(user, vault, hmacs, :attachments, dek) do
    from(a in Attachment,
      where:
        a.user_id == ^user.id and a.vault_id == ^vault.id and
          a.basename_hmac in ^hmacs and is_nil(a.deleted_at),
      select: map(a, ^[:basename_hmac | AttLocation.row_fields()])
    )
    |> Repo.all(skip_tenant_check: true)
    |> then(&decrypt_and_group(&1, dek, :attachments, AttLocation.shown_paths(user, &1)))
  end

  # The live notes of `hmacs`' basenames, on
  # `notes_user_id_vault_id_basename_hmac_index`, which release P keeps
  # (it drops `notes_basename`, the `basename_id` form's index).
  defp candidate_query(user_id, vault_id, hmacs) do
    from(n in Note,
      where:
        n.user_id == ^user_id and n.vault_id == ^vault_id and n.kind == "note" and
          is_nil(n.deleted_at) and n.basename_hmac in ^hmacs,
      select: %{
        table: fragment("?::integer", 1),
        id: n.id,
        basename_hmac: n.basename_hmac,
        path_ciphertext: n.path_ciphertext,
        path_nonce: n.path_nonce,
        path_hmac: n.path_hmac,
        dek_version: n.dek_version,
        # Where the row is (S5, `shown_paths/2`).
        vault_id: n.vault_id,
        deleted_at: n.deleted_at,
        folder_ref_id: n.folder_ref_id,
        name_ciphertext: n.name_ciphertext,
        name_nonce: n.name_nonce,
        name_stamp: n.name_stamp,
        # The attachments arm's `folder_ref_stamp` column (a UNION needs the
        # same columns); notes have none.
        folder_ref_stamp: fragment("NULL::bytea"),
        moved__: WalkSql.named_probe(type(^vault_id, Ecto.UUID))
      }
    )
  end

  # `[:engram, :links, :resolve]`: the rows one candidate batch decrypts
  # (`Engram.PromEx.Notes`), `hub: true` past 50, so prod shows a hub
  # basename's cost before the constant-time redesign.
  @hub_decrypts 50
  defp count_decrypts(n) do
    :telemetry.execute([:engram, :links, :resolve], %{decrypts: n}, %{hub: n > @hub_decrypts})
  end

  # S5: `%{id => path}` for the candidates under a folder moved without a
  # cascade, where their folder rows put them (`Location.listing_paths/2`):
  # their stored paths are the old ones. The moved-vault probe rides the
  # candidate read (`moved__`), so a vault with no such folder reads nothing
  # more; a moved one reads its chains once.
  defp shown_paths(user, rows) do
    case Location.page_chains(rows) do
      [_ | _] = chains -> Location.listing_paths(user, {rows, chains})
      _ -> %{}
    end
  end

  # Takes the DEK rather than deriving it. Every caller reaches here from
  # inside a `Repo.with_tenant/2` closure, and this used to call
  # `Crypto.get_dek/1` itself — so a DekCache miss went to the KMS provider
  # while holding the tenant transaction's connection. The public entry points
  # derive it before opening the scope and thread it down; see the note on
  # `resolve_target/4`.
  #
  # Rows that fail to decrypt are dropped, same as before. Grouping reverses
  # each bucket's query order, which `resolve_from_candidates/3` cannot
  # observe: `index_candidates/1` sorts on `{String.length(path), path}`, and live rows in one
  # vault have distinct paths, so that ordering is total and no stable-sort tie
  # survives to break.
  defp decrypt_and_group([], _dek, _table, _shown), do: %{}

  defp decrypt_and_group(rows, dek, table, shown) do
    paths = decrypt_column(rows, dek, table, :path, &{&1.path_ciphertext, &1.path_nonce})

    # A row with no stored path (release N's shape) has only its shown one.
    rows
    |> Enum.zip(paths)
    |> Enum.reduce(%{}, fn {row, stored}, acc ->
      case Map.get(shown, row.id, stored) do
        nil -> acc
        path -> Map.update(acc, row.basename_hmac, [{row.id, path}], &[{row.id, path} | &1])
      end
    end)
  end

  @doc """
  Indexes a `pre_rename_candidates/5` result for repeated
  `pre_rename_winner?/4` calls, so a walk over many occurrences pays the
  sort once instead of once per occurrence.
  """
  @spec index_candidate_sets(%{notes: list(), attachments: list()}) :: %{
          notes: candidate_index(),
          attachments: candidate_index()
        }
  def index_candidate_sets(%{notes: notes, attachments: attachments}),
    do: %{notes: index_candidates(notes), attachments: index_candidates(attachments)}

  # The tiebreak order and the case-insensitive path lookup, built ONCE per
  # candidate set. Callers that resolve many targets against one shared set
  # (`resolve_edges/4`, `replace_links/4`'s prefetch) index it once
  # and then pay O(1) per target. Re-sorting per target made a rebind over a
  # basename shared by C notes with E inbound edges O(E * C log C): 733
  # `index.md` notes x 1,787 edges pinned the prod worker (2026-10-18).
  #
  # The order is `{String.length(path), path}`: shortest path wins, ties break
  # lexicographically. Live rows in one vault have distinct paths, so it is
  # total. `by_path` keeps the best-ranked row per lowercased path, so a
  # folder target's winner is the lowest rank among its variants' hits.
  defp index_candidates(candidates) do
    sorted = Enum.sort_by(candidates, fn {_id, path} -> {String.length(path), path} end)

    by_path =
      sorted
      |> Enum.with_index()
      |> Enum.reduce(%{}, fn {{id, path}, rank}, acc ->
        Map.put_new(acc, Casefold.downcase(path), {rank, id})
      end)

    %{sorted: sorted, by_path: by_path}
  end

  # Target-dependent filter + tiebreak — the part that varies per edge even
  # when the candidate set (fetched above) is shared. A raw list is indexed
  # here, for one-shot callers; loops pass a prebuilt index.
  defp resolve_from_candidates(candidates, target, tag) when is_list(candidates),
    do: candidates |> index_candidates() |> resolve_from_candidates(target, tag)

  # A target with a folder segment narrows candidates to a full-path match
  # (case-insensitive, also trying `.md`/`.canvas` appended); a bare basename
  # target takes the best-ranked same-basename candidate.
  defp resolve_from_candidates(%{sorted: sorted, by_path: by_path}, target, tag) do
    if String.contains?(target, "/") do
      variants = Enum.map(["" | @note_exts], &Casefold.downcase(target <> &1))

      variants
      |> Enum.flat_map(fn variant ->
        case Map.fetch(by_path, variant) do
          {:ok, hit} -> [hit]
          :error -> []
        end
      end)
      |> case do
        [] -> suffix_match(sorted, variants, tag)
        hits -> {tag, hits |> Enum.min() |> elem(1)}
      end
    else
      case sorted do
        [] -> :dangling
        [{id, _path} | _] -> {tag, id}
      end
    end
  end

  # Obsidian resolves a qualified link that names no exact path to a file
  # whose path ENDS with it at a folder boundary, so `[[Folder/Note]]` finds
  # `Projects/Folder/Note.md`. `sorted` is shortest first, so the first hit
  # is the same winner the bare-name rule would pick among those paths.
  defp suffix_match(sorted, variants, tag) do
    suffixes = Enum.map(variants, &("/" <> &1))

    case Enum.find(sorted, fn {_id, path} ->
           String.ends_with?(Casefold.downcase(path), suffixes)
         end) do
      nil -> :dangling
      {id, _path} -> {tag, id}
    end
  end

  @doc """
  Live (non-deleted) notes + attachments in `vault` whose `basename_hmac`
  matches `key` (a `basename_key/1` result). Drives the rename-rewrite form
  rule: a bare `[[basename]]` may stay bare only when the new basename is
  unambiguous (count == 1, the renamed row itself).
  """
  @spec live_basename_count(map(), map(), String.t()) :: non_neg_integer()
  def live_basename_count(user, vault, key) do
    # Outside the scope: see `resolve_target/4` above.
    {:ok, filter_key} = Crypto.dek_filter_key(user)

    {:ok, result} =
      Repo.with_tenant(user.id, fn -> do_live_basename_count(user, vault, key, filter_key) end)

    result
  end

  defp do_live_basename_count(user, vault, key, filter_key) do
    hmac = Crypto.hmac_field(filter_key, key)

    # On `notes_user_id_vault_id_basename_hmac_index`: release P drops
    # `notes_basename`, the `basename_id` form's index.
    notes =
      Repo.one(
        from(n in Note,
          where:
            n.user_id == ^user.id and n.vault_id == ^vault.id and n.kind == "note" and
              is_nil(n.deleted_at) and n.basename_hmac == ^hmac,
          select: count(n.id)
        ),
        skip_tenant_check: true
      )

    attachments =
      Repo.one(
        from(a in Attachment,
          where:
            a.user_id == ^user.id and a.vault_id == ^vault.id and
              a.basename_hmac == ^hmac and is_nil(a.deleted_at),
          select: count(a.id)
        ),
        skip_tenant_check: true
      )

    notes + attachments
  end

  @doc """
  Reconstructed pre-rename candidate sets for a rename target: current live
  candidates for `old_path`'s basename hmac, minus the renamed row's
  post-rename position, plus a synthetic candidate `{renamed_id, old_path}`
  in the `kind` list. Everything here is CONSTANT across a whole rename
  walk (the hmac comes from `old_path`, not from any occurrence), so
  callers fetch ONCE per job batch — `Rewriter.build_target/5` stashes the
  result on the target map — and thread it through
  `pre_rename_winner?/4` per occurrence.

  Snapshot semantics: candidate-table changes AFTER the fetch (a concurrent
  rename/create sharing the basename) aren't seen for the rest of the
  batch. That's the walk's pre-existing eventual-consistency posture — no
  transaction spans the batch, and later rebinds/renames self-heal — just
  a wider window than the old per-occurrence refetch had.
  """
  @spec pre_rename_candidates(map(), map(), :note | :attachment, binary(), String.t()) ::
          %{notes: [{binary(), String.t()}], attachments: [{binary(), String.t()}]}
  def pre_rename_candidates(user, vault, kind, renamed_id, old_path) do
    # Outside the scope and threaded down: see `resolve_target/4` above. Both
    # keys are needed here — the filter key for the hmac, the raw DEK because
    # `fetch_decrypted_candidates/5` decrypts a path per candidate row, once
    # per table.
    {:ok, dek} = Crypto.get_dek(user)
    filter_key = Crypto.dek_filter_key_from_bytes(dek)

    {:ok, result} =
      Repo.with_tenant(user.id, fn ->
        do_pre_rename_candidates(user, vault, kind, renamed_id, old_path, filter_key, dek)
      end)

    result
  end

  defp do_pre_rename_candidates(user, vault, kind, renamed_id, old_path, filter_key, dek) do
    hmac = Crypto.hmac_field(filter_key, basename_key(old_path))

    notes =
      user
      |> fetch_decrypted_candidates(vault, hmac, :notes, dek)
      |> Enum.reject(fn {id, _path} -> id == renamed_id end)

    attachments =
      user
      |> fetch_decrypted_candidates(vault, hmac, :attachments, dek)
      |> Enum.reject(fn {id, _path} -> id == renamed_id end)

    case kind do
      :note -> %{notes: [{renamed_id, old_path} | notes], attachments: attachments}
      :attachment -> %{notes: notes, attachments: [{renamed_id, old_path} | attachments]}
    end
  end

  @doc """
  `pre_rename_candidates/5` for a whole folder move at once, keyed by OLD
  basename hmac: `%{hmac => %{live: count, candidates: index}}`. `moves` are
  `%{kind:, id:, old_path:}` of rows that are live now.

  Every moved row sits back at its old path, siblings included: before the
  move they were all there, so an occurrence resolves to the one row it named
  then. That makes the set the same for every target sharing a basename, so
  it is fetched, decrypted and indexed once per basename, in two queries for
  the whole batch (`live` is the post-move count the `collision?` rule reads).
  """
  @spec pre_move_candidate_sets(map(), map(), [map()]) :: %{
          binary() => %{live: non_neg_integer(), candidates: map()}
        }
  def pre_move_candidate_sets(_user, _vault, []), do: %{}

  def pre_move_candidate_sets(user, vault, moves) do
    # Outside the scope and threaded down: see `resolve_target/4` above.
    {:ok, dek} = Crypto.get_dek(user)
    filter_key = Crypto.dek_filter_key_from_bytes(dek)
    by_hmac = Enum.group_by(moves, &Crypto.hmac_field(filter_key, basename_key(&1.old_path)))
    hmacs = Map.keys(by_hmac)

    {:ok, {notes, attachments}} =
      Repo.with_tenant(user.id, fn ->
        {fetch_candidates_by_hmac(user, vault, hmacs, :notes, dek),
         fetch_candidates_by_hmac(user, vault, hmacs, :attachments, dek)}
      end)

    Map.new(by_hmac, fn {hmac, group} ->
      old = Map.new(group, &{&1.id, &1.old_path})
      live_notes = Map.get(notes, hmac, [])
      live_atts = Map.get(attachments, hmac, [])

      sets = %{
        notes: at_old_paths(live_notes, old, group, :note),
        attachments: at_old_paths(live_atts, old, group, :attachment)
      }

      {hmac,
       %{live: length(live_notes) + length(live_atts), candidates: index_candidate_sets(sets)}}
    end)
  end

  # Moved rows back at their old paths; a moved row this read missed is added
  # there, as `pre_rename_candidates/5` adds its one synthetic candidate. They
  # come first: when another row has since taken an old path, a link of that
  # path named the row that left it (`index_candidates/1` keeps the first).
  defp at_old_paths(live, old, group, kind) do
    seen = MapSet.new(live, &elem(&1, 0))
    missing = for %{kind: ^kind, id: id} <- group, id not in seen, do: {id, old[id]}
    {moved, others} = Enum.split_with(live, fn {id, _path} -> is_map_key(old, id) end)
    Enum.map(moved, fn {id, _path} -> {id, old[id]} end) ++ missing ++ others
  end

  @doc """
  Would `target` have resolved to the renamed row (`renamed_id`) at its OLD
  path, under `resolve_target/4`'s rules? `candidates` comes from
  `pre_rename_candidates/5` — fetched once per job batch and shared
  across every occurrence; only the per-occurrence `target` varies the
  resolution (extension routing, path filter, tiebreak), applied via the
  same `route_resolution/3` + `resolve_from_candidates/3` rules
  `resolve_target/4` uses.
  """
  @spec pre_rename_winner?(String.t(), String.t(), binary(), %{
          notes: [{binary(), String.t()}] | candidate_index(),
          attachments: [{binary(), String.t()}] | candidate_index()
        }) :: boolean()
  def pre_rename_winner?(target, old_path, renamed_id, candidates) do
    basename_key(target) == basename_key(old_path) and
      match?({_kind, ^renamed_id}, resolve_among(candidates, target))
  end

  @doc """
  The row `target` names among `candidates`, the rows sharing its basename, under
  `resolve_target/4`'s rules (extension routing, path filter, tiebreak).
  """
  @spec resolve_among(
          %{
            notes: [{binary(), String.t()}] | candidate_index(),
            attachments: [{binary(), String.t()}] | candidate_index()
          },
          String.t()
        ) :: {:note | :attachment, binary()} | :dangling
  def resolve_among(%{notes: notes, attachments: attachments}, target) do
    ext = target |> Path.basename() |> Path.extname() |> Casefold.downcase()

    route_resolution(
      ext,
      fn -> resolve_from_candidates(notes, target, :note) end,
      fn -> resolve_from_candidates(attachments, target, :attachment) end
    )
  end

  @doc """
  Convenience form of `pre_rename_winner?/4` that fetches the candidate
  sets itself (via `pre_rename_candidates/5`) and delegates. One
  fetch+decrypt pass per call — fine for a single question, wasteful in a
  loop; walk-shaped callers (`Rewriter.plan_edits/5`) use the prefetched
  form. Semantics are pinned by the unit tests against THIS arity.
  """
  @spec pre_rename_winner?(map(), map(), String.t(), :note | :attachment, binary(), String.t()) ::
          boolean()
  def pre_rename_winner?(user, vault, target, kind, renamed_id, old_path) do
    if basename_key(target) != basename_key(old_path) do
      false
    else
      pre_rename_winner?(
        target,
        old_path,
        renamed_id,
        pre_rename_candidates(user, vault, kind, renamed_id, old_path)
      )
    end
  end

  @doc """
  Computes the HMAC for a `basename_key/1` result under `user`'s filter key.
  Callers that put it in a job (`RewriteNoteLinks`) compute it from
  plaintext they already have in scope, so `oban_jobs.args` carries only the
  opaque HMAC — never the plaintext basename (T3.2/H3 invariant).
  """
  # KNOWN GAP, not fixed here. This derives the filter key itself, so it
  # reaches `Crypto.get_dek/1` and — on a DekCache miss under
  # `KEY_PROVIDER=aws_kms` — the KMS provider. Four call sites run it from
  # INSIDE an enclosing `Repo.with_tenant/2`: `Notes.genesis_relocate_live/6`
  # (notes.ex:1308, :1319) and `Notes.do_rename_note_inner/5` (notes.ex:2857,
  # :2864), both deliberately in-transaction so the rebind job commits
  # atomically with the rename. So the rename path still carries the defect the
  # nine wrapped entry points no longer do.
  #
  # Left alone because fixing it means threading a key through
  # `genesis_relocate_live/6` and `do_rename_note_inner/5` in `notes.ex`, which
  # this change-set does not otherwise touch, and re-verifying the rename
  # paths. Its own change, with its own tests — not a silent omission.
  @spec basename_hmac(Engram.Accounts.User.t(), String.t()) :: binary()
  def basename_hmac(user, key) do
    {:ok, filter_key} = Crypto.dek_filter_key(user)
    Crypto.hmac_field(filter_key, key)
  end

  @doc """
  A note was soft-deleted: drop its outgoing edges (they're meaningless
  once the source is gone). Incoming edges need nothing: targets resolve on
  read, and a deleted note is no candidate.
  """
  @spec on_note_soft_deleted(binary(), binary()) :: :ok
  def on_note_soft_deleted(user_id, note_id) do
    # A DELETE is filtered rather than rejected without a tenant (only INSERTs
    # raise), so unscoped this would return :ok having dropped nothing.
    {:ok, _} =
      Repo.with_tenant(user_id, fn ->
        Repo.delete_all(
          from(l in NoteLink, where: l.user_id == ^user_id and l.source_note_id == ^note_id),
          skip_tenant_check: true
        )
      end)

    :ok
  end

  @doc """
  Decrypted outgoing links for a note, in parser order. `note` is an id
  (stored edges) or a note carrying its current text (read-time parse); see
  `links_for_notes/2`.
  """
  @spec links_for_note(map(), binary() | map()) :: [map()]
  def links_for_note(user, note),
    do: user |> links_for_notes([note]) |> Map.fetch!(note_key(note))

  @doc """
  `links_for_note/2` for many notes in one pass: `%{note_id => links}`, every
  id present. The edges, their targets and the target paths each cost one
  query for the whole set, not one per note.

  Each entry of `notes` is either a note id or a map with `:id`, `:vault_id`
  and `:content`, the text the caller is about to return, and its `:path`,
  which tells a canvas (nil or absent reads as markdown). An id reads the
  stored `note_links` rows. A map has its links parsed from `content` with
  the parser `ExtractNoteLinks` runs and resolved by the same rules, so a
  read right after an edit sees the edit: the stored rows trail it by that
  job (seconds; longer for live CRDT edits). Parsing the returned text, not
  re-reading the note, keeps the links and the content from disagreeing.

  The parse is bounded by bytes: at most #{div(@read_parse_budget, 1024)} KB
  of text per call, taken note by note in order. A note that does not fit
  in what is left reads its stored rows instead (never an error). Properties
  that link are not parsed either when they need the slow YAML parser or are
  past 32 KB: those links alone come from the stored rows, the body's from the
  text. The link scanner is linear (75-121 ms per MB,
  docs/context/native-nifs.md), so a call spends at most a few tens of ms on
  bodies, wherever it runs (a property link costs several body links):
  callers may be inside a transaction (an MCP request, a REST read), and
  nothing here waits on a lock or a gate. A call with nothing to resolve opens
  no transaction.

  Backlinks (`backlinks_for_notes/3`) still come from stored rows only.
  """
  @spec links_for_notes(map(), [binary() | map()]) :: %{binary() => [map()]}
  def links_for_notes(user, notes) do
    # Both outside the scope: see `resolve_target/4` above. `reload_for_dek/1`
    # reads `users`, which carries no RLS policy, so it does not need the
    # tenant. This is the hottest of the nine — `note_json/2` calls it on every
    # single-note response.
    user = reload_for_dek(user)
    {:ok, dek} = Crypto.get_dek(user)
    notes = Enum.uniq_by(notes, &note_key/1)
    parsed = read_time_links(notes, dek)
    ids = Enum.map(notes, &note_key/1)

    # Every note parsed and none links anywhere: nothing to read.
    if Enum.all?(ids, &(Map.get(parsed, &1) == {:all, []})),
      do: Map.new(ids, &{&1, []}),
      else: Repo.with_tenant!(user.id, fn -> do_links_for_notes(user, ids, parsed, dek) end)
  end

  defp note_key(%{id: id}), do: id
  defp note_key(id) when is_binary(id), do: id

  # `%{note_id => {:all | :body, [link]}}` for the notes whose links come from
  # their text: in order, each while the call's byte budget still holds it.
  # `:body`: the stored rows have the property links.
  defp read_time_links(notes, dek) do
    filter_key = Crypto.dek_filter_key_from_bytes(dek)

    {parsed, _left} =
      Enum.reduce(notes, {%{}, @read_parse_budget}, fn
        %{id: id, vault_id: vault_id, content: text} = note, {acc, left}
        when is_binary(text) and byte_size(text) <= left ->
          {read, links} = CanvasLinks.extract_fast(text, Map.get(note, :path))
          links = Enum.map(links, &parsed_link(&1, id, vault_id, filter_key))

          {Map.put(acc, id, {read, links}), left - byte_size(text)}

        _id_or_over_budget, acc ->
          acc
      end)

    parsed
  end

  # A parsed link in the shape `resolve_edges/3` and `render_link/3` read:
  # the fields `sync_links/4` would store for it.
  defp parsed_link(p, note_id, vault_id, filter_key) do
    %{
      key: {note_id, p.position},
      source_note_id: note_id,
      vault_id: vault_id,
      target_basename_hmac: Crypto.hmac_field(filter_key, basename_key(p.target)),
      text: p.target,
      alias: p.alias,
      anchor: p.anchor,
      link_type: p.link_type
    }
  end

  defp do_links_for_notes(user, note_ids, parsed, dek) do
    unread = Enum.reject(note_ids, &match?({:all, _}, parsed[&1]))
    body_read = Enum.filter(unread, &is_map_key(parsed, &1))

    links =
      stored_links(user, unread, body_read, dek) ++
        Enum.flat_map(note_ids, &elem(Map.get(parsed, &1, {:all, []}), 1))

    # `resolve_edges/3` takes one vault at a time.
    {resolved, note_paths} =
      links
      |> Enum.group_by(& &1.vault_id)
      |> Enum.reduce({%{}, %{}}, fn {_vault, vault_links}, {resolved, paths} ->
        {hits, candidates} = resolve_edges(user, vault_links, dek)

        {Map.merge(resolved, Map.new(Enum.zip(Enum.map(vault_links, & &1.key), hits))),
         paths
         |> Map.merge(candidate_paths(candidates.notes))
         |> Map.merge(candidate_paths(candidates.attachments))}
      end)

    note_paths =
      for({_key, {:note, id}} <- resolved, not Map.has_key?(note_paths, id), do: id)
      |> Enum.uniq()
      |> then(&Map.merge(note_paths, note_paths_by_id(user, &1, dek)))

    by_note =
      Enum.group_by(
        links,
        & &1.source_note_id,
        &render_link(&1, Map.fetch!(resolved, &1.key), note_paths)
      )

    Map.new(note_ids, &{&1, Map.get(by_note, &1, [])})
  end

  defp stored_links(_user, [], _property_ids, _dek), do: []

  # Of the notes in `property_ids`, the property links alone.
  defp stored_links(user, note_ids, property_ids, dek) do
    edges =
      Repo.all(
        from(l in NoteLink,
          where: l.user_id == ^user.id and l.source_note_id in ^note_ids,
          where: l.position < 0 or l.source_note_id not in ^property_ids,
          order_by: [l.source_note_id, l.position],
          select: map(l, ^@edge_read_fields)
        ),
        skip_tenant_check: true
      )

    edges
    |> Enum.zip(target_texts(edges, dek))
    |> Enum.map(fn {edge, text} ->
      decrypt = fn column, ct, nonce ->
        decrypt_field(ct, nonce, dek, edge.dek_version, :note_links, column, edge.id)
      end

      %{
        key: edge.id,
        source_note_id: edge.source_note_id,
        vault_id: edge.vault_id,
        target_basename_hmac: edge.target_basename_hmac,
        text: text,
        alias: decrypt.(:alias, edge.alias_ciphertext, edge.alias_nonce),
        anchor: decrypt.(:anchor, edge.anchor_ciphertext, edge.anchor_nonce),
        link_type: edge.link_type
      }
    end)
  end

  defp render_link(link, resolution, note_paths) do
    {target_note_id, target_attachment_id} = target_ids(resolution)

    %{
      target_text: link.text,
      target_note_id: target_note_id,
      target_attachment_id: target_attachment_id,
      # `note_paths` holds attachment ids too (uuidv7, disjoint from note
      # ids). An attachment hit always comes from the candidate set, so its
      # path is there; only note hits need the by-id fallback above.
      target_path: Map.get(note_paths, target_note_id || target_attachment_id),
      alias: link.alias,
      anchor: link.anchor,
      link_type: link.link_type,
      dangling: resolution == :dangling
    }
  end

  # Link targets are resolved on read, never stored-and-maintained: an edge
  # keeps its target's NAME (`target_basename_hmac` + `target_text`), and the
  # vault's live notes and attachments decide what it points at right now.
  # Creating, renaming, deleting or restoring a note therefore rewrites no
  # other note's edges (that fan-out pinned the prod worker on 2026-10-18:
  # 733 `index.md` notes, 1,787 edges to `index`).
  #
  # Each table answers one query holding only what can decide a link: the
  # shortest same-name rows (bare links), the rows whose lowercased path a
  # folder-qualified link names, and rows written before those keys existed.
  # Those rows go through the same `resolve_prefetched/3` rules as a full
  # candidate set, so the answer is identical. Links with the same target
  # resolve once. All `links` must share one vault.
  defp resolve_edges(_user, [], _dek), do: {[], %{notes: %{}, attachments: %{}}}

  defp resolve_edges(user, [first | _] = links, dek) do
    targets = for link <- links, is_binary(link.text), do: {link.target_basename_hmac, link.text}
    candidates = target_candidates(user, first.vault_id, targets, dek)

    {resolved, _memo} =
      Enum.map_reduce(links, %{}, fn
        # A target that will not decrypt has no name to resolve.
        %{text: nil}, memo ->
          {:dangling, memo}

        link, memo ->
          key = {link.target_basename_hmac, link.text}

          case memo do
            %{^key => hit} ->
              {hit, memo}

            _ ->
              hit = resolve_prefetched(candidates, link.target_basename_hmac, link.text)
              {hit, Map.put(memo, key, hit)}
          end
      end)

    {resolved, candidates}
  end

  # Each attachment candidate part and the key list it filters on
  # (`hmac_candidate_queries/4`).
  @candidate_parts [stale: :hmacs, pathed: :path_keys, shortest: :bare_hmacs]

  # `[{basename_hmac, target_text}]` -> the indexed candidate sets
  # `resolve_prefetched/3` needs to resolve every one of them.
  defp target_candidates(_user, _vault_id, [], _dek), do: %{notes: %{}, attachments: %{}}

  defp target_candidates(user, vault_id, targets, dek) do
    filter_key = Crypto.dek_filter_key_from_bytes(dek)
    {bare, pathed} = Enum.split_with(targets, fn {_h, t} -> not String.contains?(t, "/") end)

    keys = %{
      hmacs: targets |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
      bare_hmacs: bare |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
      path_keys:
        pathed |> Enum.flat_map(fn {_h, t} -> variant_keys(filter_key, t) end) |> Enum.uniq()
    }

    # A part whose key list is empty returns no row, but Postgres still plans
    # it against every index on its table (an `= ANY('{}')` is constant-false,
    # which implies every partial index predicate), so it is not sent. `stale`
    # always has keys: `targets` is non-empty.
    #
    # The union stays UNNAMED (a custom plan per call, `Repo.prepare_query/3`)
    # like every keyed `notes` lookup: its generic plan walks the vault
    # (`notes_user_vault_live`, the key only a row filter), as the 11-02 path
    # lookup did. `NotesGenericPlanTest` pins both.
    parts = for {part, k} <- @candidate_parts, keys[k] != [], do: part

    # One statement: the notes read below and the attachment parts.
    rows =
      user.id
      |> hmac_candidate_queries(vault_id, keys, :attachments)
      |> Enum.flat_map(fn {part, query} -> if part in parts, do: [query], else: [] end)
      |> Enum.reduce(candidate_query(user.id, vault_id, keys.hmacs), fn part, acc ->
        union_all(acc, ^part)
      end)
      |> Repo.all(skip_tenant_check: true)
      |> Enum.uniq_by(&{&1.table, &1.id})

    {notes, rows} = Enum.split_with(rows, &(&1.table == 1))

    # Release O: a note's candidates are every live note of the target's
    # basename (`notes_user_id_vault_id_basename_hmac_index`), ranked here by
    # their shown paths. The keyed parts read the link-key columns release P
    # drops, and no kept index ranks a basename's notes by path length. The
    # same cost as N's for a note with no stored path (its stale part read
    # the basename's keyless rows). ponytail: a hub basename costs a fetch
    # and decrypt of all its rows per call; `[:engram, :links, :resolve]`
    # counts them until the constant-time redesign lands.
    :ok = count_decrypts(length(notes) + length(rows))

    attachments =
      decrypt_and_group(rows, dek, :attachments, AttLocation.shown_paths(user, rows))

    raw = %{
      notes: decrypt_and_group(notes, dek, :notes, shown_paths(user, notes)),
      attachments:
        with_moved_bare(user, vault_id, keys.bare_hmacs, attachments, dek, moved?(notes ++ rows))
    }

    indexed = index_groups(raw)

    # A folder-qualified link that names no exact path can still name the
    # END of one (`[[Folder/Note]]` -> `Projects/Folder/Note.md`), which the
    # keyed lookup above cannot see: a suffix has no HMAC. Only those misses
    # pay for every same-named row of their basename, once per call.
    # ponytail: a hub basename (733 `index.md`) costs one fetch + decrypt of
    # all its rows when a qualified link to it misses; a suffix key per path
    # depth would make it an index probe if that ever shows up in traces.
    # Any qualified target without an EXACT path hit, not only a dangling one:
    # a suffix match against the partial set above can pick a row that loses
    # to a shorter one the keyed lookup never fetched, and backlinks would
    # then credit one link to two notes.
    case for({h, t} <- pathed, not exact_path_hit?(indexed, h, t), uniq: true, do: h) do
      [] ->
        indexed

      missed ->
        all = fetch_candidates_by_hmac(user, %{id: vault_id}, missed, :attachments, dek)

        raw
        |> Map.update!(:attachments, fn groups ->
          Map.merge(groups, all, fn _hmac, a, b -> Enum.uniq(a ++ b) end)
        end)
        |> index_groups()
    end
  end

  # The `shortest` part ranks attachments by their STORED `path_length`,
  # stale under a folder moved without a cascade. A vault holding one reads
  # every attachment of the bare targets' basenames instead (as notes always
  # do), ranked by their shown paths. `moved?` is the candidate read's own
  # vault probe (`moved__`, `WalkSql.named_probe/1`), so this costs no query
  # of its own; no candidate row means no attachment of these basenames.
  defp with_moved_bare(_user, _vault_id, [], attachments, _dek, _moved?), do: attachments
  defp with_moved_bare(_user, _vault_id, _bare, attachments, _dek, false), do: attachments

  defp with_moved_bare(user, vault_id, bare, attachments, dek, true) do
    all = fetch_candidates_by_hmac(user, %{id: vault_id}, bare, :attachments, dek)
    Map.merge(attachments, all, fn _hmac, a, b -> Enum.uniq(a ++ b) end)
  end

  defp moved?(rows), do: Enum.any?(rows, &(&1.moved__ == true))

  # Settled only when the row the read-time rules pick IS an exact path
  # match in the table route_resolution/3 tries FIRST. An exact hit in the
  # second table only wins because the first came back dangling, and on a
  # partial set the first may hold a suffix match it never fetched.
  defp exact_path_hit?(indexed, hmac, target) do
    variants = Enum.map(["" | @note_exts], &Casefold.downcase(target <> &1))
    first = target |> Path.basename() |> Path.extname() |> Casefold.downcase() |> first_table()

    with {^first = tag, id} <- resolve_prefetched(indexed, hmac, target),
         %{sorted: sorted} <- get_in(indexed, [table_of(tag), hmac]),
         {_id, path} <- List.keyfind(sorted, id, 0) do
      Casefold.downcase(path) in variants
    else
      _ -> false
    end
  end

  defp table_of(:note), do: :notes
  defp table_of(:attachment), do: :attachments

  defp index_groups(raw),
    do: Map.new(raw, fn {table, groups} -> {table, index_by_hmac(groups)} end)

  # The `path_ci_hmac`s a folder-qualified `target` can match: the target as
  # written, and with each note extension appended.
  defp variant_keys(filter_key, target),
    do: Enum.map(["" | @note_exts], &target_key_hmac(filter_key, target <> &1))

  # Three parts per table, each on its own index, so a hub basename (733
  # `index.md` rows in the 2026-10-18 incident) costs a few index probes,
  # not a pass over every same-name row:
  #
  #   * stale: keys missing or stale, decrypted and resolved like any row
  #     (`*_link_keys_stale_index`, empty once the backfill has run);
  #   * pathed: current rows whose lowercased path a folder-qualified link
  #     names (`path_ci_hmac`);
  #   * shortest: per bare basename, the current rows of the shortest
  #     length (`basename_hmac, path_length`). The minimum is over current
  #     rows only: a stale length could hide the real winner, and stale rows
  #     come back through the first part anyway.
  #
  # `table` tags the row (1 notes, 2 attachments). Runs inside the caller's
  # tenant transaction.
  defp hmac_candidate_queries(user_id, vault_id, keys, :attachments) do
    live =
      from(c in Attachment,
        where: c.user_id == ^user_id and c.vault_id == ^vault_id and is_nil(c.deleted_at),
        select: %{
          table: fragment("?::integer", 2),
          id: c.id,
          basename_hmac: c.basename_hmac,
          path_ciphertext: c.path_ciphertext,
          path_nonce: c.path_nonce,
          path_hmac: c.path_hmac,
          dek_version: c.dek_version,
          # Where the row is (S5, `shown_paths/2`).
          vault_id: c.vault_id,
          deleted_at: c.deleted_at,
          folder_ref_id: c.folder_ref_id,
          name_ciphertext: c.name_ciphertext,
          name_nonce: c.name_nonce,
          name_stamp: c.name_stamp,
          folder_ref_stamp: c.folder_ref_stamp,
          moved__: WalkSql.named_probe(type(^vault_id, Ecto.UUID))
        }
      )

    stale =
      where(
        live,
        [c],
        c.basename_hmac in ^keys.hmacs and not is_nil(c.basename_hmac) and
          keys_stale(c.link_keys_stamp, c.path_nonce)
      )

    pathed =
      where(
        live,
        [c],
        c.path_ci_hmac in ^keys.path_keys and c.basename_hmac in ^keys.hmacs and
          keys_current(c.link_keys_stamp, c.path_nonce)
      )

    # The minimum per key (`per_key_min/3`), a descent of (user_id,
    # vault_id, basename_hmac, path_length).
    min_len =
      from(m in Attachment,
        where:
          m.user_id == ^user_id and m.vault_id == ^vault_id and is_nil(m.deleted_at) and
            keys_current(m.link_keys_stamp, m.path_nonce),
        select: %{len: min(m.path_length)}
      )

    shortest_len =
      from(k in fragment("SELECT unnest(?::bytea[]) AS basename_hmac", ^keys.bare_hmacs))
      |> per_key_min(:basename_hmac, min_len)

    shortest =
      join(live, :inner, [c], s in subquery(shortest_len),
        on:
          c.basename_hmac == s.basename_hmac and c.path_length == s.len and
            keys_current(c.link_keys_stamp, c.path_nonce)
      )

    [stale: stale, pathed: pathed, shortest: shortest]
  end

  # `%{key => k, len: min}` per row of `keys_from` (one `key` column, the
  # caller's cast unnest): `min_len` (a `min(...)` select) run once per key,
  # LATERAL, on that key's rows. Each is a descent of an index ending in the
  # length, so a hub basename costs a probe, not a read of its rows. A key
  # with no row yields a NULL length, which the join back drops.
  #
  # `offset: 0` is a fence: pulled up into the join, the unnest drove the
  # join back by basename alone and the minimum ran once per same-name row.
  #
  # Custom plans only. A GENERIC plan of this union re-runs the per-key
  # minimum once per vault row (measured on the hub fixture: HMAC form 7,466
  # re-runs at ~18.7k buffer hits each; ids form a hash join over all 3,734
  # live notes). Only the `:unnamed` union, pinned by
  # `NotesGenericPlanTest` (no_generic), keeps that out of reach: never drop it.
  defp per_key_min(keys_from, key, min_len) do
    min_len = where(min_len, [m], field(m, ^key) == field(parent_as(:bare_key), ^key))

    from(k in keys_from,
      as: :bare_key,
      inner_lateral_join: m in subquery(min_len),
      on: true,
      offset: 0,
      select: ^%{key => dynamic([k], field(k, ^key)), len: dynamic([_k, m], m.len)}
    )
  end

  defp note_paths_by_id(_user, [], _dek), do: %{}

  defp note_paths_by_id(user, ids, dek) do
    rows =
      Repo.all(
        from(n in Note,
          where: n.user_id == ^user.id and n.kind == "note" and n.id in ^ids,
          select: map(n, ^@path_fields)
        ),
        skip_tenant_check: true
      )

    paths = note_paths(user, rows, dek)
    for {row, path} <- Enum.zip(rows, paths), is_binary(path), into: %{}, do: {row.id, path}
  end

  defp target_ids({:note, id}), do: {id, nil}
  defp target_ids({:attachment, id}), do: {nil, id}
  defp target_ids(:dangling), do: {nil, nil}

  defp candidate_paths(indexed) do
    for {_hmac, %{sorted: sorted}} <- indexed, {id, path} <- sorted, into: %{}, do: {id, path}
  end

  defp target_texts(edges, dek) do
    decrypt_column(edges, dek, :note_links, :target_text, fn e ->
      {e.target_text_ciphertext, e.target_text_nonce}
    end)
  end

  # One column across `rows` in one native call (rows carry `id` and
  # `dek_version`; `field` returns `{ciphertext, nonce}`). A batch with a bad
  # row falls back to per-row decrypts, which log it and yield nil for it
  # alone. ponytail: one bad row costs that read the per-row path; split the
  # batch around it if it ever shows in the decrypt metrics.
  # Each row's path, in row order: where the note IS. `Location.paths_with/4`
  # derives it from the folder chain (a folder move does not rewrite its
  # notes' stored paths) and falls back to the stored path. One chain read
  # for the batch.
  defp note_paths(_user, [], _dek), do: []

  defp note_paths(user, rows, dek) do
    paths = Location.paths_with(user, dek, rows)
    Enum.map(rows, &paths[&1.id])
  end

  defp decrypt_column([], _dek, _table, _column, _field), do: []

  defp decrypt_column(rows, dek, table, column, field) do
    fields =
      Enum.map(rows, fn row ->
        {ct, nonce} = field.(row)
        {Ecto.UUID.dump!(row.id), Crypto.aad_bound?(row.dek_version), ct, nonce}
      end)

    case Enum.all?(fields, &is_binary(elem(&1, 2))) &&
           Envelope.decrypt_many(dek, Crypto.aad_prefix(table, column), fields) do
      {:ok, plain} ->
        plain

      _ ->
        Enum.map(rows, fn row ->
          {ct, nonce} = field.(row)
          decrypt_field(ct, nonce, dek, row.dek_version, table, column, row.id)
        end)
    end
  end

  @doc """
  Max edges `backlinks_for_note/2` returns by default. Exposed so tests and
  callers (e.g. the OpenAPI schema description) can assert against the real
  value instead of hardcoding `200` a second place.
  """
  @spec backlinks_limit() :: pos_integer()
  def backlinks_limit, do: @backlinks_limit

  @doc """
  Decrypted incoming links (backlinks) for a note — one entry per edge
  pointing at it, carrying the source note's decrypted path/title.

  Capped at `backlinks_limit/0` edges (default #{@backlinks_limit}). A
  heavily-linked note (e.g. a MOC/hub note) could otherwise return an
  unbounded response. Ordered by `position, id` so the cap is stable
  across calls; that same ordering is what a future keyset-paginated
  version of this function would page on.

  `opts[:limit]` overrides the cap for this call only (e.g. `limit: n + 1`
  to detect truncation without an unbounded COUNT); omitting it keeps every
  existing caller's behavior unchanged.

  `opts[:distinct_sources]` (default `false`), when `true`, returns at most
  one row per distinct `source_note_id` instead of one row per edge. A
  single source note can link to the same target more than once (several
  edges, one source), so counting raw edges against `limit + 1` cannot tell
  "more edges" from "more distinct linking notes". get_notes' truncation
  probe needs the latter.
  """
  @spec backlinks_for_note(map(), binary(), keyword()) :: [map()]
  def backlinks_for_note(user, note_id, opts \\ []),
    do: user |> backlinks_for_notes([note_id], opts) |> Map.fetch!(note_id)

  @doc """
  `backlinks_for_note/3` for many notes in one pass: `%{note_id => backlinks}`,
  every id present, `opts` applied per note. The names, their candidates,
  the incoming edges and the source notes each cost one query for the whole
  set, not one per note.
  """
  @spec backlinks_for_notes(map(), [binary()], keyword()) :: %{binary() => [map()]}
  def backlinks_for_notes(user, note_ids, opts \\ []) do
    # Both outside the scope: see `resolve_target/4` above.
    user = reload_for_dek(user)
    {:ok, dek} = Crypto.get_dek(user)
    limit = Keyword.get(opts, :limit, backlinks_limit())
    distinct? = Keyword.get(opts, :distinct_sources, false)
    note_ids = Enum.uniq(note_ids)

    Repo.with_tenant!(user.id, fn ->
      do_backlinks(user, note_ids, live_note_names(user, note_ids, dek), dek, limit, distinct?)
    end)
  end

  @doc """
  Notes that link to or embed the attachment `attachment_id`, resolved by name
  the same way `backlinks_for_note/3` resolves a note's, so a link written
  before the file was uploaded still counts. One row per linking note, capped
  at `backlinks_limit/0`. Empty when the attachment is not in `vault_id`.
  """
  @spec backlinks_for_attachment(map(), binary(), binary()) :: [map()]
  def backlinks_for_attachment(user, vault_id, attachment_id) do
    in_vault? =
      Repo.with_tenant!(user.id, fn ->
        Repo.exists?(
          from(a in Attachment,
            where: a.user_id == ^user.id and a.vault_id == ^vault_id and a.id == ^attachment_id
          ),
          skip_tenant_check: true
        )
      end)

    # The key only after the check: a user who has stored nothing has no DEK
    # yet, and any id they ask about is someone else's or nobody's.
    if in_vault? do
      user = reload_for_dek(user)
      {:ok, dek} = Crypto.get_dek(user)
      ids = [attachment_id]

      user.id
      |> Repo.with_tenant!(fn ->
        names = live_attachment_names(user, ids, dek)
        do_backlinks(user, ids, names, dek, backlinks_limit(), true)
      end)
      |> Map.fetch!(attachment_id)
    else
      []
    end
  end

  # `names` are the live targets among `ids` (notes or attachments), each
  # `%{id, target, vault_id, hmac, path}`.
  defp do_backlinks(user, ids, names, dek, limit, distinct?) do
    filter_key = Crypto.dek_filter_key_from_bytes(dek)

    names =
      for {name, targets} <- winning_targets(user, names, dek) do
        Map.merge(name, %{
          targets: MapSet.new(targets),
          keys: MapSet.new(targets, &target_key_hmac(filter_key, &1))
        })
      end

    edges = incoming_edges(user, names, limit, distinct?)
    {_keyed, unkeyed} = Enum.split_with(edges, &keyed?/1)

    texts =
      Map.new(Enum.zip(unkeyed, target_texts(unkeyed, dek)), fn {edge, text} ->
        {edge.id, text && Casefold.downcase(text)}
      end)

    picked =
      Map.new(names, fn name ->
        mine =
          edges
          |> Enum.filter(&links_to?(&1, name, texts))
          |> Enum.sort_by(&{&1.position, &1.id})
          |> pick_backlinks(limit, distinct?)

        {name.id, mine}
      end)

    rendered =
      picked
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq_by(& &1.id)
      |> then(&Enum.zip(Enum.map(&1, fn edge -> edge.id end), render_backlinks(&1, user, dek)))
      |> Map.new()

    Map.new(ids, fn id ->
      {id, picked |> Map.get(id, []) |> Enum.map(&Map.fetch!(rendered, &1.id))}
    end)
  end

  defp keyed?(edge), do: keys_current?(edge.link_keys_stamp, edge.target_text_nonce)

  # Keyed edges match by key. The rest (written before the keys existed, or
  # re-encrypted by a writer that does not know them) match by their
  # decrypted text; the `LinkResolutionKeys` data migration empties that set.
  # An edge whose text will not decrypt matches nothing.
  defp links_to?(edge, name, texts) do
    edge.vault_id == name.vault_id and edge.target_basename_hmac == name.hmac and
      if keyed?(edge),
        do: MapSet.member?(name.keys, edge.target_key_hmac),
        else: MapSet.member?(name.targets, Map.get(texts, edge.id))
  end

  # The live notes among `note_ids` with a name: `%{id, vault_id, hmac,
  # path}`. A deleted note is no candidate, so it has no backlinks. A note
  # whose path will not decrypt has no name to match, so none either.
  defp live_note_names(user, note_ids, dek) do
    rows =
      Repo.all(
        from(n in Note,
          where:
            n.user_id == ^user.id and n.id in ^note_ids and n.kind == "note" and
              is_nil(n.deleted_at) and not is_nil(n.basename_hmac),
          select: map(n, ^[:basename_hmac | @path_fields])
        ),
        skip_tenant_check: true
      )

    paths = note_paths(user, rows, dek)

    for {n, path} <- Enum.zip(rows, paths),
        is_binary(path),
        do: %{
          id: n.id,
          target: {:note, n.id},
          vault_id: n.vault_id,
          hmac: n.basename_hmac,
          path: path
        }
  end

  # `live_note_names/3` for attachments: the live ones among `ids` whose path
  # decrypts.
  defp live_attachment_names(user, ids, dek) do
    rows =
      Repo.all(
        from(a in Attachment,
          where:
            a.user_id == ^user.id and a.id in ^ids and is_nil(a.deleted_at) and
              not is_nil(a.basename_hmac),
          select: map(a, ^[:basename_hmac | AttLocation.row_fields()])
        ),
        skip_tenant_check: true
      )

    shown = AttLocation.shown_paths(user, rows)

    paths =
      rows
      |> decrypt_column(dek, :attachments, :path, &{&1.path_ciphertext, &1.path_nonce})
      |> Enum.zip_with(rows, &Map.get(shown, &2.id, &1))

    for {a, path} <- Enum.zip(rows, paths),
        is_binary(path),
        do: %{
          id: a.id,
          target: {:attachment, a.id},
          vault_id: a.vault_id,
          hmac: a.basename_hmac,
          path: path
        }
  end

  # Per name, every lowercased target text that resolves to that note (or
  # attachment). A link
  # resolves the same however its target is cased, and it can only reach a
  # note by its basename (bare) or by its full path (folder-qualified), so
  # these few candidates, run through the read-time rules, are the whole
  # answer. One candidate fetch per vault.
  defp winning_targets(user, names, dek) do
    names
    |> Enum.group_by(& &1.vault_id)
    |> Enum.flat_map(fn {vault_id, vault_names} ->
      used = used_target_keys(user, vault_id, Enum.map(vault_names, & &1.hmac))
      filter_key = Crypto.dek_filter_key_from_bytes(dek)

      # Only the spellings some incoming link actually uses. A note three
      # folders deep has tail spellings (`b/index`) that rarely hit an exact
      # path, and each such miss costs a fetch of every same-named row (733
      # for the `index.md` hub). A spelling no edge uses credits no backlink,
      # so dropping it changes no answer. Unkeyed edges are matched by text,
      # so a basename that has any keeps every spelling.
      spelled =
        Enum.map(vault_names, fn name ->
          texts =
            case Map.get(used, name.hmac) do
              {:stale, _keys} ->
                target_spellings(name.path)

              {:keyed, keys} ->
                Enum.filter(
                  target_spellings(name.path),
                  &MapSet.member?(keys, target_key_hmac(filter_key, &1))
                )

              nil ->
                []
            end

          {name, texts}
        end)

      pairs = for {name, texts} <- spelled, text <- texts, uniq: true, do: {name.hmac, text}
      candidates = target_candidates(user, vault_id, pairs, dek)

      for {name, texts} <- spelled do
        {name,
         for(
           text <- texts,
           resolve_prefetched(candidates, name.hmac, text) == name.target,
           do: text
         )}
      end
    end)
  end

  # Per basename hmac: the distinct current target keys its incoming edges
  # carry, or `:stale` when any edge's keys are missing or stale. One
  # indexed query for every name in the vault.
  defp used_target_keys(_user, _vault_id, []), do: %{}

  defp used_target_keys(user, vault_id, hmacs) do
    from(l in NoteLink,
      where:
        l.user_id == ^user.id and l.vault_id == ^vault_id and
          l.target_basename_hmac in ^Enum.uniq(hmacs),
      distinct: true,
      select:
        {l.target_basename_hmac, l.target_key_hmac,
         keys_stale(l.link_keys_stamp, l.target_text_nonce)}
    )
    |> Repo.all(skip_tenant_check: true)
    |> Enum.reduce(%{}, fn {hmac, key, stale?}, acc ->
      Map.update(acc, hmac, tag_used(stale?, MapSet.new([key])), fn {state, keys} ->
        tag_used(stale? or state == :stale, MapSet.put(keys, key))
      end)
    end)
  end

  defp tag_used(true, keys), do: {:stale, keys}
  defp tag_used(false, keys), do: {:keyed, keys}

  defp target_spellings(path) do
    bare = path |> basename_key() |> bare_spellings()

    # The full path and every shorter tail of it that still has a folder
    # (`a/b/note.md` -> `a/b/note.md`, `b/note.md`), each with and without a
    # note extension: a qualified link can name any of them (suffix_match/3).
    segments = path |> Casefold.downcase() |> String.split("/")

    pathed =
      for n <- (length(segments) - 1)..1//-1,
          full = segments |> Enum.take(-(n + 1)) |> Enum.join("/"),
          spelling <- [
            full
            | for(
                ext <- @note_exts,
                String.ends_with?(full, ext),
                do: String.replace_suffix(full, ext, "")
              )
          ],
          do: spelling

    Enum.uniq(bare ++ pathed)
  end

  # One statement, so one snapshot: per name, the edges whose current key
  # names it (top `limit`, by the order the caller picks on); per basename,
  # every edge whose key is missing or stale, which `links_to?/3` decrypts.
  # A concurrent re-extract or backfill cannot make an edge count twice or
  # not at all.
  defp incoming_edges(_user, [], _limit, _distinct?), do: []

  defp incoming_edges(user, names, limit, distinct?) do
    unkeyed =
      for {vault_id, hmac} <-
            Enum.uniq_by(names, &{&1.vault_id, &1.hmac}) |> Enum.map(&{&1.vault_id, &1.hmac}) do
        from(l in NoteLink,
          where:
            l.user_id == ^user.id and l.vault_id == ^vault_id and
              l.target_basename_hmac == ^hmac and
              keys_stale(l.link_keys_stamp, l.target_text_nonce),
          select: map(l, ^@backlink_read_fields)
        )
      end

    keyed =
      for %{vault_id: vault_id, hmac: hmac, keys: keys} <- names, MapSet.size(keys) > 0 do
        keys = MapSet.to_list(keys)

        keyed =
          from(l in NoteLink,
            where:
              l.user_id == ^user.id and l.vault_id == ^vault_id and
                l.target_basename_hmac == ^hmac and l.target_key_hmac in ^keys and
                keys_current(l.link_keys_stamp, l.target_text_nonce),
            limit: ^limit,
            select: map(l, ^@backlink_read_fields)
          )
          |> backlinks_order(distinct?)

        from(k in subquery(keyed), select: map(k, ^@backlink_read_fields))
      end

    (unkeyed ++ keyed)
    |> Enum.reduce(fn part, acc -> union_all(acc, ^part) end)
    |> Repo.all(skip_tenant_check: true)
  end

  # DISTINCT ON collapses a linking note's edges to its first (by position,
  # id); Postgres requires the leading ORDER BY column to match it.
  defp backlinks_order(query, false), do: order_by(query, [l], asc: l.position, asc: l.id)

  defp backlinks_order(query, true) do
    query
    |> distinct([l], l.source_note_id)
    |> order_by([l], asc: l.source_note_id, asc: l.position, asc: l.id)
  end

  # Default: one row per edge, first `limit` by (position, id).
  defp pick_backlinks(sorted, limit, false), do: Enum.take(sorted, limit)

  # One row per linking note (its first edge by position, id), ordered by
  # source id, so `limit + 1` counts distinct linking notes, not link
  # occurrences.
  defp pick_backlinks(sorted, limit, true) do
    sorted
    |> Enum.uniq_by(& &1.source_note_id)
    |> Enum.sort_by(& &1.source_note_id)
    |> Enum.take(limit)
  end

  defp render_backlinks(edges, user, dek) do
    source_ids = edges |> Enum.map(& &1.source_note_id) |> Enum.uniq()

    sources =
      if source_ids == [] do
        %{}
      else
        Repo.all(
          from(n in Note,
            where: n.user_id == ^user.id and n.kind == "note" and n.id in ^source_ids,
            select: map(n, ^[:title_ciphertext, :title_nonce | @path_fields])
          ),
          skip_tenant_check: true
        )
        |> then(&Enum.zip(&1, note_paths(user, &1, dek)))
        |> Map.new(fn {n, path} ->
          {n.id,
           %{
             path: path,
             title:
               decrypt_field(
                 n.title_ciphertext,
                 n.title_nonce,
                 dek,
                 n.dek_version,
                 :notes,
                 :title,
                 n.id
               )
           }}
        end)
      end

    Enum.map(edges, fn edge ->
      source = Map.fetch!(sources, edge.source_note_id)

      %{
        source_note_id: edge.source_note_id,
        source_path: source.path,
        source_title: source.title,
        alias:
          decrypt_field(
            edge.alias_ciphertext,
            edge.alias_nonce,
            dek,
            edge.dek_version,
            :note_links,
            :alias,
            edge.id
          ),
        anchor:
          decrypt_field(
            edge.anchor_ciphertext,
            edge.anchor_nonce,
            dek,
            edge.dek_version,
            :note_links,
            :anchor,
            edge.id
          )
      }
    end)
  end

  # Read paths (called straight from controllers with `conn.assigns.current_user`)
  # can't trust that struct to carry a DEK: a same-request note write lazily
  # provisions the DEK via `Crypto.ensure_user_dek/1` deep inside `Notes`, but
  # that only updates the struct held *inside* that call; the controller's
  # `current_user` is resolved by auth middleware before the write and never
  # sees it. Such a struct is reloaded fresh (uncached: the `:user` cache entry
  # may predate the DEK). A struct that already carries a wrapped DEK is used as is (on a request
  # path it is the cached `current_user`): `Crypto.get_dek/1` reads the DB's
  # current blob itself on a DekCache miss, so a pre-rotation struct is safe.
  defp reload_for_dek(%{encrypted_dek: blob} = user) when is_binary(blob), do: user
  defp reload_for_dek(%{id: id}), do: Engram.Accounts.get_user!(id)

  # Mirrors `Engram.Crypto`'s private dek_version dispatch (legacy rows =
  # empty AAD, AAD-bound rows reconstruct the bind string from row
  # identity). Kept local since that dispatch isn't part of Crypto's public
  # API, and we only ever need it for a single ciphertext+nonce pair here
  # rather than a whole-row decrypt.
  defp decrypt_field(nil, _nonce, _dek, _dek_version, _table, _column, _id), do: nil

  defp decrypt_field(ciphertext, nonce, dek, dek_version, table, column, id) do
    aad =
      if dek_version >= Crypto.row_version_aad_bound(),
        do: Crypto.aad_for_row(table, column, id),
        else: <<>>

    case Envelope.decrypt(ciphertext, nonce, dek, aad) do
      {:ok, plaintext} ->
        plaintext

      :error ->
        DecryptFailure.log("links_decrypt_failed", :decrypt_failed,
          table: table,
          column: column,
          row_id: id
        )

        nil
    end
  end
end
