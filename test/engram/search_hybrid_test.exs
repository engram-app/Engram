defmodule Engram.SearchHybridTest do
  use Engram.DataCase, async: true

  import Mox
  import Ecto.Query
  import Engram.Fixtures, only: [insert_chunk!: 4, insert_note!: 3, sorted_point_ids: 1]

  alias Engram.Crypto.DekCache
  alias Engram.QdrantStub
  alias Engram.Search
  alias Engram.ServiceConfig

  setup :verify_on_exit!

  setup do
    bypass = Bypass.open()
    Engram.QdrantStub.stub_retrieve(bypass)
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

    # The search path's prod budget is 5s (`:qdrant_search_timeout`), tuned for
    # a real network. These tests assert query SHAPE, and a localhost Bypass
    # round trip can pass 5s through pure scheduler starvation on a loaded box
    # — surfacing as `%Req.TransportError{reason: :timeout}`, which reads like
    # a query-construction bug.
    ServiceConfig.put_override(:qdrant_search_timeout, 30_000)
    # Equal leg weights: this file pins fusion mechanics (ties, fuse-once,
    # scope); the tuned weights are covered in search/fusion_test.exs.
    ServiceConfig.put_override(:fusion_keyword_weight_pct, 100)
    ServiceConfig.put_override(:fusion_exact_keyword_weight_pct, 100)
    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    vault = insert(:vault, user: user)
    %{bypass: bypass, user: user, vault: vault}
  end

  test "mode: :hybrid sends a fused dense+keyword query and returns results",
       %{bypass: bypass, user: user, vault: vault} do
    Engram.MockEmbedder
    |> expect(:embed_texts, fn ["paddle_api_key"], _opts -> {:ok, [[0.1, 0.2, 0.3]]} end)

    point = hit_point(user, vault, "Ops", Ecto.UUID.generate(), 0.0163, "PADDLE_API_KEY rotation")
    fused = %{"result" => %{"points" => [point]}}

    Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query/batch", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      assert Enum.map(json["searches"], & &1["using"]) == ["dense", "keyword"]
      assert length(json["searches"]) == 2

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(QdrantStub.batch(conn, fused)))
    end)

    assert {:ok, [hit]} = Search.search(user, vault, "paddle_api_key", mode: :hybrid)
    assert hit.text == "PADDLE_API_KEY rotation"
    assert hit.score == QdrantStub.rrf(0)
  end

  # Prod 2026-11-17: Qdrant answered a hybrid batch 500 at its 4 s server
  # timeout. That must reach the caller as an error and count as a Qdrant
  # error, never as an empty page.
  describe "a failed hybrid query is an error, never an empty page" do
    setup do
      test = self()
      handler = "qdrant-stop-#{inspect(test)}"

      :telemetry.attach(
        handler,
        [:engram, :qdrant, :request, :stop],
        fn _e, _m, meta, pid -> if self() == pid, do: send(pid, {:qdrant_stop, meta}) end,
        test
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      Engram.MockEmbedder
      |> stub(:embed_texts, fn _texts, _opts -> {:ok, [[0.1, 0.2, 0.3]]} end)

      :ok
    end

    test "a Qdrant 500 (server timeout)", %{bypass: bypass, user: user, vault: vault} do
      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(500, ~s({"status":{"error":"Timeout error: Search timed out"}}))
        end
      )

      assert {:error, {500, _}} = Search.search(user, vault, "iron", mode: :hybrid)
      assert_receive {:qdrant_stop, %{op: :hybrid_search, status: :error}}
    end

    test "a client-side receive timeout", %{user: user, vault: vault} do
      # A Qdrant that accepts the request and never answers.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      acceptor =
        spawn(fn ->
          {:ok, _sock} = :gen_tcp.accept(listen)
          Process.sleep(:infinity)
        end)

      :ok = :gen_tcp.controlling_process(listen, acceptor)
      on_exit(fn -> Process.exit(acceptor, :kill) end)

      ServiceConfig.put_override(:qdrant_url, "http://127.0.0.1:#{port}")
      ServiceConfig.put_override(:qdrant_search_timeout, 100)

      assert {:error, %Req.TransportError{reason: :timeout}} =
               Search.search(user, vault, "iron", mode: :hybrid)

      assert_receive {:qdrant_stop, %{op: :hybrid_search, status: :error}}
    end
  end

  # A point on its own note `<name>.md`: the chunk row holds the text, the
  # note row the title.
  defp hit_point(user, vault, name, id, score, text \\ nil) do
    note = insert_note!(user, vault, %{path: "#{name}.md", title: name})
    insert_chunk!(user, note, id, text: text || "text #{name}")
    %{"id" => id, "score" => score}
  end

  # End to end through Search: a point in BOTH legs is returned once with the
  # summed score, and a cross-leg tie (dense rank 1 vs keyword rank 1) breaks
  # by id, never by the keyword leg's larger raw BM25 score.
  test "a point in both legs fuses once; a cross-leg rank tie breaks by id",
       %{bypass: bypass, user: user, vault: vault} do
    Engram.MockEmbedder
    |> expect(:embed_texts, fn ["iron"], _opts -> {:ok, [[0.1, 0.2, 0.3]]} end)

    # Ids ordered as the names: the tie breaks on the id.
    [aa, mm, zz] = sorted_point_ids(3)

    both_dense = hit_point(user, vault, "mm-both", mm, 0.9)
    dense = [both_dense, hit_point(user, vault, "aa-dense", aa, 0.8)]
    keyword = [%{both_dense | "score" => 12.0}, hit_point(user, vault, "zz-kw", zz, 9.0)]

    Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query/batch", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(QdrantStub.batch(conn, %{"result" => dense}, keyword))
      )
    end)

    assert {:ok, results} = Search.search(user, vault, "iron", mode: :hybrid, diversity: 0)
    assert Enum.map(results, & &1.title) == ["mm-both", "aa-dense", "zz-kw"]
    assert hd(results).score == QdrantStub.rrf(0) * 2

    # The text is in Postgres and MMR is off: no retrieve at all.
    assert QdrantStub.last_retrieve(bypass) == nil
  end

  # The default is what MCP's `suggest_folder` and note auto-placement get,
  # since they pass no mode. Dense-only there missed every note indexed
  # sparse-only (an owner whose embed budget ran out), so it is hybrid.
  test "internal default mode is :hybrid (dense + keyword legs)",
       %{bypass: bypass, user: user, vault: vault} do
    Engram.MockEmbedder
    |> expect(:embed_texts, fn ["x"], _opts -> {:ok, [[0.1, 0.2, 0.3]]} end)

    Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query/batch", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      assert Enum.map(json["searches"], & &1["using"]) |> Enum.sort() == ["dense", "keyword"]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result":[{"points":[]},{"points":[]}]}))
    end)

    assert {:ok, []} = Search.search(user, vault, "x")
  end

  test "mode: :vector is a single-leg dense query",
       %{bypass: bypass, user: user, vault: vault} do
    Engram.MockEmbedder
    |> expect(:embed_texts, fn ["x"], _opts -> {:ok, [[0.1, 0.2, 0.3]]} end)

    Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      assert json["using"] == "dense"
      refute Map.has_key?(json, "prefetch")

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result":[]}))
    end)

    assert {:ok, []} = Search.search(user, vault, "x", mode: :vector)
  end

  describe "the daily embed ceiling (Engram.EmbedCeiling)" do
    setup %{user: user} do
      insert(:subscription, user: user, tier: "pro", status: "active")
      :ok
    end

    defp expect_keyword_only(bypass, user, vault) do
      point = hit_point(user, vault, "Ops", Ecto.UUID.generate(), 0.85, "paddle_api_key rotation")

      Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body)["using"] == "keyword"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{"result" => %{"points" => [point]}}))
      end)
    end

    # Fails without the ceiling: hybrid embedded the query (one embed_texts
    # call, refused by the 0-call expectation) and sent a fused batch.
    for mode <- [:hybrid, :vector] do
      test "a #{mode} search over the ceiling runs keyword-only, with no query embed",
           %{bypass: bypass, user: user, vault: vault} do
        {:ok, _} = Engram.UsageMeters.day_take(user.id, 20_000_000, 20_000_000)
        Mox.expect(Engram.MockEmbedder, :embed_texts, 0, fn _, _ -> {:ok, []} end)
        expect_keyword_only(bypass, user, vault)

        handler = "ceiling-search-#{System.unique_integer()}"
        test_pid = self()

        :telemetry.attach(
          handler,
          [:engram, :embed, :ceiling_search],
          fn _, _, _, _ -> send(test_pid, :ceiling_search) end,
          nil
        )

        on_exit(fn -> :telemetry.detach(handler) end)

        assert {:ok, [hit]} =
                 Search.search(user, vault, "paddle_api_key", mode: unquote(mode))

        assert hit.text == "paddle_api_key rotation"
        assert_received :ceiling_search
      end
    end

    # Over the ceiling a :vector search reads the keyword store only, so its
    # failure must not be logged as a dense-store failure.
    test "a failed over-ceiling search names the keyword store",
         %{bypass: bypass, user: user, vault: vault} do
      {:ok, _} = Engram.UsageMeters.day_take(user.id, 20_000_000, 20_000_000)
      Mox.expect(Engram.MockEmbedder, :embed_texts, 0, fn _, _ -> {:ok, []} end)

      Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(500, ~s({"status":{"error":"boom"}}))
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {500, _}} = Search.search(user, vault, "paddle", mode: :vector)
        end)

      assert log =~ "search failed"
      assert log =~ "store=sparse"
      refute log =~ "store=dense"
    end

    test "under the ceiling, hybrid still embeds the query",
         %{bypass: bypass, user: user, vault: vault} do
      {:ok, _} = Engram.UsageMeters.day_take(user.id, 19_000_000, 20_000_000)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn ["paddle_api_key"], _opts -> {:ok, [[0.1, 0.2, 0.3]]} end)

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(QdrantStub.batch(conn, %{"result" => %{"points" => []}}))
          )
        end
      )

      assert {:ok, []} = Search.search(user, vault, "paddle_api_key", mode: :hybrid)
    end
  end

  test "mode: :keyword routes to a sparse-only query and returns results",
       %{bypass: bypass, user: user, vault: vault} do
    # Keyword mode must NOT call the embedder at all.
    Mox.expect(Engram.MockEmbedder, :embed_texts, 0, fn _, _ -> {:ok, []} end)

    point = hit_point(user, vault, "Ops", Ecto.UUID.generate(), 0.85, "paddle_api_key rotation")
    sparse_result = %{"result" => %{"points" => [point]}}

    Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      # Sparse-only: uses "keyword" named vector, no prefetch
      assert json["using"] == "keyword"
      refute Map.has_key?(json, "prefetch")

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(sparse_result))
    end)

    assert {:ok, [hit]} = Search.search(user, vault, "paddle_api_key", mode: :keyword)
    assert hit.text == "paddle_api_key rotation"
    assert_in_delta hit.score, 0.85, 1.0e-6
  end

  test "mode: :hybrid with no-DEK user degrades to a dense-only query",
       %{bypass: bypass, user: user, vault: vault} do
    # Null the DEK so sparse_query/2 returns :no_vault. Must:
    # 1. Invalidate the DekCache (process-level cache bypasses DB)
    # 2. Reload the user struct (get_dek pattern-matches on encrypted_dek field;
    #    the in-memory struct still carries the old value until reloaded)
    Engram.Repo.update_all(
      from(u in Engram.Accounts.User, where: u.id == ^user.id),
      [set: [encrypted_dek: nil]],
      skip_tenant_check: true
    )

    DekCache.invalidate(user.id)
    nodek_user = Engram.Accounts.get_user!(user.id)

    # Embedding still runs in hybrid mode — the embed-then-degrade path.
    Engram.MockEmbedder
    |> expect(:embed_texts, fn ["search term"], _opts -> {:ok, [[0.1, 0.2, 0.3]]} end)

    Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      # Dense-only fallback: using "dense", no prefetch
      assert json["using"] == "dense"
      refute Map.has_key?(json, "prefetch")

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": []}))
    end)

    assert {:ok, []} = Search.search(nodek_user, vault, "search term", mode: :hybrid)
  end

  test "mode: :hybrid with empty/stopword-only query degrades to dense-only",
       %{bypass: bypass, user: user, vault: vault} do
    # "!!!" tokenizes to zero tokens → encode_query returns %{indices: [], values: []}
    # sparse_query/2 (after Fix 1) treats that as :no_vault → hybrid degrades to dense.
    Engram.MockEmbedder
    |> expect(:embed_texts, fn ["!!!"], _opts -> {:ok, [[0.5, 0.6, 0.7]]} end)

    Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      # Degraded to dense-only: using "dense", no prefetch
      assert json["using"] == "dense"
      refute Map.has_key?(json, "prefetch")

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": []}))
    end)

    assert {:ok, []} = Search.search(user, vault, "!!!", mode: :hybrid)
  end
end
