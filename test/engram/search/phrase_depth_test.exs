defmodule Engram.Search.PhraseDepthTest do
  @moduledoc """
  How deep a quoted search looks, and what it loads to do so: past the
  first hundred candidates, at most fifty more that the keyword leg returned
  are read and decrypted, only when the first hundred cannot fill the page
  with exact matches, and the dense vectors are fetched for the page's pool,
  never for every candidate checked.
  """
  use Engram.DataCase, async: false

  import Mox

  alias Engram.{Crypto, Indexing, Notes, Search, ServiceConfig}
  alias Engram.Notes.ChunkPoint

  # Ranks 1..n of the keyword leg, one chunk each, ten to a note.
  @n 210
  @per_note 10

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    ServiceConfig.put_override(:qdrant_search_timeout, 30_000)

    {:ok, user} = insert(:user) |> Crypto.ensure_user_dek()
    vault = insert(:vault, user: user)

    test = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:engram, :search, :hits],
      fn _, %{count: count}, _, _ -> if self() == test, do: send(test, {:loaded, count}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)

    %{user: user, vault: vault, bypass: bypass}
  end

  test "a phrase at rank 150 is promoted to the top", ctx do
    corpus(ctx, [150])

    assert {:ok, [top | _] = hits} = search(ctx, ~s("red fox"))
    assert top.qdrant_id == point_id(150)
    assert length(hits) == 5
    assert received(:loaded) == [100, 50]
  end

  test "both loads are ranked together: the first one's match stays ahead", ctx do
    corpus(ctx, [40, 120, 150])

    assert {:ok, hits} = search(ctx, ~s("red fox"))
    assert hits |> Enum.take(3) |> ids() == [40, 120, 150]
  end

  test "a phrase past the 150 loaded is not looked for", ctx do
    corpus(ctx, [151])

    assert {:ok, hits} = search(ctx, ~s("red fox"))
    assert ids(hits) == [1, 2, 3, 4, 5]
    assert received(:asked) == [200]
  end

  test "nothing more is loaded when the first hundred fills the page", ctx do
    corpus(ctx, [10, 20, 30, 40, 50, 150])

    assert {:ok, hits} = search(ctx, ~s("red fox"))
    assert ids(hits) == [10, 20, 30, 40, 50]
    assert received(:loaded) == [100]
  end

  # Keyword leg: ranks 1..150. Meaning leg: 60 other chunks. An exact-shaped
  # query weighs the keyword leg double, so keyword rank 110 is fused near
  # 165: past 150 unless the meaning-only hits before it cost no load.
  test "past the first hundred, hits only the meaning leg returned are skipped", ctx do
    corpus(ctx, [110])

    stub(Engram.MockEmbedder, :embed_texts, fn _texts, _opts -> {:ok, [[0.1, 0.2]]} end)

    Bypass.stub(ctx.bypass, "POST", "/collections/engram_notes/points/query/batch", fn conn ->
      leg = fn ranks -> %{points: for(i <- ranks, do: %{id: point_id(i), score: 1 / i})} end
      json(conn, %{result: [leg.(151..210), leg.(1..150)]})
    end)

    assert {:ok, [top | _] = hits} = search(ctx, ~s("red fox"), mode: :hybrid)
    assert top.qdrant_id == point_id(110)
    refute Enum.any?(hits, &is_map_key(&1, :dense_only))
    assert [100, more] = received(:loaded)
    assert more <= 50
  end

  # Points outlive their trashed note until the index delete runs.
  test "trashed notes in the first hundred do not leave the page short", ctx do
    corpus(ctx, [170])

    {:ok, _} =
      Repo.with_tenant(ctx.user.id, fn ->
        Repo.update_all(
          from(n in Notes.Note,
            where:
              n.id in subquery(
                from(p in ChunkPoint,
                  where: p.point_id in ^Enum.map(1..150, &point_id/1),
                  select: p.note_id
                )
              )
          ),
          set: [deleted_at: DateTime.utc_now()]
        )
      end)

    assert {:ok, hits} = search(ctx, ~s("red fox"))
    assert ids(hits) == [170, 151, 152, 153, 154]
    assert received(:loaded) == [100, 100]
  end

  # A grouped page counts notes; two phrases count only when a chunk has both.
  test "the first hundred fills a page only with chunks holding every phrase", ctx do
    corpus(ctx, [10, 20, 30, 40, 50, 150], %{150 => "a red fox saw a blue whale"})

    assert {:ok, [top | _]} =
             search(ctx, ~s("red fox" "blue whale"), group_by_note: true)

    assert top.source_path == "N14.md"
  end

  # Until the note-id backfill is done, points without `n` pass the vector
  # store's filter, and the notes outside the scope are dropped after it.
  test "out-of-scope hits do not use up the candidates checked", ctx do
    corpus(ctx, [155])

    Engram.QdrantStub.stub_healthy(ctx.bypass, "engram_notes",
      payload_schema: fn -> %{"n" => %{"data_type" => "uuid"}} end
    )

    {:ok, inside} =
      Repo.with_tenant(ctx.user.id, fn ->
        Repo.all(
          from(p in ChunkPoint,
            where: p.point_id in ^Enum.map(71..210, &point_id/1),
            select: p.note_id,
            distinct: true
          )
        )
      end)

    Process.put(:inside, inside)
    ServiceConfig.put_override(:note_filter, __MODULE__.Scope)

    assert {:ok, hits} = search(ctx, ~s("red fox"), folder: "Health")
    assert ids(hits) == [155, 71, 72, 73, 74]
    assert received(:loaded) == [100, 40]
  end

  defmodule Scope do
    @moduledoc false
    def any?(opts), do: opts[:folder] != nil
    def resolve(_u, _v, _f, _o), do: {:ok, {:ids, Process.get(:inside)}}
  end

  test "vectors come for the pool the page is cut from, not for every candidate", ctx do
    corpus(ctx, [150])

    assert {:ok, [top | _]} = search(ctx, ~s("red fox"), diversity: 0.3)
    assert top.qdrant_id == point_id(150)
    # The default pool (20), the promoted hit first.
    assert [[first | _] = asked] = received(:vectors)
    assert first == point_id(150)
    assert length(asked) == 20
  end

  test "a failed vector retrieve keeps the promoted page", ctx do
    corpus(ctx, [150])

    Bypass.stub(ctx.bypass, "POST", "/collections/engram_notes/points", fn conn ->
      Plug.Conn.send_resp(conn, 400, "{}")
    end)

    assert {:ok, [top | _] = hits} = search(ctx, ~s("red fox"), diversity: 0.3)
    assert top.qdrant_id == point_id(150)
    assert length(hits) == 5
  end

  test "an unquoted search asks for its page and loads it once", ctx do
    corpus(ctx, [150])

    assert {:ok, hits} = search(ctx, "red fox")
    assert ids(hits) == [1, 2, 3, 4, 5]
    assert received(:asked) == [5]
    assert received(:loaded) == [5]
  end

  # -- helpers -------------------------------------------------------------

  defp search(ctx, query, opts \\ []) do
    opts = Keyword.merge([mode: :keyword, limit: 5, diversity: 0.0], opts)
    Search.search(ctx.user, ctx.vault, query, opts)
  end

  defp ids(hits),
    do: Enum.map(hits, &(&1.qdrant_id |> String.slice(-3, 3) |> String.to_integer()))

  defp point_id(i),
    do: "00000000-0000-4000-8000-000000000" <> String.pad_leading("#{i}", 3, "0")

  defp received(tag) do
    receive do
      {^tag, value} -> [value | received(tag)]
    after
      0 -> []
    end
  end

  # The ranks in `matching` hold the phrase, the others the same words apart.
  defp corpus(%{user: user, vault: vault, bypass: bypass}, matching, texts \\ %{}) do
    {:ok, dek} = Crypto.get_dek(user)
    ck = Crypto.dek_content_hash_key_from_bytes(dek)

    for ranks <- Enum.chunk_every(1..@n, @per_note) do
      path = "N#{div(hd(ranks), @per_note)}.md"
      content = Enum.map_join(ranks, "\n\n", &section(&1, matching, texts))
      attrs = %{"path" => path, "content" => content, "mtime" => 1.0}
      {:ok, note} = Notes.upsert_note(user, vault, attrs, actor: "api")
      chunks = Indexing.display_chunks(note.content, path, @per_note, note.chunker_version)
      assert map_size(chunks) == @per_note

      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          for {rank, position} <- Enum.with_index(ranks) do
            Repo.insert!(%ChunkPoint{
              point_id: point_id(rank),
              note_id: note.id,
              user_id: user.id,
              position: position,
              char_start: 0,
              char_end: 1,
              slice_sum: Indexing.text_sum(ck, chunks[position].text)
            })
          end
        end)
    end

    test = self()

    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"limit" => limit} = Jason.decode!(raw)
      send(test, {:asked, limit})
      points = for i <- 1..min(limit, @n), do: %{id: point_id(i), score: 1 / i}
      json(conn, %{result: %{points: points}})
    end)

    Bypass.stub(bypass, "POST", "/collections/engram_notes/points", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"ids" => ids, "with_vector" => ["dense"]} = Jason.decode!(raw)
      send(test, {:vectors, ids})
      json(conn, %{result: for(id <- ids, do: %{id: id, vector: %{dense: [1.0, 0.0]}})})
    end)
  end

  # Long enough (over 512 bytes) to stay a chunk of its own.
  defp section(i, matching, texts) do
    default = if i in matching, do: "we saw a red fox today", else: "the fox was not red"

    "# Part #{i}\n\n#{Map.get(texts, i, default)}. " <>
      String.duplicate("plain filler words ", 32)
  end

  defp json(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(body))
  end
end
