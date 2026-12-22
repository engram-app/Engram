defmodule Engram.Notes.BodyDriftAudit do
  @moduledoc """
  Read-only drift audit for "store the note body once" (SQL phase 2, B0
  gate; spec `docs/superpowers/specs/2026-12-12-sql-phase2-db-cleanup-perf-design.md`
  section 3). For every live note, then every trashed note that still has a
  stored body, it derives the text from the stored CRDT
  state (`Engram.Notes.CrdtText`, one native call) and compares it with the
  decrypted `content_ct`. Each mismatch is classified by
  `Engram.Notes.BodyDrift.classify/3` (the classifier the B1 read-path
  shadow uses too). Pass: `unexplained` is 0. An unexplained mismatch is a
  fail, root-caused before B2.

  Counted, never printed: no content, title or path leaves this module, and
  note ids appear only as `Engram.Crypto.HMAC.hash_id/1` digests (in logs
  and in `mismatch_ids`). The one raw id in the result is `last_id`, the
  resume cursor, which the operator passes back as `after_id:`.

  What it reports (`run/1`):

    * `kinds`: live notes and stored text bytes per kind (`:text` markdown,
      `:canvas`, `:other` for non-projectable paths, which keep `content_ct`).
    * `compared` / `matched` / `mismatched`: projectable notes with a state
      and no tail. `classes` counts the mismatches by class
      (`t:Engram.Notes.BodyDrift.class/0`).
    * `unexplained`: the gate metric, mismatches no known cause explains.
      `mismatches` breaks them down by kind and size bucket and
      `mismatch_ids` lists the first #{100} as HMAC digests.
    * `tail`: notes with state AND update-log rows. The stored body lags the
      tail by design, so these compare the state-only text and count apart
      (`matched`, `mismatched`, `unexplained`). A checkpoint writes both
      columns together, so `tail.unexplained` is drift too: it must be 0.
    * `canvas_blank_with_body`: notes, tail or not, whose board is only in
      `content_ct`. Explained, but dropping `content_ct` would lose the
      board, so it must be 0 too.
    * `frontmatter_lost_comment`, `frontmatter_lost_repeated_key`,
      `frontmatter_lost_number_text`, `frontmatter_lost_other_text`: notes,
      tail or not, whose YAML comment, other value of a repeated key, number
      as written, or text the check cannot read is only in `content_ct`. Each
      must be 0 too.
    * `tail_only`: no state, tail rows and no stored body (genesis inserts,
      #1339): nothing to compare until a checkpoint, and nothing to lose.
    * `null_state_with_content`: live projectable notes with no state and a
      non-empty body, tail or not: the body may be the only copy. Must be 0
      before the read switch (item 6).
    * `not_projectable` / `empty`: live notes with nothing to compare (kept in
      `content_ct`, or no state and no body).
    * `live`: every live note, counted on its own once the walk reached the
      end (0 before). Each scanned note is in exactly one of `compared`,
      `tail`, `tail_only`, `not_projectable`, `empty`,
      `null_state_with_content` and `errors`; `scanned` below `live` is a gap.
    * `errors`: reason => count (`:decrypt`, `:unsafe`, `:undecodable`,
      `:owner_missing`, `:no_path` when neither path nor name gives one, so
      its kind is unknown, `:error` for a raise).
    * `gone`: notes hard-deleted, or stripped by the trash purge, between
      their page and their read. No longer there to lose: not in `scanned`,
      not an error.
    * `trashed`: the same counts for soft-deleted notes with a `content_ct`,
      walked after the live ones and never mixed into them. A restore reads
      that body, so every gate must be 0 here too. `total` counts those
      trashed before their walk began (`trashed_from`) and still there at its
      end; `scanned` also holds later ones, so `scanned` below `total` is a
      gap. A rename's old-path tombstone holds an empty body: `empty`.
    * `decode`: per size bucket, derive time p50/p99/max (log2 bins, so the
      percentiles are bin upper bounds) and the largest native peak;
      `decode_by_clients` the same by client-id count (bloated states).

  A note that fails a gate logs one `body drift audit mismatch` warning
  (`note_hmac`, `reason`: the gate, `trashed_` in front for a trashed note),
  the first #{20} per gate and run.

  Paced and gated: `batch:` notes per page (default #{100}), then
  `pause_ms:` (default #{50}), and before each page
  `Engram.Backfill.Throttle.pressure/0` (pool queue, long transactions)
  holds the run until the database is quiet. Writes nothing, starts no room
  or job. Run it on a WORKER node through the maintenance repo. Prod has no
  rpc access: there the `body_drift_audit` flag runs it
  (`Engram.Workers.BodyDriftAuditRun`, in hops through `advance/2`). Where
  there is a shell:

      bin/engram rpc 'Engram.Notes.BodyDriftAudit.run() |> IO.inspect(limit: :infinity)'
      bin/engram rpc 'Engram.Notes.BodyDriftAudit.run(limit: 5000, after_id: "<last_id>") |> IO.inspect()'

  `{:error, :no_maintenance_repo}` where RLS would hide every row.
  """
  import Ecto.Query

  alias Engram.Backfill.Throttle
  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.DataMigration
  alias Engram.Logger.Metadata
  alias Engram.Notes.{BodyDrift, BodyShadow, CrdtText, CrdtUpdateLog, Location, Note}
  alias Engram.Notes.{NoteBody, NoteScan}
  alias Engram.Repo

  require Logger

  @batch 100
  @pause_ms 50
  @hold_ms 5_000
  @progress_every 1_000
  @count_timeout_ms 60_000
  # Hashed ids kept (and logged) for root-causing; the count is exact anyway.
  @max_mismatch_ids 100
  # The counts go on past it; the log only has to name notes to look at.
  @max_logged_per_gate 20
  @only_stored BodyDrift.only_stored()

  @size_buckets [
    {4_096, "<4KB"},
    {65_536, "4-64KB"},
    {1_048_576, "64KB-1MB"},
    {10_485_760, "1-10MB"}
  ]
  @client_buckets [{1, "1"}, {9, "2-9"}, {99, "10-99"}, {999, "100-999"}]

  @doc """
  Scan every live note then every trashed one with a body, or one user's
  (`user_id:`). `after_id:` starts past a live id, `trashed_after_id:` past a
  trashed one with the live walk skipped, and `limit:` caps the notes scanned
  over both, so `last_id` (or `trashed.last_id`) of one run resumes the next.
  Options: `batch:`, `pause_ms:`, `hold_ms:` (wait while the
  database is under pressure), `progress_every:`.
  """
  # No @spec: dialyzer's :underspecs flags `{:ok, map()}` against the result map.
  def run(opts \\ []) do
    with {:ok, {status, acc}} <- scan(opts, start(opts)) do
      log_summary(snapshot(acc), if(status == :walked, do: :completed, else: :limited))
      {:ok, finish(acc)}
    end
  end

  defp start(opts) do
    acc = %{empty() | last_id: opts[:after_id]}

    case opts[:trashed_after_id] do
      nil -> acc
      id -> %{acc | trashed_from: now(), trashed: %{acc.trashed | last_id: id}}
    end
  end

  defp scan(opts, acc) do
    with :ok <- NoteScan.guard() do
      # Every note is compared here; its reads are not shadow samples.
      :ok = BodyShadow.skip_in_this_process()
      handler = {__MODULE__, self()}
      me = self()

      :ok =
        :telemetry.attach(handler, [:engram, :nif, :call, :stop], &__MODULE__.peak_handler/4, me)

      try do
        {:ok, walk_live(opts, acc, Keyword.get(opts, :limit))}
      after
        _ = :telemetry.detach(handler)
      end
    end
  end

  @doc """
  The snapshot of a run that has scanned nothing, for `advance/2`.
  """
  @spec new() :: map()
  def new, do: snapshot(empty())

  @doc """
  One hop of a resumable run: scans on from `snapshot` (first `new/0`) and
  returns the new cumulative snapshot, a small JSON map of counts plus the raw
  `last_id` cursors (to store, never to log). `:walked` means every live and
  trashed note was scanned; `:stopped` that a hook ended the hop first.

  Hooks, both 0-arity: `continue?:` is asked before each page, both after
  each NOTE (100 large notes can outlast a hop, a deploy's grace and the job
  timeout; a hop still scans at least one note), and both while the pressure
  gate holds. Otherwise the options of `run/1`.
  """
  @spec advance(map(), keyword()) ::
          {:walked | :stopped, map()} | {:error, :no_maintenance_repo}
  def advance(snapshot, opts \\ []) do
    acc = restore(snapshot)

    with {:ok, {status, acc}} <- scan(opts, acc), do: {status, snapshot(acc)}
  end

  @doc "The summary line of a run that scanned every note."
  @spec log_completed(map(), keyword()) :: :ok
  def log_completed(snapshot, extra \\ []), do: log_summary(snapshot, :completed, extra)

  @doc false
  # Records the native peak of this process's crdt_text calls (telemetry
  # handlers run in the emitting process).
  def peak_handler(_event, %{native_peak_bytes: peak}, %{nif: :crdt_text}, pid)
      when pid == self(),
      do: Process.put({__MODULE__, :peak}, peak)

  def peak_handler(_event, _measurements, _meta, _pid), do: :ok

  defp empty do
    Map.merge(empty_tally(:live), %{
      live: 0,
      # When the live walk ended and the trashed one began; nil before.
      trashed_from: nil,
      trashed: Map.put(empty_tally(:trashed), :total, 0)
    })
  end

  # What one walk counts. `scope` names whose notes they are.
  defp empty_tally(scope) do
    %{
      scope: scope,
      scanned: 0,
      gone: 0,
      kinds: %{},
      compared: 0,
      matched: 0,
      mismatched: 0,
      unexplained: 0,
      classes: %{},
      mismatches: %{},
      mismatch_ids: [],
      tail: %{matched: 0, mismatched: 0, unexplained: 0},
      tail_only: 0,
      null_state_with_content: 0,
      not_projectable: 0,
      empty: 0,
      canvas_blank_with_body: 0,
      frontmatter_lost_comment: 0,
      frontmatter_lost_repeated_key: 0,
      frontmatter_lost_number_text: 0,
      frontmatter_lost_other_text: 0,
      errors: %{},
      decode: %{},
      decode_by_clients: %{},
      last_id: nil
    }
  end

  # The live notes, then the trashed ones, under one limit and the same hooks.
  # The end of the live walk is in the accumulator (`trashed_from`), so a
  # resumed run goes on in the walk it stopped in.
  defp walk_live(opts, %{trashed_from: nil} = acc, limit) do
    case walk(opts, acc, acc.last_id, limit) do
      {:walked, walked} ->
        left = limit && max(limit - (seen(walked) - seen(acc)), 0)
        live = count(live_notes(opts))
        walk_trashed(opts, %{walked | live: live, trashed_from: now()}, left)

      stopped ->
        stopped
    end
  end

  defp walk_live(opts, acc, limit), do: walk_trashed(opts, acc, limit)

  defp walk_trashed(opts, acc, limit) do
    case walk(opts, acc.trashed, acc.trashed.last_id, limit) do
      {:walked, trashed} ->
        before = where(trashed_notes(opts), [n], n.deleted_at <= ^acc.trashed_from)
        {:walked, %{acc | trashed: %{trashed | total: count(before)}}}

      {:stopped, trashed} ->
        {:stopped, %{acc | trashed: trashed}}
    end
  end

  defp seen(acc), do: acc.scanned + acc.gone
  defp now, do: DateTime.utc_now()

  # `{:walked, acc}` past the last note, `{:stopped, acc}` when the limit or
  # a hook of `advance/2` ended the walk first.
  defp walk(_opts, acc, _after_id, 0), do: {:stopped, acc}

  defp walk(opts, acc, after_id, limit) do
    if asked?(opts, :continue?, true) and hold(opts) == :ok,
      do: walk_page(opts, acc, after_id, limit),
      else: {:stopped, acc}
  end

  defp walk_page(opts, acc, after_id, limit) do
    batch = NoteScan.positive(opts, :batch, @batch)
    batch = if limit, do: min(batch, limit), else: batch

    case page(notes(acc.scope, opts), after_id, batch) do
      [] ->
        {:walked, acc}

      rows ->
        case tally_page(rows, acc, opts) do
          {:stopped, acc} ->
            {:stopped, acc}

          {:page_done, acc} ->
            Process.sleep(Keyword.get(opts, :pause_ms, @pause_ms))
            walk(opts, acc, acc.last_id, limit && limit - length(rows))
        end
    end
  end

  # `last_id` moves with every note, so stopping inside a page loses nothing.
  defp tally_page(rows, acc, opts) do
    Enum.reduce_while(rows, {:page_done, acc}, fn row, {_, acc} ->
      acc = tally(row, acc, opts)

      if asked?(opts, :continue?, true) and not asked?(opts, :stop?, false),
        do: {:cont, {:page_done, acc}},
        else: {:halt, {:stopped, acc}}
    end)
  end

  defp asked?(opts, hook, default), do: Keyword.get(opts, hook, fn -> default end).()

  # Before each page: wait while the app pool queues or a long transaction
  # is open (the same gate as every paced backfill). `:stop` when a hook ends
  # the hop meanwhile.
  defp hold(opts) do
    case Throttle.pressure() do
      nil ->
        :ok

      reason ->
        Logger.info(
          "body drift audit holding",
          Metadata.with_category(:info, :data, reason: reason)
        )

        Process.sleep(Keyword.get(opts, :hold_ms, @hold_ms))

        if asked?(opts, :continue?, true) and not asked?(opts, :stop?, false),
          do: hold(opts),
          else: :stop
    end
  end

  defp notes(:live, opts), do: live_notes(opts)
  defp notes(:trashed, opts), do: trashed_notes(opts)

  defp live_notes(opts), do: where(all_notes(opts), [n], is_nil(n.deleted_at))

  # Whatever put it in the trash (not `HardDelete.user_trashed/0`, which
  # leaves out a note with no content hash): the stored body is what counts.
  defp trashed_notes(opts) do
    opts
    |> all_notes()
    |> where([n], not is_nil(n.deleted_at))
    |> NoteBody.join()
    |> where([note_body: b], not is_nil(b.content_ct))
  end

  defp all_notes(opts) do
    query = from(n in Note, where: n.kind == "note")
    if id = opts[:user_id], do: where(query, [n], n.user_id == ^id), else: query
  end

  # One O(notes) count per finished walk, never per page.
  defp count(query) do
    Repo.cross_tenant(fn ->
      Repo.maintenance().aggregate(query, :count, timeout: @count_timeout_ms)
    end)
  end

  # One keyset page of `{user, vault, note_id, has_tail}` off the maintenance
  # pool (RLS would hide other tenants): owners (`NoteScan.owned/1`) and tail
  # presence in batched reads, never one per note.
  defp page(notes, after_id, batch) do
    query =
      from(n in notes,
        order_by: n.id,
        limit: ^batch,
        select: {n.user_id, n.vault_id, n.id}
      )

    query = if after_id, do: where(query, [n], n.id > ^after_id), else: query

    # A page of trashed notes reads past the live ones between them.
    rows = NoteScan.owned(query, timeout: @count_timeout_ms)
    ids = Enum.map(rows, &elem(&1, 2))

    tails =
      Repo.cross_tenant(fn ->
        Repo.maintenance().all(
          from(l in CrdtUpdateLog, where: l.note_id in ^ids, distinct: true, select: l.note_id)
        )
      end)
      |> MapSet.new()

    Enum.map(rows, fn {user, vault, id} -> {user, vault, id, MapSet.member?(tails, id)} end)
  end

  defp tally({user, vault, note_id, tail?}, acc, opts) do
    # A raise is counted as `:error` for this note and the run goes on.
    acc =
      case NoteScan.safe(fn -> check(user, vault, note_id, tail?) end) do
        {:ok, outcome} ->
          acc |> record(outcome, note_id) |> scanned(opts)

        {:error, reason} ->
          if gone?(note_id),
            do: bump(acc, :gone),
            else: acc |> unreadable(reason, note_id) |> scanned(opts)
      end

    %{acc | last_id: note_id}
  end

  defp scanned(acc, opts) do
    acc = bump(acc, :scanned)
    every = NoteScan.positive(opts, :progress_every, @progress_every)
    if rem(acc.scanned, every) == 0, do: progress(acc)
    acc
  end

  # Whether a note that did not read was hard-deleted, or stripped in the
  # trash, since its page. Asked on the maintenance pool, so a row that is
  # only hidden from its tenant's read stays an error.
  defp gone?(note_id) do
    left =
      from(n in Note, where: n.id == ^note_id)
      |> NoteBody.join()
      |> where([n, note_body: b], is_nil(n.deleted_at) or not is_nil(b.content_ct))

    NoteScan.safe(fn -> Repo.cross_tenant(fn -> Repo.maintenance().exists?(left) end) end) ==
      false
  end

  defp unreadable(acc, reason, note_id) do
    seen = acc.errors |> Map.values() |> Enum.sum()
    :ok = warn_gate(seen, gate_name(acc, :unreadable), note_id, reason_label: reason)
    %{acc | errors: Map.update(acc.errors, reason, 1, &(&1 + 1))}
  end

  defp check(user, vault, _note_id, _tail?) when is_nil(user) or is_nil(vault),
    do: {:error, :owner_missing}

  defp check(user, vault, note_id, tail?) do
    note =
      Repo.with_tenant!(user.id, fn ->
        from(n in Note, where: n.id == ^note_id and n.vault_id == ^vault.id and n.kind == "note")
        |> NoteBody.select_note()
        |> Repo.one()
      end)

    with %Note{} <- unless_stripped(note),
         {:ok, plain} <- decrypt(Crypto.decrypt_note_fields_stored(note, user)),
         {:ok, state} <- decrypt(Crypto.decrypt_crdt_state(note, user)) do
      user |> Location.with_keyless_path(plain) |> compare_note(state, tail?, note_id)
    else
      nil -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  # The trash purge emptied it since its page: reading "" is not a compare.
  defp unless_stripped(%Note{deleted_at: %DateTime{}, content_ciphertext: nil}), do: nil
  defp unless_stripped(note), do: note

  # No path, no kind: a markdown note would pass as "not projectable".
  defp compare_note(%Note{path: nil}, _state, _tail?, _note_id), do: {:error, :no_path}

  defp compare_note(%Note{} = plain, state, tail?, note_id) do
    content = plain.content || ""
    kind = CrdtText.kind(plain.path)

    base = %{
      kind: kind || :other,
      bytes: byte_size(content),
      bucket: size_bucket(byte_size(content))
    }

    compare(base, kind, state, tail?, content, note_id)
  end

  defp decrypt({:ok, value}), do: {:ok, value}
  defp decrypt(_), do: {:error, :decrypt}

  defp compare(base, kind, state, tail?, content, note_id) do
    case BodyDrift.uncompared(kind, state, tail?, content) do
      nil -> derive_compare(base, kind, state, tail?, content, note_id)
      class -> {:ok, Map.put(base, :class, class)}
    end
  end

  defp derive_compare(base, kind, state, tail?, content, note_id) do
    Process.delete({__MODULE__, :peak})
    t0 = System.monotonic_time(:microsecond)

    with {:ok, text, clients} <- CrdtText.derive(state, [], kind, note_id: note_id) do
      us = System.monotonic_time(:microsecond) - t0
      peak = Process.get({__MODULE__, :peak}, 0)
      class = BodyDrift.classify(text, content, kind)

      {:ok, Map.merge(base, %{class: class, tail?: tail?, us: us, peak: peak, clients: clients})}
    end
  end

  defp record(acc, %{kind: kind, bytes: bytes} = o, note_id) do
    acc = %{
      acc
      | kinds: Map.update(acc.kinds, kind, {1, bytes}, fn {n, b} -> {n + 1, b + bytes} end)
    }

    case o.class do
      :other ->
        bump(acc, :not_projectable)

      :empty ->
        bump(acc, :empty)

      :tail_only ->
        %{acc | tail_only: acc.tail_only + 1}

      :null_state_with_content ->
        gate(acc, :null_state_with_content, o, note_id)

      c ->
        acc |> timing(o) |> stored_only(c, o, note_id) |> outcome(c, o, note_id)
    end
  end

  # Text only `content_ct` holds: counted with or without a tail.
  defp stored_only(acc, class, o, note_id) when class in @only_stored,
    do: gate(acc, class, o, note_id)

  defp stored_only(acc, _class, _o, _note_id), do: acc

  defp gate(acc, gate, o, note_id) do
    :ok = warn_mismatch(Map.fetch!(acc, gate), gate_name(acc, gate), o, note_id)
    bump(acc, gate)
  end

  defp outcome(acc, class, %{tail?: true} = o, note_id) do
    tail =
      case class do
        :match ->
          bump(acc.tail, :matched)

        :unexplained ->
          :ok =
            warn_mismatch(acc.tail.unexplained, gate_name(acc, :tail_unexplained), o, note_id)

          acc.tail |> bump(:mismatched) |> bump(:unexplained)

        _explained ->
          bump(acc.tail, :mismatched)
      end

    %{acc | tail: tail}
  end

  defp outcome(acc, :match, _o, _note_id),
    do: %{acc | compared: acc.compared + 1, matched: acc.matched + 1}

  defp outcome(acc, class, o, note_id) do
    acc = %{
      acc
      | compared: acc.compared + 1,
        mismatched: acc.mismatched + 1,
        classes: Map.update(acc.classes, class, 1, &(&1 + 1))
    }

    if class == :unexplained, do: unexplained(acc, o, note_id), else: acc
  end

  defp bump(map, key), do: Map.update!(map, key, &(&1 + 1))

  defp unexplained(acc, o, note_id) do
    :ok = warn_mismatch(acc.unexplained, gate_name(acc, :unexplained), o, note_id)

    %{
      acc
      | unexplained: acc.unexplained + 1,
        mismatches: Map.update(acc.mismatches, {o.kind, o.bucket}, 1, &(&1 + 1)),
        mismatch_ids:
          if(acc.unexplained < @max_mismatch_ids,
            do: [HMAC.hash_id(note_id) | acc.mismatch_ids],
            else: acc.mismatch_ids
          )
    }
  end

  defp gate_name(%{scope: :live}, gate), do: gate
  defp gate_name(%{scope: :trashed}, gate), do: "trashed_#{gate}"

  defp warn_mismatch(seen, gate, o, note_id),
    do: warn_gate(seen, gate, note_id, kind: o.kind, size_bucket: o.bucket)

  # `seen`: how many notes failed this gate before it.
  defp warn_gate(seen, _gate, _note_id, _extra) when seen >= @max_logged_per_gate, do: :ok

  defp warn_gate(_seen, gate, note_id, extra) do
    Logger.warning(
      "body drift audit mismatch",
      Metadata.with_category(
        :warning,
        :data,
        [note_hmac: HMAC.hash_id(note_id), reason: gate] ++ extra
      )
      |> Metadata.ship_to_loki()
    )
  end

  defp timing(acc, %{us: us, peak: peak, bucket: bucket, clients: clients}) do
    %{
      acc
      | decode: Map.update(acc.decode, bucket, bin(us, peak), &add_bin(&1, us, peak)),
        decode_by_clients:
          Map.update(
            acc.decode_by_clients,
            client_bucket(clients),
            bin(us, peak),
            &add_bin(&1, us, peak)
          )
    }
  end

  # Log2 microsecond bins: bounded memory over any number of notes.
  defp bin(us, peak), do: add_bin(%{bins: %{}, n: 0, max_us: 0, peak: 0}, us, peak)

  defp add_bin(h, us, peak) do
    b = bin_of(us)

    %{
      h
      | bins: Map.update(h.bins, b, 1, &(&1 + 1)),
        n: h.n + 1,
        max_us: max(h.max_us, us),
        peak: max(h.peak, peak)
    }
  end

  defp bin_of(us) when us <= 1, do: 0
  defp bin_of(us), do: ceil(:math.log2(us))

  defp summary(%{bins: bins, n: n, max_us: max_us, peak: peak}) do
    sorted = Enum.sort(bins)

    %{
      notes: n,
      p50_us: pct(sorted, n, 0.5),
      p99_us: pct(sorted, n, 0.99),
      max_us: max_us,
      peak_bytes: peak
    }
  end

  defp pct(sorted, n, p) do
    target = max(1, ceil(n * p))

    Enum.reduce_while(sorted, 0, fn {b, count}, seen ->
      if seen + count >= target, do: {:halt, {:bin, 2 ** b}}, else: {:cont, seen + count}
    end)
    |> case do
      {:bin, us} -> us
      _ -> 0
    end
  end

  defp finish(acc), do: %{finish_tally(acc) | trashed: finish_tally(acc.trashed)}

  defp finish_tally(acc) do
    %{
      acc
      | kinds: Map.new(acc.kinds, fn {k, {n, b}} -> {k, %{notes: n, bytes: b}} end),
        mismatch_ids: Enum.reverse(acc.mismatch_ids),
        decode: Map.new(acc.decode, fn {k, h} -> {k, summary(h)} end),
        decode_by_clients: Map.new(acc.decode_by_clients, fn {k, h} -> {k, summary(h)} end)
    }
  end

  defp size_bucket(bytes) do
    Enum.find_value(@size_buckets, ">10MB", fn {max, name} -> if bytes < max, do: name end)
  end

  defp client_bucket(n) do
    Enum.find_value(@client_buckets, "1000+", fn {max, name} -> if n <= max, do: name end)
  end

  # The resumable part of the accumulator: every count the summary line and
  # the metrics report. Timings, kinds and the hashed id list are `run/1`'s
  # alone (an unexplained id is logged when it is found).
  @counters ~w(scanned gone compared matched mismatched unexplained tail_only null_state_with_content
               not_projectable empty canvas_blank_with_body
               frontmatter_lost_comment frontmatter_lost_repeated_key
               frontmatter_lost_number_text frontmatter_lost_other_text)a
  @tail ~w(matched mismatched unexplained)a

  defp snapshot(acc) do
    acc
    |> snapshot_tally()
    |> Map.merge(%{
      "live" => acc.live,
      "trashed_from" => acc.trashed_from && DateTime.to_iso8601(acc.trashed_from),
      "trashed" => Map.put(snapshot_tally(acc.trashed), "total", acc.trashed.total)
    })
  end

  defp snapshot_tally(acc) do
    acc
    |> Map.take(@counters)
    |> Map.new(fn {key, n} -> {to_string(key), n} end)
    |> Map.merge(%{
      "tail" => by_label(acc.tail),
      "classes" => by_label(acc.classes),
      "errors" => by_label(acc.errors),
      "last_id" => acc.last_id
    })
  end

  @doc """
  Whether `snapshot` has every count this build reports, the trashed notes'
  included. One an older build stored lacks the newer gates, so it can neither
  pass nor be resumed.
  """
  @spec complete?(map()) :: boolean()
  def complete?(snapshot) do
    keys = Enum.map(@counters, &to_string/1)
    trashed = snapshot["trashed"] || %{}

    Enum.all?(["live" | keys], &is_map_key(snapshot, &1)) and
      Enum.all?(["total" | keys], &is_map_key(trashed, &1))
  end

  defp restore(snapshot) do
    trashed = snapshot["trashed"]

    empty()
    |> restore_tally(snapshot)
    |> Map.merge(%{
      live: snapshot["live"],
      trashed_from: restore_time(snapshot["trashed_from"]),
      trashed: %{restore_tally(empty().trashed, trashed) | total: trashed["total"]}
    })
  end

  defp restore_time(nil), do: nil

  defp restore_time(iso) do
    {:ok, at, 0} = DateTime.from_iso8601(iso)
    at
  end

  defp restore_tally(acc, snapshot) do
    acc
    |> Map.merge(Map.new(@counters, &{&1, Map.fetch!(snapshot, to_string(&1))}))
    |> Map.merge(%{
      tail: Map.new(@tail, &{&1, Map.fetch!(snapshot["tail"], to_string(&1))}),
      # Labels stay strings: `by_label/1` merges them with this hop's atoms.
      classes: snapshot["classes"],
      errors: snapshot["errors"],
      last_id: snapshot["last_id"]
    })
  end

  defp by_label(counts) do
    Enum.reduce(counts, %{}, fn {label, n}, acc ->
      Map.update(acc, to_string(label), n, &(&1 + n))
    end)
  end

  defp progress(acc) do
    Logger.info(
      "body drift audit progress",
      DataMigration.progress_metadata(progress_counts(acc))
    )
  end

  # The walk in hand: the other one's counts stand still.
  defp progress_counts(%{scope: :live} = acc), do: tally_counts(snapshot_tally(acc))
  defp progress_counts(%{scope: :trashed} = acc), do: trashed_counts(snapshot_tally(acc))

  defp log_summary(snapshot, result, extra \\ []) do
    Logger.info(
      "body drift audit done",
      DataMigration.progress_metadata([result: result] ++ counts(snapshot) ++ extra)
    )
  end

  @doc """
  A snapshot's counts as log metadata: numbers, class names and HMAC'd
  cursors. The trashed notes' are the same names with `trashed_` in front.
  """
  @spec counts(map()) :: keyword()
  def counts(%{"trashed" => trashed} = snapshot) do
    [live: snapshot["live"]] ++
      tally_counts(snapshot) ++ [trashed_total: trashed["total"]] ++ trashed_counts(trashed)
  end

  @trashed_keys Map.new(
                  ~w(scanned gone compared matched mismatched unexplained tail_matched
                     tail_mismatched tail_unexplained tail_only not_projectable empty null_state
                     canvas_blank_with_body frontmatter_lost_comment
                     frontmatter_lost_repeated_key frontmatter_lost_number_text
                     frontmatter_lost_other_text unreadable classes error_reasons last_id_hmac)a,
                  &{&1, :"trashed_#{&1}"}
                )

  defp trashed_counts(tally),
    do: Enum.map(tally_counts(tally), fn {key, n} -> {Map.fetch!(@trashed_keys, key), n} end)

  defp tally_counts(snapshot) do
    [
      scanned: snapshot["scanned"],
      gone: snapshot["gone"],
      compared: snapshot["compared"],
      matched: snapshot["matched"],
      mismatched: snapshot["mismatched"],
      unexplained: snapshot["unexplained"],
      tail_matched: snapshot["tail"]["matched"],
      tail_mismatched: snapshot["tail"]["mismatched"],
      tail_unexplained: tail_unexplained(snapshot),
      tail_only: snapshot["tail_only"],
      not_projectable: snapshot["not_projectable"],
      empty: snapshot["empty"],
      null_state: snapshot["null_state_with_content"],
      canvas_blank_with_body: snapshot["canvas_blank_with_body"],
      frontmatter_lost_comment: snapshot["frontmatter_lost_comment"],
      frontmatter_lost_repeated_key: snapshot["frontmatter_lost_repeated_key"],
      frontmatter_lost_number_text: snapshot["frontmatter_lost_number_text"],
      frontmatter_lost_other_text: snapshot["frontmatter_lost_other_text"],
      unreadable: errors(snapshot),
      classes: labels(snapshot["classes"]),
      error_reasons: labels(snapshot["errors"]),
      last_id_hmac: snapshot["last_id"] && HMAC.hash_id(snapshot["last_id"])
    ]
  end

  @doc "How many notes of a snapshot could not be read."
  # No @spec: dialyzer types the sum of an untyped map's values as `number()`.
  def errors(snapshot), do: snapshot["errors"] |> Map.values() |> Enum.sum()

  @doc "How many notes had update-log rows on top of their state (compared apart)."
  # No @spec, same reason as `errors/1`.
  def tail(%{"tail" => tail}), do: tail["matched"] + tail["mismatched"]

  @doc "How many of those mismatch with no known cause."
  @spec tail_unexplained(map()) :: non_neg_integer()
  def tail_unexplained(%{"tail" => tail}), do: tail["unexplained"]

  defp labels(counts), do: Enum.map_join(Enum.sort(counts), " ", fn {k, n} -> "#{k}=#{n}" end)
end
