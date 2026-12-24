defmodule Engram.Workers.TrashPurgeTest do
  @moduledoc """
  `TrashPurge` hard-deletes notes trashed more than 30 days ago through
  `Engram.Notes.HardDelete`, every child row and blob included, and keeps
  everything else: younger trash, live notes, a note restored mid-run,
  another tenant's note. Off unless the `trash_purge` flag is on.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Engram.RlsCase

  alias Engram.Notes.{ChunkPoint, HardDelete, Note, NoteAttr, NoteIndexState, Revision}
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage
  alias Engram.Workers.TrashPurge

  @skip [skip_tenant_check: true]

  # What a device applying the catch-up delete reads, by path (see
  # docs/context/tombstone-shown-path-plugin-deletes-by-path.md).
  @tombstone_keeps ~w(id user_id vault_id kind seq deleted_at path_ciphertext path_nonce
                      path_hmac folder_ref_id name_ciphertext name_nonce name_hmac title_ciphertext
                      tags_ciphertext dek_version)a

  setup do
    bypass = Bypass.open()
    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

    test_pid = self()

    # stub, not expect: the switch-off and control tests make no HTTP call.
    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/delete", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:qdrant_delete, body})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    user = insert(:user)
    vault = insert(:vault, user: user)
    %{user: user, vault: vault, bypass: bypass}
  end

  defp switch_on, do: ServiceConfig.put_override(:trash_purge, true)

  # Sources of every query this process runs during `fun`.
  defp query_sources(fun) do
    test_pid = self()
    id = "trash-purge-#{inspect(make_ref())}"

    handler = fn _event, _measurements, meta, _config ->
      if self() == test_pid, do: send(test_pid, {:query_source, meta[:source]})
    end

    :telemetry.attach(id, [:engram, :repo, :query], handler, nil)

    try do
      fun.()
    after
      :telemetry.detach(id)
    end

    collect_sources()
  end

  defp collect_sources do
    receive do
      {:query_source, source} -> [source | collect_sources()]
    after
      0 -> []
    end
  end

  defp days_ago(n), do: DateTime.add(DateTime.utc_now(), -n, :day)

  # A trashed note with one row in every child table, and a stored version blob.
  defp trashed_note(user, vault, days) do
    note = insert(:note, user: user, vault: vault, deleted_at: days_ago(days))
    point = Ecto.UUID.generate()

    Repo.insert!(
      %ChunkPoint{point_id: point, note_id: note.id, user_id: user.id, position: 0},
      @skip
    )

    Repo.insert_all(
      NoteAttr,
      [%{note_id: note.id, user_id: user.id, vault_id: vault.id, key_id: 1, ord: 0, n: 1.0}],
      @skip
    )

    rev =
      Repo.insert!(
        %Revision{
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          actor: "api",
          origin: "edit",
          session_started_at: DateTime.utc_now()
        },
        @skip
      )

    key = Storage.revision_key(user.id, vault.id, note.id, rev.id)
    {:ok, _} = Storage.adapter().put(key, "v1", [])
    Repo.update_all(from(r in Revision, where: r.id == ^rev.id), [set: [storage_key: key]], @skip)

    %{note: note, point: point, blob_key: key}
  end

  defp count(schema, note_id),
    do: Repo.aggregate(from(r in schema, where: r.note_id == ^note_id), :count, @skip)

  defp note_exists?(id), do: Repo.exists?(from(n in Note, where: n.id == ^id), @skip)

  defp hash(id), do: Repo.one(from(n in Note, where: n.id == ^id, select: n.content_hash), @skip)

  # Stripped: the row is still there (a tombstone in the feed), its content gone.
  defp stripped?(id), do: hash(id) == ""

  defp untouched?(id), do: note_exists?(id) and hash(id) not in ["", nil]

  defp ref(note, user, vault), do: %{id: note.id, user_id: user.id, vault_id: vault.id}

  defp qdrant_deletes do
    receive do
      {:qdrant_delete, body} -> [body | qdrant_deletes()]
    after
      0 -> []
    end
  end

  test "strips a note trashed 31 days ago: children and blobs go, a tombstone with its path stays",
       %{user: u, vault: v} do
    switch_on()
    %{note: note, point: point, blob_key: key} = trashed_note(u, v, 31)
    before = Engram.Fixtures.raw_note!(note.id)

    # Precondition: each child exists, or the assertions below hold trivially.
    for schema <- [ChunkPoint, NoteAttr, NoteIndexState, Revision],
        do: assert(count(schema, note.id) == 1, "fixture has no #{inspect(schema)} row")

    assert {:ok, "v1"} = Storage.adapter().get(key)

    assert :ok = perform_job(TrashPurge, %{})

    for schema <- [ChunkPoint, NoteAttr, Revision],
        do: assert(count(schema, note.id) == 0, "#{inspect(schema)} row survived the strip")

    assert {:error, :not_found} = Storage.adapter().get(key)

    # The tombstone: every column the catch-up delete reads, unchanged.
    after_ = Engram.Fixtures.raw_note!(note.id)

    for f <- @tombstone_keeps,
        do: assert(Map.get(after_, f) == Map.get(before, f), "#{f} changed on strip")

    assert after_.content_hash == ""
    assert is_nil(after_.content_ciphertext) and is_nil(after_.crdt_state_ciphertext)
    assert is_nil(after_.delete_op_id)
    assert after_.tags_hmac == []

    deletes = qdrant_deletes()
    assert Enum.any?(deletes, &(&1 =~ point)), "no Qdrant delete by the note's point id"
    filter_id = to_string(Engram.Vector.FilterId.uuid(note.id))
    assert Enum.any?(deletes, &(&1 =~ filter_id)), "no Qdrant delete by the note id filter"
  end

  test "keeps a note trashed 29 days ago", %{user: u, vault: v} do
    switch_on()
    %{note: note, blob_key: key} = trashed_note(u, v, 29)

    assert :ok = perform_job(TrashPurge, %{})

    assert untouched?(note.id)
    assert count(Revision, note.id) == 1
    assert {:ok, "v1"} = Storage.adapter().get(key)
  end

  test "keeps a live note", %{user: u, vault: v} do
    switch_on()
    note = insert(:note, user: u, vault: v, updated_at: days_ago(60))

    assert :ok = perform_job(TrashPurge, %{})
    assert untouched?(note.id)
  end

  test "keeps a note restored between selection and delete", %{user: u, vault: v} do
    %{note: note, blob_key: key} = trashed_note(u, v, 31)
    selected = %{id: note.id, user_id: u.id, vault_id: v.id}

    # The restore lands after the run picked the note.
    Repo.update_all(from(n in Note, where: n.id == ^note.id), [set: [deleted_at: nil]], @skip)

    assert :kept = HardDelete.strip_trashed(selected, days_ago(30))

    assert untouched?(note.id)
    assert count(ChunkPoint, note.id) == 1, "the restored note lost its chunk rows"
    assert count(Revision, note.id) == 1
    assert {:ok, "v1"} = Storage.adapter().get(key)
  end

  test "switch off: a no-op that queries no note", %{user: u, vault: v} do
    ServiceConfig.put_override(:trash_purge, false)
    %{note: note} = trashed_note(u, v, 31)

    sources = query_sources(fn -> assert :ok = perform_job(TrashPurge, %{}) end)

    assert sources -- ["service_overrides"] == [], "queried #{inspect(sources)} while off"
    assert untouched?(note.id)
    assert qdrant_deletes() == []
  end

  test "switch absent: off by default", %{user: u, vault: v} do
    %{note: note} = trashed_note(u, v, 31)

    assert :ok = perform_job(TrashPurge, %{})
    assert untouched?(note.id)
  end

  test "a run strips at most per_tenant notes of one owner", %{user: u, vault: v} do
    switch_on()
    a = trashed_note(u, v, 40).note
    b = trashed_note(u, v, 40).note

    assert :ok = TrashPurge.run(50, 1)
    assert Enum.count([a.id, b.id], &stripped?/1) == 1

    assert :ok = TrashPurge.run(50, 1)
    assert Enum.all?([a.id, b.id], &stripped?/1)
  end

  # A plan window past 30 days: that owner's 40-day-old trash is still
  # restorable, so it gets no index delete (and so takes no slot).
  test "a note inside its owner's longer window is not touched", %{user: u, vault: v} do
    switch_on()
    insert(:user_limit_override, user: u, key: "trash_retention_days", value: %{"v" => 90})
    %{note: kept, point: point} = trashed_note(u, v, 40)

    assert :ok = perform_job(TrashPurge, %{})

    assert untouched?(kept.id)
    assert count(ChunkPoint, kept.id) == 1, "a restorable note lost its chunk rows"
    refute Enum.any?(qdrant_deletes(), &(&1 =~ point)), "index delete of a restorable note"
  end

  # The batch goes to the oldest notes, not to whichever owner's id sorts
  # first: the low-id owner's note is younger, so a run of one purges the
  # high-id owner's.
  test "a run spends its batch on the oldest notes across owners" do
    switch_on()
    low = insert(:user, id: "00000000-0000-7000-8000-000000000000")
    high = insert(:user, id: "ffffffff-ffff-7fff-bfff-ffffffffffff")
    young = trashed_note(low, insert(:vault, user: low), 31).note
    old = trashed_note(high, insert(:vault, user: high), 100).note

    assert :ok = TrashPurge.run(1, 10)

    assert stripped?(old.id), "the oldest note was passed over"
    assert untouched?(young.id)
  end

  # A rename mints a fresh tombstone row for the OLD path (content_hash "",
  # no body) so offline clients pull a delete for it. Nobody trashed it, and
  # the purge must not touch it; the renamed note, once the user trashes it,
  # is purged as usual.
  test "keeps a 31-day-old rename tombstone, strips the user-trashed note" do
    switch_on()
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)

    {:ok, note} =
      Engram.Notes.upsert_note(user, vault, %{"path" => "old.md", "content" => "x"}, actor: "api")

    {:ok, _} = Engram.Notes.rename_note(user, vault, "old.md", "new.md")
    assert :deleted = Engram.Notes.delete_note_reporting(user, vault, "new.md")

    Repo.update_all(
      from(n in Note, where: n.vault_id == ^vault.id),
      [set: [deleted_at: days_ago(31)]],
      @skip
    )

    [tomb_id] =
      Repo.all(
        from(n in Note, where: n.vault_id == ^vault.id and n.id != ^note.id, select: n.id),
        @skip
      )

    tomb = Engram.Fixtures.raw_note!(tomb_id)

    assert :ok = perform_job(TrashPurge, %{})

    assert Engram.Fixtures.raw_note!(tomb_id) == tomb, "the rename tombstone was touched"
    assert stripped?(note.id), "the user-trashed note was not stripped"
  end

  test "discovery reads the trashed-notes index, oldest first", %{user: u, vault: v} do
    switch_on()
    # Prod's shape: live notes, some user trash, and far more tombstones a
    # rename minted (never purged), which an index on every tombstone would
    # walk on each run.
    #
    # 3000 tombstones, not a few hundred. The trashed index's cost turns on
    # the `deleted_at` correlation (random v4 ids put the trashed notes in
    # random heap order after `fresh`). Measured locally it sits at 0.70-0.74
    # with 300 tombstones (their shared `deleted_at` ties sort by heap
    # position), yet main's scheduled CI drew a full walk of
    # `notes_vault_path_tombstone_index` plus a Sort (cost 97.6), the plan
    # that wins with 300 tombstones only at a correlation near 0. With 3000
    # the trashed index wins at any correlation (285 against 555 at 0), so
    # the assertion no longer depends on which value ANALYZE lands on.
    #
    # The trash is spread over 25 owners, as in prod: with one owner every
    # `user_id = $1` matches all of it, and the cost of a walk of
    # `notes_trashed_deleted_at` ties the per-owner range on a 75-row index.
    for _ <- 1..200, do: insert(:note, user: u, vault: v)

    for _ <- 1..25 do
      owner = insert(:user)
      vault = insert(:vault, user: owner)
      for d <- [20, 40], do: insert(:note, user: owner, vault: vault, deleted_at: days_ago(d))
    end

    tomb = insert(:note, user: u, vault: v, deleted_at: days_ago(60), content_hash: "")
    clone!(tomb, 3000)

    # The walk over owners and the read of the served owners' due notes.
    [_walk, _take] = statements = discovery_statements(fn -> TrashPurge.run(50, 10) end)

    for {sql, _params} <- statements do
      plan =
        Engram.QueryPlan.generic_plan(sql, analyze: ["notes"], fresh: true, bitmapscan: false)

      assert plan =~ "notes_trashed_user_deleted_at", plan
      refute plan =~ "Seq Scan", plan
      refute plan =~ "Sort", "the index order should serve ORDER BY deleted_at\n" <> plan
    end
  end

  # `n` copies of `note` with fresh ids. The record is built in FROM, once
  # per row: `(jsonb_populate_record(...)).*` in the select list runs the
  # function once per column of `notes`, which took 37 s for 3000 rows.
  defp clone!(note, n) do
    Repo.query!(
      """
      INSERT INTO notes
      SELECT r.*
      FROM notes n, generate_series(1, $2::int) g,
        jsonb_populate_record(NULL::notes, to_jsonb(n) ||
          jsonb_build_object('id', gen_random_uuid(),
            'seq', n.seq + 1000000 + g + (SELECT count(*) FROM notes))) r
      WHERE n.id = $1
      """,
      [Ecto.UUID.dump!(note.id), n],
      timeout: 120_000
    )
  end

  # The `{sql, params}` of each discovery statement `fun` sends: TrashPurge's
  # own reads of `notes`, not the strips'.
  defp discovery_statements(fun) do
    me = self()
    {_, queries} = Engram.QueryRecorder.record(fun)

    for %{sql: sql, params: params, pid: ^me, caller: caller} <- queries,
        sql =~ ~s(FROM "notes"),
        String.starts_with?(caller, "Engram.Workers.TrashPurge."),
        do: {sql, params}
  end

  test "a second run is a no-op", %{user: u, vault: v} do
    switch_on()
    %{note: note} = trashed_note(u, v, 31)
    assert :ok = perform_job(TrashPurge, %{})
    stripped = Engram.Fixtures.raw_note!(note.id)
    _ = qdrant_deletes()

    sources = query_sources(fn -> assert :ok = perform_job(TrashPurge, %{}) end)

    assert Engram.Fixtures.raw_note!(note.id) == stripped
    assert qdrant_deletes() == [], "the second run deleted index points again"
    refute "note_revisions" in sources, "the second run picked the stripped note again"
    assert :kept = HardDelete.strip_trashed(ref(note, u, v), days_ago(30))
  end

  # The only restore entry point is `Folders.restore_op/3` (MCP
  # `restore_deleted`); there is no trash listing. A window that grows after
  # the strip (an upgrade, an override) must not bring an empty note back.
  test "a stripped note is not restorable" do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    insert(:user_limit_override, user: user, key: "trash_retention_days", value: %{"v" => 365})

    {:ok, note} =
      Engram.Notes.upsert_note(user, vault, %{"path" => "a.md", "content" => "x"}, actor: "api")

    op = Ecto.UUID.generate()
    assert :deleted = Engram.Notes.delete_note_reporting(user, vault, "a.md", op_id: op)

    Repo.update_all(
      from(n in Note, where: n.id == ^note.id),
      [set: [deleted_at: days_ago(31)]],
      @skip
    )

    # The strip of a 30-day run, before the window grew to 365 days.
    assert :stripped = HardDelete.strip_trashed(ref(note, user, vault), days_ago(30))

    assert {:ok, _} = Engram.Folders.restore_op(user, vault, op)

    row = Engram.Fixtures.raw_note!(note.id)
    refute is_nil(row.deleted_at), "the stripped note came back"
    assert row.content_hash == ""
  end

  # The plugin applies a catch-up delete by path, so a device that was
  # offline past the strip must still get it, path and all, with no content.
  test "a device whose cursor predates the strip still gets the delete, with no content" do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    attrs = %{"path" => "Docs/secret.md", "content" => "secret words"}
    {:ok, note} = Engram.Notes.upsert_note(user, vault, attrs, actor: "api")

    cursor = Engram.Fixtures.raw_note!(note.id).seq
    assert :deleted = Engram.Notes.delete_note_reporting(user, vault, "Docs/secret.md")

    Repo.update_all(
      from(n in Note, where: n.id == ^note.id),
      [set: [deleted_at: days_ago(31)]],
      @skip
    )

    assert :stripped = HardDelete.strip_trashed(ref(note, user, vault), days_ago(30))

    {:ok, %{changes: changes}} = Engram.Notes.list_changes_by_seq(user, vault, cursor)

    assert [change] = Enum.filter(changes, &(&1.id == note.id))
    assert change.deleted
    assert change.path == "Docs/secret.md"
    refute (change.content || "") =~ "secret"
  end

  defp stripped_note(user, vault, path) do
    {:ok, note} =
      Engram.Notes.upsert_note(user, vault, %{"path" => path, "content" => "old words"},
        actor: "api"
      )

    :ok = Engram.Notes.delete_note(user, vault, path)

    Repo.update_all(
      from(n in Note, where: n.id == ^note.id),
      [set: [deleted_at: days_ago(31)]],
      @skip
    )

    assert :stripped = HardDelete.strip_trashed(ref(note, user, vault), days_ago(30))
    note
  end

  # A device offline past the strip still holds the file and its id, and
  # re-creates it (crdt_create): the stripped row has no content, which the
  # resurrect must read as empty, not crash the channel on.
  test "a crdt_create of a stripped note's id resurrects it empty" do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    note = stripped_note(user, vault, "a.md")

    assert {:ok, back} = Engram.Notes.genesis_crdt_note(user, vault, note.id, "a.md")
    assert back.id == note.id
    assert back.content == ""
    row = Engram.Fixtures.raw_note!(note.id)
    assert is_nil(row.deleted_at)
    assert row.content_hash not in ["", nil], "a live note with the strip marker"
  end

  # The moved-folder feed serves a note that died under a moved folder as an
  # upsert (deleted: false) at its tombstone path; a stripped one must carry
  # "" as a rename tombstone does, never a null body on a live-looking row.
  test "the moved-folder feed serves a stripped note with an empty body, not null" do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)

    for i <- 1..2 do
      {:ok, _} =
        Engram.Notes.upsert_note(user, vault, %{"path" => "A/n#{i}.md", "content" => "n#{i}"},
          actor: "api"
        )
    end

    cursor = Repo.with_tenant!(user.id, fn -> Engram.Vaults.raw_current_seq(vault.id) end)
    {:ok, %{id: dead_id}} = Engram.Notes.get_note(user, vault, "A/n1.md")
    {:ok, _} = Engram.Folders.rename(user, vault, "A", "B")
    note = stripped_note_at(user, vault, dead_id, "B/n1.md")

    page = Engram.Sync.merged_changes_page(user, vault, cursor, nil, 50, :all, nil, [])

    assert [moved | _] = Enum.filter(page.page, &(&1.id == note.id and not &1.deleted))
    assert moved.content == ""
  end

  defp stripped_note_at(user, vault, id, path) do
    :ok = Engram.Notes.delete_note(user, vault, path)

    Repo.update_all(
      from(n in Note, where: n.id == ^id),
      [set: [deleted_at: days_ago(31)]],
      @skip
    )

    assert :stripped =
             HardDelete.strip_trashed(
               %{id: id, user_id: user.id, vault_id: vault.id},
               days_ago(30)
             )

    %{id: id}
  end

  # SQL phase 2 T1c (spec D1). By string, not alias: these tests were written
  # red against a main that had no per-note worker.
  @strip_note "Engram.Workers.TrashPurgeNote"
  @strip_mod Engram.Workers.TrashPurgeNote

  # Makes every strip of `note_id` raise inside its transaction: a trigger on
  # the first child table `HardDelete.strip_rows!/2` deletes from. Rolled
  # back with the test's sandbox transaction.
  defp raise_on_strip(note_id) do
    Repo.query!("""
    CREATE FUNCTION pg_temp.t1c_raise() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 't1c strip boom'; END $$
    """)

    Repo.query!("""
    CREATE TRIGGER t1c_raise BEFORE DELETE ON note_attrs FOR EACH ROW
    WHEN (OLD.note_id = '#{note_id}'::uuid) EXECUTE FUNCTION pg_temp.t1c_raise()
    """)
  end

  defp capture_failed do
    test_pid = self()
    id = "trash-purge-failed-#{inspect(make_ref())}"

    :telemetry.attach(
      id,
      [:engram, :trash_purge, :failed],
      fn _event, measurements, meta, _ -> send(test_pid, {:purge_failed, measurements, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # A pending per-note strip job for `note`, as the batch hands one off.
  defp live_strip_job(note) do
    {:ok, job} =
      %{note_id: note.id, user_id: note.user_id, vault_id: note.vault_id}
      |> Oban.Job.new(worker: @strip_note, queue: :cleanup)
      |> Oban.insert()

    job
  end

  describe "per-note isolation (T1c)" do
    test "a note whose strip raises does not stop the others in the batch", %{
      user: u,
      vault: v
    } do
      switch_on()
      capture_failed()
      bad = trashed_note(u, v, 60).note
      good = for d <- [50, 40], do: trashed_note(u, v, d).note
      raise_on_strip(bad.id)

      # The bad note is the oldest, so it leads the batch.
      assert :ok = TrashPurge.run(50, 10)

      assert Enum.all?(good, &stripped?(&1.id)), "a raising note stopped the batch"
      assert untouched?(bad.id)

      # Handed to its own job, which Oban retries and discards on its own.
      assert_enqueued(worker: @strip_note, args: %{"note_id" => bad.id})
      assert_received {:purge_failed, %{count: 1}, %{reason: "raised"}}
    end

    test "a note with a live per-note strip job is skipped by discovery", %{user: u, vault: v} do
      switch_on()
      %{note: held, point: point} = trashed_note(u, v, 60)
      other = trashed_note(u, v, 40).note
      live_strip_job(held)

      assert :ok = TrashPurge.run(50, 10)

      assert untouched?(held.id), "discovery took a note its own job owns"
      refute Enum.any?(qdrant_deletes(), &(&1 =~ point)), "index delete of a held note"
      assert stripped?(other.id)
    end

    # A discarded job still holds its note until the Pruner deletes it: its
    # unique policy dedupes on `discarded`, so a strip here could neither
    # finish (it raised five times) nor hand the note off again.
    test "a note whose per-note strip job was discarded is skipped by discovery", %{
      user: u,
      vault: v
    } do
      switch_on()
      %{note: held, point: point} = trashed_note(u, v, 60)
      other = trashed_note(u, v, 40).note
      job = live_strip_job(held)

      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
        set: [state: "discarded", discarded_at: DateTime.utc_now()]
      )

      assert :ok = TrashPurge.run(50, 10)

      assert untouched?(held.id), "discovery took a note whose own job was discarded"
      refute Enum.any?(qdrant_deletes(), &(&1 =~ point)), "index delete of a held note"
      assert stripped?(other.id)
    end

    test "a handed-off note gets one job, not one per run", %{user: u, vault: v} do
      switch_on()
      bad = trashed_note(u, v, 60).note
      raise_on_strip(bad.id)

      assert :ok = TrashPurge.run(50, 10)
      assert :ok = TrashPurge.run(50, 10)

      assert [_] = all_enqueued(worker: @strip_note, args: %{"note_id" => bad.id})
    end
  end

  describe "fair discovery (T1c)" do
    # Prod shape: one owner bulk-deleted more than a scan page of notes long
    # before anyone else trashed anything. Every run's oldest 500 rows are
    # all theirs; another owner must still get a turn.
    test "one owner with 600 old notes does not starve another owner", %{user: u, vault: v} do
      switch_on()
      for _ <- 1..600, do: insert(:note, user: u, vault: v, deleted_at: days_ago(90))

      other = insert(:user)
      theirs = trashed_note(other, insert(:vault, user: other), 31).note

      assert :ok = TrashPurge.run(50, 10)

      assert stripped?(theirs.id), "the big deleter's backlog starved another owner"
    end

    # The same holds for an owner whose plan window is longer: its younger
    # trash is not due, and must not fill the pages either.
    test "an owner's not-yet-due trash does not fill the scan", %{user: u, vault: v} do
      switch_on()
      insert(:user_limit_override, user: u, key: "trash_retention_days", value: %{"v" => 365})
      for _ <- 1..600, do: insert(:note, user: u, vault: v, deleted_at: days_ago(90))

      other = insert(:user)
      theirs = trashed_note(other, insert(:vault, user: other), 31).note

      assert :ok = TrashPurge.run(50, 10)

      assert stripped?(theirs.id), "not-yet-due trash starved another owner"
    end
  end

  describe "bounded discovery (Engram#2996)" do
    # The issue's scenario: an owner on a 365-day window with a backlog past
    # 30 days that is not yet due, so every run passes over it. On main the
    # second keyset page filtered `user_id NOT IN (...)` over an index on
    # `deleted_at` alone and walked every row of that backlog. Measured as
    # prod runs it: EXPLAIN (ANALYZE, BUFFERS) of each recorded discovery
    # statement, with its recorded values, as `engram_maintenance`.
    test "the buffers a run reads do not grow with one owner's backlog", %{user: u, vault: v} do
      switch_on()
      insert(:user_limit_override, user: u, key: "trash_retention_days", value: %{"v" => 365})
      backlog = insert(:note, user: u, vault: v, deleted_at: days_ago(90))

      clone!(backlog, 300)
      small = discovery_buffers()
      # Estimates go stale here: the plan must not depend on them (#3312).
      Repo.query!("ANALYZE notes")
      clone!(backlog, 1500)
      big = discovery_buffers()

      assert big <= small + 30,
             "discovery read #{small} buffers with a 301-note backlog, #{big} with 1801"
    end

    # On main `cutoff/2` read the user, its subscription and its override
    # once per owner: about 3 queries an owner, up to 1,500 owners a run.
    test "a run loads its owners' windows in a fixed number of queries" do
      switch_on()

      [one, four] =
        for n <- [1, 4] do
          for _ <- 1..n do
            owner = insert(:user)
            trashed_note(owner, insert(:vault, user: owner), 31)
          end

          fn -> assert :ok = TrashPurge.run(50, 10) end
          |> query_sources()
          |> Enum.count(&(&1 in ["users", "subscriptions", "user_limit_overrides"]))
        end

      assert one == four, "1 owner: #{one} window queries, 4 owners: #{four}"
    end

    test "owners past the walk's cap are served by the next run" do
      switch_on()
      low = insert(:user, id: "00000000-0000-7000-8000-000000000000")
      high = insert(:user, id: "ffffffff-ffff-7fff-bfff-ffffffffffff")
      first = trashed_note(low, insert(:vault, user: low), 31).note
      second = trashed_note(high, insert(:vault, user: high), 100).note

      assert :ok = TrashPurge.run(50, 10, 1)
      assert stripped?(first.id)
      assert untouched?(second.id)

      assert :ok = TrashPurge.run(50, 10, 1)
      assert stripped?(second.id)
    end

    # A full batch leaves a due owner waiting: the next run starts at it
    # rather than past the walk, which would skip it until the walk wraps.
    test "an owner left waiting by a full batch is served by the next run" do
      switch_on()

      [a, b, c] =
        for id <- ["1", "2", "3"],
            do:
              insert(:user, id: id <> String.duplicate("0", 7) <> "-0000-7000-8000-000000000000")

      waiting = trashed_note(a, insert(:vault, user: a), 40).note
      oldest = trashed_note(b, insert(:vault, user: b), 100).note
      past = trashed_note(c, insert(:vault, user: c), 35).note

      assert :ok = TrashPurge.run(1, 10, 2)
      assert stripped?(oldest.id)
      assert untouched?(waiting.id)

      assert :ok = TrashPurge.run(1, 10, 2)
      assert stripped?(waiting.id), "the waiting owner was skipped"
      assert untouched?(past.id)
    end

    # `batch` caps notes, not owners: a served owner whose notes the cap cut
    # got nothing this run, so it is still waiting. Moving the cursor past
    # the walk would skip it until the walk wraps (a full owner cycle).
    test "a served owner the batch cap cut is served by the next run" do
      switch_on()

      [a, b, c] =
        for id <- ["1", "2", "3"],
            do:
              insert(:user, id: id <> String.duplicate("0", 7) <> "-0000-7000-8000-000000000000")

      va = insert(:vault, user: a)
      first = trashed_note(a, va, 100).note
      second = trashed_note(a, va, 99).note
      cut = trashed_note(b, insert(:vault, user: b), 40).note
      _not_due = trashed_note(c, insert(:vault, user: c), 1).note

      assert :ok = TrashPurge.run(2, 2, 2)
      assert stripped?(first.id) and stripped?(second.id)
      assert untouched?(cut.id)

      assert :ok = TrashPurge.run(2, 2, 2)
      assert stripped?(cut.id), "the owner cut by the batch cap was skipped"
    end
  end

  # At 10 notes an hour per owner, 10,000 deleted notes took about 6 weeks
  # past the 30 days. A run that leaves due notes queues the next one minutes
  # later, so a big delete drains within a day while each run stays bounded.
  describe "draining a big delete" do
    defp queued, do: all_enqueued(worker: TrashPurge)

    test "one run strips 50 of an owner's notes and queues the next within 5 minutes",
         %{user: u, vault: v} do
      switch_on()
      for _ <- 1..55, do: insert(:note, user: u, vault: v, deleted_at: days_ago(40))

      assert :ok = perform_job(TrashPurge, %{})

      assert stripped_count(u) == 50
      assert [next] = queued()
      assert DateTime.diff(next.scheduled_at, DateTime.utc_now()) in 1..300

      # The next run takes the rest. Nothing is left, so it queues nothing.
      Repo.delete_all(Oban.Job)
      assert :ok = perform_job(TrashPurge, %{})
      assert stripped_count(u) == 55
      assert queued() == []
    end

    test "one run strips 100 notes across owners" do
      switch_on()

      for _ <- 1..3 do
        owner = insert(:user)
        vault = insert(:vault, user: owner)
        for _ <- 1..40, do: insert(:note, user: owner, vault: vault, deleted_at: days_ago(40))
      end

      assert :ok = perform_job(TrashPurge, %{})

      assert Repo.aggregate(from(n in Note, where: n.content_hash == ""), :count, @skip) == 100
      assert [_] = queued()
    end

    test "queues one next run, however many runs ask for it", %{user: u, vault: v} do
      switch_on()
      for _ <- 1..3, do: trashed_note(u, v, 40)

      assert :ok = TrashPurge.run(50, 1)
      assert :ok = TrashPurge.run(50, 1)

      assert [_one] = queued()
    end

    # The owner with more left sits in the first window; the walk ends in the
    # second, which has nothing left of its own.
    test "a backlog in an earlier window of the walk still queues the next run" do
      switch_on()
      low = insert(:user, id: "00000000-0000-7000-8000-000000000000")
      high = insert(:user, id: "ffffffff-ffff-7fff-bfff-ffffffffffff")
      vault = insert(:vault, user: low)
      for _ <- 1..2, do: trashed_note(low, vault, 40)
      trashed_note(high, insert(:vault, user: high), 40)

      assert :ok = TrashPurge.run(50, 1, 1)
      Repo.delete_all(Oban.Job)
      assert :ok = TrashPurge.run(50, 1, 1)

      assert stripped_count(high) == 1
      assert [_] = queued()
    end

    test "a run past its time budget stops, and the next takes the rest", %{user: u, vault: v} do
      switch_on()
      a = trashed_note(u, v, 50).note
      b = trashed_note(u, v, 40).note

      assert :ok = TrashPurge.run(50, 10, 1_000, 0)
      assert stripped?(a.id)
      assert untouched?(b.id)
      assert [_] = queued()

      assert :ok = TrashPurge.run(50, 10, 1_000, 0)
      assert stripped?(b.id)
    end

    # The vector store down: every index delete fails, so the drain falls
    # back to the hourly cron instead of retrying the outage every 5 minutes.
    test "a run that mostly fails queues nothing", %{user: u, vault: v, bypass: bypass} do
      switch_on()
      for _ <- 1..3, do: trashed_note(u, v, 40)

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/delete", fn conn ->
        Plug.Conn.send_resp(conn, 500, "down")
      end)

      ExUnit.CaptureLog.capture_log(fn -> assert :ok = TrashPurge.run(50, 1) end)

      assert stripped_count(u) == 0
      assert queued() == []
    end

    test "switch off: a queued run does nothing and queues nothing", %{user: u, vault: v} do
      ServiceConfig.put_override(:trash_purge, false)
      trashed_note(u, v, 40)

      assert :ok = perform_job(TrashPurge, %{})
      assert stripped_count(u) == 0
      assert queued() == []
    end
  end

  defp stripped_count(user) do
    Repo.aggregate(
      from(n in Note, where: n.user_id == ^user.id and n.content_hash == ""),
      :count,
      @skip
    )
  end

  # Shared buffers (hit + read) of one run's discovery statements, each
  # re-run under EXPLAIN (ANALYZE, BUFFERS) with its recorded values as
  # `engram_maintenance`. Adds a due owner first, so the run serves someone.
  defp discovery_buffers do
    other = insert(:user)
    trashed_note(other, insert(:vault, user: other), 31)

    fn -> assert :ok = TrashPurge.run(50, 10) end
    |> discovery_statements()
    |> Enum.map(fn {sql, params} ->
      Engram.QueryPlan.rls_plans(other.id, sql, params, role: "engram_maintenance").custom
      |> Engram.QueryPlan.buffers()
    end)
    |> Enum.sum()
  end

  describe "the per-note strip job (T1c)" do
    setup do
      capture_failed()
      :ok
    end

    test "strips its note", %{user: u, vault: v} do
      switch_on()
      %{note: note} = trashed_note(u, v, 60)

      assert :ok = perform_job(@strip_mod, args(note))
      assert stripped?(note.id)
    end

    # The job re-derives the window at run time: a note restored since the
    # hand-off, or still inside its owner's restore window, is kept.
    test "keeps a restored note and a note inside the owner's window", %{user: u, vault: v} do
      switch_on()
      restored = trashed_note(u, v, 60).note
      restore = from(n in Note, where: n.id == ^restored.id)
      Repo.update_all(restore, [set: [deleted_at: nil]], @skip)
      young = trashed_note(u, v, 10).note

      other = insert(:user)
      insert(:user_limit_override, user: other, key: "trash_retention_days", value: %{"v" => 365})
      long = trashed_note(other, insert(:vault, user: other), 60).note

      for note <- [restored, young, long] do
        assert :ok = perform_job(@strip_mod, args(note))
        assert untouched?(note.id), "the per-note job stripped a restorable note"
      end
    end

    test "a raise propagates so Oban retries it; the last attempt counts as discarded",
         %{user: u, vault: v} do
      switch_on()
      note = trashed_note(u, v, 60).note
      raise_on_strip(note.id)

      assert_raise Postgrex.Error, fn ->
        perform_job(@strip_mod, args(note), attempt: 1)
      end

      refute_received {:purge_failed, _, _}
      max_attempts = @strip_mod.__opts__()[:max_attempts]

      assert_raise Postgrex.Error, fn ->
        perform_job(@strip_mod, args(note), attempt: max_attempts)
      end

      assert_received {:purge_failed, %{count: 1}, %{reason: "discarded"}}
      assert untouched?(note.id)
    end

    test "switch off: does nothing", %{user: u, vault: v} do
      ServiceConfig.put_override(:trash_purge, false)
      %{note: note} = trashed_note(u, v, 60)

      assert :ok = perform_job(@strip_mod, args(note))
      assert untouched?(note.id)
    end

    defp args(note), do: %{note_id: note.id, user_id: note.user_id, vault_id: note.vault_id}
  end

  describe "tenant isolation" do
    setup %{user: u, vault: v} do
      other = insert(:user)
      %{note: note} = trashed_note(u, v, 31)
      %{other: other, note: note}
    end

    test "control: the dropped role cannot see the seeded note", %{note: note} do
      assert {:returned, 0} =
               as_prod_role(fn ->
                 Repo.aggregate(from(n in Note, where: n.id == ^note.id), :count, @skip)
               end),
             "harness is not engaging RLS, so the isolation test below proves nothing"
    end

    # Run as the superuser (trap 9): `with_tenant` drops to `engram_app` by
    # itself, so the scoping under test is exercised.
    test "a strip naming the wrong owner touches nothing", %{
      other: other,
      user: u,
      vault: v,
      note: note
    } do
      forged = %{id: note.id, user_id: other.id, vault_id: v.id}

      assert :kept = HardDelete.strip_trashed(forged, days_ago(30))
      assert untouched?(note.id)
      assert count(Revision, note.id) == 1

      # Same call with the real owner strips: the forged one failed on tenancy.
      assert :stripped = HardDelete.strip_trashed(%{forged | user_id: u.id}, days_ago(30))
      assert stripped?(note.id)
    end
  end
end
