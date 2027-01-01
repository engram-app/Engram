defmodule Engram.Search.TrashedVectorsTest do
  @moduledoc """
  Search while trashed notes keep their vectors (`trashed_vectors_keep_hours`).
  Their hits are dropped after the vector store answers, so a folder just
  deleted could take every place on the page. They are left out of the store's
  query instead, or, when too many to name, the query asks for more.
  """
  use Engram.DataCase, async: false

  import Engram.Fixtures, only: [insert_chunk!: 4, insert_note!: 3, insert_notes!: 3]
  import Mox

  alias Engram.QdrantStub
  alias Engram.Search
  alias Engram.Search.NoteFilter
  alias Engram.ServiceConfig
  alias Engram.Vector.FilterId

  setup :verify_on_exit!

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

    QdrantStub.stub_healthy(bypass, "engram_notes",
      payload_schema: fn -> %{"n" => %{"data_type" => "uuid"}} end
    )

    Engram.Cache.clear_local(:note_id_filter)
    on_exit(fn -> Engram.Cache.clear_local(:note_id_filter) end)
    QdrantStub.stub_retrieve(bypass)
    stub(Engram.MockEmbedder, :embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    vault = insert(:vault, user: user)
    note = insert_note!(user, vault, %{path: "live.md", content: "ferritin"})
    point = insert_chunk!(user, note, Ecto.UUID.generate(), text: "ferritin")

    me = self()

    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/query/batch", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 64_000_000)
      %{"searches" => [dense | _]} = Jason.decode!(raw)
      send(me, {:dense, dense})
      answer = QdrantStub.batch(conn, %{"result" => [%{"id" => point, "score" => 0.9}]})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(answer))
    end)

    %{user: user, vault: vault}
  end

  defp trash!(ctx, n, vault \\ nil) do
    at = DateTime.utc_now()
    notes = for _ <- 1..n, do: build(:note, deleted_at: at)
    insert_notes!(ctx.user, vault || ctx.vault, notes)
  end

  defp dense_query(ctx) do
    assert {:ok, [%{source_path: "live.md"}]} =
             Search.search(ctx.user, ctx.vault, "ferritin", limit: 5, mode: :hybrid)

    assert_received {:dense, dense}
    dense
  end

  defp left_out(%{"filter" => %{"must" => must}}) do
    for %{"must_not" => conditions} <- must,
        %{"key" => "n", "match" => %{"any" => ids}} <- conditions,
        id <- ids,
        do: id
  end

  test "off, the query is the one sent before the flag existed", ctx do
    before = dense_query(ctx)
    trash!(ctx, 3)
    assert dense_query(ctx) == before
    assert left_out(before) == []
  end

  test "trashed notes of the searched vault are left out of the query", ctx do
    ServiceConfig.put_override(:trashed_vectors_keep_hours, 24)
    ids = trash!(ctx, 3)
    _elsewhere = trash!(ctx, 2, insert(:vault, user: ctx.user))

    assert ctx |> dense_query() |> left_out() |> Enum.sort() ==
             ids |> Enum.map(&FilterId.uuid/1) |> Enum.sort()
  end

  test "too many to name: the query asks for more and names none", ctx do
    plain = dense_query(ctx)
    ServiceConfig.put_override(:trashed_vectors_keep_hours, 24)
    trash!(ctx, NoteFilter.post_filter_ids() + 1)

    wide = dense_query(ctx)

    assert left_out(wide) == []
    assert wide["limit"] > plain["limit"]
  end
end
