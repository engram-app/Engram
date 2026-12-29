defmodule Engram.Vector.QdrantLayoutTest do
  use ExUnit.Case, async: true

  alias Engram.Vector.PayloadKeys
  alias Engram.Vector.QdrantLayout

  # GET /collections/engram_notes on prod (Qdrant Cloud 1.18.2), 2026-10-18.
  @prod_info "test/support/fixtures/qdrant/collection_info_prod_2026_10_18.json"
             |> File.read!()
             |> Jason.decode!()

  @v1182 Version.parse!("1.18.2")
  @v1181 Version.parse!("1.18.1")
  @v1171 Version.parse!("1.17.1")
  @v1192 Version.parse!("1.19.2")
  @v1210 Version.parse!("1.21.0")

  # What `config` reads back once the desired params are applied: Qdrant
  # echoes the merged values under its GET field names (`optimizer_config`,
  # `params.vectors`, `params.sparse_vectors`).
  defp applied(info) do
    info
    |> put_in(["config", "params", "vectors", "dense", "on_disk"], true)
    |> put_in(["config", "params", "sparse_vectors", "keyword", "index"], %{"on_disk" => true})
    |> put_in(["config", "optimizer_config", "max_optimization_threads"], 1)
    |> put_in(["config", "strict_mode_config"], %{
      "enabled" => true,
      "unindexed_filtering_retrieve" => false,
      "max_disk_usage_percent" => 85,
      "max_resident_memory_percent" => 85
    })
  end

  # Qdrant refuses a PATCH naming a vector the collection does not have, and
  # that refusal would take the dense group's settings in the same request
  # with it (docs/context/qdrant-keyword-vector-drop.md).
  test "diff/2 never PATCHes a dropped keyword vector, and still PATCHes dense" do
    desired = QdrantLayout.desired(@v1192)
    assert Map.has_key?(QdrantLayout.diff(@prod_info["config"], desired), "sparse_vectors")

    for sparse <- [%{}, nil] do
      config = put_in(@prod_info["config"], ["params", "sparse_vectors"], sparse)
      diff = QdrantLayout.diff(config, desired)
      refute Map.has_key?(diff, "sparse_vectors")
      assert Map.has_key?(diff, "vectors")
    end
  end

  describe "applied_limits/2" do
    test "reads the limits Qdrant enforces, only for guards the version honours" do
      strict = %{
        "enabled" => true,
        "max_disk_usage_percent" => 81,
        "max_resident_memory_percent" => 83
      }

      config = %{"strict_mode_config" => strict}

      assert QdrantLayout.applied_limits(config, @v1182) == %{disk: 81, heap: 83}
      # 1.19 keeps a stored disk field from an older server but ignores it.
      assert QdrantLayout.applied_limits(config, @v1192) == %{heap: 83}
      assert QdrantLayout.applied_limits(config, nil) == %{}
    end

    test "nothing when strict mode is off or a field is unset" do
      off = %{"strict_mode_config" => %{"enabled" => false, "max_disk_usage_percent" => 81}}
      assert QdrantLayout.applied_limits(off, @v1182) == %{}
      assert QdrantLayout.applied_limits(@prod_info["config"], @v1182) == %{}
      assert QdrantLayout.applied_limits(nil, @v1182) == %{}
    end
  end

  describe "quotas (Qdrant 1.19+ node-wide guards)" do
    @limits %{disk: %{percent: 79, reserve: 1}, heap: %{percent: 87, reserve: 1}}

    test "quota_kinds: both guards from 1.19.0, none before or when unknown" do
      assert QdrantLayout.quota_kinds(@v1192) == [:disk, :heap]
      assert QdrantLayout.quota_kinds(Version.parse!("1.19.0")) == [:disk, :heap]
      assert QdrantLayout.quota_kinds(@v1210) == [:disk, :heap]
      assert QdrantLayout.quota_kinds(Version.parse!("1.18.3")) == []
      assert QdrantLayout.quota_kinds(@v1171) == []
      assert QdrantLayout.quota_kinds(nil) == []
    end

    test "desired_quotas: the full PUT body (PUT replaces), 100/100 when strict is off" do
      assert QdrantLayout.desired_quotas(@limits, true) == %{
               "enabled" => true,
               "max_disk_usage_percent" => 79,
               "max_resident_memory_percent" => 87
             }

      assert QdrantLayout.desired_quotas(nil, true) == %{
               "enabled" => true,
               "max_disk_usage_percent" => 85,
               "max_resident_memory_percent" => 85
             }

      assert QdrantLayout.desired_quotas(@limits, false) == %{
               "enabled" => true,
               "max_disk_usage_percent" => 100,
               "max_resident_memory_percent" => 100
             }
    end

    test "quotas_drift?: applied is no drift; a server default margin is not drift" do
      want = QdrantLayout.desired_quotas(@limits, true)
      refute QdrantLayout.quotas_drift?(Map.put(want, "release_margin_percent", nil), want)
      assert QdrantLayout.quotas_drift?(%{"enabled" => false}, want)
      assert QdrantLayout.quotas_drift?(%{want | "max_disk_usage_percent" => 80}, want)
      assert QdrantLayout.quotas_drift?(nil, want)
    end

    test "applied_limits/3 reports quota limits on 1.19, the stricter one when both apply" do
      strict = %{
        "strict_mode_config" => %{"enabled" => true, "max_resident_memory_percent" => 83}
      }

      quotas = %{
        "enabled" => true,
        "max_disk_usage_percent" => 79,
        "max_resident_memory_percent" => 87
      }

      assert QdrantLayout.applied_limits(strict, @v1192, quotas) == %{disk: 79, heap: 83}
      assert QdrantLayout.applied_limits(%{}, @v1192, quotas) == %{disk: 79, heap: 87}
      # Disabled quotas enforce nothing; a pre-1.19 server has no quotas.
      assert QdrantLayout.applied_limits(%{}, @v1192, %{quotas | "enabled" => false}) == %{}
      assert QdrantLayout.applied_limits(%{}, @v1182, quotas) == %{}
      assert QdrantLayout.applied_limits(strict, @v1192, nil) == %{heap: 83}
    end
  end

  # The Task 8.1 graph and segment params, as 1.19.2 reads them back.
  defp tenant_applied(config) do
    config
    |> update_in(["optimizer_config"], fn o ->
      Map.merge(o, %{"max_segment_size" => 1_000_000, "deleted_threshold" => 0.2})
    end)
  end

  describe "desired/1" do
    test "PATCH body shape per sub-object on 1.18.2" do
      assert QdrantLayout.desired(@v1182) == %{
               "vectors" => %{"dense" => %{"on_disk" => true}},
               "sparse_vectors" => %{
                 "keyword" => %{"modifier" => "idf", "index" => %{"on_disk" => true}}
               },
               "optimizers_config" => %{"max_optimization_threads" => 1},
               "strict_mode_config" => %{
                 "enabled" => true,
                 "max_disk_usage_percent" => 85,
                 "max_resident_memory_percent" => 85
               }
             }
    end

    test "1.18.1 has the memory guard but not the disk guard" do
      assert QdrantLayout.desired(@v1181)["strict_mode_config"] == %{
               "enabled" => true,
               "max_resident_memory_percent" => 85
             }
    end

    test "strict mode is omitted entirely on 1.17.1 (CI pin) and unknown versions" do
      refute Map.has_key?(QdrantLayout.desired(@v1171), "strict_mode_config")
      refute Map.has_key?(QdrantLayout.desired(nil), "strict_mode_config")
    end

    # Off = our two guards at 100 (Qdrant's strict-mode PATCH merge keeps the
    # old value for a null field: config_diff.rs `x.or(self.x)`, so null
    # cannot clear one). `enabled` and every other strict field are left as
    # they are, so Qdrant Cloud's unindexed-filter guard survives.
    test "strict mode off: only our guards, at 100, version-gated" do
      assert QdrantLayout.desired(@v1182, nil, false)["strict_mode_config"] == %{
               "max_disk_usage_percent" => 100,
               "max_resident_memory_percent" => 100
             }

      assert QdrantLayout.desired(@v1181, nil, false)["strict_mode_config"] == %{
               "max_resident_memory_percent" => 100
             }

      refute Map.has_key?(QdrantLayout.desired(@v1171, nil, false), "strict_mode_config")
      refute Map.has_key?(QdrantLayout.desired(nil, nil, false), "strict_mode_config")
    end

    # Qdrant 1.19 moved max_disk_usage_percent to the node-wide /quotas
    # (absent from 1.19.0's StrictModeConfig); max_resident_memory_percent is
    # deprecated there, "Scheduled for removal in 1.21".
    test "the disk guard is 1.18.2 <= v < 1.19.0; memory 1.18.1 <= v < 1.21.0" do
      assert QdrantLayout.desired(@v1192)["strict_mode_config"] == %{
               "enabled" => true,
               "max_resident_memory_percent" => 85
             }

      refute Map.has_key?(QdrantLayout.desired(@v1210), "strict_mode_config")
      refute Map.has_key?(QdrantLayout.desired(@v1210, nil, false), "strict_mode_config")

      assert QdrantLayout.guard_kinds(@v1182) == [:heap, :disk]
      assert QdrantLayout.guard_kinds(Version.parse!("1.18.3")) == [:heap, :disk]
      assert QdrantLayout.guard_kinds(@v1192) == [:heap]
      assert QdrantLayout.guard_kinds(@v1210) == []
      assert QdrantLayout.guard_kinds(nil) == []
    end

    test "1.19.2: a strict config without the disk field is already applied" do
      config =
        @prod_info["config"]
        |> put_in(["params", "vectors", "dense", "on_disk"], true)
        |> put_in(["params", "sparse_vectors", "keyword", "index"], %{"on_disk" => true})
        |> put_in(["optimizer_config", "max_optimization_threads"], 1)
        |> tenant_applied()
        |> put_in(["strict_mode_config"], %{
          "enabled" => true,
          "max_resident_memory_percent" => 85
        })

      assert QdrantLayout.diff(config, QdrantLayout.desired(@v1192)) == %{}
    end

    test "an existing float32 collection is not drift" do
      config =
        @prod_info["config"]
        |> put_in(["params", "vectors", "dense", "on_disk"], true)
        |> put_in(["params", "vectors", "dense", "datatype"], "float32")
        |> put_in(["params", "sparse_vectors", "keyword", "index"], %{"on_disk" => true})
        |> put_in(["optimizer_config", "max_optimization_threads"], 1)
        |> tenant_applied()
        |> put_in(["strict_mode_config"], %{
          "enabled" => true,
          "max_resident_memory_percent" => 85
        })

      assert QdrantLayout.diff(config, QdrantLayout.desired(@v1192)) == %{}
    end

    test "never changes size, distance or datatype" do
      dense = QdrantLayout.desired(@v1182)["vectors"]["dense"]
      refute Map.has_key?(dense, "size")
      refute Map.has_key?(dense, "distance")
      refute Map.has_key?(dense, "datatype")
    end
  end

  describe "desired_strict/1 (hard limits, Qdrant Cloud only)" do
    # Circuit breakers against code bugs and runaway sweeps, from the
    # 10-19 config audit (#7) and docs sweep (#15). `search_allow_exact`
    # stays allowed (sweep #19): the ANN-recall check compares against
    # `params.exact: true`; max_query_limit and max_timeout bound it.
    # No read/write_rate_limit: they are per replica, not per tenant.
    # No byte breakers: a static byte number drifts with the layout, and the
    # disk and memory guards already refuse on live usage.
    test "cloud: exactly the audited limits, no byte breakers" do
      assert QdrantLayout.desired_strict(:cloud) == %{
               "max_query_limit" => 8192,
               "search_max_oversampling" => 4,
               "search_max_hnsw_ef" => 512,
               "upsert_max_batchsize" => 256,
               "filter_max_conditions" => 64,
               "condition_max_size" => 4096,
               "max_timeout" => 30,
               "search_max_batchsize" => 8,
               # Retired breaker: lifted to the ceiling, see `@retired_limits`.
               "max_points_count" => 2_147_483_647
             }

      refute Map.has_key?(QdrantLayout.desired_strict(:cloud), "search_allow_exact")
      refute Map.has_key?(QdrantLayout.desired_strict(:cloud), "read_rate_limit")
      refute Map.has_key?(QdrantLayout.desired_strict(:cloud), "write_rate_limit")
    end

    # Qdrant Cloud's managed default, set by us so the cloud profile
    # (staging) refuses an unindexed filtered read as prod does (#2138).
    # Only `_retrieve`: `unindexed_filtering_update` is not ours to set. Prod
    # has it at false (read 2026-12-23; the 2026-10-18 fixture lacks it).
    test "cloud refuses unindexed filtered reads; self-host and the kill switch do not set it" do
      cloud = QdrantLayout.desired(@v1182, nil, true, :cloud)["strict_mode_config"]
      assert cloud["unindexed_filtering_retrieve"] == false
      refute Map.has_key?(cloud, "unindexed_filtering_update")

      for {strict?, deployment} <- [{true, :self_host}, {false, :cloud}, {false, :self_host}] do
        want = QdrantLayout.desired(@v1182, nil, strict?, deployment)["strict_mode_config"] || %{}
        refute Map.has_key?(want, "unindexed_filtering_retrieve")
      end
    end

    # A self-hoster's collection can outgrow any number picked from our prod.
    test "self-host: none" do
      assert QdrantLayout.desired_strict(:self_host) == %{}
    end

    test "desired/4 adds them on cloud next to the guards; self-host is unchanged" do
      cloud = QdrantLayout.desired(@v1182, nil, true, :cloud)["strict_mode_config"]
      assert cloud["max_query_limit"] == 8192
      assert cloud["enabled"] == true
      assert cloud["max_disk_usage_percent"] == 85

      assert QdrantLayout.desired(@v1182, nil, true, :self_host) == QdrantLayout.desired(@v1182)
    end

    # The kill switch lifts every refusal we set. A PATCH null cannot clear a
    # strict field (`x.or(self.x)` merge), so each goes to a ceiling no
    # request reaches, including the byte breakers an earlier config or a
    # hand PATCH may have left.
    test "strict mode off on cloud lifts the guards and every breaker" do
      off = QdrantLayout.desired(@v1182, nil, false, :cloud)["strict_mode_config"]

      assert off["max_disk_usage_percent"] == 100
      assert off["max_resident_memory_percent"] == 100
      refute Map.has_key?(off, "enabled")

      for field <- Map.keys(QdrantLayout.desired_strict(:cloud)) do
        assert is_number(off[field]) and off[field] >= 2_147_483_647, field
      end

      assert off["max_collection_payload_size_bytes"] == 2 ** 53 - 1
      assert off["max_collection_vector_size_bytes"] == 2 ** 53 - 1
    end

    test "strict mode off on self-host still sends only the two guards" do
      assert QdrantLayout.desired(@v1182, nil, false, :self_host)["strict_mode_config"] == %{
               "max_disk_usage_percent" => 100,
               "max_resident_memory_percent" => 100
             }
    end

    # A live cluster still holds the retired 1.5M. A missing key is not drift
    # (`diff/2` is a subset check) and a PATCH merges, so only an explicit
    # ceiling makes the reconcile clear it.
    test "a stale max_points_count breaker is drift and is lifted by the PATCH" do
      config =
        applied(@prod_info)["config"]
        |> update_in(["strict_mode_config"], fn strict ->
          strict
          |> Map.merge(QdrantLayout.desired_strict(:cloud))
          |> Map.put("max_points_count", 1_500_000)
        end)

      patch = QdrantLayout.diff(config, QdrantLayout.desired(@v1182, nil, true, :cloud))
      assert patch["strict_mode_config"]["max_points_count"] == 2_147_483_647
    end

    test "an applied cloud config is no drift" do
      config =
        applied(@prod_info)["config"]
        |> update_in(["strict_mode_config"], &Map.merge(&1, QdrantLayout.desired_strict(:cloud)))

      assert QdrantLayout.diff(config, QdrantLayout.desired(@v1182, nil, true, :cloud)) == %{}
    end
  end

  describe "diff/2" do
    test "is a no-op on an already-applied config" do
      assert QdrantLayout.diff(applied(@prod_info)["config"], QdrantLayout.desired(@v1182)) ==
               %{}
    end

    test "today's prod shape changes exactly the three storage sub-objects (no strict support)" do
      diff = QdrantLayout.diff(@prod_info["config"], QdrantLayout.desired(@v1171))

      assert diff == %{
               "vectors" => %{"dense" => %{"on_disk" => true}},
               "sparse_vectors" => %{
                 "keyword" => %{"modifier" => "idf", "index" => %{"on_disk" => true}}
               },
               "optimizers_config" => %{"max_optimization_threads" => 1}
             }
    end

    test "today's prod shape on 1.18.2 adds the strict-mode guards" do
      diff = QdrantLayout.diff(@prod_info["config"], QdrantLayout.desired(@v1182))

      assert Map.keys(diff) |> Enum.sort() ==
               ~w(optimizers_config sparse_vectors strict_mode_config vectors)
    end

    test "only the drifted sub-object comes back" do
      config =
        applied(@prod_info)
        |> put_in(["config", "optimizer_config", "max_optimization_threads"], nil)
        |> Map.fetch!("config")

      assert QdrantLayout.diff(config, QdrantLayout.desired(@v1182)) == %{
               "optimizers_config" => %{"max_optimization_threads" => 1}
             }
    end

    test "a missing strict_mode_config counts as drift" do
      config = applied(@prod_info)["config"] |> Map.delete("strict_mode_config")

      assert Map.keys(QdrantLayout.diff(config, QdrantLayout.desired(@v1182))) ==
               ["strict_mode_config"]
    end
  end

  describe "create_params/1" do
    test "a fresh collection is created with the storage params directly" do
      body = QdrantLayout.create_params(1024)

      # float16 halves dense storage (Task 15.1).
      assert body["vectors"]["dense"] == %{
               "size" => 1024,
               "distance" => "Cosine",
               "on_disk" => true,
               "datatype" => "float16"
             }

      assert body["sparse_vectors"]["keyword"] == %{
               "modifier" => "idf",
               "index" => %{"on_disk" => true}
             }

      assert body["optimizers_config"] == %{"max_optimization_threads" => 1}
    end
  end

  describe "the 4-bit vector" do
    @turbo4 %{
      "size" => 512,
      "distance" => "Cosine",
      "on_disk" => true,
      "datatype" => "turbo4"
    }

    test "a new collection gets it only when asked, and only on a server that has it" do
      assert QdrantLayout.create_params(1024, @v1192, false) ==
               QdrantLayout.create_params(1024, @v1192)

      assert QdrantLayout.create_params(1024, @v1182, true) ==
               QdrantLayout.create_params(1024, @v1182)

      body = QdrantLayout.create_params(1024, @v1192, true)
      assert body["vectors"] == %{"dense4_512" => @turbo4}

      # The same ~64k points a segment as the 16-bit layout's cap.
      info = %{
        "config" => %{
          "optimizer_config" => body["optimizers_config"],
          "params" => %{"vectors" => body["vectors"]}
        }
      }

      assert QdrantLayout.segment_points(info) == 64_000
    end

    test "it keeps 512 numbers, all of a shorter vector, and `dense` keeps every one" do
      size = &QdrantLayout.create_params(&1, @v1192, true)["vectors"]["dense4_512"]["size"]
      assert Enum.map([2048, 1024, 768, 512, 300], size) == [512, 512, 512, 512, 300]
      assert QdrantLayout.create_params(1024, @v1192)["vectors"]["dense"]["size"] == 1024
    end

    test "segment_points/1 goes by the largest vector" do
      dense = %{"size" => 1024, "datatype" => "float16"}

      points = fn vectors ->
        QdrantLayout.segment_points(%{
          "config" => %{
            "optimizer_config" => %{"max_segment_size" => 128_000},
            "params" => %{"vectors" => vectors}
          }
        })
      end

      assert points.(%{"dense" => dense, "dense4_512" => @turbo4}) == 64_000
      assert points.(%{"dense4_512" => @turbo4}) == div(128_000 * 1024, 260)
    end

    test "the reconcile names only a vector the collection has" do
      desired = QdrantLayout.desired(@v1192)
      config = @prod_info["config"]
      off = %{@turbo4 | "on_disk" => false}

      both = put_in(config, ["params", "vectors", "dense4_512"], off)
      assert Map.keys(QdrantLayout.diff(both, desired)["vectors"]) == ["dense"]

      alone = put_in(config, ["params", "vectors"], %{"dense4_512" => off})

      assert QdrantLayout.diff(alone, desired)["vectors"] == %{
               "dense4_512" => %{"on_disk" => true}
             }

      done = put_in(config, ["params", "vectors"], %{"dense4_512" => @turbo4})
      refute is_map_key(QdrantLayout.diff(done, desired), "vectors")
    end
  end

  # Task 8.1: on Qdrant >= 1.19.2 the graph is per tenant (`m: 0`,
  # `payload_m: 16` over the `is_tenant` field) and every payload index sits
  # on disk. Below it the layout is exactly today's, so the reconcile never
  # PATCHes prod's 1.18.2 collection.
  describe "tenant layout (Qdrant >= 1.19.2)" do
    # GET /collections/{c} from Qdrant 1.19.2 after `Qdrant.ensure_collection`
    # created it with the v5 format on (captured 2026-10-20).
    @tenant_info "test/support/fixtures/qdrant/collection_info_tenant_1_19_2.json"
                 |> File.read!()
                 |> Jason.decode!()

    @today_storage %{
      "vectors" => %{"dense" => %{"on_disk" => true}},
      "sparse_vectors" => %{
        "keyword" => %{"modifier" => "idf", "index" => %{"on_disk" => true}}
      },
      "optimizers_config" => %{"max_optimization_threads" => 1}
    }

    test "below 1.19.2 the desired layout is today's" do
      for v <- [@v1171, @v1181, @v1182, Version.parse!("1.19.1"), nil] do
        assert Map.delete(QdrantLayout.desired(v), "strict_mode_config") == @today_storage
        refute Map.has_key?(QdrantLayout.create_params(1024, v), "hnsw_config")
        assert QdrantLayout.create_params(1024, v) == QdrantLayout.create_params(1024)
      end
    end

    @tenant_graph %{"m" => 0, "payload_m" => 16, "max_indexing_threads" => 1}

    test "1.19.2 adds the segment limits; the global graph stays (m 16) by default" do
      want = QdrantLayout.desired(@v1192)

      refute Map.has_key?(want, "hnsw_config")

      assert want["optimizers_config"] == %{
               "max_optimization_threads" => 1,
               "deleted_threshold" => 0.2
             }

      body = QdrantLayout.create_params(1024, @v1192)
      refute Map.has_key?(body, "hnsw_config")

      assert body["optimizers_config"] ==
               Map.put(want["optimizers_config"], "max_segment_size", 128_000)
    end

    # mx1 (4 GiB) OOMed on merges of ~250k-point segments: a segment build
    # holds the whole sparse inverted index in RAM. 128,000 KB caps a segment
    # at ~64k dense f16 points, about 1 GB of merge heap.
    test "a new 1.19.2 collection caps segments at 128,000 KB" do
      assert QdrantLayout.create_params(1024, @v1192)["optimizers_config"][
               "max_segment_size"
             ] == 128_000
    end

    # The 16-bit vector's delete changes what a KB holds, not how many points a
    # segment build may take.
    test "both caps are the same points, each for its own largest vector" do
      f16 = %{"size" => 1024, "datatype" => "float16"}
      t4 = %{"size" => 512, "datatype" => "turbo4"}
      both = %{"dense" => f16, "dense4_512" => t4}

      config = fn kb, vectors ->
        %{"optimizer_config" => %{"max_segment_size" => kb}, "params" => %{"vectors" => vectors}}
      end

      points = &QdrantLayout.segment_points(%{"config" => &1})
      left = Map.delete(both, "dense")

      assert QdrantLayout.segment_cap_change(config.(128_000, both), ["dense4_512"]) == 16_250
      assert points.(config.(128_000, both)) == 64_000
      assert points.(config.(16_250, left)) == 64_000
      # What the merge optimizer could build with the old cap left in place.
      assert points.(config.(128_000, left)) == 504_123
    end

    # The reconcile never sends the cap. v2 (the serving cluster and revert target)
    # and the v3 collection were created at 1,000,000 KB; the boot reconcile
    # must not PATCH them to the new cap.
    test "a v2-shaped live collection gets no optimizer or hnsw PATCH" do
      v2 =
        @tenant_info["config"]
        |> put_in(["hnsw_config", "m"], 16)
        |> put_in(["optimizer_config", "max_segment_size"], 1_000_000)

      for strict? <- [true, false], deployment <- [:self_host, :cloud] do
        diff = QdrantLayout.diff(v2, QdrantLayout.desired(@v1192, nil, strict?, deployment))
        refute Map.has_key?(diff, "optimizers_config"), inspect(diff)
        refute Map.has_key?(diff, "hnsw_config"), inspect(diff)
      end
    end

    test "the per-tenant graph only once tenant_graph? holds" do
      want = QdrantLayout.desired(@v1192, nil, true, :self_host, true)
      assert want["hnsw_config"] == @tenant_graph
      assert "hnsw_config" in QdrantLayout.on_disk_keys()
    end

    test "deleted_threshold is sent as a float, so an integer config never drifts" do
      Engram.ServiceConfig.put_override(:qdrant_deleted_threshold, 1)
      assert QdrantLayout.desired(@v1192)["optimizers_config"]["deleted_threshold"] === 1.0
    end

    # The m 0 graph links a point only to points sharing its tenant value. While
    # legacy `user_id` points and v5 `u` points coexist, one user is two
    # disconnected subgraphs, so m 0 waits for Task 18.1's switch AND a
    # collection whose `u` index really is the tenant index.
    test "tenant_graph?: switch on, 1.19.2, and `u` indexed is_tenant" do
      assert QdrantLayout.tenant_graph?(@tenant_info, @v1192, true)
      refute QdrantLayout.tenant_graph?(@tenant_info, @v1192, false)
      refute QdrantLayout.tenant_graph?(@tenant_info, @v1182, true)
      refute QdrantLayout.tenant_graph?(@tenant_info, nil, true)

      untenanted = put_in(@tenant_info, ["payload_schema", "u", "params", "is_tenant"], false)
      refute QdrantLayout.tenant_graph?(untenanted, @v1192, true)

      no_u = update_in(@tenant_info, ["payload_schema"], &Map.delete(&1, "u"))
      refute QdrantLayout.tenant_graph?(no_u, @v1192, true)
      refute QdrantLayout.tenant_graph?(@prod_info, @v1192, true)
    end

    # The fixture was captured with m 0 applied (the post-18.1 shape).
    test "a 1.19.2 collection with the layout is no drift (no PATCH every boot)" do
      config = @tenant_info["config"]

      for strict? <- [true, false], deployment <- [:self_host, :cloud], graph? <- [true, false] do
        want = QdrantLayout.desired(@v1192, nil, strict?, deployment, graph?)
        assert Map.drop(QdrantLayout.diff(config, want), ["strict_mode_config"]) == %{}
      end
    end

    test "today's prod shape on 1.19.2 never drifts on the graph without tenant_graph?" do
      diff = QdrantLayout.diff(@prod_info["config"], QdrantLayout.desired(@v1192))
      refute Map.has_key?(diff, "hnsw_config")
    end

    # R3b: the legacy tenant only (the note belts match by `n` alone).
    test "payload indexes below 1.19.2: bare legacy schemas, then the v5 set" do
      legacy = ~w(user_id vault_id)

      want =
        Enum.map(legacy, &{&1, "keyword"}) ++
          PayloadKeys.index_fields()

      for v <- [@v1182, Version.parse!("1.19.1"), nil] do
        assert QdrantLayout.payload_indexes(v, true) == want
      end
    end

    # A v3 (legacy-off) collection must not carry the legacy indexes: no
    # filter reads them there, and each costs disk on every point.
    test "legacy filters off: no legacy index; on: all of them, never note_id" do
      legacy = ~w(user_id vault_id)

      for v <- [@v1182, @v1192, nil] do
        off = for {f, _} <- QdrantLayout.payload_indexes(v, false), do: f
        on = for {f, _} <- QdrantLayout.payload_indexes(v, true), do: f

        assert off -- legacy == off, "legacy index left in #{inspect(off)}"
        assert Enum.all?(PayloadKeys.index_fields(), fn {f, _} -> f in off end)
        assert on -- off == legacy
        refute "note_id" in on
      end
    end

    test "1.19.2: one tenant field, every index on disk, no other graph, no note_id" do
      indexes = Map.new(QdrantLayout.payload_indexes(@v1192, true))

      refute Map.has_key?(indexes, "note_id")
      assert Enum.all?(indexes, fn {_f, s} -> s["on_disk"] == true end)

      # Legacy points keep their per-user graph (enable_hnsw default) while
      # the pass runs; everything else builds no extra edges.
      assert indexes["user_id"] == %{"type" => "keyword", "on_disk" => true}

      for f <- ~w(vault_id) do
        assert indexes[f] == %{"type" => "keyword", "on_disk" => true, "enable_hnsw" => false}
      end

      assert indexes["u"] == %{"type" => "uuid", "is_tenant" => true, "on_disk" => true}

      for {f, s} <- indexes, f not in ["u", "user_id"] do
        assert s["enable_hnsw"] == false, "#{f} must not build HNSW edges"
      end
    end

    test "the 1.19.2 GET echoes every index schema as created" do
      # The capture predates the `n` index (immutable chunk index R1); it is
      # added here in the shape 1.19.2 echoes for every other uuid key.
      schema = Map.put(@tenant_info["payload_schema"], "n", @tenant_info["payload_schema"]["j"])

      for {field, want} <- QdrantLayout.payload_indexes(@v1192, true) do
        have = schema[field]["params"]
        assert have, "#{field} missing from the 1.19.2 fixture"
        assert Enum.all?(want, fn {k, v} -> have[k] == v end), "#{field}: #{inspect(have)}"
      end

      # The fixture holds the pre-R3a indexes too. R3b: every one of them the
      # desired list no longer names is a retired field, dropped at boot.
      desired = for {f, _} <- QdrantLayout.payload_indexes(@v1192, true), do: f
      retired = PayloadKeys.retired_index_fields()

      for field <- Map.keys(schema) -- desired do
        assert field in retired, "#{field} is indexed in prod but neither desired nor retired"
      end
    end

    test "R3b: no desired index is a retired one, for any version or legacy setting" do
      retired = PayloadKeys.retired_index_fields()

      for v <- [@v1182, @v1192, nil], legacy? <- [true, false] do
        fields = for {f, _} <- QdrantLayout.payload_indexes(v, legacy?), do: f
        assert fields -- retired == fields, "retired field desired: #{inspect(fields)}"
      end
    end
  end

  describe "strict_limits/2" do
    @gib 1024 * 1024 * 1024
    @mib 1024 * 1024
    @opts %{memory_reserve: 256 * @mib, static: %{disk: 85, heap: 85}}

    test "today's prod: disk reserve 0.35x collection -> 79%, memory 2 GiB - 256 MiB -> 87%" do
      limits =
        QdrantLayout.strict_limits(
          %{capacity: 8_370_000_000, collection: 4_890_000_000, memory_limit: 2 * @gib},
          @opts
        )

      assert limits == %{
               disk: %{percent: 79, reserve: 1_711_500_000},
               heap: %{percent: 87, reserve: 256 * @mib}
             }
    end

    test "the same data on a 16 GiB volume -> 90%" do
      assert %{disk: %{percent: 90}} =
               QdrantLayout.strict_limits(
                 %{capacity: 16 * @gib, collection: 4_890_000_000, memory_limit: nil},
                 @opts
               )
    end

    test "disk reserve is at least 1 GiB" do
      assert %{disk: %{percent: 87, reserve: 1_073_741_824}} =
               QdrantLayout.strict_limits(
                 %{capacity: 8_370_000_000, collection: 1_000_000_000, memory_limit: nil},
                 @opts
               )
    end

    test "clamped to 70..95" do
      small = %{capacity: 2_000_000_000, collection: 1_000_000_000, memory_limit: 300 * @mib}

      assert %{disk: %{percent: 70}, heap: %{percent: 70}} =
               QdrantLayout.strict_limits(small, @opts)

      big = %{capacity: 1_000_000_000_000, collection: 1_000, memory_limit: 64 * @gib}

      assert %{disk: %{percent: 95}, heap: %{percent: 95}} =
               QdrantLayout.strict_limits(big, @opts)
    end

    test "memory reserve is the configured value, never below 256 MiB" do
      vol = %{capacity: nil, collection: nil, memory_limit: 2 * @gib}

      assert %{heap: %{percent: 75, reserve: 536_870_912}} =
               QdrantLayout.strict_limits(vol, %{@opts | memory_reserve: 512 * @mib})

      assert %{heap: %{percent: 87, reserve: 268_435_456}} =
               QdrantLayout.strict_limits(vol, %{@opts | memory_reserve: 100 * @mib})
    end

    # v3 on 2026-10-25: mx1 16 GiB volume, /memory disk_bytes 5,502,419,140,
    # 307,869 points, max_segment_size 128,000 KB of f16 1024 = 64,000 points.
    # Qdrant starts an optimization only with 2x its input segments free
    # (`check_segments_size`, lib/shard/src/optimize.rs), and a capped
    # collection's largest optimization is one capped segment. 0.35x gave 88.
    @v3 %{
      capacity: 16 * @gib,
      collection: 5_502_419_140,
      points: 307_869,
      segment_points: 64_000,
      memory_limit: nil
    }

    test "a capped collection reserves 2x one capped segment, not 0.35x" do
      assert %{disk: %{percent: 86, reserve: 2_287_692_654}} =
               QdrantLayout.strict_limits(@v3, @opts)
    end

    test "the capped reserve does not grow with the collection (600k points)" do
      grown = %{@v3 | collection: 10_723_559_319, points: 600_000}

      assert %{disk: %{percent: 86, reserve: 2_287_692_654}} =
               QdrantLayout.strict_limits(grown, @opts)
    end

    test "a cap above the point count reserves 2x the whole collection" do
      uncapped = %{@v3 | segment_points: 500_000}

      assert %{disk: %{percent: 70, reserve: 11_004_838_280}} =
               QdrantLayout.strict_limits(uncapped, @opts)
    end

    test "an unknown or zero point count, or no cap, keeps 0.35x" do
      for sizes <- [%{@v3 | points: 0}, %{@v3 | points: nil}, %{@v3 | segment_points: nil}] do
        assert %{disk: %{percent: 88, reserve: 1_925_846_699}} =
                 QdrantLayout.strict_limits(sizes, @opts)
      end
    end

    test "segment_points/1 reads the cap in points from GET /collections" do
      info =
        @prod_info
        |> put_in(["config", "optimizer_config", "max_segment_size"], 128_000)
        |> put_in(["config", "params", "vectors", "dense", "datatype"], "float16")

      assert QdrantLayout.segment_points(info) == 64_000

      f32 = put_in(info, ["config", "params", "vectors", "dense", "datatype"], "float32")
      assert QdrantLayout.segment_points(f32) == 32_000

      # Unset cap (Qdrant picks one per CPU count): unknown, keeps 0.35x.
      assert QdrantLayout.segment_points(@prod_info) == nil
      assert QdrantLayout.segment_points(nil) == nil
    end

    test "unknown sizes keep the configured static percent" do
      unknown = %{capacity: nil, collection: 4_890_000_000, memory_limit: nil}

      assert QdrantLayout.strict_limits(unknown, %{@opts | static: %{disk: 83, heap: 81}}) == %{
               disk: %{percent: 83, reserve: nil},
               heap: %{percent: 81, reserve: nil}
             }

      assert %{disk: %{percent: 85, reserve: nil}} =
               QdrantLayout.strict_limits(
                 %{unknown | capacity: 8_370_000_000, collection: nil},
                 @opts
               )
    end

    test "desired/2 takes the limits' percents" do
      limits = %{disk: %{percent: 79, reserve: 1}, heap: %{percent: 87, reserve: 1}}

      assert QdrantLayout.desired(Version.parse!("1.18.2"), limits)["strict_mode_config"] == %{
               "enabled" => true,
               "max_disk_usage_percent" => 79,
               "max_resident_memory_percent" => 87
             }
    end
  end
end
