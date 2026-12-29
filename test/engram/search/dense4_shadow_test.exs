defmodule Engram.Search.Dense4ShadowTest do
  @moduledoc """
  The compare of the 4-bit and the 16-bit vector on live searches: what it
  measures, and that a search never waits for it, fails by it or pays for it.
  async: false: which vectors the collection has, the fill's state and the
  compare's one slot are node-wide.
  """
  use Engram.DataCase, async: false

  import Engram.Fixtures, only: [insert_chunk!: 4, insert_note!: 3]
  import ExUnit.CaptureLog
  import Mox

  alias Engram.BoundedTask
  alias Engram.FakeDenseStore, as: Store
  alias Engram.KeywordStore.Shadow.Opens
  alias Engram.Maintenance.Cursor
  alias Engram.Search
  alias Engram.Search.Dense4Shadow
  alias Engram.Search.Gate
  alias Engram.ServiceConfig

  setup :verify_on_exit!

  @query "/collections/engram_notes/points/query"
  @batch @query <> "/batch"
  @caches [
    :qdrant_keyword_vector,
    :dense4_verified,
    :qdrant_version,
    :note_id_filter,
    :dense4_shadow_user
  ]
  @vector [1.0, 0.0, 0.0, 0.0]
  @text "ferritin levels low"
  @labels [:failed, :outcome, :reference, :size, :source, :stage, :status, :top1, :vector]

  @done [:engram, :search, :dense4_shadow]
  @agreement [:engram, :search, :dense4_shadow_agreement]
  @similarity [:engram, :search, :dense4_shadow_similarity]
  @duration [:engram, :search, :dense4_shadow_duration]
  @open [:engram, :search, :dense4_shadow_open]

  setup do
    clear()
    on_exit(&clear/0)
    settle()

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    vault = insert(:vault, user: user)

    notes =
      for name <- ~w(a b c) do
        note = insert_note!(user, vault, %{path: "#{name}.md", title: name})
        point = Ecto.UUID.generate()
        insert_chunk!(user, note, point, text: "ferritin #{name}")
        {note, point}
      end

    [{note_a, a}, {_, b}, {_, c}] = notes

    store = Store.start(%{vectors: ["dense", "dense4_512"], hits: &hits(&1, {a, b, c})})
    fill("verified")
    ServiceConfig.put_override(:dense4_write, true)
    ServiceConfig.put_override(:dense4_shadow, 1)

    ref =
      :telemetry_test.attach_event_handlers(self(), [
        @done,
        @agreement,
        @similarity,
        @duration,
        @open
      ])

    on_exit(fn -> :telemetry.detach(ref) end)

    %{store: store, user: user, vault: vault, points: {a, b, c}, note_a: note_a, ref: ref}
  end

  # By meaning the exact order is A, B, and C far behind. The 16-bit search
  # finds A and B, the 4-bit one B and C. The keyword half finds C.
  defp hits(%{"filter" => %{"must" => must}} = query, {a, b, c}) do
    only = Enum.find_value(must, & &1["has_id"])

    cond do
      only -> for {id, score} <- [{a, 0.9}, {b, 0.8}, {c, 0.5}], id in only, do: {id, score}
      query["using"] == "keyword" -> [{c, 7.0}]
      query["using"] == "dense4_512" -> [{b, 0.79}, {c, 0.6}]
      true -> [{a, 0.9}, {b, 0.8}]
    end
  end

  defp clear, do: Enum.each(@caches, &Engram.Cache.clear_local/1)

  defp fill(state) do
    row = %{"collection" => "engram_notes", "state" => state, "on_disk" => true}
    Cursor.put("dense4_512_fill", row)
    Engram.Cache.clear_local(:dense4_verified)
  end

  # A compare takes its slot before `Search.search/4` returns.
  defp settle(tries \\ 500) do
    if BoundedTask.in_flight(Dense4Shadow) > 0 do
      assert tries > 0, "the compare never ended"
      Process.sleep(10)
      settle(tries - 1)
    end
  end

  # `expect`, not `stub`: a second embedding fails the test.
  defp search(ctx, mode \\ :hybrid) do
    if mode != :keyword,
      do: expect(Engram.MockEmbedder, :embed_texts, 1, fn [@text], _ -> {:ok, [@vector]} end)

    assert {:ok, [_ | _] = found} =
             Search.search(ctx.user, ctx.vault, @text, mode: mode, diversity: 0)

    found
  end

  defp events(event, ref, acc \\ []) do
    receive do
      {^event, ^ref, measurements, meta} -> events(event, ref, [{measurements, meta} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp requests(path, acc \\ []) do
    receive do
      {:store, "POST", ^path, body} -> requests(path, [body | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp other_user do
    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    {user, insert(:vault, user: user)}
  end

  defp dones(ref), do: for({%{count: 1}, meta} <- events(@done, ref), do: meta)
  defp outcomes(ref), do: Enum.map(dones(ref), & &1.outcome)

  defp similarity(ref),
    do: Map.new(events(@similarity, ref), fn {m, meta} -> {meta.vector, m.per_10k} end)

  # What `ctx`'s store answers one vector's search, the others as before.
  defp answer(ctx, using, exact?, hits) do
    before = Store.get(ctx.store).hits

    Store.set(ctx.store, %{
      hits: fn query ->
        scan? =
          query["params"]["exact"] == true and
            query["filter"]["must"] |> Enum.all?(&(&1["has_id"] == nil))

        if query["using"] == using and scan? == exact?, do: hits, else: before.(query)
      end
    })
  end

  defp points(user, n), do: Engram.Cache.put(:tenant_points, user.id, n)

  test "a sampled search records both vectors against the exact search", ctx do
    search(ctx)
    settle()

    assert dones(ctx.ref) == [
             %{outcome: :ok, failed: :none, reference: :exact, size: :under_5k, source: :live}
           ]

    agreement =
      Map.new(events(@agreement, ctx.ref), fn {m, meta} ->
        {{meta.stage, meta.vector}, {m.top5_pct, m.top10_pct, meta.top1}}
      end)

    assert agreement == %{
             {:meaning, :dense} => {100, 100, :same},
             # B of A and B.
             {:meaning, :dense4} => {50, 50, :different},
             {:fused, :dense} => {100, 100, :same},
             # B and C of A, B and C.
             {:fused, :dense4} => {67, 67, :different}
           }

    # Exact similarity, not the scores the searches gave: (0.8 + 0.5) / (0.9 + 0.8).
    assert Enum.sort(events(@similarity, ctx.ref)) == [
             {%{per_10k: 7647},
              %{vector: :dense4, size: :under_5k, reference: :exact, source: :live}},
             {%{per_10k: 10_000},
              %{vector: :dense, size: :under_5k, reference: :exact, source: :live}}
           ]

    assert ctx.ref |> then(&events(@duration, &1)) |> Enum.map(&elem(&1, 1).vector) ==
             [:dense, :dense4, :dense4_warm, :exact]
  end

  test "each search has the live one's filter, and the settings `dense4_read` would use", ctx do
    search(ctx)
    settle()

    assert [%{"searches" => [live, _keyword]}] = requests(@batch)
    [dense, dense4, warm, exact, missing, keyword] = requests(@query)

    assert inspect(live["filter"]) =~ String.replace(ctx.user.id, "-", "")
    assert inspect(live["filter"]) =~ String.replace(ctx.vault.id, "-", "")
    for q <- [dense, dense4, exact, keyword], do: assert(q["filter"] == live["filter"])

    assert missing["filter"]["must"] ==
             live["filter"]["must"] ++ [%{"has_id" => [elem(ctx.points, 2)]}]

    # Today's search is the live one again, for at least 10 hits.
    assert Map.take(dense, ["query", "using", "params"]) ==
             Map.take(live, ["query", "using", "params"])

    for q <- [dense, dense4, exact], do: assert(q["limit"] == max(live["limit"], 10))

    assert dense4["using"] == "dense4_512"
    assert warm == dense4

    assert dense4["params"] == %{
             "hnsw_ef" => 512,
             "quantization" => %{"rescore" => true, "oversampling" => 4.0}
           }

    for q <- [exact, missing] do
      assert q["using"] == "dense"
      assert q["params"] == %{"exact" => true, "quantization" => %{"ignore" => true}}
    end
  end

  test "a meaning-only search has no fused numbers and reads no keywords", ctx do
    search(ctx, :vector)
    settle()

    assert outcomes(ctx.ref) == [:ok]
    assert Enum.uniq(for {_, m} <- events(@agreement, ctx.ref), do: m.stage) == [:meaning]
    refute Enum.any?(requests(@query), &(&1["using"] == "keyword"))
  end

  test "the note opened next is ranked by both vectors", ctx do
    search(ctx)
    settle()

    :ok = Opens.opened(ctx.user.id, ctx.note_a.id)
    assert [{%{dense4_rank: 11, dense_rank: 1}, %{found_by: :dense}}] = events(@open, ctx.ref)
  end

  test "no event carries an id, the query or a vector", ctx do
    search(ctx)
    settle()

    for event <- [@done, @agreement, @similarity, @duration],
        {measurements, meta} <- events(event, ctx.ref) do
      assert Map.keys(meta) -- @labels == []
      assert Enum.all?(Map.values(meta), &is_atom/1)
      assert Enum.all?(Map.values(measurements), &is_number/1)
    end
  end

  describe "nothing runs" do
    defp refute_compared(ctx, mode \\ :hybrid) do
      search(ctx, mode)
      settle()
      # A keyword or meaning search's own request; a hybrid one's is the batch.
      assert length(requests(@query)) == if(mode == :hybrid, do: 0, else: 1)
      assert outcomes(ctx.ref) == []
    end

    test "with the flag at its default", ctx do
      ServiceConfig.put_override(:dense4_shadow, 0)
      refute_compared(ctx)
    end

    test("for a keyword-only search", ctx, do: refute_compared(ctx, :keyword))

    test "while the fill is not verified", ctx do
      fill("filling")
      refute_compared(ctx)
    end

    test "while this node does not write both vectors", ctx do
      ServiceConfig.put_override(:dense4_write, false)
      refute_compared(ctx)
    end

    test "without the 4-bit vector, or without the 16-bit one", ctx do
      for vectors <- [["dense"], ["dense4_512"]] do
        clear()
        Store.set(ctx.store, %{vectors: vectors})
        refute_compared(ctx)
      end
    end

    test "for all but its share of the searches", ctx do
      ServiceConfig.put_override(:dense4_shadow, 1.0e-12)
      refute_compared(ctx)
    end

    test "for a search whose filter Postgres applies after Qdrant", ctx do
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :post_filter]])
      expect(Engram.MockEmbedder, :embed_texts, fn _, _ -> {:ok, [@vector]} end)
      opts = [mode: :hybrid, diversity: 0, tags: ["iron"]]
      assert {:ok, []} = Search.search(ctx.user, ctx.vault, @text, opts)

      # The store has no note-id index, so the filter is Postgres's.
      assert_received {[:engram, :search, :post_filter], ^ref, _, _}
      settle()
      assert requests(@query) == []
      assert outcomes(ctx.ref) == []
    end

    test "for a search kwsearch answered while the vector store was down", ctx do
      kw = Bypass.open()
      {_, _, c} = ctx.points

      Bypass.stub(kw, "POST", "/search", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{"hits" => [[c, 9.0]]}))
      end)

      ServiceConfig.put_override(:keyword_feed, true)
      ServiceConfig.put_override(:keyword_read, :tantivy)

      ServiceConfig.put_override(:kwsearch,
        url: "http://localhost:#{kw.port}",
        allow_http: true,
        token_keys: ["test-token-key-0123456789abcdef01234567"],
        timeout_ms: 5_000
      )

      :ok = Engram.KeywordStore.Tantivy.Breaker.reset()
      Store.set(ctx.store, %{fail: {"POST", @query}})

      capture_log(fn -> assert [%{title: "c"}] = search(ctx) end)
      settle()
      # The live search's own, and no compare's.
      assert length(requests(@query)) == 1
      assert outcomes(ctx.ref) == []
    end

    test "when the search failed", ctx do
      expect(Engram.MockEmbedder, :embed_texts, fn _, _ -> {:ok, [@vector]} end)
      Store.set(ctx.store, %{fail: {"POST", @batch}})

      capture_log(fn ->
        assert {:error, _} =
                 Search.search(ctx.user, ctx.vault, @text, mode: :hybrid, diversity: 0)
      end)

      settle()
      assert requests(@query) == []

      # And what it sampled is not left for the next search of this process.
      Store.set(ctx.store, %{fail: nil})
      refute_compared(ctx, :keyword)
    end
  end

  test "a store that fails the compare leaves the search as it was", ctx do
    Store.set(ctx.store, %{fail: {"POST", @query}})
    assert length(search(ctx)) == 3
    settle()
    assert outcomes(ctx.ref) == [:error]
  end

  test "a compare that raises is counted, and logs no content", ctx do
    log =
      capture_log(fn ->
        assert :ok = Dense4Shadow.compare(@vector, nil, limit: 5, note: "secret")
      end)

    assert log =~ "4-bit shadow compare failed"
    refute log =~ "secret"
    assert outcomes(ctx.ref) == [:error]
  end

  test "a search never waits for a compare, and the next one's is dropped and counted", ctx do
    quick = Store.get(ctx.store).hits
    test_pid = self()

    # The store answers the compare's 4-bit search only when told to.
    held = fn query ->
      if query["using"] == "dense4_512" do
        send(test_pid, {:held, self()})

        receive do
          :answer -> quick.(query)
        after
          2_000 -> quick.(query)
        end
      else
        quick.(query)
      end
    end

    Store.set(ctx.store, %{hits: held})

    search(ctx)
    assert_receive {:held, plug}, 2_000

    # Another user: this one has had their compare.
    expect(Engram.MockEmbedder, :embed_texts, fn _, _ -> {:ok, [@vector]} end)
    {other, vault} = other_user()
    assert {:ok, _} = Search.search(other, vault, @text, mode: :hybrid, diversity: 0)
    assert BoundedTask.in_flight(Dense4Shadow) == 1
    send(plug, :answer)
    # The same search once more, for its warm time.
    assert_receive {:held, plug}, 2_000
    send(plug, :answer)

    settle()
    assert Enum.sort(outcomes(ctx.ref)) == [:busy, :ok]
  end

  test "with no search slot to spare the compare gives way", ctx do
    config = [limit: 1, per_user: 1, max_waiting: 8, max_waiting_per_user: 8, name: nil]
    gate = start_supervised!(%{id: make_ref(), start: {Gate, :start_link, [config]}})
    ServiceConfig.put_override(:search_gate, gate: gate)

    search(ctx)
    settle()

    assert requests(@query) == []
    assert outcomes(ctx.ref) == [:busy]
  end

  test "a user has one compare in 10 minutes, another user still gets theirs", ctx do
    search(ctx)
    settle()
    search(ctx)
    settle()
    assert outcomes(ctx.ref) == [:ok]

    expect(Engram.MockEmbedder, :embed_texts, fn _, _ -> {:ok, [@vector]} end)
    {other, vault} = other_user()
    assert {:ok, _} = Search.search(other, vault, @text, mode: :hybrid, diversity: 0)
    settle()
    assert outcomes(ctx.ref) == [:ok]
  end

  describe "the 4-bit search once more, for its warm time" do
    # `second` is what the store answers it.
    defp warm(ctx, second) do
      quick = Store.get(ctx.store).hits
      calls = :counters.new(1, [])

      Store.set(ctx.store, %{
        hits: fn query ->
          if query["using"] == "dense4_512", do: :counters.add(calls, 1, 1)

          if query["using"] == "dense4_512" and :counters.get(calls, 1) == 2,
            do: second,
            else: quick.(query)
        end
      })
    end

    test "a failure of it leaves the compare ok, and is no 4-bit failure", ctx do
      warm(ctx, :down)
      search(ctx)
      settle()

      assert [%{outcome: :ok, failed: :none, reference: :exact}] = dones(ctx.ref)
      assert similarity(ctx.ref) == %{dense: 10_000, dense4: 7647}

      assert for({_, m} <- events(@duration, ctx.ref), do: {m.vector, m.status}) ==
               [dense: :ok, dense4: :ok, dense4_warm: :error, exact: :ok]
    end

    test "what it finds changes no quality number", ctx do
      {a, b, _} = ctx.points
      warm(ctx, [{a, 0.9}, {b, 0.8}])
      search(ctx)
      settle()

      assert similarity(ctx.ref) == %{dense: 10_000, dense4: 7647}
      vectors = for {_, m} <- events(@agreement, ctx.ref), uniq: true, do: m.vector
      assert vectors == [:dense, :dense4]
    end
  end

  describe "a check, with a stored point's vector as the query" do
    test "leaves that point out of every list, the reference included", ctx do
      {a, b, c} = ctx.points
      assert :ok = Dense4Shadow.check(ctx.user.id, a, @vector)

      # Without A: `dense` has B, `dense4` B and C, the exact search B.
      assert [%{outcome: :ok, reference: :exact, source: :check}] = dones(ctx.ref)

      # Held against the exact search, then against the union (B and C).
      assert for(
               {m, l} <- events(@agreement, ctx.ref),
               do: {l.reference, l.vector, m.top10_pct, l.top1}
             ) == [
               {:exact, :dense, 100, :same},
               {:exact, :dense4, 100, :same},
               {:union, :dense, 50, :same},
               {:union, :dense4, 100, :same}
             ]

      sent = requests(@query)
      assert Enum.all?(sent, &(&1["filter"]["must_not"] == [%{"has_id" => [a]}]))
      assert Enum.all?(sent, &(inspect(&1["filter"]) =~ String.replace(ctx.user.id, "-", "")))

      # The same for the union.
      points(ctx.user, 25_000)
      assert :ok = Dense4Shadow.check(ctx.user.id, a, @vector)
      assert [%{reference: :union}] = dones(ctx.ref)
      lookup = List.last(requests(@query))
      assert lookup["filter"]["must_not"] == [%{"has_id" => [a]}]
      assert Enum.sort(List.last(lookup["filter"]["must"])["has_id"]) == Enum.sort([b, c])
    end

    test "is as wide as an ordinary search", ctx do
      expect(Engram.MockEmbedder, :embed_texts, 1, fn [@text], _ -> {:ok, [@vector]} end)
      assert {:ok, [_ | _]} = Search.search(ctx.user, ctx.vault, @text, [])
      settle()
      assert [live] = widths()

      {a, _, _} = ctx.points
      assert :ok = Dense4Shadow.check(ctx.user.id, a, @vector)
      assert widths() == [live]
    end

    defp widths do
      Enum.uniq(for %{"using" => "dense4_512"} = q <- requests(@query), do: q["limit"])
    end

    test "loads the 16-bit data first, in a search that is not timed", ctx do
      {a, _, _} = ctx.points
      assert :ok = Dense4Shadow.check(ctx.user.id, a, @vector)

      assert [{"dense", _}, {"dense", _}, {"dense4_512", _}, {"dense4_512", _} | _] =
               for(q <- requests(@query), do: {q["using"], q["limit"]})

      timed = for {_, m} <- events(@duration, ctx.ref), do: {m.vector, m.source}
      assert timed == for(v <- [:dense, :dense4, :dense4_warm, :exact], do: {v, :check})
    end

    test "is not kept for the note opened next, and uses no user's 10 minutes", ctx do
      {_, _, c} = ctx.points
      assert :ok = Dense4Shadow.check(ctx.user.id, c, @vector)
      :ok = Opens.opened(ctx.user.id, ctx.note_a.id)
      assert events(@open, ctx.ref) == []

      # The user's own next search still has its compare.
      search(ctx)
      settle()
      assert [%{source: :check}, %{source: :live}] = dones(ctx.ref)
    end
  end

  describe "a search that fails is named, and timed" do
    test "the 4-bit one", ctx do
      answer(ctx, "dense4_512", false, :down)
      search(ctx)
      settle()

      assert dones(ctx.ref) == [
               %{
                 outcome: :error,
                 failed: :dense4,
                 reference: :none,
                 size: :under_5k,
                 source: :live
               }
             ]

      assert for({_, m} <- events(@duration, ctx.ref), do: {m.vector, m.status}) ==
               [dense: :ok, dense4: :error]
    end

    test "the exact one: the union of the two top 10s stands in", ctx do
      answer(ctx, "dense", true, :down)
      search(ctx)
      settle()

      assert dones(ctx.ref) == [
               %{outcome: :ok, failed: :exact, reference: :union, size: :under_5k, source: :live}
             ]

      assert {%{ms: _}, %{vector: :exact, status: :error}} =
               List.last(events(@duration, ctx.ref))
               |> then(fn {m, l} -> {m, Map.drop(l, [:size, :source])} end)

      assert similarity(ctx.ref) == %{dense: 7727, dense4: 5909}
    end
  end

  describe "similarity counts a missing hit as 0" do
    test "a short list never beats the reference", ctx do
      {a, _, _} = ctx.points
      answer(ctx, "dense4_512", false, [{a, 0.9}])
      search(ctx)
      settle()
      # 0.9 / (0.9 + 0.8)
      assert similarity(ctx.ref) == %{dense: 10_000, dense4: 5294}
    end

    test "an empty list is a 0, not a gap", ctx do
      answer(ctx, "dense4_512", false, [])
      search(ctx)
      settle()
      assert similarity(ctx.ref) == %{dense: 10_000, dense4: 0}
    end
  end

  describe "the exact search's ceiling" do
    test "above it only the two top 10s are scored, against each other", ctx do
      points(ctx.user, 25_000)
      search(ctx)
      settle()

      # 16-bit, 4-bit twice, the lookup of A, B and C, the keywords: no exact scan.
      assert [_dense, _dense4, _warm, lookup, _keyword] = requests(@query)
      assert %{"has_id" => ids} = List.last(lookup["filter"]["must"])
      assert Enum.sort(ids) == Enum.sort(Tuple.to_list(ctx.points))

      assert dones(ctx.ref) == [
               %{outcome: :ok, failed: :none, reference: :union, size: :under_100k, source: :live}
             ]

      agreement = events(@agreement, ctx.ref)
      assert Enum.all?(agreement, fn {_, m} -> m.reference == :union end)

      # A and B, then B and C, of A, B, C.
      assert for({m, %{stage: :meaning} = l} <- agreement, do: {l.vector, m.top10_pct, l.top1}) ==
               [{:dense, 67, :same}, {:dense4, 67, :different}]

      # (0.9 + 0.8) and (0.8 + 0.5), over 0.9 + 0.8 + 0.5.
      assert similarity(ctx.ref) == %{dense: 7727, dense4: 5909}
    end

    test "the steps of an account's size, and which reference each gets", ctx do
      for {n, size, reference} <- [
            {4_999, :under_5k, :exact},
            {24_999, :under_25k, :exact},
            {99_999, :under_100k, :union},
            {100_000, :over_100k, :union}
          ] do
        clear()
        points(ctx.user, n)
        search(ctx)
        settle()
        assert [%{size: ^size, reference: ^reference}] = dones(ctx.ref)
      end
    end
  end

  test "a failed keyword read leaves the meaning numbers, and ranks no opened note", ctx do
    answer(ctx, "keyword", false, :down)
    opts = [user_id: ctx.user.id, vault_id: ctx.vault.id, limit: 5]
    :ok = Dense4Shadow.compare(@vector, %{indices: [1], values: [1.0]}, opts)

    assert outcomes(ctx.ref) == [:ok]
    assert Enum.uniq(for {_, m} <- events(@agreement, ctx.ref), do: m.stage) == [:meaning]
    :ok = Opens.opened(ctx.user.id, ctx.note_a.id)
    assert events(@open, ctx.ref) == []
  end

  test "a compare whose lists cannot be kept for the next open is still ok", ctx do
    points(ctx.user, 3)
    Repo.query!("ALTER TABLE chunk_points RENAME TO chunk_points_unavailable")

    log =
      capture_log(fn ->
        opts = [user_id: ctx.user.id, vault_id: ctx.vault.id, limit: 5]
        :ok = Dense4Shadow.compare(@vector, nil, opts)
      end)

    assert log =~ "not kept for the next open"
    assert [%{outcome: :ok, size: :under_5k}] = dones(ctx.ref)
  end
end
