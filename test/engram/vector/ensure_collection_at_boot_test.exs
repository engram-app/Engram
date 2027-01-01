defmodule Engram.Vector.EnsureCollectionAtBootTest do
  # The collection's payload indexes are ensured at boot rather than on the
  # first index: an upgrade that adds an index (a dry run never indexes) must
  # not leave search and the reconcile 400ing on the new keys under strict
  # mode. A Qdrant outage at boot is
  # logged and retried, never a crashed app.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Engram.Vector.EnsureCollectionAtBoot

  @collection_info "test/support/fixtures/qdrant/collection_info_prod_2026_10_18.json"

  setup do
    bypass = Bypass.open()
    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

    test_pid = self()

    Bypass.stub(bypass, "PUT", "/collections/:col/index", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:index, Jason.decode!(body)["field_name"]})
      Plug.Conn.send_resp(conn, 200, ~s({"status":"ok"}))
    end)

    %{bypass: bypass}
  end

  test "creates the v5 payload indexes at boot, then stops", %{bypass: bypass} do
    Engram.QdrantStub.stub_missing(bypass)

    Bypass.stub(bypass, "PUT", "/collections/:col", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    pid = start_supervised!({EnsureCollectionAtBoot, retry_ms: 10})
    ref = Process.monitor(pid)

    assert_receive {:index, "u"}
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
  end

  test "a Qdrant outage at boot is logged and retried, not a crash", %{bypass: bypass} do
    {:ok, reads} = Agent.start_link(fn -> 0 end)

    Bypass.stub(bypass, "GET", "/collections/:col", fn conn ->
      if Agent.get_and_update(reads, &{&1 + 1, &1 + 1}) == 1,
        do: Plug.Conn.send_resp(conn, 503, "{}"),
        else: Engram.QdrantStub.missing(conn)
    end)

    # Once: nothing was created while the read failed.
    Bypass.expect_once(bypass, "PUT", "/collections/:col", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    log =
      capture_log(fn ->
        pid = start_supervised!({EnsureCollectionAtBoot, retry_ms: 10})
        ref = Process.monitor(pid)
        assert_receive {:index, "u"}
        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      end)

    assert log =~ "qdrant boot ensure_collection failed"
    assert Agent.get(reads, & &1) == 2
  end

  # A web node (#2148): another node sets the collection up. Retrying every
  # minute for the node's life, or crashing, would both be wrong.
  test "a node with no manage key only reads the collection, then stops", %{bypass: bypass} do
    Application.put_env(:engram, :qdrant_api_key_points, "points")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_api_key_points) end)
    test_pid = self()

    Bypass.stub(bypass, "PUT", "/collections/:col", fn conn ->
      send(test_pid, :create)
      Plug.Conn.send_resp(conn, 403, ~s({"status":{"error":"Forbidden"}}))
    end)

    Bypass.expect_once(bypass, "GET", "/collections/:col", fn conn ->
      assert Plug.Conn.get_req_header(conn, "api-key") == ["points"]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": #{File.read!(@collection_info)}}))
    end)

    pid = start_supervised!({EnsureCollectionAtBoot, retry_ms: 10})
    ref = Process.monitor(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    refute_received :create
    refute_received {:index, _}
  end
end
