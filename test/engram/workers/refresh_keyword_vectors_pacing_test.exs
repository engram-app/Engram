defmodule Engram.Workers.RefreshKeywordVectorsPacingTest do
  @moduledoc """
  The keyword sweep's in-place rewrite (`RefreshKeywordVectors`) goes through
  the same Qdrant gate as the v5 rebuild (`Engram.Rebuild.qdrant_pace/1`):
  every rewrite leaves a dead copy until the optimizer vacuums the segment,
  so an unpaced sweep over the whole corpus can push disk into strict mode's
  write refusal, and users' own writes are refused with it. A user's edit
  (`EmbedNote`) is never gated.

  async: false: the Qdrant pressure reading is node-wide.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Mox

  alias Engram.Crypto
  alias Engram.Indexing
  alias Engram.Notes
  alias Engram.Rebuild
  alias Engram.ServiceConfig
  alias Engram.Vector.Qdrant
  alias Engram.Workers.{EmbedNote, RefreshKeywordVectors}

  setup :set_mox_global
  setup :verify_on_exit!

  @green %{"status" => "green", "optimizer_status" => "ok", "update_queue" => %{"length" => 0}}

  setup do
    EngramWeb.RateLimiter.reset_buckets!()
    # The token bucket and the gate verdict are node-wide: leave neither spent.
    on_exit(&EngramWeb.RateLimiter.clear_buckets!/0)
    Engram.Cache.clear_local(:rebuild)
    on_exit(fn -> Engram.Cache.clear_local(:rebuild) end)
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    Qdrant.forget_pressure()
    on_exit(&Qdrant.forget_pressure/0)

    # {collection info, queued points, disk percent or nil (self-host)}
    {:ok, health} = Agent.start_link(fn -> {@green, 0, nil} end)
    stub_qdrant(bypass, health)

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    {:ok, note} =
      Notes.upsert_note(
        user,
        vault,
        %{"path" => "plan.md", "content" => "# Plan\n\nRunning daily.", "mtime" => 1.0},
        actor: "api"
      )

    {:ok, decrypted} = Crypto.maybe_decrypt_note_fields(note, user)
    {:ok, _} = Indexing.index_note(decrypted, vault, user)

    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :rebuild, :gated]])
    %{user: user, vault: vault, note: note, health: health, ref: ref, bypass: bypass}
  end

  defp stub_qdrant(bypass, health) do
    test_pid = self()
    col = "/collections/#{Qdrant.collection_name()}"

    Bypass.stub(bypass, :any, :any, fn conn ->
      {info, queued, disk} = Agent.get(health, & &1)

      {type, body} =
        case {conn.method, conn.request_path} do
          {"GET", ^col} ->
            {"application/json", Jason.encode!(%{"result" => info, "status" => "ok"})}

          {"GET", path} when path == col <> "/optimizations" ->
            summary = %{"queued_points" => queued}
            {"application/json", Jason.encode!(%{"result" => %{"summary" => summary}})}

          {"GET", "/sys_metrics"} ->
            {"text/plain", volume(disk)}

          {"GET", "/metrics"} ->
            {"text/plain", ""}

          {"PUT", path} when path == col <> "/points/vectors" ->
            send(test_pid, :rewrite)
            {"application/json", ~s({"result":true,"status":"ok"})}

          {"POST", path} when path == col <> "/points/count" ->
            {"application/json", ~s({"result":{"count":2}})}

          _ ->
            {"application/json", ~s({"result":true,"status":"ok"})}
        end

      conn
      |> Plug.Conn.put_resp_content_type(type)
      |> Plug.Conn.send_resp(200, body)
    end)
  end

  defp volume(nil), do: ""

  defp volume(pct) do
    """
    kubelet_volume_stats_capacity_bytes{persistentvolumeclaim="qdrant-storage-qdrant-0"} 100
    kubelet_volume_stats_used_bytes{persistentvolumeclaim="qdrant-storage-qdrant-0"} #{pct}
    """
  end

  defp refresh(ctx),
    do: perform_job(RefreshKeywordVectors, %{note_id: ctx.note.id, user_id: ctx.user.id})

  describe "RefreshKeywordVectors is paced" do
    for {name, state, reason} <- [
          {"an update queue over 100", {put_in(@green, ["update_queue", "length"], 101), 0, nil},
           :queue},
          {"a queued-points backlog", {@green, 50_001, nil}, :optimizer},
          {"a yellow (optimizing) collection", {%{@green | "status" => "yellow"}, 0, nil},
           :optimizer},
          {"disk over the headroom threshold", {@green, 0, 76}, :disk}
        ] do
      test "#{name} snoozes it before any rewrite", ctx do
        Agent.update(ctx.health, fn _ -> unquote(Macro.escape(state)) end)

        assert {:snooze, 30} = refresh(ctx)
        refute_received :rewrite

        assert_received {[:engram, :rebuild, :gated], _, %{count: 1}, %{reason: unquote(reason)}}
      end
    end

    # Prod 2026-10-30: a 10,000-job backlog each re-polling a closed gate every
    # 30 s logged 133k snoozes (one Postgres UPDATE each) in 15 minutes for
    # ~7,800 rewrites. A job gated again waits longer, up to about 10 minutes.
    test "a job gated again backs off instead of re-polling every 30 s", ctx do
      Agent.update(ctx.health, fn _ -> {%{@green | "status" => "yellow"}, 0, nil} end)
      args = %{note_id: ctx.note.id, user_id: ctx.user.id}
      snooze = &perform_job(RefreshKeywordVectors, args, meta: %{"snoozed" => &1})

      assert {:snooze, 30} = snooze.(0)
      assert {:snooze, once} = snooze.(1)
      assert once in 60..75
      assert {:snooze, capped} = snooze.(40)
      assert capped in 600..750
      refute_received :rewrite
    end

    test "it runs at the limits", ctx do
      Agent.update(ctx.health, fn _ ->
        {put_in(@green, ["update_queue", "length"], 100), 50_000, 75 - 1}
      end)

      assert :ok = refresh(ctx)
      assert_received :rewrite
    end

    test "unknown disk capacity (self-host) does not block", ctx do
      assert :ok = refresh(ctx)
      assert_received :rewrite
    end

    # Staging has no `/sys_metrics`, and prod's can fail to answer: neither
    # may turn the operator's pause off.
    test "a threshold of 1 pauses with the disk capacity unknown too", ctx do
      ServiceConfig.put_override(:rebuild_max_disk_percent, 1)
      assert {:snooze, 30} = refresh(ctx)
      refute_received :rewrite
      assert_received {[:engram, :rebuild, :gated], _, %{count: 1}, %{reason: :disk}}
    end

    test "the disk threshold is configurable", ctx do
      ServiceConfig.put_override(:rebuild_max_disk_percent, 50)
      Agent.update(ctx.health, fn _ -> {@green, 0, 60} end)

      assert {:snooze, 30} = refresh(ctx)
    end

    test "the disk threshold stays under a lower live strict-mode limit", ctx do
      # A 100-byte volume against the 1 GiB disk reserve clamps the live
      # limit to 70, so EmbedNote's preflight holds users' writes from 65.
      # A fixed 75 would let the rewrite run on at 66.
      Bypass.stub(ctx.bypass, "GET", "/collections/#{Qdrant.collection_name()}/memory", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result":{"total":{"disk_bytes":50}},"status":"ok"}))
      end)

      Agent.update(ctx.health, fn _ -> {@green, 0, 66} end)

      assert %{limits: %{disk: %{percent: 70}}} = Qdrant.pressure()
      assert {:snooze, 30} = refresh(ctx)
      refute_received :rewrite
      assert_received {[:engram, :rebuild, :gated], _, %{count: 1}, %{reason: :disk}}
    end

    test "a spent maintenance token bucket does not gate it (no Voyage cost)", ctx do
      EngramWeb.RateLimiter.hit("voyage_maintenance_tpm", 60_000, 150_000, :voyage_embed, 200_000)

      assert :ok = refresh(ctx)
      assert_received :rewrite
    end
  end

  # The kill switch: queued jobs stop rewriting within one override read
  # (15 s cache) and come back on their own once it is on again.
  test "keyword_refresh off snoozes a queued job before any rewrite", ctx do
    ServiceConfig.put_override(:keyword_refresh, false)

    assert {:snooze, 300} = refresh(ctx)
    refute_received :rewrite

    ServiceConfig.put_override(:keyword_refresh, true)
    assert :ok = refresh(ctx)
    assert_received :rewrite
  end

  test "the rebuild's pace/1 snoozes on disk headroom too", ctx do
    Agent.update(ctx.health, fn _ -> {@green, 0, 80} end)

    assert {:snooze, 30} = Rebuild.pace(%Oban.Job{})
    assert_received {[:engram, :rebuild, :gated], _, %{count: 1}, %{reason: :disk}}
  end

  test "a user's edit (EmbedNote) is never gated", ctx do
    ServiceConfig.put_override(:keyword_refresh, false)

    Agent.update(ctx.health, fn _ ->
      {put_in(@green, ["update_queue", "length"], 10_000), 1_000_000, 79}
    end)

    {:ok, _} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{"path" => "plan.md", "content" => "# Plan\n\nEdited.", "mtime" => 2.0},
        actor: "api"
      )

    assert :ok = perform_job(EmbedNote, %{note_id: ctx.note.id, user_id: ctx.user.id})
    refute_received {[:engram, :rebuild, :gated], _, _, _}
  end
end
