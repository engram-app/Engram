defmodule Engram.Vector.QdrantKeyRolesTest do
  @moduledoc """
  Which API key each kind of call sends (#2148), against a fake server that
  refuses the way Qdrant 1.19 does: the points key may read the collection and
  read and write its points, and gets 403 for anything else.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant

  @info "test/support/fixtures/qdrant/collection_info_prod_2026_10_18.json"
        |> File.read!()
        |> Jason.decode!()
        |> Map.merge(%{"status" => "green", "optimizer_status" => "ok"})

  @col "engram_notes"
  @version "1.19.2"

  setup do
    bypass = Bypass.open()
    url = "http://localhost:#{bypass.port}"
    ServiceConfig.put_override(:qdrant_url, url)
    ServiceConfig.put_override(:qdrant_retry, false)
    on_exit(fn -> Engram.Cache.evict_local(:qdrant_pressure, url) end)

    {:ok, info} = Agent.start_link(fn -> @info end)
    test_pid = self()

    Bypass.expect(bypass, fn conn ->
      key = conn |> Plug.Conn.get_req_header("api-key") |> List.first()
      send(test_pid, {:call, conn.method, conn.request_path, key})

      {status, body} =
        cond do
          key == "wrong-key" -> {403, %{status: %{error: "Forbidden"}}}
          key == "points" and not points_call?(conn) -> {403, %{status: %{error: "Forbidden"}}}
          true -> answer(conn, Agent.get(info, & &1))
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(body))
    end)

    %{info: info}
  end

  defp points_call?(%{method: "GET", request_path: "/"}), do: true

  defp points_call?(%{method: method, request_path: "/collections/" <> rest}),
    do: method == "GET" or rest =~ "/points" or rest =~ "/facet"

  defp points_call?(_conn), do: false

  defp answer(%{method: "GET", request_path: "/"}, _info), do: {200, %{version: @version}}

  defp answer(%{method: "GET", request_path: "/collections/" <> @col}, :missing),
    do: {404, %{status: %{error: "doesn't exist"}}}

  defp answer(%{method: "GET", request_path: "/collections/" <> @col}, info),
    do: {200, %{result: info}}

  defp answer(%{method: "PUT", request_path: "/collections/" <> @col}, _info),
    do: {409, %{status: %{error: "already exists"}}}

  defp answer(%{request_path: path}, _info) do
    cond do
      path =~ "/points/scroll" -> {200, %{result: %{points: [], next_page_offset: nil}}}
      path =~ "/points/count" -> {200, %{result: %{count: 0}}}
      path =~ "/points/query" -> {200, %{result: %{points: []}}}
      path =~ "/points" -> {200, %{result: %{status: "completed"}}}
      true -> {200, %{result: true}}
    end
  end

  defp keys(points, manage, shared) do
    ServiceConfig.put_override(:qdrant_api_key_points, points)
    ServiceConfig.put_override(:qdrant_api_key_manage, manage)
    ServiceConfig.put_override(:qdrant_api_key, shared)
  end

  # Every `{method, path, key}` the server got since the last call.
  defp calls do
    receive do
      {:call, method, path, key} -> [{method, path, key} | calls()]
    after
      0 -> []
    end
  end

  defp points_calls do
    _ = Qdrant.search(@col, [0.1], user_id: "1", limit: 1)
    {:ok, _} = Qdrant.collection_info(@col)
    {:ok, _} = Qdrant.count(@col, %{})
    _ = Qdrant.scroll(@col, filter: %{}, limit: 1)
    :ok = Qdrant.delete_points(@col, ["4d3bb0f2-4c0c-4b5f-a8f0-6d6f4a1f0a11"])
    :ok = Qdrant.delete_payload_keys(@col, ["folder"])
    %Version{} = Qdrant.server_version()
    calls()
  end

  defp manage_calls do
    _ = Qdrant.quotas()
    _ = Qdrant.read_pressure({:error, :skipped}, nil)

    _ =
      Qdrant.drop_retired_indexes(
        @col,
        MapSet.new(Engram.Vector.PayloadKeys.retired_index_fields())
      )

    _ = Qdrant.delete_collection(@col)
    # Each reads the collection first, with the points key.
    _ = Qdrant.drop_keyword_vector(@col, Version.parse!(@version))
    ServiceConfig.put_override(:qdrant_reconcile_config, true)
    _ = Qdrant.reconcile_config(@col)
    for {method, path, key} <- calls(), not points_path?(method, path), do: {method, path, key}
  end

  defp points_path?(method, path), do: points_call?(%{method: method, request_path: path})

  defp used(calls), do: calls |> Enum.map(&elem(&1, 2)) |> Enum.uniq()

  describe "which key a call sends" do
    test "reads and point writes send the points key" do
      keys("points", "manage", "shared")
      calls = points_calls()

      assert used(calls) == ["points"]
      assert {"POST", "/collections/#{@col}/points/query", "points"} in calls
      assert {"POST", "/collections/#{@col}/points/delete", "points"} in calls
    end

    test "collection changes and server-wide reads send the manage key" do
      keys("points", "manage", "shared")
      ServiceConfig.put_override(:qdrant_memory_limit_bytes, 1_000_000)
      calls = manage_calls()

      assert used(calls) == ["manage"]
      seen = MapSet.new(calls, fn {method, path, _} -> {method, path} end)

      for call <- [
            {"GET", "/quotas"},
            {"GET", "/metrics"},
            {"GET", "/sys_metrics"},
            {"DELETE", "/collections/#{@col}"},
            {"DELETE", "/collections/#{@col}/vectors/keyword"},
            {"PATCH", "/collections/#{@col}"}
          ],
          do: assert(call in seen, "no #{inspect(call)}")

      assert Enum.any?(seen, fn {method, path} -> method == "DELETE" and path =~ "/index/" end)
    end

    test "a create of the collection and of a payload index send the manage key", %{info: info} do
      keys("points", "manage", nil)
      Agent.update(info, &Map.put(&1, "payload_schema", %{}))

      assert :ok = Qdrant.ensure_collection(@col, 1024)

      puts = for {"PUT", path, key} <- calls(), do: {path, key}
      assert {"/collections/#{@col}", "manage"} in puts
      assert {"/collections/#{@col}/index", "manage"} in puts
      assert puts |> Enum.map(&elem(&1, 1)) |> Enum.uniq() == ["manage"]
    end

    test "with neither set every call sends QDRANT_API_KEY" do
      keys(nil, nil, "shared")
      assert used(points_calls()) == ["shared"]
      assert used(manage_calls()) == ["shared"]
      assert Qdrant.manage?()
    end

    test "with no key at all no call sends the header" do
      keys(nil, nil, nil)
      assert used(points_calls()) == [nil]
      assert used(manage_calls()) == [nil]
      assert Qdrant.manage?()
    end

    test "each one alone falls back to QDRANT_API_KEY for the other" do
      keys("points", nil, "shared")
      assert used(points_calls()) == ["points"]
      assert used(manage_calls()) == ["shared"]

      keys(nil, "manage", "shared")
      assert used(points_calls()) == ["shared"]
      assert used(manage_calls()) == ["manage"]
    end
  end

  describe "a node with no manage key" do
    setup do
      keys("points", nil, nil)
      refute Qdrant.manage?()
      :ok
    end

    test "the collection is checked and nothing is changed", %{info: info} do
      complete_indexes(info)
      assert :ok = Qdrant.ensure_collection(@col, 1024)
      calls = calls()
      assert {"GET", "/collections/#{@col}", "points"} in calls
      assert Enum.all?(calls, fn {method, _, _} -> method == "GET" end)
    end

    test "missing payload indexes are logged, and indexing goes on", %{info: info} do
      Agent.update(info, &Map.put(&1, "payload_schema", %{}))

      log = capture_log(fn -> assert :ok = Qdrant.ensure_collection(@col, 1024) end)

      assert log =~ "qdrant payload indexes missing"
      refute Enum.any?(calls(), fn {method, _, _} -> method == "PUT" end)
    end

    test "a collection of the wrong shape is still an error", %{info: info} do
      Agent.update(info, &put_in(&1, ["config", "params", "vectors"], %{}))

      assert {:error, {:incompatible_collection_schema, @col}} =
               Qdrant.ensure_collection(@col, 1024)
    end

    test "the server-wide pages are not asked for" do
      ServiceConfig.put_override(:qdrant_memory_limit_bytes, 1_000_000)

      log =
        capture_log(fn ->
          assert %{disk: nil, heap: nil} = Qdrant.read_pressure({:error, :skipped}, nil)
        end)

      refute log =~ "qdrant refused"
      assert Enum.all?(calls(), fn {_, path, _} -> path not in ["/metrics", "/sys_metrics"] end)
      # One request, so the fake server was used.
      assert %Version{} = Qdrant.server_version()
    end
  end

  describe "a refused key" do
    test "a refused manage key is logged, and indexing goes on", %{info: info} do
      complete_indexes(info)
      keys("points", "wrong-key", nil)

      log = capture_log(fn -> assert :ok = Qdrant.ensure_collection(@col, 1024) end)

      assert log =~ "qdrant refused the API key: call=ensure_collection status=403"
      # The key's value never reaches the log.
      refute log =~ "wrong-key"
    end

    test "one refused key for everything is still an error" do
      keys(nil, nil, "wrong-key")

      log =
        capture_log(fn ->
          assert {:error, {403, _}} = Qdrant.ensure_collection(@col, 1024)
        end)

      assert log =~ "call=ensure_collection status=403"
    end

    test "a refused points key fails the collection check" do
      for manage <- ["manage", nil] do
        keys("wrong-key", manage, nil)
        capture_log(fn -> assert {:error, {403, _}} = Qdrant.ensure_collection(@col, 1024) end)
      end
    end

    test "a missing collection fails the check without a usable manage key", %{info: info} do
      Agent.update(info, fn _ -> :missing end)

      for manage <- ["wrong-key", nil] do
        keys("points", manage, nil)
        capture_log(fn -> assert {:error, {404, _}} = Qdrant.ensure_collection(@col, 1024) end)
      end
    end

    test "a refused scroll and facet are logged" do
      keys("wrong-key", "manage", nil)

      log =
        capture_log(fn ->
          assert {:error, {:qdrant_scroll, 403, _}} = Qdrant.scroll(@col, filter: %{}, limit: 1)
          assert {:error, {:qdrant_facet, 403, _}} = Qdrant.facet_values(@col, "u")
        end)

      assert log =~ "call=scroll status=403"
      assert log =~ "call=facet status=403"
    end

    test "a refused points key is logged for a search and a server page" do
      keys("wrong-key", "wrong-key", nil)

      log =
        capture_log(fn ->
          assert {:error, {403, _}} = Qdrant.search(@col, [0.1], user_id: "1", limit: 1)
          _ = Qdrant.read_pressure({:error, :skipped}, nil)
        end)

      assert log =~ "call=search status=403"
      assert log =~ "call=/sys_metrics status=403"
    end
  end

  defp complete_indexes(info) do
    fields =
      for {field, _} <-
            Engram.Vector.QdrantLayout.payload_indexes(nil, Qdrant.legacy_filter_fields?()),
          into: %{},
          do: {field, %{"data_type" => "keyword"}}

    Agent.update(info, &Map.put(&1, "payload_schema", fields))
  end
end
