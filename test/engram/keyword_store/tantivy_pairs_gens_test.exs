defmodule Engram.KeywordStore.TantivyPairsGensTest do
  @moduledoc """
  Word pairs reach gen 2 only. With `:kwsearch_write_gens "1,2"` the live
  feed and the bulk walk send gen 1 today's v1 column, byte for byte
  (rollback depends on it), and gen 2 the kwfeed v2 column with pairs, both
  from one encode. kwsearch and the vector store are Bypass stubs.
  """
  use Engram.DataCase, async: false

  import Mox

  alias Engram.Indexing
  alias Engram.KeywordStore.Tantivy.Bulk
  alias Engram.KeywordStore.Tantivy.Ranking
  alias Engram.Notes
  alias Engram.ServiceConfig

  setup :verify_on_exit!

  @content "# Trail notes\n\nRunning shoes for trail running in the rain need deep lugs.\n"

  setup do
    qdrant = Bypass.open()
    kw = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{qdrant.port}")
    ServiceConfig.put_override(:keyword_feed, true)

    ServiceConfig.put_override(:kwsearch,
      url: "http://localhost:#{kw.port}",
      allow_http: true,
      token_keys: ["test-token-key-0123456789abcdef01234567"],
      timeout_ms: 5_000
    )

    Bypass.stub(qdrant, :any, :any, fn conn ->
      {:ok, _body, conn} = Plug.Conn.read_body(conn, length: 10_000_000)

      if String.ends_with?(conn.request_path, "/points/query"),
        do: json(conn, 200, %{"result" => %{"points" => []}}),
        else: json(conn, 200, %{"result" => true})
    end)

    test_pid = self()

    Bypass.stub(kw, "POST", "/bulk", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
      body = Jason.decode!(raw)

      terms =
        for n <- body["notes"], d <- n["docs"], do: Base.decode64!(d["terms_b64"])

      send(test_pid, {:bulk, body["gen"], terms})
      n = length(body["notes"])
      json(conn, 200, %{"applied" => n, "stale" => 0, "tomb" => 0, "malformed" => 0})
    end)

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  defp indexed_note!(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => @content, "mtime" => 1.0},
        actor: "api"
      )

    {:ok, _} = Indexing.index_note(note, vault)
    note
  end

  # Upsert terms per generation, in point order.
  defp upsert_terms(note_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT index_set, terms FROM keyword_feed WHERE note_id = $1 AND op = 1 ORDER BY point_id",
        [Ecto.UUID.dump!(note_id)]
      )

    Enum.group_by(rows, &hd/1, &List.last/1)
  end

  # A v2 column's pair section (kwfeed: version, flags, body, headings, pairs).
  defp pairs(
         <<2, _flags, b::little-32, _::binary-size(b * 8), h::little-32, _::binary-size(h * 8),
           n::little-32, pairs::binary-size(n * 8)>>
       ),
       do: pairs

  test "the live feed: gen 1 stays today's bytes, gen 2 gets v2 with pairs", %{
    user: user,
    vault: vault
  } do
    only_1 = indexed_note!(user, vault, "a.md") |> Map.fetch!(:id) |> upsert_terms()
    assert Map.keys(only_1) == [1]

    ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
    both = indexed_note!(user, vault, "b.md") |> Map.fetch!(:id) |> upsert_terms()
    assert Map.keys(both) |> Enum.sort() == [1, 2]

    # Same content, so gen 1's bytes match the gen-1-only write exactly.
    assert both[1] == only_1[1]
    assert both[1] == Enum.map(both[2], &Ranking.v1_of/1)
    assert Enum.any?(both[2], &(pairs(&1) != ""))
  end

  test "the bulk walk sends each generation its own format", %{user: user, vault: vault} do
    ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
    note = indexed_note!(user, vault, "c.md")
    feed = upsert_terms(note.id)

    {:ok, _} = Bulk.push(user, [note.id], %{}, 1)
    assert_receive {:bulk, 1, gen1}
    {:ok, _} = Bulk.push(user, [note.id], %{}, 2)
    assert_receive {:bulk, 2, gen2}

    assert Enum.sort(gen1) == Enum.sort(feed[1])
    assert Enum.sort(gen2) == Enum.sort(feed[2])
    assert Enum.any?(gen2, &(pairs(&1) != ""))
  end
end
