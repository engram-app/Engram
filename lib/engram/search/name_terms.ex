defmodule Engram.Search.NameTerms do
  @moduledoc """
  The Postgres title and folder-name recall leg of search (O(1) folder rename
  plan, stage S1; Engram#2523 section 3.6).

  From R3a on, a rename writes nothing to Qdrant, so a renamed note's vectors
  keep its OLD filename and folder words until its next edit. This leg is how
  search still finds a note by its NEW name: a per-token posting table,
  `name_terms`, of note titles and filenames (`ref_kind` 0) and folder names
  (`ref_kind` 1). A row's `dim` is the keyword leg's sparse dimension
  (`Engram.KeywordIndex.QdrantSparse.dim/2`, HMAC under the user's DEK
  filter key) of one token of `Engram.KeywordIndex.Tokenizer` (English stems
  on both sides), folded to a signed int4. No plaintext token is stored.

  ## Writers

  Shared hooks every writer goes through (all Postgres only):

    * `on_note_written/2`: the index pass (`Engram.Indexing.run_in_commit`,
      under a savepoint; covers web and MCP creates and H1 title edits), note
      rename and move (`Notes.rename_note/5`, after its commit) and CRDT
      rename-as-move (`Notes.genesis_crdt_note/5`; a create gets its terms
      from its index pass, so it still writes its row once);
    * `put_folders/3`: folder create, revive and rename (`Engram.Folders.Rows`);
    * `on_note_deleted/2` (`Engram.Workers.DeleteNoteIndex`, every soft
      delete) and `on_folders_deleted/1` (`Folders.Rows` delete and merge
      retire): a deleted ref's rows go and its stamp is cleared, so a
      restore reads as stale and is rewritten;
    * DEK rotation (`resync/4`) and the self-heal (`heal_window/3`, the
      backfill chain `Engram.Workers.BackfillNameTerms` and
      `Engram.Bookkeeping.Drain`, which also sweeps orphans,
      `sweep_orphans/2`).

  A note's terms are the tokens of its title (frontmatter, else first H1,
  else filename) and of its filename stem; a folder's, the tokens of its own
  segment. At most #{32} distinct dims per ref, in token order.

  ## Self-heal

  Every write stamps its ref with `<<version>> <> hmac`: `notes.basename_hmac`
  or `folders.name_hmac`, the key of the name the terms were computed from,
  compare-and-set against the row (a stale or rotated key writes nothing). A
  writer that renames without rewriting the terms (the previous release, a
  rolling deploy, a rollback) leaves the stamp behind the hmac, and the
  partial indexes `notes_name_terms_stale` / `folders_name_terms_stale` hold
  exactly those rows: the backfill chain heals them, the drain heals what an
  older node writes after the ledger closed. A folder rename leaves its
  child notes' basenames, and so their stamps, alone. A name that never
  decrypts, or whose owner's key can never load (`Crypto.key_outcome/1`), is
  stamped `<<0>> <> hmac` and leaves the index; a transient key failure
  leaves the ref stale, so the next walk or the drain retries it. A user
  stuck on `:later` is retried by the drain every tick within its caps, so
  a key that is truly broken but reports `:invalid_wrapping` shows as a
  steady rate of `engram_prom_ex_search_name_terms_deferred_total`
  (`[:engram, :name_terms, :deferred]`, exported by `Engram.PromEx.Search`;
  alerted by engram-infra #1808).

  Accepted (ranking only): a previous-release content edit that changes only
  the H1 title keeps the old title terms until this release's next index
  pass (Qdrant holds the new title); two concurrent index passes of one note
  with different titles can leave the union of both term sets.

  ## Search

  `leg/6` is the seam `Engram.Search` gathers its legs through (keyword and
  hybrid; `:vector` never gets it). On unless the `name_terms_search`
  override is false, from the first rename after deploy: not gated on the
  backfill, since a ref without terms is simply not found by this leg.

  Match gate: the query's stopwords are dropped (`Engram.KeywordIndex.Stopwords`)
  and a note or folder counts only when its own name terms hold EVERY
  remaining query word, by its raw form or its stem (a contraction with or
  without its apostrophe fragment; `query_terms/2`). A query of only
  stopwords gets only the exact-filename probe. Ranking names by how many query words they
  share instead let a name that shares "to" and "the" tie the best content
  hit (the R10.1 eval: NDCG@10 0.84 of baseline; gated, 0.997). Its
  notes are narrowed to the search's filters first (`Search.in_scope/3`),
  then fused into the Qdrant candidates by weighted RRF (`Engram.Search.Fusion`,
  k = 2) as two lists. The NAME list (exact-filename notes first,
  `HMAC(basename_key(query))`, one probe on the `basename_hmac` index, then
  notes by matching title terms) weighs 1.0 of a Qdrant leg. The FOLDER list
  (notes anywhere under matching folders) weighs 0.5, and at most 5 page
  slots go to notes found only through a folder, so a folder-name word
  ("projects" with a "Projects" folder) never floods a page and a content
  match still ranks above them. Weights and slots are service overrides
  (`weights/0`) for the search-quality eval. Each note stands for its first
  chunk's point, so every later step (hydrate, rerank, MMR) is the existing
  one. B2's re-rank can replace `fuse/3`.

  ## Cost per operation

    * note rename: read at most 32 term rows, delete plus insert at most 32,
      one stamp write; only that note's rows. A move keeps the basename, so
      it writes nothing.
    * folder create or rename: the same for that folder's rows only. Child
      notes and descendant folders are not touched.
    * note or folder delete: delete at most 32 rows, one stamp write.
    * index pass: the read; writes only when the title's terms changed.
    * search, constant in vault size and in notes per folder:
      - per kind (notes, folders: separate budgets), the rarest of at most
        #{16} query words (at most #{4} dims each, #{32} in all) by bounded
        counts (at most #{32} x #{2_000} index entries), then at most
        #{2_000} postings per dim of that word (at most #{4}) scanned newest
        first (a backward `name_terms_pkey` read), each one primary-key
        probe of its ref plus at most #{32} `name_terms_pkey` probes for the
        words, stopping at #{500} matches (dead rows never fill the budget;
        past #{2_000} dead rows on the rarest word a live ref can be missed,
        counted as `scan_capped`, until the delete hooks or the orphan sweep
        remove them);
      - one exact-name probe;
      - folders: at most #{200} descendant folders, at most #{32} levels, one
        query per level; then at most #{50} notes per folder, cut to #{50};
      - one first-chunk probe (LIMIT 1) per note, at most #{3 * 50} notes;
      - one bounded filter resolve for a filtered search.
    * DEK rotation: one rewrite of the user's rows, O(notes + folders),
      Postgres only, no Voyage call.

  ## What it reveals

  Per user only (the dims are keyed by that user's DEK): to a reader of the
  database, which of that user's titles and folder names share a word, and
  how many words each has. No cross-user dictionary. A u32 collision is a
  ranking-only false positive.
  """

  import Ecto.Query

  alias Engram.Crypto
  alias Engram.Folders.Folder
  alias Engram.Folders.Rows
  alias Engram.Indexing.ChunkRows
  alias Engram.KeywordIndex.QdrantSparse
  alias Engram.KeywordIndex.Stopwords
  alias Engram.KeywordIndex.Tokenizer
  alias Engram.Links
  alias Engram.Logger.Metadata
  alias Engram.Notes.Note
  alias Engram.Repo
  alias Engram.Search.Fusion

  require Logger

  defmodule Row do
    @moduledoc "One `name_terms` posting (see `Engram.Search.NameTerms`)."
    use Ecto.Schema

    @primary_key false
    schema "name_terms" do
      field :vault_id, Ecto.UUID
      field :dim, :integer
      field :ref_kind, :integer
      field :ref_id, Ecto.UUID
      field :user_id, Ecto.UUID
    end
  end

  @version 1
  @max_terms 32
  @max_query_terms 16
  @max_word_forms 4
  @max_query_dims 32
  @postings 500
  @k 50
  @scan_cap 2_000
  @orphan_rows 4_000
  @max_folders 200
  @max_depth 32
  @rrf_k 2
  @title_weight_pct 100
  @folder_weight_pct 50
  @folder_slots 5
  @lang :en
  @note 0
  @folder 1

  @doc "The stamp version: bump it (and the stale indexes' text) to rewrite every ref."
  def version, do: @version

  @doc "Most term rows one ref holds."
  def max_terms, do: @max_terms

  @doc "Most postings the leg reads per query term."
  def postings, do: @postings

  # ---- terms ----------------------------------------------------------------

  @doc """
  The distinct dims of `texts`' tokens under `filter_key`, in token order,
  at most `cap`: the keyword leg's tokenizer and HMAC.
  """
  @spec dims([String.t() | nil], binary(), pos_integer()) :: [integer()]
  def dims(texts, filter_key, cap \\ @max_terms) do
    texts
    |> Enum.flat_map(&Tokenizer.tokens(&1 || "", @lang))
    |> Enum.uniq()
    |> Enum.map(&signed(QdrantSparse.dim(filter_key, &1)))
    |> Enum.uniq()
    |> Enum.take(cap)
  end

  @apostrophes ["'", "\u2019"]

  @doc """
  The query's required terms for the match gate, one group per query word
  (at most #{16} groups of at most #{4} dims, at most #{32} dims in all;
  later words past the total are dropped, before any SQL): a ref matches a
  group when it holds ANY of its dims.
  Stopwords are dropped (`Stopwords.drop/1`). A word's group is its raw
  and stem dims, so "plans" finds "Plan" and "notes" finds "note", while
  "2" still never matches "3". A contraction's group adds the word with
  its apostrophe removed and leaves out what the split cuts off (the
  `Stopwords.contraction_fragments/0` and any one-letter piece): "Alex's"
  finds "Alex" and "Alex's", "don't" finds "Dont", "o'clock" never
  matches a lone "o". [] when only stopwords are left.
  """
  @spec query_terms(String.t(), binary()) :: [[integer()]]
  def query_terms(query, fk) do
    query
    |> String.split()
    |> Enum.flat_map(&word_texts/1)
    |> Enum.map(&dims(&1, fk, @max_word_forms))
    |> Enum.reject(&(&1 == []))
    |> Enum.uniq()
    |> Enum.take(@max_query_terms)
    |> within_dims(@max_query_dims)
  end

  # Whole groups while their dims total at most `max`; the rest are dropped.
  defp within_dims(groups, max) do
    groups
    |> Enum.reduce_while({[], 0}, fn g, {acc, n} ->
      if n + length(g) > max, do: {:halt, {acc, n}}, else: {:cont, {[g | acc], n + length(g)}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # The texts of each required group a whitespace-separated word gives.
  defp word_texts(word) do
    if String.contains?(word, @apostrophes) do
      kept =
        word
        |> Tokenizer.tokens(nil)
        |> Enum.reject(&(String.length(&1) == 1 or &1 in Stopwords.contraction_fragments()))
        |> Enum.join(" ")
        |> Stopwords.drop()

      if kept == "", do: [], else: [[kept, String.replace(word, @apostrophes, "")]]
    else
      for token <- String.split(Stopwords.drop(word)), do: [token]
    end
  end

  defp signed(u32) do
    <<s::signed-32>> = <<u32::unsigned-32>>
    s
  end

  defp note_texts(path, title), do: [title, path |> Path.basename() |> Path.rootname()]

  # ---- writers --------------------------------------------------------------

  @doc """
  The single post-write hook of every note writer (index pass, rename, move,
  CRDT rename-as-move): rewrites the note's terms from its decrypted
  `path` and `title`. Inside a caller's transaction (the index pass commit)
  it runs under a savepoint, so a failure here rolls back only its own
  statements. Never fails the caller's write: any error is logged, and the
  stale stamp leaves the note to the self-heal.
  """
  @spec on_note_written(map() | Ecto.UUID.t(), map()) :: :ok
  def on_note_written(_user, %{kind: kind}) when kind not in [nil, "note"], do: :ok

  def on_note_written(user, %{id: id, path: path} = note) when is_binary(path) do
    with %{} = user <- load_user(user),
         {:ok, fk} <- Crypto.dek_filter_key(user) do
      ref = {id, note.vault_id, dims(note_texts(path, Map.get(note, :title)), fk), hmac(fk, path)}
      write = fn -> put(Repo, user.id, @note, [ref]) end
      # A caller's transaction (the index pass) gets a savepoint; on its
      # own the write is its own transaction, so it needs none.
      write = if Repo.in_transaction?(), do: fn -> savepoint(write) end, else: write
      Repo.with_tenant!(user.id, write)
    end

    :ok
  rescue
    e -> write_failed(e)
  end

  def on_note_written(_user, _note), do: :ok

  # In a caller's transaction, a failed statement aborts it: isolate ours.
  defp savepoint(fun) do
    _ = Repo.query!("SAVEPOINT s1_terms")

    try do
      result = fun.()
      _ = Repo.query!("RELEASE SAVEPOINT s1_terms")
      result
    rescue
      e ->
        _ = Repo.query!("ROLLBACK TO SAVEPOINT s1_terms")
        reraise e, __STACKTRACE__
    end
  end

  @doc """
  The folder writers' hook (`Engram.Folders.Rows` create and rename):
  `refs` are `{id, vault_id, segment}` of folder rows whose name was just
  written under `fk`. Runs in the caller's tenant transaction.
  """
  @spec put_folders(Ecto.UUID.t(), binary(), [{Ecto.UUID.t(), Ecto.UUID.t(), String.t()}]) :: :ok
  def put_folders(_user_id, _fk, []), do: :ok

  def put_folders(user_id, fk, refs) do
    put(
      Repo,
      user_id,
      @folder,
      for(
        {id, vault_id, segment} <- refs,
        do: {id, vault_id, dims([segment], fk), name_hmac(fk, segment)}
      )
    )
  end

  @doc """
  The shared delete hook of notes (`Engram.Workers.DeleteNoteIndex`, which
  every soft delete, trash and folder-delete cascade enqueues): the note's
  rows go, and its stamp is cleared so a restore reads as stale and the
  drain rewrites it. Postgres only, idempotent.
  """
  @spec on_note_deleted(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok
  def on_note_deleted(user_id, note_id) do
    Repo.with_tenant!(user_id, fn -> forget(Repo, Note, @note, [note_id]) end)
  end

  @doc "`on_note_deleted/2` for folder rows (`Folders.Rows` delete and merge retire), in the caller's tenant."
  @spec on_folders_deleted([Ecto.UUID.t()]) :: :ok
  def on_folders_deleted([]), do: :ok
  def on_folders_deleted(ids), do: forget(Repo, Folder, @folder, ids)

  # The refs' rows first (`FOR UPDATE`, id order), as every writer of their
  # terms (`put/5`): a delete that took the term rows and then waited on a
  # ref's row crossed a heal holding that row and writing those terms (#2773).
  defp forget(repo, schema, kind, ids) do
    :ok = lock_refs(repo, schema, ids)
    repo.delete_all(from(r in Row, where: r.ref_id in ^ids and r.ref_kind == ^kind))

    # Whatever the row's state: a restore racing the delete leaves a LIVE
    # ref with no rows, which a cleared stamp makes stale, so the drain
    # rewrites it.
    repo.update_all(
      from(r in schema, where: r.id in ^ids and not is_nil(r.name_terms_stamp)),
      set: [name_terms_stamp: nil]
    )

    :ok
  end

  @doc """
  One page of the orphan sweep (`Engram.Bookkeeping.Drain`): the refs of the
  next #{4_000} rows after `after_id` (on `name_terms_ref`), and the rows of those whose
  note or folder is gone or deleted are removed (a purge or an older
  release's delete that skipped `on_note_deleted/2`). `{rows_read, last_ref |
  nil, removed}`. `repo` is the scope's. A backstop: the delete hooks are
  primary. One page a drain tick (15 min) cycles a ~70k-ref fleet's ~400k
  rows in about a day.
  """
  @spec sweep_orphans(module(), Ecto.UUID.t() | nil) ::
          {non_neg_integer(), Ecto.UUID.t() | nil, non_neg_integer()}
  def sweep_orphans(repo, after_id) do
    rows = after_id |> orphan_page_query() |> repo.all()
    refs = Enum.uniq(rows)

    live =
      MapSet.new(
        live_ids(repo, Note, for({id, @note} <- refs, do: id)) ++
          live_ids(repo, Folder, for({id, @folder} <- refs, do: id))
      )

    dead = for {id, _} <- refs, not MapSet.member?(live, id), do: id

    {removed, _} =
      if dead == [],
        do: {0, nil},
        else: repo.delete_all(from(r in Row, where: r.ref_id in ^dead))

    {length(rows), refs |> List.last() |> then(&(&1 && elem(&1, 0))), removed}
  end

  @doc "Rows one orphan-sweep page reads (`sweep_orphans/2`)."
  def orphan_page_rows, do: @orphan_rows

  @doc false
  # The next `@orphan_rows` rows after `after_id` in `name_terms_ref` order:
  # a bounded range read (no DISTINCT, which the planner may hash over the
  # whole table); deduped in Elixir. A ref cut at the page end is still
  # judged whole (its rows are deleted by ref id) and the next page starts
  # after it.
  def orphan_page_query(after_id) do
    from(r in Row, order_by: r.ref_id, limit: ^@orphan_rows, select: {r.ref_id, r.ref_kind})
    |> then(fn q -> if after_id, do: where(q, [r], r.ref_id > ^after_id), else: q end)
  end

  defp live_ids(_repo, _schema, []), do: []

  defp live_ids(repo, Note, ids),
    do:
      repo.all(
        from(n in Note,
          where: n.id in ^ids and n.kind == "note" and is_nil(n.deleted_at),
          select: n.id
        )
      )

  defp live_ids(repo, Folder, ids),
    do: repo.all(from(f in Folder, where: f.id in ^ids and is_nil(f.deleted_at), select: f.id))

  @doc "`put_folders/3` for rows this transaction just inserted with `stamp/1` set: the terms only."
  @spec put_folders(Ecto.UUID.t(), binary(), [{Ecto.UUID.t(), Ecto.UUID.t(), String.t()}], :new) ::
          :ok
  def put_folders(user_id, fk, refs, :new) do
    pairs = for {id, v, segment} <- refs, d <- dims([segment], fk), do: {id, v, d}
    add(Repo, user_id, @folder, pairs)
    :ok
  end

  defp hmac(fk, path), do: Crypto.hmac_field(fk, Links.basename_key(path))
  defp name_hmac(fk, segment), do: Folder.name_hmac(fk, segment)

  defp load_user(%Engram.Accounts.User{} = user), do: user

  defp load_user(user_id) when is_binary(user_id),
    do: Repo.get(Engram.Accounts.User, user_id)

  defp write_failed(e) do
    Logger.warning(
      "name_terms write failed; the self-heal rewrites it",
      Metadata.with_category(:warning, :search, reason: Metadata.safe_reason(e))
    )

    :ok
  end

  # `refs`: `{ref_id, vault_id, dims, hmac}`. Only the refs whose row still
  # carries `hmac` (the key and name the dims were computed from) are
  # written: a renamed-since or rotated-since row is the self-heal's. Reads
  # the refs' rows, deletes and inserts the difference, stamps what moved.
  #
  # Lock order (#2773): the refs' `notes` / `folders` rows, in id order,
  # BEFORE any of their `name_terms` rows, the order the index pass already
  # holds (`ChunkRows`: the note first). A heal that wrote the terms and then
  # stamped the row deadlocked against an index pass holding the note.
  # `lock`: `:wait`, or `:skip` (a background heal passes over a ref a live
  # writer holds; that writer writes its terms, or the next tick heals it).
  # The heal also passes over a ref no longer stale under the lock: a writer
  # committed its terms after the heal's read (a new title keeps the hmac),
  # and the heal's older texts must not replace them under a current stamp.
  defp put(repo, user_id, kind, refs, lock \\ :wait) do
    schema = if kind == @note, do: Note, else: Folder
    current = current_refs(repo, schema, kind, refs, lock)
    refs = Enum.filter(refs, &writable?(&1, current, lock))

    if refs != [] do
      have =
        for {id, v, _, _} <- refs, d <- elem(current[id], 1), into: MapSet.new(), do: {id, v, d}

      want = for {id, v, dims, _} <- refs, d <- dims, into: MapSet.new(), do: {id, v, d}

      drop(repo, kind, MapSet.difference(have, want))
      add(repo, user_id, kind, MapSet.difference(want, have))

      stale = for {id, _, _, h} <- refs, elem(current[id], 0) != stamp(h), do: {id, stamp(h)}
      stamp!(repo, schema, stale)
    end

    :ok
  end

  # %{id => {stamp, existing dims}} for the refs whose row's hmac is the one
  # given: the row check, its row lock and its term rows (at most 32 each, on
  # `name_terms_ref`) in ONE statement.
  defp current_refs(repo, schema, kind, refs, lock) do
    col = hmac_col(schema)

    from(r in schema,
      order_by: r.id,
      join:
        v in fragment(
          "SELECT * FROM unnest(?::uuid[], ?::bytea[]) AS t(id, h)",
          ^Enum.map(refs, &Ecto.UUID.dump!(elem(&1, 0))),
          ^Enum.map(refs, &elem(&1, 3))
        ),
      on: r.id == field(v, :id) and field(r, ^col) == field(v, :h),
      select:
        {r.id, r.name_terms_stamp,
         fragment(
           "ARRAY(SELECT t.dim FROM name_terms t WHERE t.ref_id = ? AND t.ref_kind = ?)",
           r.id,
           ^kind
         )}
    )
    |> lock_rows(lock)
    |> repo.all()
    |> Map.new(fn {id, stamp, dims} -> {id, {stamp, dims}} end)
  end

  defp writable?({id, _, _, h}, current, lock) do
    case current do
      %{^id => {stamp, _}} -> lock == :wait or stamp not in [stamp(h), unreadable_stamp(h)]
      _ -> false
    end
  end

  # The notes' lock is `ChunkRows.lock_notes!/2`, the one every note writer takes.
  defp lock_refs(repo, Note, ids), do: ChunkRows.lock_notes!(ids, repo: repo)

  defp lock_refs(repo, Folder, ids) do
    _ =
      from(f in Folder, where: f.id in ^ids, order_by: f.id, select: f.id)
      |> lock_rows(:wait)
      |> repo.all()

    :ok
  end

  defp lock_rows(query, :wait), do: lock(query, "FOR UPDATE")
  defp lock_rows(query, :skip), do: lock(query, "FOR UPDATE SKIP LOCKED")

  defp hmac_col(Note), do: :basename_hmac
  defp hmac_col(Folder), do: :name_hmac

  @doc """
  The stamp of a ref whose terms are written for the name `hmac`. A folder
  insert sets it on the row (`Folders.Rows`) and writes the terms with
  `put_folders/4` `:new` in the same transaction: one statement, no
  compare-and-set read (the row was just inserted under that hmac).
  """
  def stamp(hmac), do: <<@version>> <> hmac
  defp unreadable_stamp(hmac), do: Engram.Crypto.NameKeys.unreadable(hmac)

  defp drop(repo, kind, pairs) do
    if MapSet.size(pairs) > 0 do
      {ids, dims} =
        pairs |> Enum.map(fn {id, _v, d} -> {Ecto.UUID.dump!(id), d} end) |> Enum.unzip()

      repo.delete_all(
        from(r in Row,
          join:
            v in fragment("SELECT * FROM unnest(?::uuid[], ?::int4[]) AS t(id, dim)", ^ids, ^dims),
          on: r.ref_id == field(v, :id) and r.dim == field(v, :dim) and r.ref_kind == ^kind
        )
      )
    end
  end

  defp add(repo, user_id, kind, pairs) do
    rows =
      for {id, v, d} <- pairs,
          do: %{vault_id: v, dim: d, ref_kind: kind, ref_id: id, user_id: user_id}

    rows
    |> Enum.chunk_every(5_000)
    |> Enum.each(&repo.insert_all(Row, &1, on_conflict: :nothing))
  end

  defp stamp!(_repo, _schema, []), do: :ok

  defp stamp!(repo, schema, stamps) do
    {ids, values} = stamps |> Enum.map(fn {id, s} -> {Ecto.UUID.dump!(id), s} end) |> Enum.unzip()

    repo.update_all(
      from(r in schema,
        join:
          v in fragment("SELECT * FROM unnest(?::uuid[], ?::bytea[]) AS t(id, s)", ^ids, ^values),
        on: r.id == field(v, :id),
        update: [set: [name_terms_stamp: field(v, :s)]]
      ),
      []
    )

    :ok
  end

  # ---- self-heal --------------------------------------------------------------

  @doc """
  One id window of `Note` or `Folder` (`Engram.Backfill.IdWindows`): rewrites
  the terms of every stale live ref in it (the stale-index predicate), each
  under its owner's current key. A row whose owner's key can never load
  (`Crypto.key_outcome/1` `:park`: no user, no DEK, an unreadable wrapped
  blob) is skipped and stamped out of the stale index; on any other key
  failure (a throttle, a timeout, a wrong master key) the rows stay stale
  and uncounted, for the next pass. Returns the rows handled. `ctx.repo`
  is the scope's (maintenance on the fleet).
  """
  @spec heal_window(module(), [Ecto.UUID.t()], map()) :: non_neg_integer()
  def heal_window(schema, ids, %{repo: repo}) do
    schema
    |> stale_rows(repo, ids)
    |> Enum.group_by(& &1.user_id)
    |> Enum.reduce(0, fn {user_id, rows}, fixed ->
      case user_keys(repo, user_id) do
        {:ok, dek, fk} -> fixed + rewrite(repo, schema, user_id, {dek, fk}, rows, :skip)
        {:park, reason} -> fixed + skip(repo, schema, user_id, rows, reason)
        {:later, reason} -> fixed + later(user_id, rows, reason)
      end
    end)
  end

  @doc """
  One user's stale refs of `schema`, at most #{1_000}, read off the stale
  index and healed in the user's tenant: the drain's repair. Returns how many.
  """
  @spec heal_user(module(), Ecto.UUID.t()) :: non_neg_integer()
  def heal_user(schema, user_id) do
    {:ok, fixed} =
      Repo.with_tenant(user_id, fn ->
        ids =
          from(r in stale_query(schema), where: r.user_id == ^user_id, limit: 1_000, select: r.id)
          |> Repo.all()

        if ids == [], do: 0, else: heal_window(schema, ids, %{repo: Repo})
      end)

    fixed
  end

  @doc "The live refs of `schema` whose terms are stale: the stale partial indexes' predicate."
  @spec stale_query(Note | Folder) :: Ecto.Query.t()
  def stale_query(schema),
    do: from(r in schema) |> live(schema) |> stale_only(:stale, hmac_col(schema))

  defp live(query, Note),
    do:
      where(query, [n], n.kind == "note" and is_nil(n.deleted_at) and not is_nil(n.basename_hmac))

  defp live(query, Folder), do: where(query, [f], is_nil(f.deleted_at))

  @doc """
  DEK rotation (`Engram.Crypto.UserDekRotation`, before the flip, after the
  notes and folders sweeps re-keyed `basename_hmac` / `name_hmac`): every
  live ref of the user, rewritten under the NEW key. Postgres only.
  """
  @spec resync(Ecto.UUID.t(), binary(), binary(), module()) :: :ok
  def resync(user_id, new_dek, new_fk, schema) do
    Engram.Backfill.IdWindows.each_batch(user_id, schema, fn ids ->
      rows = stale_rows(schema, Repo, ids, :all)
      _ = rewrite(Repo, schema, user_id, {new_dek, new_fk}, rows, :wait)
      :ok
    end)
  end

  @doc "The stale-index predicate texts, by table (the drain probes and their pin test)."
  def stale_sql(:notes),
    do:
      "kind = 'note' AND deleted_at IS NULL AND basename_hmac IS NOT NULL " <>
        "AND name_terms_stamp IS DISTINCT FROM ('\\x01'::bytea || basename_hmac) " <>
        "AND name_terms_stamp IS DISTINCT FROM ('\\x00'::bytea || basename_hmac)"

  def stale_sql(:folders),
    do:
      "deleted_at IS NULL " <>
        "AND name_terms_stamp IS DISTINCT FROM ('\\x01'::bytea || name_hmac) " <>
        "AND name_terms_stamp IS DISTINCT FROM ('\\x00'::bytea || name_hmac)"

  defp stale_rows(schema, repo, ids, which \\ :stale)

  defp stale_rows(Note, repo, ids, which) do
    from(n in subquery(Engram.Backfill.IdWindows.by_id(Note, ids)),
      where: n.kind == "note" and is_nil(n.deleted_at) and not is_nil(n.basename_hmac),
      select: %{
        id: n.id,
        user_id: n.user_id,
        vault_id: n.vault_id,
        dek_version: n.dek_version,
        hmac: n.basename_hmac,
        path: {n.path_ciphertext, n.path_nonce},
        name: {n.name_ciphertext, n.name_nonce},
        title: {n.title_ciphertext, n.title_nonce}
      }
    )
    |> stale_only(which, :basename_hmac)
    |> repo.all()
  end

  defp stale_rows(Folder, repo, ids, which) do
    from(f in Folder,
      where: f.id in ^ids and is_nil(f.deleted_at),
      select: %{
        id: f.id,
        user_id: f.user_id,
        vault_id: f.vault_id,
        dek_version: f.dek_version,
        hmac: f.name_hmac,
        name: {f.name_ciphertext, f.name_nonce}
      }
    )
    |> stale_only(which, :name_hmac)
    |> repo.all()
  end

  defp stale_only(query, :all, _col), do: query

  defp stale_only(query, :stale, col) do
    where(
      query,
      [r],
      fragment("? IS DISTINCT FROM ('\\x01'::bytea || ?)", r.name_terms_stamp, field(r, ^col)) and
        fragment("? IS DISTINCT FROM ('\\x00'::bytea || ?)", r.name_terms_stamp, field(r, ^col))
    )
  end

  # `Crypto.key_outcome/1` decides: a key that can never load parks the
  # user's rows (stamped out of the stale index); any other failure leaves
  # them stale for the next pass.
  defp user_keys(repo, user_id) do
    with %{} = user <- repo.get(Engram.Accounts.User, user_id),
         {:ok, dek} <- Crypto.get_dek(user) do
      {:ok, dek, Crypto.dek_filter_key_from_bytes(dek)}
    else
      failed -> {Crypto.key_outcome(failed), Crypto.key_reason(failed)}
    end
  end

  # Decrypt, then stamp the unreadable refs out of the stale index and write
  # the readable ones (`put/5`, `lock`: the heal `:skip`s a ref a live writer
  # holds; the DEK rotation `:wait`s, as it must rewrite every ref). The
  # stamps first, so the pass never waits on a row while it holds term rows.
  # Returns the refs handled.
  defp rewrite(_repo, _schema, _user_id, _keys, [], _lock), do: 0

  defp rewrite(repo, schema, user_id, {dek, fk}, rows, lock) do
    {readable, unreadable} =
      rows
      |> Enum.map(&{&1, texts(schema, dek, &1)})
      |> Enum.split_with(fn {_row, texts} -> texts != :error end)

    kind = if schema == Note, do: @note, else: @folder

    # Compare-and-set against the hmac just READ, not one recomputed from
    # the name: a row whose stored hmac disagrees with its name (drift from
    # another writer) is still written and stamped, so it leaves the stale
    # index; a rename since the read changes the hmac and wins.
    refs =
      for {row, texts} <- readable do
        case texts do
          {path, title} -> {row.id, row.vault_id, dims(note_texts(path, title), fk), row.hmac}
          [segment] -> {row.id, row.vault_id, dims([segment], fk), row.hmac}
        end
      end

    skip(repo, schema, user_id, Enum.map(unreadable, &elem(&1, 0)), :undecryptable)
    put(repo, user_id, kind, refs, lock)
    length(rows)
  end

  # Rows that can never be processed (a name that does not decrypt, a user
  # whose key can never load) are stamped `<<0>> <> hmac`: out of the stale index, so the
  # ledger can close, until a writer renames them. Logged and counted
  # (`[:engram, :name_terms, :skipped]`, exported as
  # `engram_prom_ex_search_name_terms_skipped_total`).
  defp skip(_repo, _schema, _user_id, [], _reason), do: 0

  defp skip(repo, schema, user_id, rows, reason) do
    stamp!(repo, schema, for(row <- rows, do: {row.id, unreadable_stamp(row.hmac)}))

    :telemetry.execute([:engram, :name_terms, :skipped], %{count: length(rows)}, %{reason: reason})

    Logger.warning(
      "name_terms: refs skipped",
      Metadata.with_category(:warning, :search,
        user_id: user_id,
        reason_label: reason,
        total_count: length(rows)
      )
    )

    length(rows)
  end

  # A transient key failure: rows untouched (still stale, so the next walk or
  # the drain retries them) and not counted as fixed. Counted
  # (`[:engram, :name_terms, :deferred]`, exported as
  # `engram_prom_ex_search_name_terms_deferred_total`) and logged.
  defp later(user_id, rows, reason) do
    :telemetry.execute([:engram, :name_terms, :deferred], %{count: length(rows)}, %{
      reason: reason
    })

    Logger.warning(
      "name_terms: refs deferred, key did not load",
      Metadata.with_category(:warning, :search,
        user_id: user_id,
        reason_label: reason,
        total_count: length(rows)
      )
    )

    0
  end

  # Note: {path, title}; folder: [segment].
  defp texts(Note, dek, row) do
    with {:ok, path} <- note_path(dek, row),
         {:ok, title} <- title(dek, row) do
      {path, title}
    else
      _ -> :error
    end
  end

  defp texts(Folder, dek, %{name: {ct, nonce}} = row) do
    case Rows.decrypt_name(dek, row.id, row.dek_version, ct, nonce) do
      {:ok, segment} -> [segment]
      _ -> :error
    end
  end

  # A note's terms read only its filename (`note_texts/2`). Release M: a
  # note with no stored path (release N's write shape) has its name as its
  # only address, and the name is that filename.
  defp note_path(dek, %{path: {nil, _}, name: {ct, nonce}} = row) when is_binary(ct),
    do: Engram.Notes.Name.decrypt(:notes, dek, row.id, ct, nonce)

  defp note_path(dek, row), do: field(dek, :path, row)

  defp title(_dek, %{title: {nil, _}}), do: {:ok, nil}
  defp title(dek, row), do: field(dek, :title, row)

  defp field(dek, column, row) do
    {ct, nonce} = Map.fetch!(row, column)
    Rows.decrypt_field(dek, :notes, column, Ecto.UUID.dump!(row.id), row.dek_version, ct, nonce)
  end

  # ---- search -----------------------------------------------------------------

  @doc """
  Search's legs (`legs`, a function of the search opts returning
  `{:ok, candidates}`), with this leg fused in for a text query in keyword or
  hybrid mode (`:vector` is meaning only, so it never gets the leg). `scope`
  is `Search`'s vault scope; `keep` narrows a list of note ids to the ones
  the search's filters allow, so an out-of-scope name hit never takes a
  page slot from an in-scope Qdrant hit.
  """
  @spec leg(function(), map(), term(), atom(), term(), ([Ecto.UUID.t()] -> [Ecto.UUID.t()])) ::
          function()
  def leg(legs, user, scope, mode, query, keep)
      when mode in [:keyword, :hybrid] and is_binary(query) do
    names = if on?(), do: recall(user, scope, query, keep), else: []

    if names == [] do
      legs
    else
      fn opts ->
        with {:ok, candidates} <- legs.(opts),
             do: {:ok, fuse(candidates, names, Keyword.fetch!(opts, :limit))}
      end
    end
  end

  def leg(legs, _user, _scope, _mode, _query, _keep), do: legs

  @doc """
  On unless the `name_terms_search` override is false. Not gated on the
  backfill: a ref without terms yet is simply not found by this leg (search
  as before), and a renamed note must be findable from its first rename.
  """
  def on?, do: Engram.ServiceConfig.get(:name_terms_search, true) == true

  @doc """
  The fusion weights, in percent of a Qdrant leg's (service overrides, so
  the search-quality eval tunes them without a deploy):
  `name_terms_title_weight_pct` (default #{100}) for exact-filename and
  title-term hits, `name_terms_folder_weight_pct` (default #{50}) for notes
  recalled through a matching folder, and `name_terms_folder_slots`
  (default #{5}): at most that many page slots go to notes found ONLY
  through a folder, so a folder-name word never floods a page.
  """
  @spec weights() :: %{title: float(), folder: float(), folder_slots: non_neg_integer()}
  def weights do
    %{
      title: Engram.ServiceConfig.get(:name_terms_title_weight_pct, @title_weight_pct) / 100,
      folder: Engram.ServiceConfig.get(:name_terms_folder_weight_pct, @folder_weight_pct) / 100,
      folder_slots: Engram.ServiceConfig.get(:name_terms_folder_slots, @folder_slots)
    }
  end

  defp fuse(candidates, names, limit) do
    %{title: tw, folder: fw, folder_slots: slots} = weights()
    {titled, foldered} = Enum.split_with(names, &(&1.via == :name))
    only_folder = MapSet.new(foldered, & &1.id) |> MapSet.difference(ids(candidates ++ titled))

    [Enum.map(candidates, &Map.put(&1, :id, &1.qdrant_id)), titled, foldered]
    |> Enum.map(fn leg -> Enum.map(leg, &Map.delete(&1, :via)) end)
    |> Fusion.rrf(@rrf_k, [1, tw, fw])
    |> Enum.reduce_while({[], 0, 0}, fn hit, {page, n, folder_only} ->
      cond do
        n == limit -> {:halt, {page, n, folder_only}}
        not MapSet.member?(only_folder, hit.id) -> {:cont, {[hit | page], n + 1, folder_only}}
        folder_only < slots -> {:cont, {[hit | page], n + 1, folder_only + 1}}
        true -> {:cont, {page, n, folder_only}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.map(&Map.delete(&1, :id))
  end

  defp ids(hits), do: MapSet.new(hits, &(Map.get(&1, :id) || &1.qdrant_id))

  @doc """
  The leg's ranked candidates, best first, at most #{3 * 50}: `%{id:
  point_id, qdrant_id: point_id, score: 0.0, via: :name | :folder}` of each
  matched live note's first chunk, after `keep` (`:name` for the exact
  filename and title-term hits, then `:folder` for the notes under matching
  folders). [] on no DEK, no query term or a database error (logged).
  """
  @spec recall(map(), term(), String.t(), ([Ecto.UUID.t()] -> [Ecto.UUID.t()])) :: [map()]
  def recall(user, scope, query, keep \\ & &1) do
    with {:ok, fk} <- Crypto.dek_filter_key(user),
         terms = query_terms(query, fk),
         [_ | _] = vault_ids <- vault_ids(user, scope),
         {:ok, {named, foldered}} <-
           Repo.with_tenant(user.id, fn -> ranked(vault_ids, terms, fk, query) end),
         kept = MapSet.new(keep.(Enum.uniq(named ++ foldered))),
         order =
           for(id <- named, id in kept, do: {id, :name}) ++
             for(id <- foldered, id in kept, id not in named, do: {id, :folder}),
         [_ | _] <- order,
         {:ok, points} <-
           Repo.with_tenant(user.id, fn -> first_points(Enum.map(order, &elem(&1, 0))) end) do
      for {id, via} <- order, p = points[id], do: %{id: p, qdrant_id: p, score: 0.0, via: via}
    else
      _ -> []
    end
  rescue
    e in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning(
        "name_terms leg failed; searching without it",
        Metadata.with_category(:warning, :search, reason: Metadata.safe_reason(e))
      )

      []
  end

  defp vault_ids(_user, {:vault, vault}), do: [vault.id]
  defp vault_ids(_user, {:ids, ids}), do: ids
  defp vault_ids(user, :all), do: user |> Engram.Vaults.list_vaults() |> Enum.map(& &1.id)

  # Live note ids: exact filename first (even for a name of only stopwords),
  # then the notes whose title holds every term, newest first; and the
  # notes under folders whose name holds every term.
  defp ranked(vault_ids, terms, fk, query) do
    exact =
      Repo.all(
        from(n in Note,
          where:
            n.vault_id in ^vault_ids and n.basename_hmac == ^hmac(fk, query) and
              n.kind == "note" and is_nil(n.deleted_at),
          limit: ^@k,
          select: n.id
        )
      )

    titled = if terms == [], do: [], else: hits(vault_ids, terms, @note)
    folders = if terms == [], do: [], else: hits(vault_ids, terms, @folder)

    {Enum.uniq(exact ++ titled), under_folders(vault_ids, folders)}
  end

  @doc """
  The live refs of `kind` (0 notes, 1 folders) in `vault_ids` that match
  every group of `terms` (a group is a dim or a list of dims, matched when
  the ref holds any of them; `query_terms/2`), at most #{50}, newest first
  (UUIDv7 `id DESC`).
  Two queries, no per-candidate round trip: `counts_query/3` counts each
  dim's postings (up to #{2_000} each) and the group with the fewest drives;
  `hits_query/5` scans at most #{2_000} postings per driving dim (newest
  first), probes each ref's liveness by its primary key and every group by
  `name_terms_pkey`, and stops at the #{500}th match. Notes and folders
  have separate budgets, and dead rows never fill the live budget. When a
  driving dim's scan hits #{2_000} and fewer than #{500} match it counts in
  `[:engram, :search, :name_terms, :scan_capped]`: past that many dead rows
  a live ref may be missed until the delete hooks or the drain's orphan
  sweep remove them. Runs in the caller's tenant.
  """
  @spec hits([Ecto.UUID.t()], [integer() | [integer()]], 0 | 1) :: [Ecto.UUID.t()]
  def hits(vault_ids, terms, kind) do
    groups = Enum.map(terms, &List.wrap/1)
    dims = List.flatten(groups)
    counts = vault_ids |> counts_query(dims, kind) |> Repo.all() |> Map.new()
    drive = Enum.min_by(groups, fn g -> g |> Enum.map(&Map.get(counts, &1, 0)) |> Enum.sum() end)

    if Enum.all?(drive, &(Map.get(counts, &1, 0) == 0)) do
      []
    else
      grps = for {g, i} <- Enum.with_index(groups), _ <- g, do: i
      live = vault_ids |> hits_query(drive, dims, grps, kind) |> Repo.all()

      if Enum.any?(drive, &(counts[&1] == @scan_cap)) and length(live) < @postings,
        do:
          :telemetry.execute([:engram, :search, :name_terms, :scan_capped], %{count: 1}, %{
            kind: kind
          })

      live |> Enum.uniq() |> Enum.sort(:desc) |> Enum.take(@k)
    end
  end

  @doc false
  # `{dim, postings}` per dim of `kind`, each counted up to #{2_000}.
  def counts_query(vault_ids, dims, kind) do
    from(q in fragment("SELECT unnest(?::int4[]) AS dim", ^dims),
      as: :q,
      inner_lateral_join: c in subquery(scanned(vault_ids, kind)),
      on: true,
      select: {type(field(q, :dim), :integer), c.n}
    )
  end

  # One dim's scanned posting count, at most #{2_000}.
  defp scanned(vault_ids, kind) do
    from(d in fragment("SELECT ?::int4 AS dim", field(parent_as(:q), :dim)),
      as: :d,
      inner_lateral_join: x in subquery(scan(vault_ids, kind)),
      on: true,
      select: %{n: count(x.ref_id)}
    )
  end

  @doc false
  # The live refs of `kind` among the first #{2_000} postings of each of
  # `drive` that match every group (`dims` with their group index in
  # `grps`), stopping at the #{500}th (a ref two driving dims share comes
  # twice; `hits/3` dedupes) (the query `hits/3` runs;
  # its plan test reads it).
  def hits_query(vault_ids, drive, dims, grps, kind) do
    from(d in fragment("SELECT unnest(?::int4[]) AS dim", ^drive),
      as: :d,
      inner_lateral_join: x in subquery(scan(vault_ids, kind)),
      as: :x,
      on: true,
      # A LIMIT 1 lateral, so liveness is always one primary-key probe per
      # posting, never a scan of the vault's refs.
      inner_lateral_join: n in subquery(live_ref(kind)),
      on: true,
      where:
        fragment(
          "NOT EXISTS (SELECT 1 FROM unnest(?::int4[], ?::int4[]) AS w(dim, g) GROUP BY w.g HAVING NOT bool_or(EXISTS (SELECT 1 FROM name_terms t WHERE t.vault_id = ? AND t.dim = w.dim AND t.ref_kind = ? AND t.ref_id = ?)))",
          type(^dims, {:array, :integer}),
          type(^grps, {:array, :integer}),
          x.vault_id,
          type(^kind, :integer),
          x.ref_id
        ),
      limit: ^@postings,
      select: x.ref_id
    )
  end

  defp live_ref(@note) do
    from(n in Note,
      where: n.id == field(parent_as(:x), :ref_id) and n.kind == "note" and is_nil(n.deleted_at),
      limit: 1,
      select: %{id: n.id}
    )
  end

  defp live_ref(@folder) do
    from(f in Folder,
      where: f.id == field(parent_as(:x), :ref_id) and is_nil(f.deleted_at),
      limit: 1,
      select: %{id: f.id}
    )
  end

  defp scan(vault_ids, kind) do
    from(r in Row,
      where:
        r.vault_id in ^vault_ids and r.ref_kind == ^kind and
          r.dim == field(parent_as(:d), :dim),
      # Newest first: a backward read of name_terms_pkey (vault_id, dim,
      # ref_kind, ref_id), no sort. With several vaults, vault by vault.
      order_by: [desc: r.vault_id, desc: r.dim, desc: r.ref_kind, desc: r.ref_id],
      limit: ^@scan_cap,
      select: %{ref_id: r.ref_id, vault_id: r.vault_id}
    )
  end

  @doc """
  The live notes anywhere under `folders` (best first), at most #{50},
  newest first (UUIDv7 ids: `id DESC` is creation order; not `updated_at`,
  which every save writes, so it is not indexed). Bounded on both sides: at most #{200} folders,
  walked breadth first over `folders_live_parent_id`, newest-created
  subfolders first (one query per level, at most
  #{32} levels), then at most #{50} notes per folder off
  `notes_folder_ref_live_id`, merged and cut to #{50}. Never reads more than
  #{200} x #{50} index entries, however many notes a folder holds.
  """
  @spec under_folders([Ecto.UUID.t()], [Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def under_folders(_vault_ids, []), do: []

  def under_folders(vault_ids, folders),
    do: vault_ids |> descendants(folders) |> under_folders_query() |> Repo.all()

  @doc false
  # `under_folders/2`'s note read over the walked `{folder_id, vault_id}`s.
  def under_folders_query(tree) do
    from(
      f in fragment(
        "SELECT * FROM unnest(?::uuid[], ?::uuid[]) AS t(id, vault_id)",
        type(^Enum.map(tree, &elem(&1, 0)), {:array, Ecto.UUID}),
        type(^Enum.map(tree, &elem(&1, 1)), {:array, Ecto.UUID})
      ),
      as: :f,
      inner_lateral_join: n in subquery(newest_in_folder()),
      on: true,
      order_by: [desc: n.id],
      limit: ^@k,
      select: n.id
    )
  end

  defp newest_in_folder do
    from(n in Note,
      where:
        n.vault_id == field(parent_as(:f), :vault_id) and
          n.folder_ref_id == field(parent_as(:f), :id) and n.kind == "note" and
          is_nil(n.deleted_at),
      order_by: [desc: n.id],
      limit: ^@k,
      select: %{id: n.id}
    )
  end

  # `{id, vault_id}` of the live roots and their descendants, at most
  # `@max_folders`, shallowest first.
  defp descendants(vault_ids, roots) do
    level =
      Repo.all(
        from(f in Folder,
          where: f.id in ^roots and f.vault_id in ^vault_ids and is_nil(f.deleted_at),
          select: {f.id, f.vault_id}
        )
      )

    walk(vault_ids, level, level, @max_depth)
  end

  defp walk(_vault_ids, acc, [], _depth), do: acc
  defp walk(_vault_ids, acc, _frontier, 0), do: acc

  defp walk(vault_ids, acc, frontier, depth) do
    case @max_folders - length(acc) do
      left when left <= 0 ->
        Enum.take(acc, @max_folders)

      left ->
        kids = frontier |> children_query(left) |> Repo.all()
        walk(vault_ids, acc ++ kids, kids, depth - 1)
    end
  end

  @doc false
  # The newest-created `left` live children of the frontier (UUIDv7 ids),
  # at most `left` read per parent off `folders_live_parent_id`, merged:
  # which folders win in a wide tree is deterministic and bounded.
  def children_query(frontier, left) do
    kids =
      from(f in Folder,
        where:
          f.vault_id == field(parent_as(:p), :vault_id) and
            f.parent_id == field(parent_as(:p), :id) and is_nil(f.deleted_at),
        order_by: [desc: f.id],
        limit: ^left,
        select: %{id: f.id, vault_id: f.vault_id}
      )

    from(
      p in fragment(
        "SELECT * FROM unnest(?::uuid[], ?::uuid[]) AS t(id, vault_id)",
        type(^Enum.map(frontier, &elem(&1, 0)), {:array, Ecto.UUID}),
        type(^Enum.map(frontier, &elem(&1, 1)), {:array, Ecto.UUID})
      ),
      as: :p,
      inner_lateral_join: k in subquery(kids),
      on: true,
      order_by: [desc: k.id],
      limit: ^left,
      select: {k.id, k.vault_id}
    )
  end

  # %{note_id => point id of its first chunk}: one `chunks_note_id_position`
  # probe per note (LIMIT 1), never the note's other chunks.
  defp first_points(note_ids) do
    note_ids
    |> first_points_query()
    |> Repo.all()
    |> Map.new(fn {n, p} -> {n, to_string(p)} end)
  end

  @doc false
  def first_points_query(note_ids) do
    {schema, point} = ChunkRows.source()

    first =
      from(c in schema,
        where: c.note_id == field(parent_as(:n), :id) and not is_nil(field(c, ^point)),
        order_by: c.position,
        limit: 1,
        select: %{point: field(c, ^point)}
      )

    from(n in fragment("SELECT unnest(?::uuid[]) AS id", type(^note_ids, {:array, Ecto.UUID})),
      as: :n,
      inner_lateral_join: c in subquery(first),
      on: true,
      select: {type(field(n, :id), Ecto.UUID), c.point}
    )
  end
end
