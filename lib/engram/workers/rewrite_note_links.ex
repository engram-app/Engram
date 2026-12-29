defmodule Engram.Workers.RewriteNoteLinks do
  @moduledoc """
  Oban worker: rewrite link occurrences in every note referring to a
  just-renamed note/attachment (issues #648/#1231) — both
  `[[wikilink]]`/`![[embed]]` and markdown `[label](target.md)` syntax
  (#1302), each rewritten back in the form it was written in.
  Five enqueue origins: REST/MCP note rename (`Notes.do_rename_note`),
  attachment move (`Attachments.move_attachment/4`), the two CRDT-origin
  rename legs — live relocate (`Notes.genesis_relocate_live`) and
  resurrect-rename (`Notes.genesis_resurrect`, the same rename arriving for a
  TOMBSTONED row) — both gated by `Notes.crdt_rename_rewrites?/1` so only
  non-Obsidian origins enqueue, and the folder-rename
  cascade (`Notes.do_rename_folder`, ONE chain per folder rename, see
  "Folder chains" below). The gating
  rule across all five: plugin/Obsidian-origin renames never enqueue —
  Obsidian's "Automatically update internal links" rewrites those itself,
  preserving the exactly-one-rewriter invariant.

  Chunked cursor chain over distinct source notes (batch #{100}), keyed on
  the OLD basename hmac of `note_links.target_basename_hmac`, which a
  rename never rewrites.
  Per-source-note error isolation: one failing note logs (ids only) +
  counts `[:engram, :links, :rewrite, :failed]` and the rest proceed.
  A rewrite failure never fails or rolls back the rename.

  Delayed sweep (closes the late-index rewrite window): a source note's
  `[[link]]` is only visible to this worker once async indexing has
  written its `note_links` edge. If a note is created (or edited to add a
  new link) and its target is renamed within that indexing lag (~30s
  observed on staging), the initial walk finds zero sources — the edge
  doesn't exist yet — and completes clean, leaving the late-arriving edge
  permanently dangling with stale text. When a chain's FINAL chunk (this
  module's terminating branch, batch came back short) belongs to a run
  that is not itself a sweep, it enqueues ONE follow-up job: same args,
  cursor reset to the start, `"sweep" => true`, scheduled ~60s out. A
  sweep-marked chain terminates WITHOUT enqueueing another sweep (no
  recursion) — mid-chain successors still preserve the marker so the
  sweep's own chunking doesn't spawn a third pass. This is cheap and safe
  to run unconditionally: the rewrite is idempotent (already-current
  occurrences plan no edits, so a clean run's second walk is a no-op),
  old-path recovery still works on the delayed job (tombstones persist;
  CRDT-origin ciphertext args are carried through verbatim), and there is
  no `unique:` on this worker (see below) so the extra insert can't
  collide with an in-flight chain.

  With the #648 fast path (ExtractNoteLinks, ~2s extraction) and bind-time
  repair (repair_rename_danglers/3) the sweep is a residual backstop for the
  narrow gap where an edge extracts AFTER the walk but BEFORE its own repair
  check could see a matching rename job (clock-skew/queue-latency slivers)
  and for plugin-origin renames (never server-rewritten, so never repaired).
  Re-evaluate shortening/removing it once prod shows
  [:engram, :links, :repair_enqueued] absorbing the late-edge cases and the
  sweep's second walks planning zero edits (rewrite failed=0, sweeps no-op).

  Folder chains (#2523 S5): a folder rename used to queue one chain per
  moved note (and per moved attachment), so a note linking N moved rows was
  rewritten N times (staging, 1k moved notes: 1,000 version bumps on one
  index note in 8 min, 1.13 GB of WAL). `new_for_folder/3` queues one chain
  per kind of moved row (the note cascade, the attachment bulk move), whose
  args carry every moved row as a `"targets"` entry (the per-note args' ids
  and HMACs plus `target_kind`, up to 1,000 per chain). Each
  page takes the next linking notes of ANY moved basename (keyset on
  `source_note_id`), builds only the targets that page's notes name, in a
  constant number of queries (one tombstone read per kind, then
  `Rewriter.build_folder_targets/3`), and rewrites each linking note ONCE
  with every edit: one Y-update, one link rebuild. A note linking moved
  notes AND moved attachments is written once per chain (twice). A target
  that cannot be built (gone, old path unrecoverable) is skipped and
  counted; the rest proceed. Folder chains run at `folder_priority/0`,
  behind single renames and repairs.

  A note that arrives after the chain is done and links moved notes by their
  old paths gets ONE chain more, for itself alone (`folder_repairs/5`): the
  targets it links, and its id as `source_note_id`, so the other notes that
  link those names are not read again. A release that does not know that key
  walks them too, to the same result.

  Queue `:link_rewrite` (limit 1 per node, worker and single-node only), off
  `:indexing`: a big move waited out other tenants' extraction there. Kill
  switch `:link_rewrite` (`enabled?/0`, a runtime ServiceConfig override):
  off, every job snoozes before any read, nothing is dropped. A database
  under pressure snoozes a page the same way (`under_pressure/0`).

  Reused names (#3155): a job can run long after its rename (database
  pressure, the kill switch). It changes the links first written before
  `renamed_at` (`Engram.Links.LinkAge`), and newer ones only while no other row
  has taken the old name since (`taken_once/4`); otherwise they stay as
  typed. While an earlier rename of the same old path still waits, it also
  leaves the links older than that one: they meant the note that held the path
  then (`earlier_renames/2`, one `oban_jobs` read per page).

  A name another row left (#3456): a link rewritten onto it must not be taken
  for a link to that row when its rename's job (or sweep, retry, repair) runs
  later. `settle_left_names/4` gives such a link the age of that rename, and
  takes that rename's own links along in the same write while it still waits.
  Which row a link means is read from the vault as it was when the link was
  written (`Engram.Links.NameHistory`), not from the paths of today.

  Args carry ids + base64 HMACs only (T3.2/H3 — plaintext in
  `oban_jobs.args` JSONB defeats at-rest encryption). The old plaintext
  path is recovered at run time from one of two sources: the rename
  tombstone (the soft-deleted row REST/MCP renames insert at the old
  path), or, for CRDT relocates which insert no tombstone, AAD-bound
  ciphertext carried in the job args.
  """

  # No `unique`: a cursor worker re-enqueues its own successor mid-run,
  # which collides with `:incomplete` uniqueness (the running job counts as
  # an in-flight match) and would silently drop the successor, killing the
  # loop after one batch — see git history for the removed note-links backfill. Idempotence
  # comes from the rewrite itself: already-rewritten occurrences plan no
  # edits, so a duplicate job converges as a no-op pass.
  use Oban.Worker, queue: :link_rewrite, max_attempts: 3

  import Ecto.Query

  alias Engram.Backfill.Throttle
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Crypto.RotationGate
  alias Engram.Links
  alias Engram.Links.{NameHistory, Rewriter}
  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.Vaults

  require Logger

  @default_batch_size 100
  @start_cursor "00000000-0000-0000-0000-000000000000"
  @sweep_delay_seconds 60
  # Bounds one chain's args (~130 B a target, copied to every successor) and
  # the targets one page may build. A move past it queues one chain per
  # chunk, so a note linking more moved notes than this is written once a chunk.
  @max_folder_targets 1_000
  # Long, so a paused backlog wakes rarely; short enough that "back on"
  # resumes within minutes (RefreshKeywordVectors' kill switch, copied).
  @paused_snooze 300
  # A pressure hold grows from a minute (pool queueing usually clears by then)
  # to ten, so a backlog of held renames stops re-probing a slow database
  # (oban-scheduling-model.md rule 5).
  @pressure_snooze 60
  @pressure_snooze_max 600
  # The vault id again, under a key no other worker writes (`rewrite_entries/3`).
  @vault_key "rewrite_vault"
  # Bounds on the waiting renames of other rows one page takes along: how far a
  # row of moves onto each other's old paths is followed, and jobs per step.
  @left_steps 5
  @left_jobs 20
  # Renames of one page's names read to tell what a link meant (`histories/3`).
  @history_limit 2_000
  @waiting_states ~w(available scheduled executing retryable)
  @folder_priority 1

  # The tagged error atoms the rewrite pipeline actually produces
  # (rewrite_source_note/attempt/persist + this worker's own path recovery).
  @failure_reasons [
    :head_advanced,
    :room_gone,
    :target_gone,
    :version_conflict,
    :path_undecryptable,
    :decrypt_failed,
    :old_path_unrecoverable,
    # A folder entry whose HMACs are missing or not base64 (skipped).
    :invalid_hmac_base64
  ]

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @doc "False while the `:link_rewrite` kill switch is off."
  @spec enabled?() :: boolean()
  def enabled?, do: Engram.ServiceConfig.get(:link_rewrite, true) != false

  @doc """
  Folder chains run behind single renames and repairs (priority 0) on the
  one `link_rewrite` slot, so a big move never holds another tenant's
  single rename behind every chunk's first page. Successors and sweeps keep it.
  """
  @spec folder_priority() :: 1
  def folder_priority, do: @folder_priority

  @doc """
  The folder-move chains for `moves`, one per 1,000-row chunk.
  `moves` are `{kind, target_id, old_path_hmac_b64, old_basename_hmac_b64}`,
  notes or attachments (T3.2: ids and HMACs only).

  `folder_move: %{folder_id:, ciphertext:, nonce:}` (S5, a folder moved
  without a cascade, so no rename tombstone exists): the folder's OLD path as
  user-DEK ciphertext bound to the folder id, base64. A target with no
  tombstone then gets its old path from it: the old folder plus where the
  target sits under the folder now.
  """
  @spec new_for_folder(
          binary(),
          binary(),
          [{:note | :attachment, binary(), String.t(), String.t()}],
          keyword()
        ) :: [Ecto.Changeset.t()]
  def new_for_folder(user_id, vault_id, moves, opts \\ []) do
    folder_move =
      case opts[:folder_move] do
        %{folder_id: id, ciphertext: ct, nonce: n} ->
          %{"folder_move" => %{"folder_id" => id, "ciphertext" => ct, "nonce" => n}}

        nil ->
          %{}
      end

    moves
    |> Enum.chunk_every(@max_folder_targets)
    |> Enum.map(fn chunk ->
      %{
        "user_id" => user_id,
        "vault_id" => vault_id,
        "cursor" => @start_cursor,
        "targets" =>
          Enum.map(chunk, fn {kind, id, path_hmac, basename_hmac} ->
            %{
              "target_kind" => Atom.to_string(kind),
              "target_id" => id,
              "old_path_hmac" => path_hmac,
              "old_basename_hmac" => basename_hmac
            }
          end)
      }
      |> Map.merge(folder_move)
      |> Map.put("renamed_at", now())
      |> Map.put(@vault_key, vault_id)
      |> put_seq(opts[:seq])
      |> new(priority: @folder_priority)
    end)
  end

  @doc """
  The repairs of note `note_id`, whose links name files by paths that folder
  renames took away: one job per rename (per 1,000 files), each at
  `folder_priority/0` and for this note only. `moved` are `{rename, entry}`, the
  args every file of one rename shares and that file's `"targets"` entry.

  A job is not queued again within `period` seconds, done or waiting, for the
  same rename, files and links. The times of the links count, so a link typed
  again after its repair gets a new one. One read of the note's links.
  """
  @spec folder_repairs(map(), map(), binary(), [{map(), map()}], pos_integer()) ::
          [Ecto.Changeset.t()]
  def folder_repairs(_user, _vault, _note_id, [], _period), do: []

  def folder_repairs(user, vault, note_id, moved, period) do
    links = links_by_name(user, vault, note_id, Enum.map(moved, &elem(&1, 1)))

    for {rename, entries} <- Enum.group_by(moved, &elem(&1, 0), &elem(&1, 1)),
        chunk <-
          entries |> Enum.sort_by(& &1["old_path_hmac"]) |> Enum.chunk_every(@max_folder_targets) do
      args =
        Map.merge(rename, %{
          "cursor" => @start_cursor,
          "sweep" => true,
          "source_note_id" => note_id,
          "targets" => chunk,
          @vault_key => rename["vault_id"]
        })

      names = chunk |> Enum.map(& &1["old_basename_hmac"]) |> Enum.uniq()

      args
      |> Map.put("repair_key", repair_key({args, Map.take(links, names)}))
      |> new(
        priority: @folder_priority,
        unique: Engram.Jobs.unique({__MODULE__, :folder_repair}, period: period)
      )
    end
  end

  # `%{basename hmac (base64) => its links in the note, with their times}`.
  defp links_by_name(user, vault, note_id, entries) do
    hmacs = for e <- entries, uniq: true, do: Base.decode64!(e["old_basename_hmac"])

    user
    |> Rewriter.linked_basenames(vault, [note_id], hmacs)
    |> Enum.group_by(
      fn {_id, hmac, _property?, _key, _times} -> Base.encode64(hmac) end,
      fn {_id, _hmac, property?, key, times} ->
        {property?, key, times |> Enum.map(&DateTime.to_unix(&1, :microsecond)) |> Enum.sort()}
      end
    )
    |> Map.new(fn {name, links} -> {name, Enum.sort(links)} end)
  end

  # Ids, HMACs, ciphertext and times only, so the hash reveals nothing.
  defp repair_key(term) do
    :sha256 |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic])) |> Base.encode64()
  end

  @doc """
  The `folder_move:` option of `new_for_folder/4` for folder `folder_id`
  moved without a cascade from `old_folder`: the old path as user-DEK
  ciphertext bound to the folder id, base64.
  """
  @spec folder_move_args(map(), Ecto.UUID.t(), String.t()) :: map()
  def folder_move_args(user, folder_id, old_folder) do
    dek = Crypto.dek!(user)
    aad = Crypto.aad_for_row("oban_rewrite_note_links", "old_folder", folder_id)
    {ct, nonce} = Envelope.encrypt(old_folder, dek, aad)
    %{folder_id: folder_id, ciphertext: Base.encode64(ct), nonce: Base.encode64(nonce)}
  end

  @doc """
  Build a rewrite job. `old_path_hmac_b64`/`old_basename_hmac_b64` are
  ALREADY base64 — every enqueue site computes them from plaintext it has
  in scope (T3.2: only the opaque encodings enter `oban_jobs.args`).
  """
  @spec new_for(
          binary(),
          binary(),
          :note | :attachment,
          binary(),
          String.t(),
          String.t(),
          keyword()
        ) ::
          Ecto.Changeset.t()
  def new_for(
        user_id,
        vault_id,
        kind,
        target_id,
        old_path_hmac_b64,
        old_basename_hmac_b64,
        opts \\ []
      ) do
    base = %{
      "user_id" => user_id,
      "vault_id" => vault_id,
      "target_kind" => Atom.to_string(kind),
      "target_id" => target_id,
      "old_path_hmac" => old_path_hmac_b64,
      "old_basename_hmac" => old_basename_hmac_b64,
      "cursor" => @start_cursor,
      "renamed_at" => now(),
      @vault_key => vault_id
    }

    base = put_seq(base, opts[:seq])

    args =
      case Keyword.fetch(opts, :old_path_ciphertext) do
        {:ok, ct_b64} ->
          base
          |> Map.put("old_path_ciphertext", ct_b64)
          |> Map.put("old_path_nonce", Keyword.fetch!(opts, :old_path_nonce))

        :error ->
          base
      end

    new(args)
  end

  defp now, do: DateTime.to_iso8601(DateTime.utc_now())

  # The rename's change `seq`: deletes after the rename are read by it
  # (`Links.names_deleted_since/4`).
  defp put_seq(args, nil), do: args
  defp put_seq(args, seq), do: Map.put(args, "seq", seq)

  @doc "The args key repeating the vault id, which `rewrite_entries/3` reads by."
  @spec vault_key() :: String.t()
  def vault_key, do: @vault_key

  # A job queued before `renamed_at` existed: its own insert time, which its
  # successors and sweep then carry.
  defp stamp_renamed_at(args, %DateTime{} = at),
    do: Map.put_new(args, "renamed_at", DateTime.to_iso8601(at))

  defp stamp_renamed_at(args, _), do: args

  defp renamed_at(%{"renamed_at" => iso}) when is_binary(iso) do
    {:ok, at, _} = DateTime.from_iso8601(iso)
    at
  end

  defp renamed_at(_), do: nil

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, meta: meta, inserted_at: inserted_at}) do
    with :ok <- if(enabled?(), do: :ok, else: {:snooze, @paused_snooze}),
         :ok <- under_pressure(meta["snoozed"] || 0) do
      case RotationGate.check(args["user_id"]) do
        {:error, :rotation_in_progress} -> {:snooze, 60}
        {:error, :user_not_found} -> {:discard, :user_deleted}
        :ok -> RotationGate.run_job(fn -> run(stamp_renamed_at(args, inserted_at)) end)
      end
    end
  end

  # #3060 S5 gate 4: the gate every paced backfill and the body audit use
  # (`Throttle.pressure/0`: app pool queue, oldest open transaction). Checked
  # before each page, successors and the sweep included, so a long chain
  # pauses mid-walk. The job queue's depth is not read.
  defp under_pressure(snoozed) do
    case Throttle.pressure() do
      nil ->
        :ok

      reason ->
        :telemetry.execute([:engram, :links, :rewrite, :held], %{count: 1}, %{reason: reason})

        {:snooze,
         Engram.Jobs.capped_backoff(@pressure_snooze, snoozed, @pressure_snooze_max, 0.25)}
    end
  end

  defp run(%{"targets" => entries} = args) do
    started = DateTime.utc_now()
    cursor = args["cursor"] || @start_cursor
    batch_size = args["batch_size"] || @default_batch_size

    with {:ok, user} <- load_user(args["user_id"]),
         {:ok, vault} <- load_vault(user, args["vault_id"]) do
      decoded = decoded_entries(entries, args)
      hmacs = decoded |> Enum.map(& &1.basename_hmac) |> Enum.uniq()

      ids =
        case args do
          %{"source_note_id" => id} -> [id]
          _ -> Rewriter.source_note_ids(user, vault, hmacs, cursor, batch_size)
        end

      {pairs, lost, gone} = entry_targets(user, vault, ids, decoded, args)

      count_failed(:old_path_unrecoverable, lost)
      count_failed(:target_gone, gone)

      failed =
        rewrite_each(user, vault, settle_left_names(user, vault, pairs, entries, started))

      case {args, failed} do
        {%{"source_note_id" => _}, []} -> :ok
        # Cancelled, not completed, so the note's next edit queues it again.
        {%{"source_note_id" => _}, [reason | _]} -> {:cancel, reason}
        _ -> continue(args, ids, batch_size)
      end
    end
  end

  defp run(args) do
    started = DateTime.utc_now()

    %{
      "user_id" => user_id,
      "vault_id" => vault_id,
      "target_kind" => kind_s,
      "target_id" => target_id,
      "old_path_hmac" => old_path_hmac_b64,
      "old_basename_hmac" => old_basename_hmac_b64
    } = args

    cursor = args["cursor"] || @start_cursor
    batch_size = args["batch_size"] || @default_batch_size
    kind = kind_from(kind_s)

    with {:ok, _old_path_hmac} <- decode_b64(old_path_hmac_b64),
         {:ok, old_basename_hmac} <- decode_b64(old_basename_hmac_b64),
         {:ok, user} <- load_user(user_id),
         {:ok, vault} <- load_vault(user, vault_id),
         {:ok, old_path} <- recover_old_path(user, vault, args),
         {:ok, target} <- build_target(user, vault, kind, target_id, old_path) do
      ids = Rewriter.source_note_ids(user, vault, old_basename_hmac, cursor, batch_size)
      since = earlier_renames(args, %{old_path_hmac_b64 => target_id})[old_path_hmac_b64]

      taken = taken_once(user, vault, [target], args)
      pairs = Enum.map(ids, &{&1, [aged(target, &1, args, since, taken)]})
      _failed = rewrite_each(user, vault, settle_left_names(user, vault, pairs, [args], started))

      continue(args, ids, batch_size)
    end
  end

  # A full page re-enqueues the chain at its last id; a short one ends it.
  defp continue(args, ids, batch_size) do
    if length(ids) == batch_size do
      args
      |> Map.put("cursor", List.last(ids))
      |> new(priority: priority(args))
      |> Oban.insert()
      |> case do
        {:ok, _job} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      maybe_enqueue_sweep(args)
    end
  end

  # `{pairs, lost, gone}`: for each note of the page that links one of `entries`
  # (decoded), `{note_id, targets}` with each target `aged/5` for that note, and how
  # many entries could not be built.
  defp entry_targets(user, vault, ids, entries, args) do
    by_hmac = Enum.group_by(entries, & &1.basename_hmac)
    linked = Rewriter.linked_basenames(user, vault, ids, Map.keys(by_hmac))
    path_hmacs = Map.new(entries, &{&1.id, Base.encode64(&1.path_hmac)})
    earlier = earlier_renames(args, Map.new(path_hmacs, fn {id, hmac} -> {hmac, id} end))

    {built, lost, gone} =
      linked
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> Enum.flat_map(&Map.fetch!(by_hmac, &1))
      |> then(&folder_targets(user, vault, &1, args["folder_move"]))

    taken = taken_once(user, vault, built, args)
    targets = Enum.group_by(built, & &1.old_basename_hmac)

    wanted =
      linked
      |> Enum.map(&{elem(&1, 0), elem(&1, 1)})
      |> Enum.uniq()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    pairs =
      for id <- ids,
          [_ | _] = ts <- [wanted |> Map.get(id, []) |> Enum.flat_map(&Map.get(targets, &1, []))],
          do: {id, Enum.map(ts, &aged(&1, id, args, earlier[path_hmacs[&1.id]], taken))}

    {pairs, lost, gone}
  end

  # The page's `pairs`, safe to write onto names other rows left (#3456).
  #
  # A link rewritten to `p/x` says the same as an old link to the row that left
  # `p/x`, whose job, sweep, retry or repair may run after this write. So:
  #
  #   * each target carries `:name_left_at`, the newest rename of ANOTHER row
  #     away from its new name. The rewritten link is given at least that age
  #     (`LinkAge.carry/4`), so that rename never counts it as one of its own.
  #   * while such a rename from the very same path still waits, its links in
  #     these notes are changed in the same write. Later, the two would be
  #     copies of one spelling that nothing tells apart. Its own new path may be
  #     one that a third row left, so this repeats, up to `@left_steps`.
  #
  # `started` is a time before any path of the page was read. A rewritten link
  # whose new name is or was another row's gets at least that age too: before it,
  # the same text named another row (`NameHistory`).
  #
  # No other row left the name (nearly every rename): one `oban_jobs` read, and
  # one for `with_histories/3`.
  defp settle_left_names(user, vault, pairs, entries, started) do
    filter_key = Crypto.filter_key!(user)
    seen = MapSet.new(entries, &entry_key/1)

    with_histories(
      user,
      vault,
      settle(user, vault, {filter_key, started}, pairs, seen, @left_steps)
    )
  end

  defp entry_key(entry), do: {entry["target_id"], entry["old_path_hmac"]}

  defp settle(_user, _vault, _page, [], _seen, _steps), do: []

  defp settle(user, vault, {filter_key, started} = page, pairs, seen, steps) do
    landed =
      for {_id, targets} <- pairs, t <- targets, uniq: true do
        name = Crypto.hmac_field(filter_key, Links.basename_key(t.new_path))
        path = Crypto.hmac_field(filter_key, t.new_path)
        {t.id, Base.encode64(name), Base.encode64(path)}
      end

    left = names_left(vault.id, landed)

    pairs =
      for {id, targets} <- pairs,
          do: {id, Enum.map(targets, &Map.put(&1, :name_left_at, left_at(&1, left, started)))}

    jobs = if left == %{} or steps == 0, do: [], else: waiting_left(vault.id, landed, seen)
    ids = Enum.map(pairs, &elem(&1, 0))

    along =
      jobs
      |> Enum.flat_map(fn {job, entries} ->
        {pairs, _lost, _gone} =
          entry_targets(user, vault, ids, decoded_entries(entries, job), job)

        pairs
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {id, targets} -> {id, Enum.concat(targets)} end)

    seen = for {_job, entries} <- jobs, e <- entries, into: seen, do: entry_key(e)
    along = user |> settle(vault, page, along, seen, steps - 1) |> Map.new()

    for {id, targets} <- pairs, do: {id, targets ++ Map.get(along, id, [])}
  end

  defp left_at(target, left, started) do
    case left[target.id] do
      nil -> if target.collision?, do: started
      at -> Enum.max([at, started], DateTime)
    end
  end

  # Gives each target that shares its old name with other renamed rows a
  # `:history`: which of them a link of that name meant (`NameHistory`).
  defp with_histories(_user, _vault, []), do: []

  defp with_histories(user, vault, pairs) do
    targets =
      for({_id, targets} <- pairs, t <- targets, do: t) |> Enum.uniq_by(&{&1.id, &1.old_path})

    histories = histories(user, vault, Enum.group_by(targets, & &1.old_basename_hmac))

    for {id, targets} <- pairs, do: {id, Enum.map(targets, &with_history(&1, histories))}
  end

  defp with_history(target, histories) do
    case Map.fetch(histories, target.old_basename_hmac) do
      {:ok, history} -> Map.put(target, :history, history)
      :error -> target
    end
  end

  # `%{old basename hmac => fn target, written -> {:ok, id} | :unknown}`, only
  # for the names that two rows or more were renamed from or to: with one, its
  # own old path says it all. Two reads of this vault's jobs (one when there is
  # no such name), then one of tombstones and one of creation times per kind,
  # whatever the number of rows or renames.
  defp histories(user, vault, by_name) do
    rows = Map.new(by_name, fn {name, targets} -> {name, rows_now(targets)} end)
    ids = rows |> Enum.flat_map(fn {_name, rows} -> Map.keys(rows) end) |> Enum.uniq()
    names = by_name |> Map.keys() |> Enum.map(&Base.encode64/1)
    found = renames_of(vault.id, names, ids)
    left = Enum.group_by(found, & &1.basename_hmac, & &1.id)
    renamed = MapSet.new(found, & &1.id)

    shared =
      for {name, now} <- rows,
          ids = Enum.uniq(Map.get(left, name, []) ++ Enum.filter(Map.keys(now), &(&1 in renamed))),
          match?([_, _ | _], ids),
          into: %{},
          do: {name, ids}

    # Every rename of those rows: one that has left the name may have come to it
    # from elsewhere.
    renames = renames_of(vault.id, [], shared |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq())
    paths = rename_paths(user, vault, Enum.filter(renames, &is_map_key(shared, &1.basename_hmac)))
    created = Rewriter.created_at(user, vault, renames)
    by_id = Enum.group_by(renames, & &1.id)

    for {name, ids} <- shared, renames != [], into: %{} do
      moves = for id <- ids, r <- Map.get(by_id, id, []), do: left_path(r, name, paths)
      {name, remember(NameHistory.new(rows[name], moves, Map.take(created, ids)))}
    end
  end

  defp left_path(%{basename_hmac: name} = rename, name, paths),
    do: Map.put(rename, :path, Map.get(paths, {rename.kind, rename.path_hmac}, :unknown))

  defp left_path(rename, _name, _paths), do: Map.put(rename, :path, :elsewhere)

  # `%{id => {kind, path}}` of the rows that have the name of `targets` now. A
  # target's own candidates hold it, and its siblings, at their old paths.
  defp rows_now(targets) do
    rows =
      for t <- targets, {kind, rows} <- candidate_rows(t), {id, path} <- rows, into: %{} do
        {id, {kind, path}}
      end

    Enum.reduce(targets, rows, fn t, rows ->
      if Links.basename_key(t.new_path) == Links.basename_key(t.old_path),
        do: Map.put(rows, t.id, {t.kind, t.new_path}),
        else: Map.delete(rows, t.id)
    end)
  end

  defp candidate_rows(%{candidate_index: %{notes: notes, attachments: attachments}}),
    do: [note: notes.sorted, attachment: attachments.sorted]

  defp candidate_rows(%{pre_rename_candidates: %{notes: notes, attachments: attachments}}),
    do: [note: notes, attachment: attachments]

  # The rows at each time are put together once per page, when a link asks.
  defp remember(history) do
    key = {__MODULE__, make_ref()}

    fn target, written ->
      case NameHistory.first_after(history, written) do
        nil ->
          :unknown

        at ->
          rows =
            with nil <- Process.get({key, at}) do
              rows = NameHistory.before(history, at)
              Process.put({key, at}, rows)
              rows
            end

          NameHistory.meant(history, rows, at, target)
      end
    end
  end

  # `%{{kind, old_path_hmac} => old path}` of `renames`, newest first, from every
  # source there is: a tombstone, the rename's own args, or the folder that moved
  # (`moved_paths/4`). One tombstone read per kind.
  defp rename_paths(user, vault, renames) do
    read =
      for {kind, group} <- Enum.group_by(renames, & &1.kind),
          hmacs = Enum.map(group, & &1.path_hmac),
          {hmac, path} <- Rewriter.tombstone_old_paths(user, vault, kind, hmacs),
          into: %{},
          do: {{kind, hmac}, path}

    # A rename in place leaves no tombstone, and carries its old path itself.
    sealed =
      for %{args: args} = rename <- renames,
          not is_map_key(read, path_key(rename)),
          {:ok, path} <- [args_old_path(user, args)],
          into: %{},
          do: {path_key(rename), path}

    moved_paths(user, vault, renames, Map.merge(sealed, read))
  end

  defp path_key(rename), do: {rename.kind, rename.path_hmac}

  # `paths` and those of the renames that moved a whole folder without a cascade
  # (S5), which leave no copy of a row's old path: it is the folder's old path
  # (`folder_move`) plus where the row was under it. That end is read from the
  # path the row has now and, as a later rename may have changed it (#3469), from
  # each path it left since, newest first. The rename's hash tells the right one.
  # One read of current paths per kind, none without such a rename.
  defp moved_paths(user, vault, renames, paths) do
    open = for %{folder_move: %{}} = r <- renames, not is_map_key(paths, path_key(r)), do: r
    filter_key = Crypto.filter_key!(user)

    now =
      for {kind, group} <- Enum.group_by(open, & &1.kind, & &1.id),
          {id, path} <- Rewriter.current_paths(user, vault, kind, Enum.uniq(group)),
          into: %{},
          do: {id, [path]}

    folders =
      for move <- open |> Enum.map(& &1.folder_move) |> Enum.uniq(),
          {:ok, folder} <- [old_folder(user, move)],
          into: %{},
          do: {move, folder}

    {paths, _had} =
      Enum.reduce(renames, {paths, now}, fn rename, {paths, had} ->
        key = path_key(rename)

        path =
          with nil <- paths[key], folder when is_binary(folder) <- folders[rename.folder_move] do
            had |> Map.get(rename.id, []) |> path_under(folder, rename.path_hmac, filter_key)
          end

        if path,
          do: {Map.put(paths, key, path), Map.update(had, rename.id, [path], &[path | &1])},
          else: {paths, had}
      end)

    paths
  end

  # The path that hashes to `hmac`, of `folder` plus an end of one of `paths`.
  defp path_under(paths, folder, hmac, filter_key) do
    Enum.find_value(paths, fn path ->
      path
      |> String.split("/")
      |> Enum.reverse()
      |> Enum.scan(&(&1 <> "/" <> &2))
      |> Enum.map(&(folder <> "/" <> &1))
      |> Enum.find(&(Crypto.hmac_field(filter_key, &1) == hmac))
    end)
  end

  # This vault's renames from one of `names`, or of one of the rows `ids`, each
  # once however many jobs repeat it, newest first. None at all past
  # `@history_limit`.
  defp renames_of(_vault_id, [], []), do: []

  defp renames_of(vault_id, names, ids) do
    rows =
      from([j, e] in vault_entries(vault_id),
        where:
          fragment(
            "? ->> 'old_basename_hmac' = ANY(?)",
            e.value,
            type(^names, {:array, :string})
          ) or fragment("? ->> 'target_id' = ANY(?)", e.value, type(^ids, {:array, :string})),
        distinct: [
          fragment("? ->> 'target_id'", e.value),
          fragment("? ->> 'old_path_hmac'", e.value),
          fragment("COALESCE(? ->> 'renamed_at', ?::text)", j.args, j.inserted_at)
        ],
        # A repair an older release queued does not carry its `folder_move`.
        order_by: fragment("(? -> 'folder_move') IS NULL", j.args),
        limit: ^(@history_limit + 1),
        select:
          {e.value, fragment("? ->> 'renamed_at'", j.args),
           fragment("? -> 'folder_move'", j.args), j.inserted_at}
      )
      |> Repo.all()

    if length(rows) > @history_limit do
      []
    else
      renames =
        for {entry, iso, folder_move, inserted_at} <- rows,
            decoded <- decoded_entries([entry], %{"sweep" => true}) do
          at = renamed_at(%{"renamed_at" => iso}) || inserted_at
          Map.merge(decoded, %{at: at, folder_move: folder_move})
        end

      Enum.sort_by(renames, & &1.at, {:desc, DateTime})
    end
  end

  # `%{target_id => time}` of the newest rename of another row away from the
  # name each of `landed` (`{target_id, name, path}`) has now, whatever became
  # of its job: a finished one can still be repeated as a repair.
  defp names_left(vault_id, landed) do
    names = landed |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    by_name =
      from([j, e] in entries_query(vault_id, "old_basename_hmac", names),
        group_by: [
          fragment("? ->> 'old_basename_hmac'", e.value),
          fragment("? ->> 'target_id'", e.value)
        ],
        select:
          {fragment("? ->> 'old_basename_hmac'", e.value), fragment("? ->> 'target_id'", e.value),
           type(
             fragment(
               "max(COALESCE((? ->> 'renamed_at')::timestamptz AT TIME ZONE 'UTC', ?))",
               j.args,
               j.inserted_at
             ),
             :utc_datetime_usec
           )}
      )
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &{elem(&1, 1), elem(&1, 2)})

    for {id, name, _path} <- landed,
        times = for({other, at} <- Map.get(by_name, name, []), other != id, do: at),
        times != [],
        into: %{},
        do: {id, Enum.max(times, DateTime)}
  end

  # `{job args, entries}` of the waiting renames of other rows away from the
  # paths of `landed`, oldest first, at most `@left_jobs`.
  defp waiting_left(vault_id, landed, seen) do
    owners = Enum.group_by(landed, &elem(&1, 2), &elem(&1, 0))

    from([j, e] in entries_query(vault_id, "old_path_hmac", Map.keys(owners)),
      select: {e.value, fragment("? - 'targets'", j.args), j.inserted_at}
    )
    |> in_states(@waiting_states)
    |> Repo.all()
    |> Enum.reject(fn {entry, _job, _at} ->
      entry["target_id"] in owners[entry["old_path_hmac"]] or entry_key(entry) in seen
    end)
    |> Enum.map(fn {entry, job, inserted_at} -> {stamp_renamed_at(job, inserted_at), entry} end)
    # A chain waits as its next page and as its sweep: once is enough.
    |> Enum.uniq_by(fn {job, entry} -> {job["renamed_at"], entry_key(entry)} end)
    |> Enum.group_by(fn {job, _} -> Map.take(job, ~w(renamed_at vault_id seq folder_move)) end)
    |> Enum.sort_by(fn {job, _} -> renamed_at(job) end, DateTime)
    |> Enum.take(@left_jobs)
    # Its own run counts and logs what is wrong with an entry; a sweep does not.
    |> Enum.map(fn {job, found} ->
      {Map.put(job, "sweep", true), Enum.map(found, &elem(&1, 1))}
    end)
  end

  # A page's folder entries to rewrite targets, in a constant number of
  # queries: `entry_paths/4` for the old paths, then
  # `Rewriter.build_folder_targets/3`. An entry whose old path cannot be
  # recovered, or whose row is gone, is skipped, so it never stops
  # the rest of the folder's rewrite (the per-note chain discards instead).
  # Returns `{targets, lost, gone}`, the last two as counts.
  defp folder_targets(user, vault, entries, folder_move) do
    paths = entry_paths(user, vault, entries, folder_move)

    {moves, lost} =
      entries
      |> Enum.map(&{&1.kind, &1.id, paths[path_key(&1)]})
      |> Enum.split_with(fn {_kind, _id, path} -> is_binary(path) end)

    {targets, gone} = Rewriter.build_folder_targets(user, vault, moves)

    {targets, length(lost), length(gone)}
  end

  # `rename_paths/3` of a page's `entries`. One that its folder's move leaves
  # unknown was renamed since: its row's other renames say where it was, one
  # more `oban_jobs` read for the page, and only then.
  defp entry_paths(user, vault, entries, folder_move) do
    paths = rename_paths(user, vault, Enum.map(entries, &Map.put(&1, :folder_move, folder_move)))
    lost = for e <- entries, folder_move, not is_map_key(paths, path_key(e)), uniq: true, do: e.id

    vault.id
    |> renames_of([], lost)
    |> then(&rename_paths(user, vault, &1))
    |> Map.merge(paths)
  end

  defp old_folder(user, %{"folder_id" => fid, "ciphertext" => ct_b64, "nonce" => nonce_b64}) do
    with {:ok, ct} <- decode_b64(ct_b64),
         {:ok, nonce} <- decode_b64(nonce_b64),
         # Not `:error`: the page's links would never be rewritten.
         dek = Crypto.dek!(user),
         aad = Crypto.aad_for_row("oban_rewrite_note_links", "old_folder", fid),
         {:ok, path} <- Envelope.decrypt(ct, nonce, dek, aad) do
      {:ok, path}
    else
      _ -> :error
    end
  end

  defp old_folder(_user, _move), do: :error

  # Folder entries with both HMACs decoded. Entries are server-built, so a
  # malformed or keyless one is a bug: it is skipped, never allowed to fail the
  # page and, after retries, discard the chain. Every page and the sweep
  # repeat the entries, so only the chain head's first page logs (ids only)
  # and counts them. An Oban retry of that page counts them again.
  defp decoded_entries(entries, args) do
    {good, bad} =
      Enum.reduce(entries, {[], []}, fn e, {good, bad} ->
        with {:ok, path_hmac} <- decode_b64(e["old_path_hmac"]),
             {:ok, basename_hmac} <- decode_b64(e["old_basename_hmac"]) do
          entry = %{kind: kind_from(e["target_kind"]), id: e["target_id"], args: e}
          {[Map.merge(entry, %{path_hmac: path_hmac, basename_hmac: basename_hmac}) | good], bad}
        else
          {:discard, :invalid_hmac_base64} -> {good, [e["target_id"] | bad]}
        end
      end)

    if bad != [] and args["cursor"] in [nil, @start_cursor] and args["sweep"] != true do
      Logger.warning(
        "link rewrite skipped a malformed folder entry",
        Metadata.with_category(:warning, :sync, target_id: hd(bad), total_count: length(bad))
      )

      count_failed(:invalid_hmac_base64, length(bad))
    end

    Enum.reverse(good)
  end

  defp count_failed(_reason, 0), do: :ok

  defp count_failed(reason, n),
    do: :telemetry.execute([:engram, :links, :rewrite, :failed], %{count: n}, %{reason: reason})

  # Chain terminated. A plain run schedules one delayed sweep to catch any
  # edge that indexed in after this walk started (see moduledoc). A sweep
  # run terminates quietly — no third pass.
  defp maybe_enqueue_sweep(%{"sweep" => true}), do: :ok

  defp maybe_enqueue_sweep(args) do
    args
    |> Map.put("cursor", @start_cursor)
    |> Map.put("sweep", true)
    |> new(schedule_in: @sweep_delay_seconds, priority: priority(args))
    |> Oban.insert()
    |> case do
      {:ok, _job} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp priority(%{"targets" => _}), do: @folder_priority
  defp priority(_args), do: 0

  defp kind_from("attachment"), do: :attachment
  defp kind_from(_), do: :note

  defp decode_b64(b64) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:discard, :invalid_hmac_base64}
    end
  end

  # A missing key is as malformed as a bad encoding.
  defp decode_b64(_missing), do: {:discard, :invalid_hmac_base64}

  defp load_user(user_id) do
    case Repo.get(Engram.Accounts.User, user_id) do
      nil -> {:discard, :user_deleted}
      user -> {:ok, user}
    end
  end

  defp load_vault(user, vault_id) do
    case Vaults.get_vault(user, vault_id) do
      {:ok, vault} -> {:ok, vault}
      {:error, :not_found} -> {:discard, :vault_deleted}
    end
  end

  defp build_target(user, vault, kind, target_id, old_path) do
    case Rewriter.build_target(user, vault, kind, target_id, old_path) do
      {:ok, target} -> {:ok, target}
      # Renamed row deleted (or renamed again and gone) before we ran —
      # nothing coherent to rewrite toward; a later rename enqueues its own job.
      {:error, :target_gone} -> {:discard, :target_gone}
    end
  end

  # The old path of a single rename, whose args never hold it in plaintext
  # (T3.2): from the tombstone at the old path, or the args' own ciphertext, for
  # a rename in place, AAD-bound to target_id so one job's cannot be replayed
  # onto another. A DEK rotation between enqueue and run makes a
  # ciphertext undecryptable, which discards too (rare; any later rename
  # enqueues its own fresh job).
  defp recover_old_path(user, vault, args) do
    [entry] = decoded_entries([args], args)

    case rename_paths(user, vault, [Map.put(entry, :folder_move, nil)])[path_key(entry)] do
      nil -> {:discard, :old_path_unrecoverable}
      path -> {:ok, path}
    end
  end

  defp args_old_path(user, %{
         "old_path_ciphertext" => ct_b64,
         "old_path_nonce" => nonce_b64,
         "target_id" => target_id
       }) do
    with {:ok, ct} <- decode_b64(ct_b64),
         {:ok, nonce} <- decode_b64(nonce_b64),
         # Not a discard: a key that does not load now loads on the retry.
         dek = Crypto.dek!(user),
         aad = Crypto.aad_for_row("oban_rewrite_note_links", "old_path", target_id),
         {:ok, path} <- Envelope.decrypt(ct, nonce, dek, aad) do
      {:ok, path}
    else
      _ -> {:discard, :old_path_unrecoverable}
    end
  end

  defp args_old_path(_user, _args), do: {:discard, :old_path_unrecoverable}

  # The target with `:ages`, what `source_id` lets it take, from the note's
  # `Rewriter.older_links/1`: how many of its links are old enough for this
  # rename (`:older_links`), and how many if the name stayed free
  # (`:free_links`). Neither counts links older than an earlier rename of the
  # same path that still waits (`since`).
  defp aged(target, source_id, args, since, taken) do
    case renamed_at(args) do
      nil ->
        target

      until ->
        Map.put(target, :ages, fn target, older ->
          times = Map.get(older, {source_id, target.old_basename_hmac}, %{})

          target
          |> Map.merge(%{
            older_links: counts(times, &(not before?(&1, since) and before?(&1, until))),
            free_links: counts(times, &(not before?(&1, since))),
            taken_since: fn -> MapSet.member?(taken.(), target.id) end,
            source_note_id: source_id
          })
          |> Map.merge(past_meaning(target, times, until))
        end)
    end
  end

  # A link written after the rename is not judged by the vault before it.
  defp past_meaning(%{history: history}, times, until) do
    %{
      written: Map.new(times, fn {spelling, at} -> {spelling, Enum.uniq(at)} end),
      meant: fn target, written ->
        if before?(written, until), do: history.(target, written), else: :unknown
      end
    }
  end

  defp past_meaning(_target, _times, _until), do: %{}

  # `targets` with the note's link times as they are now: another node's job may
  # have written this note since the page was read. One probe of `note_links` by
  # source note.
  defp with_ages(user, vault, source_id, targets) do
    hmacs = for %{ages: _} = t <- targets, uniq: true, do: t.old_basename_hmac

    older =
      if hmacs == [],
        do: %{},
        else:
          user
          |> Rewriter.linked_basenames(vault, [source_id], hmacs)
          |> Rewriter.older_links()

    Enum.map(targets, fn
      %{ages: ages} = target -> ages.(target, older)
      target -> target
    end)
  end

  defp counts(times, fun),
    do: Map.new(times, fn {spelling, at} -> {spelling, Enum.count(at, fun)} end)

  defp before?(_at, nil), do: false
  defp before?(at, bound), do: DateTime.compare(at, bound) == :lt

  # `fn -> MapSet of target ids` whose old name another row took since the
  # rename and has let go: deleted or REST-renamed (a tombstone), or moved in
  # place by a rename that queued its own rewrite. An Obsidian move in place
  # leaves no trace. Answered on first use, once for all of a page's targets;
  # too many deletes to read counts every name as taken.
  defp taken_once(user, vault, targets, args) do
    key = {__MODULE__, make_ref()}

    fn ->
      with nil <- Process.get(key) do
        taken = taken_since(user, vault, targets, args)
        Process.put(key, taken)
        taken
      end
    end
  end

  defp taken_since(user, vault, targets, args) do
    until = renamed_at(args)

    deleted =
      Map.new(Enum.uniq_by(targets, & &1.kind), fn %{kind: kind} ->
        {kind, Links.names_deleted_since(user, vault, kind, args["seq"])}
      end)

    names = targets |> Enum.map(&Base.encode64(&1.old_basename_hmac)) |> Enum.uniq()

    renamed =
      for {name, id, at} <- rewrite_entries(vault.id, "old_basename_hmac", names),
          DateTime.compare(at, until) == :gt,
          do: {Base.decode64!(name), id}

    holders = Enum.group_by(renamed, &elem(&1, 0), &elem(&1, 1))

    deleted =
      Map.new(deleted, fn
        {kind, :unknown} -> {kind, :unknown}
        {kind, rows} -> {kind, Enum.group_by(rows, &elem(&1, 0), &elem(&1, 1))}
      end)

    for target <- targets,
        deleted[target.kind] == :unknown or
          Enum.any?(
            Map.get(deleted[target.kind], target.old_basename_hmac, []) ++
              Map.get(holders, target.old_basename_hmac, []),
            &(&1 != target.id)
          ),
        into: MapSet.new(),
        do: target.id
  end

  # `{key value, target_id, renamed_at}` for each entry of the vault's rewrite
  # jobs (in `states`, if given) whose `key` is in `values`: a single job's args, or each of a
  # folder chain's targets.
  defp rewrite_entries(vault_id, key, values, states \\ nil) do
    from([j, e] in entries_query(vault_id, key, values),
      select:
        {fragment("? ->> ?", e.value, type(^key, :string)),
         fragment("? ->> 'target_id'", e.value), fragment("? ->> 'renamed_at'", j.args),
         j.inserted_at}
    )
    |> in_states(states)
    |> Repo.all()
    |> Enum.map(fn {value, id, iso, inserted_at} ->
      {value, id, renamed_at(%{"renamed_at" => iso}) || inserted_at}
    end)
  end

  defp entries_query(vault_id, key, values) do
    from([_j, e] in vault_entries(vault_id),
      where:
        fragment(
          "? ->> ? = ANY(?)",
          e.value,
          type(^key, :string),
          type(^values, {:array, :string})
        )
    )
  end

  defp vault_entries(vault_id) do
    from(j in Oban.Job,
      cross_lateral_join:
        e in fragment(
          "jsonb_array_elements(COALESCE(? -> 'targets', jsonb_build_array(?)))",
          j.args,
          j.args
        ),
      on: true,
      # `oban_jobs_args_index` (GIN). The key is this worker's own, so the
      # read is this vault's rewrite jobs and no other job's.
      where: fragment("? @> ?", j.args, ^%{@vault_key => vault_id})
    )
  end

  # Cast to text so no `state` index competes with the args one.
  defp in_states(query, nil), do: query

  defp in_states(query, states),
    do: where(query, [j], fragment("?::text = ANY(?)", j.state, type(^states, {:array, :string})))

  # `%{old_path_hmac => renamed_at}` of the newest rename of each path by
  # ANOTHER row that is older than this job's and still waiting (a chain, its
  # successor or its sweep). A second job for the same row never bounds it.
  # One read for the page. `own` is this job's `%{old_path_hmac => target_id}`.
  defp earlier_renames(%{"vault_id" => vault_id} = args, own) do
    case renamed_at(args) do
      nil ->
        %{}

      until ->
        for {hmac, id, at} <-
              rewrite_entries(vault_id, "old_path_hmac", Map.keys(own), @waiting_states),
            own[hmac] != id and before?(at, until),
            reduce: %{} do
          acc -> Map.update(acc, hmac, at, &Enum.max([&1, at], DateTime))
        end
    end
  end

  # `{source_id, targets}` pairs: each linking note is written once. Returns why
  # the ones that failed did, as `telemetry_failure_reason/1`.
  defp rewrite_each(user, vault, pairs) do
    Enum.flat_map(pairs, fn {source_id, targets} ->
      result =
        try do
          targets = with_ages(user, vault, source_id, targets)
          Rewriter.rewrite_source_note(user, vault, source_id, targets)
        rescue
          # Every note after this one is refused too: the job runs again.
          e in Engram.Crypto.RotationInProgressError -> reraise e, __STACKTRACE__
          e -> {:error, e}
        catch
          kind, reason -> {:error, {kind, reason}}
        end

      case result do
        {:ok, _} ->
          []

        {:error, reason} ->
          label = telemetry_failure_reason(reason)

          Logger.warning(
            "link rewrite failed for source note",
            Metadata.with_category(:warning, :sync,
              note_id: source_id,
              target_id: if(match?([_], targets), do: hd(targets).id),
              # Full error_kind detail (exception module etc.) — logs are
              # not cardinality-bound the way the metric label below is.
              reason: inspect(Engram.Telemetry.error_kind(reason))
            )
          )

          :telemetry.execute([:engram, :links, :rewrite, :failed], %{count: 1}, %{reason: label})
          [label]
      end
    end)
  end

  @doc false
  # This event's :reason becomes a Prometheus label (PromEx.Indexing), whose
  # cardinality contract is "closed enums only". Telemetry.error_kind/1
  # alone maps unknown exceptions to their struct module — an open set — so
  # the emit site buckets here: known pipeline atoms pass through, any
  # exception becomes :exception, everything else :other.
  @spec telemetry_failure_reason(term()) ::
          :decrypt_failed
          | :exception
          | :head_advanced
          | :invalid_hmac_base64
          | :old_path_unrecoverable
          | :other
          | :path_undecryptable
          | :room_gone
          | :target_gone
          | :version_conflict
  def telemetry_failure_reason(reason) do
    case Engram.Telemetry.error_kind(reason) do
      kind when kind in @failure_reasons -> kind
      _ -> if match?(%{__exception__: true}, reason), do: :exception, else: :other
    end
  end
end
