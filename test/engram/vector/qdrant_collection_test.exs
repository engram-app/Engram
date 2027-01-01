defmodule Engram.Vector.QdrantCollectionTest do
  use ExUnit.Case, async: true

  alias Engram.QdrantStub
  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant
  alias Engram.Vector.QdrantLayout

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    %{bypass: bypass}
  end

  describe "tenant layout by server version (Task 8.1)" do
    # The layout follows the server version only while the app manages the
    # collection layout (`:qdrant_reconcile_config`, off suite-wide).
    setup %{bypass: bypass} do
      ServiceConfig.put_override(:qdrant_reconcile_config, true)
      Bypass.stub(bypass, "PATCH", "/collections/c1", &Plug.Conn.send_resp(&1, 200, "{}"))
      :ok
    end

    defp create_on(bypass, version) do
      test_pid = self()
      QdrantStub.stub_missing(bypass, "c1")

      Bypass.stub(bypass, "GET", "/", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{version: version}))
      end)

      Bypass.expect_once(bypass, "PUT", "/collections/c1", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:create, Jason.decode!(body)})
        Plug.Conn.send_resp(conn, 200, "{}")
      end)

      Bypass.stub(bypass, "PUT", "/collections/c1/index", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        %{"field_name" => f, "field_schema" => s} = Jason.decode!(body)
        send(test_pid, {:index, f, s})
        Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
      end)

      Qdrant.ensure_collection("c1", 1024)
      assert_receive {:create, create}
      {create, collect_indexes(%{})}
    end

    defp collect_indexes(acc) do
      receive do
        {:index, f, s} -> collect_indexes(Map.put(acc, f, s))
      after
        50 -> acc
      end
    end

    test "1.19.2: per-tenant graph at create, tenant + on-disk index schemas",
         %{bypass: bypass} do
      {create, indexes} = create_on(bypass, "1.19.2")

      # Create never sets the graph; the reconcile moves it to m 0 once
      # legacy filters are off (`QdrantLayout.tenant_graph?/3`).
      refute Map.has_key?(create, "hnsw_config")
      assert create["optimizers_config"]["max_segment_size"] == 128_000
      assert indexes["u"] == %{"type" => "uuid", "is_tenant" => true, "on_disk" => true}
      assert indexes["vault_id"]["enable_hnsw"] == false
      refute Map.has_key?(indexes, "note_id")
    end

    test "QDRANT_REPLICATION_FACTOR adds the copies to a new collection, and nothing else",
         %{bypass: bypass} do
      {today, _} = create_on(bypass, "1.19.2")
      refute Map.has_key?(today, "replication_factor")

      two = Bypass.open()
      ServiceConfig.put_override(:qdrant_url, "http://localhost:#{two.port}")
      ServiceConfig.put_override(:qdrant_replication_factor, 2)
      Bypass.stub(two, "PATCH", "/collections/c1", &Plug.Conn.send_resp(&1, 200, "{}"))
      {create, _} = create_on(two, "1.19.2")
      assert create == Map.put(today, "replication_factor", 2)
    end

    # e2e/load/qdrant_pair.py (the two-server proof, no Elixir there) builds its
    # collection and its searches from this file, so it cannot drift from prod's.
    test "the two-server proof uses the layout and the search this app sends",
         %{bypass: bypass} do
      path = "test/support/fixtures/qdrant/prod_layout.json"

      for {key, value} <- [dense4_create: true, legacy_filter_fields: false],
          do: ServiceConfig.put_override(key, value)

      {create, indexes} = create_on(bypass, "1.19.2")

      search =
        Qdrant.search_body(List.duplicate(0.0, 1024),
          user_id: "11111111-1111-4111-8111-111111111111",
          using: "dense4_512",
          limit: 40
        )

      # What the first reconcile adds to the create body on Qdrant Cloud.
      reconcile =
        "1.19.2"
        |> Version.parse!()
        |> QdrantLayout.desired(nil, true, :cloud, true)
        |> Map.take(["hnsw_config", "strict_mode_config"])

      layout =
        %{
          create: create,
          indexes: indexes,
          reconcile: reconcile,
          search: Map.put(search, :query, [])
        }
        |> Jason.encode!()
        |> Jason.decode!()

      if System.get_env("UPDATE_QDRANT_LAYOUT"),
        do: File.write!(path, Jason.encode!(layout, pretty: true) <> "\n")

      assert path |> File.read!() |> Jason.decode!() == layout,
             "stale #{path}: run this test once with UPDATE_QDRANT_LAYOUT=1"
    end

    test "version unknown: a missing collection is not created (next boot retries)",
         %{bypass: bypass} do
      Bypass.stub(bypass, "GET", "/", &Plug.Conn.send_resp(&1, 503, "{}"))
      Bypass.stub(bypass, "GET", "/collections/c1", &Plug.Conn.send_resp(&1, 404, "{}"))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :qdrant_version_unknown} = Qdrant.ensure_collection("c1", 1024)
        end)

      assert log =~ "qdrant version unreadable"
    end

    test "version unknown: an existing collection is still verified", %{bypass: bypass} do
      Bypass.stub(bypass, "GET", "/", &Plug.Conn.send_resp(&1, 503, "{}"))

      Bypass.stub(bypass, "GET", "/collections/c1", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, existing_body(%{}))
      end)

      Bypass.stub(bypass, "PUT", "/collections/c1/index", fn conn ->
        Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
      end)

      # The post-verify reconcile's reads; not under test here.
      Bypass.stub(bypass, "GET", "/sys_metrics", &Plug.Conn.send_resp(&1, 404, ""))
      Bypass.stub(bypass, "GET", "/collections/c1/memory", &Plug.Conn.send_resp(&1, 404, ""))

      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Qdrant.ensure_collection("c1", 1024)
      end)
    end

    # Self-host compose pins 1.18.3: no tenant layout, legacy and v5 indexes
    # side by side (legacy filters default on), never `note_id`.
    test "1.18.2: no tenant layout, bare legacy schemas next to the v5 ones",
         %{bypass: bypass} do
      {create, indexes} = create_on(bypass, "1.18.2")

      refute Map.has_key?(create, "hnsw_config")
      assert create["optimizers_config"] == %{"max_optimization_threads" => 1}
      assert create["vectors"]["dense"]["datatype"] == "float16"
      assert indexes["user_id"] == "keyword"
      refute Map.has_key?(indexes, "fm_timestamp")
      assert indexes["u"] == %{"type" => "uuid", "on_disk" => true}
      refute Map.has_key?(indexes, "note_id")
    end
  end

  # All tenant-scoped filters target payload fields that Qdrant Cloud
  # strict-mode requires an index for. ensure_collection must create them
  # (idempotently) or every filtered op 400s on Cloud. See #626. Since R3a
  # the legacy set is the tenant and the path (the note belts); folder, tag,
  # type and date filters resolve in Postgres. `note_id` is gone: no read
  # path filters on it (v5, spec 3.3b). R3b: the path is gone too (the note
  # belts match by `n` alone).
  @indexed_fields ~w(user_id vault_id)
  @integer_indexed_fields []
  # The v5 short-key indexes, on disk, with their typed schemas.
  @v5_fields Engram.Vector.PayloadKeys.index_fields()
  @all_count length(@indexed_fields) + length(@integer_indexed_fields) + length(@v5_fields)

  # A named-shape collection_info body carrying the given payload_schema.
  defp existing_body(payload_schema) do
    Jason.encode!(%{
      result: %{
        config: %{
          params: %{
            vectors: %{"dense" => %{size: 1024, distance: "Cosine"}},
            sparse_vectors: %{"keyword" => %{modifier: "idf"}}
          }
        },
        payload_schema: payload_schema
      }
    })
  end

  # One read and no create: an unstubbed PUT of the collection fails the test.
  defp expect_existing(bypass, col, payload_schema) do
    Bypass.expect_once(bypass, "GET", "/collections/#{col}", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, existing_body(payload_schema))
    end)
  end

  defp schema_for(fields, type), do: Map.new(fields, &{&1, %{data_type: type}})

  # Stub the payload-index endpoint so tests asserting other behaviour don't
  # fail on the index PUTs ensure_collection now fires.
  defp stub_indexes(bypass, col) do
    Bypass.stub(bypass, "PUT", "/collections/#{col}/index", fn conn ->
      Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
    end)
  end

  test "creates a collection with named dense + keyword sparse(idf)", %{bypass: bypass} do
    stub_indexes(bypass, "c1")
    QdrantStub.stub_missing(bypass, "c1")

    Bypass.expect_once(bypass, "PUT", "/collections/c1", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      assert json["vectors"]["dense"]["size"] == 1024
      assert json["vectors"]["dense"]["distance"] == "Cosine"
      assert json["sparse_vectors"]["keyword"]["modifier"] == "idf"
      assert json["vectors"]["dense"]["datatype"] == "float16"
      Plug.Conn.send_resp(conn, 200, "{}")
    end)

    assert :ok = Qdrant.ensure_collection("c1", 1024)
  end

  test "creates a keyword payload index for every filtered field after create",
       %{bypass: bypass} do
    test_pid = self()
    QdrantStub.stub_missing(bypass, "c1")

    Bypass.expect_once(bypass, "PUT", "/collections/c1", fn conn ->
      Plug.Conn.send_resp(conn, 200, "{}")
    end)

    Bypass.expect(bypass, "PUT", "/collections/c1/index", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      send(test_pid, {:index, json["field_name"], json["field_schema"]})
      Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
    end)

    assert :ok = Qdrant.ensure_collection("c1", 1024)

    for field <- @indexed_fields do
      assert_receive {:index, ^field, "keyword"}
    end

    for field <- @integer_indexed_fields do
      assert_receive {:index, ^field, "integer"}
    end

    for {field, schema} <- @v5_fields do
      assert_receive {:index, ^field, ^schema}
    end

    refute_received {:index, "note_id", _}
  end

  # Each waited index create is a fsync'd round trip; nine in a row on a
  # fresh collection spent the 60s CI test budget on a busy disk (the #2064
  # stall). Index ops apply in order on each shard, so waiting on the LAST
  # one means all are built (checked on 1.19.2: 9 fields over 3000 points on
  # 2 shards, all indexed when the last create returned).
  test "only the last payload index create waits", %{bypass: bypass} do
    test_pid = self()
    QdrantStub.stub_missing(bypass, "c1")

    Bypass.expect_once(bypass, "PUT", "/collections/c1", fn conn ->
      Plug.Conn.send_resp(conn, 200, "{}")
    end)

    Bypass.expect(bypass, "PUT", "/collections/c1/index", fn conn ->
      send(test_pid, {:wait, URI.decode_query(conn.query_string)["wait"]})
      Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
    end)

    assert :ok = Qdrant.ensure_collection("c1", 1024)

    waits =
      for _ <- 1..@all_count do
        assert_receive {:wait, wait}
        wait
      end

    assert List.last(waits) == "true"
    assert Enum.all?(Enum.drop(waits, -1), &(&1 == "false"))
    refute_received {:wait, _}
  end

  test "does NOT re-create payload indexes an existing collection already has",
       %{bypass: bypass} do
    test_pid = self()

    expect_existing(
      bypass,
      "c1",
      schema_for(@indexed_fields, "keyword")
      |> Map.merge(schema_for(@integer_indexed_fields, "integer"))
      |> Map.merge(Map.new(@v5_fields, fn {f, s} -> {f, %{data_type: s["type"]}} end))
    )

    # If the steady-state path wrongly (re-)created indexes, this fires.
    Bypass.stub(bypass, "PUT", "/collections/c1/index", fn conn ->
      send(test_pid, :index_called)
      Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
    end)

    assert :ok = Qdrant.ensure_collection("c1", 1024)
    refute_receive :index_called
  end

  # Immutable chunk index R1: the note-id reader filters on `n`, and strict
  # mode 400s a filter on an unindexed key, so boot adds the `n` index to a
  # collection that has every other one BEFORE any reader can use it.
  test "an existing collection without the n index gets it, as a uuid index",
       %{bypass: bypass} do
    test_pid = self()
    v5_without_n = Enum.reject(@v5_fields, fn {f, _} -> f == "n" end)

    expect_existing(
      bypass,
      "c1",
      schema_for(@indexed_fields, "keyword")
      |> Map.merge(schema_for(@integer_indexed_fields, "integer"))
      |> Map.merge(Map.new(v5_without_n, fn {f, s} -> {f, %{data_type: s["type"]}} end))
    )

    Bypass.expect(bypass, "PUT", "/collections/c1/index", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      send(test_pid, {:index, json["field_name"], json["field_schema"]})
      Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
    end)

    assert :ok = Qdrant.ensure_collection("c1", 1024)
    assert_receive {:index, "n", %{"type" => "uuid", "on_disk" => true}}
    refute_received {:index, _, _}
  end

  # #1609: indexes were only created on a fresh collection, so any field added
  # to the list later never reached a collection that already existed. Prod
  # carried only these four, and strict mode 400s a filter on the rest.
  # LEGACY_FILTER_FIELDS=false (the v3 cluster): boot creates only the v5
  # indexes, and an existing legacy index is left alone, never deleted (a
  # DELETE would hit Bypass unstubbed and fail the test).
  test "legacy filters off: boot creates no legacy index and deletes none", %{bypass: bypass} do
    ServiceConfig.put_override(:legacy_filter_fields, false)
    test_pid = self()

    expect_existing(bypass, "c1", schema_for(~w(user_id vault_id), "keyword"))

    Bypass.expect(bypass, "PUT", "/collections/c1/index", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:index, Jason.decode!(body)["field_name"]})
      Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
    end)

    assert :ok = Qdrant.ensure_collection("c1", 1024)

    for {field, _} <- @v5_fields, do: assert_receive({:index, ^field})

    for field <- @indexed_fields ++ @integer_indexed_fields ++ ["note_id"] do
      refute_received {:index, ^field}
    end
  end

  test "creates the payload indexes an existing collection is missing", %{bypass: bypass} do
    test_pid = self()
    present = ~w(user_id vault_id)

    expect_existing(bypass, "c1", schema_for(present, "keyword"))

    Bypass.expect(bypass, "PUT", "/collections/c1/index", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = Jason.decode!(body)
      send(test_pid, {:index, json["field_name"], json["field_schema"]})
      Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
    end)

    assert :ok = Qdrant.ensure_collection("c1", 1024)

    for field <- @indexed_fields -- present do
      assert_receive {:index, ^field, "keyword"}
    end

    for field <- @integer_indexed_fields do
      assert_receive {:index, ^field, "integer"}
    end

    for field <- present do
      refute_received {:index, ^field, _}
    end
  end

  test "an existing collection with no payload_schema gets every index", %{bypass: bypass} do
    test_pid = self()

    expect_existing(bypass, "c1", nil)

    Bypass.expect(bypass, "PUT", "/collections/c1/index", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:index, Jason.decode!(body)["field_name"]})
      Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
    end)

    assert :ok = Qdrant.ensure_collection("c1", 1024)

    for field <- @indexed_fields ++ @integer_indexed_fields ++ Enum.map(@v5_fields, &elem(&1, 0)) do
      assert_receive {:index, ^field}
    end
  end

  test "a failed index create on an existing collection is returned, not swallowed",
       %{bypass: bypass} do
    expect_existing(bypass, "c1", schema_for(~w(user_id vault_id), "keyword"))

    Bypass.expect_once(bypass, "PUT", "/collections/c1/index", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(500, ~s({"status":{"error":"boom"}}))
    end)

    assert {:error, {500, _}} = Qdrant.ensure_collection("c1", 1024)
  end

  # R3b: an index no reader filters on any more costs RAM and disk on every
  # point. Boot drops the retired ones an existing collection still has, once
  # per field, and a collection without them gets no DELETE at all.
  describe "retired payload indexes (R3b)" do
    @desired Map.new(@indexed_fields, &{&1, %{data_type: "keyword"}})
             |> Map.merge(Map.new(@v5_fields, fn {f, s} -> {f, %{data_type: s["type"]}} end))

    defp stub_drops(bypass, status) do
      test_pid = self()

      Bypass.stub(bypass, "DELETE", "/collections/c1/index/:field", fn conn ->
        send(test_pid, {:drop, conn.request_path |> Path.basename() |> URI.decode()})
        Plug.Conn.send_resp(conn, status, ~s({"status":"ok"}))
      end)
    end

    test "an existing collection's retired indexes are dropped, then nothing the next time",
         %{bypass: bypass} do
      stub_indexes(bypass, "c1")
      stub_drops(bypass, 200)
      retired = ~w(p path_hmac note_id f fa[].k)

      expect_existing(bypass, "c1", Map.merge(@desired, schema_for(retired, "keyword")))
      assert :ok = Qdrant.ensure_collection("c1", 1024)
      for field <- retired, do: assert_receive({:drop, ^field})
      refute_received {:drop, _}

      # The next boot reads a schema without them: no DELETE.
      expect_existing(bypass, "c1", @desired)
      assert :ok = Qdrant.ensure_collection("c1", 1024)
      refute_receive {:drop, _}
    end

    test "a desired or unknown index is never dropped", %{bypass: bypass} do
      stub_indexes(bypass, "c1")
      stub_drops(bypass, 200)

      expect_existing(bypass, "c1", Map.merge(@desired, schema_for(~w(operator_x), "keyword")))
      assert :ok = Qdrant.ensure_collection("c1", 1024)
      refute_receive {:drop, _}
    end

    test "a drop a peer node already made (404) is done, not logged", %{bypass: bypass} do
      stub_indexes(bypass, "c1")
      stub_drops(bypass, 404)

      expect_existing(bypass, "c1", Map.merge(@desired, schema_for(~w(fa[].k), "keyword")))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Qdrant.ensure_collection("c1", 1024)
        end)

      assert_receive {:drop, "fa[].k"}
      refute log =~ "qdrant_retired_index_drop_failed"
    end

    test "a failed drop is logged and does not fail the boot", %{bypass: bypass} do
      stub_indexes(bypass, "c1")
      stub_drops(bypass, 500)

      expect_existing(bypass, "c1", Map.merge(@desired, schema_for(~w(p), "keyword")))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Qdrant.ensure_collection("c1", 1024)
        end)

      assert_receive {:drop, "p"}
      assert log =~ "qdrant_retired_index_drop_failed"
    end
  end

  # Another node created it between the read (404) and the create (409). The
  # shape is verified, never accepted blindly: a legacy single-unnamed-vector
  # collection would 400 every named-vector upsert/search silently.
  defp lose_create_race(bypass, body) do
    reads = :counters.new(1, [])

    Bypass.expect(bypass, "GET", "/collections/c1", fn conn ->
      :counters.add(reads, 1, 1)

      if :counters.get(reads, 1) == 1 do
        QdrantStub.missing(conn)
      else
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, body)
      end
    end)

    Bypass.expect_once(bypass, "PUT", "/collections/c1", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(409, ~s({"status":{"error":"already exists"}}))
    end)
  end

  defp params_body(params),
    do: Jason.encode!(%{result: %{config: %{params: params}}})

  test "409 + named-shape GET → :ok (collection shape is compatible)", %{bypass: bypass} do
    stub_indexes(bypass, "c1")
    lose_create_race(bypass, existing_body(%{}))

    assert :ok = Qdrant.ensure_collection("c1", 1024)
  end

  # The keyword vector can be dropped once kwsearch serves keyword reads
  # (docs/context/qdrant-keyword-vector-drop.md). Without the feed (self-host)
  # nothing else holds the keyword data, so a collection without it is still
  # refused.
  test "a dense-only collection: accepted while the kwsearch feed is on, refused without it",
       %{bypass: bypass} do
    stub_indexes(bypass, "c1")

    for sparse <- [%{}, nil] do
      body =
        params_body(%{
          vectors: %{"dense" => %{size: 1024, distance: "Cosine"}},
          sparse_vectors: sparse
        })

      Bypass.expect(bypass, "GET", "/collections/c1", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, body)
      end)

      ServiceConfig.put_override(:keyword_feed, true)
      assert :ok = Qdrant.ensure_collection("c1", 1024)

      ServiceConfig.put_override(:keyword_feed, false)

      assert {:error, {:incompatible_collection_schema, "c1"}} =
               Qdrant.ensure_collection("c1", 1024)
    end
  end

  test "409 + legacy-shape GET → {:error, :incompatible_collection_schema}", %{bypass: bypass} do
    # Legacy: single unnamed-vector shape — top-level "size"/"distance" keys
    # inside "vectors", no "dense" sub-key, no "sparse_vectors".
    lose_create_race(bypass, params_body(%{vectors: %{"size" => 1024, "distance" => "Cosine"}}))

    assert {:error, {:incompatible_collection_schema, "c1"}} =
             Qdrant.ensure_collection("c1", 1024)
  end

  # One of two servers down: a create gets no majority, and a queued one can
  # disturb later reads. So none is sent unless the read says it is missing.
  describe "read before create" do
    setup %{bypass: bypass} do
      stub_indexes(bypass, "c1")
      puts = :counters.new(1, [])

      Bypass.stub(bypass, "PUT", "/collections/c1", fn conn ->
        :counters.add(puts, 1, 1)
        Plug.Conn.send_resp(conn, 500, ~s({"status":{"error":"leader is not established"}}))
      end)

      %{puts: puts}
    end

    test "an existing collection gets one read and no create", %{bypass: bypass, puts: puts} do
      Bypass.expect_once(bypass, "GET", "/collections/c1", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, existing_body(%{}))
      end)

      assert :ok = Qdrant.ensure_collection("c1", 1024)
      assert :counters.get(puts, 1) == 0
    end

    test "a missing collection is created", %{bypass: bypass} do
      QdrantStub.stub_missing(bypass, "c1")

      Bypass.expect_once(bypass, "PUT", "/collections/c1", fn conn ->
        Plug.Conn.send_resp(conn, 200, "{}")
      end)

      assert :ok = Qdrant.ensure_collection("c1", 1024)
    end

    test "a failed create of a missing collection is its error", %{bypass: bypass} do
      QdrantStub.stub_missing(bypass, "c1")
      assert {:error, {500, _}} = Qdrant.ensure_collection("c1", 1024)
    end

    test "a failed read is an error, and nothing is created", %{bypass: bypass, puts: puts} do
      Bypass.stub(bypass, "GET", "/collections/c1", &Plug.Conn.send_resp(&1, 503, "{}"))

      assert {:error, {503, _}} = Qdrant.ensure_collection("c1", 1024)
      assert :counters.get(puts, 1) == 0
    end

    test "no connection is an error" do
      down = Bypass.open()
      ServiceConfig.put_override(:qdrant_url, "http://localhost:#{down.port}")
      Bypass.down(down)

      assert {:error, %Req.TransportError{}} = Qdrant.ensure_collection("c1", 1024)
    end

    test "a refused read is an error, and nothing is created", %{bypass: bypass, puts: puts} do
      for status <- [401, 403] do
        Bypass.stub(bypass, "GET", "/collections/c1", &Plug.Conn.send_resp(&1, status, "{}"))

        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {^status, _}} = Qdrant.ensure_collection("c1", 1024)
        end)
      end

      assert :counters.get(puts, 1) == 0
    end
  end
end
