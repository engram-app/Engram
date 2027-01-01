defmodule Engram.QdrantStub do
  @moduledoc """
  Bypass response bodies for hybrid search. Hybrid sends the dense and
  keyword legs as one `/points/query/batch` (ids and scores), fuses them
  client-side, then retrieves the fused points (`POST /points`) for their
  payload and vectors.

  `batch/3` builds the batch answer and records its points under the Bypass
  port; `stub_retrieve/2` answers the retrieve from that record, so a test
  states its points once.
  """

  @table __MODULE__

  @doc "Creates the point record (test_helper)."
  def init, do: :ets.new(@table, [:named_table, :public, :set])

  @doc """
  A batch answer from a single-query body (`%{"result" => points}` or
  `%{"result" => %{"points" => points}}`): the points are the dense leg, in
  the given order, and `keyword` is the keyword leg. Points in both legs are
  fused once. Every point is recorded for `stub_retrieve/2`.
  """
  def batch(%Plug.Conn{port: port}, %{"result" => result}, keyword \\ []) do
    points = if is_list(result), do: result, else: Map.get(result, "points", [])
    for p <- points ++ keyword, do: :ets.insert(@table, {{port, p["id"]}, p})
    %{"result" => [%{"points" => points}, %{"points" => keyword}]}
  end

  @doc """
  A green, caught-up collection (`GET /collections/{col}` and its
  `/optimizations`), so `Engram.Rebuild.qdrant_pace/1` lets a paced worker
  (`RefreshKeywordVectors`) run. Route stubs win over a test's `:any` stub.
  `payload_schema:` (a 0-arity fun) adds the collection's `payload_schema`,
  read on every call (the `n` index guard of `NotePayloadStamps`).
  """
  def stub_healthy(bypass, col \\ "engram_notes", opts \\ []) do
    schema = Keyword.get(opts, :payload_schema)

    Bypass.stub(bypass, "GET", "/collections/#{col}", fn conn ->
      info = %{"status" => "green", "optimizer_status" => "ok"}
      info = if schema, do: Map.put(info, "payload_schema", schema.()), else: info
      json(conn, %{"result" => info})
    end)

    Bypass.stub(bypass, "GET", "/collections/#{col}/optimizations", fn conn ->
      json(conn, %{"result" => %{"summary" => %{"queued_points" => 0}}})
    end)
  end

  @doc """
  The collection is not there yet (`GET /collections/{col}` answers 404), so
  `Qdrant.ensure_collection/2` goes on to create it.
  """
  def stub_missing(bypass, col \\ "engram_notes"),
    do: Bypass.stub(bypass, "GET", "/collections/#{col}", &missing/1)

  @doc "The answer `stub_missing/2` sends, for a catch-all stub."
  def missing(conn), do: Plug.Conn.send_resp(conn, 404, ~s({"status":{"error":"Not found"}}))

  @doc """
  A Qdrant write ack (`{"result": true}`), sent after reading the whole
  request body. A stub that answers first flakes on big writes: cowboy
  (Bypass) closes the connection once a handler answers with over 1 MB of
  the body unread (`max_skip_body_length`), so a client still sending a
  multi-MB upsert reads `Req.TransportError{reason: :closed}`.
  """
  def ack(conn) do
    {:ok, _body, conn} = Plug.Conn.read_body(conn, length: 64 * 1024 * 1024)

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, ~s({"result": true}))
  end

  @doc """
  Answers `POST /collections/{col}/facet` with one hit per value in `values`
  (OrphanSweep's tenant discovery, `Qdrant.facet_values/2`) and sends each
  decoded request to the calling process as `{:qdrant_facet, body}`.
  """
  def stub_facet(bypass, col, values) do
    test_pid = self()

    Bypass.stub(bypass, "POST", "/collections/#{col}/facet", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:qdrant_facet, Jason.decode!(body)})
      json(conn, %{"result" => %{"hits" => Enum.map(values, &%{"value" => &1, "count" => 1})}})
    end)
  end

  defp json(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(Map.put(body, "status", "ok")))
  end

  @doc "Answers `POST /collections/{col}/points` (retrieve) from what `batch/3` recorded."
  def stub_retrieve(bypass, col \\ "engram_notes") do
    :ets.delete(@table, {bypass.port, :last_retrieve})

    Bypass.stub(bypass, "POST", "/collections/#{col}/points", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"ids" => ids} = body = Jason.decode!(raw)
      :ets.insert(@table, {{conn.port, :last_retrieve}, body})

      points =
        for id <- ids, [{_, p}] <- [:ets.lookup(@table, {conn.port, id})] do
          Map.delete(p, "score")
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{"result" => points}))
    end)
  end

  @doc "The body of the last retrieve `stub_retrieve/2` answered on `bypass`, or nil."
  def last_retrieve(%Bypass{port: port}) do
    case :ets.lookup(@table, {port, :last_retrieve}) do
      [{_, body}] -> body
      [] -> nil
    end
  end

  @doc "The fused score of a point at zero-based `rank` in one leg."
  def rrf(rank), do: 1 / (2 + rank)
end
