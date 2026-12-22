defmodule Engram.KeywordStore.TantivyUnmatchedTest do
  @moduledoc """
  Chunk rows the kwsearch bulk push must find a doc for
  (`Engram.Indexing.keyword_docs/3`), and what happens to the ones it cannot
  (`Engram.KeywordStore.Tantivy.Unmatched`): 192 prod notes were pushed by
  the daily diff three days running and never matched Postgres.

  All of them were created before R3c (chunk inputs without folder and file
  name), so the first half stores rows the way that release wrote them.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Engram.IndexingTestHelpers, only: [clear_vector_cache: 0]
  import Mox

  alias Engram.Indexing
  alias Engram.Indexing.ChunkRows
  alias Engram.KeywordStore.Tantivy
  alias Engram.KeywordStore.Tantivy.Digest
  alias Engram.Maintenance.Cursor
  alias Engram.Notes
  alias Engram.Notes.ChunkPoint
  alias Engram.Parsers.Markdown
  alias Engram.QdrantStub
  alias Engram.ServiceConfig
  alias Engram.Workers.{EmbedNote, RebuildStaleNote, ReconcileKeywordIndex}

  setup :set_mox_global
  setup :verify_on_exit!

  @cap 128
  # Over 512 B: the min512 merge leaves each section its own chunk.
  @pad String.duplicate("filler words here ", 30)
  @event [:engram, :keyword_reconcile, :unmatched]

  setup do
    vectors = Bypass.open()
    kw = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{vectors.port}")
    ServiceConfig.put_override(:keyword_feed, true)

    ServiceConfig.put_override(:kwsearch,
      url: "http://localhost:#{kw.port}",
      allow_http: true,
      token_keys: ["test-token-key-0123456789abcdef01234567"],
      timeout_ms: 5_000
    )

    :ok = Engram.KeywordStore.Tantivy.Breaker.reset()

    Bypass.stub(vectors, :any, :any, fn conn ->
      {:ok, _body, conn} = Plug.Conn.read_body(conn, length: 50_000_000)
      json(conn, %{"result" => true, "status" => "ok"})
    end)

    # A re-index job waits while the collection is not healthy
    # (`Rebuild.pace/1`), and that verdict's cache outlives the test.
    QdrantStub.stub_healthy(vectors)
    Engram.Cache.clear_local(:rebuild)
    on_exit(fn -> Engram.Cache.clear_local(:rebuild) end)

    # kwsearch holds exactly the docs it was pushed (`{note => points}`).
    {:ok, held} = Agent.start_link(fn -> %{} end)
    Bypass.stub(kw, :any, :any, &kwsearch(&1, held))

    test_pid = self()

    embed = fn texts ->
      send(test_pid, {:voyage, length(texts)})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end

    stub(Engram.MockEmbedder, :embed_texts, fn texts -> embed.(texts) end)
    stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts -> embed.(texts) end)

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    # A real sealed name: a DEK rotation opens it.
    vault = Engram.Fixtures.insert_vault!(user, "Unmatched")
    %{user: user, vault: vault, held: held, vectors: vectors}
  end

  defp json(conn, status \\ 200, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  # Bulk semantics as `Shard::bulk`: docs outside `keep` go, docs pushed come
  # in, a kept point with no doc stays missing.
  defp kwsearch(conn, held) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 50_000_000)

    case conn.request_path do
      "/bulk" ->
        notes = Jason.decode!(raw)["notes"]

        Agent.update(held, fn state ->
          Enum.reduce(notes, state, fn n, state ->
            {vault, had} = Map.get(state, n["note"], {n["vault"], []})
            keep = n["keep_b64"] |> Base.decode64!() |> ids()
            had = if n["cont"], do: had, else: Enum.filter(had, &(&1 in keep))

            Map.put(
              state,
              n["note"],
              {vault, Enum.uniq(had ++ Enum.map(n["docs"], & &1["point"]))}
            )
          end)
        end)

        json(conn, %{"applied" => length(notes), "stale" => 0, "tomb" => 0, "malformed" => 0})

      "/notes" ->
        listing =
          for {note, {vault, points}} <- Agent.get(held, & &1),
              do: [note, vault, length(points), Digest.sum(points)]

        json(conn, %{"notes" => Enum.sort(listing)})

      "/digest" ->
        json(conn, 404, %{"error" => "not_found"})
    end
  end

  defp ids(<<>>), do: []
  defp ids(<<id::binary-16, rest::binary>>), do: [Ecto.UUID.load!(id) | ids(rest)]

  defp put(ctx, path, content) do
    {:ok, note} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => path, "content" => content},
        actor: "api"
      )

    note
  end

  # The real job, so the note carries its index stamps.
  defp embed!(note, ctx) do
    assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: ctx.user.id})
    Repo.delete_all(Oban.Job)
    flush_voyage()
    note
  end

  defp fresh(note, ctx) do
    {:ok, note} =
      note.id
      |> Engram.Fixtures.raw_note!()
      |> Engram.Crypto.maybe_decrypt_note_fields(Repo.reload!(ctx.user, skip_tenant_check: true))

    note
  end

  defp points(note) do
    Repo.all(from(c in ChunkPoint, where: c.note_id == ^note.id, select: c.point_id),
      skip_tenant_check: true
    )
    |> Enum.map(&to_string/1)
    |> Enum.sort()
  end

  defp held(ctx, note) do
    {_vault, points} = Agent.get(ctx.held, &Map.get(&1, note.id, {nil, []}))
    Enum.sort(points)
  end

  defp walk!(ctx, mode \\ "diff"),
    do: ReconcileKeywordIndex.sync_user(to_string(ctx.user.id), mode)

  defp flush_voyage(n \\ 0) do
    receive do
      {:voyage, sent} -> flush_voyage(n + sent)
    after
      0 -> n
    end
  end

  # Big sections with no title in the note: before R3c the file name led
  # every chunk's input, so its groups closed on bigger sizes than today's.
  defp big_note(sections, words) do
    Enum.map_join(1..sections, "\n\n", fn i ->
      "## S#{i}\n\nsection#{i} body. #{String.duplicate("filler#{rem(i, 7)} words here ", words)}"
    end)
  end

  defp groups(content, path, opts),
    do: content |> Markdown.parse(path, opts) |> Indexing.cap_chunks(@cap)

  defp spans(groups),
    do: Enum.map(groups, &{&1.char_start, &1.char_end, Map.get(&1, :merged, false)})

  # `note`'s rows as the release before R3c left them: that release's groups,
  # each with its text checksum, under a fingerprint of the old inputs.
  defp pre_r3c_rows!(ctx, note, legacy) do
    {:ok, key} =
      Engram.Crypto.dek_content_hash_key(Repo.reload!(ctx.user, skip_tenant_check: true))

    Repo.delete_all(from(c in ChunkPoint, where: c.note_id == ^note.id), skip_tenant_check: true)

    rows =
      for g <- legacy do
        %{
          point_id: Ecto.UUID.generate(),
          note_id: note.id,
          user_id: note.user_id,
          position: g.position,
          char_start: g.char_start,
          char_end: g.char_end,
          context_hmac: "pre-r3c-#{g.position}",
          slice_sum: Indexing.text_sum(key, g.text),
          member_fps: if(Map.get(g, :merged, false), do: <<0::64>>)
        }
      end

    Repo.insert_all(ChunkPoint, rows, skip_tenant_check: true)
  end

  describe "a merged note indexed before R3c" do
    setup ctx do
      path = "Work/A fairly long file name for a very big plan.md"
      content = big_note(500, 60)
      note = ctx |> put(path, content) |> embed!(ctx)
      legacy = groups(content, path, legacy: true)

      assert Enum.any?(legacy, &Map.get(&1, :merged, false)), "HARNESS: not merged"

      refute spans(legacy) == spans(groups(content, path, [])),
             "HARNESS: both releases group this note alike"

      pre_r3c_rows!(ctx, note, legacy)
      %{note: note, path: path, legacy: legacy}
    end

    test "every row gets a doc, so the diff converges", %{note: note} = ctx do
      :ok = walk!(ctx, "full")
      assert held(ctx, note) == points(note)

      # The next daily diff has nothing to repair, and nothing was paid.
      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :keyword_reconcile, :repair]])

      :ok = walk!(ctx)
      refute_received {[:engram, :keyword_reconcile, :repair], ^ref, _, _}
      refute_enqueued(worker: RebuildStaleNote)
      assert flush_voyage() == 0
    end

    test "renamed since: every row still gets a doc", %{note: note, path: path} = ctx do
      assert {:ok, _} = Notes.rename_note(ctx.user, ctx.vault, path, "Z/b.md")
      :ok = walk!(ctx, "full")
      assert held(ctx, note) == points(note)
    end

    # Nothing ties these rows to a chunk (another path in the fingerprint, no
    # checksum), and splitting the note by today's rules gives other groups.
    test "renamed, with no stored checksum: covered for free, every section findable",
         %{note: note, path: path} = ctx do
      Repo.update_all(
        from(c in ChunkPoint, where: c.note_id == ^note.id),
        [set: [slice_sum: nil]],
        skip_tenant_check: true
      )

      assert {:ok, _} = Notes.rename_note(ctx.user, ctx.vault, path, "Z/b.md")
      ExUnit.CaptureLog.capture_log(fn -> :ok = walk!(ctx, "full") end)
      assert held(ctx, note) == points(note)
      refute_enqueued(worker: RebuildStaleNote)

      rows = Indexing.stored_rows_by_note(ctx.user.id, [note.id])[note.id]
      {:ok, docs, _key} = Indexing.keyword_docs(fresh(note, ctx), ctx.user, rows)
      assert length(docs) == length(rows)
      words = Enum.map_join(docs, "\n", &IO.iodata_to_binary(Map.get(&1, :text, "")))
      for i <- 1..500, do: assert(words =~ "section#{i} body")
    end

    test "each doc is its own point's text, not a neighbour's", %{note: note} = ctx do
      rows = Indexing.stored_rows_by_note(ctx.user.id, [note.id])[note.id]
      {:ok, docs, _key} = Indexing.keyword_docs(fresh(note, ctx), ctx.user, rows)
      position = Map.new(rows, fn {_hmac, id, {position, _, _}, _sum} -> {id, position} end)
      text = Map.new(ctx.legacy, &{&1.position, &1.text})

      for %{id: id, text: doc} <- docs do
        assert String.ends_with?(IO.iodata_to_binary(doc), Map.fetch!(text, position[id]))
      end
    end
  end

  # The pieces of a split section all carry the section's offsets, so a row's
  # offsets alone fit several runs of them: only the text checksum tells which.
  describe "a merged note of split sections indexed before R3c" do
    setup ctx do
      path = "Work/A fairly long file name for a very big plan.md"

      content =
        Enum.map_join(1..60, "\n\n", fn i ->
          "## S#{i}\n\n" <> Enum.map_join(1..900, " ", &"s#{i}word#{&1 * i}")
        end)

      note = ctx |> put(path, content) |> embed!(ctx)
      legacy = groups(content, path, legacy: true)

      shared =
        legacy |> Enum.frequencies_by(&{&1.char_start, &1.char_end}) |> Map.values() |> Enum.max()

      assert shared > 1, "HARNESS: no two rows share offsets"
      assert Enum.any?(legacy, &Map.get(&1, :merged, false)), "HARNESS: not merged"

      refute Enum.map(legacy, & &1.text) == Enum.map(groups(content, path, []), & &1.text),
             "HARNESS: both releases group this note alike"

      pre_r3c_rows!(ctx, note, legacy)
      %{note: note, legacy: legacy}
    end

    test "every row gets its own point's text", %{note: note, legacy: legacy} = ctx do
      rows = Indexing.stored_rows_by_note(ctx.user.id, [note.id])[note.id]
      {:ok, docs, _key} = Indexing.keyword_docs(fresh(note, ctx), ctx.user, rows)
      assert length(docs) == length(rows)

      position = Map.new(rows, fn {_hmac, id, {position, _, _}, _sum} -> {id, position} end)
      text = Map.new(legacy, &{&1.position, &1.text})

      for %{id: id, text: doc} <- docs do
        assert String.ends_with?(IO.iodata_to_binary(doc), Map.fetch!(text, position[id]))
      end
    end

    # A rotation re-sums every row under the new key. Cut by today's rules the
    # rows would get a neighbour's checksum, and nothing repairs that.
    test "rotated since: every row still gets its own point's text",
         %{note: note, legacy: legacy} = ctx do
      today = Indexing.display_chunks(fresh(note, ctx).content, note.path, length(legacy), nil)

      assert Enum.any?(legacy, &(get_in(today, [&1.position, :text]) != &1.text)),
             "HARNESS: today's rules give these rows their own text"

      Bypass.stub(ctx.vectors, "POST", "/collections/engram_notes/points/scroll", fn conn ->
        json(conn, %{"result" => %{"points" => [], "next_page_offset" => nil}})
      end)

      {:ok, old_key} = Engram.Crypto.dek_content_hash_key(ctx.user)
      assert :ok = Engram.Crypto.UserDekRotation.rotate_user(ctx.user.id)
      user = Repo.reload!(ctx.user, skip_tenant_check: true)
      {:ok, new_key} = Engram.Crypto.dek_content_hash_key(user)
      refute new_key == old_key

      rows = Indexing.stored_rows_by_note(user.id, [note.id])[note.id]
      sums = Map.new(rows, fn {_hmac, _id, {position, _, _}, sum} -> {position, sum} end)
      assert sums == Map.new(legacy, &{&1.position, Indexing.text_sum(new_key, &1.text)})

      {:ok, docs, _key} = Indexing.keyword_docs(fresh(note, ctx), user, rows)
      assert length(docs) == length(rows)
      refute Enum.any?(docs, &Map.get(&1, :covered))

      position = Map.new(rows, fn {_hmac, id, {position, _, _}, _sum} -> {id, position} end)
      text = Map.new(legacy, &{&1.position, &1.text})

      for %{id: id, text: doc} <- docs do
        assert String.ends_with?(IO.iodata_to_binary(doc), Map.fetch!(text, position[id]))
      end
    end

    test "edited since: no row gets the new text", %{note: note} = ctx do
      rows = Indexing.stored_rows_by_note(ctx.user.id, [note.id])[note.id]
      edited = Map.update!(fresh(note, ctx), :content, &String.replace(&1, "word", "drow"))
      edited = %{edited | content_hash: "edited"}
      assert {:ok, [], _key} = Indexing.keyword_docs(edited, ctx.user, rows)
    end
  end

  describe "a row no current text matches" do
    setup ctx do
      content =
        "# Iron\n\n" <> Enum.map_join(~w(Alpha Beta Gamma), "\n\n", &"## #{&1}\n\n#{&1} #{@pad}")

      note = ctx |> put("Iron.md", content) |> embed!(ctx)
      assert length(points(note)) == 3, "HARNESS: one chunk a section"

      # A stored text this content does not hold, under an unknown fingerprint.
      Repo.update_all(
        from(c in ChunkPoint, where: c.note_id == ^note.id and c.position == 1),
        [set: [context_hmac: "unknown", slice_sum: 1]],
        skip_tenant_check: true
      )

      ref = :telemetry_test.attach_event_handlers(self(), [@event])
      %{note: note, ref: ref}
    end

    test "the release walk and its repeats cover it for free: no re-index, no Voyage call",
         %{note: note, ref: ref} = ctx do
      repair = [:engram, :keyword_reconcile, :repair]
      ref2 = :telemetry_test.attach_event_handlers(self(), [repair])
      epoch = %{id: "e1", rebuilding: false}
      # kwsearch as the release before left it: every matched row, not this one.
      :ok = hold!(ctx, note, points(note) -- [point_at(note, 1)])
      :ok = Cursor.put("keyword_reconcile", %{"target" => "e1:1", "done_at" => 0})
      clear_vector_cache()
      jobs = Repo.aggregate(Oban.Job, :count)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for n <- 0..4, do: ReconcileKeywordIndex.run(epoch, 100 + n * 3_600)
          for day <- 1..3, do: ReconcileKeywordIndex.run(epoch, 20_000 + day * 86_400)
        end)

      assert Repo.aggregate(Oban.Job, :count) == jobs
      assert held(ctx, note) == points(note)
      # Healed by the first walk: no later one pushes it, so no repair alert.
      assert_received {^repair, ^ref2, %{notes: 1}, _}
      refute_received {^repair, ^ref2, _, _}

      assert_received {@event, ^ref, %{notes: 1, points: 1}, %{outcome: :covered}}
      refute_received {@event, ^ref, _, _}

      assert log =~ "covered"
      assert log =~ note.id
      refute log =~ "Beta"
      refute log =~ "Iron.md"

      refute_enqueued(worker: RebuildStaleNote)
      refute_enqueued(worker: EmbedNote)
      assert flush_voyage() == 0
    end

    test "the covering doc is the note's unmatched text, once", %{note: note} = ctx do
      rows = Indexing.stored_rows_by_note(ctx.user.id, [note.id])[note.id]
      {:ok, docs, _key} = Indexing.keyword_docs(fresh(note, ctx), ctx.user, rows)
      text = Map.new(docs, &{&1.id, IO.iodata_to_binary(&1.text)})

      assert Map.keys(text) |> Enum.sort() == points(note)
      assert text[point_at(note, 1)] =~ "Beta filler"
      for i <- [0, 2], do: refute(text[point_at(note, i)] =~ "Beta filler")
      assert [%{id: id}] = Enum.filter(docs, &Map.get(&1, :covered))
      assert id == point_at(note, 1)
    end

    # The mark must not read as a difference between Postgres and kwsearch.
    test "a covered row is marked once; the daily walk then repairs and covers nothing",
         %{note: note, ref: ref} = ctx do
      repair = [:engram, :keyword_reconcile, :repair]
      ref2 = :telemetry_test.attach_event_handlers(self(), [repair])
      :ok = hold!(ctx, note, points(note) -- [point_at(note, 1)])
      before = marks(note)

      ExUnit.CaptureLog.capture_log(fn -> :ok = walk!(ctx) end)
      assert_received {^repair, ^ref2, %{notes: 1}, _}
      assert_received {@event, ^ref, %{points: 1}, %{outcome: :covered}}
      marked = marks(note)
      assert [{0, _, _}, {1, 0, _}, {2, _, _}] = marked
      # Exactly that row: the others are the same row versions as before.
      assert List.delete_at(marked, 1) == List.delete_at(before, 1)

      for _day <- 1..3, do: assert(:ok = walk!(ctx))
      refute_received {^repair, ^ref2, _, _}
      refute_received {@event, ^ref, _, _}
      assert held(ctx, note) == points(note)
      assert marks(note) == marked

      # A full load covers it again, and writes no row.
      ExUnit.CaptureLog.capture_log(fn -> :ok = walk!(ctx, "full") end)
      assert held(ctx, note) == points(note)
      assert marks(note) == marked
    end

    test "a search hit on a marked row still shows its text", %{note: note} = ctx do
      ExUnit.CaptureLog.capture_log(fn -> :ok = walk!(ctx, "full") end)
      assert [_, {1, 0, _}, _] = marks(note)

      id = point_at(note, 1)
      user = Repo.reload!(ctx.user, skip_tenant_check: true)
      {:ok, hits} = Notes.search_hits_by_qdrant_points(user, [id])
      assert hits[id].text =~ "Beta filler"
    end

    test "the note's next pass feeds its kept rows again and clears the mark",
         %{note: note} = ctx do
      ExUnit.CaptureLog.capture_log(fn -> :ok = walk!(ctx, "full") end)
      Repo.query!("DELETE FROM keyword_feed")

      content = fresh(note, ctx).content
      _ = put(ctx, "Iron.md", content <> "\n\n## Delta\n\nDelta #{@pad}")
      embed!(note, ctx)

      assert fed_points(note) == points(note)
      refute Enum.any?(marks(note), &(elem(&1, 1) in [0, nil]))
    end

    test "a pass planned before the mark does not clear it", %{note: note} = ctx do
      user = Engram.Accounts.get_user_with_subscription!(ctx.user.id)
      read = fresh(note, ctx)
      stored = Indexing.stored_rows_by_note(user.id, [note.id])[note.id]
      kept = point_at(note, 0)
      sum = Enum.find_value(stored, fn {_, id, _, sum} -> to_string(id) == kept && sum end)

      {:ok, prepared} = Indexing.prepare_index(read, ctx.vault, user, [])
      assert kept in Enum.map(prepared.reused_point_ids, &to_string/1), "HARNESS: not kept"
      assert ChunkRows.mark_covered!(user.id, read, [{kept, sum}]) == :ok
      assert {:ok, 3} = Indexing.commit_index(prepared)
      # That row alone: the pass's other rows take their real checksums.
      assert [{0, 0, _}, {1, beta, _}, {2, gamma, _}] = marks(note)
      assert beta not in [0, 1, nil] and gamma not in [0, nil]

      Repo.query!("DELETE FROM keyword_feed")
      _ = put(ctx, "Iron.md", read.content <> "\n\n## Delta\n\nDelta #{@pad}")
      embed!(note, ctx)
      assert kept in fed_points(note)
      refute Enum.any?(marks(note), &(elem(&1, 1) in [0, nil]))
    end

    test "the mark loses to anything written since the read", %{note: note} = ctx do
      read = fresh(note, ctx)
      stored = Indexing.stored_rows_by_note(ctx.user.id, [note.id])[note.id]
      rows = for {_hmac, id, _place, sum} <- stored, do: {id, sum}
      before = marks(note)
      mark = &ChunkRows.mark_covered!/3

      # A pass that wrote new checksums, an edit, or that edit's index.
      assert mark.(ctx.user.id, read, for({id, sum} <- rows, do: {id, sum + 1})) == :changed
      assert mark.(ctx.user.id, %{read | content_hash: "older"}, rows) == :changed
      assert mark.(ctx.user.id, %{read | embed_hash: "older"}, rows) == :changed
      # Another tenant's load reaches no row.
      assert mark.(insert(:user).id, read, rows) == :changed
      assert marks(note) == before

      assert mark.(ctx.user.id, read, Enum.take(rows, 1)) == :ok
      # Marked already, or without a checksum: nothing to write.
      assert mark.(ctx.user.id, read, for({id, _} <- rows, sum <- [0, nil], do: {id, sum})) == :ok
    end

    # {position, checksum, row version} of each row: any write moves `ctid`.
    defp marks(note) do
      Repo.query!(
        "SELECT position, slice_sum, ctid::text FROM chunk_points WHERE note_id = $1 ORDER BY position",
        [Ecto.UUID.dump!(note.id)]
      ).rows
      |> Enum.map(&List.to_tuple/1)
    end

    defp fed_points(note) do
      Repo.query!(
        "SELECT point_id::text FROM keyword_feed WHERE note_id = $1 AND terms IS NOT NULL",
        [Ecto.UUID.dump!(note.id)]
      ).rows
      |> List.flatten()
      |> Enum.sort()
    end

    defp point_at(note, position) do
      Repo.one!(
        from(c in ChunkPoint,
          where: c.note_id == ^note.id and c.position == ^position,
          select: c.point_id
        ),
        skip_tenant_check: true
      )
      |> to_string()
    end

    defp hold!(ctx, note, points),
      do: Agent.update(ctx.held, &Map.put(&1, note.id, {ctx.vault.id, points}))
  end

  # Rename (no fingerprint fits), cover, rename back (they fit again), edit:
  # the index pass keeps points the cover gave other text.
  describe "a covered note edited later" do
    for {sections, words} <- [{40, 2_200}, {150, 400}] do
      @tag timeout: 300_000
      test "#{sections} sections of #{words} words: every point ends with its own text, once",
           ctx do
        {sections, words} = {unquote(sections), unquote(words)}
        path = "Work/A fairly long file name for a very big plan.md"

        content =
          Enum.map_join(1..sections, "\n\n", fn i ->
            "## S#{i}\n\n" <> Enum.map_join(1..words, " ", &"s#{i}x#{&1}")
          end)

        note = ctx |> put(path, content) |> embed!(ctx)
        legacy = groups(content, path, legacy: true)
        pre_r3c_rows!(ctx, note, legacy)
        legacy_fingerprints!(ctx, note, legacy)

        {:ok, _} = Notes.rename_note(ctx.user, ctx.vault, path, "Work/Other.md")
        covered = docs(note, ctx)
        assert Enum.any?(covered, & &1[:covered]), "HARNESS: nothing covered"
        # Every row holds only text of the sections its offsets span.
        spans =
          Map.new(rows(note, ctx), fn {_hmac, id, {_, from, to}, _sum} -> {id, {from, to}} end)

        for %{id: id} = doc <- covered, {from, to} = spans[id] do
          assert words([doc]) -- words(binary_part(content, from, to - from)) == []
        end

        assert words(content) -- words(covered) == []
        index = terms(note, ctx)

        {:ok, _} = Notes.rename_note(ctx.user, ctx.vault, "Work/Other.md", path)
        {index, first} = edit!(ctx, note, path, content <> "\n\n## Last\n\nbrandnew", index)

        now = docs(note, ctx)
        refute Enum.any?(now, & &1[:covered])
        assert words(content) -- words(now) == []
        assert index == terms(note, ctx)

        # Once: all of the note's docs (at most its points cap), then only what
        # an edit changes.
        assert first == length(now) and first <= @cap
        edited = content <> "\n\n## Last\n\nbrandnew again"
        {index, second} = edit!(ctx, note, path, edited, index)
        assert second in 1..3
        assert index == terms(note, ctx)
      end
    end

    # While the rebuild is on, a pass that keeps points keeps the old stamp.
    test "a chunker 4 note, rebuild on: all of it on the first edit, then what changed", ctx do
      content = Enum.map_join(1..20, "\n\n", &"## S#{&1}\n\nS#{&1} #{@pad}")
      note = ctx |> put("Iron.md", content) |> embed!(ctx)
      index = terms(note, ctx)
      {index, 1} = edit!(ctx, note, "Iron.md", content <> "\n\n## Two\n\nTwo #{@pad}", index)

      # As chunker 4 left it: its stamp, and no checksums (they came with 5).
      Repo.update_all(
        from(n in Engram.Notes.Note, where: n.id == ^note.id),
        [set: [chunker_version: 4]],
        skip_tenant_check: true
      )

      Repo.update_all(
        from(c in ChunkPoint, where: c.note_id == ^note.id),
        [set: [slice_sum: nil]],
        skip_tenant_check: true
      )

      ServiceConfig.put_override(:index_rebuild, "on")

      Repo.query!("""
      INSERT INTO rebuild_ledger (id, budget_tokens, spent_tokens, updated_at)
      VALUES (true, 1000000, 0, now())
      ON CONFLICT (id) DO UPDATE SET halted_at = NULL, budget_tokens = 1000000, spent_tokens = 0
      """)

      Engram.Cache.clear_local(:rebuild)
      assert Engram.Rebuild.mode() == :on, "HARNESS: rebuild not on"

      {index, 21} = edit!(ctx, note, "Iron.md", content <> "\n\n## Three\n\nX #{@pad}", index)
      assert Engram.Fixtures.raw_note!(note.id).chunker_version == 4
      {index, 1} = edit!(ctx, note, "Iron.md", content <> "\n\n## Four\n\nY #{@pad}", index)
      assert Engram.Fixtures.raw_note!(note.id).chunker_version == 4
      assert index == terms(note, ctx)
    end

    defp rows(note, ctx), do: Indexing.stored_rows_by_note(ctx.user.id, [note.id])[note.id]

    defp docs(note, ctx) do
      {:ok, docs, _key} = Indexing.keyword_docs(fresh(note, ctx), ctx.user, rows(note, ctx))
      docs
    end

    # What a bulk load would put in kwsearch now, by point.
    defp terms(note, ctx) do
      {:ok, docs, key} = Indexing.keyword_docs(fresh(note, ctx), ctx.user, rows(note, ctx))
      docs |> Tantivy.feed_terms(key) |> Map.new()
    end

    # Edits and indexes the note; `index` after the feed's rows, and how many
    # docs they carried.
    defp edit!(ctx, note, path, content, index) do
      Repo.query!("DELETE FROM keyword_feed")
      _ = put(ctx, path, content)
      embed!(note, ctx)

      %{rows: rows} =
        Repo.query!(
          "SELECT point_id, terms FROM keyword_feed WHERE note_id = $1 AND terms IS NOT NULL",
          [Ecto.UUID.dump!(note.id)]
        )

      fed = Map.new(rows, fn [id, terms] -> {Ecto.UUID.load!(id), terms} end)
      {index |> Map.merge(fed) |> Map.take(points(note)), map_size(fed)}
    end

    defp words(docs) when is_list(docs),
      do: docs |> Enum.map_join("\n", &IO.iodata_to_binary(Map.get(&1, :text, ""))) |> words()

    defp words(text), do: ~r/s\d+x\d+/ |> Regex.scan(text) |> List.flatten() |> Enum.uniq()

    # The fingerprints that release wrote, and no checksum.
    defp legacy_fingerprints!(ctx, note, legacy) do
      {:ok, key} =
        Engram.Crypto.dek_content_hash_key(Repo.reload!(ctx.user, skip_tenant_check: true))

      for g <- legacy do
        kind =
          if Markdown.dense_kind?(g.kind),
            do: "dense:#{Indexing.embed_model()}/embed_text\n",
            else: "sparse\n"

        kind = if Map.get(g, :merged, false), do: "merged/" <> kind, else: kind
        text = IO.iodata_to_binary(g.context_text)
        input = "#{byte_size(text)}:" <> text <> IO.iodata_to_binary(g.embed_text)
        [hmac] = Engram.Native.hmac_hex_many(key, kind, [input])

        Repo.update_all(
          from(c in ChunkPoint, where: c.note_id == ^note.id and c.position == ^g.position),
          [set: [context_hmac: hmac, slice_sum: nil]],
          skip_tenant_check: true
        )
      end
    end
  end

  test "an edited note waiting for its own index pass is counted, not queued", ctx do
    note = ctx |> put("Iron.md", "# Iron\n\nFerritin is low.") |> embed!(ctx)
    _ = put(ctx, "Iron.md", "# Iron\n\nMagnesium instead, a new text.")
    ref = :telemetry_test.attach_event_handlers(self(), [@event])

    log = ExUnit.CaptureLog.capture_log(fn -> :ok = walk!(ctx) end)

    assert_received {@event, ^ref, %{notes: 1, points: 1}, %{outcome: :edited}}
    refute log =~ "keyword docs:"
    refute_enqueued(worker: RebuildStaleNote, args: %{note_id: note.id})
  end
end
