defmodule Engram.Vector.QdrantStrictModeTest do
  @moduledoc """
  Prod runs Qdrant Cloud with strict mode ON (`unindexed_filtering_retrieve` and
  `unindexed_filtering_update` false), which rejects a read or a write that
  filters on any payload field that has no index. The CI stack and staging run
  self-hosted Qdrant with strict mode OFF, and the Bypass suites answer 200 to
  anything, so #1609 (prod indexed four of the filter keys and 400'd folder,
  tag, type and date filters) could not fail a single test we had.

  This turns strict mode ON for one throwaway collection and filters on every
  key `Qdrant.search/3` and the deletes can send. A key missing from
  `QdrantLayout.payload_indexes/3` fails here the way prod fails, not silently.
  """
  use ExUnit.Case, async: false

  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant

  @moduletag :qdrant_integration

  @dims 8
  @vector List.duplicate(0.1, @dims)
  @user_id "11111111-1111-1111-1111-111111111111"
  @vault_id "22222222-2222-2222-2222-222222222222"
  @note_id "33333333-3333-3333-3333-333333333333"

  setup do
    # Per-process override, NOT the global app env. 22 Bypass suites set
    # `:qdrant_url` globally and `Application.delete_env` it on exit, which
    # wipes the CI-provided URL for everything that runs after them: the client
    # then falls back to its compiled localhost:6333 default and every request
    # here dies with econnrefused against a perfectly healthy container.
    ServiceConfig.put_override(:qdrant_url, qdrant_url())

    # Partitioned like search_integration_test: one Qdrant, several BEAMs.
    col =
      "engram_strict_#{System.get_env("MIX_TEST_PARTITION")}_#{System.unique_integer([:positive])}"

    :ok = Qdrant.ensure_collection(col, @dims)
    :ok = Engram.QdrantIntegration.prod_limits(col)
    :ok = upsert_point(col)

    Engram.QdrantIntegration.drop_on_exit(col)

    %{col: col}
  end

  # Guards the guard: if strict mode were not actually enforced, every
  # assertion below would pass against an unindexed collection and this suite
  # would be decoration. An unindexed key must be rejected.
  test "strict mode is enforced: filtering an unindexed key is rejected", %{col: col} do
    body = %{
      query: @vector,
      using: "dense",
      filter: %{must: [%{key: "definitely_not_indexed", match: %{value: "x"}}]},
      limit: 1
    }

    {:ok, resp} = Req.post("#{qdrant_url()}/collections/#{col}/points/query", json: body)

    assert resp.status in 400..499,
           "strict mode is not enforcing: an unindexed filter returned #{resp.status}, " <>
             "so every other assertion in this file would pass vacuously"
  end

  # The same guard for the deletes below: writes have a switch of their own.
  test "strict mode is enforced: a delete by an unindexed key is rejected", %{col: col} do
    filter = %{must: [%{key: "definitely_not_indexed", match: %{value: "x"}}]}

    assert {:ok, %{status: 400, body: %{"status" => %{"error" => error}}}} =
             Req.post("#{qdrant_url()}/collections/#{col}/points/delete", json: %{filter: filter})

    assert error =~ "Index required but not found"
  end

  test "every filter key Qdrant.search/3 sends has a payload index", %{col: col} do
    base = [user_id: @user_id, vault_id: @vault_id, limit: 1]

    cases = [
      {"user_id + vault_id", []},
      # R3a: the note scope (`n any`, `is_empty(n)`, `must_not n any`) is
      # the only filter beside the tenant.
      {"note scope ids", [note_scope: {:ids, [Ecto.UUID.generate()]}]},
      {"note scope exclude", [note_scope: {:exclude, [Ecto.UUID.generate()]}]}
    ]

    for {label, opts} <- cases do
      assert {:ok, _results} = Qdrant.search(col, @vector, base ++ opts),
             "#{label}: strict mode rejected this filter, so its payload index is missing. " <>
               "Add the key to QdrantLayout.payload_indexes/3 " <>
               "in lib/engram/vector/qdrant_layout.ex."
    end
  end

  # The deletes filter on the tenant, and the per-note one on `n` too (R3b),
  # which `ensure_collection/2` indexes. Under strict mode an unindexed key
  # would fail the DELETE and strand the deleted points.
  test "every key the deletes filter on is indexed", %{col: col} do
    Engram.Cache.clear_local(:note_id_filter)
    on_exit(fn -> Engram.Cache.clear_local(:note_id_filter) end)
    assert Qdrant.n_filterable?(col)
    assert :ok = Qdrant.delete_by_note(col, @user_id, @vault_id, @note_id)
    assert :ok = Qdrant.delete_by_vault(col, @user_id, @vault_id)
    assert :ok = Qdrant.delete_by_user(col, @user_id)
  end

  # The Cloud hard limits on a real server (review H1): Qdrant applies
  # max_query_limit to scroll and sizes has_id / match.any by their length,
  # neither of which a Bypass stub can show. Every call at its largest must
  # pass the server's own verification.
  describe "under the Qdrant Cloud hard limits" do
    test "the largest scroll page, has_id lists and tenant filter all fit", %{col: col} do
      ids = for _ <- 1..(Qdrant.max_ids() * 3), do: Ecto.UUID.generate()
      assert {:ok, []} = Qdrant.dense_point_ids(col, ids)

      assert {:ok, %{points: _}} =
               Qdrant.scroll(col,
                 filter: %{must: [%{has_id: Enum.take(ids, Qdrant.max_ids())}]},
                 with_payload: false,
                 limit: Qdrant.max_page()
               )

      opts = [
        user_id: @user_id,
        vault_id: for(_ <- 1..Qdrant.max_ids(), do: Ecto.UUID.generate()),
        note_scope: {:ids, for(_ <- 1..Qdrant.max_note_ids(), do: Ecto.UUID.generate())},
        limit: Qdrant.max_page()
      ]

      assert {:ok, _} = Qdrant.search(col, @vector, opts)
      assert {:ok, _} = Qdrant.hybrid_search(col, @vector, %{indices: [1], values: [1.0]}, opts)
    end

    # OrphanSweep's tenant discovery: one exact facet on `u` (the indexed
    # tenant key), plus the `is_empty(u)` scroll that finds legacy-only points.
    # The setup point is one of those (`user_id`, no `u`).
    test "the tenant facet on u and the legacy-only scroll fit", %{col: col} do
      v5_user = Ecto.UUID.generate()

      :ok =
        Qdrant.upsert_points(col, [
          %{
            id: Ecto.UUID.generate(),
            vector: %{"dense" => @vector},
            payload: %{u: Engram.Vector.FilterId.uuid(v5_user)}
          }
        ])

      # A uuid index answers dashed, whatever form was written.
      assert {:ok, [^v5_user]} = Qdrant.facet_values(col, "u")

      assert {:ok, %{points: [%{"payload" => %{"user_id" => @user_id}}]}} =
               Qdrant.scroll(col,
                 filter: %{must: [%{is_empty: %{key: "u"}}]},
                 with_payload: ["user_id"],
                 limit: 500
               )
    end

    test "the kill switch PATCH is accepted and lifts every limit", %{col: col} do
      off = Engram.Vector.QdrantLayout.desired(Version.parse!("1.19.2"), nil, false, :cloud)

      {:ok, %{status: 200}} =
        Req.patch("#{qdrant_url()}/collections/#{col}",
          json: Map.take(off, ["strict_mode_config"])
        )

      {:ok, %{status: 200, body: %{"result" => info}}} =
        Req.get("#{qdrant_url()}/collections/#{col}")

      applied = info["config"]["strict_mode_config"]
      assert applied["max_query_limit"] == 2_147_483_647
      assert applied["max_points_count"] == 2_147_483_647
      assert applied["max_collection_vector_size_bytes"] == 2 ** 53 - 1
    end
  end

  defp upsert_point(col) do
    Qdrant.upsert_points(col, [
      %{
        id: Ecto.UUID.generate(),
        vector: %{"dense" => @vector},
        payload: %{
          user_id: @user_id,
          vault_id: @vault_id,
          note_id: Ecto.UUID.generate(),
          path_hmac: "cGF0aC1obWFj",
          folder_hmac: "Zm9sZGVyLWhtYWM=",
          tags_hmac: ["dGFnLWhtYWM="],
          type_hmac: "dHlwZS1obWFj",
          fm_timestamp: 1_700_000_000,
          fm_created: 1_600_000_000
        }
      }
    ])
  end

  defp qdrant_url do
    System.get_env("QDRANT_URL") ||
      Application.get_env(:engram, :qdrant_url, "http://localhost:6333")
  end
end
