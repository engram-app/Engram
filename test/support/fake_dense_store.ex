defmodule Engram.FakeDenseStore do
  @moduledoc """
  A vector store of one collection, for the move from 16-bit to 4-bit vectors:
  it keeps which vectors each point holds and applies writes as Qdrant 1.19.2
  does (an upsert replaces the whole point; `PUT points/vectors` never creates
  one, answers 404 for a missing one, and checks `update_filter` per point as
  it writes; a vector of another size than its field's is refused).
  `test/engram/vector/qdrant_turbo4_test.exs` holds the real server to the same
  behaviour.
  """

  alias Engram.ServiceConfig
  alias Engram.Vector.QdrantLayout

  @col "/collections/engram_notes"

  @doc """
  Starts it and points this test at it. `state` over the defaults: `:vectors`
  (names the collection has), `:dims` (their sizes), `:keyword` (whether it has
  the sparse one too), `:points` (`%{id => %{name => vector}}`), `:payloads` (`%{id => map}`),
  `:cap` (its `max_segment_size`), `:hits` (what one query, its body given, answers: `[{id, score}]`, or `:down`).
  Every request is sent to the test as `{:store, method, path, body}`.
  """
  def start(state \\ %{}) do
    bypass = Bypass.open()
    test = self()

    {:ok, store} =
      Agent.start_link(fn ->
        Map.merge(
          %{
            vectors: ["dense"],
            dims: %{"dense" => 4, "dense4_512" => 4},
            keyword: true,
            points: %{},
            payloads: %{},
            on_disk: false,
            cap: 128_000,
            status: "green",
            version: "1.19.2",
            used: 10,
            resident: 100_000_000,
            fail: nil,
            after_read: fn _state -> nil end,
            hits: fn _query -> [] end
          },
          state
        )
      end)

    Bypass.stub(bypass, :any, :any, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 50_000_000)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      send(test, {:store, conn.method, conn.request_path, body})
      reply(conn, too_long(conn) || answer(store, conn.method, conn.request_path, body))
    end)

    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    ServiceConfig.put_override(:qdrant_keyword_probe, true)
    store
  end

  def get(store), do: Agent.get(store, & &1)
  def set(store, changes), do: Agent.update(store, &Map.merge(&1, changes))
  def points(store), do: get(store).points

  @doc "What another node's upsert or delete does, past this node's code."
  def put_point(store, id, vectors), do: Agent.update(store, &put_in(&1.points[id], vectors))

  def delete_point(store, id),
    do: Agent.update(store, &%{&1 | points: Map.delete(&1.points, id)})

  defp reply(conn, {:text, text}), do: Plug.Conn.send_resp(conn, 200, text)

  defp reply(conn, {status, body}) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  # Strict mode, on in prod: a `timeout` over `max_timeout` is refused. Point
  # writes, reads and adding a vector are checked; deleting a vector is not.
  defp too_long(%{method: method} = conn) when method in ["PUT", "POST"] do
    timeout = conn.query_string |> URI.decode_query() |> Map.get("timeout", "1")
    max = QdrantLayout.max_timeout_s()

    if String.to_integer(timeout) > max,
      do: refused(400, "Limit exceeded #{timeout} > #{max} for \"timeout\"")
  end

  defp too_long(_conn), do: nil

  defp ok(result), do: {200, %{result: result, status: "ok"}}
  defp refused(status, message), do: {status, %{status: %{error: message}}}

  # The collection exists, as on every boot but the first.
  defp answer(_store, "PUT", @col, _body), do: refused(409, "already exists")
  defp answer(_store, "PUT", @col <> "/index", _body), do: ok(%{status: "completed"})

  defp answer(store, method, path, body) do
    state = get(store)

    case {method, path} do
      {m, p} when {m, p} == state.fail -> refused(500, "down")
      {"GET", "/"} -> {200, %{version: state.version}}
      {"GET", @col} -> ok(info(state))
      {"GET", "/sys_metrics"} -> {:text, volume(state)}
      {"GET", "/metrics"} -> {:text, "memory_resident_bytes #{state.resident}\n"}
      {"GET", @col <> "/memory"} -> ok(%{total: %{disk_bytes: 1_000_000_000}})
      {"GET", @col <> "/optimizations"} -> ok(%{summary: %{queued_points: 0}})
      {"PATCH", @col} -> patch(store, body)
      {"PUT", @col <> "/vectors/dense4_512"} -> add(store, state, body["dense"]["size"])
      {"DELETE", @col <> "/vectors/dense"} -> drop(store, state)
      {"PUT", @col <> "/points"} -> upsert(store, state, body["points"])
      {"PUT", @col <> "/points/vectors"} -> update(store, state, body)
      {"POST", @col <> "/points"} -> retrieve(state, body)
      {"POST", @col <> "/points/scroll"} -> scroll(store, state, body)
      {"POST", @col <> "/points/delete"} -> delete(store, body)
      {"POST", @col <> "/points/count"} -> ok(%{count: length(matching(state, body["filter"]))})
      {"POST", @col <> "/points/query"} -> query(state, body)
      {"POST", @col <> "/points/query/batch"} -> batch(state, body)
      _ -> refused(404, "Not found")
    end
  end

  defp info(state) do
    vectors =
      Map.new(state.vectors, fn name ->
        {type, on_disk} =
          if name == "dense", do: {"float16", true}, else: {"turbo4", state.on_disk}

        {name, %{size: state.dims[name], distance: "Cosine", datatype: type, on_disk: on_disk}}
      end)

    %{
      config: %{
        params: %{
          vectors: vectors,
          sparse_vectors: if(state.keyword, do: %{keyword: %{modifier: "idf"}}, else: %{})
        },
        optimizer_config: %{max_segment_size: state.cap}
      },
      status: state.status,
      optimizer_status: "ok",
      points_count: map_size(state.points)
    }
  end

  defp volume(state) do
    """
    kubelet_volume_stats_capacity_bytes{persistentvolumeclaim="qdrant-storage-qdrant-0"} 1.0e+10
    kubelet_volume_stats_used_bytes{persistentvolumeclaim="qdrant-storage-qdrant-0"} #{state.used}.0e+08
    """
  end

  defp patch(store, %{"optimizers_config" => %{"max_segment_size" => kb}}),
    do: set(store, %{cap: kb}) && ok(true)

  defp patch(store, _body), do: set(store, %{on_disk: true}) && ok(true)

  defp add(store, state, size) do
    vectors = Enum.uniq(state.vectors ++ ["dense4_512"])
    set(store, %{vectors: vectors, dims: Map.put(state.dims, "dense4_512", size)}) && ok(true)
  end

  defp drop(store, state) do
    points = Map.new(state.points, fn {id, v} -> {id, Map.delete(v, "dense")} end)
    set(store, %{vectors: state.vectors -- ["dense"], points: points})
    ok(true)
  end

  defp upsert(store, state, points) do
    with nil <- unknown_vector(state, Enum.flat_map(points, &Map.keys(&1["vector"]))),
         nil <- wrong_size(state, Enum.flat_map(points, & &1["vector"])) do
      for p <- points do
        put_point(store, p["id"], p["vector"])
        Agent.update(store, &put_in(&1.payloads[p["id"]], p["payload"]))
      end

      ok(%{status: "completed"})
    end
  end

  # By id or by filter, the filter checked as the points are deleted.
  defp delete(store, body) do
    Agent.update(store, fn state ->
      gone = body["points"] || matching(state, body["filter"])
      %{state | points: Map.drop(state.points, gone)}
    end)

    ok(%{status: "completed"})
  end

  # A write or a read that names a vector the collection lacks: refused whole.
  defp unknown_vector(state, names) do
    case Enum.uniq(names) -- (if(state.keyword, do: ["keyword"], else: []) ++ state.vectors) do
      [] -> nil
      [name | _] -> refused(400, "Wrong input: Not existing vector name error: #{name}")
    end
  end

  defp wrong_size(state, named) do
    Enum.find_value(named, fn {name, vector} ->
      want = state.dims[name]

      if want && length(vector) != want,
        do: refused(400, "Vector dimension error: expected dim: #{want}, got #{length(vector)}")
    end)
  end

  defp query(state, body) do
    named = if is_list(body["query"]), do: [{body["using"], body["query"]}], else: []
    wrong_size(state, named) || found(state, body)
  end

  defp batch(state, body),
    do: ok(for q <- body["searches"], {200, %{result: points}} <- [found(state, q)], do: points)

  # The stored points themselves, not `:hits`.
  defp found(state, %{"query" => %{"sample" => "random"}} = body) do
    ids = state |> matching(body["filter"]) |> Enum.take_random(body["limit"])

    ok(%{
      points:
        for(id <- ids, do: %{id: id, vector: Map.take(state.points[id], body["with_vector"])})
    })
  end

  defp found(state, body) do
    case state.hits.(body) do
      :down ->
        refused(500, "down")

      hits ->
        ok(%{points: for({id, score} <- hits, id not in out(body), do: %{id: id, score: score})})
    end
  end

  # The ids a top-level `must_not` leaves out.
  defp out(body),
    do: Enum.flat_map(body["filter"]["must_not"] || [], &(&1["has_id"] || []))

  defp retrieve(state, body) do
    with nil <- unknown_vector(state, body["with_vector"] || []) do
      ok(
        for id <- body["ids"],
            held = state.points[id],
            do: %{id: id, vector: Map.take(held, body["with_vector"] || [])}
      )
    end
  end

  # As 1.19.2: what comes before a missing point may already be applied.
  defp update(store, state, body) do
    wrong_size(state, Enum.flat_map(body["points"], & &1["vector"])) || apply_update(store, body)
  end

  defp apply_update(store, body) do
    Agent.get_and_update(store, fn state ->
      Enum.reduce_while(body["points"], {ok(%{status: "completed"}), state}, fn p, {reply, s} ->
        case s.points[p["id"]] do
          nil ->
            {:halt, {refused(404, "No point with id #{p["id"]} found"), s}}

          held ->
            if holds?(s, p["id"], held, body["update_filter"]),
              do: {:cont, {reply, put_in(s.points[p["id"]], Map.merge(held, p["vector"]))}},
              else: {:cont, {reply, s}}
        end
      end)
    end)
  end

  defp scroll(store, state, body) do
    from = Enum.filter(matching(state, body["filter"]), &(&1 >= (body["offset"] || "")))
    {page, rest} = Enum.split(from, body["limit"])

    points =
      for id <- page,
          do: %{id: id, vector: Map.take(state.points[id], body["with_vector"] || [])}

    # What happens between the read of a page and its write.
    state.after_read.(store)
    ok(%{points: points, next_page_offset: List.first(rest)})
  end

  defp matching(state, filter),
    do: for({id, held} <- Enum.sort(state.points), holds?(state, id, held, filter), do: id)

  defp holds?(_state, _id, _held, nil), do: true

  defp holds?(state, id, held, filter) do
    has = fn
      %{"should" => any} -> Enum.any?(any, &holds?(state, id, held, %{"must" => [&1]}))
      %{"has_vector" => name} -> is_map_key(held, name)
      %{"has_id" => ids} -> id in ids
      %{"key" => key, "match" => %{"value" => value}} -> state.payloads[id][key] == value
    end

    Enum.all?(filter["must"] || [], has) and not Enum.any?(filter["must_not"] || [], has)
  end
end
