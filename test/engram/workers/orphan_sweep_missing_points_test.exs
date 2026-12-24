defmodule Engram.Workers.OrphanSweepMissingPointsTest do
  @moduledoc """
  The Postgres→Qdrant half of the sweep (#1576). A chunk row naming a point
  Qdrant does not have means that note is unsearchable, and nothing else
  notices: `ReconcileEmbeddings` compares `embed_hash` to `content_hash`, both
  Postgres columns, so a note whose vectors vanished still looks freshly
  indexed. Nulling the index hashes hands it back to that worker.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Notes.ChunkPoint
  alias Engram.Repo
  alias Engram.Workers.OrphanSweep

  setup do
    bypass = Bypass.open()
    # Tenant discovery (`sweep_qdrant/1`) is not under test here.
    Engram.QdrantStub.stub_facet(bypass, "test_col", [])
    prior_collection = Application.get_env(:engram, :qdrant_collection)
    prior_storage = Application.get_env(:engram, :storage)

    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    Application.put_env(:engram, :qdrant_collection, "test_col")
    Application.put_env(:engram, :storage, Engram.Storage.InMemory)
    Engram.Storage.InMemory.ensure_table()
    :ets.delete_all_objects(:engram_test_storage_in_memory)

    on_exit(fn ->
      Application.delete_env(:engram, :qdrant_url)
      Application.put_env(:engram, :qdrant_collection, prior_collection)
      Application.put_env(:engram, :storage, prior_storage)
    end)

    %{bypass: bypass}
  end

  # Both passes POST to /points/scroll. The forward pass sends an empty filter
  # (walk everything); this one sends `has_id` (do these specific ids exist?).
  # Routing on the body is what lets a single `perform_job` exercise both, the
  # same way one real collection answers both queries.
  defp stub_qdrant(bypass, present_ids) do
    Bypass.expect(bypass, "POST", "/collections/test_col/points/scroll", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      ids =
        case Jason.decode!(body) do
          %{"filter" => %{"must" => [%{"has_id" => asked}]}} ->
            Enum.filter(asked, &(&1 in present_ids))

          _ ->
            present_ids
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "result" => %{
            "points" => Enum.map(ids, &%{"id" => &1}),
            "next_page_offset" => nil
          }
        })
      )
    end)
  end

  defp insert_chunk!(note, point_id) do
    Repo.insert!(
      %ChunkPoint{
        note_id: note.id,
        user_id: note.user_id,
        position: 0,
        char_start: 0,
        char_end: 10,
        point_id: point_id
      },
      skip_tenant_check: true
    )
  end

  defp mark!(chunk) do
    Repo.update_all(where(ChunkPoint, point_id: ^chunk.point_id), [set: [no_point: true]],
      skip_tenant_check: true
    )
  end

  defp reload(note), do: Engram.Fixtures.raw_note!(note.id)

  # `Engram.Indexing.EmptyPoints`: a keyword-only chunk's row without a point.
  # The note beside it shows that a lost point is still found and repaired.
  test "leaves a row marked as having no point alone, and still flags a lost one", %{
    bypass: bypass
  } do
    user = insert(:user)
    vault = insert(:vault, user: user)
    attrs = [user: user, vault: vault, embed_hash: "cafe", content_hash: "cafe"]
    [skipped, lost] = insert_list(2, :note, attrs)

    mark!(insert_chunk!(skipped, Ecto.UUID.generate()))
    insert_chunk!(lost, Ecto.UUID.generate())

    stub_qdrant(bypass, [])
    assert :ok = perform_job(OrphanSweep, %{})

    assert reload(skipped).embed_hash == "cafe"
    assert reload(lost).embed_hash == nil
  end

  test "flags nothing when the removal job marks the row during the grace window", %{
    bypass: bypass
  } do
    user = insert(:user)
    vault = insert(:vault, user: user)
    note = insert(:note, user: user, vault: vault, embed_hash: "cafe", content_hash: "cafe")
    chunk = insert_chunk!(note, Ecto.UUID.generate())

    prior = Application.get_env(:engram, :orphan_sweep_point_grace_fun)
    Application.put_env(:engram, :orphan_sweep_point_grace_fun, fn -> mark!(chunk) end)
    on_exit(fn -> Application.put_env(:engram, :orphan_sweep_point_grace_fun, prior) end)

    stub_qdrant(bypass, [])
    assert :ok = perform_job(OrphanSweep, %{})

    assert reload(note).embed_hash == "cafe"
  end

  test "clears embed_hash when a chunk names a point Qdrant does not have", %{
    bypass: bypass
  } do
    user = insert(:user)
    vault = insert(:vault, user: user)

    note =
      insert(:note,
        user: user,
        vault: vault,
        embed_hash: "cafe",
        content_hash: "cafe",
        dense_indexed_hash: "cafe"
      )

    insert_chunk!(note, Ecto.UUID.generate())

    stub_qdrant(bypass, [])

    assert :ok = perform_job(OrphanSweep, %{})

    reloaded = reload(note)
    assert is_nil(reloaded.embed_hash)
    # Kept, so EmbedNote runs the rebuild as unmetered maintenance.
    assert reloaded.dense_indexed_hash == "cafe"
    # Re-indexing starts now, not on reconcile's next tick.
    assert_enqueued(worker: Engram.Workers.ReconcileEmbeddings)
  end

  # #1607: chunk reuse (#1595) matches on `context_hmac`. Leaving it set made
  # the re-index "reuse" the very point ids Qdrant had lost, so nothing was
  # upserted and the note was stamped indexed again, still unsearchable.
  test "nulls the flagged note's chunk hmacs so the re-index cannot reuse lost points", %{
    bypass: bypass
  } do
    user = insert(:user)
    vault = insert(:vault, user: user)
    note = insert(:note, user: user, vault: vault, embed_hash: "cafe", content_hash: "cafe")
    chunk = insert_chunk!(note, Ecto.UUID.generate())

    Repo.update_all(where(ChunkPoint, point_id: ^chunk.point_id), [set: [context_hmac: "h"]],
      skip_tenant_check: true
    )

    kept_note = insert(:note, user: user, vault: vault, embed_hash: "beef", content_hash: "beef")
    kept_point = Ecto.UUID.generate()
    kept = insert_chunk!(kept_note, kept_point)

    Repo.update_all(where(ChunkPoint, point_id: ^kept.point_id), [set: [context_hmac: "k"]],
      skip_tenant_check: true
    )

    stub_qdrant(bypass, [kept_point])

    assert :ok = perform_job(OrphanSweep, %{})

    assert is_nil(Repo.get!(ChunkPoint, chunk.point_id, skip_tenant_check: true).context_hmac)
    assert Repo.get!(ChunkPoint, kept.point_id, skip_tenant_check: true).context_hmac == "k"
  end

  test "leaves a note alone when Qdrant has every point its chunks name", %{bypass: bypass} do
    user = insert(:user)
    vault = insert(:vault, user: user)

    note =
      insert(:note,
        user: user,
        vault: vault,
        embed_hash: "cafe",
        content_hash: "cafe",
        dense_indexed_hash: "cafe"
      )

    point_id = Ecto.UUID.generate()
    insert_chunk!(note, point_id)

    stub_qdrant(bypass, [point_id])

    assert :ok = perform_job(OrphanSweep, %{})

    assert reload(note).embed_hash == "cafe"
    refute_enqueued(worker: Engram.Workers.ReconcileEmbeddings)
  end

  test "aborts without flagging anything when nearly every point looks missing", %{
    bypass: bypass
  } do
    user = insert(:user)
    vault = insert(:vault, user: user)

    # Above @runaway_floor (100) and far above @max_candidate_ratio (10%): the
    # shape of Qdrant being down or repointed, not of real drift.
    notes =
      for _ <- 1..101 do
        note =
          insert(:note,
            user: user,
            vault: vault,
            embed_hash: "cafe",
            content_hash: "cafe",
            dense_indexed_hash: "cafe"
          )

        insert_chunk!(note, Ecto.UUID.generate())
        note
      end

    stub_qdrant(bypass, [])

    assert :ok = perform_job(OrphanSweep, %{})

    for note <- notes, do: assert(reload(note).embed_hash == "cafe")
  end

  test "flags nothing when the Qdrant probe fails", %{bypass: bypass} do
    user = insert(:user)
    vault = insert(:vault, user: user)

    note =
      insert(:note,
        user: user,
        vault: vault,
        embed_hash: "cafe",
        content_hash: "cafe",
        dense_indexed_hash: "cafe"
      )

    insert_chunk!(note, Ecto.UUID.generate())

    Bypass.expect(bypass, "POST", "/collections/test_col/points/scroll", fn conn ->
      Plug.Conn.resp(conn, 500, ~s({"status":"error"}))
    end)

    assert :ok = perform_job(OrphanSweep, %{})

    assert reload(note).embed_hash == "cafe"
  end

  test "does not flag a note whose point lands during the grace window", %{bypass: bypass} do
    user = insert(:user)
    vault = insert(:vault, user: user)

    note =
      insert(:note,
        user: user,
        vault: vault,
        embed_hash: "cafe",
        content_hash: "cafe",
        dense_indexed_hash: "cafe"
      )

    point_id = Ecto.UUID.generate()
    insert_chunk!(note, point_id)

    # The write-order race: `commit_index/1` inserts the chunk row and upserts
    # the point after it, so a note indexing right now is legitimately absent
    # on the first probe and present moments later.
    {:ok, present} = Agent.start_link(fn -> [] end)
    stub_qdrant_agent(bypass, present)

    prior = Application.get_env(:engram, :orphan_sweep_point_grace_fun)

    Application.put_env(:engram, :orphan_sweep_point_grace_fun, fn ->
      Agent.update(present, fn _ -> [point_id] end)
    end)

    on_exit(fn -> Application.put_env(:engram, :orphan_sweep_point_grace_fun, prior) end)

    assert :ok = perform_job(OrphanSweep, %{})

    assert reload(note).embed_hash == "cafe"
  end

  test "ignores chunks belonging to a soft-deleted note", %{bypass: bypass} do
    user = insert(:user)
    vault = insert(:vault, user: user)

    note =
      insert(:note,
        user: user,
        vault: vault,
        embed_hash: "cafe",
        content_hash: "cafe",
        dense_indexed_hash: "cafe",
        deleted_at: DateTime.utc_now(:second)
      )

    insert_chunk!(note, Ecto.UUID.generate())

    stub_qdrant(bypass, [])

    assert :ok = perform_job(OrphanSweep, %{})

    assert reload(note).embed_hash == "cafe"
  end

  test "probes every page when the chunk table exceeds one batch", %{bypass: bypass} do
    put_batch(2)

    user = insert(:user)
    vault = insert(:vault, user: user)

    # Five chunks over a batch of 2 is three pages, the last one short. The
    # note on the final page is the one a broken cursor would never reach.
    kept =
      for _ <- 1..4 do
        note = insert(:note, user: user, vault: vault, embed_hash: "cafe", content_hash: "cafe")
        point_id = Ecto.UUID.generate()
        insert_chunk!(note, point_id)
        {note, point_id}
      end

    last = insert(:note, user: user, vault: vault, embed_hash: "cafe", content_hash: "cafe")
    insert_chunk!(last, Ecto.UUID.generate())

    stub_qdrant(bypass, Enum.map(kept, fn {_note, point_id} -> point_id end))

    assert :ok = perform_job(OrphanSweep, %{})

    assert is_nil(reload(last).embed_hash)
    for {note, _} <- kept, do: assert(reload(note).embed_hash == "cafe")
  end

  # `Application.get_env/3` returns nil for an explicitly-nil key rather than
  # falling back to the default, so restoring an absent key with put_env leaves
  # the batch size nil for the rest of the VM — `LIMIT NULL`, whole-table read,
  # silently, in every later test. Delete it instead.
  defp put_batch(size) do
    prior = Application.get_env(:engram, :orphan_sweep_chunk_probe_batch)
    Application.put_env(:engram, :orphan_sweep_chunk_probe_batch, size)

    on_exit(fn ->
      case prior do
        nil -> Application.delete_env(:engram, :orphan_sweep_chunk_probe_batch)
        val -> Application.put_env(:engram, :orphan_sweep_chunk_probe_batch, val)
      end
    end)
  end

  defp put_max_candidates(max) do
    prior = Application.get_env(:engram, :orphan_sweep_max_missing_candidates)
    Application.put_env(:engram, :orphan_sweep_max_missing_candidates, max)

    on_exit(fn ->
      case prior do
        nil -> Application.delete_env(:engram, :orphan_sweep_max_missing_candidates)
        val -> Application.put_env(:engram, :orphan_sweep_max_missing_candidates, val)
      end
    end)
  end

  defp note_with_missing_point(user, vault) do
    note = insert(:note, user: user, vault: vault, embed_hash: "cafe", content_hash: "cafe")
    insert_chunk!(note, Ecto.UUID.generate())
    note
  end

  test "a forced run repairs a restore even when most points look missing", %{bypass: bypass} do
    user = insert(:user)
    vault = insert(:vault, user: user)

    # The ratio guard exists for an unreachable Qdrant, but a snapshot restore
    # rolls back up to 24h of writes and trips the same threshold. Without an
    # override the documented recovery silently never repairs anything.
    notes = for _ <- 1..101, do: note_with_missing_point(user, vault)

    stub_qdrant(bypass, [])

    assert :ok = perform_job(OrphanSweep, %{"force" => true})

    for note <- notes, do: assert(is_nil(reload(note).embed_hash))
  end

  test "ignores chunks belonging to a note in a soft-deleted vault", %{bypass: bypass} do
    user = insert(:user)
    vault = insert(:vault, user: user, deleted_at: DateTime.utc_now(:second))

    # `ReconcileEmbeddings` joins vaults on `is_nil(deleted_at)`, so a note here
    # can never be rebuilt. Flagging it means re-nulling and re-warning on every
    # daily tick forever, and inflating the runaway ratio while doing it.
    note = note_with_missing_point(user, vault)

    stub_qdrant(bypass, [])

    assert :ok = perform_job(OrphanSweep, %{})

    assert reload(note).embed_hash == "cafe"
  end

  test "does not flag a note whose chunk row is replaced during the grace window", %{
    bypass: bypass
  } do
    user = insert(:user)
    vault = insert(:vault, user: user)
    note = note_with_missing_point(user, vault)

    stub_qdrant(bypass, [])

    # `commit_index/1` deletes the old points BEFORE the old chunk rows, so a
    # note re-indexed mid-sweep leaves a scanned row whose point is genuinely
    # gone and whose row is gone too. Re-asking Qdrant alone confirms "missing"
    # and bills a full re-embed of a correctly-indexed note.
    prior = Application.get_env(:engram, :orphan_sweep_point_grace_fun)

    Application.put_env(:engram, :orphan_sweep_point_grace_fun, fn ->
      Repo.delete_all(ChunkPoint, skip_tenant_check: true)
    end)

    on_exit(fn -> Application.put_env(:engram, :orphan_sweep_point_grace_fun, prior) end)

    assert :ok = perform_job(OrphanSweep, %{})

    assert reload(note).embed_hash == "cafe"
  end

  test "stops collecting candidates at the cap instead of holding the whole walk", %{
    bypass: bypass
  } do
    put_batch(1)
    put_max_candidates(2)

    user = insert(:user)
    vault = insert(:vault, user: user)
    notes = for _ <- 1..5, do: note_with_missing_point(user, vault)

    stub_qdrant(bypass, [])

    assert :ok = perform_job(OrphanSweep, %{})

    flagged = Enum.count(notes, &is_nil(reload(&1).embed_hash))
    assert flagged == 2
  end

  defp stub_qdrant_agent(bypass, agent) do
    Bypass.expect(bypass, "POST", "/collections/test_col/points/scroll", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      present = Agent.get(agent, & &1)

      ids =
        case Jason.decode!(body) do
          %{"filter" => %{"must" => [%{"has_id" => asked}]}} ->
            Enum.filter(asked, &(&1 in present))

          _ ->
            present
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "result" => %{
            "points" => Enum.map(ids, &%{"id" => &1}),
            "next_page_offset" => nil
          }
        })
      )
    end)
  end
end
