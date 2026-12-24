defmodule Engram.KeywordStore.TantivySearchTest do
  @moduledoc """
  Search through `Engram.KeywordStore.Tantivy`: the keyword leg goes to a
  stub kwsearch (Bypass), the dense leg to a stub vector service, in
  parallel, fused by point id. Pins the request kwsearch gets (tenant in the
  signed token only, compact id lists) and the keyword-down fallback.
  """
  use Engram.DataCase, async: true

  import Mox
  import Engram.Fixtures, only: [insert_chunk!: 4, insert_note!: 3]

  alias Engram.KeywordStore.Tantivy
  alias Engram.KeywordStore.Tantivy.Token
  alias Engram.QdrantStub
  alias Engram.Search
  alias Engram.ServiceConfig

  setup :verify_on_exit!

  @key "test-token-key-0123456789abcdef01234567"
  @ids for d <- ~w(1 5 9), do: String.duplicate(d, 8) <> "-0000-4000-8000-000000000000"

  setup do
    dense = Bypass.open()
    kw = Bypass.open()
    QdrantStub.stub_retrieve(dense)
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{dense.port}")
    ServiceConfig.put_override(:qdrant_search_timeout, 30_000)
    # Equal leg weights: this file pins fusion mechanics (ties, fuse-once,
    # scope); the tuned weights are covered in search/fusion_test.exs.
    ServiceConfig.put_override(:fusion_keyword_weight_pct, 100)
    ServiceConfig.put_override(:fusion_exact_keyword_weight_pct, 100)
    ServiceConfig.put_override(:keyword_feed, true)
    ServiceConfig.put_override(:keyword_read, :tantivy)

    ServiceConfig.put_override(:kwsearch,
      url: "http://localhost:#{kw.port}",
      allow_http: true,
      token_keys: [@key],
      timeout_ms: 5_000
    )

    # Bypass ports are reused across tests; the breaker is keyed by URL.
    :ok = Engram.KeywordStore.Tantivy.Breaker.reset()

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    vault = insert(:vault, user: user)

    [a, m, z] =
      for {id, name} <- Enum.zip(@ids, ~w(alpha mid zulu)) do
        note = insert_note!(user, vault, %{path: "#{name}.md", title: name})
        insert_chunk!(user, note, id, text: "ferritin #{name}")
        id
      end

    %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, m, z}}
  end

  defp reply(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  defp kwsearch(kw, status, body) do
    test_pid = self()

    Bypass.expect_once(kw, "POST", "/search", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      ["Bearer " <> token] = Plug.Conn.get_req_header(conn, "authorization")
      send(test_pid, {:kwsearch, token, Jason.decode!(raw)})
      reply(conn, status, body)
    end)
  end

  defp dense_leg(dense, hits) do
    Bypass.expect_once(dense, "POST", "/collections/engram_notes/points/query", fn conn ->
      reply(conn, 200, %{"result" => %{"points" => hits}})
    end)
  end

  defp summary(results), do: Enum.map(results, &{&1.title, Float.round(&1.score, 6)})

  defp embed_ok,
    do: expect(Engram.MockEmbedder, :embed_texts, fn ["ferritin"], _ -> {:ok, [[0.1, 0.2]]} end)

  test "hybrid fuses the dense leg and the kwsearch leg by point id",
       %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, m, z}} do
    embed_ok()
    dense_leg(dense, [%{"id" => m, "score" => 0.9}, %{"id" => a, "score" => 0.8}])
    kwsearch(kw, 200, %{"hits" => [[m, 12.0], [z, 9.0]]})

    assert {:ok, results} = Search.search(user, vault, "ferritin", mode: :hybrid, diversity: 0)

    assert summary(results) == [
             {"mid", Float.round(QdrantStub.rrf(0) * 2, 6)},
             {"alpha", Float.round(QdrantStub.rrf(1), 6)},
             {"zulu", Float.round(QdrantStub.rrf(1), 6)}
           ]

    # The tenant is in the signed token only, never in the body.
    assert_received {:kwsearch, token, body}

    assert {:ok, %{"s" => "search", "u" => u, "v" => [v]}} = Token.verify(token, [@key])
    assert u == to_string(user.id) and v == to_string(vault.id)
    # A gen 1 read with default config sends today's body, key for key.
    assert Map.keys(body) |> Enum.sort() == ~w(gen limit terms)
    refute Map.has_key?(body, "user")
  end

  # Review #2: with the default diversity the fused ids are retrieved for
  # their dense vectors, and a keyword hit the vector service did not return
  # used to vanish there.
  test "default diversity: a hit only the keyword leg found is kept",
       %{dense: dense, kw: kw, user: user, vault: vault, ids: {_a, _m, z}} do
    embed_ok()
    dense_leg(dense, [])
    kwsearch(kw, 200, %{"hits" => [[z, 9.0]]})

    assert {:ok, [%{title: "zulu"}]} = Search.search(user, vault, "ferritin", mode: :hybrid)
  end

  # Review #5: an all-vaults search names the user's vaults in the token.
  test "no vault scope: the token carries the user's active vaults, never []",
       %{kw: kw, user: user, vault: vault} do
    kwsearch(kw, 200, %{"hits" => []})

    assert {:ok, []} =
             Tantivy.search(%{indices: [1], values: [1.0]}, user_id: to_string(user.id), limit: 5)

    assert_received {:kwsearch, token, _body}
    assert {:ok, %{"v" => [v]}} = Token.verify(token, [@key])
    assert v == to_string(vault.id)
  end

  test "a user with no active vault calls nothing and counts no fallback" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :keyword_fallback]])
    lonely = insert(:user)

    assert {:ok, []} =
             Tantivy.search(%{indices: [1], values: [1.0]},
               user_id: to_string(lonely.id),
               limit: 5
             )

    refute_received {[:engram, :search, :keyword_fallback], ^ref, _, _}
  end

  test "a no-vault search drawn as the half-open probe never closes the breaker",
       %{kw: kw, user: user} do
    ServiceConfig.put_override(
      :kwsearch,
      Keyword.merge(ServiceConfig.get(:kwsearch), breaker_failures: 1, breaker_open_ms: 1)
    )

    Bypass.down(kw)
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :keyword_breaker]])
    sparse = %{indices: [1], values: [1.0]}
    real = [user_id: to_string(user.id), limit: 5]
    lonely = [user_id: to_string(insert(:user).id), limit: 5]

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, :keyword_degraded} = Tantivy.search(sparse, real)
      assert_received {[:engram, :search, :keyword_breaker], ^ref, _, %{state: :open}}
      Process.sleep(5)

      # It asked kwsearch nothing, so it proves nothing about kwsearch.
      assert {:ok, []} = Tantivy.search(sparse, lonely)
      refute_received {[:engram, :search, :keyword_breaker], ^ref, _, %{state: :closed}}

      # Its probe slot is free again: the next real leg probes at once.
      assert {:error, :keyword_degraded} = Tantivy.search(sparse, real)
    end)

    assert_received {[:engram, :search, :keyword_breaker], ^ref, _,
                     %{state: :open, reason: "probe_failed"}}
  end

  # The vector service while hybrid falls back: the dense query answers
  # `hits`; the sparse store's (`using: "keyword"`) is `sparse`, a hit list
  # or a function of the conn.
  defp dense_and_sparse(dense, hits, sparse) do
    test_pid = self()

    Bypass.stub(dense, "POST", "/collections/engram_notes/points/query", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      cond do
        body["using"] == "dense" ->
          send(test_pid, {:dense_query, body})
          reply(conn, 200, %{"result" => %{"points" => hits}})

        is_function(sparse) ->
          send(test_pid, {:sparse_query, body})
          sparse.(conn)

        true ->
          send(test_pid, {:sparse_query, body})
          reply(conn, 200, %{"result" => %{"points" => sparse}})
      end
    end)
  end

  defp hybrid_search(user, vault) do
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :keyword_fallback]])

    ExUnit.CaptureLog.capture_log(fn ->
      send(self(), {:r, Search.search(user, vault, "ferritin", mode: :hybrid, diversity: 0)})
    end)

    assert_received {:r, result}
    {result, ref}
  end

  test "kwsearch down: hybrid fuses the sparse store's keyword leg instead",
       %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, m, z}} do
    embed_ok()
    kwsearch(kw, 503, %{"error" => "not_ready"})

    dense_and_sparse(
      dense,
      [%{"id" => m, "score" => 0.9}, %{"id" => a, "score" => 0.8}],
      [%{"id" => m, "score" => 12.0}, %{"id" => z, "score" => 9.0}]
    )

    {{:ok, results}, ref} = hybrid_search(user, vault)

    # The same fusion as with kwsearch up: "zulu" is a keyword-only hit.
    assert summary(results) == [
             {"mid", Float.round(QdrantStub.rrf(0) * 2, 6)},
             {"alpha", Float.round(QdrantStub.rrf(1), 6)},
             {"zulu", Float.round(QdrantStub.rrf(1), 6)}
           ]

    assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                     %{outcome: :hybrid_sparse, reason: "status_503"}}

    refute_received {[:engram, :search, :keyword_fallback], ^ref, _, _}

    # The same tenant, vault and note scope, and page size, on both legs.
    assert_received {:dense_query, dense_query}
    assert_received {:sparse_query, sparse_query}
    assert sparse_query["filter"] == dense_query["filter"]
    assert sparse_query["filter"]["must"] != []
    assert sparse_query["limit"] == dense_query["limit"]
  end

  test "kwsearch unreachable: hybrid still answers, with the sparse store's keyword leg",
       %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, z}} do
    embed_ok()
    Bypass.down(kw)

    dense_and_sparse(dense, [%{"id" => a, "score" => 0.8}], [%{"id" => z, "score" => 9.0}])

    {{:ok, results}, _ref} = hybrid_search(user, vault)
    assert Enum.sort(Enum.map(results, & &1.title)) == ["alpha", "zulu"]
  end

  test "kwsearch and the sparse leg both down: hybrid is dense-only, the last resort",
       %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, m, _z}} do
    embed_ok()
    kwsearch(kw, 503, %{"error" => "not_ready"})

    dense_and_sparse(
      dense,
      [%{"id" => m, "score" => 0.9}, %{"id" => a, "score" => 0.8}],
      &reply(&1, 400, %{"status" => %{"error" => "no keyword vector"}})
    )

    {{:ok, results}, ref} = hybrid_search(user, vault)
    assert Enum.map(results, & &1.title) == ["mid", "alpha"]
    assert_received {:sparse_query, _}

    assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                     %{outcome: :dense_only, reason: "status_503"}}
  end

  test "the sparse leg has its own time limit, not kwsearch's",
       %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, z}} do
    ServiceConfig.put_override(:kwsearch,
      url: "http://localhost:#{kw.port}",
      allow_http: true,
      token_keys: [@key],
      timeout_ms: 50
    )

    embed_ok()
    Bypass.down(kw)

    dense_and_sparse(dense, [%{"id" => a, "score" => 0.8}], fn conn ->
      Process.sleep(400)
      reply(conn, 200, %{"result" => %{"points" => [%{"id" => z, "score" => 9.0}]}})
    end)

    {{:ok, results}, _ref} = hybrid_search(user, vault)
    assert Enum.sort(Enum.map(results, & &1.title)) == ["alpha", "zulu"]
  end

  test "a sparse leg slower than the leg timeout costs hybrid its keyword hits only",
       %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, z}} do
    ServiceConfig.put_override(:kwsearch,
      url: "http://localhost:#{kw.port}",
      allow_http: true,
      token_keys: [@key],
      timeout_ms: 200
    )

    embed_ok()
    Bypass.down(kw)

    dense_and_sparse(dense, [%{"id" => a, "score" => 0.8}], fn conn ->
      Process.sleep(15_000)
      reply(conn, 200, %{"result" => %{"points" => [%{"id" => z, "score" => 9.0}]}})
    end)

    # The leg is killed first; see the slow-kwsearch test below.
    Bypass.pass(dense)

    {us, {result, ref}} = :timer.tc(fn -> hybrid_search(user, vault) end)

    assert {:ok, [%{title: "alpha"}]} = result
    # Well under the stub's 15 s, well over a busy CI runner's noise: a 4 s
    # limit was missed twice at 4.2 and 4.3 s (#3204).
    assert us < 10_000_000, "hybrid waited #{div(us, 1000)} ms for the sparse leg"

    assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                     %{outcome: :dense_only}}
  end

  # The sparse store is still written (until the cutover stops it), so a
  # kwsearch that is down, slow or rebuilding (503 `not_ready`) must not
  # fail a keyword search: it reads the sparse store instead and counts it.
  defp sparse_leg(dense, hits) do
    test_pid = self()

    Bypass.expect_once(dense, "POST", "/collections/engram_notes/points/query", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:sparse_query, Jason.decode!(raw)})
      reply(conn, 200, %{"result" => %{"points" => hits}})
    end)
  end

  defp keyword_search(user, vault) do
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :keyword_fallback]])

    ExUnit.CaptureLog.capture_log(fn ->
      send(self(), {:r, Search.search(user, vault, "ferritin", mode: :keyword, diversity: 0)})
    end)

    assert_received {:r, result}
    {result, ref}
  end

  for {name, status, error} <- [
        {"rebuilding (503 not_ready)", 503, "not_ready"},
        {"failing (500)", 500, "internal"}
      ] do
    test "keyword mode, kwsearch #{name}: answers from the sparse store",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, z}} do
      kwsearch(kw, unquote(status), %{"error" => unquote(error)})
      sparse_leg(dense, [%{"id" => z, "score" => 3.0}, %{"id" => a, "score" => 1.0}])

      {result, ref} = keyword_search(user, vault)

      assert {:ok, results} = result
      assert Enum.map(results, & &1.title) == ["zulu", "alpha"]
      assert_received {:sparse_query, %{"using" => "keyword"}}

      assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                       %{outcome: :sparse, reason: unquote("status_#{status}")}}
    end
  end

  # A 200 whose body is not the hit list kwsearch promises must not raise in
  # the request process (the keyword-only leg runs unsupervised): a 500.
  for {name, body} <- [
        {"a non-numeric score", %{"hits" => [["x", "high"]]}},
        {"hits not a list", %{"hits" => "oops"}},
        {"a hit that is not a pair", %{"hits" => [["x"]]}}
      ] do
    test "keyword mode, kwsearch 200 with #{name}: answers from the sparse store",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, _z}} do
      kwsearch(kw, 200, unquote(Macro.escape(body)))
      sparse_leg(dense, [%{"id" => a, "score" => 1.0}])

      {result, ref} = keyword_search(user, vault)

      assert {:ok, [%{title: "alpha"}]} = result

      assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                       %{outcome: :sparse, reason: ":kwsearch_bad_body"}}
    end
  end

  test "keyword mode, kwsearch unreachable: answers from the sparse store",
       %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, _z}} do
    Bypass.down(kw)
    sparse_leg(dense, [%{"id" => a, "score" => 1.0}])

    {result, ref} = keyword_search(user, vault)

    assert {:ok, [%{title: "alpha"}]} = result

    assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                     %{outcome: :sparse, reason: "Req.TransportError"}}
  end

  test "keyword mode, kwsearch slower than its timeout: answers from the sparse store",
       %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, _z}} do
    ServiceConfig.put_override(:kwsearch,
      url: "http://localhost:#{kw.port}",
      allow_http: true,
      token_keys: [@key],
      timeout_ms: 50
    )

    Bypass.stub(kw, "POST", "/search", fn conn ->
      Process.sleep(500)
      reply(conn, 200, %{"hits" => []})
    end)

    # The client gives up at 50 ms and closes the socket, so cowboy shuts the
    # sleeping handler down; without `pass` Bypass re-raises that `:shutdown`
    # at teardown (CI run 49768196511), which is the timeout working.
    Bypass.pass(kw)

    sparse_leg(dense, [%{"id" => a, "score" => 1.0}])

    {result, ref} = keyword_search(user, vault)

    assert {:ok, [%{title: "alpha"}]} = result

    # The same label as the hybrid leg's Task timeout, so one alert covers both.
    assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                     %{outcome: :sparse, reason: ":timeout"}}
  end

  # A saturated kwsearch connection pool: Finch RAISES, it returns no error.
  # Run in the caller, that raise left the leg and `Search.Gate.pool_busy/2`
  # read it as a busy vector store: a 429 `search_busy`, sparse store up.
  test "keyword mode, kwsearch pool saturated: answers from the sparse store",
       %{dense: dense, user: user, vault: vault, ids: {a, _m, _z}} do
    ServiceConfig.put_override(:kwsearch_req_options,
      adapter: fn _req ->
        raise "Finch was unable to provide a connection within the timeout due to " <>
                "excess queuing for connections."
      end
    )

    sparse_leg(dense, [%{"id" => a, "score" => 1.0}])

    {result, ref} = keyword_search(user, vault)

    assert {:ok, [%{title: "alpha"}]} = result

    assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                     %{outcome: :sparse, reason: ":kwsearch_crashed"}}
  end

  # Circuit breaker (`Tantivy.Breaker`): a hung kwsearch costs each search
  # its full leg timeout. After `breaker_failures` slow legs in a row the
  # next search must not call kwsearch nor wait for it at all.
  describe "kwsearch breaker open" do
    # A search that waits for kwsearch takes at least @breaker_timeout_ms, so
    # "no wait" is asserted well under it. At 300 ms with a 250 ms bound, a
    # loaded arm64 runner ran the dense-only path in 251 ms and failed (#3089).
    @breaker_timeout_ms 1_000
    @no_wait_us div(@breaker_timeout_ms * 1_000 * 3, 4)

    setup %{kw: kw, dense: dense} do
      test_pid = self()

      ServiceConfig.put_override(:kwsearch,
        url: "http://localhost:#{kw.port}",
        allow_http: true,
        token_keys: [@key],
        timeout_ms: @breaker_timeout_ms,
        breaker_failures: 2,
        breaker_open_ms: 60_000
      )

      Bypass.stub(kw, "POST", "/search", fn conn ->
        send(test_pid, :kwsearch_called)
        Process.sleep(@breaker_timeout_ms * 2)
        reply(conn, 200, %{"hits" => []})
      end)

      # The client gives up first; see the slow-kwsearch test above.
      Bypass.pass(kw)

      Bypass.stub(dense, "POST", "/collections/engram_notes/points/query", fn conn ->
        reply(conn, 200, %{"result" => %{"points" => []}})
      end)

      :ok
    end

    defp trip(user, vault) do
      for _ <- 1..2 do
        {{:ok, _}, _ref} = keyword_search(user, vault)
        assert_received :kwsearch_called
      end
    end

    test "keyword mode skips kwsearch and its timeout, straight to the sparse store",
         %{user: user, vault: vault} do
      trip(user, vault)

      {us, {result, ref}} = :timer.tc(fn -> keyword_search(user, vault) end)

      assert {:ok, _} = result
      refute_received :kwsearch_called
      assert us < @no_wait_us, "an open breaker still waited #{div(us, 1000)} ms"

      assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                       %{outcome: :sparse, reason: "breaker_open"}}
    end

    test "hybrid skips kwsearch and its timeout, straight to the sparse store",
         %{dense: dense, user: user, vault: vault, ids: {a, _m, z}} do
      trip(user, vault)
      stub(Engram.MockEmbedder, :embed_texts, fn ["ferritin"], _ -> {:ok, [[0.1, 0.2]]} end)
      dense_and_sparse(dense, [%{"id" => a, "score" => 0.8}], [%{"id" => z, "score" => 9.0}])

      {us, {result, ref}} = :timer.tc(fn -> hybrid_search(user, vault) end)

      assert {:ok, results} = result
      assert Enum.sort(Enum.map(results, & &1.title)) == ["alpha", "zulu"]
      refute_received :kwsearch_called
      assert us < @no_wait_us, "an open breaker still waited #{div(us, 1000)} ms"

      assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                       %{outcome: :hybrid_sparse, reason: "breaker_open"}}
    end
  end

  describe "sparse writes stopped (after the cutover)" do
    setup do
      ServiceConfig.put_override(:keyword_sparse_write, false)
      :ok
    end

    test "keyword mode, kwsearch down: an explicit unavailable error, no sparse read",
         %{kw: kw, user: user, vault: vault} do
      # No sparse expectation on the vector service: a sparse read would 500
      # there and fail the test (the store is no longer written).
      kwsearch(kw, 503, %{"error" => "not_ready"})

      {result, ref} = keyword_search(user, vault)

      assert result == {:error, :keyword_degraded}

      assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                       %{outcome: :keyword_degraded, reason: "status_503"}}
    end

    test "hybrid, kwsearch down: dense-only, never an error",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, m, _z}} do
      embed_ok()
      dense_leg(dense, [%{"id" => m, "score" => 0.9}, %{"id" => a, "score" => 0.8}])
      kwsearch(kw, 503, %{"error" => "not_ready"})

      # One query on the vector service (`dense_leg/2`): no sparse read.
      {{:ok, results}, ref} = hybrid_search(user, vault)
      assert Enum.map(results, & &1.title) == ["mid", "alpha"]

      assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                       %{outcome: :dense_only, reason: "status_503"}}
    end
  end

  # The read switch (`KeywordStore.read/0`) and the read generation
  # (`:kwsearch_read_gen`) are separate keys: the store picks WHETHER kwsearch
  # serves, the generation picks WHICH index it reads.
  describe "read store and read generation" do
    test "store tantivy, gen 2 written: the live read asks kwsearch for gen 2",
         %{kw: kw, user: user, vault: vault, ids: {_a, _m, z}} do
      ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
      ServiceConfig.put_override(:kwsearch_read_gen, 2)
      kwsearch(kw, 200, %{"hits" => [[z, 9.0]]})

      {result, _ref} = keyword_search(user, vault)

      assert {:ok, [%{title: "zulu"}]} = result
      assert_received {:kwsearch, _token, %{"gen" => 2}}
    end

    test "store tantivy, gen 2 read but not written: answers from the sparse store",
         %{dense: dense, user: user, vault: vault, ids: {a, _m, _z}} do
      # Default write_gens is gen 1 only; no kwsearch expectation, so a
      # request to it fails the test.
      ServiceConfig.put_override(:kwsearch_read_gen, 2)
      sparse_leg(dense, [%{"id" => a, "score" => 1.0}])

      {result, ref} = keyword_search(user, vault)

      assert {:ok, [%{title: "alpha"}]} = result

      assert_received {[:engram, :search, :keyword_fallback], ^ref, %{count: 1},
                       %{outcome: :sparse, reason: ":kwsearch_gen_not_written"}}
    end

    test "store sparse, gen 2: the generation never sends a live read to kwsearch",
         %{dense: dense, user: user, vault: vault, ids: {a, _m, _z}} do
      ServiceConfig.put_override(:keyword_read, :sparse)
      ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
      ServiceConfig.put_override(:kwsearch_read_gen, 2)
      sparse_leg(dense, [%{"id" => a, "score" => 1.0}])

      {result, ref} = keyword_search(user, vault)

      assert {:ok, [%{title: "alpha"}]} = result
      refute_received {:kwsearch, _, _}
      refute_received {[:engram, :search, :keyword_fallback], ^ref, _, _}
    end

    test "store tantivy without the feed: reads the sparse store, kwsearch is never asked",
         %{dense: dense, user: user, vault: vault, ids: {a, _m, _z}} do
      # A runtime row (or flag) cannot point reads at an index this node
      # never writes (`KEYWORD_FEED` off at boot).
      ServiceConfig.put_override(:keyword_feed, false)
      sparse_leg(dense, [%{"id" => a, "score" => 1.0}])

      {result, ref} = keyword_search(user, vault)

      assert {:ok, [%{title: "alpha"}]} = result
      refute_received {:kwsearch, _, _}
      refute_received {[:engram, :search, :keyword_fallback], ^ref, _, _}
    end
  end

  # Which store answered each keyword read, by store: the only signal that
  # a node with the feed off is still serving sparse under `keyword_read`
  # tantivy, and the denominator for `keyword_fallback_total`.
  describe "keyword read counter" do
    @read_event [:engram, :search, :keyword_read]

    # The telemetry handler is global: tests running concurrently emit the
    # same event. Forward only events emitted from this test's own process.
    defp attach_own_read_events do
      test_pid = self()
      ref = make_ref()
      id = {__MODULE__, ref}

      :telemetry.attach(
        id,
        @read_event,
        fn event, measurements, metadata, _ ->
          if self() == test_pid, do: send(test_pid, {event, ref, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      ref
    end

    test "store tantivy: one read counted as tantivy",
         %{kw: kw, user: user, vault: vault, ids: {_a, _m, z}} do
      ref = attach_own_read_events()
      kwsearch(kw, 200, %{"hits" => [[z, 9.0]]})

      {{:ok, _}, _} = keyword_search(user, vault)

      assert_received {@read_event, ^ref, %{count: 1}, %{store: :tantivy}}
      refute_received {@read_event, ^ref, _, _}
    end

    test "store tantivy without the feed: counted as sparse, what actually answered",
         %{dense: dense, user: user, vault: vault, ids: {a, _m, _z}} do
      ServiceConfig.put_override(:keyword_feed, false)
      ref = attach_own_read_events()
      sparse_leg(dense, [%{"id" => a, "score" => 1.0}])

      {{:ok, _}, _} = keyword_search(user, vault)

      assert_received {@read_event, ^ref, %{count: 1}, %{store: :sparse}}
    end
  end

  # Once kwsearch serves, the compare keeps running the same two legs, so
  # the agreement and open-rank metrics carry on through the window before
  # sparse writes stop. With sparse writes stopped there is no second leg.
  describe "shadow compare while kwsearch serves" do
    @shadow [:engram, :search, :keyword_shadow]

    setup %{kw: kw, dense: dense, ids: {a, _m, z}} do
      ServiceConfig.put_override(:keyword_shadow_permille, 1000)
      test_pid = self()

      Bypass.expect(kw, "POST", "/search", fn conn ->
        send(test_pid, :kwsearch_called)
        reply(conn, 200, %{"hits" => [[z, 9.0]]})
      end)

      Bypass.stub(dense, "POST", "/collections/engram_notes/points/query", fn conn ->
        send(test_pid, :sparse_called)
        reply(conn, 200, %{"result" => %{"points" => [%{"id" => a, "score" => 1.0}]}})
      end)

      :ok
    end

    test "keyword mode serves kwsearch and still compares it with the sparse store",
         %{user: user, vault: vault} do
      ref = :telemetry_test.attach_event_handlers(self(), [@shadow])

      {result, _} = keyword_search(user, vault)

      assert {:ok, [%{title: "zulu"}]} = result, "kwsearch's hit is served"
      assert_receive {@shadow, ^ref, %{jaccard_pct: 0}, %{outcome: :ok, top1: :different}}, 2_000
      assert_received :sparse_called
    end

    test "sparse writes stopped: no compare, nothing to compare against",
         %{user: user, vault: vault} do
      ServiceConfig.put_override(:keyword_sparse_write, false)
      ref = :telemetry_test.attach_event_handlers(self(), [@shadow])

      {result, _} = keyword_search(user, vault)

      assert {:ok, [%{title: "zulu"}]} = result
      refute_receive {@shadow, ^ref, _, _}, 300
      refute_received :sparse_called
    end

    test "shadow rate 0: no compare while kwsearch serves", %{user: user, vault: vault} do
      ServiceConfig.put_override(:keyword_shadow_permille, 0)
      ref = :telemetry_test.attach_event_handlers(self(), [@shadow])

      {{:ok, _}, _} = keyword_search(user, vault)

      refute_receive {@shadow, ^ref, _, _}, 300
    end
  end

  defp record_dense(dense, ids) do
    for {id, i} <- Enum.with_index(ids) do
      # One distinct vector per id, so a hit given another hit's vector fails.
      vec = [1.0, i / 1]
      :ets.insert(QdrantStub, {{dense.port, id}, %{"id" => id, "vector" => %{"dense" => vec}}})
    end
  end

  # kwsearch returns ids and scores only. Keyword-only search with
  # diversity on (the default) runs MMR, which needs each hit's dense
  # vector: the sparse store returned it with the hits, so the Tantivy
  # leg attaches it with ONE batched retrieve by point id.
  describe "dense vectors on keyword-only hits" do
    test "with_vector: one batched retrieve attaches each hit's dense vector",
         %{dense: dense, kw: kw, user: user, ids: {a, m, z}} do
      record_dense(dense, [a, m, z])
      kwsearch(kw, 200, %{"hits" => [[z, 9.0], [a, 5.0], [m, 1.0]]})

      assert {:ok, hits} =
               Tantivy.search(%{indices: [1], values: [1.0]},
                 user_id: to_string(user.id),
                 limit: 20,
                 with_vector: true
               )

      assert Enum.map(hits, &{&1.qdrant_id, &1.score, &1.vector}) == [
               {z, 9.0, [1.0, 2.0]},
               {a, 5.0, [1.0, 0.0]},
               {m, 1.0, [1.0, 1.0]}
             ]

      assert %{"ids" => [^z, ^a, ^m], "with_vector" => ["dense"]} =
               QdrantStub.last_retrieve(dense)
    end

    test "without with_vector no retrieve is made",
         %{dense: dense, kw: kw, user: user, ids: {a, _m, _z}} do
      kwsearch(kw, 200, %{"hits" => [[a, 5.0]]})

      assert {:ok, [hit]} =
               Tantivy.search(%{indices: [1], values: [1.0]},
                 user_id: to_string(user.id),
                 limit: 5
               )

      refute Map.has_key?(hit, :vector)
      assert QdrantStub.last_retrieve(dense) == nil
    end

    test "no hits: no retrieve", %{dense: dense, kw: kw, user: user} do
      kwsearch(kw, 200, %{"hits" => []})

      assert {:ok, []} =
               Tantivy.search(%{indices: [1], values: [1.0]},
                 user_id: to_string(user.id),
                 limit: 5,
                 with_vector: true
               )

      assert QdrantStub.last_retrieve(dense) == nil
    end

    test "a hit the vector service does not return keeps its place with no vector",
         %{dense: dense, kw: kw, user: user, ids: {a, m, _z}} do
      record_dense(dense, [a])
      kwsearch(kw, 200, %{"hits" => [[m, 9.0], [a, 5.0]]})

      # Compared with ==, not matched: a 0.0 in a pattern is a compile
      # warning (it matches only +0.0), fatal under --warnings-as-errors.
      assert {:ok, hits} =
               Tantivy.search(%{indices: [1], values: [1.0]},
                 user_id: to_string(user.id),
                 limit: 5,
                 with_vector: true
               )

      assert Enum.map(hits, &{&1.qdrant_id, &1.vector}) == [{m, nil}, {a, [1.0, 0.0]}]
    end

    test "a failed retrieve still answers the keyword hits, vectorless",
         %{dense: dense, kw: kw, user: user, ids: {a, _m, _z}} do
      Bypass.stub(dense, "POST", "/collections/engram_notes/points", fn conn ->
        reply(conn, 500, %{"status" => "error"})
      end)

      kwsearch(kw, 200, %{"hits" => [[a, 5.0]]})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(
            self(),
            {:r,
             Tantivy.search(%{indices: [1], values: [1.0]},
               user_id: to_string(user.id),
               limit: 5,
               with_vector: true
             )}
          )
        end)

      assert_received {:r, {:ok, [%{qdrant_id: ^a, score: 5.0, vector: nil}]}}
      assert log =~ "keyword hits without dense vectors"
    end

    test "keyword mode at the default diversity searches with the hits' vectors",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, m, z}} do
      record_dense(dense, [a, m, z])
      kwsearch(kw, 200, %{"hits" => [[z, 9.0], [a, 5.0], [m, 1.0]]})

      assert {:ok, results} = Search.search(user, vault, "ferritin", mode: :keyword)
      assert Enum.map(results, & &1.title) |> Enum.sort() == ~w(alpha mid zulu)
      assert %{"ids" => ids, "with_vector" => ["dense"]} = QdrantStub.last_retrieve(dense)
      assert Enum.sort(ids) == Enum.sort([a, m, z])
    end
  end

  test "note id lists go as base64 of the raw 16-byte ids", %{kw: kw} do
    kwsearch(kw, 200, %{"hits" => []})
    ids = Enum.take(@ids, 2)

    assert {:ok, []} =
             Tantivy.search(%{indices: [7, 9], values: [1.0, 1.0]},
               user_id: Ecto.UUID.generate(),
               vault_id: [Ecto.UUID.generate()],
               note_scope: {:exclude, ids},
               limit: 40
             )

    assert_received {:kwsearch, _token, body}
    assert body["terms"] == [7, 9] and body["limit"] == 40
    assert Base.decode64!(body["exclude_b64"]) == Enum.map_join(ids, &Ecto.UUID.dump!/1)
  end

  test "a plain-HTTP kwsearch URL is refused unless allowed (security F6)" do
    ServiceConfig.put_override(:kwsearch,
      url: "http://kwsearch.internal:7700",
      token_keys: [@key]
    )

    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :keyword_fallback]])

    ExUnit.CaptureLog.capture_log(fn ->
      send(
        self(),
        {:r,
         Tantivy.search(%{indices: [1], values: [1.0]},
           user_id: Ecto.UUID.generate(),
           vault_id: Ecto.UUID.generate()
         )}
      )
    end)

    assert_received {:r, {:error, :keyword_degraded}}

    assert_received {[:engram, :search, :keyword_fallback], ^ref, _,
                     %{reason: ":kwsearch_plain_http"}}
  end

  # kwsearch is a separate server: with the vector store down or restarting a
  # hybrid search has a keyword answer in hand and must give it.
  describe "vector store down, kwsearch up" do
    defmodule TooWide do
      @moduledoc false
      # Every filter is too wide for an id scope; only `:wanted` matches it.
      def any?(opts), do: opts[:folder] != nil

      def resolve(_user, _vaults, _filter, opts) do
        case opts[:within] do
          nil -> {:ok, {:too_wide, {1, 1}}}
          ids -> {:ok, {:ids, Enum.filter(ids, &(&1 == Process.get(:wanted)))}}
        end
      end
    end

    # Every vector-store request answers `status`, and is reported.
    defp dense_failing(dense, status) do
      test_pid = self()

      for path <- ["/points/query", "/points"] do
        Bypass.stub(dense, "POST", "/collections/engram_notes" <> path, fn conn ->
          send(test_pid, {:dense_request, path})
          reply(conn, status, %{"status" => %{"error" => "down"}})
        end)
      end
    end

    defp with_degraded(fun) do
      # This process's events only: another async test's search degrades too,
      # or fails, and the captured log holds its lines as well.
      ref = Engram.OwnEvents.attach([[:engram, :search, :degraded], [:engram, :search, :failed]])
      log = ExUnit.CaptureLog.capture_log(fn -> send(self(), {:r, fun.()}) end)
      assert_received {:r, result}
      {result, log, ref}
    end

    defp assert_degraded_once(ref, reason) do
      assert_received {[:engram, :search, :degraded], ^ref, %{count: 1},
                       %{leg: :keyword, cause: :dense, reason: ^reason}}

      refute_received {[:engram, :search, :degraded], ^ref, _, _}
    end

    test "unreachable: hybrid answers with the keyword hits, loudly",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, z}} do
      embed_ok()
      Bypass.down(dense)
      kwsearch(kw, 200, %{"hits" => [[z, 9.0], [a, 5.0]]})

      # Default diversity: the MMR pass would ask the vector store again.
      {result, log, ref} =
        with_degraded(fn -> Search.search(user, vault, "ferritin", mode: :hybrid) end)

      assert {:ok, [%{title: "zulu", text: "ferritin zulu"}, %{title: "alpha"}]} = result
      assert_degraded_once(ref, "transport_econnrefused")
      assert log =~ "Search degraded to keyword-only: vector store down"
      refute_received {[:engram, :search, :failed], ^ref, _, _}
    end

    for status <- [500, 503, 408] do
      test "answering #{status}: keyword hits after ONE vector-store request",
           %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, z}} do
        embed_ok()
        dense_failing(dense, unquote(status))
        kwsearch(kw, 200, %{"hits" => [[z, 9.0], [a, 5.0]]})

        {result, _log, ref} =
          with_degraded(fn ->
            Search.search(user, vault, "ferritin", mode: :hybrid, group_by_note: true)
          end)

        assert {:ok, [%{title: "zulu"}, %{title: "alpha"}]} = result
        assert_degraded_once(ref, unquote("http_#{status}"))
        assert_received {:dense_request, "/points/query"}
        refute_received {:dense_request, _}
      end
    end

    test "a refused request (400) is not an outage: the search still fails",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, _z}} do
      embed_ok()
      dense_failing(dense, 400)
      kwsearch(kw, 200, %{"hits" => [[a, 5.0]]})

      {result, log, ref} =
        with_degraded(fn -> Search.search(user, vault, "ferritin", mode: :hybrid) end)

      assert {:error, {400, _}} = result
      assert log =~ "search failed"
      assert_received {[:engram, :search, :failed], ^ref, _, _}
      refute_received {[:engram, :search, :degraded], ^ref, _, _}
    end

    test "both servers down: the search fails, and says so",
         %{dense: dense, kw: kw, user: user, vault: vault} do
      embed_ok()
      Bypass.down(dense)
      Bypass.down(kw)

      {result, log, ref} =
        with_degraded(fn -> Search.search(user, vault, "ferritin", mode: :hybrid) end)

      assert {:error, %Req.TransportError{}} = result
      assert log =~ "search failed"
      assert_received {[:engram, :search, :failed], ^ref, _, _}
      refute_received {[:engram, :search, :degraded], ^ref, _, _}
    end

    test "hanging: one search timeout in all, then the keyword hits",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, _z}} do
      ServiceConfig.put_override(:qdrant_search_timeout, 1_000)
      embed_ok()
      test_pid = self()

      for path <- ["/points/query", "/points"] do
        Bypass.stub(dense, "POST", "/collections/engram_notes" <> path, fn conn ->
          send(test_pid, {:dense_request, path})
          Process.sleep(30_000)
          reply(conn, 200, %{"result" => []})
        end)
      end

      # The client gives up first; see the slow-kwsearch test above.
      Bypass.pass(dense)
      kwsearch(kw, 200, %{"hits" => [[a, 5.0]]})

      {us, {result, _log, ref}} =
        :timer.tc(fn ->
          with_degraded(fn -> Search.search(user, vault, "ferritin", mode: :hybrid) end)
        end)

      assert {:ok, [%{title: "alpha"}]} = result
      assert_degraded_once(ref, "transport_timeout")
      assert_received {:dense_request, "/points/query"}
      refute_received {:dense_request, _}
      # Well under the stub's 30 s, well over a busy CI runner's noise.
      assert us < 10_000_000, "hybrid waited #{div(us, 1000)} ms for the vector store"
    end

    test "a filtered search keeps only the filter's notes",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, _z}} do
      inside = insert_note!(user, vault, %{path: "Health/iron.md", title: "iron"})
      point = insert_chunk!(user, inside, Ecto.UUID.generate(), text: "ferritin iron")
      embed_ok()
      Bypass.down(dense)
      kwsearch(kw, 200, %{"hits" => [[a, 9.0], [point, 5.0]]})

      {result, _log, ref} =
        with_degraded(fn ->
          Search.search(user, vault, "ferritin", mode: :hybrid, folder: "Health")
        end)

      assert {:ok, [%{title: "iron", source_path: "Health/iron.md"}]} = result
      assert_degraded_once(ref, "transport_econnrefused")
    end

    test "the widened round of a filtered search does not ask the vector store again",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, m, z}} do
      QdrantStub.stub_healthy(dense, "engram_notes",
        payload_schema: fn -> %{"n" => %{"data_type" => "uuid"}} end
      )

      wanted = insert_note!(user, vault, %{path: "Health/iron.md", title: "iron"})
      point = insert_chunk!(user, wanted, Ecto.UUID.generate(), text: "ferritin iron")
      Process.put(:wanted, wanted.id)
      ServiceConfig.put_override(:note_filter, TooWide)

      embed_ok()
      dense_failing(dense, 503)
      test_pid = self()

      Bypass.expect(kw, "POST", "/search", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        %{"limit" => limit} = Jason.decode!(raw)
        send(test_pid, {:kw_limit, limit})
        hits = [[a, 9.0], [m, 8.0], [z, 7.0], [point, 5.0]]
        reply(conn, 200, %{"hits" => Enum.take(hits, limit)})
      end)

      {result, _log, ref} =
        with_degraded(fn ->
          Search.search(user, vault, "ferritin",
            mode: :hybrid,
            folder: "Health",
            limit: 1,
            diversity: 0
          )
        end)

      assert {:ok, [%{title: "iron"}]} = result
      assert_received {:kw_limit, 2}
      assert_received {:kw_limit, 16}
      assert_degraded_once(ref, "http_503")
      assert_received {:dense_request, "/points/query"}
      refute_received {:dense_request, _}
    end

    # The sparse fallback lives in the vector store this search saw down.
    test "kwsearch lost in the widened round: no sparse read of the store that is down",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, m, z}} do
      QdrantStub.stub_healthy(dense, "engram_notes",
        payload_schema: fn -> %{"n" => %{"data_type" => "uuid"}} end
      )

      Process.put(:wanted, Ecto.UUID.generate())
      ServiceConfig.put_override(:note_filter, TooWide)
      ServiceConfig.put_override(:keyword_sparse_write, true)
      embed_ok()
      dense_failing(dense, 503)

      Bypass.expect(kw, "POST", "/search", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        case Jason.decode!(raw) do
          %{"limit" => 2} -> reply(conn, 200, %{"hits" => [[a, 9.0], [m, 8.0], [z, 7.0]]})
          _widened -> reply(conn, 503, %{"error" => "not_ready"})
        end
      end)

      {result, _log, ref} =
        with_degraded(fn ->
          Search.search(user, vault, "ferritin",
            mode: :hybrid,
            folder: "Health",
            limit: 1,
            diversity: 0
          )
        end)

      assert {:error, :keyword_degraded} = result
      assert_degraded_once(ref, "http_503")
      assert_received {:dense_request, "/points/query"}
      refute_received {:dense_request, _}
    end

    for mode <- [:hybrid, :keyword] do
      test "#{mode}: a hit whose row holds no text stays, with an empty one",
           %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, _z}} do
        old = insert_note!(user, vault, %{path: "old.md", title: "old"})
        point = insert_chunk!(user, old, Ecto.UUID.generate(), [])
        if unquote(mode) == :hybrid, do: embed_ok()
        Bypass.down(dense)
        kwsearch(kw, 200, %{"hits" => [[point, 9.0], [a, 5.0]]})

        {result, _log, ref} =
          with_degraded(fn ->
            Search.search(user, vault, "ferritin", mode: unquote(mode), diversity: 0)
          end)

        assert {:ok, [%{title: "old", text: ""}, %{title: "alpha", text: "ferritin alpha"}]} =
                 result

        refute_received {[:engram, :search, :failed], ^ref, _, _}
      end
    end

    test "keyword mode at the default diversity answers after ONE vector-store request",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, z}} do
      old = insert_note!(user, vault, %{path: "old.md", title: "old"})
      point = insert_chunk!(user, old, Ecto.UUID.generate(), [])
      dense_failing(dense, 503)
      kwsearch(kw, 200, %{"hits" => [[z, 9.0], [a, 5.0], [point, 1.0]]})

      {result, _log, ref} =
        with_degraded(fn -> Search.search(user, vault, "ferritin", mode: :keyword) end)

      assert {:ok, [%{title: "zulu"}, %{title: "alpha"}, %{title: "old"}]} = result
      # Keyword mode was asked for: nothing degraded.
      refute_received {[:engram, :search, :degraded], ^ref, _, _}
      assert_received {:dense_request, "/points"}
      refute_received {:dense_request, _}
    end

    test "vector mode has no keyword answer: it fails",
         %{dense: dense, user: user, vault: vault} do
      embed_ok()
      Bypass.down(dense)

      {result, _log, ref} =
        with_degraded(fn -> Search.search(user, vault, "ferritin", mode: :vector) end)

      assert {:error, %Req.TransportError{}} = result
      refute_received {[:engram, :search, :degraded], ^ref, _, _}
    end

    # A quoted search reads its hits' text before it asks for the vectors.
    for diversity <- [0, 0.3] do
      test "quoted keyword mode, diversity #{diversity}: ONE vector-store request",
           %{dense: dense, kw: kw, user: user, vault: vault, ids: {a, _m, z}} do
        old = insert_note!(user, vault, %{path: "old.md", title: "old"})
        point = insert_chunk!(user, old, Ecto.UUID.generate(), [])
        dense_failing(dense, 503)
        kwsearch(kw, 200, %{"hits" => [[z, 9.0], [a, 5.0], [point, 1.0]]})

        {result, _log, _ref} =
          with_degraded(fn ->
            Search.search(user, vault, ~s("ferritin"),
              mode: :keyword,
              diversity: unquote(diversity)
            )
          end)

        assert {:ok, [%{title: "zulu"}, %{title: "alpha"}, %{title: "old"}]} = result
        assert_received {:dense_request, "/points"}
        refute_received {:dense_request, _}
      end
    end

    test "MCP search_notes answers with the keyword hits",
         %{dense: dense, kw: kw, user: user, vault: vault, ids: {_a, _m, z}} do
      embed_ok()
      Bypass.down(dense)
      kwsearch(kw, 200, %{"hits" => [[z, 9.0]]})

      {result, _log, ref} =
        with_degraded(fn ->
          Engram.MCP.Handlers.handle("search_notes", user, vault, %{"query" => "ferritin"})
        end)

      assert {:ok, text, %{"results" => [_]}} = result
      assert text =~ "zulu"
      assert_degraded_once(ref, "transport_econnrefused")
    end
  end
end
