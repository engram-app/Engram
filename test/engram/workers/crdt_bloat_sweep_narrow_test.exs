defmodule Engram.Workers.CrdtBloatSweepNarrowTest do
  @moduledoc """
  The sweep reads stored sizes from the narrow `note_index_state` copy (body
  sizes set by the `note_bodies_sizes` BEFORE trigger, copied by the sweep for
  written notes; liveness from the state-row upsert; old rows filled by the
  `NoteSizes` ledger) instead of aggregating the wide `notes` heap.
  """
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Engram.Crypto.{Envelope, HMAC}
  alias Engram.DataMigrations
  alias Engram.DataMigrations.NoteSizes
  alias Engram.Notes
  alias Engram.Notes.{CrdtBloat, Note}
  alias Engram.Repo
  alias Engram.Workers.CrdtBloatSweep
  alias Engram.Workers.DataMigrationsRunner

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Narrow", Ecto.UUID.generate())

    notes =
      for i <- 1..3 do
        {:ok, n} =
          Notes.upsert_note(user, vault, %{"path" => "n#{i}.md", "content" => "body #{i}"},
            actor: "api"
          )

        n
      end

    %{notes: notes, user: user, vault: vault}
  end

  defp sizes(note) do
    %{rows: [row]} =
      Repo.query!(
        """
        SELECT b.content_bytes, b.state_bytes, b.state_bytes IS NOT NULL, s.note_live
        FROM note_bodies b JOIN note_index_state s ON s.note_id = b.note_id WHERE b.note_id = $1
        """,
        [Ecto.UUID.dump!(note.id)]
      )

    row
  end

  defp notes_rows_read do
    %{rows: [[n]]} =
      Repo.query!("""
      SELECT coalesce(seq_tup_read + idx_tup_fetch, 0)::bigint
      FROM pg_stat_xact_user_tables WHERE relname = 'notes'
      """)

    n
  end

  test "the trigger keeps the stored sizes of a write and a soft delete", %{notes: [n | _]} do
    ct = Engram.Fixtures.raw_note!(n.id).content_ciphertext

    assert [content, _state, _has, true] = sizes(n)
    assert content == byte_size(ct) - 16

    Repo.query!("UPDATE notes SET deleted_at = now() WHERE id = $1", [Ecto.UUID.dump!(n.id)])
    assert [_, _, _, false] = sizes(n)
  end

  # Row versions of one compaction checkpoint plus one ordinary save, from
  # pg_stat_xact_user_tables: notes 2 (the compaction HOT), note_bodies 2
  # (both HOT), note_index_state 0. Red on 156c2fd94: note_index_state 4 (its
  # two size triggers), note_bodies 0 HOT (the envelope expression indexes).
  test "a save and a checkpoint write the same row versions as main", %{
    user: user,
    vault: vault
  } do
    # Deterministic HOT: free space on a fresh note's page (as
    # NotesHotAppendTest), so a miss can only mean an index blocked it.
    Repo.query!("ALTER TABLE notes SET (fillfactor = 50)")
    Repo.query!("ALTER TABLE note_bodies SET (fillfactor = 50)")

    {:ok, n} =
      Notes.upsert_note(user, vault, %{"path" => "hot.md", "content" => "hot"}, actor: "api")

    stat = fn ->
      %{rows: rows} =
        Repo.query!("""
        SELECT relname, n_tup_ins, n_tup_upd, n_tup_hot_upd FROM pg_stat_xact_user_tables
        WHERE relname IN ('notes', 'note_bodies', 'note_index_state')
        """)

      Map.new(rows, fn [t | v] -> {t, v} end)
    end

    id = Ecto.UUID.dump!(n.id)
    before = stat.()

    # A compaction checkpoint, as `CrdtCheckpoint` writes it: CRDT state and
    # DEK version only (no version/seq/updated_at).
    {state_ct, state_nonce} =
      {:crypto.strong_rand_bytes(80), <<1>> <> :crypto.strong_rand_bytes(12)}

    Repo.query!(
      "UPDATE notes SET crdt_state_nonce = $2, dek_version = dek_version WHERE id = $1",
      [id, state_nonce]
    )

    # The body write each writer makes after its notes write (no trigger
    # copies a raw one).
    Engram.Notes.NoteBody.put!(
      {n.id, crdt_state_ciphertext: state_ct, crdt_state_nonce: state_nonce}
    )

    # An ordinary content save, raw so no app-level stamp writes run.
    # `clock_timestamp()`: `now()` is constant inside the test transaction, so
    # `updated_at` (indexed) would not move as it does on a real save.
    {content_ct, content_nonce} =
      {:crypto.strong_rand_bytes(40), <<1>> <> :crypto.strong_rand_bytes(12)}

    Repo.query!(
      "UPDATE notes SET content_nonce = $2, version = version + 1, updated_at = clock_timestamp() WHERE id = $1",
      [id, content_nonce]
    )

    Engram.Notes.NoteBody.put!(
      {n.id, content_ciphertext: content_ct, content_nonce: content_nonce}
    )

    after_ = stat.()

    delta =
      Map.new(after_, fn {t, v} ->
        {t, Enum.zip_with(v, Map.get(before, t, [0, 0, 0]), &(&1 - &2))}
      end)

    # [inserts, updates, of which HOT]: on notes the compaction is HOT and the
    # content save is not (`updated_at` is indexed); an index on a column the
    # compaction writes would make it [0, 2, 0].
    assert delta["notes"] == [0, 2, 1], inspect(delta)
    assert delta["note_bodies"] == [0, 2, 2], inspect(delta)
    assert Map.get(delta, "note_index_state", [0, 0, 0]) == [0, 0, 0], inspect(delta)
  end

  # The R8 contract stops writing the `notes` body columns, so the sizes must
  # follow a write that lands on `note_bodies` alone. Red before: the size
  # trigger fired on the notes columns only.
  test "a body-only write moves the stored sizes", %{notes: [n | _]} do
    Repo.query!(
      "UPDATE note_bodies SET content_ct = content_ct || '\\x0102030405'::bytea WHERE note_id = $1",
      [Ecto.UUID.dump!(n.id)]
    )

    %{rows: [[body]]} =
      Repo.query!("SELECT octet_length(content_ct) FROM note_bodies WHERE note_id = $1", [
        Ecto.UUID.dump!(n.id)
      ])

    assert [content, _state, _has, true] = sizes(n)
    assert content == body - 13 - Envelope.tag_bytes()
  end

  # R8 N+1 (#2416) dropped `notes_sync_body`; the app writes the body itself
  # (`NoteBody.sync!/3`). The sizes come from the body row's own BEFORE
  # trigger, so they must fill without the notes trigger.
  test "sizes fill on an app body write with notes_sync_body dropped", %{
    user: user,
    vault: vault
  } do
    {:ok, n} =
      Notes.upsert_note(user, vault, %{"path" => "r8.md", "content" => "no trigger"},
        actor: "api"
      )

    %{rows: [[bytes, len]]} =
      Repo.query!(
        "SELECT content_bytes, octet_length(content_ct) FROM note_bodies WHERE note_id = $1",
        [Ecto.UUID.dump!(n.id)]
      )

    assert is_integer(len)
    assert bytes == len - 13 - Envelope.tag_bytes()
  end

  # Red on 38a2a1f1c: the state row is seeded by the notes INSERT, before
  # the app writes the body, so a new note stayed unsized until the hourly
  # sweep. `NoteBody.sync!/3` seeds them from the body row it inserts.
  test "a new note is sized right after its first save", %{user: user, vault: vault} do
    {:ok, n} =
      Notes.upsert_note(user, vault, %{"path" => "new.md", "content" => "sized at once"},
        actor: "api"
      )

    %{rows: [[state, body]]} =
      Repo.query!(
        """
        SELECT ARRAY[s.content_bytes, s.state_bytes]::int[] || ARRAY[s.has_state::int],
               ARRAY[b.content_bytes, b.state_bytes]::int[] || ARRAY[(b.state_bytes IS NOT NULL)::int]
        FROM note_index_state s JOIN note_bodies b ON b.note_id = s.note_id
        WHERE s.note_id = $1
        """,
        [Ecto.UUID.dump!(n.id)]
      )

    assert Enum.all?(body, &is_integer/1), inspect(body)
    assert state == body
  end

  test "the ledger fills rows the trigger never saw, then the sweep reads no notes", %{
    notes: notes
  } do
    r0 = notes_rows_read()
    old = CrdtBloatSweep.measure_and_emit()
    old_reads = notes_rows_read() - r0

    Repo.query!("ALTER TABLE note_bodies DISABLE TRIGGER note_bodies_sizes")

    Repo.query!(
      "UPDATE note_bodies SET content_bytes = NULL, state_bytes = NULL, envelope_legacy = NULL"
    )

    Repo.query!("ALTER TABLE note_bodies ENABLE TRIGGER note_bodies_sizes")

    Repo.query!(
      "UPDATE note_index_state SET note_live = NULL, content_bytes = NULL, state_bytes = NULL, has_state = NULL"
    )

    refute NoteSizes.done?()
    assert {:more, rows: 6} = NoteSizes.run_pass()
    assert :done = NoteSizes.run_pass()
    assert Enum.all?(notes, &(sizes(&1) |> Enum.at(0) |> is_integer()))
    assert :done = DataMigrationsRunner.run(NoteSizes)
    assert NoteSizes.done?()

    {new, queries} = Engram.QueryRecorder.record(&CrdtBloatSweep.measure_and_emit/0)

    # Red before: the aggregate read every notes row (the old path read all
    # 3). Now notes is read only through the change feed (an index range of
    # the sync index, ChangeFeedTest pins the plan); the sizes come from the
    # narrow copy.
    assert old_reads >= 3
    notes_reads = Enum.filter(queries, &(&1.sql =~ ~r/FROM notes\b/))

    assert Enum.all?(notes_reads, &(&1.sql == Engram.Maintenance.ChangeFeed.notes_sql())),
           inspect(notes_reads)

    refute Enum.any?(queries, &(&1.sql =~ "octet_length(n."))

    # The second run also has a save-rate baseline; compare the gauges both report.
    keys = Map.keys(old) -- [:measured_at_unix, :last_run_at_unix]
    assert Map.take(new, keys) == Map.take(old, keys)
  end

  # 12-03 audit F7: the hourly aggregate read every note_index_state row
  # (1.6 to 2.5 s in prod). Now each run reads one key window and a reading
  # is published only once a whole cycle has been read. Red before: the first
  # run reported every note at once, with no window and no cycle.
  describe "a rolling key window" do
    setup %{user: user, vault: vault} do
      for i <- 4..5 do
        {:ok, _} =
          Notes.upsert_note(user, vault, %{"path" => "n#{i}.md", "content" => "body #{i}"},
            actor: "api"
          )
      end

      assert :done = DataMigrationsRunner.run(NoteSizes)
      whole = CrdtBloatSweep.measure_and_emit()
      assert whole.notes == 5

      Application.put_env(:engram, :crdt_bloat_window_rows, 2)
      on_exit(fn -> Application.delete_env(:engram, :crdt_bloat_window_rows) end)
      Engram.Maintenance.Cursor.reset("crdt_bloat_sweep:cycle")
      %{whole: whole}
    end

    test "publishes a cycle only once every window is read", %{whole: whole} do
      keys =
        [:notes, :notes_with_state, :notes_measured, :state_bytes_total] ++
          [:content_bytes_total, :notes_over_threshold, :bloat_ratio_max]

      {first, queries} = Engram.QueryRecorder.record(&CrdtBloatSweep.measure_and_emit/0)
      refute Map.has_key?(first, :notes), "a partial cycle was published: #{inspect(first)}"

      assert Enum.any?(queries, &(&1.sql =~ "FROM note_index_state" and &1.sql =~ "LIMIT $8")),
             "the sweep did not read a key window"

      # 5 or more rows at 2 per window: at least one more partial run, then
      # a short window completes the cycle.
      {partials, [done, next | _]} =
        1..10
        |> Enum.map(fn _ -> CrdtBloatSweep.measure_and_emit() end)
        |> Enum.split_while(&(not Map.has_key?(&1, :notes)))

      assert partials != []
      # Every additive key matches one whole-table read.
      assert Map.take(done, keys) == Map.take(whole, keys)

      # The next run starts a new cycle and re-publishes the completed one.
      assert Map.take(next, keys) == Map.take(whole, keys)
      assert next.measured_at_unix == done.measured_at_unix
    end

    # Peep records 1 for a measurement key ABSENT from the event
    # (Engram.PromEx.StorageTest). A partial run that omitted the reading
    # keys published notes = 1, p99 = 1 and measured_at_unix = 1 (the
    # freshness panel reads 1970) for every run until the first cycle
    # completed: ~6 hourly runs on prod after the deploy. Red before: the
    # partial run's event had no :notes key at all.
    test "a run before the first cycle sends every gauge as nil, never absent" do
      test_pid = self()
      id = "bloat-window-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:engram, :crdt, :state_sweep],
        fn _e, meas, _meta, _ -> send(test_pid, {:sweep, meas}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      first = CrdtBloatSweep.measure_and_emit()
      refute Map.has_key?(first, :notes), "a partial cycle was published: #{inspect(first)}"
      assert_receive {:sweep, emitted}

      gauges =
        [otp_app: :engram]
        |> then(&Engram.Test.PromExMetrics.of(Engram.PromEx.Crdt, &1))
        |> List.wrap()
        |> Enum.flat_map(& &1.metrics)
        |> Enum.filter(&(&1.event_name == [:engram, :crdt, :state_sweep]))
        |> Enum.map(& &1.measurement)

      assert :notes in gauges and :measured_at_unix in gauges

      for key <- gauges do
        assert Map.has_key?(emitted, key), "gauge #{key} absent from the event: Peep records 1"
      end

      assert emitted.notes == nil
      assert emitted.measured_at_unix == nil
      assert emitted.bloat_ratio_p99 == nil
    end

    # `measured_at_unix` ages by a whole cycle (~6 hourly runs at 300k rows),
    # so a broken sweep took a cycle to show (engram-infra#2205 review). Every
    # run now sends a heartbeat and the rows read so far in the open cycle; a
    # completed cycle resets the count. Red before: a partial run sent neither.
    test "every run sends a heartbeat and the cycle's rows so far" do
      test_pid = self()
      id = "bloat-heartbeat-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:engram, :crdt, :state_sweep],
        fn _e, meas, _meta, _ -> send(test_pid, {:sweep, meas}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      started = System.system_time(:second)
      first = CrdtBloatSweep.measure_and_emit()
      refute Map.has_key?(first, :notes), "a partial cycle was published: #{inspect(first)}"
      assert_receive {:sweep, emitted}
      assert emitted.last_run_at_unix >= started
      assert emitted.cycle_rows_read == 2

      {partials, [done, next | _]} =
        1..10
        |> Enum.map(fn _ -> CrdtBloatSweep.measure_and_emit() end)
        |> Enum.split_while(&(not Map.has_key?(&1, :notes)))

      assert partials != []
      counts = Enum.map(partials, & &1.cycle_rows_read)
      assert counts == Enum.map(1..length(partials), &(2 + 2 * &1))
      assert Enum.all?(partials, &(&1.last_run_at_unix >= started))

      # The completing run resets the count; the next starts a new cycle.
      assert done.cycle_rows_read == 0
      assert done.last_run_at_unix == done.measured_at_unix
      assert next.cycle_rows_read == 2
      assert next.last_run_at_unix >= next.measured_at_unix
    end
  end

  test "hist_percentile reads the bucket holding the rank, capped at the max" do
    # 1.01^b buckets: ratio 1.0 is bucket 0, ratio ~2.0 is bucket 69.
    hist = %{"z" => 1, "0" => 7, "69" => 2}

    assert CrdtBloatSweep.hist_percentile(hist, 0.5, 1.99) == :math.pow(1.01, 0.5)
    assert CrdtBloatSweep.hist_percentile(hist, 0.0, 1.99) == 0.0
    # Bucket 69's middle (1.01^69.5, about 1.997) is above the max seen.
    assert CrdtBloatSweep.hist_percentile(hist, 0.99, 1.99) == 1.99
    assert CrdtBloatSweep.hist_percentile(%{}, 0.5, 0.0) == 0.0
  end

  test "a note with no state row keeps the ledger open", %{notes: [n | _]} do
    Repo.query!("DELETE FROM note_index_state WHERE note_id = $1", [Ecto.UUID.dump!(n.id)])
    assert {:more, _} = NoteSizes.run_pass()
    refute DataMigrations.done?(NoteSizes.name(), NoteSizes.version())
  end

  # A write as the change feed sees it: the version moves AND the note takes
  # the vault's next seq, which is what `ChangeFeed.changed/1` walks.
  defp bump_with_seq!(user, vault, note, by) do
    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        seq = Engram.Vaults.next_seq!(vault.id)

        Repo.update_all(from(n in Note, where: n.id == ^note.id),
          inc: [version: by],
          set: [seq: seq, updated_at: NaiveDateTime.utc_now()]
        )
      end)
  end

  test "the narrow path logs a save-loop note with its owner's hashed id", %{
    notes: [looping, steady | _],
    user: user,
    vault: vault
  } do
    Engram.Cache.evict(:crdt_sweep_versions, :last)
    on_exit(fn -> Engram.Cache.evict(:crdt_sweep_versions, :last) end)

    assert :done = DataMigrationsRunner.run(NoteSizes)
    assert NoteSizes.done?()

    # 1st sweep starts the feed cursor; 2nd records a baseline for the notes
    # written in between; 3rd diffs against it.
    CrdtBloatSweep.measure_and_emit()
    for n <- [looping, steady], do: bump_with_seq!(user, vault, n, 1)
    CrdtBloatSweep.measure_and_emit()

    bump_with_seq!(user, vault, looping, 200)
    bump_with_seq!(user, vault, steady, CrdtBloat.save_rate_threshold())

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        assert %{notes_save_rate_over_threshold: 1} = CrdtBloatSweep.measure_and_emit()
      end)

    assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "crdt_save_loop_note"))

    assert line =~
             "crdt_save_loop_note note=#{HMAC.hash_id(looping.id)} " <>
               "user=#{HMAC.hash_user_id(user.id)} rate_per_hour=200"

    refute log =~ HMAC.hash_id(steady.id)
    for id <- [user.id, looping.id, steady.id], do: refute(log =~ id)
  end

  test "the narrow path names a bloated note with its owner's hashed id", %{
    notes: [bloated | _],
    user: user
  } do
    assert :done = DataMigrationsRunner.run(NoteSizes)
    floor = CrdtBloat.alert_min_state_bytes()

    tag = Envelope.tag_bytes()

    # Body sizes come from the `note_bodies` trigger; the sweep's backstop
    # copies them onto the narrow row.
    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Engram.Fixtures.write_note_body!(bloated.id,
          crdt_state_ciphertext: :crypto.strong_rand_bytes(floor + tag),
          content_ciphertext: :crypto.strong_rand_bytes(3_400 + tag)
        )
      end)

    log =
      ExUnit.CaptureLog.capture_log([level: :warning], fn ->
        assert %{notes_over_threshold: 1} = CrdtBloatSweep.measure_and_emit()
      end)

    assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "crdt_bloat_note"))

    assert line =~
             "crdt_bloat_note note=#{HMAC.hash_id(bloated.id)} " <>
               "user=#{HMAC.hash_user_id(user.id)} state_bytes="
  end
end
