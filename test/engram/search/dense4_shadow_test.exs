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
  @caches [:qdrant_keyword_vector, :dense4_verified, :qdrant_version]
  @vector [1.0, 0.0, 0.0, 0.0]
  @text "ferritin levels low"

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

  defp outcomes(ref), do: for({_, meta} <- events(@done, ref), do: meta.outcome)

  test "a sampled search records both vectors against the exact search", ctx do
    search(ctx)
    settle()

    assert events(@done, ctx.ref) == [{%{count: 1}, %{outcome: :ok, size: :under_5k}}]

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
             {%{per_10k: 7647}, %{vector: :dense4, size: :under_5k}},
             {%{per_10k: 10_000}, %{vector: :dense, size: :under_5k}}
           ]

    assert ctx.ref |> then(&events(@duration, &1)) |> Enum.map(&elem(&1, 1).vector) ==
             [:dense, :dense4, :exact]
  end

  test "each search has the live one's filter, and the settings `dense4_read` would use", ctx do
    search(ctx)
    settle()

    assert [%{"searches" => [live, _keyword]}] = requests(@batch)
    [dense, dense4, exact, missing, keyword] = requests(@query)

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
      assert Map.keys(meta) -- [:outcome, :size, :stage, :top1, :vector] == []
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

  test "a search never waits for a compare, and the next one's is dropped", ctx do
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
    search(ctx)
    assert BoundedTask.in_flight(Dense4Shadow) == 1
    send(plug, :answer)

    settle()
    assert outcomes(ctx.ref) == [:ok]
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
end
