defmodule Engram.Indexing.TrashDuringIndexTest do
  @moduledoc """
  A note trashed while its index job runs. The delete job can finish before
  the index job commits, so the commit must refuse a trashed note: otherwise
  its chunk rows, points and keyword docs come back after the delete.

  The vector store stub keeps the points it holds, so each test compares them
  with the note's chunk rows.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import Mox

  alias Engram.Indexing
  alias Engram.KeywordStore.Tantivy.Feed
  alias Engram.Notes
  alias Engram.Notes.ChunkPoint
  alias Engram.ServiceConfig
  alias Engram.VectorStoreStub
  alias Engram.Workers.{DeleteNoteIndex, EmbedNote, RefreshKeywordVectors}

  setup :set_mox_global
  setup :verify_on_exit!

  # Over 512 B, so each section is its own chunk.
  @pad String.duplicate("filler words here ", 40)
  @content "# One\n\nFerritin #{@pad}\n\n# Two\n\nMagnesium #{@pad}"
  @edited "# One\n\nFerritin #{@pad}\n\n# Two\n\nZinc #{@pad}"

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    ServiceConfig.put_override(:keyword_feed, true)
    store = VectorStoreStub.start!(bypass)
    Engram.Cache.clear_local(:rebuild)
    on_exit(fn -> Engram.Cache.clear_local(:rebuild) end)

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault, store: store, note: put_note!(user, vault, @content)}
  end

  test "trashed mid-job, delete job done: nothing of the note comes back", ctx do
    during_embed(ctx, fn -> trash!(ctx) end)

    assert {:discard, :note_deleted} = embed_note(ctx)

    assert rows(ctx) == []
    assert points(ctx) == []
    assert feed_ops(ctx, :upsert) == []
  end

  test "an edit trashed mid-job leaves neither its new points nor the ones it kept", ctx do
    assert :ok = embed_note(ctx)
    assert points(ctx) == rows(ctx) and rows(ctx) != []
    _ = put_note!(ctx.user, ctx.vault, @edited)
    during_embed(ctx, fn -> trash!(ctx) end)

    assert {:discard, :note_deleted} = embed_note(ctx)

    assert rows(ctx) == []
    assert points(ctx) == []
    assert List.last(feed_ops(ctx)) in [:delete_note, :delete_points]
  end

  test "trashed mid-job, then restored: the restore's job indexes it whole", ctx do
    during_embed(ctx, fn -> trash!(ctx) end)
    assert {:discard, :note_deleted} = embed_note(ctx)

    # Only the restore's own job counts, not the one the first write queued.
    Repo.delete_all(Oban.Job, skip_tenant_check: true)
    _ = restore!(ctx)
    assert_enqueued(worker: EmbedNote, args: %{note_id: ctx.note.id})
    assert :ok = embed_note(ctx)

    assert rows(ctx) != []
    assert points(ctx) == rows(ctx)
  end

  test "restored before the cleanup delete: the new job waits, so its points survive", ctx do
    during_embed(ctx, fn -> trash!(ctx) end)
    {job, store_pid} = start_held(ctx, :delete, fn -> embed_note(ctx) end)

    # The old job is inside its cleanup delete, and still holds the note.
    _ = restore!(ctx)
    assert {:snooze, _} = embed_note(ctx)

    send(store_pid, :go)
    assert {:discard, :note_deleted} = Task.await(job, 30_000)
    assert :ok = embed_note(ctx)

    assert rows(ctx) != []
    assert points(ctx) == rows(ctx)
  end

  # Point ids come from the content, so the restored note's pass writes the
  # very ids the old job is about to delete.
  test "a pass that did not wait loses its points to the cleanup, and is re-indexed", ctx do
    during_embed(ctx, fn -> trash!(ctx) end)
    {job, store_pid} = start_held(ctx, :delete, fn -> embed_note(ctx) end)

    _ = restore!(ctx)
    {:ok, restored} = Notes.get_note(ctx.user, ctx.vault, "A.md")
    assert {:ok, _} = Indexing.index_note(restored, ctx.vault)
    assert points(ctx) == rows(ctx)

    send(store_pid, :go)
    assert {:discard, :note_deleted} = Task.await(job, 30_000)
    assert points(ctx) == [], "the cleanup took the shared ids"

    assert :ok = embed_note(ctx)
    assert rows(ctx) != []
    assert points(ctx) == rows(ctx)
  end

  test "a keyword refresh whose note is trashed mid-job is discarded, not retried", ctx do
    assert {:ok, _, _, _} =
             Indexing.index_note_with_usage(ctx.note, ctx.vault, nil, index_tier: "floor")

    args = %{note_id: ctx.note.id, user_id: ctx.user.id}

    {job, store_pid} =
      start_held(ctx, :upsert, fn -> perform_job(RefreshKeywordVectors, args) end)

    trash!(ctx)
    send(store_pid, :go)

    assert {:discard, :note_deleted} = Task.await(job, 30_000)
    assert rows(ctx) == []
    assert points(ctx) == []
  end

  # No embed call in that pass, so the note is trashed while its upsert waits.
  test "a note too long to embed, trashed in its keyword-only pass, is discarded", ctx do
    too_long = {:error, {:permanent, :input_too_long}}
    stub(Engram.MockEmbedder, :embed_texts, fn _texts -> too_long end)
    stub(Engram.MockEmbedder, :embed_texts, fn _texts, _opts -> too_long end)

    {job, store_pid} = start_held(ctx, :upsert, fn -> embed_note(ctx) end)
    trash!(ctx)
    send(store_pid, :go)

    assert {:discard, :note_deleted} = Task.await(job, 30_000)
    assert rows(ctx) == []
    assert points(ctx) == []
  end

  # -- the note ---------------------------------------------------------------

  defp put_note!(user, vault, content) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "A.md", "content" => content, "mtime" => 1.0},
        actor: "api"
      )

    note
  end

  defp embed_note(ctx),
    do: perform_job(EmbedNote, %{note_id: ctx.note.id, user_id: ctx.user.id})

  # Trash the note and run its delete job to the end.
  defp trash!(ctx) do
    :ok = Notes.delete_note(ctx.user, ctx.vault, "A.md", op_id: op_id(ctx))
    [%{args: args} | _] = all_enqueued(worker: DeleteNoteIndex)
    :ok = perform_job(DeleteNoteIndex, args)
  end

  defp restore!(ctx) do
    since = DateTime.add(DateTime.utc_now(), -1, :day)
    {:ok, plan} = Notes.plan_restore(ctx.user, ctx.vault, op_id(ctx), since)

    {:ok, %{restored: [_] = restored}} =
      Notes.restore_notes(ctx.user, ctx.vault, op_id(ctx), plan.notes)

    restored
  end

  # One delete per test: any fixed uuid of the note's own will do.
  defp op_id(ctx), do: ctx.note.id

  defp rows(ctx) do
    from(p in ChunkPoint, where: p.note_id == ^ctx.note.id, select: p.point_id)
    |> Repo.all(skip_tenant_check: true)
    |> Enum.sort()
  end

  defp points(ctx), do: VectorStoreStub.points(ctx.store)

  # The note's keyword feed ops in order: what kwsearch would apply.
  defp feed_ops(ctx) do
    names = Map.new(Feed.ops(), fn {name, code} -> {code, name} end)

    %{rows: rows} =
      Repo.query!("SELECT op FROM keyword_feed WHERE user_id = $1 ORDER BY xid, seq", [
        Ecto.UUID.dump!(ctx.user.id)
      ])

    for [op] <- rows, do: Map.fetch!(names, op)
  end

  defp feed_ops(ctx, op), do: Enum.filter(feed_ops(ctx), &(&1 == op))

  defp during_embed(ctx, fun), do: VectorStoreStub.during_embed(ctx.store, fun)
  defp start_held(ctx, kind, fun), do: VectorStoreStub.start_held(ctx.store, kind, fun)
end
