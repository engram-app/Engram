defmodule Engram.Notes.BodyDriftAudit do
  @moduledoc """
  Read-only drift audit for "store the note body once" (SQL phase 2, B0
  gate; spec `docs/superpowers/specs/2026-12-12-sql-phase2-db-cleanup-perf-design.md`
  section 3). For every live note it derives the text from the stored CRDT
  state (`Engram.Notes.CrdtText`, one native call) and compares it with the
  decrypted `content_ct`. Pass: 0 mismatches. An unexplained mismatch is a
  fail, root-caused before B2.

  Counted, never printed: no content, title or path leaves this module, and
  note ids appear only as `Engram.Crypto.HMAC.hash_id/1` digests (in logs
  and in `mismatch_ids`). The one raw id in the result is `last_id`, the
  resume cursor, which the operator passes back as `after_id:`.

  What it reports (`run/1`):

    * `kinds`: live notes and stored text bytes per kind (`:text` markdown,
      `:canvas`, `:other` for non-projectable paths, which keep `content_ct`).
    * `compared` / `matched` / `mismatched`: projectable notes with a state
      and no tail. `mismatches` breaks the misses down by kind and size bucket.
    * `tail`: notes with state AND update-log rows. The stored body lags the
      tail by design, so these compare the state-only text and count apart.
    * `tail_only`: no state, tail rows (genesis inserts, #1339): nothing to
      compare until a checkpoint.
    * `null_state_with_content`: live projectable notes with no state, no
      tail and a non-empty body. Must be 0 before the read switch (item 6).
    * `canvas_blank_with_body`: canvas docs that project to an empty board
      while the row holds a body; today's read keeps the stored body there
      (`Notes.doc_text/3`), so they are a known shape, not drift.
    * `errors`: reason => count (`:decrypt`, `:unsafe`, `:undecodable`,
      `:owner_missing`, `:error` for a raise).
    * `decode`: per size bucket, derive time p50/p99/max (log2 bins, so the
      percentiles are bin upper bounds) and the largest native peak;
      `decode_by_clients` the same by client-id count (bloated states).

  Paced and gated: `batch:` notes per page (default #{100}), then
  `pause_ms:` (default #{50}), and before each page
  `Engram.Backfill.Throttle.pressure/0` (pool queue, long transactions)
  holds the run until the database is quiet. Writes nothing, starts no room
  or job. Run it on a WORKER node through the maintenance repo:

      bin/engram rpc 'Engram.Notes.BodyDriftAudit.run() |> IO.inspect(limit: :infinity)'
      bin/engram rpc 'Engram.Notes.BodyDriftAudit.run(limit: 5000, after_id: "<last_id>") |> IO.inspect()'

  `{:error, :no_maintenance_repo}` where RLS would hide every row.
  """
  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Backfill.Throttle
  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Notes.{CanvasCodec, CrdtBridge, CrdtText, CrdtUpdateLog, Location, Note, NoteBody}
  alias Engram.Repo
  alias Engram.Vaults.Vault

  require Logger

  @batch 100
  @pause_ms 50
  @hold_ms 5_000
  @progress_every 1_000
  # Hashed ids kept (and logged) for root-causing; the count is exact anyway.
  @max_mismatch_ids 100

  @size_buckets [
    {4_096, "<4KB"},
    {65_536, "4-64KB"},
    {1_048_576, "64KB-1MB"},
    {10_485_760, "1-10MB"}
  ]
  @client_buckets [{1, "1"}, {9, "2-9"}, {99, "10-99"}, {999, "100-999"}]

  @doc """
  Scan every live note, or one user's (`user_id:`). `after_id:` starts past
  an id and `limit:` caps the notes scanned, so `last_id` of one run resumes
  the next. Options: `batch:`, `pause_ms:`, `hold_ms:` (wait while the
  database is under pressure), `progress_every:`.
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, :no_maintenance_repo}
  def run(opts \\ []) do
    if Repo.maintenance() == Repo and Engram.Repo.TenancyGuard.enforced?() do
      {:error, :no_maintenance_repo}
    else
      handler = {__MODULE__, self()}
      me = self()

      :ok =
        :telemetry.attach(handler, [:engram, :nif, :call, :stop], &__MODULE__.peak_handler/4, me)

      try do
        result = walk(opts, empty(), Keyword.get(opts, :after_id), Keyword.get(opts, :limit))
        log_summary(result)
        {:ok, finish(result)}
      after
        _ = :telemetry.detach(handler)
      end
    end
  end

  @doc false
  # Records the native peak of this process's crdt_text calls (telemetry
  # handlers run in the emitting process).
  def peak_handler(_event, %{native_peak_bytes: peak}, %{nif: :crdt_text}, pid)
      when pid == self(),
      do: Process.put({__MODULE__, :peak}, peak)

  def peak_handler(_event, _measurements, _meta, _pid), do: :ok

  defp empty do
    %{
      scanned: 0,
      kinds: %{},
      compared: 0,
      matched: 0,
      mismatched: 0,
      mismatches: %{},
      mismatch_ids: [],
      tail: %{matched: 0, mismatched: 0},
      tail_only: 0,
      null_state_with_content: 0,
      canvas_blank_with_body: 0,
      errors: %{},
      decode: %{},
      decode_by_clients: %{},
      last_id: nil
    }
  end

  defp walk(_opts, acc, _after_id, 0), do: acc

  defp walk(opts, acc, after_id, limit) do
    hold(opts)
    batch = positive(opts, :batch, @batch)
    batch = if limit, do: min(batch, limit), else: batch

    case page(opts, after_id, batch) do
      [] ->
        acc

      rows ->
        acc = Enum.reduce(rows, acc, &tally(&1, &2, opts))
        Process.sleep(Keyword.get(opts, :pause_ms, @pause_ms))
        walk(opts, acc, acc.last_id, limit && limit - length(rows))
    end
  end

  # Before each page: wait while the app pool queues or a long transaction
  # is open (the same gate as every paced backfill).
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
        hold(opts)
    end
  end

  # One keyset page of `{user, vault, note_id, has_tail}` off the maintenance
  # pool (RLS would hide other tenants): owners and tail presence in three
  # batched reads, never one per note.
  defp page(opts, after_id, batch) do
    repo = Repo.maintenance()

    query =
      from(n in Note,
        where: n.kind == "note" and is_nil(n.deleted_at),
        order_by: n.id,
        limit: ^batch,
        select: {n.user_id, n.vault_id, n.id}
      )

    query = if after_id, do: where(query, [n], n.id > ^after_id), else: query
    query = if id = opts[:user_id], do: where(query, [n], n.user_id == ^id), else: query

    Repo.cross_tenant(fn ->
      rows = repo.all(query)
      users = owners(repo, User, Enum.map(rows, &elem(&1, 0)))
      vaults = owners(repo, Vault, Enum.map(rows, &elem(&1, 1)))
      ids = Enum.map(rows, &elem(&1, 2))

      tails =
        repo.all(
          from(l in CrdtUpdateLog, where: l.note_id in ^ids, distinct: true, select: l.note_id)
        )
        |> MapSet.new()

      Enum.map(rows, fn {u, v, id} -> {users[u], vaults[v], id, MapSet.member?(tails, id)} end)
    end)
  end

  defp owners(repo, schema, ids) do
    ids = Enum.uniq(ids)
    repo.all(from(r in schema, where: r.id in ^ids)) |> Map.new(&{&1.id, &1})
  end

  defp tally({user, vault, note_id, tail?}, acc, opts) do
    acc =
      case safe_check(user, vault, note_id, tail?) do
        {:ok, outcome} -> record(acc, outcome, note_id)
        {:error, reason} -> %{acc | errors: Map.update(acc.errors, reason, 1, &(&1 + 1))}
      end

    acc = %{acc | scanned: acc.scanned + 1, last_id: note_id}
    if rem(acc.scanned, positive(opts, :progress_every, @progress_every)) == 0, do: progress(acc)
    acc
  end

  # Not swallowing: a raise is counted as `:error` for this note and the run
  # goes on. The exception stays out of the result and logs, since its
  # message can carry decrypted bytes.
  defp safe_check(user, vault, note_id, tail?) do
    check(user, vault, note_id, tail?)
  rescue
    _ -> {:error, :error}
  end

  defp check(user, vault, _note_id, _tail?) when is_nil(user) or is_nil(vault),
    do: {:error, :owner_missing}

  defp check(user, vault, note_id, tail?) do
    note =
      Repo.with_tenant!(user.id, fn ->
        from(n in Note, where: n.id == ^note_id and n.vault_id == ^vault.id)
        |> NoteBody.select_note()
        |> Repo.one()
      end)

    with %Note{} <- note,
         {:ok, plain} <- decrypt(Crypto.maybe_decrypt_note_fields(note, user)),
         {:ok, state} <- decrypt(Crypto.decrypt_crdt_state(note, user)) do
      plain = Location.with_keyless_path(user, plain)
      content = plain.content || ""
      kind = CrdtText.kind(plain.path)

      base = %{
        kind: kind || :other,
        bytes: byte_size(content),
        bucket: size_bucket(byte_size(content))
      }

      compare(base, kind, state, tail?, content)
    else
      nil -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  defp decrypt({:ok, value}), do: {:ok, value}
  defp decrypt(_), do: {:error, :decrypt}

  defp compare(base, nil, _state, _tail?, _content), do: {:ok, Map.put(base, :class, :other)}

  defp compare(base, _kind, nil, true, _content), do: {:ok, Map.put(base, :class, :tail_only)}

  defp compare(base, _kind, nil, false, ""), do: {:ok, Map.put(base, :class, :empty)}

  defp compare(base, _kind, nil, false, _content),
    do: {:ok, Map.put(base, :class, :null_state_with_content)}

  defp compare(base, kind, state, tail?, content) do
    Process.delete({__MODULE__, :peak})
    t0 = System.monotonic_time(:microsecond)

    with {:ok, text, clients} <- CrdtText.derive(state, [], kind) do
      us = System.monotonic_time(:microsecond) - t0
      peak = Process.get({__MODULE__, :peak}, 0)

      class =
        cond do
          text == content -> :match
          kind == :canvas and text == blank_canvas() -> :canvas_blank_with_body
          true -> :mismatch
        end

      {:ok, Map.merge(base, %{class: class, tail?: tail?, us: us, peak: peak, clients: clients})}
    end
  end

  # The projection of a doc with no board: what an empty canvas state derives to.
  defp blank_canvas do
    {:ok, doc} = CrdtBridge.doc_from_state(nil)
    CanvasCodec.project(doc)
  end

  defp record(acc, %{kind: kind, bytes: bytes} = o, note_id) do
    acc = %{
      acc
      | kinds: Map.update(acc.kinds, kind, {1, bytes}, fn {n, b} -> {n + 1, b + bytes} end)
    }

    case o.class do
      c when c in [:other, :empty] ->
        acc

      :tail_only ->
        %{acc | tail_only: acc.tail_only + 1}

      :null_state_with_content ->
        %{acc | null_state_with_content: acc.null_state_with_content + 1}

      :canvas_blank_with_body ->
        %{acc | canvas_blank_with_body: acc.canvas_blank_with_body + 1}

      c ->
        acc |> timing(o) |> outcome(c, o, note_id)
    end
  end

  defp outcome(acc, class, %{tail?: true}, _note_id) do
    key = if class == :match, do: :matched, else: :mismatched
    %{acc | tail: Map.update!(acc.tail, key, &(&1 + 1))}
  end

  defp outcome(acc, :match, _o, _note_id),
    do: %{acc | compared: acc.compared + 1, matched: acc.matched + 1}

  defp outcome(acc, :mismatch, o, note_id) do
    hashed = HMAC.hash_id(note_id)

    if acc.mismatched < @max_mismatch_ids do
      Logger.warning(
        "body drift audit mismatch",
        Metadata.with_category(:warning, :data,
          note_hmac: hashed,
          kind: o.kind,
          size_bucket: o.bucket
        )
        |> Metadata.ship_to_loki()
      )
    end

    %{
      acc
      | compared: acc.compared + 1,
        mismatched: acc.mismatched + 1,
        mismatches: Map.update(acc.mismatches, {o.kind, o.bucket}, 1, &(&1 + 1)),
        mismatch_ids:
          if(acc.mismatched < @max_mismatch_ids,
            do: [hashed | acc.mismatch_ids],
            else: acc.mismatch_ids
          )
    }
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

  defp finish(acc) do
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

  defp positive(opts, key, default) do
    case Keyword.get(opts, key, default) do
      n when is_integer(n) and n > 0 -> n
      _ -> default
    end
  end

  defp progress(acc) do
    Logger.info(
      "body drift audit progress",
      Metadata.with_category(:info, :data, counts(acc)) |> Metadata.ship_to_loki()
    )
  end

  defp log_summary(acc) do
    Logger.info(
      "body drift audit done",
      Metadata.with_category(:info, :data, counts(acc)) |> Metadata.ship_to_loki()
    )
  end

  defp counts(acc) do
    [
      scanned: acc.scanned,
      compared: acc.compared,
      mismatched: acc.mismatched,
      tail_mismatched: acc.tail.mismatched,
      null_state: acc.null_state_with_content,
      unreadable: Enum.sum(Map.values(acc.errors)),
      last_id_hmac: acc.last_id && HMAC.hash_id(acc.last_id)
    ]
  end
end
