defmodule Engram.Indexing.EmptyPointsTest do
  @moduledoc """
  `empty_point_skip`: a keyword-only chunk's point holds no vector once the
  keyword vectors are out of the vector store, so it is not written and its
  row says so. Search, the keyword feed and Voyage see no difference.
  async: false: the caches are node-wide.
  """
  use Engram.DataCase, async: false

  import Mox

  alias Engram.Crypto
  alias Engram.FakeDenseStore, as: Store
  alias Engram.Indexing
  alias Engram.Indexing.ChunkRows
  alias Engram.Indexing.EmptyPoints
  alias Engram.KeywordStore.Tantivy.Feed
  alias Engram.Notes
  alias Engram.Notes.ChunkPoint
  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant

  setup :set_mox_global
  setup :verify_on_exit!

  @col "engram_notes"
  @frontmatter "---\nstatus: active\nowner: sam\n---\n"
  @content @frontmatter <> "# Plan\n\nRunning containers in production."
  @edited @frontmatter <> "# Plan\n\nRunning containers at the edge."

  setup tags do
    clear()
    on_exit(&clear/0)
    test_pid = self()

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      send(test_pid, {:embedded, length(texts)})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3, 0.4] end)}
    end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)
    store = Store.start(%{keyword: false})

    # kwsearch serves keyword reads, and the stored keyword vectors are gone.
    ServiceConfig.put_override(:keyword_feed, true)
    ServiceConfig.put_override(:keyword_read, :tantivy)
    ServiceConfig.put_override(:keyword_sparse_write, false)
    Qdrant.probe_keyword_vector(@col)
    if !tags[:default], do: skip(true)

    %{user: user, vault: vault, store: store}
  end

  defp clear, do: Enum.each([:qdrant_keyword_vector, :rebuild], &Engram.Cache.clear_local/1)
  defp skip(on?), do: ServiceConfig.put_override(:empty_point_skip, on?)

  defp write(ctx, content) do
    {:ok, note} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{"path" => "plan.md", "content" => content, "mtime" => 1.0},
        actor: "api"
      )

    {:ok, note} = Crypto.maybe_decrypt_note_fields(note, ctx.user)
    note
  end

  defp index(ctx, note, opts \\ []) do
    {:ok, count, _bytes, _dense?} =
      Indexing.index_note_with_usage(note, ctx.vault, ctx.user, opts)

    count
  end

  defp rows(note),
    do: Repo.all(from(p in ChunkPoint, where: p.note_id == ^note.id), skip_tenant_check: true)

  defp absent(note), do: ids(for %{no_point: true} = r <- rows(note), do: r)
  defp present(note), do: ids(for %{no_point: nil} = r <- rows(note), do: r)
  defp ids(rows), do: rows |> Enum.map(& &1.point_id) |> Enum.sort()
  defp stored(ctx), do: ctx.store |> Store.points() |> Map.keys() |> Enum.sort()

  defp fed(note) do
    from(f in "keyword_feed",
      where: f.note_id == type(^note.id, Ecto.UUID) and f.op == ^Feed.ops().upsert,
      distinct: true,
      select: type(f.point_id, Ecto.UUID)
    )
    |> Repo.all(skip_tenant_check: true)
    |> Enum.sort()
  end

  # What was sent to the vector store (upserted points) and to the embedder.
  defp sent(points \\ [], embeds \\ 0) do
    receive do
      {:store, "PUT", "/collections/engram_notes/points", body} ->
        sent(points ++ body["points"], embeds)

      {:store, _, _, _} ->
        sent(points, embeds)

      {:embedded, n} ->
        sent(points, embeds + n)
    after
      0 -> {points, embeds}
    end
  end

  defp mark(ids), do: ChunkRows.mark_no_point!(ids)

  describe "off" do
    @tag :default
    test "by default: a keyword-only chunk's empty point is written, its row unmarked", ctx do
      note = write(ctx, @content)
      count = index(ctx, note)

      assert absent(note) == []
      assert length(stored(ctx)) == count
      assert stored(ctx) == present(note)
      assert {_id, %{}} = Enum.find(Store.points(ctx.store), &(elem(&1, 1) == %{}))
    end

    # Self-host keeps its keywords in those very points.
    test "while the sparse store is read, written or still in the collection", ctx do
      assert EmptyPoints.skip?()

      for {key, value} <- [keyword_read: :sparse, keyword_sparse_write: true] do
        Store.set(ctx.store, %{keyword: true})
        Qdrant.probe_keyword_vector(@col)
        ServiceConfig.put_override(key, value)
        refute EmptyPoints.skip?()
      end

      # Writes stopped, vector not dropped yet: the undo of the stop writes it
      # onto every point, so every point must be there.
      ServiceConfig.put_override(:keyword_read, :tantivy)
      ServiceConfig.put_override(:keyword_sparse_write, false)
      refute EmptyPoints.skip?()

      note = write(ctx, @content)
      assert stored(ctx) == []
      assert index(ctx, note) == length(stored(ctx))
      assert absent(note) == []
    end
  end

  test "a keyword-only chunk gets a marked row and a feed doc, but no point", ctx do
    note = write(ctx, @content)
    count = index(ctx, note)

    assert [_ | _] = absent(note)
    assert [_ | _] = present(note)
    assert stored(ctx) == present(note)
    assert fed(note) == ids(rows(note))
    assert length(rows(note)) == count
    assert Enum.all?(Store.points(ctx.store), fn {_id, held} -> is_map_key(held, "dense") end)
  end

  test "an edit keeps the marked row, with no point and no embedding for it", ctx do
    index(ctx, write(ctx, @content))
    note = write(ctx, @content)
    assert [_ | _] = kept = absent(note)
    _ = sent()

    note = write(ctx, @edited)
    index(ctx, note)

    assert absent(note) == kept
    assert stored(ctx) == present(note)
    assert {[%{"vector" => %{"dense" => _}}], 1} = sent()
  end

  test "a floor index writes no point and keeps the note findable by keyword", ctx do
    note = write(ctx, @content)
    index(ctx, note)
    index(ctx, note, index_tier: "floor")

    assert stored(ctx) == []
    assert present(note) == []
    assert fed(note) -- absent(note) != fed(note)
  end

  test "a deferred chunk's later dense pass creates its point whole", ctx do
    note = write(ctx, @content)
    index(ctx, note, dense: false)
    assert stored(ctx) == []
    assert present(note) == []
    assert {[], 0} = sent()

    index(ctx, note)

    assert {[_ | _] = points, embeds} = sent()
    assert embeds == length(points)
    assert Enum.sort(Enum.map(points, & &1["id"])) == present(note)

    for %{"vector" => vector, "payload" => payload} <- points do
      assert is_map_key(vector, "dense")
      assert payload |> Map.keys() |> Enum.sort() == ["n", "u", "v"]
    end
  end

  test "switched off again, the next pass writes the empty points back for free", ctx do
    note = write(ctx, @content)
    index(ctx, note)
    assert [_ | _] = left_out = absent(note)
    _ = sent()

    skip(false)
    index(ctx, note)

    assert absent(note) == []
    assert stored(ctx) == present(note)
    assert {points, 0} = sent()
    assert points |> Enum.map(& &1["id"]) |> Enum.sort() == left_out
    assert Enum.all?(points, &(&1["vector"] == %{}))
  end

  # `docs/context/qdrant-4bit-vectors.md`, after step 5.
  test "with only the 512-number vector left, a rebuild copies it and pays nothing", ctx do
    note = write(ctx, @content)
    index(ctx, note)
    left = Enum.map(1..512, &(&1 / 1))
    points = Map.new(stored(ctx), &{&1, %{"dense4_512" => left}})
    assert points != %{}
    dims = %{"dense4_512" => 512}
    Store.set(ctx.store, %{vectors: ["dense4_512"], dims: dims, points: points})
    clear()
    _ = sent()

    index(ctx, note, rebuild: true)

    assert {[_ | _] = written, 0} = sent()
    for point <- written, do: assert(point["vector"] == %{"dense4_512" => left})
    assert Store.points(ctx.store) == points
  end

  test "a marked row never passes for a stored vector: the dense chunk is embedded", ctx do
    note = write(ctx, @content)
    index(ctx, note)
    [dense] = present(note)
    mark([dense])
    Store.delete_point(ctx.store, dense)
    _ = sent()

    index(ctx, note)

    # Paid or from the vector cache, as for any chunk with nothing stored.
    assert {[%{"id" => ^dense, "vector" => %{"dense" => _}}], _embeds} = sent()
    assert present(note) == [dense]
  end

  test "a pass planned before the removal job marked its rows keeps the mark", ctx do
    skip(false)
    index(ctx, write(ctx, @content))
    note = write(ctx, @edited)
    skip(true)

    {:ok, prepared} = Indexing.prepare_index(note, ctx.vault, ctx.user)
    empty = for {id, held} <- Store.points(ctx.store), held == %{}, do: id
    assert [_ | _] = empty
    assert empty -- Enum.map(prepared.reused_point_ids, &to_string/1) == []

    assert Enum.sort(mark(empty)) == Enum.sort(empty)
    Enum.each(empty, &Store.delete_point(ctx.store, &1))
    assert {:ok, _} = Indexing.commit_index(prepared)

    assert absent(note) == Enum.sort(empty)
    assert stored(ctx) == present(note)
  end
end
