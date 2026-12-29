defmodule Engram.Trash.EraseTest do
  @moduledoc """
  "Delete forever" and "Empty trash": only what is in this vault's trash goes,
  and what the search index or the storage would not let go stays there.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Engram.{Attachments, Folders, Notes, Repo, Storage}
  alias Engram.Attachments.Attachment

  alias Engram.Notes.{
    ChunkPoint,
    CrdtCompaction,
    CrdtLineageArchive,
    HardDelete,
    Note,
    Revision
  }

  alias Engram.Test.HookedStorage
  alias Engram.Trash.{Erase, Items}
  alias Engram.Workers.{AttachmentBlobGC, EmptyTrash}

  @opts [skip_tenant_check: true]

  setup do
    bypass = Bypass.open()
    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)
    test_pid = self()

    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/delete", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:qdrant_delete, body})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault, bypass: bypass}
  end

  defp put_note(user, vault, path, content \\ "body") do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    note
  end

  defp trash_note(user, vault, path, deleted_at \\ nil) do
    note = put_note(user, vault, path)
    :ok = Notes.delete_note(user, vault, path)
    if deleted_at, do: set!(Note, note.id, deleted_at: deleted_at)
    note
  end

  defp trash_att(user, vault, path, deleted_at \\ nil) do
    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("bytes of " <> path)
      })

    :ok = Attachments.delete_attachment(user, vault, path)
    if deleted_at, do: set!(Attachment, att.id, deleted_at: deleted_at)
    reload(Attachment, att.id)
  end

  defp set!(schema, id, set) do
    {1, _} = Repo.update_all(from(r in schema, where: r.id == ^id), [set: set], @opts)
  end

  defp reload(schema, id), do: Repo.get!(schema, id, @opts)
  defp stripped?(note), do: reload(Note, note.id).content_hash == ""
  defp blob?(att), do: match?({:ok, _}, Storage.adapter().get(att.storage_key))

  defp listed(user, vault) do
    {:ok, page} = Items.list(user, vault, [])
    page.items |> Enum.map(& &1.id) |> Enum.sort()
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)
  defp ago_s(seconds), do: DateTime.add(DateTime.utc_now(:second), -seconds, :second)
  defp soon, do: DateTime.add(DateTime.utc_now(:second), 60, :second)

  defp empty(user, vault, before),
    do: perform_job(EmptyTrash, Map.new(EmptyTrash.job(user, vault, before).changes.args))

  describe "item/4" do
    test "erases a note's content, versions, search points and version file", ctx do
      %{user: user, vault: vault} = ctx
      note = trash_note(user, vault, "Docs/gone.md")
      point = Ecto.UUID.generate()

      Repo.insert!(
        %ChunkPoint{point_id: point, note_id: note.id, user_id: user.id, position: 0},
        @opts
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
          @opts
        )

      key = Storage.revision_key(user.id, vault.id, note.id, rev.id)
      {:ok, _} = Storage.adapter().put(key, "v1", [])
      set!(Revision, rev.id, storage_key: key)
      assert Engram.Fixtures.raw_note!(note.id).content_ciphertext

      assert :ok = Erase.item(user, vault, :note, note.id)

      after_ = Engram.Fixtures.raw_note!(note.id)
      assert after_.content_hash == "" and is_nil(after_.content_ciphertext)
      assert after_.deleted_at, "the tombstone offline devices read must stay"
      assert Repo.aggregate(from(r in Revision, where: r.note_id == ^note.id), :count, @opts) == 0
      assert Storage.adapter().get(key) == {:error, :not_found}
      assert_received {:qdrant_delete, body}
      assert body =~ point

      assert listed(user, vault) == []
      assert {:error, _} = Folders.restore_item(user, vault, :note, note.id)
      assert Erase.item(user, vault, :note, note.id) == {:error, :not_found}
    end

    test "erases the old state a compaction archived", ctx do
      %{user: user, vault: vault} = ctx
      note = put_note(user, vault, "s.md", String.duplicate("A line of text.\n", 40))
      _ = Engram.Fixtures.bloat_crdt_state!(user, note)

      assert {:ok, _} =
               CrdtCompaction.compact(user, note.id,
                 min_state_bytes: 1,
                 min_ratio: 1.5,
                 generation_floor: 0
               )

      archives = from(a in CrdtLineageArchive, where: a.note_id == ^note.id)
      assert [_] = Repo.all(archives, @opts)

      :ok = Notes.delete_note(user, vault, "s.md")
      assert :ok = Erase.item(user, vault, :note, note.id)
      assert Repo.all(archives, @opts) == []
    end

    test "erases an attachment's stored file now, inside its window", ctx do
      %{user: user, vault: vault} = ctx
      att = trash_att(user, vault, "a.png")
      kept = trash_att(user, vault, "b.png")

      assert :ok = Erase.item(user, vault, :attachment, att.id)

      refute blob?(att)
      assert is_nil(reload(Attachment, att.id).storage_key)
      assert blob?(kept)
      assert listed(user, vault) == [kept.id]
      assert Erase.item(user, vault, :attachment, att.id) == {:error, :not_found}
    end

    test "refuses what is live, in another vault or another user's", ctx do
      %{user: user, vault: vault} = ctx
      {:ok, other} = Engram.Fixtures.user_with_dek_fixture()
      other_vault = insert(:vault, user: other)
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
      second = insert(:vault, user: user)

      live = put_note(user, vault, "live.md")
      note = trash_note(user, second, "n.md")
      att = trash_att(user, second, "a.png")
      foreign = trash_note(other, other_vault, "f.md")

      for {kind, id} <- [
            note: live.id,
            note: note.id,
            attachment: att.id,
            note: foreign.id,
            attachment: note.id
          ] do
        assert Erase.item(user, vault, kind, id) == {:error, :not_found}
      end

      for n <- [live, note, foreign], do: refute(stripped?(n))
      assert blob?(att)
    end

    test "an item whose name cannot be read can go", ctx do
      %{user: user, vault: vault} = ctx
      note = trash_note(user, vault, "n.md")
      att = trash_att(user, vault, "a.png")
      set!(Note, note.id, dek_version: 1)
      set!(Attachment, att.id, dek_version: 1, path_ciphertext: <<0::256>>)

      {:ok, page} = Items.list(user, vault, [])
      refute Enum.all?(page.items, & &1.readable)

      assert :ok = Erase.item(user, vault, :note, note.id)
      assert :ok = Erase.item(user, vault, :attachment, att.id)
      assert listed(user, vault) == []
    end

    test "a note the search index would not let go is still in the trash", ctx do
      %{user: user, vault: vault, bypass: bypass} = ctx
      note = trash_note(user, vault, "n.md")

      Repo.insert!(
        %ChunkPoint{
          point_id: Ecto.UUID.generate(),
          note_id: note.id,
          user_id: user.id,
          position: 0
        },
        @opts
      )

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/delete", fn conn ->
        Plug.Conn.send_resp(conn, 400, "no")
      end)

      log =
        capture_log(fn ->
          assert Erase.item(user, vault, :note, note.id) == {:error, :not_erased}
        end)

      refute stripped?(note)
      assert listed(user, vault) == [note.id]
      refute log =~ "n.md"
    end

    test "a file storage would not delete is still in the trash and restorable", ctx do
      %{user: user, vault: vault} = ctx
      att = trash_att(user, vault, "a.png")
      HookedStorage.install()

      refusals = [
        fn _ -> {:error, :boom} end,
        # The client raised: the reaper asks storage whether the file is there.
        fn _ -> raise "timeout" end
      ]

      for refuse <- refusals do
        HookedStorage.hook({:delete_many, 1}, refuse)
        HookedStorage.hook({:delete, 1}, refuse)

        capture_log(fn ->
          assert Erase.item(user, vault, :attachment, att.id) == {:error, :not_erased}
        end)

        assert is_nil(reload(Attachment, att.id).blob_gc_claimed_at)
        assert listed(user, vault) == [att.id]
      end

      assert {:ok, _} = Folders.restore_item(user, vault, :attachment, att.id)
      assert blob?(att)
    end
  end

  # The claim stays for the reaper, so the list leaves the file out; it may
  # still come back, so nobody is told it is gone.
  test "a file storage says nothing about is not reported as erased", ctx do
    %{user: user, vault: vault} = ctx
    one = trash_att(user, vault, "a.png", ago_s(60))
    two = trash_att(user, vault, "b.png", ago_s(60))
    HookedStorage.install()

    for call <- [delete_many: 1, delete: 1],
        do: HookedStorage.hook(call, fn _ -> raise "down" end)

    for call <- [get_range: 3, get_range: 4],
        do: HookedStorage.hook(call, fn _ -> {:error, :down} end)

    capture_log(fn ->
      assert Erase.item(user, vault, :attachment, one.id) == {:error, :not_erased}
      assert {:error, _} = empty(user, vault, soon())
    end)

    for a <- [one, two], do: assert(reload(Attachment, a.id).storage_key == a.storage_key)
  end

  # Tables that name a note and that a strip leaves out of its delete list.
  @not_deleted %{
    {"note_revisions", "note_id"} => "deleted by delete_revisions!/2, which needs the blob keys",
    {"note_bodies", "note_id"} => "emptied: every note keeps one row",
    {"note_index_state", "note_id"} => "emptied: every note keeps one row",
    {"note_links", "target_note_id"} => "unused column of another note's own link",
    {"keyword_feed", "note_id"} => "keyed term hashes, trimmed after 48 h at most",
    {"keyword_deletions", "note_id"} => "ids only: the log of deletes itself"
  }

  # A strip keeps the notes row, so no ON DELETE CASCADE helps it: a new table
  # must be put on its list, or here with the reason it need not be.
  test "every table that names a note is stripped or a known exception" do
    %{rows: rows} =
      Repo.query!("""
      SELECT c.conrelid::regclass::text, a.attname::text
      FROM pg_constraint c
      CROSS JOIN LATERAL unnest(c.conkey, c.confkey) AS k(col, ref)
      JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.col
      JOIN pg_attribute r ON r.attrelid = c.confrelid AND r.attnum = k.ref
      WHERE c.contype = 'f' AND c.confrelid = 'notes'::regclass AND r.attname = 'id'
      UNION
      SELECT a.attrelid::regclass::text, a.attname::text
      FROM pg_attribute a
      JOIN pg_class t ON t.oid = a.attrelid
      WHERE t.relkind IN ('r', 'p') AND t.relnamespace = 'public'::regnamespace
        AND NOT t.relispartition AND NOT a.attisdropped AND a.attname LIKE '%note_id'
      """)

    named = MapSet.new(rows, &List.to_tuple/1)
    stripped = MapSet.new(HardDelete.stripped_children(), fn {t, c} -> {t, to_string(c)} end)
    known = MapSet.union(stripped, MapSet.new(Map.keys(@not_deleted)))

    assert MapSet.difference(named, known) == MapSet.new()
    # A dropped table or column leaves its entry behind.
    assert MapSet.difference(known, named) == MapSet.new()
  end

  # The waits between the attempts, with the lowest jitter of many draws.
  defp shortest_retries do
    attempts = EmptyTrash.__opts__()[:max_attempts]

    Enum.sum_by(1..(attempts - 1), fn attempt ->
      1..50 |> Enum.map(fn _ -> EmptyTrash.backoff(%Oban.Job{attempt: attempt}) end) |> Enum.min()
    end)
  end

  describe "a run killed between claim and finalize" do
    setup %{user: user, vault: vault} do
      att = trash_att(user, vault, "a.png", ago_s(60))
      set!(Attachment, att.id, blob_gc_claimed_at: DateTime.utc_now())
      %{att: att}
    end

    test "is finished by a later retry, once its claim is stale", ctx do
      %{user: user, vault: vault, att: att} = ctx
      assert {:error, _} = empty(user, vault, soon())
      assert blob?(att)

      assert shortest_retries() > AttachmentBlobGC.stale_claim_seconds()

      # When the last retry runs.
      set!(Attachment, att.id, blob_gc_claimed_at: ago(shortest_retries()))
      assert :ok = empty(user, vault, soon())
      refute blob?(att)
      assert is_nil(reload(Attachment, att.id).storage_key)
    end

    test "is never reported as an empty trash when the job gives up", ctx do
      %{user: user, vault: vault, att: att} = ctx
      {:ok, _} = Erase.request_empty(user, vault)
      Repo.update_all(Oban.Job, set: [attempt: 9])
      set!(Attachment, att.id, deleted_at: ago_s(120))

      assert %{discard: 1} = Oban.drain_queue(queue: :cleanup)

      assert {:ok, %{items: [], emptying: false, empty_failed: true}} =
               Items.list(user, vault, [])

      # A later run that ends well covers it.
      set!(Attachment, att.id, blob_gc_claimed_at: nil)
      {:ok, _} = Oban.insert(EmptyTrash.job(user, vault, soon()))
      assert {:ok, %{emptying: true, empty_failed: false}} = Items.list(user, vault, [])
      assert %{success: 1} = Oban.drain_queue(queue: :cleanup)
      assert {:ok, %{emptying: false, empty_failed: false}} = Items.list(user, vault, [])
    end
  end

  describe "empty" do
    test "erases both kinds deleted before the press, and nothing else", ctx do
      %{user: user, vault: vault} = ctx
      {:ok, other} = Engram.Fixtures.user_with_dek_fixture()
      other_vault = insert(:vault, user: other)
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
      second = insert(:vault, user: user)

      note = trash_note(user, vault, "n.md", ago(60))
      att = trash_att(user, vault, "a.png", ago_s(60))
      live = put_note(user, vault, "live.md")
      elsewhere = trash_note(user, second, "n.md", ago(60))
      foreign = trash_att(other, other_vault, "f.png", ago_s(60))

      assert {:ok, before} = Erase.request_empty(user, vault)
      late_note = trash_note(user, vault, "late.md")
      late_att = trash_att(user, vault, "late.png")
      set!(Note, late_note.id, deleted_at: %{before | microsecond: {0, 6}})
      set!(Attachment, late_att.id, deleted_at: before)

      assert [job] = all_enqueued(worker: EmptyTrash)
      assert Erase.emptying?(vault)
      refute Erase.emptying?(second)
      {:ok, %{emptying: true}} = Items.list(user, vault, [])

      assert %{success: 1} = Oban.drain_queue(queue: :cleanup)
      assert job.queue == "cleanup"

      assert stripped?(note)
      refute blob?(att)
      for n <- [live, elsewhere, late_note], do: refute(stripped?(n))
      for a <- [foreign, late_att], do: assert(blob?(a))
      assert listed(user, vault) == Enum.sort([late_note.id, late_att.id])
      {:ok, %{emptying: false}} = Items.list(user, vault, [])
    end

    test "goes through more than one batch, and a second run is harmless", ctx do
      %{user: user, vault: vault} = ctx
      at = ago(60)

      # One shared time: the page after must break the tie on the id.
      for _ <- 1..205, do: insert(:note, user: user, vault: vault, deleted_at: at)

      assert :ok = empty(user, vault, soon())

      left =
        from(n in Note, where: n.vault_id == ^vault.id and n.content_hash != "")
        |> Repo.aggregate(:count, @opts)

      assert left == 0
      assert :ok = empty(user, vault, soon())
    end

    test "pressed twice in one second it is one job", %{user: user, vault: vault} do
      before = ~U[2026-01-01 00:00:00Z]
      {:ok, first} = Oban.insert(EmptyTrash.job(user, vault, before))
      {:ok, second} = Oban.insert(EmptyTrash.job(user, vault, before))
      assert first.id == second.id

      # A later press covers more, so it cannot join the first.
      {:ok, later} = Oban.insert(EmptyTrash.job(user, vault, ~U[2026-01-01 00:00:09Z]))
      refute later.id == first.id
    end

    test "out of time it goes on later, after at least one batch", ctx do
      %{user: user, vault: vault} = ctx
      for _ <- 1..101, do: insert(:note, user: user, vault: vault, deleted_at: ago(60))
      spent = System.monotonic_time(:millisecond) - 1

      assert Erase.empty(user, vault, soon(), spent) == :more
      assert Erase.empty(user, vault, soon(), spent) == :done
    end

    test "one refused file does not hold the rest, and the job retries", ctx do
      %{user: user, vault: vault} = ctx
      stuck = trash_att(user, vault, "stuck.png", ago_s(60))
      gone = trash_att(user, vault, "gone.png", ago_s(60))
      note = trash_note(user, vault, "n.md", ago(60))
      HookedStorage.install()

      HookedStorage.hook({:delete_many, 1}, fn _ -> {:ok, 0} end)

      HookedStorage.hook({:delete, 1}, fn [key] ->
        if key == stuck.storage_key, do: {:error, :boom}, else: :pass
      end)

      capture_log(fn -> assert {:error, _} = empty(user, vault, soon()) end)
      assert stripped?(note)
      refute blob?(gone)
      assert listed(user, vault) == [stuck.id]

      HookedStorage.unhook({:delete_many, 1})
      HookedStorage.unhook({:delete, 1})
      assert :ok = empty(user, vault, soon())
      assert listed(user, vault) == []
    end
  end
end
