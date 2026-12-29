defmodule Engram.Workers.ExtractNoteLinks do
  @moduledoc """
  Oban worker: prompt edge extraction — `[[wikilink]]`/`![[embed]]` and the
  markdown `[label](target.md)` form (#1302) — split off
  the embed pipeline (#648 latency pair, lever 1).

  Historically `note_links` rows were written only inside the indexing pass
  (`Indexing.index_note/2`), which rides EmbedNote's 30s trailing debounce and
  the Voyage budget gate — so a rename inside that window found no referrer
  edge and fell back to the +60s sweep. This job runs the cheap half only
  (regex parse + HMAC resolve + delete/insert; NO embedding, NO Qdrant) within
  ~#{2}s of content landing server-side.

  This job is the ONLY writer of a note's own outgoing edges. The indexing
  pass used to re-parse and re-write them on every embed, which doubled the
  parse cost and read the stale facade (see `extract/1`), so it could undo
  a rewrite's repair. With no second writer there is no backstop either,
  hence the generous `max_attempts`: a run that exhausts them leaves the
  edges stale until the note's next edit.

  Leading-edge debounce: `new_debounced/3` schedules ~2s out and dedups per
  note over `[:available, :scheduled]` ONLY. A write from an MCP tool or an
  external REST caller (`now? = true`, see `Notes.commit_opts/2`) is a whole
  note, not a burst of keystrokes, so its job is available at once; the same
  unique still folds a second such write into a job not yet running. The job reads CURRENT content at
  run time, so edits landing inside the window are covered by the pending run;
  an edit during an `:executing` run inserts a fresh job (states deliberately
  exclude `:executing`/`:retryable`). No trailing `replace:` — first-edit
  latency is the product requirement, and a run always extracts the newest
  content anyway, so there is nothing for a trailing reschedule to improve.

  Bulk callers (batch upsert) enqueue via `Oban.insert_all`, which ignores
  `unique` — duplicate jobs for one note converge (idempotent, serialized).
  Callers that want the debounce/coalescing guarantee MUST go through
  `new_debounced/3` — the `unique` opt lives only there, not on the `use`
  opts below, so a raw `new/1` call enqueues without dedup.

  `unique` is set per-call in `new_debounced/3`, not in the `use` opts below:
  Oban's compile-time linter (`Oban.Worker.__after_compile__/2`) unconditionally
  warns whenever a static `unique: [states: ...]` omits any of its `:incomplete`
  group (`suspended/available/scheduled/executing/retryable`) — which is exactly
  what excluding `:executing` (the whole point above) does, and there's no
  library escape hatch for that warning. Passing `unique:` as a `new/2` call-time
  opt (an officially documented pattern, see `Oban.Job.new/2` docs) carries the
  same runtime semantics without tripping that check — `--warnings-as-errors`
  gates `mix compile` in CI (`.github/workflows/verify.yml`).

  T3.2: args carry the note id only.
  """
  use Oban.Worker,
    queue: :indexing,
    max_attempts: 10

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Crypto
  alias Engram.Crypto.RotationGate
  alias Engram.Links
  alias Engram.Links.CanvasLinks
  alias Engram.Logger.DecryptFailure
  alias Engram.Notes.Note
  alias Engram.Repo
  alias Engram.Vaults.Vault
  alias Engram.Workers.BackgroundPriority
  alias Engram.Workers.RewriteNoteLinks

  @repair_window_seconds 600
  @start_cursor "00000000-0000-0000-0000-000000000000"

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    :ok = BackgroundPriority.demote()

    case load(args) do
      {:discard, _reason} = discard ->
        discard

      {:ok, %Note{} = note, tail, vault} ->
        # One fresh users read serves both the rotation gate and the DEK. A
        # deleted user cascades their notes, so the fetch above discards first.
        user = Accounts.get_user!(note.user_id)

        RotationGate.run_job(fn ->
          with :ok <- RotationGate.check_user(user), do: extract(note, tail, user, vault)
        end)
    end
  end

  # The note (with its tail) and its vault, in ONE tenant transaction instead
  # of one each. A legacy job has no tenant to open it with, so its reads
  # scope themselves.
  defp load(%{"user_id" => user_id} = args) when is_binary(user_id),
    do: Repo.with_tenant!(user_id, fn -> with_vault(fetch(args)) end)

  defp load(args), do: with_vault(fetch(args))

  # Missing vault = orphaned note (same rule as EmbedNote): nothing to do.
  #
  # Tenant-scoped: `vaults` carries FORCE ROW LEVEL SECURITY, so unscoped
  # this returns nil for a vault that exists and the job discards as
  # "orphaned". Re-entrant inside `load/1`'s block.
  defp with_vault({:ok, note, tail}) do
    case Repo.with_tenant!(note.user_id, fn -> Repo.get(Vault, note.vault_id) end) do
      nil -> {:discard, "vault #{note.vault_id} not found for note #{note.id}"}
      %Vault{} = vault -> {:ok, note, tail, vault}
    end
  end

  defp with_vault(discard), do: discard

  # With a tenant in the args, the row and its tail come from one statement
  # (authoritative_content/3 then does not read the row again). A legacy job
  # has no tenant: tail nil, and authoritative_content/2 reads it.
  defp fetch(%{"user_id" => user_id, "note_id" => note_id}) when is_binary(user_id),
    do: Engram.Notes.fetch_note_with_tail_for_worker(note_id, user_id)

  defp fetch(args) do
    with {:ok, note} <- Engram.Notes.fetch_note_for_worker_job(args), do: {:ok, note, nil}
  end

  # notes.content is the REST/search FACADE: since #1141 it is only
  # materialized from the CRDT doc at checkpoint, so it lags a live doc write
  # (#1159, `Engram.Notes.authoritative_content/2`). A rewrite's
  # `Rewriter.finish/4` writes its edges from the doc's text and leaves the
  # facade alone; re-deriving them from the facade would clobber its repair
  # (#1280). So the text comes from the authority, decrypting one copy of the
  # note (`Engram.Notes.current_text/3`; a 1.4 MB note used to pay a body
  # decrypt plus a state decrypt and doc rebuild on every edit). A legacy job
  # read no tail, so it resolves as before.
  defp current_text(user, note, nil) do
    with {:ok, decrypted} <- Crypto.maybe_decrypt_note_fields(note, user),
         do: Engram.Notes.authoritative_content(user, decrypted)
  end

  defp current_text(user, note, tail), do: Engram.Notes.current_text(user, note, tail)

  defp extract(note, tail, user, vault) do
    case current_text(user, note, tail) do
      {:ok, content} ->
        parsed = CanvasLinks.extract(content, Engram.Notes.type_path(user, note))
        opts = written_at(note, tail)
        basenames = Links.replace_links_basenames(user, vault, note.id, parsed, opts)
        :ok = repair_rename_danglers(user, vault, note.id, parsed, basenames)
        :ok

      {:error, reason} ->
        DecryptFailure.log("extract_links_decrypt_failed", reason,
          user_id: note.user_id,
          note_id: note.id
        )

        {:error, reason}
    end
  end

  # With no tail the row read with the text holds the note's last write, so a
  # new link's age (`Engram.Links.LinkAge`) costs no second read.
  defp written_at(note, []), do: [written_at: fn -> note.updated_at end]
  defp written_at(_note, _tail), do: []

  @doc """
  Leading-edge debounced job (~2s, `:link_extract_delay_seconds` app env key),
  or available at once when `now?` (an agent or API write). `priority` is the
  write's link rank (`EmbedNote.links_priority/1`): a bulk create's
  extraction goes behind every live one.
  """
  # `user_id` is REQUIRED and positional, not an option: `notes` is
  # RLS-scoped, the worker cannot discover the tenant from the note it is
  # trying to read, and making this optional would let a call site silently
  # keep enqueueing jobs that discard.
  #
  # Here the arity change alone is enough — there is no `/1` left, so a stale
  # caller fails to COMPILE. `EmbedNote` keeps an `opts` default, so its
  # `/2` still exists and it needs an `is_binary(user_id)`
  # guard to get an equivalent (runtime) failure instead of a keyword list
  # landing in `args.user_id`.
  #
  # `unique: keys: [:note_id]` is unchanged on purpose — dedup must stay keyed
  # on the note alone, or the same note could collect one job per key shape.
  @spec new_debounced(binary(), binary(), boolean(), non_neg_integer()) :: Ecto.Changeset.t()
  def new_debounced(note_id, user_id, now? \\ false, priority \\ 0) do
    # `now?`: no `schedule_in` at all, so the job is inserted `available`
    # rather than `scheduled` for a stager tick to promote.
    delay = if now?, do: [], else: [schedule_in: extract_delay_seconds()]

    new(
      %{note_id: note_id, user_id: user_id},
      [priority: priority, unique: Engram.Jobs.unique({__MODULE__, :debounced})] ++ delay
    )
  end

  defp extract_delay_seconds,
    do: Application.get_env(:engram, :link_extract_delay_seconds, 2)

  # #648 lever 2 — bind-time rename repair. A freshly-extracted edge that
  # lands DANGLING may be explained by a recent rename: the referrer's edge
  # simply didn't exist when RewriteNoteLinks walked (and, for arrivals later
  # than rename+60s, when its sweep re-walked). The durable evidence for
  # every rewriting rename origin (REST tombstone-backed, CRDT
  # ciphertext-backed, folder cascade, attachment move) is the original
  # oban_jobs row, retained 1 day by the Pruner (the window is 10 min),
  # args already in the exact T3.2 shape (ids + b64 HMACs/ciphertext). Re-enqueue those args verbatim
  # with the cursor reset and "sweep" => true:
  #   * "sweep" => true makes the repair chain terminate WITHOUT enqueueing
  #     another sweep (RewriteNoteLinks.maybe_enqueue_sweep/1) — one walk.
  #   * a single rename gets one repair per renamed file. Its insert-time unique
  #     on [target_id, old_basename_hmac, old_path_hmac] over
  #     available/scheduled collapses concurrent repairs AND defers to the
  #     rename's own still-pending sweep (identical work, already scheduled).
  #   * a folder's rename gets one repair for this note, whatever the number of
  #     its links (`RewriteNoteLinks.folder_repairs/5`, with its own unique).
  #     A pending sweep of the folder's chain does not stop it: that costs one
  #     more pass over one note, and both rewrites are idempotent.
  #     Chain successors insert via plain new/1 and are unaffected.
  # Loop-safety: a repair rewrite changes content → re-extraction produces
  # edges under the NEW basename hmac → no window match → terminates. A no-op
  # rewrite persists nothing → no re-extraction → no re-trigger. An edit does
  # extract again: a folder's repair that already ran for the same links is then
  # not repeated, and no repair keeps the window open (`newest_renames/3`).
  # Plugin/Obsidian-origin renames never enqueued a rewrite (one-rewriter
  # invariant) → no evidence row → correctly never repaired here.
  # The rename evidence is probed first, for every name this note links: a
  # write with no recent rename on any of them (nearly all writes) resolves
  # nothing. Only names with evidence are resolved, to keep the danglers.
  defp repair_rename_danglers(user, vault, note_id, parsed, basenames) do
    names = Enum.map(basenames, &Base.encode64/1)
    paths = user |> Links.named_path_hmacs(parsed) |> Enum.map(&Base.encode64/1)

    case recent_renames(names, paths, user.id, vault.id) do
      [] ->
        :ok

      renames ->
        hmacs = renames |> Enum.map(&Base.decode64!(&1.name_hmac)) |> Enum.uniq()

        dangling =
          user
          |> Links.dangling_basenames(vault, parsed, hmacs)
          |> MapSet.new(&Base.encode64/1)

        {in_folders, single} =
          renames
          |> Enum.filter(&MapSet.member?(dangling, &1.name_hmac))
          |> Enum.split_with(& &1.folder?)

        Enum.each(single, &enqueue_repair(single_repair(&1, user.id, vault.id)))

        in_folders
        |> Enum.map(&{rename_args(&1, user.id, vault.id), &1.entry})
        |> then(
          &RewriteNoteLinks.folder_repairs(user, vault, note_id, &1, @repair_window_seconds)
        )
        |> Enum.each(&enqueue_repair/1)
    end
  end

  # The recent rewrite jobs (ANY state, completed included) that may explain a
  # dangler, one per moved file. For each basename: the newest rename away from
  # each path in `paths_b64`, which the note's own links name, and the newest
  # of the others, for a link that names no path. Only the newest of all would
  # miss `[[a/x]]` once `x` was renamed again after its folder moved (#3471).
  # The note's links bound how many come back, not the folder that moved.
  # One query per evidence shape for all danglers (first sync makes most links
  # dangling; this was one query each, #1877). oban_jobs is not a tenant table;
  # user/vault are filtered as args (JSONB ->>, as Engram.Jobs.reject_pending/3
  # does). `= ANY` on the hmac expression still uses
  # oban_jobs_rewrite_note_links_old_basename_hmac_index.
  defp recent_renames([], _paths_b64, _user_id, _vault_id), do: []

  defp recent_renames(hmacs_b64, paths_b64, user_id, vault_id) do
    cutoff = DateTime.add(DateTime.utc_now(), -@repair_window_seconds, :second)
    named = MapSet.new(paths_b64)

    # Folder rows first: the sort is stable, and a repair an older release
    # queued for the same rename lacks the chain's `folder_move`.
    [
      {true, folder_renames(hmacs_b64, user_id, vault_id, cutoff)},
      {false, note_renames(hmacs_b64, user_id, vault_id, cutoff)}
    ]
    |> Enum.flat_map(fn {folder?, renames} ->
      for r <- newest_renames(renames, paths_b64, cutoff), do: Map.put(r, :folder?, folder?)
    end)
    |> Enum.sort_by(& &1.at, {:desc, DateTime})
    |> Enum.uniq_by(&{&1.name_hmac, if(&1.path_hmac in named, do: &1.path_hmac)})
  end

  # By the rename's own time, which also ends the window: a repair (and a sweep)
  # repeats an older rename in a newer row, and judged by that row's age each
  # edit would keep the window open. `renames` bounds the rows by insert time,
  # never earlier than the rename's.
  defp newest_renames(renames, paths_b64, cutoff) do
    Repo.all(
      from(r in subquery(renames),
        where:
          fragment("COALESCE(?::timestamptz AT TIME ZONE 'UTC', ?)", r.renamed_at, r.queued) >
            type(^cutoff, :utc_datetime_usec),
        distinct: [
          r.name_hmac,
          fragment(
            "CASE WHEN ? = ANY(?) THEN ? END",
            r.path_hmac,
            type(^paths_b64, {:array, :string}),
            r.path_hmac
          )
        ],
        order_by: [
          desc:
            fragment("COALESCE(?::timestamptz AT TIME ZONE 'UTC', ?)", r.renamed_at, r.queued),
          desc: r.queued
        ],
        select: %{
          entry: r.entry,
          name_hmac: r.name_hmac,
          path_hmac: r.path_hmac,
          renamed_at: r.renamed_at,
          seq: r.seq,
          folder_move: r.folder_move,
          queued: r.queued,
          at:
            type(
              fragment("COALESCE(?::timestamptz AT TIME ZONE 'UTC', ?)", r.renamed_at, r.queued),
              :utc_datetime_usec
            )
        }
      )
    )
  end

  # The job's rename time rides along (#3155), its insert time for a job queued
  # before there was one. So does the old path of a folder that moved without a
  # cascade, the only trace of its notes' old paths (#3471); a job without it
  # gets no key. Equal for every file of one rename.
  defp rename_args(rename, user_id, vault_id) do
    move = if rename.folder_move, do: %{"folder_move" => rename.folder_move}, else: %{}

    head(user_id, vault_id)
    |> Map.put("renamed_at", rename.renamed_at || DateTime.to_iso8601(rename.queued))
    |> Map.put("seq", rename.seq)
    |> Map.merge(move)
  end

  defp note_renames(hmacs_b64, user_id, vault_id, cutoff) do
    from(j in Oban.Job,
      where: j.worker == "Engram.Workers.RewriteNoteLinks",
      where: j.inserted_at > ^cutoff,
      where:
        fragment(
          "? ->> 'old_basename_hmac' = ANY(?)",
          j.args,
          type(^hmacs_b64, {:array, :string})
        ),
      where: fragment("? ->> 'user_id' = ?", j.args, ^to_string(user_id)),
      where: fragment("? ->> 'vault_id' = ?", j.args, ^to_string(vault_id)),
      select: %{
        entry: j.args,
        name_hmac: fragment("? ->> 'old_basename_hmac'", j.args),
        path_hmac: fragment("? ->> 'old_path_hmac'", j.args),
        renamed_at: fragment("? ->> 'renamed_at'", j.args),
        seq: fragment("? -> 'seq'", j.args),
        folder_move: fragment("? -> 'folder_move'", j.args),
        queued: j.inserted_at
      }
    )
  end

  # A folder rename queues ONE chain whose args list every moved note under
  # "targets" (`RewriteNoteLinks.new_for_folder/3`). The matched entries come
  # back as the per-note args the repair re-enqueues, so the repair rewrites
  # toward that one row. Chain heads only (cursor at the start: the first
  # page and its sweep), as every successor repeats the same targets. The
  # containment on args uses `oban_jobs_args_index` (GIN). `"targets" => []`
  # adds the GIN key `targets` (an empty array is contained in any array), so
  # only folder chains match, not every rewrite head the vault kept for a day.
  # A late note's repair repeats some of a chain's targets: the chain's own row
  # is still there, so it is not read.
  defp folder_renames(hmacs_b64, user_id, vault_id, cutoff) do
    probe = Map.put(head(user_id, vault_id), "targets", [])

    from(j in Oban.Job,
      join: t in fragment("jsonb_array_elements(? -> 'targets')", j.args),
      on: true,
      where: j.worker == "Engram.Workers.RewriteNoteLinks",
      where: j.inserted_at > ^cutoff,
      where: fragment("? @> ?", j.args, type(^probe, :map)),
      where: is_nil(fragment("? -> 'source_note_id'", j.args)),
      where:
        fragment(
          "? ->> 'old_basename_hmac' = ANY(?)",
          t.value,
          type(^hmacs_b64, {:array, :string})
        ),
      select: %{
        entry: t.value,
        name_hmac: fragment("? ->> 'old_basename_hmac'", t.value),
        path_hmac: fragment("? ->> 'old_path_hmac'", t.value),
        renamed_at: fragment("? ->> 'renamed_at'", j.args),
        seq: fragment("? -> 'seq'", j.args),
        folder_move: fragment("? -> 'folder_move'", j.args),
        queued: j.inserted_at
      }
    )
  end

  defp head(user_id, vault_id),
    do: %{
      "user_id" => to_string(user_id),
      "vault_id" => to_string(vault_id),
      "cursor" => @start_cursor
    }

  # A single rename's args again, cursor reset. "note" is the pre-kind default.
  defp single_repair(rename, user_id, vault_id) do
    %{"target_kind" => "note"}
    |> Map.merge(rename_args(rename, user_id, vault_id))
    |> Map.merge(rename.entry)
    |> Map.merge(%{
      "cursor" => @start_cursor,
      "sweep" => true,
      RewriteNoteLinks.vault_key() => to_string(vault_id)
    })
    |> RewriteNoteLinks.new(
      unique: Engram.Jobs.unique({RewriteNoteLinks, :repair}, period: @repair_window_seconds)
    )
  end

  defp enqueue_repair(job) do
    :telemetry.execute([:engram, :links, :repair_enqueued], %{count: 1}, %{origin: :extract})
    Engram.Notes.Enqueue.enqueue(job, "rewrite_note_links")
  end
end
