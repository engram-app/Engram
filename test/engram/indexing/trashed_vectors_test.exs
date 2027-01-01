defmodule Engram.Indexing.TrashedVectorsTest do
  @moduledoc """
  `trashed_vectors_keep_hours`: a trashed note leaves search and its keyword
  docs at once, keeps its vectors and chunk rows for the wait, and a restore
  inside it embeds and charges nothing. Off (the default), a delete removes
  everything at once, as before the flag.

  The vector store stub keeps the points it holds, so each test compares them
  with the chunk rows. A test reaches the end of a wait by ageing `deleted_at`.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import Engram.ServiceFlagsHelpers, only: [use_source: 1]
  import Mox

  alias Engram.Indexing
  alias Engram.Indexing.ChunkRows
  alias Engram.Indexing.{TrashedVectors, VectorCache}
  alias Engram.KeywordIndex.Stats
  alias Engram.KeywordStore.Tantivy.Feed
  alias Engram.Notes
  alias Engram.Notes.{ChunkPoint, Note}
  alias Engram.QdrantStub
  alias Engram.ServiceConfig
  alias Engram.Trash.Erase
  alias Engram.UsageMeters
  alias Engram.VectorStoreStub

  alias Engram.Workers.{
    DeleteNoteIndex,
    EmbedNote,
    EmptyTrash,
    OrphanSweep,
    PurgeTrashedVectors,
    TrashPurgeOwner
  }

  setup :set_mox_global
  setup :verify_on_exit!

  @skip [skip_tenant_check: true]
  @hours 24

  # Over 512 B, so each section is its own chunk.
  @pad String.duplicate("filler words here ", 40)
  @content "# One\n\nFerritin #{@pad}\n\n# Two\n\nMagnesium #{@pad}"
  @edited "# One\n\nFerritin #{@pad}\n\n# Two\n\nZinc #{@pad}"

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    ServiceConfig.put_override(:keyword_feed, true)
    store = VectorStoreStub.start!(bypass)
    clear_caches()
    on_exit(&clear_caches/0)

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    vault = insert(:vault, user: user)
    %{bypass: bypass, user: user, vault: vault, store: store}
  end

  defp clear_caches,
    do: for(c <- [:rebuild, :trashed_vectors_armed, :avgdl], do: Engram.Cache.clear_local(c))

  describe "off, the default" do
    test "a delete removes the vectors and chunk rows at once and schedules nothing", ctx do
      note = indexed!(ctx, "A.md")
      assert TrashedVectors.keep_hours() == 0

      trash!(ctx, note)

      assert rows(note) == []
      assert VectorStoreStub.points(ctx.store) == []
      refute_enqueued(worker: PurgeTrashedVectors)
      assert TrashedVectors.note_ids(ctx.user.id, nil, 10) == []
    end

    test "a restore embeds the note again", ctx do
      note = indexed!(ctx, "A.md")
      trash!(ctx, note)
      before = VectorStoreStub.embeds(ctx.store)

      restore!(ctx, note)

      assert VectorStoreStub.embeds(ctx.store) > before
    end
  end

  describe "a delete inside the wait" do
    setup :wait_on

    test "keeps the vectors and rows, and drops the keyword docs at once", ctx do
      note = indexed!(ctx, "A.md")
      kept = rows(note)

      deletes = VectorStoreStub.deletes_during(ctx.store, fn -> trash!(ctx, note) end)

      assert kept != [] and rows(note) == kept
      assert VectorStoreStub.points(ctx.store) == kept
      assert deletes == []
      assert List.last(feed_ops(ctx)) == :delete_note
      assert TrashedVectors.note_ids(ctx.user.id, nil, 10) == [note.id]
    end

    test "gives the owner one removal job, just past the wait, for many notes", ctx do
      for path <- ~w(A.md B.md C.md), do: trash!(ctx, indexed!(ctx, path))

      assert [job] = all_enqueued(worker: PurgeTrashedVectors)
      assert job.args == %{"user_id" => ctx.user.id}
      wait = DateTime.diff(job.scheduled_at, DateTime.utc_now())
      assert_in_delta wait, @hours * 3600 + 60, 60
    end

    test "a restore embeds nothing, charges nothing, and lists the keyword docs again", ctx do
      note = indexed!(ctx, "A.md")
      kept = rows(note)
      trash!(ctx, note)
      embeds = VectorStoreStub.embeds(ctx.store)
      charged = UsageMeters.lifetime_embed_tokens(ctx.user.id)
      assert embeds > 0 and charged > 0
      listed = length(feed_ops(ctx))

      restore!(ctx, note)

      assert VectorStoreStub.embeds(ctx.store) == embeds
      assert UsageMeters.lifetime_embed_tokens(ctx.user.id) == charged
      assert rows(note) == kept
      assert VectorStoreStub.points(ctx.store) == kept
      assert :upsert in Enum.drop(feed_ops(ctx), listed)
    end

    test "a note edited before its delete embeds only the changed chunk after a restore", ctx do
      note = indexed!(ctx, "A.md")
      _ = put_note!(ctx, "A.md", @edited)
      trash!(ctx, note)
      before = VectorStoreStub.embeds(ctx.store)

      restore!(ctx, note)

      assert VectorStoreStub.embeds(ctx.store) == before + 1
      assert VectorStoreStub.points(ctx.store) == rows(note)
    end

    test "delete, restore, delete waits from the last delete", ctx do
      note = indexed!(ctx, "A.md")
      kept = rows(note)
      trash!(ctx, note)
      restore!(ctx, note)
      trash!(ctx, note)

      # The first delete's job runs: the note's wait has started again.
      assert :ok = purge(ctx)
      assert rows(note) == kept
      assert [_next] = all_enqueued(worker: PurgeTrashedVectors)

      age!(note, @hours + 1)
      assert :ok = purge(ctx)
      assert rows(note) == []
      assert VectorStoreStub.points(ctx.store) == []
    end

    test "counts toward neither the account's points nor the average length", ctx do
      live = indexed!(ctx, "A.md")
      alone = fresh_avgdl(ctx)
      long = indexed!(ctx, "B.md", @content <> String.duplicate(" more", 400))
      assert Indexing.point_count(ctx.user.id, exact: true) == length(rows(live) ++ rows(long))
      assert fresh_avgdl(ctx) != alone

      trash!(ctx, long)

      assert Indexing.point_count(ctx.user.id, exact: true) == length(rows(live))
      assert Indexing.point_count(ctx.user.id) == length(rows(live))
      assert fresh_avgdl(ctx) == alone
    end

    test "a job that runs before the flags load waits for them", ctx do
      note = indexed!(ctx, "A.md")
      :ok = delete!(ctx, note)
      use_source({:file, "/nonexistent/service_flags.json"})

      assert {:snooze, _} = perform_job(DeleteNoteIndex, delete_args(note))
      assert {:snooze, _} = purge(ctx)
      assert rows(note) != []
    end
  end

  describe "the removal" do
    setup :wait_on

    test "takes what is due, by point id, and leaves live and waiting notes", ctx do
      [due, waiting, live] = for p <- ~w(A.md B.md C.md), do: indexed!(ctx, p)
      gone = rows(due)
      trash!(ctx, due)
      trash!(ctx, waiting)
      age!(due, @hours + 1)

      deletes = VectorStoreStub.deletes_during(ctx.store, fn -> assert :ok = purge(ctx) end)

      assert rows(due) == []
      assert VectorStoreStub.points(ctx.store) == Enum.sort(rows(waiting) ++ rows(live))
      assert [%{"points" => ids}] = deletes
      assert Enum.sort(ids) == gone
      # And it has scheduled the one still waiting.
      assert [_next] = all_enqueued(worker: PurgeTrashedVectors)
    end

    test "leaves another account's trashed notes alone", ctx do
      {:ok, other} = insert(:user) |> Engram.Crypto.ensure_user_dek()
      theirs = Map.merge(ctx, %{user: other, vault: insert(:vault, user: other)})
      [mine, not_mine] = [indexed!(ctx, "A.md"), indexed!(theirs, "A.md")]
      kept = rows(not_mine)
      trash!(ctx, mine)
      trash!(theirs, not_mine)
      age!(mine, @hours + 1)
      age!(not_mine, @hours + 1)

      # Asked for both notes as one owner: only that owner's go.
      assert {:ok, 1} =
               Indexing.delete_trashed_index(
                 ctx.user.id,
                 [mine.id, not_mine.id],
                 TrashedVectors.cutoff()
               )

      assert rows(mine) == []
      assert rows(not_mine) == kept
      assert VectorStoreStub.points(ctx.store) == kept
      assert TrashedVectors.note_ids(ctx.user.id, nil, 10) == [mine.id]
    end

    test "goes page by page and gives its slot back when its time is up", ctx do
      ids = trashed_rows!(ctx, 250)

      deletes =
        VectorStoreStub.deletes_during(ctx.store, fn ->
          assert {:snooze, 1} = PurgeTrashedVectors.run(ctx.user.id, 0)
          assert left(ids) == 150

          assert :ok = PurgeTrashedVectors.run(ctx.user.id)
        end)

      assert left(ids) == 0

      assert [100, 100, 50] =
               for(
                 %{"points" => points} <- deletes,
                 do: length(points)
               )
    end

    test "an outage snoozes and keeps the rows, so the next run finishes", ctx do
      note = indexed!(ctx, "A.md")
      trash!(ctx, note)
      age!(note, @hours + 1)
      VectorStoreStub.down(ctx.store, true)

      assert {:snooze, _} = purge(ctx)
      assert rows(note) != []

      VectorStoreStub.down(ctx.store, false)
      assert :ok = purge(ctx)
      assert rows(note) == []
      assert VectorStoreStub.points(ctx.store) == []
    end

    test "a note restored while its points are being deleted is indexed again", ctx do
      note = indexed!(ctx, "A.md")
      trash!(ctx, note)
      age!(note, @hours + 1)
      {job, store_pid} = VectorStoreStub.start_held(ctx.store, :delete, fn -> purge(ctx) end)

      # Its rows are still there: the job has not reached them.
      _ = restore_rows!(ctx, note)
      send(store_pid, :go)
      assert :ok = Task.await(job, 30_000)
      assert rows(note) != [], "a live note keeps its rows"
      assert VectorStoreStub.points(ctx.store) == []

      assert :ok = embed(note)
      assert rows(note) != []
      assert VectorStoreStub.points(ctx.store) == rows(note)
    end

    test "with the flag back at 0, a waiting job removes what is left", ctx do
      note = indexed!(ctx, "A.md")
      trash!(ctx, note)
      ServiceConfig.put_override(:trashed_vectors_keep_hours, 0)

      assert :ok = purge(ctx)

      assert rows(note) == []
      assert VectorStoreStub.points(ctx.store) == []
    end
  end

  describe "a delete right after the removal job ran" do
    setup :wait_on

    test "gets a job of its own, though the owner's was seen minutes ago", ctx do
      [a, b] = for p <- ~w(A.md B.md), do: indexed!(ctx, p)
      trash!(ctx, a)
      restore!(ctx, a)
      worker = inspect(PurgeTrashedVectors)
      Repo.delete_all(from(j in Oban.Job, where: j.worker == ^worker), @skip)
      assert :ok = purge(ctx)
      refute_enqueued(worker: PurgeTrashedVectors)

      trash!(ctx, b)

      assert_enqueued(worker: PurgeTrashedVectors, args: %{"user_id" => ctx.user.id})
    end
  end

  describe "deletes that never wait" do
    setup :wait_on

    test "delete forever", ctx do
      note = indexed!(ctx, "A.md")
      trash!(ctx, note)

      assert :ok = Erase.item(ctx.user, ctx.vault, :note, note.id)

      assert rows(note) == []
      assert VectorStoreStub.points(ctx.store) == []
    end

    test "empty trash", ctx do
      note = indexed!(ctx, "A.md")
      trash!(ctx, note)
      soon = DateTime.add(DateTime.utc_now(:second), 60)
      args = Map.new(EmptyTrash.job(ctx.user, ctx.vault, soon).changes.args)

      assert :ok = perform_job(EmptyTrash, args)

      assert rows(note) == []
      assert VectorStoreStub.points(ctx.store) == []
    end

    # With the longest wait a late removal meets the purge: whichever runs first.
    test "the trash purge, when it runs before the removal", ctx do
      ServiceConfig.put_override(:trash_purge, true)
      ServiceConfig.put_override(:trashed_vectors_keep_hours, 648)
      note = indexed!(ctx, "A.md")
      trash!(ctx, note)
      age!(note, 31 * 24)

      assert :ok = perform_job(TrashPurgeOwner, %{"user_id" => ctx.user.id})

      assert rows(note) == []
      assert VectorStoreStub.points(ctx.store) == []
      assert :ok = purge(ctx), "the removal job finds nothing left"
    end
  end

  describe "the daily orphan sweep" do
    setup :wait_on

    test "flag back at 0: brings the waiting job forward, which then removes all", ctx do
      note = indexed!(ctx, "A.md")
      trash!(ctx, note)
      ServiceConfig.put_override(:trashed_vectors_keep_hours, 0)
      lists_nothing(ctx.bypass)

      assert :ok = perform_job(OrphanSweep, %{})

      assert [job] = all_enqueued(worker: PurgeTrashedVectors)
      assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) <= 120
      assert :ok = purge(ctx)
      assert rows(note) == []
      assert VectorStoreStub.points(ctx.store) == []
    end

    test "an unchanged wait: the waiting job stays where it is", ctx do
      trash!(ctx, indexed!(ctx, "A.md"))
      [before] = all_enqueued(worker: PurgeTrashedVectors)

      assert PurgeTrashedVectors.pull_forward() == 0

      assert [%{scheduled_at: at}] = all_enqueued(worker: PurgeTrashedVectors)
      assert at == before.scheduled_at
    end

    test "leaves a note inside its wait, and has an overdue one removed whole", ctx do
      [waiting, overdue] = for p <- ~w(A.md B.md), do: indexed!(ctx, p)
      for note <- [waiting, overdue], do: trash!(ctx, note)
      age!(overdue, @hours + 4)
      Repo.delete_all(Oban.Job, @skip)
      lists_nothing(ctx.bypass)

      assert :ok = perform_job(OrphanSweep, %{})

      assert [%{args: %{"note_id" => id} = args}] = all_enqueued(worker: DeleteNoteIndex)
      assert id == overdue.id

      # What a release without the removal job runs after a rollback, too.
      assert :ok = perform_job(DeleteNoteIndex, args)
      assert rows(overdue) == []
      assert rows(waiting) != []
    end
  end

  test "fingerprints are cleared on the rows naming the given points, no others", ctx do
    note = indexed!(ctx, "A.md")
    [gone | _] = rows(note)

    Repo.with_tenant!(ctx.user.id, fn ->
      assert ChunkRows.clear_fingerprints!({:points, [gone]}) == 1
    end)

    cleared =
      Repo.all(
        from(p in ChunkPoint,
          where: p.note_id == ^note.id and is_nil(p.context_hmac),
          select: p.point_id
        ),
        @skip
      )

    assert cleared == [gone]
  end

  # -- helpers ----------------------------------------------------------------

  # What the sweep's other steps read.
  defp lists_nothing(bypass) do
    QdrantStub.stub_facet(bypass, "engram_notes", [])

    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/scroll", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result":{"points":[],"next_page_offset":null}}))
    end)
  end

  defp wait_on(_ctx), do: ServiceConfig.put_override(:trashed_vectors_keep_hours, @hours)

  defp put_note!(ctx, path, content) do
    {:ok, note} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{"path" => path, "content" => content, "mtime" => 1.0},
        actor: "api"
      )

    note
  end

  defp indexed!(ctx, path, content \\ @content) do
    note = put_note!(ctx, path, content)
    assert :ok = embed(note)
    assert rows(note) != []
    note
  end

  defp fresh_avgdl(ctx) do
    Engram.Cache.clear_local(:avgdl)
    Stats.avgdl(ctx.user.id, ctx.vault.id)
  end

  defp embed(note), do: perform_job(EmbedNote, %{note_id: note.id, user_id: note.user_id})
  defp purge(ctx), do: perform_job(PurgeTrashedVectors, %{"user_id" => ctx.user.id})

  # Deletes the note and runs its delete job to the end.
  defp trash!(ctx, note) do
    :ok = delete!(ctx, note)
    assert :ok = perform_job(DeleteNoteIndex, delete_args(note))
  end

  # One delete per note: its own id serves as the delete's id.
  defp delete!(ctx, note), do: Notes.delete_note(ctx.user, ctx.vault, note.path, op_id: note.id)

  defp delete_args(note) do
    [%{args: args} | _] =
      all_enqueued(worker: DeleteNoteIndex, args: %{"note_id" => note.id})

    args
  end

  # Restores the note and runs the index job the restore queues. Without the
  # 24 h text cache: a note embedded longer ago than that has no row in it, and
  # a hit would hide what the restore itself reuses.
  defp restore!(ctx, note) do
    Repo.delete_all(VectorCache.Entry, @skip)
    Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.EmbedNote"), @skip)
    restore_rows!(ctx, note)
    assert_enqueued(worker: EmbedNote, args: %{note_id: note.id})
    assert :ok = embed(note)
  end

  defp restore_rows!(ctx, note) do
    since = DateTime.add(DateTime.utc_now(), -30, :day)
    {:ok, plan} = Notes.plan_restore(ctx.user, ctx.vault, note.id, since)

    {:ok, %{restored: [_]}} = Notes.restore_notes(ctx.user, ctx.vault, note.id, plan.notes)
  end

  defp age!(note, hours) do
    at = DateTime.add(DateTime.utc_now(), -hours, :hour)

    {1, _} =
      Repo.update_all(from(n in Note, where: n.id == ^note.id), [set: [deleted_at: at]], @skip)
  end

  # `n` notes trashed past the wait, one point each.
  defp trashed_rows!(ctx, n) do
    at = DateTime.add(DateTime.utc_now(), -(@hours + 1), :hour)

    ids =
      Engram.Fixtures.insert_notes!(
        ctx.user,
        ctx.vault,
        for(_ <- 1..n, do: build(:note, deleted_at: at))
      )

    pairs = for id <- ids, do: {id, Ecto.UUID.generate()}
    :ok = Engram.Fixtures.insert_chunks!(ctx.user, ctx.vault.id, pairs)
    ids
  end

  defp left(ids),
    do: Repo.aggregate(from(p in ChunkPoint, where: p.note_id in ^ids), :count, @skip)

  defp rows(note) do
    from(p in ChunkPoint, where: p.note_id == ^note.id, select: p.point_id)
    |> Repo.all(@skip)
    |> Enum.sort()
  end

  # The account's keyword feed ops in order: what kwsearch would apply.
  defp feed_ops(ctx) do
    names = Map.new(Feed.ops(), fn {name, code} -> {code, name} end)

    %{rows: rows} =
      Repo.query!("SELECT op FROM keyword_feed WHERE user_id = $1 ORDER BY xid, seq", [
        Ecto.UUID.dump!(ctx.user.id)
      ])

    for [op] <- rows, do: Map.fetch!(names, op)
  end
end
