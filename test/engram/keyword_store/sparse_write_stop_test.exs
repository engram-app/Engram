defmodule Engram.KeywordStore.SparseWriteStopTest do
  @moduledoc """
  `keyword_sparse_write: false`: once kwsearch serves keyword reads, no path
  writes a keyword vector to Qdrant any more, the feed keeps every write, and
  flipping the setting either way never re-embeds a note. Then the drop of
  the stored vectors, and what the app does when they are gone
  (docs/context/qdrant-keyword-vector-drop.md).
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  alias Engram.Crypto
  alias Engram.Indexing
  alias Engram.KeywordStore
  alias Engram.KeywordStore.Tantivy.Feed
  alias Engram.Notes
  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant
  alias Engram.Workers.RefreshKeywordVectors

  setup :set_mox_global
  setup :verify_on_exit!

  @content "# Plan\n\nRunning containers in production.\n\n## Notes\n\nDeploying daily."
  @upsert_op Feed.ops().upsert

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    test_pid = self()

    # `collection_info` answers whatever the test stores here; nil is the
    # unreadable shape every other request gets.
    {:ok, info} = Agent.start_link(fn -> nil end)

    Bypass.stub(bypass, :any, :any, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 50_000_000)
      send(test_pid, {:qdrant, conn.method, conn.request_path, body})

      reply =
        case {conn.method, conn.request_path, Agent.get(info, & &1)} do
          {"GET", "/collections/engram_notes", %{} = result} -> %{result: result}
          {"GET", "/", _} -> %{version: "1.19.2"}
          _ -> %{result: true, status: "ok"}
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(reply))
    end)

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      send(test_pid, {:embedded, length(texts)})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    Engram.KeywordStoreRecorder.install()
    ServiceConfig.put_override(:keyword_feed, true)
    ServiceConfig.put_override(:keyword_read, :tantivy)
    ServiceConfig.put_override(:keyword_sparse_write, false)

    %{user: user, vault: vault, info: info, bypass: bypass}
  end

  defp write(ctx, content, path \\ "plan.md") do
    {:ok, note} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{"path" => path, "content" => content, "mtime" => 1.0},
        actor: "api"
      )

    {:ok, note} = Crypto.maybe_decrypt_note_fields(note, ctx.user)
    note
  end

  defp index(ctx, note, opts \\ []),
    do: Indexing.index_note_with_usage(note, ctx.vault, ctx.user, opts)

  # Every point sent to Qdrant since the last call, and the vector-only
  # rewrites (`PUT /points/vectors`) as their own list.
  defp sent(acc \\ {[], []}) do
    {points, rewrites} = acc

    receive do
      {:qdrant, "PUT", path, body} ->
        cond do
          String.ends_with?(path, "/points") ->
            sent({points ++ Jason.decode!(body)["points"], rewrites})

          String.ends_with?(path, "/points/vectors") ->
            sent({points, rewrites ++ Jason.decode!(body)["points"]})

          true ->
            sent(acc)
        end

      {:qdrant, _, _, _} ->
        sent(acc)
    after
      0 -> acc
    end
  end

  defp embeds(n \\ 0) do
    receive do
      {:embedded, m} -> embeds(n + m)
    after
      0 -> n
    end
  end

  defp stored_point_ids(note) do
    Repo.query!("SELECT point_id::text FROM chunk_points WHERE note_id = $1", [
      Ecto.UUID.dump!(note.id)
    ]).rows
    |> List.flatten()
    |> Enum.sort()
  end

  defp fed_point_ids(note) do
    Repo.query!(
      "SELECT DISTINCT point_id::text FROM keyword_feed WHERE note_id = $1 AND op = $2",
      [Ecto.UUID.dump!(note.id), @upsert_op]
    ).rows
    |> List.flatten()
    |> Enum.sort()
  end

  defp clear_feed, do: Repo.query!("DELETE FROM keyword_feed")

  # The refresh runs only against a healthy, caught-up collection
  # (`Rebuild.qdrant_pace/1`).
  defp refresh(ctx, note) do
    Engram.QdrantStub.stub_healthy(ctx.bypass)
    perform_job(RefreshKeywordVectors, %{note_id: note.id, user_id: ctx.user.id})
  end

  defp collection(ctx, sparse_vectors, optimizer \\ %{}) do
    Agent.update(ctx.info, fn _ ->
      %{
        config: %{
          params: %{vectors: %{dense: %{size: 3}}, sparse_vectors: sparse_vectors},
          optimizer_config: optimizer
        },
        payload_schema: %{}
      }
    end)
  end

  # The probe is off suite-wide (config/test.exs) so other Bypass suites see
  # no extra GET.
  defp probe_on do
    ServiceConfig.put_override(:qdrant_keyword_probe, true)
    Engram.Cache.clear_local(:qdrant_keyword_vector)
    on_exit(fn -> Engram.Cache.clear_local(:qdrant_keyword_vector) end)
  end

  describe "writers" do
    test "an index pass writes the dense vector only; the feed gets every chunk", ctx do
      note = write(ctx, @content)
      assert {:ok, count, _bytes, true} = index(ctx, note)
      assert count > 0

      {points, []} = sent()
      assert length(points) == count
      assert Enum.all?(points, &(Map.keys(&1["vector"]) == ["dense"]))
      refute_received {:keyword_store, :index, _}

      assert stored_point_ids(note) == points |> Enum.map(& &1["id"]) |> Enum.sort()
      assert fed_point_ids(note) == stored_point_ids(note)
    end

    test "an edit writes no keyword vector either", ctx do
      {:ok, _, _, _} = index(ctx, write(ctx, @content))
      _ = sent()

      note = write(ctx, @content <> "\n\n## More\n\nRollback steps.")
      assert {:ok, _, _, _} = index(ctx, note)

      {[_ | _] = points, []} = sent()
      refute Enum.any?(points, &Map.has_key?(&1["vector"], "keyword"))
      assert Enum.all?(points, &(&1["id"] in fed_point_ids(note)))
    end

    # OrphanSweep re-indexes a note whose chunk rows name a point Qdrant does
    # not hold, so a keyword-only chunk keeps its point, with no vector.
    test "a keyword-only chunk still gets its point, with an empty vector map", ctx do
      note = write(ctx, @content)
      assert {:ok, count, 0, false} = index(ctx, note, dense: false)

      {points, []} = sent()
      assert length(points) == count
      assert Enum.all?(points, &(&1["vector"] == %{} and map_size(&1["payload"]) > 0))
      assert stored_point_ids(note) == points |> Enum.map(& &1["id"]) |> Enum.sort()
      assert fed_point_ids(note) == stored_point_ids(note)
    end

    test "a keyword refresh feeds kwsearch, sends Qdrant nothing and stamps the note", ctx do
      note = write(ctx, @content)
      {:ok, count, _, _} = index(ctx, note)
      _ = {sent(), embeds(), clear_feed()}

      assert :ok = refresh(ctx, note)

      assert sent() == {[], []}
      refute_received {:keyword_store, :upsert, _}
      assert length(fed_point_ids(note)) == count
      assert embeds() == 0

      # Stamped, so the sweep does not pick the note again.
      target = elem(Engram.Rebuild.target_versions(), 1)

      assert [[^target]] =
               Repo.query!("SELECT keyword_version FROM notes WHERE id = $1", [
                 Ecto.UUID.dump!(note.id)
               ]).rows
    end
  end

  describe "flipping the setting" do
    test "never re-embeds or rewrites an indexed note, in either direction", ctx do
      ServiceConfig.put_override(:keyword_sparse_write, true)
      note = write(ctx, @content)
      {:ok, _, _, _} = index(ctx, note)
      {[_ | _] = points, []} = sent()
      assert Enum.all?(points, &Map.has_key?(&1["vector"], "keyword"))
      assert embeds() > 0

      for written? <- [false, true] do
        ServiceConfig.put_override(:keyword_sparse_write, written?)
        assert {:ok, _, 0, _} = index(ctx, note)
        assert sent() == {[], []}
        assert embeds() == 0
      end
    end

    test "writes resume when the setting is back on, and a refresh fills the gap", ctx do
      note = write(ctx, @content)
      {:ok, count, _, _} = index(ctx, note)
      _ = {sent(), embeds()}

      ServiceConfig.put_override(:keyword_sparse_write, true)

      assert :ok = refresh(ctx, note)

      {[], rewrites} = sent()
      assert length(rewrites) == count
      assert Enum.all?(rewrites, &(Map.keys(&1["vector"]) == ["keyword"]))
      assert embeds() == 0
    end
  end

  describe "the setting is ignored" do
    test "while searches read the sparse store", ctx do
      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.sparse_written?()

      {:ok, _, _, _} = index(ctx, write(ctx, @content))
      {[_ | _] = points, []} = sent()
      assert Enum.all?(points, &Map.has_key?(&1["vector"], "keyword"))
    end

    test "with the feed off (self-host), whatever keyword_read says", ctx do
      ServiceConfig.put_override(:keyword_feed, false)
      assert KeywordStore.sparse_written?()

      {:ok, _, _, _} = index(ctx, write(ctx, @content))
      {[_ | _] = points, []} = sent()
      assert Enum.all?(points, &Map.has_key?(&1["vector"], "keyword"))
    end
  end

  describe "a collection whose keyword vector is gone" do
    setup ctx do
      probe_on()
      collection(ctx, %{})
      :ok
    end

    # Qdrant answers 400 to a write or search that names a vector the
    # collection does not have: the revert PRs of the stop and of the read
    # switch would otherwise take indexing and search down.
    test "reads stay on kwsearch and writes stay stopped, whatever the flags say", ctx do
      ServiceConfig.put_override(:keyword_sparse_write, true)
      refute KeywordStore.sparse_written?()

      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.read() == :tantivy
      refute KeywordStore.sparse_written?()

      {:ok, _, _, _} = index(ctx, write(ctx, @content))
      {[_ | _] = points, []} = sent()
      refute Enum.any?(points, &Map.has_key?(&1["vector"], "keyword"))
    end

    test "with the vector back, both flags work again", ctx do
      collection(ctx, %{keyword: %{modifier: "idf"}})
      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.read() == :sparse
      assert KeywordStore.sparse_written?()
    end

    test "the feed off is never probed (self-host pays no request)" do
      ServiceConfig.put_override(:keyword_feed, false)
      assert KeywordStore.read() == :sparse
      assert KeywordStore.sparse_written?()
      refute_received {:qdrant, "GET", _, _}
    end

    test "an unreadable collection counts as having it", ctx do
      Agent.update(ctx.info, fn _ -> nil end)
      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.read() == :sparse
    end
  end

  describe "drop_sparse_vectors/1" do
    setup ctx do
      collection(ctx, %{keyword: %{modifier: "idf"}})
      :ok
    end

    @col "engram_notes"
    @drop "/collections/#{@col}/vectors/keyword"

    test "drops the keyword vector and nothing else" do
      assert KeywordStore.drop_sparse_vectors(@col) == :ok
      assert_received {:qdrant, "DELETE", @drop, _}
    end

    test "refuses while keyword vectors are written, or read" do
      ServiceConfig.put_override(:keyword_sparse_write, true)
      assert KeywordStore.drop_sparse_vectors(@col) == {:error, :sparse_store_in_use}

      ServiceConfig.put_override(:keyword_sparse_write, false)
      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.drop_sparse_vectors(@col) == {:error, :sparse_store_in_use}

      ServiceConfig.put_override(:keyword_feed, false)
      assert KeywordStore.drop_sparse_vectors(@col) == {:error, :sparse_store_in_use}
      refute_received {:qdrant, "DELETE", _, _}
    end

    test "refuses without the collection's name typed out" do
      assert KeywordStore.drop_sparse_vectors("engram") == {:error, {:confirm_with, @col}}
      refute_received {:qdrant, "DELETE", _, _}
    end

    # Qdrant below 1.20.4 blocks for good on this delete when the collection
    # holds back unoptimized points (qdrant#12140).
    test "refuses a collection with prevent_unoptimized", ctx do
      collection(ctx, %{keyword: %{modifier: "idf"}}, %{prevent_unoptimized: true})
      assert KeywordStore.drop_sparse_vectors(@col) == {:error, :prevent_unoptimized}
      refute_received {:qdrant, "DELETE", _, _}
    end

    test "is a no-op once dropped", ctx do
      collection(ctx, %{})
      assert KeywordStore.drop_sparse_vectors(@col) == :ok
      refute_received {:qdrant, "DELETE", _, _}
    end

    test "refuses a collection it cannot read", ctx do
      Agent.update(ctx.info, fn _ -> nil end)
      assert KeywordStore.drop_sparse_vectors(@col) == {:error, :collection_unreadable}
      refute_received {:qdrant, "DELETE", _, _}
    end

    test "Qdrant below 1.19 is refused (points lost on a restart after the drop)" do
      assert {:error, {:qdrant_version, _}} =
               Qdrant.drop_keyword_vector(@col, Version.parse!("1.18.3"))

      assert {:error, {:qdrant_version, nil}} = Qdrant.drop_keyword_vector(@col, nil)
      refute_received {:qdrant, "DELETE", _, _}
    end
  end
end
