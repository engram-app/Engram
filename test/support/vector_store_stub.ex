defmodule Engram.VectorStoreStub do
  @moduledoc """
  A vector store on a Bypass that keeps the points it holds (id and note), with
  the embedder stubbed beside it, so a test can compare the store with a
  note's chunk rows, count embedded texts, and run code in the middle of a job.

  A filter delete removes the points of the note the filter names (its `n`),
  but the ones its `must_not` keeps.
  """
  import ExUnit.Assertions
  import Mox

  alias Engram.QdrantStub

  @doc "Starts the store on `bypass` and points the embedder mock at it."
  def start!(bypass) do
    {:ok, store} =
      Agent.start_link(fn ->
        %{points: %{}, hold: nil, during_embed: nil, embeds: 0, deletes: [], down: false}
      end)

    Bypass.stub(bypass, :any, :any, &answer(&1, store))
    QdrantStub.stub_healthy(bypass)
    stub(Engram.MockEmbedder, :embed_texts, fn texts -> embed(store, texts) end)
    stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts -> embed(store, texts) end)
    store
  end

  @doc "The point ids held, sorted."
  def points(store), do: store |> Agent.get(&Map.keys(&1.points)) |> Enum.sort()

  @doc "How many texts were embedded so far."
  def embeds(store), do: Agent.get(store, & &1.embeds)

  @doc "Runs `fun` and returns the delete requests the store answered meanwhile, in order."
  def deletes_during(store, fun) do
    before = Agent.get(store, &length(&1.deletes))
    fun.()
    store |> Agent.get(& &1.deletes) |> Enum.reverse() |> Enum.drop(before)
  end

  @doc "Answers every write with a 503 (`true`) or works again (`false`)."
  def down(store, down?), do: Agent.update(store, &%{&1 | down: down?})

  @doc "Runs `fun` once, in the next embed call: after planning, before the commit."
  def during_embed(store, fun), do: Agent.update(store, &%{&1 | during_embed: fun})

  @doc """
  Runs `fun` in a task and returns `{task, store_pid}` once the store has
  received its first `kind` request (`:upsert` or `:delete`) that names
  points. The store answers after `send(store_pid, :go)`.
  """
  def start_held(store, kind, fun) do
    test_pid = self()
    Agent.update(store, &%{&1 | hold: {kind, test_pid}})
    job = Task.async(fun)
    assert_receive {:held, store_pid}, 30_000
    {job, store_pid}
  end

  defp embed(store, texts) do
    fun =
      Agent.get_and_update(store, fn state ->
        {state.during_embed, %{state | during_embed: nil, embeds: state.embeds + length(texts)}}
      end)

    if fun, do: fun.()
    {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
  end

  defp answer(conn, store) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 50_000_000)
    body = if raw == "", do: %{}, else: Jason.decode!(raw)

    if Agent.get(store, & &1.down) do
      json(conn, 503, ~s({"status": {"error": "down"}}))
    else
      write(conn, store, body)
      json(conn, 200, ~s({"result": true, "status": "ok"}))
    end
  end

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, body)
  end

  defp write(conn, store, body) do
    cond do
      conn.method == "PUT" and String.ends_with?(conn.request_path, "/points") ->
        hold(store, :upsert)
        new = Map.new(body["points"], &{&1["id"], &1["payload"]["n"]})
        update_points(store, &Map.merge(&1, new))

      String.ends_with?(conn.request_path, "/points/delete") ->
        Agent.update(store, &%{&1 | deletes: [body | &1.deletes]})
        delete(store, body)

      true ->
        :ok
    end
  end

  defp delete(store, %{"points" => ids}) do
    if ids != [], do: hold(store, :delete)
    update_points(store, &Map.drop(&1, ids))
  end

  defp delete(store, %{"filter" => filter}) do
    keep = for %{"has_id" => ids} <- List.wrap(filter["must_not"]), id <- ids, do: id
    named = Jason.encode!(filter["must"])

    update_points(store, &Map.reject(&1, fn {id, n} -> id not in keep and named =~ n end))
  end

  defp update_points(store, fun), do: Agent.update(store, &%{&1 | points: fun.(&1.points)})

  defp hold(store, kind) do
    held =
      Agent.get_and_update(store, fn
        %{hold: {^kind, pid}} = state -> {pid, %{state | hold: nil}}
        state -> {nil, state}
      end)

    if held do
      send(held, {:held, self()})

      receive do
        :go -> :ok
      after
        30_000 -> :ok
      end
    end
  end
end
