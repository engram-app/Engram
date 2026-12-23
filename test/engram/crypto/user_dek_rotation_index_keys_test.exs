defmodule Engram.Crypto.UserDekRotationIndexKeysTest do
  @moduledoc """
  Every key the index matches on derives from the DEK: the filter HMACs
  (`Crypto.dek_filter_key/1`, held in Postgres: the note row and
  `note_attrs`) and the chunk-reuse fingerprints
  (`Crypto.dek_content_hash_key/1`). A rotation that missed them would leave
  type/tag/folder filters matching nothing, and make the next index of every
  note re-embed every chunk. The keyword (sparse) vectors are keyed on the
  filter key too. Since R3a no point carries a filter key (`u`, `v`, `n`).

  Nothing touches Qdrant between the note rewrap and the flip: a failure
  there strands the notes under a DEK that was never saved. The sparse
  vectors are refreshed after the flip (the paced `ReconcileEmbeddings` keyword
  top-up queues `RefreshKeywordVectors`).

  Qdrant is a small in-memory fake behind Bypass: it keeps each point's
  payload and answers a query with the points its filter matches. The writer
  indexes v5 points; the v3 variants re-key them to the legacy layout
  (`Engram.LegacyPoints`) that self-host collections still hold.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import Mox

  alias Engram.Crypto
  alias Engram.Crypto.UserDekRotation
  alias Engram.Indexing
  alias Engram.Notes
  alias Engram.Notes.ChunkPoint
  alias Engram.QueryRecorder
  alias Engram.Search
  alias Engram.ServiceConfig
  alias Engram.Vector.PayloadKeys
  alias Engram.Workers.{ReconcileEmbeddings, ReconcileNotePayloads, RefreshKeywordVectors}

  setup :verify_on_exit!

  @content """
  ---
  type: Playbook
  tags: [ops, oncall]
  ---
  # Pager Runbook

  Intro paragraph about the pager.

  ## Escalation

  Page the secondary after fifteen minutes.

  ## Handoff

  Write the handoff note before signing off.
  """

  setup do
    {:ok, store} =
      Agent.start_link(fn ->
        %{points: %{}, vectors: %{}, queries: [], upserts: 0, fail: false}
      end)

    bypass = Bypass.open()
    Engram.ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    Bypass.stub(bypass, :any, :any, &fake_qdrant(&1, store))
    Engram.QdrantStub.stub_healthy(bypass)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture(dek_version: 1)
    vault = Engram.Fixtures.insert_vault!(user, "KeysVault")

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "Ops/Pager.md", "content" => @content},
        actor: "api"
      )

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      send(self(), {:embedded, texts})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts ->
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    assert {:ok, chunks} = Indexing.index_note(fresh(note, user), vault)
    assert chunks > 2, "the fixture must produce several chunks"
    assert drain_embedded() != [], "the first index embeds"

    # What EmbedNote stamps once the note is indexed.
    {1, _} =
      Repo.update_all(
        from(n in Notes.Note,
          where: n.id == ^note.id,
          update: [
            set: [
              embed_hash: n.content_hash,
              dense_indexed_hash: n.content_hash,
              chunker_version: ^Engram.Parsers.Markdown.chunker_version(),
              keyword_version: ^Engram.KeywordIndex.version()
            ]
          ]
        ),
        [],
        skip_tenant_check: true
      )

    %{user: user, vault: vault, note: note, store: store}
  end

  # The fingerprint remap writes chunk_points, and every chunk statement's trigger
  # takes the note's `note_index_state` row: the note lock must come first,
  # as for every chunk writer (`ChunkRows`, "Lock order"), or a concurrent
  # reindex of the note can deadlock with it.
  test "the chunk fingerprint remap locks the note before its chunk writes", ctx do
    # `:ok` is rotate_user's result, the list every statement it ran.
    {:ok, queries} = QueryRecorder.record(fn -> UserDekRotation.rotate_user(ctx.user.id) end)

    sqls = Enum.map(queries, & &1.sql)
    remap = Enum.find_index(sqls, &(&1 =~ ~r/^UPDATE "chunk_points" .*"context_hmac"/s))
    assert remap, "the rotation must remap the note's chunk fingerprints"
    assert Enum.at(sqls, remap - 1) =~ ~r/^SELECT id::text FROM notes WHERE id = ANY.*FOR UPDATE/
  end

  for layout <- [:v5, :v3] do
    @tag layout: layout
    test "a type/tag/folder search finds the note once the post-flip heal ran (#{layout} points)",
         ctx do
      if ctx.layout == :v3, do: Engram.LegacyPoints.rekey!(ctx.note, ctx.user, ctx.store)

      assert :ok = UserDekRotation.rotate_user(ctx.user.id)
      user = reload_user(ctx.user)

      # No payload heal: the filters resolve in Postgres, under the new key.
      refute_enqueued(worker: ReconcileNotePayloads)

      # The resparse is the paced sweep's, asked for after the commit.
      assert_enqueued(worker: Engram.Workers.ReconcileEmbeddings, args: %{"mode" => "reverify"})
      assert Repo.reload!(ctx.note, skip_tenant_check: true).keyword_version == nil

      # v5 points only: a v3 point's text lives in its payload under the
      # retired DEK until the rotation's text sweep, which this fake does not
      # replay; the filter path is the same for both layouts.
      for opts <- [[type: "Playbook"], [tags: ["ops"]], [folder: "Ops"]], ctx.layout == :v5 do
        assert {:ok, hits} =
                 Search.search(user, ctx.vault, "pager", [mode: :vector, diversity: 0.0] ++ opts)

        assert hits != [] and Enum.all?(hits, &(&1.source_path == "Ops/Pager.md")),
               "a #{inspect(opts)} search must still find the note"
      end
    end
  end

  # The outage outlasts the post-flip retries, so the point keys (and, on v3
  # points, the point text) stay under the DEK the flip retired. The notes
  # are queued for a rebuild as OUR maintenance (version-stale, fingerprints
  # cleared): a Free user at the cap still gets dense vectors back, and their
  # meter does not move.
  for layout <- [:v5, :v3] do
    @tag layout: layout
    test "a Qdrant outage during the rotation neither fails it nor strands the notes (#{layout} points)",
         ctx do
      legacy =
        if ctx.layout == :v3,
          do: Engram.LegacyPoints.rekey!(ctx.note, ctx.user, ctx.store) |> Map.values(),
          else: []

      outage_rebuild(ctx, legacy)
    end
  end

  defp outage_rebuild(ctx, legacy_ids) do
    prev = Application.get_env(:engram, :limits_enforced)
    Application.put_env(:engram, :limits_enforced, true)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:engram, :limits_enforced),
        else: Application.put_env(:engram, :limits_enforced, prev)
    end)

    Engram.UsageMeters.add_embed_tokens(ctx.user.id, 20_000_000)
    used = Engram.UsageMeters.lifetime_embed_tokens(ctx.user.id)
    Agent.update(ctx.store, &%{&1 | fail: true})

    assert :ok = UserDekRotation.rotate_user(ctx.user.id)

    user = reload_user(ctx.user)
    assert user.dek_rotation_locked_at == nil
    assert fresh(ctx.note, user).content =~ "Page the secondary"
    assert_enqueued(worker: Engram.Workers.ReconcileEmbeddings, args: %{"mode" => "reverify"})

    raw = Repo.one!(from(n in Notes.Note, where: n.id == ^ctx.note.id), skip_tenant_check: true)
    assert raw.chunker_version == nil, "version-stale, so EmbedNote rebuilds it as maintenance"
    assert raw.embed_hash == raw.content_hash, "never the metered content path"

    assert Repo.all(
             from(c in ChunkPoint, where: c.note_id == ^ctx.note.id, select: c.context_hmac),
             skip_tenant_check: true
           )
           |> Enum.all?(&is_nil/1),
           "no point may reuse a point whose text is under the retired DEK"

    # Enqueued now, not left for the daily re-verify.
    assert_enqueued(worker: Engram.Workers.EmbedNote, args: %{note_id: ctx.note.id})

    Agent.update(ctx.store, &%{&1 | fail: false})
    # The vector cache (re-keyed by the rotation) would answer every text:
    # empty, the rebuild must reach the embedder despite the cap.
    Engram.IndexingTestHelpers.clear_vector_cache()

    assert :ok =
             perform_job(Engram.Workers.EmbedNote, %{
               "note_id" => ctx.note.id,
               "user_id" => ctx.user.id
             })

    assert drain_embedded() != [], "the dense vectors are rebuilt, cap or not"
    assert Engram.UsageMeters.lifetime_embed_tokens(ctx.user.id) == used

    # The rebuilt note is on fresh v5 points: no ciphertext in Qdrant under
    # any DEK, and no row still names a v3 point under the retired one.
    ids = point_ids(ctx.note)
    assert ids != [] and MapSet.disjoint?(MapSet.new(ids), MapSet.new(legacy_ids))

    for id <- ids do
      p = point(ctx.store, id)
      assert Map.has_key?(p, PayloadKeys.short(:user_id)), "a v5 point"
      refute Map.has_key?(p, "text"), "a v5 point carries no ciphertext"
    end
  end

  test "keyword search hits the note again once its sparse vectors are refreshed", ctx do
    assert :ok = UserDekRotation.rotate_user(ctx.user.id)
    user = reload_user(ctx.user)

    raw = Repo.one!(from(n in Notes.Note, where: n.id == ^ctx.note.id), skip_tenant_check: true)
    assert raw.keyword_version == nil, "the keyword sweep must pick the note up"

    # Control: until the refresh, the points still answer only the old key.
    refute keyword_hit?(ctx, user), "the fixture must start from old-key sparse vectors"

    assert :ok =
             perform_job(RefreshKeywordVectors, %{
               "note_id" => ctx.note.id,
               "user_id" => ctx.user.id
             })

    assert drain_embedded() == [], "a resparse never calls the embedder"

    assert keyword_hit?(ctx, user),
           "a keyword query under the new key must share a dimension with the note's points"
  end

  # `keyword_sparse_write: false`: the refresh after a rotation re-keys the
  # kwsearch feed only, so every sparse vector stays under the retired key
  # until the writes are back on.
  test "a rotation while sparse writes are stopped heals once they are back on", ctx do
    ServiceConfig.put_override(:keyword_feed, true)
    ServiceConfig.put_override(:keyword_read, :tantivy)
    ServiceConfig.put_override(:keyword_sparse_write, false)

    assert :ok = UserDekRotation.rotate_user(ctx.user.id)
    user = reload_user(ctx.user)
    assert sweep_and_refresh(ctx) < 0

    # Control: the sparse store still answers the old key only.
    ServiceConfig.put_override(:keyword_read, :sparse)
    refute keyword_hit?(ctx, user)
    ServiceConfig.put_override(:keyword_read, :tantivy)

    ServiceConfig.put_override(:keyword_sparse_write, true)
    assert sweep_and_refresh(ctx) > 0
    assert drain_embedded() == [], "never calls the embedder"

    ServiceConfig.put_override(:keyword_read, :sparse)
    assert keyword_hit?(ctx, user), "the sparse vectors must be under the new key"
  end

  # One reconcile run and the refresh it queues; returns the note's stamp.
  defp sweep_and_refresh(ctx) do
    assert :ok = perform_job(ReconcileEmbeddings, %{})
    args = %{"note_id" => ctx.note.id, "user_id" => ctx.user.id}
    assert_enqueued(worker: RefreshKeywordVectors, args: args)
    Repo.delete_all(Oban.Job)
    assert :ok = perform_job(RefreshKeywordVectors, args)
    # The sweep's cooldown, over by the next run.
    Repo.query!("UPDATE notes SET embed_retry_after = NULL")

    Repo.one!(from(n in Notes.Note, where: n.id == ^ctx.note.id), skip_tenant_check: true).keyword_version
  end

  defp keyword_hit?(ctx, user) do
    assert {:ok, _} = Search.search(user, ctx.vault, "escalation secondary", mode: :keyword)
    query = last_query(ctx.store)["query"]["indices"]

    Enum.any?(point_ids(ctx.note), fn id ->
      indices = get_in(Agent.get(ctx.store, & &1.vectors), [id, "keyword", "indices"]) || []
      Enum.any?(query, &(&1 in indices))
    end)
  end

  test "re-indexing the unchanged note after the rotation embeds nothing", ctx do
    assert :ok = UserDekRotation.rotate_user(ctx.user.id)
    user = reload_user(ctx.user)
    before = point_ids(ctx.note)

    assert {:ok, _} = Indexing.index_note(fresh(ctx.note, user), ctx.vault)

    assert drain_embedded() == [], "a rotation must cost nothing in Voyage"
    assert Enum.sort(point_ids(ctx.note)) == Enum.sort(before), "every point is reused"
  end

  # The index pass writes each point's fingerprint onto its `chunk_points`
  # row, and the rotation re-keys it under the new DEK.
  test "the index pass writes and the rotation re-keys chunk_points.context_hmac", ctx do
    before = fingerprints(ctx.note)
    assert map_size(before) > 2
    assert Enum.all?(before, fn {_id, f} -> is_binary(f) end)

    assert :ok = UserDekRotation.rotate_user(ctx.user.id)

    after_rotation = fingerprints(ctx.note)
    assert Map.keys(after_rotation) == Map.keys(before)

    for {id, f} <- after_rotation do
      assert is_binary(f) and f != before[id], "point #{id}: re-keyed under the new DEK"
    end
  end

  # The plugin sends the server's content_hash back as base_hash: moving it
  # under every synced client would turn their next push into a 409.
  test "the rotation leaves content_hash and embed_hash alone", ctx do
    before =
      Repo.one!(from(n in Notes.Note, where: n.id == ^ctx.note.id), skip_tenant_check: true)

    assert :ok = UserDekRotation.rotate_user(ctx.user.id)

    raw = Repo.one!(from(n in Notes.Note, where: n.id == ^ctx.note.id), skip_tenant_check: true)
    assert raw.content_hash == before.content_hash
    assert raw.embed_hash == before.embed_hash
  end

  # ---------------------------------------------------------------------------

  defp reload_user(user), do: Repo.reload!(user, skip_tenant_check: true)

  # point id => chunk_points.context_hmac
  defp fingerprints(note) do
    from(p in ChunkPoint,
      where: p.note_id == ^note.id,
      select: {p.point_id, p.context_hmac}
    )
    |> Repo.all(skip_tenant_check: true)
    |> Map.new()
  end

  defp fresh(note, user) do
    {:ok, note} =
      note
      |> Engram.Fixtures.raw_note!()
      |> Crypto.maybe_decrypt_note_fields(reload_user(user))

    note
  end

  defp drain_embedded do
    receive do
      {:embedded, texts} -> texts ++ drain_embedded()
    after
      0 -> []
    end
  end

  defp point_ids(note) do
    Repo.all(from(c in ChunkPoint, where: c.note_id == ^note.id, select: c.point_id),
      skip_tenant_check: true
    )
  end

  defp point(store, id), do: Agent.get(store, &Map.fetch!(&1.points, id))

  defp last_query(store) do
    [body | _] = Agent.get(store, & &1.queries)
    body
  end

  # The key/match conditions (the ones a filter HMAC or id answers), and the
  # `should` that holds both formats' conditions while legacy filters are on.
  defp matches?(payload, conditions), do: Enum.all?(conditions, &condition?(payload, &1))

  defp condition?(payload, %{"should" => conditions}),
    do: Enum.any?(conditions, &condition?(payload, &1))

  defp condition?(payload, %{"key" => key, "match" => %{"value" => v}}),
    do: v in List.wrap(payload[key])

  defp condition?(payload, %{"key" => key, "match" => %{"any" => vs}}),
    do: Enum.any?(vs, &(&1 in List.wrap(payload[key])))

  defp condition?(_payload, _other), do: true

  defp fake_qdrant(conn, store) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 10_000_000)
    body = if body == "", do: %{}, else: Jason.decode!(body)

    if Agent.get(store, & &1.fail) and String.contains?(conn.request_path, "/points"),
      do: Plug.Conn.send_resp(conn, 500, ~s({"status": {"error": "down"}})),
      else: fake_reply(conn, store, body)
  end

  defp fake_reply(conn, store, body) do
    result =
      case {conn.method, conn.request_path} do
        {"PUT", "/collections/engram_notes/points"} ->
          Agent.update(store, fn s ->
            points = Map.new(body["points"], &{&1["id"], &1["payload"]})
            vectors = Map.new(body["points"], &{&1["id"], &1["vector"]})

            %{
              s
              | points: Map.merge(s.points, points),
                vectors: Map.merge(s.vectors, vectors),
                upserts: s.upserts + 1
            }
          end)

          %{"status" => "completed"}

        {"PUT", "/collections/engram_notes/points/vectors"} ->
          Agent.update(store, fn s ->
            vectors =
              Enum.reduce(body["points"], s.vectors, fn p, acc ->
                Map.update(acc, p["id"], p["vector"], &Map.merge(&1, p["vector"]))
              end)

            %{s | vectors: vectors}
          end)

          %{"status" => "completed"}

        {"POST", "/collections/engram_notes/points/payload"} ->
          ids = for %{"has_id" => ids} <- body["filter"]["should"], id <- ids, do: id

          Agent.update(store, fn s ->
            points =
              Enum.reduce(ids, s.points, fn id, acc ->
                Map.update(acc, id, body["payload"], &Map.merge(&1, body["payload"]))
              end)

            %{s | points: points}
          end)

          %{"status" => "completed"}

        {"POST", "/collections/engram_notes/points/payload/delete"} ->
          ids = for %{"has_id" => ids} <- body["filter"]["should"], id <- ids, do: id

          Agent.update(store, fn s ->
            points =
              Enum.reduce(ids, s.points, fn id, acc ->
                Map.update(acc, id, %{}, &Map.drop(&1, body["keys"]))
              end)

            %{s | points: points}
          end)

          %{"status" => "completed"}

        # The rotation's own text sweep scrolls by user_id and gets nothing
        # (no text to rewrap here); the heal scrolls by id.
        {"POST", "/collections/engram_notes/points/scroll"} ->
          ids =
            for %{"has_id" => ids} <- get_in(body, ["filter", "must"]) || [], id <- ids, do: id

          points = Agent.get(store, & &1.points)

          %{
            "points" =>
              for(
                id <- ids,
                Map.has_key?(points, id),
                do: %{
                  "id" => id,
                  "payload" => Map.take(points[id], List.wrap(body["with_payload"]))
                }
              ),
            "next_page_offset" => nil
          }

        # Retrieve by id (search's payload fallback for v3 points' text).
        {"POST", "/collections/engram_notes/points"} ->
          points = Agent.get(store, & &1.points)

          for id <- body["ids"],
              Map.has_key?(points, id),
              do: %{"id" => id, "payload" => points[id]}

        {"POST", "/collections/engram_notes/points/query"} ->
          Agent.update(store, &%{&1 | queries: [body | &1.queries]})
          must = get_in(body, ["filter", "must"]) || []

          points =
            for {id, payload} <- Agent.get(store, & &1.points),
                matches?(payload, must),
                do: %{"id" => id, "score" => 0.5}

          %{"points" => points}

        _other ->
          true
      end

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(%{"result" => result, "status" => "ok"}))
  end
end
