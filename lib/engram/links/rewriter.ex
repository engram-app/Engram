defmodule Engram.Links.Rewriter do
  @moduledoc """
  Server-side link rewriter for rename/move propagation
  (issues #648/#1231, Phase 1; markdown syntax #1302).

  When a note or attachment is renamed via REST or MCP, referring notes'
  link targets are rewritten to the new name — both `[[wikilink]]`/
  `![[embed]]` and the markdown `[label](target.md)` form, each occurrence
  coming back in the syntax it was written in. The
  server is the SINGLE rewriter for every origin EXCEPT plugin-origin
  renames (Obsidian's "Automatically update internal links" owns those) —
  exactly one party rewrites, never both. Both CRDT rename legs are wired:
  `genesis_relocate_live` (live row) and `genesis_resurrect`'s
  rename-restore leg (tombstoned row), each behind
  `Notes.crdt_rename_rewrites?/1`.

  POLICY: the server authors only mechanical, semantics-preserving
  transforms — the rewritten target resolves to the same row the old text
  resolved to, and `!` embed markers, `|alias`, `[label]`, and `#anchor`
  segments are preserved verbatim. The server never authors content the
  user didn't write.

  One stated exception (#1302 review): for a markdown occurrence the
  replacement is built from the stored path and re-encoded by `md_encode/1`,
  so the WHOLE target span is normalized to this module's minimal escaping —
  not just the segment that changed. `[x](Old%2CFolder/Note.md)` renamed to
  `Fresh.md` yields `[x](Old,Folder/Fresh.md)`: the folder was untouched but
  its `%2C` is gone. The link resolves to the same row either way, and the
  normalization is idempotent (encode/decode compose to identity, so the
  second pass hits the no-op check), but it IS a byte-level change the user
  did not ask for. Accepted deliberately: preserving per-segment encoding
  would mean diffing the author's raw bytes against the new path segment by
  segment — fiddly logic in the one place a mistake corrupts a note, to
  save a cosmetic difference in a link that already works.

  Rewrites are authored as real Y-updates on the note's canonical doc
  (checkpoint snapshot + `crdt_update_log` tail — `bind/3`'s recipe) and
  appended/broadcast through the SAME persistence path client updates use
  (`CrdtPersistence.update_v1/4`, or the live room when one exists), so
  live editors converge and no content snapshot is ever written.

  A canvas (Engram#3196) is written through its own maps, one card at a time
  (`CanvasLinks`, `CanvasCodec.put_fields/3`): the text of a text card by the
  same rules as a note, the path of a file card to the file's new path. Its
  JSON is never written over the board, so whatever else people do on it at
  that moment stays; a card they are editing keeps THEIR version
  (`CrdtBridge.yielding_doc/0`), and the extraction their edit triggers queues
  the repair. Two accepted limits, as a card is one value in the CRDT map (the
  text of a markdown note merges, so it has neither):

    * The repair reaches back 10 minutes, and only to the newest rename of a
      file with that basename. A card edited offline and synced later, or after
      a second such rename, keeps the old path until someone fixes it.
    * A card deleted offline that the rename rewrote comes back when the device
      syncs: a map delete removes only the value it saw. Any other edit of the
      card at that moment does the same. A card the rename does not touch stays
      deleted.

  A property (Engram#3231) is written the same way: one value in the doc's
  frontmatter map (`PropertyLinks`, `CrdtBridge.put_properties/3`), of which only
  the link changes. So a property someone is editing keeps their version whole,
  with the same repair and its 10 minutes. One they remove stays removed, as
  the order no longer names it. A property kept as its raw source, because its
  YAML could not be read, is not rewritten.

  Occurrence membership is decided by `Links.pre_rename_winner?/4`
  (pre-rename candidate reconstruction, prefetched once per walk via
  `Links.pre_rename_candidates/5` on the `build_target/5` map): edges store
  no target ids, and reads already see the post-rename vault.
  """

  import Ecto.Query

  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Location, as: AttLocation
  alias Engram.{Casefold, Crypto, Repo}
  alias Engram.Crypto.HMAC
  alias Engram.Links
  alias Engram.Links.{CanvasLinks, LinkAge, PropertyLinks}
  alias Engram.Links.Parser
  alias Engram.Logger.Metadata
  alias Engram.Native
  alias Engram.Notes

  alias Engram.Notes.{
    CanvasCodec,
    CrdtBridge,
    CrdtDeliver,
    CrdtGeneration,
    CrdtPersistence,
    CrdtRegistry,
    CrdtRoom,
    CrdtUpdateLog,
    Enqueue,
    Helpers,
    Keys,
    Location,
    Note,
    NoteBody
  }

  require Logger

  @max_persist_attempts 3
  @start_cursor "00000000-0000-0000-0000-000000000000"
  @walk_batch 100

  @note_exts Engram.Notes.PathSanitizer.note_extensions()

  @doc """
  Plan the target-segment edits for one source note.

  `full_text` is the note's full projected plaintext (what the parser
  runs on); `body` is the Y.Text body (`full_text` minus the frontmatter
  prefix — pass `full_text` itself for plaintext-only callers). Returned
  `rel_start`/`len` are byte offsets into `body`. Idempotent: occurrences
  already carrying the new text plan no edit.

  `targets` is one target or a list (a folder rename's moved notes): the
  note is parsed once and every target's edits come back as one plan, so
  the caller writes the note once however many moved notes it links.
  """
  @spec plan_edits(map(), map(), String.t(), String.t(), map() | [map()]) :: [map()]
  def plan_edits(user, vault, full_text, body, targets) do
    {_none, edits} = plan_text(user, vault, [], full_text, body, targets)
    edits
  end

  # `{property edits, body edits}` of a text note. Planned together, as all the
  # links of a note are; `properties` are its `PropertyLinks.occurrences/1`.
  defp plan_text(user, vault, properties, full_text, body, targets) do
    {of_properties, of_body} =
      user
      |> plan_links(vault, properties ++ Parser.extract_all(full_text), targets)
      |> Enum.split_with(& &1.property?)

    {of_properties, in_body(of_body, byte_size(full_text) - byte_size(body))}
  end

  defp in_body(edits, body_start) do
    edits
    |> Enum.map(&Map.update!(&1, :rel_start, fn start -> start - body_start end))
    # Occurrence sits before the body (frontmatter): the parser already
    # excludes frontmatter, so this is belt-and-suspenders only.
    |> Enum.reject(&(&1.rel_start < 0))
  end

  # The edits for `links`, ALL the links of one note: link age counts how often
  # a spelling occurs in its body and in its properties (`LinkAge.older_only/3`).
  defp plan_links(user, vault, links, targets) do
    by_key = Enum.group_by(links, &Links.basename_key(&1.target))

    targets
    |> List.wrap()
    |> Enum.flat_map(
      &plan_target(user, vault, Map.get(by_key, Links.basename_key(&1.old_path), []), &1)
    )
    # Each target answers "did this occurrence resolve to ME before the
    # move" from its own candidate snapshot, so two moved notes sharing a
    # basename could both claim one occurrence; overlapping splices would
    # corrupt the note. First claim wins, as the per-note chains' order did.
    |> Enum.uniq_by(& &1.rel_start)
  end

  defp plan_target(_user, _vault, [], _target), do: []

  defp plan_target(user, vault, occurrences, target) do
    # Indexed once per source note and target, so each occurrence resolves
    # in O(1) rather than re-sorting every same-basename candidate; a folder
    # target arrives indexed once per page (`build_folder_targets/3`).
    candidates =
      Map.get_lazy(target, :candidate_index, fn ->
        user |> pre_rename_candidates(vault, target) |> Links.index_candidate_sets()
      end)

    # Links that already read as the new text are dropped first (idempotent
    # no-op), so a page with nothing to change never asks whether the old name
    # was taken. Compared against the RAW span (not the decoded target) because
    # that is what gets spliced: a markdown occurrence is percent-encoded here.
    winners =
      for occ <- occurrences,
          names?(occ, user, target, candidates),
          replacement = replacement_target(occ, target),
          occ.target_raw != replacement,
          do: Map.put(occ, :replacement, replacement)

    winners
    |> by_age(occurrences, user, candidates, target)
    |> Enum.map(fn occ ->
      %{
        rel_start: occ.target_start,
        len: occ.target_len,
        old: occ.target_raw,
        new: occ.replacement,
        field: Map.get(occ, :field),
        property?: PropertyLinks.property?(occ),
        respelled:
          {PropertyLinks.property?(occ), occ.target, decoded(occ.form, occ.replacement),
           Map.get(target, :name_left_at)}
      }
    end)
  end

  # A file card holds the whole path, so it names the file at that path alone;
  # any other link goes through name resolution: among the rows as they were when
  # it was written, where the renames since tell, else as they are now.
  defp names?(%{form: :file, target: file}, _user, target, _candidates),
    do: file == target.old_path

  defp names?(occ, user, target, candidates) do
    case meant(occ, user, target) do
      {:ok, id} -> id == target.id
      {:mixed, id} -> id == target.id and names_now?(occ, target, candidates)
      :unknown -> names_now?(occ, target, candidates)
    end
  end

  defp names_now?(occ, target, candidates),
    do: Links.pre_rename_winner?(occ.target, target.old_path, target.id, candidates)

  # `:meant` and `:written` (the times of each spelling's copies) come from a
  # rename job, for a name that other rows were renamed from or to. Copies that
  # meant different rows cannot be told apart: only the row of the oldest may
  # take them, and only if the paths of today say so too.
  defp meant(occ, user, %{meant: meant, written: written}) do
    {property?, _key} = spelling = spelling(occ, user)

    (Map.get(written, spelling, []) ++ Map.get(written, {property?, nil}, []))
    |> Enum.sort(DateTime)
    |> Enum.map(&meant.(occ.target, &1))
    |> Enum.uniq()
    |> case do
      [{:ok, id}] -> {:ok, id}
      [{:ok, id}, {:ok, _} | _] -> {:mixed, id}
      _ -> :unknown
    end
  end

  defp meant(_occ, _user, _target), do: :unknown

  defp spelling(link, user) do
    filter_key = Crypto.filter_key!(user)
    {PropertyLinks.property?(link), Links.target_key_hmac(filter_key, link.target)}
  end

  # A rename job changes the links older than its rename. Newer ones too while
  # nobody has taken the old name since (a note typed offline that arrives
  # late); once another row holds or held it, they stay as typed.
  defp by_age(winners, occurrences, user, candidates, target) do
    case split_among(winners, older_only(occurrences, user, target)) do
      {_all, []} ->
        winners

      {older, newer} ->
        {taken, free} = Enum.split_with(newer, name_taken(candidates, target))
        if taken != [], do: :ok = report_reused_name(length(taken), target)
        eligible = older_only(occurrences, user, %{target | older_links: target.free_links})
        older ++ elem(split_among(free, eligible), 0)
    end
  end

  # `links` that are also in `eligible`, and the rest, each in order.
  defp split_among(links, eligible) do
    starts = MapSet.new(eligible, & &1.target_start)
    Enum.split_with(links, &MapSet.member?(starts, &1.target_start))
  end

  # `fn link -> taken?`: held now by another row (the candidate sets have it), or
  # taken and freed since the rename. Any row of that basename holds a name; a
  # file card means one path, so only a row at that path holds it.
  defp name_taken(candidates, target) do
    holders = candidates.notes.sorted ++ candidates.attachments.sorted
    others = for {id, path} <- holders, id != target.id, do: Casefold.downcase(path)
    path_held? = Casefold.downcase(target.old_path) in others

    fn
      %{form: :file} -> path_held? or target.taken_since.()
      _link -> others != [] or target.taken_since.()
    end
  end

  # A rename job's target carries the note's `:older_links`; without it (a
  # direct walk) every occurrence is eligible.
  defp older_only(occurrences, user, %{older_links: older}),
    do: LinkAge.older_only(occurrences, older, &spelling(&1, user))

  defp older_only(occurrences, _user, _target), do: occurrences

  # How often a rename job meets a reused name (#3155). Counted per pass, so a
  # link left by the walk is counted again by its sweep. Hashed ids, no names.
  defp report_reused_name(count, %{source_note_id: source_id} = target) do
    :telemetry.execute([:engram, :links, :rewrite, :reused_name_left], %{count: count}, %{})

    Logger.warning(
      "link rewrite left links whose name another note now holds",
      Metadata.with_category(:warning, :sync,
        note_id: HMAC.hash_id(source_id),
        target_id: HMAC.hash_id(target.id),
        total_count: count
      )
    )
  end

  defp decoded(:markdown, replacement), do: URI.decode(replacement)
  defp decoded(_form, replacement), do: replacement

  defp respellings(edits), do: [respelled: Enum.map(edits, & &1.respelled)]

  @doc false
  @spec splice(String.t(), [map()]) :: String.t()
  def splice(text, edits) do
    # One pass as iodata: copying the whole note per edit was O(edits x size).
    {parts, pos} =
      edits
      |> Enum.sort_by(& &1.rel_start)
      |> Enum.reduce({[], 0}, fn e, {acc, pos} ->
        {[e.new, binary_part(text, pos, e.rel_start - pos) | acc], e.rel_start + e.len}
      end)

    IO.iodata_to_binary(Enum.reverse(parts, [binary_part(text, pos, byte_size(text) - pos)]))
  end

  # build_target/5 prefetches the candidate sets once per job batch (a large
  # walk re-snapshots per cursor-chain job); a
  # hand-built target (unit tests, spec callers) without the key falls back
  # to a per-call fetch — still once per source note, never per occurrence.
  defp pre_rename_candidates(user, vault, target) do
    Map.get_lazy(target, :pre_rename_candidates, fn ->
      Links.pre_rename_candidates(user, vault, target.kind, target.id, target.old_path)
    end)
  end

  # Form rule: bare stays bare when the new basename is unambiguous
  # (target.collision? == false); path-qualified when the occurrence was
  # already path-qualified OR the new basename collides. Casing comes from
  # the actual stored new path. The occurrence's extension form is
  # preserved: `[[Old.md]]` -> `[[Fresh.md]]`, `[[Old]]` -> `[[Fresh]]`;
  # non-note extensions (attachments) always keep theirs.
  #
  # Syntax is preserved too (#1302): a markdown occurrence comes back as a
  # markdown target, percent-encoded. The server never converts one syntax
  # to the other — that would be authoring content the user didn't write.
  #
  # A canvas file card is always the whole path, extension included.
  defp replacement_target(%{form: :file}, %{new_path: new_path}), do: new_path

  defp replacement_target(occ, %{new_path: new_path, collision?: collision?}) do
    %{target: occ_target, form: form} = occ
    qualified? = Links.qualified?(occ_target) or collision?
    occ_ext = occ_target |> Path.basename() |> Path.extname() |> String.downcase()
    keep_note_ext? = occ_ext in @note_exts

    base = if qualified?, do: new_path, else: Path.basename(new_path)
    new_ext = Path.extname(base)

    replacement =
      if String.downcase(new_ext) in @note_exts and not keep_note_ext? do
        String.replace_suffix(base, new_ext, "")
      else
        base
      end

    if form == :markdown, do: md_encode(replacement), else: replacement
  end

  # Only the characters that would otherwise re-parse the `[..](..)` target
  # into something else: whitespace ends an unbracketed destination, parens
  # end or nest it, `<`/`>` would read as the bracketed-destination form,
  # `#`/`?` start an anchor/query, and a literal `%` would read as an escape.
  # Everything else — `/`, `.`, unicode — stays literal, which is what
  # Obsidian writes.
  @md_escape ~c" ()<>#?%"
  defp md_encode(s), do: URI.encode(s, &(&1 not in @md_escape))

  @doc """
  Build the rewrite target spec for a renamed note/attachment. `old_path`
  is the pre-rename vault-relative path (plaintext, resolved by the caller
  — the worker recovers it from the rename tombstone; it never rides Oban
  args). `new_path`/casing come from the row's CURRENT decrypted path, so
  a rename-of-rename always rewrites toward the latest name.
  """
  @spec build_target(map(), map(), :note | :attachment, binary(), String.t()) ::
          {:ok, map()} | {:error, :target_gone}
  def build_target(user, vault, kind, id, old_path) do
    with {:ok, new_path} <- current_path(user, vault, kind, id) do
      {:ok,
       %{
         kind: kind,
         id: id,
         old_path: old_path,
         new_path: new_path,
         old_basename_hmac: Links.basename_hmac(user, Links.basename_key(old_path)),
         collision?: Links.live_basename_count(user, vault, Links.basename_key(new_path)) > 1,
         # Prefetched ONCE per job batch — plan_edits/5 consults these for
         # every occurrence in every source note instead of re-querying +
         # re-decrypting per occurrence (#1240 review).
         pre_rename_candidates: Links.pre_rename_candidates(user, vault, kind, id, old_path)
       }}
    end
  end

  # Only the READ is scoped; the decrypt below stays OUTSIDE the scope, the
  # same split `RewriteNoteLinks.tombstone_old_path/4` documents — a KMS
  # provider round trip inside the scope would hold the transaction open for
  # the provider's latency.
  #
  # Unscoped this returned nil, so `build_target/5` answered
  # `{:error, :target_gone}`, which `Workers.RewriteNoteLinks` maps to
  # `{:discard, :target_gone}`. Oban then threw the rewrite away as a
  # legitimate terminal state, so every inbound `[[wikilink]]` kept pointing at
  # the old path permanently, with no error logged and no retry to heal it.
  defp current_path(user, vault, kind, id) do
    case current_paths(user, vault, kind, [id]) do
      %{^id => path} -> {:ok, path}
      _ -> {:error, :target_gone}
    end
  end

  # `%{id => current decrypted path}` for the live rows among `ids`, one query.
  # A row that is gone or fails to decrypt is absent (`:target_gone`).
  defp current_paths(_user, _vault, _kind, []), do: %{}

  # Where each note is shown (`Location.paths/2`): under a folder moved
  # without a cascade (S5) its stored path is the old one, and rewriting a
  # link to it would write the old path back.
  defp current_paths(user, vault, :note, ids) do
    rows =
      scoped_rows(
        user,
        from(n in Note,
          where:
            n.id in ^ids and n.user_id == ^user.id and n.vault_id == ^vault.id and
              n.kind == "note" and is_nil(n.deleted_at),
          # The path and location columns only: never the body.
          select: struct(n, ^Location.select_fields())
        )
      )

    for {id, path} when is_binary(path) <- Location.paths(user, rows), into: %{}, do: {id, path}
  end

  # Scoped for the same reason as the `:note` clause above, and with the same
  # read-inside / decrypt-outside split; `attachments` is also FORCE ROW LEVEL
  # SECURITY.
  defp current_paths(user, vault, :attachment, ids) do
    user
    |> scoped_rows(
      from(a in Attachment,
        where:
          a.id in ^ids and a.user_id == ^user.id and a.vault_id == ^vault.id and
            is_nil(a.deleted_at)
      )
    )
    |> then(fn rows ->
      stored = decrypted_paths(rows, user, &Crypto.maybe_decrypt_attachment_fields/2)
      Map.merge(stored, AttLocation.shown_paths(user, rows))
    end)
  end

  defp scoped_rows(user, query), do: Repo.with_tenant!(user.id, fn -> Repo.all(query) end)

  defp decrypted_paths(rows, user, decrypt) do
    for row <- rows,
        {:ok, %{path: path}} when is_binary(path) <- [decrypt.(row, user)],
        into: %{},
        do: {row.id, path}
  end

  @doc """
  `%{old_path_hmac => plaintext old path}` for every hmac with a readable
  rename tombstone, one query (the worker recovers old paths from these; the
  plaintext never rides job args). Decrypted paths map back by their own
  hmac; the newest tombstone per path wins.
  """
  @spec tombstone_old_paths(map(), map(), :note | :attachment, [binary()]) :: %{
          binary() => String.t()
        }
  def tombstone_old_paths(user, vault, kind, hmacs) do
    # Tenant-scoped: `notes` and `attachments` carry FORCE ROW LEVEL
    # SECURITY, so unscoped this returns nothing and old-path recovery
    # silently fails: the rename's link rewrite then has nothing to rewrite
    # toward, with no error. `user.id` is already in the WHERE clause.
    #
    # Only the READ is scoped. The decrypt below derives the user's DEK and
    # stays OUTSIDE the scope for the reason given on `Links.resolve_target/4`:
    # a KMS provider round trip inside the scope would hold row locks for the
    # provider's latency.
    {:ok, rows} =
      Repo.with_tenant(user.id, fn -> Repo.all(tombstones_query(user, vault, kind, hmacs)) end)

    filter_key = Crypto.filter_key!(user)

    decrypt =
      if kind == :note,
        do: &Crypto.maybe_decrypt_note_fields/2,
        else: &Crypto.maybe_decrypt_attachment_fields/2

    Enum.reduce(rows, %{}, fn row, acc ->
      case decrypt.(row, user) do
        {:ok, %{path: path}} when is_binary(path) ->
          Map.put_new(acc, Crypto.hmac_field(filter_key, path), path)

        _ ->
          acc
      end
    end)
  end

  @doc "`%{id => time}`: when each of `rows` (`%{id:, kind:}`) was created, one read per kind."
  @spec created_at(map(), map(), [map()]) :: %{binary() => DateTime.t()}
  def created_at(user, vault, rows) do
    rows
    |> Enum.group_by(& &1.kind, & &1.id)
    |> Enum.flat_map(fn {kind, ids} ->
      schema = if kind == :note, do: Note, else: Attachment

      scoped_rows(
        user,
        from(r in schema,
          where: r.id in ^Enum.uniq(ids) and r.user_id == ^user.id and r.vault_id == ^vault.id,
          select: {r.id, type(r.created_at, :utc_datetime_usec)}
        )
      )
    end)
    |> Map.new()
  end

  defp tombstones_query(user, vault, :note, hmacs) do
    ids? = Keys.ids?()
    path_col = Keys.col(:path, ids?)

    from(n in Note,
      where:
        n.user_id == ^user.id and n.vault_id == ^vault.id and n.kind == "note" and
          not is_nil(n.deleted_at),
      # notes_path_tomb (vault_id, path_id, seq): a backward probe per path,
      # newest row only (DISTINCT ON the path key, seq descending).
      where: ^Keys.in_any(:path, hmacs, ids?),
      distinct: [asc: field(n, ^path_col)],
      order_by: [desc: n.seq],
      # The path only: never the body.
      select: struct(n, ^Location.select_fields())
    )
  end

  defp tombstones_query(user, vault, :attachment, hmacs) do
    from(a in Attachment,
      where:
        a.user_id == ^user.id and a.vault_id == ^vault.id and
          a.path_hmac in ^hmacs and not is_nil(a.deleted_at),
      distinct: [asc: a.path_hmac],
      order_by: [desc: a.seq]
    )
  end

  @doc """
  S5 (a folder moved without a cascade, so no rename tombstone):
  `%{old_path_hmac => old path}` for `entries` (`%{id, path_hmac}`) still
  under folder `folder_id`: its OLD path `old_folder` plus where each note
  sits under the folder now. A note no longer under it, or whose rebuilt
  path does not hash to its entry's (it moved since), is left out. One folder
  path read and one note read. Plaintext stays in memory here, never in args.
  """
  @spec folder_move_old_paths(
          map(),
          map(),
          Ecto.UUID.t(),
          String.t(),
          [map()],
          :note | :attachment
        ) :: %{binary() => String.t()}
  def folder_move_old_paths(user, vault, folder_id, old_folder, entries, kind \\ :note) do
    with {:ok, now} <-
           Repo.with_tenant!(user.id, fn ->
             Engram.Folders.Rows.path_by_id(user, vault.id, folder_id)
           end),
         {:ok, fk} <- Crypto.dek_filter_key(user),
         {:ok, by_id} <- shown_by_id(user, vault, kind, Enum.map(entries, & &1.id)) do
      prefix = now <> "/"

      for e <- entries,
          shown = by_id[e.id],
          is_binary(shown) and String.starts_with?(shown, prefix),
          old = old_folder <> "/" <> String.replace_prefix(shown, prefix, ""),
          Crypto.hmac_field(fk, old) == e.path_hmac,
          into: %{},
          do: {e.path_hmac, old}
    else
      _ -> %{}
    end
  end

  # `{:ok, %{id => shown path}}` of the live rows among `ids`.
  defp shown_by_id(user, vault, :note, ids) do
    with {:ok, metas} <- Notes.get_note_meta_by_ids(user, vault, ids),
         do: {:ok, Map.new(metas, fn {id, meta} -> {id, meta.path} end)}
  end

  defp shown_by_id(user, vault, :attachment, ids),
    do: {:ok, current_paths(user, vault, :attachment, ids)}

  @doc """
  `build_target/5` for a page of a folder move's targets in a constant
  number of queries: one current-path read per kind, then one candidate
  read per table for every basename (`Links.pre_move_candidate_sets/3`).
  `moves` are `{kind, id, old_path}`. Returns `{targets, gone}`; `gone`
  are the ids with no live row (deleted, or renamed and deleted).

  A target renamed to another basename after the move (rare) builds alone,
  since its `collision?` reads the NEW basename.
  """
  @spec build_folder_targets(map(), map(), [{:note | :attachment, binary(), String.t()}]) ::
          {[map()], [binary()]}
  def build_folder_targets(user, vault, moves) do
    moves =
      Enum.map(moves, fn {kind, id, old_path} -> %{kind: kind, id: id, old_path: old_path} end)

    current =
      moves
      |> Enum.group_by(& &1.kind, & &1.id)
      |> Enum.reduce(%{}, fn {kind, ids}, acc ->
        Map.merge(acc, current_paths(user, vault, kind, ids))
      end)

    {live, gone} = Enum.split_with(moves, &Map.has_key?(current, &1.id))

    {same, renamed} =
      Enum.split_with(live, fn m ->
        Links.basename_key(m.old_path) == Links.basename_key(current[m.id])
      end)

    sets = Links.pre_move_candidate_sets(user, vault, same)
    filter_key = Crypto.filter_key!(user)

    batched =
      Enum.map(same, fn m ->
        hmac = Crypto.hmac_field(filter_key, Links.basename_key(m.old_path))
        %{live: live_count, candidates: index} = Map.fetch!(sets, hmac)

        %{
          kind: m.kind,
          id: m.id,
          old_path: m.old_path,
          new_path: current[m.id],
          old_basename_hmac: hmac,
          collision?: live_count > 1,
          candidate_index: index
        }
      end)

    alone =
      Enum.flat_map(renamed, fn m ->
        case build_target(user, vault, m.kind, m.id, m.old_path) do
          {:ok, t} -> [t]
          {:error, :target_gone} -> []
        end
      end)

    {batched ++ alone, Enum.map(gone, & &1.id)}
  end

  @doc """
  Distinct source-note ids with an edge whose `target_basename_hmac`
  matches the renamed row's OLD basename (or any of a folder rename's OLD
  basenames, given a list). Keyed on the hmac (indexed), which a rename
  never rewrites, so this set is stable.

  Cost per page: per basename, one descent of `note_links_basename_source_idx`
  that starts at `cursor` and stops after `limit` notes, then a merge of those
  short lists. A hub note's page reads its own links, never all that remain.
  One `= ANY` over every basename cannot do that: the index is ordered by
  `source_note_id` only within one basename.
  """
  @spec source_note_ids(map(), map(), binary() | [binary()], binary(), pos_integer()) ::
          [binary()]
  def source_note_ids(user, vault, old_basename_hmacs, cursor, limit) do
    hmacs = List.wrap(old_basename_hmacs)

    page =
      from(l in Engram.Links.NoteLink,
        where:
          l.user_id == ^user.id and l.vault_id == ^vault.id and
            l.target_basename_hmac == parent_as(:basename).hmac and
            l.source_note_id > ^cursor,
        distinct: true,
        select: %{source_note_id: l.source_note_id},
        order_by: [asc: l.source_note_id],
        limit: ^limit
      )

    # Scoped here rather than at the two call sites (`walk/4` and
    # `Workers.RewriteNoteLinks.run/1`) so both are covered by one guard.
    # `note_links` carries FORCE ROW LEVEL SECURITY; unscoped this returned
    # `[]` for a basename that genuinely had referring edges, so the walk
    # rewrote nothing and terminated as though the work were complete.
    Repo.with_tenant!(user.id, fn ->
      Repo.all(
        from(b in fragment("SELECT unnest(?::bytea[]) AS hmac", ^hmacs),
          as: :basename,
          inner_lateral_join: p in subquery(page),
          on: true,
          distinct: true,
          select: p.source_note_id,
          order_by: [asc: p.source_note_id],
          limit: ^limit
        )
      )
    end)
  end

  @doc """
  `{source_note_id, target_basename_hmac, property?, target_key, times}` among
  `source_ids` (one `source_note_ids/5` page) for the basenames in `hmacs`:
  which moved notes each linking note may name, and since when. One probe of
  the source-id index per page.
  """
  @spec linked_basenames(map(), map(), [binary()], [binary()]) ::
          [{binary(), binary(), boolean(), binary() | nil, [DateTime.t()]}]
  def linked_basenames(_user, _vault, [], _hmacs), do: []

  def linked_basenames(user, vault, source_ids, hmacs) do
    version = Links.link_keys_version()

    Repo.with_tenant!(user.id, fn ->
      Repo.all(
        from(l in Engram.Links.NoteLink,
          where:
            l.user_id == ^user.id and l.vault_id == ^vault.id and
              l.source_note_id in ^source_ids and l.target_basename_hmac in ^hmacs,
          group_by: [
            l.source_note_id,
            l.target_basename_hmac,
            selected_as(:property),
            selected_as(:key)
          ],
          select: {
            l.source_note_id,
            l.target_basename_hmac,
            # `PropertyLinks.property?/1`
            selected_as(l.position < 0, :property),
            selected_as(
              fragment(
                "CASE WHEN ? = ? || ?::bytea THEN ? END",
                l.link_keys_stamp,
                l.target_text_nonce,
                ^version,
                l.target_key_hmac
              ),
              :key
            ),
            fragment("array_agg(?)", l.inserted_at)
          }
        )
      )
    end)
  end

  @doc """
  `%{{source_note_id, basename_hmac} => %{spelling => times}}` from
  `linked_basenames/4`: when each of a note's links was first written, from
  which a rename job takes each target's `:older_links` counts.
  """
  @spec older_links([{binary(), binary(), boolean(), binary() | nil, [DateTime.t()]}]) :: map()
  def older_links(linked) do
    Enum.reduce(linked, %{}, fn {id, hmac, property?, key, times}, acc ->
      by_spelling = %{{property?, key} => times}
      Map.update(acc, {id, hmac}, by_spelling, &Map.merge(&1, by_spelling))
    end)
  end

  @doc "Synchronous full walk for a renamed note (spec entry point; the Oban worker chunks the same primitives)."
  @spec rewrite_for_note_rename(map(), map(), binary(), String.t()) ::
          :ok | {:error, :target_gone}
  def rewrite_for_note_rename(user, vault, renamed_note_id, old_path) do
    with {:ok, target} <- build_target(user, vault, :note, renamed_note_id, old_path) do
      walk(user, vault, target, @start_cursor)
    end
  end

  @doc "Attachment variant of `rewrite_for_note_rename/4`."
  @spec rewrite_for_attachment_rename(map(), map(), binary(), String.t()) ::
          :ok | {:error, :target_gone}
  def rewrite_for_attachment_rename(user, vault, attachment_id, old_path) do
    with {:ok, target} <- build_target(user, vault, :attachment, attachment_id, old_path) do
      walk(user, vault, target, @start_cursor)
    end
  end

  defp walk(user, vault, target, cursor) do
    case source_note_ids(user, vault, target.old_basename_hmac, cursor, @walk_batch) do
      [] ->
        :ok

      ids ->
        Enum.each(ids, fn id -> _ = rewrite_source_note(user, vault, id, target) end)
        if length(ids) == @walk_batch, do: walk(user, vault, target, List.last(ids)), else: :ok
    end
  end

  @doc """
  Rewrite one source note toward one target or a list of them (a folder
  rename's moved notes). Loads the canonical doc (snapshot + tail),
  plans every target's edits, authors them as ONE Y-text transaction, and persists the
  delta through the client-update path (live room when one exists, direct
  `CrdtPersistence.update_v1/4` append otherwise). Bounded optimistic
  retry when the tail head advances under a roomless append.

  `opts[:before_persist]` — test seam, a 0-arity fun run between edit
  authoring and the roomless head re-check.
  """
  @spec rewrite_source_note(map(), map(), binary(), map() | [map()], keyword()) ::
          {:ok, :rewritten | :noop | :skipped} | {:error, term()}
  def rewrite_source_note(user, vault, source_note_id, target, opts \\ []) do
    before_persist = Keyword.get(opts, :before_persist, fn -> :ok end)
    attempt(user, vault, source_note_id, target, before_persist, 1)
  end

  defp attempt(user, vault, source_note_id, target, before_persist, n) do
    case load_doc(user, source_note_id) do
      :skip ->
        {:ok, :skipped}

      {:error, reason} ->
        {:error, reason}

      {:legacy, note, content} ->
        rewrite_legacy(user, vault, note, content, target)

      {:loaded, note, doc, head} ->
        case plan_doc(user, vault, note, doc, target) do
          {[], _apply} ->
            {:ok, :noop}

          {edits, apply_fun} ->
            sv_before = Yex.encode_state_vector!(doc)
            :ok = apply_fun.()
            delta = Yex.encode_state_as_update!(doc, sv_before)
            _ = before_persist.()

            rt = %{
              target: target,
              before_persist: before_persist,
              n: n,
              opts: respellings(edits)
            }

            persist(user, vault, note, doc, delta, head, rt)
        end
    end
  end

  # `{edits, apply}`: what changes in `note`'s doc, and the write that does it.
  defp plan_doc(user, vault, note, doc, target) do
    body = CrdtBridge.body_of(doc)

    case CrdtBridge.shape(note.path) do
      :text ->
        links = doc |> CrdtBridge.properties_of() |> PropertyLinks.occurrences()
        full_text = CrdtBridge.project_doc(doc)
        {properties, text} = plan_text(user, vault, links, full_text, body, target)

        {properties ++ text,
         fn ->
           :ok = apply_properties!(doc, properties)
           apply_edits!(doc, body, text)
         end}

      :canvas ->
        cards = plan_cards(user, vault, CanvasCodec.nodes(doc), target)
        text = plan_json(user, vault, body, target)

        {cards ++ text,
         fn ->
           :ok = apply_cards!(doc, cards)
           apply_edits!(doc, body, text)
         end}
    end
  end

  defp plan_cards(user, vault, cards, target),
    do: plan_links(user, vault, CanvasLinks.occurrences(cards), target)

  # Links in canvas JSON that is only text: a board the server's first canvas
  # writes left in the doc's Y.Text (`CanvasHeal`), or one that is not valid
  # canvas JSON. Edited where it stands, escaped so the JSON stays valid. File
  # cards are not links to the markdown parser and stay.
  defp plan_json(_user, _vault, "", _target), do: []

  defp plan_json(user, vault, json, target) do
    user
    |> plan_edits(vault, json, json, target)
    |> Enum.map(&Map.update!(&1, :new, fn new -> json_escape(new) end))
  end

  defp json_escape(text), do: text |> Engram.Json.encode!() |> String.slice(1..-2//1)

  defp apply_properties!(doc, edits),
    do: CrdtBridge.put_properties(doc, "link_rewrite", PropertyLinks.splice(edits))

  defp apply_cards!(_doc, []), do: :ok

  defp apply_cards!(doc, edits) do
    sets =
      for {{id, key, base, text}, in_field} <- Enum.group_by(edits, & &1.field) do
        moved = Enum.map(in_field, &Map.update!(&1, :rel_start, fn start -> start - base end))
        {id, key, splice(text, moved)}
      end

    CanvasCodec.put_fields(doc, "link_rewrite", sets)
  end

  # Snapshot + tail — bind/3's recipe, same as Notes.maybe_merge_crdt/4 and
  # Workers.CheckpointNote.rebuild_detached/3. `head` is {tail row count,
  # max inserted_at} captured in the SAME tenant transaction as the replay.
  #
  # A random client id per rewrite, NOT the note's server id
  # (`CrdtBridge.doc_from_state/2`): the rewrite appends its delta to the
  # TAIL, fenced only by the tail head, never by the snapshot's seq and nonce.
  # Under the server id it would mint at the snapshot's clock while a REST
  # write, which loads the same snapshot, mints the same ids: whichever
  # reached a doc second would be dropped as a duplicate. The id is a low one,
  # so that a person editing the same card or property wins.
  #
  # The note comes back with its type path (`Notes.type_path/2`) as `:path`.
  defp load_doc(user, note_id) do
    {:ok, result} =
      Repo.with_tenant(user.id, fn ->
        case NoteBody.get(note_id) do
          nil ->
            :skip

          %Note{deleted_at: deleted_at} when deleted_at != nil ->
            :skip

          %Note{} = note ->
            note = %{note | path: Notes.type_path(user, note)}
            doc = CrdtBridge.yielding_doc()

            case Crypto.decrypt_crdt_state(note, user) do
              {:error, reason} ->
                {:error, reason}

              {:ok, snapshot} ->
                if is_binary(snapshot), do: :ok = Yex.apply_update(doc, snapshot)
                applied = CrdtPersistence.replay_tail(doc, user, note_id, note.vault_id)
                head = tail_head(note_id, note.vault_id)

                if is_nil(snapshot) and applied == [] and CrdtBridge.project_doc(doc) == "" do
                  case Crypto.maybe_decrypt_note_fields(note, user) do
                    {:ok, decrypted} -> {:legacy, note, decrypted.content || ""}
                    {:error, reason} -> {:error, reason}
                  end
                else
                  {:loaded, note, doc, head}
                end
            end
        end
      end)

    result
  rescue
    e in Crypto.DekUnavailableError -> {:error, e.reason}
  end

  # Runs inside the caller's Repo.with_tenant (crdt_update_log is RLS-scoped).
  defp tail_head(note_id, vault_id) do
    Repo.one(
      from(l in CrdtUpdateLog,
        where: l.note_id == ^note_id and l.vault_id == ^vault_id,
        select: {count(l.id), max(l.inserted_at)}
      )
    )
  end

  @doc false
  @spec apply_edits!(Yex.Doc.t(), String.t(), [map()]) :: :ok
  def apply_edits!(doc, body, edits) do
    text = Yex.Doc.get_text(doc, CrdtBridge.text_name())

    edits = Enum.sort_by(edits, & &1.rel_start)

    # Every edit's start and end in UTF-16 units, from one pass over the
    # body (was a conversion of the whole prefix per edit). Applied last to
    # first, so an edit never moves the offsets of the ones still to come.
    spans =
      body
      |> Native.utf16_offsets(Enum.flat_map(edits, &[&1.rel_start, &1.rel_start + &1.len]))
      |> Enum.chunk_every(2)
      |> Enum.zip(edits)
      |> Enum.reverse()

    Yex.Doc.transaction(doc, "link_rewrite", fn ->
      Enum.each(spans, fn {[off, stop], e} ->
        Yex.Text.delete(text, off, stop - off)
        Yex.Text.insert(text, off, e.new)
      end)
    end)

    :ok
  end

  defp persist(user, vault, note, doc, delta, head_at_load, rt) do
    case CrdtRegistry.lookup(note.id) do
      nil ->
        persist_roomless(user, vault, note, doc, delta, head_at_load, rt)

      room ->
        # The room owns the doc and serializes writes; its update_v1 hook
        # appends the delta to the tail-log, broadcasts the frame to every
        # observer, and fans out — the client-update path, verbatim.
        #
        # The delta is of the lineage `doc` was loaded at. A room of another
        # generation (a compaction committed between the load and here) must
        # not take it, checked inside the room atomically with the apply
        # (`CrdtGeneration`); the rewrite is retried on a fresh load.
        case CrdtGeneration.fenced_apply(
               &room_apply(room, note.id, &1),
               generation_of(note),
               &Yex.apply_update(&1, delta)
             ) do
          :lineage_moved ->
            retry_or(user, vault, note.id, rt, {:error, :lineage_moved})

          {:applied, _} ->
            finish(user, vault, note, doc, rt.opts)

          {:error, :room_gone} ->
            # The room died between lookup and this call — no room ever held
            # the delta, so it was NOT persisted. Falling through to the
            # roomless path is safe: the delta was authored against `doc`
            # (still the same object), and persist_roomless/7 re-checks the
            # tail head before its own append.
            persist_roomless(user, vault, note, doc, delta, head_at_load, rt)

          {:error, {:room_raised, _}} = err ->
            # The apply raised INSIDE a live room (logged by CrdtRoom). The
            # delta did not land, and the room still owns the doc, so a
            # roomless write next to it would fork the note. Report failure:
            # note_links stay as they were rather than claim a rewrite.
            err
        end
    end
  end

  defp persist_roomless(user, vault, note, doc, delta, head_at_load, rt) do
    head_now = Repo.with_tenant!(user.id, fn -> tail_head(note.id, note.vault_id) end)

    if head_now == head_at_load,
      do: append_roomless(user, vault, note, doc, delta, rt),
      else: retry_or(user, vault, note.id, rt, {:error, :head_advanced})
  end

  defp append_roomless(user, vault, note, doc, delta, rt) do
    # Direct call on the documented bare-state-map path: encrypted tail-log
    # append + crdt_head invalidation + FanoutPacer broadcast. `generation`:
    # the lineage `doc` was loaded at, which the append fences on
    # (`CrdtPersistence`). A refused append (a compaction committed since the
    # load, or an encrypt failure) left nothing durable: retry on a fresh
    # load, never report it as a rewrite.
    failures = CrdtPersistence.append_failures()

    _ =
      CrdtPersistence.update_v1(
        %{
          user_id: user.id,
          vault_id: vault.id,
          note_id: note.id,
          generation: generation_of(note)
        },
        delta,
        nil,
        doc
      )

    if CrdtPersistence.append_failures() == failures do
      # Roomless append leaves notes.content unmaterialized; the deduped
      # checkpoint worker owns materialization (never a snapshot write here).
      _ =
        Enqueue.enqueue(
          Engram.Workers.CheckpointNote.new(%{
            user_id: user.id,
            vault_id: vault.id,
            note_id: note.id
          }),
          "crdt_checkpoint"
        )

      finish(user, vault, note, doc, rt.opts)
    else
      retry_or(user, vault, note.id, rt, {:error, :append_refused})
    end
  end

  defp retry_or(user, vault, note_id, rt, error) do
    if rt.n < @max_persist_attempts,
      do: attempt(user, vault, note_id, rt.target, rt.before_persist, rt.n + 1),
      else: error
  end

  defp generation_of(%Note{crdt_generation: gen}) when is_integer(gen), do: gen
  defp generation_of(_note), do: 0

  defp finish(user, vault, note, doc, opts) do
    :ok = Engram.Notes.WriteMetric.count("link_rewrite")
    parsed = doc |> CrdtBridge.project(note.path) |> CanvasLinks.extract(note.path)
    :ok = Links.replace_links(user, vault, note.id, parsed, opts)

    # The path the note is SHOWN at: under a folder moved without a cascade
    # (S5) its stored path is the old one, and a plugin handed that path
    # re-maps the id to it and moves the file back (`discoverAnnouncedNote`).
    _ =
      case shown_path(user, note) do
        path when is_binary(path) -> CrdtDeliver.announce_ready(user.id, vault.id, path, note.id)
        _ -> :ok
      end

    {:ok, :rewritten}
  end

  # Legacy/pre-CRDT row: no Y-text to edit positionally. Route the spliced
  # plaintext through the established non-CRDT-origin write path
  # (upsert_note = convergent diff-merge + broadcast + deliver-out) — a
  # diff-based write, not a snapshot clobber.
  defp rewrite_legacy(user, vault, note, content, target) do
    case plan_legacy(user, vault, note, content, target) do
      {[], _apply} ->
        {:ok, :noop}

      {edits, apply_fun} ->
        new_text = apply_fun.()

        # By its shown path: a write at a moved note's stored (old) path
        # would create a second note there (S5).
        with path when is_binary(path) <- shown_path(user, note),
             {:ok, _updated} <-
               Notes.upsert_note(user, vault, %{"path" => path, "content" => new_text},
                 actor: "link_rewrite",
                 # Splices links into the user's stored bytes: an opaque
                 # (unparseable) canvas keeps them, never refused (#2295).
                 keep_opaque_canvas: match?({:error, _}, CanvasCodec.validate(content))
               ) do
          parsed = CanvasLinks.extract(new_text, note.path)
          :ok = Links.replace_links(user, vault, note.id, parsed, respellings(edits))
          {:ok, :rewritten}
        else
          nil -> {:error, :path_undecryptable}
          {:error, :version_conflict, _existing} -> {:error, :version_conflict}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # `{edits, apply}`, `apply` giving the note's new text. A valid canvas goes
  # through a scratch doc, so its cards are found and changed as on a live one.
  defp plan_legacy(user, vault, note, content, target) do
    scratch = CrdtBridge.new_doc()

    with :canvas <- CrdtBridge.shape(note.path),
         :ok <- CanvasCodec.seed_into(scratch, content) do
      edits = plan_cards(user, vault, CanvasCodec.nodes(scratch), target)

      {edits,
       fn ->
         :ok = apply_cards!(scratch, edits)
         CanvasCodec.project(scratch)
       end}
    else
      :text ->
        plan_legacy_text(user, vault, scratch, content, target)

      :error ->
        edits = plan_json(user, vault, content, target)
        {edits, fn -> splice(content, edits) end}
    end
  end

  # The body is spliced where it stands. With links in its properties, the note
  # goes through the scratch doc, as a valid canvas does.
  defp plan_legacy_text(user, vault, scratch, content, target) do
    if PropertyLinks.of_text(content) == [] do
      edits = plan_edits(user, vault, content, content, target)
      {edits, fn -> splice(content, edits) end}
    else
      :ok = CrdtBridge.ingest_plaintext(scratch, Helpers.scrub_utf8(content, :write))
      {edits, apply_fun} = plan_doc(user, vault, %{path: nil}, scratch, target)

      {edits,
       fn ->
         :ok = apply_fun.()
         CrdtBridge.project_doc(scratch)
       end}
    end
  end

  # `load_doc/2` put the type path on the row, which is not where it is shown.
  defp shown_path(user, note), do: Location.shown_path(user, %{note | path: nil})

  # Guarded room call. UNLIKE CrdtDeliver.room_apply/3 (which pushes a
  # broadcast AFTER a write already committed to the row — a dead room there
  # only drops a notification), this call to SharedDoc.update_doc/2 IS the
  # write: it's the only place the delta gets appended to the tail-log. A
  # room can die between CrdtRegistry.lookup/1 and this call (auto-exit on
  # last observer disconnect, deploy shutdown, a crash) or the call can time
  # out — every one of those means the delta was NOT persisted, so every
  # exit reason here returns `{:error, :room_gone}` and the caller falls
  # through to a fresh roomless attempt. Silently swallowing and reporting
  # success would durably desync note_links from the doc (see #1231 review).
  # A fun that RAISES inside the room returns `{:error, {:room_raised, _}}`
  # (y_ex >= 0.13 no longer crashes the room for it), which the caller fails on.
  defp room_apply(room, note_id, fun) do
    CrdtRoom.update_doc(room, fun, metadata: [note_id: note_id])
  catch
    :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] ->
      {:error, :room_gone}

    :exit, reason ->
      Logger.error(
        "link rewrite room push exited",
        Metadata.with_category(:error, :sync,
          note_id: note_id,
          reason: Metadata.safe_exit_reason(reason)
        )
      )

      {:error, :room_gone}
  end
end
