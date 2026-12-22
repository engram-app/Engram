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
    %{user: user, vault: insert(:vault, user: user), held: held}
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

    test "edited since: no row gets the new text", %{note: note} = ctx do
      rows = Indexing.stored_rows_by_note(ctx.user.id, [note.id])[note.id]
      edited = Map.update!(fresh(note, ctx), :content, &String.replace(&1, "word", "drow"))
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

    test "the rest is indexed, the row is counted and logged, one re-index heals it",
         %{note: note, ref: ref} = ctx do
      log = ExUnit.CaptureLog.capture_log(fn -> :ok = walk!(ctx) end)

      assert length(held(ctx, note)) == 2
      assert_received {@event, ^ref, %{notes: 1, points: 1}, %{outcome: :reindex}}
      assert log =~ "keyword docs missing for stored chunks"
      assert log =~ note.id
      refute log =~ "Beta"
      refute log =~ "Iron.md"

      assert [job] = all_enqueued(worker: RebuildStaleNote)
      assert job.args["note_id"] == note.id
      assert flush_voyage() == 0

      # The cost bound, with nothing in the vector cache (as for an old note):
      # only the unmatched chunk is embedded.
      clear_vector_cache()
      assert :ok = perform_job(RebuildStaleNote, job.args)
      assert flush_voyage() == 1

      :ok = walk!(ctx)
      assert held(ctx, note) == points(note)
      assert Cursor.get("keyword_unmatched") == %{}
    end

    test "a try that did not help is repeated on two later days, then left alone",
         %{note: note, ref: ref} = ctx do
      ExUnit.CaptureLog.capture_log(fn ->
        for _day <- 1..3 do
          :ok = walk!(ctx)
          assert_received {@event, ^ref, %{notes: 1, points: 1}, %{outcome: :reindex}}
          assert [_job] = all_enqueued(worker: RebuildStaleNote)

          # Another generation's walk the same day adds nothing.
          Repo.delete_all(Oban.Job)
          :ok = walk!(ctx)
          assert_received {@event, ^ref, _, %{outcome: :tried}}
          refute_enqueued(worker: RebuildStaleNote)
          age_tries!(1)
        end

        for _day <- 1..3 do
          :ok = walk!(ctx)
          assert_received {@event, ^ref, %{notes: 1, points: 1}, %{outcome: :tried}}
        end

        refute_enqueued(worker: RebuildStaleNote)

        # New content earns new tries.
        Repo.update_all(
          from(n in Engram.Notes.Note, where: n.id == ^note.id),
          [set: [content_hash: "new", embed_hash: "new"]],
          skip_tenant_check: true
        )

        :ok = walk!(ctx)
        assert_received {@event, ^ref, _, %{outcome: :reindex}}
      end)
    end

    test "a repeat after a try that ran costs no embedding", %{note: note} = ctx do
      ExUnit.CaptureLog.capture_log(fn -> :ok = walk!(ctx) end)
      assert [job] = all_enqueued(worker: RebuildStaleNote)
      clear_vector_cache()
      assert :ok = perform_job(RebuildStaleNote, job.args)
      assert flush_voyage() == 1

      clear_vector_cache()
      assert :ok = perform_job(RebuildStaleNote, job.args)
      assert flush_voyage() == 0
      assert length(points(note)) == 3
    end

    test "past the tracked-notes cap nothing more is queued", %{ref: ref} = ctx do
      :ok = Cursor.put("keyword_unmatched", tried(1..1_000, 0))
      ExUnit.CaptureLog.capture_log(fn -> :ok = walk!(ctx) end)
      assert_received {@event, ^ref, _, %{outcome: :capped}}
      refute_enqueued(worker: RebuildStaleNote)
    end

    # A healed note equals Postgres (its re-index writes through the feed) and
    # a deleted one is in neither store: no later walk pushes either, so
    # nothing but age frees their entries.
    test "entries of notes no walk pushes any more free their place under the cap",
         %{note: note, ref: ref} = ctx do
      deleted = ctx |> put("Gone.md", "# Gone\n\nZinc is low.") |> embed!(ctx)
      :ok = Notes.delete_note(ctx.user, ctx.vault, "Gone.md")

      full =
        Map.put(tried(1..999, 0), deleted.id, %{"tag" => "x", "on" => days_ago(0), "tries" => 1})

      :ok = Cursor.put("keyword_unmatched", full)

      ExUnit.CaptureLog.capture_log(fn ->
        :ok = walk!(ctx)
        assert_received {@event, ^ref, _, %{outcome: :capped}}

        age_tries!(31)
        :ok = walk!(ctx)
        assert_received {@event, ^ref, _, %{outcome: :reindex}}
      end)

      assert Map.keys(Cursor.get("keyword_unmatched")) == [note.id]
    end

    test "past the day's token cap a re-index that costs is held, then runs the next day",
         %{ref: ref} = ctx do
      today = days_ago(0)
      cap = Engram.KeywordStore.Tantivy.Unmatched.daily_tokens()
      :ok = Cursor.put("keyword_unmatched_tokens", %{"on" => today, "tokens" => cap})

      ExUnit.CaptureLog.capture_log(fn ->
        :ok = walk!(ctx)
        assert_received {@event, ^ref, _, %{outcome: :held}}
        refute_enqueued(worker: RebuildStaleNote)
        # Not a try: nothing was queued.
        assert (Cursor.get("keyword_unmatched") || %{}) == %{}

        spent = %{"on" => days_ago(1), "tokens" => cap}
        :ok = Cursor.put("keyword_unmatched_tokens", spent)
        :ok = walk!(ctx)
        assert_received {@event, ^ref, _, %{outcome: :reindex}}
        assert [_job] = all_enqueued(worker: RebuildStaleNote)
      end)

      # Booked: the one unmatched chunk (about 550 bytes), not the whole note.
      assert %{"on" => ^today, "tokens" => tokens} = Cursor.get("keyword_unmatched_tokens")
      assert tokens in 100..200
    end

    defp tried(range, days),
      do: Map.new(range, &{"note-#{&1}", %{"tag" => "x", "on" => days_ago(days), "tries" => 1}})

    defp age_tries!(days) do
      aged =
        Map.new(Cursor.get("keyword_unmatched"), fn {id, %{"on" => on} = entry} ->
          on = on |> Date.from_iso8601!() |> Date.add(-days) |> Date.to_iso8601()
          {id, %{entry | "on" => on}}
        end)

      :ok = Cursor.put("keyword_unmatched", aged)
    end

    defp days_ago(n), do: Date.utc_today() |> Date.add(-n) |> Date.to_iso8601()
  end

  test "an edited note waiting for its own index pass is counted, not queued", ctx do
    note = ctx |> put("Iron.md", "# Iron\n\nFerritin is low.") |> embed!(ctx)
    _ = put(ctx, "Iron.md", "# Iron\n\nMagnesium instead, a new text.")
    ref = :telemetry_test.attach_event_handlers(self(), [@event])

    log = ExUnit.CaptureLog.capture_log(fn -> :ok = walk!(ctx) end)

    assert_received {@event, ^ref, %{notes: 1, points: 1}, %{outcome: :edited}}
    refute log =~ "keyword docs missing"
    refute_enqueued(worker: RebuildStaleNote, args: %{note_id: note.id})
  end
end
