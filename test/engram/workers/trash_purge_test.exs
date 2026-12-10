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

  alias Engram.Notes.{Chunk, ChunkPoint, HardDelete, Note, NoteAttr, NoteIndexState, Revision}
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
    %{user: user, vault: vault}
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
      %Chunk{
        note_id: note.id,
        user_id: user.id,
        vault_id: vault.id,
        position: 0,
        char_start: 0,
        char_end: 1,
        qdrant_point_id: point
      },
      @skip
    )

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
    for schema <- [Chunk, ChunkPoint, NoteAttr, NoteIndexState, Revision],
        do: assert(count(schema, note.id) == 1, "fixture has no #{inspect(schema)} row")

    assert {:ok, "v1"} = Storage.adapter().get(key)

    assert :ok = perform_job(TrashPurge, %{})

    for schema <- [Chunk, ChunkPoint, NoteAttr, Revision],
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
    for _ <- 1..200, do: insert(:note, user: u, vault: v)
    for d <- 1..50, do: insert(:note, user: u, vault: v, deleted_at: days_ago(d))
    tomb = insert(:note, user: u, vault: v, deleted_at: days_ago(60), content_hash: "")

    # The record is built in FROM, once per row: `(jsonb_populate_record(...)).*`
    # in the select list runs the function once per column of `notes`, which
    # took 37 s for 3000 rows.
    Repo.query!(
      """
      INSERT INTO notes
      SELECT r.*
      FROM notes n, generate_series(1, 3000) g,
        jsonb_populate_record(NULL::notes, to_jsonb(n) ||
          jsonb_build_object('id', gen_random_uuid(), 'seq', n.seq + 1000000 + g)) r
      WHERE n.id = $1
      """,
      [Ecto.UUID.dump!(tomb.id)],
      timeout: 120_000
    )

    {_, queries} = Engram.QueryRecorder.record(fn -> TrashPurge.run(0, 0) end)
    [sql] = for s <- Engram.QueryPlan.reading(queries, "notes"), s =~ "deleted_at", do: s

    plan = Engram.QueryPlan.generic_plan(sql, analyze: ["notes"], fresh: true, bitmapscan: false)
    assert plan =~ "notes_trashed_deleted_at", plan
    refute plan =~ "Sort", "the index order should serve ORDER BY deleted_at\n" <> plan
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
    ServiceConfig.put_override(:folder_ops, true)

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
