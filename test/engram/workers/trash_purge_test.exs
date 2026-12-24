defmodule Engram.Workers.TrashPurgeTest do
  @moduledoc """
  `TrashPurgeOwner` strips one owner's notes trashed past the window through
  `Engram.Notes.HardDelete`, every child row and blob included, and keeps
  everything else: younger trash, live notes, a note restored mid-run,
  another tenant's note. A delete schedules it, and `TrashPurge`, the daily
  sweep, starts a lost one. Off unless the `trash_purge` flag is on.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Engram.RlsCase

  alias Engram.Notes.{ChunkPoint, HardDelete, Note, NoteAttr, NoteIndexState, Revision}
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage
  alias Engram.Test.HookedStorage
  alias Engram.Trash
  alias Engram.Workers.{DeleteBlobs, DeleteNoteIndex}
  alias Engram.Workers.{TrashPurge, TrashPurgeNote, TrashPurgeOwner}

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

    assert :ok = purge(u)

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

    assert :ok = purge(u)

    assert untouched?(note.id)
    assert count(Revision, note.id) == 1
    assert {:ok, "v1"} = Storage.adapter().get(key)
  end

  test "keeps a live note", %{user: u, vault: v} do
    switch_on()
    note = insert(:note, user: u, vault: v, updated_at: days_ago(60))

    assert :ok = purge(u)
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

    sources = query_sources(fn -> assert :ok = purge(u) end)

    assert sources -- ["service_overrides"] == [], "queried #{inspect(sources)} while off"
    assert untouched?(note.id)
    assert qdrant_deletes() == []
  end

  test "switch absent: off by default", %{user: u, vault: v} do
    %{note: note} = trashed_note(u, v, 31)

    assert :ok = purge(u)
    assert untouched?(note.id)
  end

  # A plan window past 30 days: that owner's 40-day-old trash is still
  # restorable, so it gets no index delete (and so takes no slot).
  test "a note inside its owner's longer window is not touched", %{user: u, vault: v} do
    switch_on()
    insert(:user_limit_override, user: u, key: "trash_retention_days", value: %{"v" => 90})
    %{note: kept, point: point} = trashed_note(u, v, 40)

    assert :ok = purge(u)

    assert untouched?(kept.id)
    assert count(ChunkPoint, kept.id) == 1, "a restorable note lost its chunk rows"
    refute Enum.any?(qdrant_deletes(), &(&1 =~ point)), "index delete of a restorable note"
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

    assert :ok = purge(user)

    assert Engram.Fixtures.raw_note!(tomb_id) == tomb, "the rename tombstone was touched"
    assert stripped?(note.id), "the user-trashed note was not stripped"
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

  # The `{sql, params}` of each read of `notes` that `fun` sends from `module`
  # itself (not from the strips).
  defp note_reads(module, fun) do
    me = self()
    {_, queries} = Engram.QueryRecorder.record(fun)

    for %{sql: sql, params: params, pid: ^me, caller: caller} <- queries,
        sql =~ ~s(FROM "notes"),
        String.starts_with?(caller, module),
        do: {sql, params}
  end

  test "a second run is a no-op", %{user: u, vault: v} do
    switch_on()
    %{note: note} = trashed_note(u, v, 31)
    assert :ok = purge(u)
    stripped = Engram.Fixtures.raw_note!(note.id)
    _ = qdrant_deletes()

    sources = query_sources(fn -> assert :ok = purge(u) end)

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

  defp raise_on_every_strip do
    Repo.query!("""
    CREATE FUNCTION pg_temp.t1c_raise_all() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'strip boom'; END $$
    """)

    Repo.query!("""
    CREATE TRIGGER t1c_raise_all BEFORE DELETE ON note_attrs FOR EACH ROW
    EXECUTE FUNCTION pg_temp.t1c_raise_all()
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
      assert :ok = TrashPurgeOwner.run(u.id)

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

      assert :ok = TrashPurgeOwner.run(u.id)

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

      assert :ok = TrashPurgeOwner.run(u.id)

      assert untouched?(held.id), "discovery took a note whose own job was discarded"
      refute Enum.any?(qdrant_deletes(), &(&1 =~ point)), "index delete of a held note"
      assert stripped?(other.id)
    end

    test "a handed-off note gets one job, not one per run", %{user: u, vault: v} do
      switch_on()
      bad = trashed_note(u, v, 60).note
      raise_on_strip(bad.id)

      assert :ok = TrashPurgeOwner.run(u.id)
      assert :ok = TrashPurgeOwner.run(u.id)

      assert [_] = all_enqueued(worker: @strip_note, args: %{"note_id" => bad.id})
    end
  end

  describe "scheduled by the delete" do
    setup do
      {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
      %{user: user, vault: insert(:vault, user: user)}
    end

    defp owner_jobs(user),
      do: all_enqueued(worker: TrashPurgeOwner, args: %{"user_id" => user.id})

    # What the delete's own transaction queued.
    defp run_index_jobs do
      for job <- all_enqueued(worker: DeleteNoteIndex),
          do: assert(:ok = perform_job(DeleteNoteIndex, job.args))
    end

    defp write!(user, vault, path) do
      {:ok, note} =
        Engram.Notes.upsert_note(user, vault, %{"path" => path, "content" => path}, actor: "api")

      note
    end

    test "a single, a batch and a folder delete each schedule the owner's purge at expiry",
         %{user: u, vault: v} do
      a = write!(u, v, "a.md")
      b = write!(u, v, "b.md")
      write!(u, v, "F/c.md")

      deletes = [
        single: fn -> :ok = Engram.Notes.delete_note(u, v, a.path) end,
        batch: fn -> {:ok, %{deleted: 1}} = Engram.Notes.batch_delete_notes(u, v, [b.id]) end,
        folder: fn -> {:ok, _} = Engram.Notes.delete_folder(u, v, "F") end
      ]

      for {kind, delete} <- deletes do
        Repo.delete_all(Oban.Job)
        delete.()
        assert owner_jobs(u) == [], "the #{kind} delete paid for the schedule itself"
        run_index_jobs()

        assert [job] = owner_jobs(u), "the #{kind} delete scheduled no purge"
        due = Trash.purge_at(DateTime.utc_now(), nil)
        assert abs(DateTime.diff(job.scheduled_at, due)) <= 120
      end
    end

    test "a second delete adds no job and leaves the first one's time", %{user: u, vault: v} do
      for p <- ["a.md", "b.md"], do: write!(u, v, p)
      :ok = Engram.Notes.delete_note(u, v, "a.md")
      run_index_jobs()
      assert [first] = owner_jobs(u)

      :ok = Engram.Notes.delete_note(u, v, "b.md")
      run_index_jobs()
      assert [second] = owner_jobs(u)
      assert {second.id, second.scheduled_at} == {first.id, first.scheduled_at}
    end
  end

  describe "one owner's run" do
    test "takes a big delete in one run, in batches, and nobody else's", %{user: u, vault: v} do
      switch_on()
      for _ <- 1..25, do: insert(:note, user: u, vault: v, deleted_at: days_ago(40))
      other = insert(:user)
      theirs = trashed_note(other, insert(:vault, user: other), 40).note

      assert :ok = TrashPurgeOwner.run(u.id, 10)

      assert stripped_count(u) == 25
      assert untouched?(theirs.id)
      assert queued(u) == []
    end

    test "schedules the next run for the oldest trash left", %{user: u, vault: v} do
      switch_on()
      trashed_note(u, v, 40)
      young = trashed_note(u, v, 10).note
      trashed_note(u, v, 5)

      assert :ok = purge(u)

      assert [job] = queued(u)
      assert abs(DateTime.diff(job.scheduled_at, Trash.purge_at(young.deleted_at, nil))) <= 120
    end

    test "waits for the end of the owner's longer window", %{user: u, vault: v} do
      switch_on()
      insert(:user_limit_override, user: u, key: "trash_retention_days", value: %{"v" => 90})
      note = trashed_note(u, v, 40).note

      assert :ok = purge(u)

      assert untouched?(note.id)
      assert [job] = queued(u)
      assert abs(DateTime.diff(job.scheduled_at, Trash.purge_at(note.deleted_at, 90))) <= 120
    end

    test "out of time: stops after a batch and goes straight back in the queue",
         %{user: u, vault: v} do
      switch_on()
      old = trashed_note(u, v, 50).note
      newer = trashed_note(u, v, 40).note

      assert :ok = TrashPurgeOwner.run(u.id, 1, 0)

      assert stripped?(old.id) and untouched?(newer.id)
      assert [job] = queued(u)
      assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) <= 1
    end

    # Each try can wait out a full timeout, on a queue with one slot.
    test "the vector store down: one note tried, nothing erased, retried in an hour",
         %{user: u, vault: v, bypass: bypass} do
      switch_on()
      points = for _ <- 1..5, do: trashed_note(u, v, 40).point
      test_pid = self()

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/delete", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:qdrant_delete, body})
        Plug.Conn.send_resp(conn, 500, "down")
      end)

      ExUnit.CaptureLog.capture_log(fn -> assert :ok = TrashPurgeOwner.run(u.id, 2) end)

      sent = Enum.join(qdrant_deletes())
      assert Enum.count(points, &(sent =~ &1)) == 1
      assert stripped_count(u) == 0
      assert_retry_in_an_hour(u)
    end

    # A systematic error (a missing grant, a bad trigger) must not queue a job
    # for every note of a big delete.
    test "every strip raising: stops after one batch, retried in an hour", %{user: u, vault: v} do
      switch_on()
      for _ <- 1..6, do: trashed_note(u, v, 40)
      raise_on_every_strip()

      ExUnit.CaptureLog.capture_log(fn -> assert :ok = TrashPurgeOwner.run(u.id, 2) end)

      assert stripped_count(u) == 0
      assert length(all_enqueued(worker: TrashPurgeNote)) == 2
      assert_retry_in_an_hour(u)
    end

    # The rows naming the blobs are gone once the batch commits, so a run
    # killed between single deletes would leave the rest with no owner.
    test "a batch's version blobs go in one storage call", %{user: u, vault: v} do
      switch_on()
      keys = for _ <- 1..3, do: trashed_note(u, v, 40).blob_key
      test_pid = self()

      HookedStorage.install()

      for call <- [{:delete_many, 1}, {:delete, 1}] do
        HookedStorage.hook(call, fn [arg] ->
          send(test_pid, {elem(call, 0), arg})
          :pass
        end)
      end

      assert :ok = purge(u)

      assert_received {:delete_many, got}
      assert Enum.sort(got) == Enum.sort(keys)
      refute_received {:delete_many, _}
      refute_received {:delete, _}
    end

    # The rows naming the blobs are gone by then: the job is the only record.
    for how <- [:partial, :error, :raise, :exit] do
      @tag how: how
      test "a bulk blob delete that ends in #{how} is retried until the blobs are gone",
           %{user: u, vault: v, how: how} do
        switch_on()
        keys = for _ <- 1..3, do: trashed_note(u, v, 40).blob_key
        HookedStorage.install()

        HookedStorage.hook({:delete_many, 1}, fn _args ->
          case how do
            :partial -> {:ok, 2}
            :error -> {:error, :down}
            :raise -> raise "pool timeout"
            :exit -> exit(:storage_gone)
          end
        end)

        HookedStorage.hook({:delete, 1}, fn _args -> {:error, :down} end)
        ExUnit.CaptureLog.capture_log(fn -> assert :ok = purge(u) end)

        assert stripped_count(u) == 3
        assert [job] = all_enqueued(worker: DeleteBlobs)
        assert Enum.sort(job.args["keys"]) == Enum.sort(keys)

        assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) in 500..600

        # Still down: the job stays Oban's to retry, and names no key.
        HookedStorage.hook({:delete_many, 1}, fn _args -> {:error, :down} end)
        assert {:error, "3 blobs left: :down"} = perform_job(DeleteBlobs, job.args)

        HookedStorage.unhook({:delete_many, 1})
        HookedStorage.unhook({:delete, 1})
        assert :ok = perform_job(DeleteBlobs, job.args)
        for key <- keys, do: assert({:error, :not_found} = Storage.adapter().get(key))
      end
    end

    # A hung S3 call outlasts the job's timeout, whose kill nothing can catch.
    test "a run killed while the bulk blob delete hangs leaves a job naming the blobs",
         %{user: u, vault: v} do
      switch_on()
      keys = for _ <- 1..3, do: trashed_note(u, v, 40).blob_key
      HookedStorage.install()
      me = self()

      HookedStorage.hook({:delete_many, 1}, fn _args ->
        send(me, :in_bulk)
        Process.sleep(:infinity)
      end)

      {pid, ref} =
        spawn_monitor(fn ->
          Process.put(:"$callers", [me])
          TrashPurgeOwner.perform(%Oban.Job{args: %{"user_id" => u.id}})
        end)

      assert_receive :in_bulk, 10_000
      # What Oban does when `timeout/1` runs out.
      Process.exit(pid, Oban.TimeoutError.exception({TrashPurgeOwner, 300_000}))
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000

      assert stripped_count(u) == 3
      queued = [worker: DeleteBlobs] |> all_enqueued() |> Enum.flat_map(& &1.args["keys"])
      assert Enum.sort(queued) == Enum.sort(keys)
    end

    test "a purge whose blobs all went leaves no retry job", %{user: u, vault: v} do
      switch_on()
      key = trashed_note(u, v, 40).blob_key

      assert :ok = purge(u)

      assert {:error, :not_found} = Storage.adapter().get(key)
      assert all_enqueued(worker: DeleteBlobs) == []
    end

    # One bad note sends the batch to the one-by-one redo, which asks the
    # vector store about every note, indexed or not.
    test "the vector store down during the redo: one note tried, retried in an hour",
         %{user: u, vault: v, bypass: bypass} do
      switch_on()
      notes = for _ <- 1..4, do: trashed_note(u, v, 40).note
      raise_on_strip(List.last(notes).id)
      Repo.delete_all(ChunkPoint, @skip)
      test_pid = self()

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/delete", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:qdrant_delete, body})
        Plug.Conn.send_resp(conn, 500, "down")
      end)

      ExUnit.CaptureLog.capture_log(fn -> assert :ok = TrashPurgeOwner.run(u.id) end)

      assert [_one_note] = Enum.uniq(qdrant_deletes())
      assert stripped_count(u) == 0
      assert all_enqueued(worker: TrashPurgeNote) == []
      assert_retry_in_an_hour(u)
    end

    # `DeleteNoteIndex` already emptied the index when the note was trashed.
    test "a note with no index rows left gets no index delete", %{user: u, vault: v} do
      switch_on()
      note = insert(:note, user: u, vault: v, deleted_at: days_ago(40))

      assert :ok = purge(u)

      assert stripped?(note.id)
      assert qdrant_deletes() == []
    end

    test "a note restored since the read is kept, the rest of its batch goes",
         %{user: u, vault: v} do
      back = trashed_note(u, v, 40).note
      gone = trashed_note(u, v, 40).note
      picked = Enum.map([back, gone], &ref(&1, u, v))
      Repo.update_all(from(n in Note, where: n.id == ^back.id), [set: [deleted_at: nil]], @skip)

      assert {[id], []} = HardDelete.strip_batch(u.id, picked, days_ago(30))

      assert id == gone.id
      assert untouched?(back.id)
      assert count(ChunkPoint, back.id) == 1, "the restored note lost its chunk rows"
    end

    test "reads the owner's range of the trash index, unsorted", %{user: u, vault: v} do
      switch_on()

      for _ <- 1..25 do
        owner = insert(:user)
        vault = insert(:vault, user: owner)
        for d <- [20, 40], do: insert(:note, user: owner, vault: vault, deleted_at: days_ago(d))
      end

      for d <- [20, 40], do: insert(:note, user: u, vault: v, deleted_at: days_ago(d))
      clone!(insert(:note, user: u, vault: v, deleted_at: days_ago(60), content_hash: ""), 3000)
      Repo.query!("ANALYZE notes")

      statements = note_reads("Engram.Workers.TrashPurgeOwner.", fn -> purge(u) end)
      assert statements != []

      for {sql, _params} <- statements do
        plan =
          Engram.QueryPlan.generic_plan(sql, analyze: ["notes"], fresh: true, bitmapscan: false)

        assert plan =~ "notes_trashed_user_deleted_at", plan
        refute plan =~ "Seq Scan", plan
        refute plan =~ "Sort", plan
      end
    end
  end

  describe "the daily sweep" do
    # Nothing in the trash when this shipped has a job. Found only once past
    # due, a day-30 note would wait up to a day for the next sweep.
    test "gives trash with no job one at its own expiry, whatever a newer delete scheduled",
         %{user: u, vault: v} do
      switch_on()
      due = Trash.purge_at(DateTime.utc_now(), nil)
      window = round(DateTime.diff(due, DateTime.utc_now()) / 86_400)
      old = trashed_note(u, v, window - 1).note
      :ok = TrashPurgeOwner.arm(u.id)

      assert :ok = perform_job(TrashPurge, %{})

      assert [job] = queued(u)
      assert abs(DateTime.diff(job.scheduled_at, Trash.purge_at(old.deleted_at, nil))) <= 120
      assert DateTime.after?(job.scheduled_at, DateTime.utc_now())
    end

    test "starts a job now for each owner past due, and only those", %{user: u, vault: v} do
      switch_on()
      late = trashed_note(u, v, 40).note
      fresh = insert(:user)
      trashed_note(fresh, insert(:vault, user: fresh), 10)
      longer = insert(:user)
      insert(:user_limit_override, user: longer, key: "trash_retention_days", value: %{"v" => 90})
      trashed_note(longer, insert(:vault, user: longer), 40)

      assert :ok = perform_job(TrashPurge, %{})

      assert [job] = queued(u)
      assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) <= 1
      assert queued(fresh) == [] and queued(longer) == []
      assert untouched?(late.id), "the sweep erases nothing itself"
    end

    # A window shortened after the job was scheduled leaves it too late.
    test "moves a job parked past the due time up to now, adding none", %{user: u, vault: v} do
      switch_on()
      trashed_note(u, v, 40)
      later = DateTime.add(DateTime.utc_now(), 50, :day)
      :ok = Engram.Jobs.schedule_for_user(TrashPurgeOwner, u.id, later)

      assert :ok = perform_job(TrashPurge, %{})
      assert :ok = perform_job(TrashPurge, %{})

      assert [job] = queued(u)
      assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) <= 1
    end

    test "walks every owner, a page at a time" do
      switch_on()

      owners =
        for _ <- 1..5 do
          owner = insert(:user)
          trashed_note(owner, insert(:vault, user: owner), 40)
          owner
        end

      assert :ok = TrashPurge.run(2)
      assert Enum.all?(owners, &match?([_], queued(&1)))
    end

    # Engram#2996: one row an owner, whatever its backlog.
    test "the buffers it reads do not grow with one owner's backlog", %{user: u, vault: v} do
      switch_on()
      insert(:user_limit_override, user: u, key: "trash_retention_days", value: %{"v" => 365})
      backlog = insert(:note, user: u, vault: v, deleted_at: days_ago(90))

      clone!(backlog, 300)
      small = sweep_buffers(u)
      clone!(backlog, 1500)
      big = sweep_buffers(u)

      assert big <= small + 30, "#{small} buffers with 301 notes, #{big} with 1801"
    end

    test "loads a page's windows in a fixed number of queries" do
      switch_on()

      [one, four] =
        for n <- [1, 4] do
          for _ <- 1..n do
            owner = insert(:user)
            trashed_note(owner, insert(:vault, user: owner), 31)
          end

          fn -> assert :ok = TrashPurge.run() end
          |> query_sources()
          |> Enum.count(&(&1 in ["users", "subscriptions", "user_limit_overrides"]))
        end

      assert one == four, "1 owner: #{one} window queries, 4 owners: #{four}"
    end

    test "switch off: schedules nothing", %{user: u, vault: v} do
      ServiceConfig.put_override(:trash_purge, false)
      trashed_note(u, v, 40)

      assert :ok = perform_job(TrashPurge, %{})
      assert queued(u) == []
    end
  end

  describe "the lookup every trashed note makes" do
    test "reads the index of pending owner jobs under a generic plan", %{user: u} do
      for _ <- 1..500, do: Oban.insert!(TrashPurgeOwner.new(%{user_id: Ecto.UUID.generate()}))

      for _ <- 1..500, do: Oban.insert!(DeleteNoteIndex.new(%{user_id: u.id}))

      {sql, _params} = Repo.to_sql(:all, TrashPurgeOwner.pending(u.id))
      plan = Engram.QueryPlan.generic_plan(sql, analyze: ["oban_jobs"], fresh: true)

      assert plan =~ "oban_jobs_trash_purge_owner_user_id_index", plan
    end

    test "sees a waiting job of this owner only", %{user: u} do
      refute Repo.exists?(TrashPurgeOwner.pending(u.id))
      :ok = TrashPurgeOwner.arm(insert(:user).id)
      refute Repo.exists?(TrashPurgeOwner.pending(u.id))
      :ok = TrashPurgeOwner.arm(u.id)
      assert Repo.exists?(TrashPurgeOwner.pending(u.id))
    end
  end

  defp assert_retry_in_an_hour(user) do
    assert [job] = queued(user)
    assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) in 3500..3600
  end

  defp purge(user), do: perform_job(TrashPurgeOwner, %{"user_id" => user.id})
  defp queued(user), do: all_enqueued(worker: TrashPurgeOwner, args: %{"user_id" => user.id})

  defp stripped_count(user) do
    Repo.aggregate(
      from(n in Note, where: n.user_id == ^user.id and n.content_hash == ""),
      :count,
      @skip
    )
  end

  # Shared buffers (hit + read) of one sweep's reads of `notes`, each re-run
  # under EXPLAIN (ANALYZE, BUFFERS) as `engram_maintenance`. Bitmap scans and
  # sorts are off: on a small sandboxed table the planner's pick between them
  # and the ordered index can flap (`QueryPlan.rls_plans/4`).
  defp sweep_buffers(user) do
    opts = [role: "engram_maintenance", bitmapscan: false, sort: false]

    note_reads("Engram.Workers.TrashPurge.", fn -> assert :ok = TrashPurge.run() end)
    |> Enum.map(fn {sql, params} ->
      Engram.QueryPlan.rls_plans(user.id, sql, params, opts).custom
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
