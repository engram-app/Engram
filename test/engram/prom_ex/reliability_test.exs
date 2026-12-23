defmodule Engram.PromEx.ReliabilityTest do
  @moduledoc """
  Verifies the Reliability PromEx plugin metric shape — the cross-cutting
  incident counters (auth rejections, RLS tenant tripwire, embed failures,
  Oban discards) reach the scraped /metrics endpoint, not just LiveDashboard.

  Event emission is covered by the respective context/plug tests; this guards
  Prometheus registration + the cardinality contract.
  """
  use ExUnit.Case, async: true

  alias Engram.PromEx.Reliability, as: Plugin
  alias Engram.Test.PromExMetrics
  alias PromEx.MetricTypes.Event

  defp metrics do
    PromExMetrics.of(Plugin) |> List.wrap() |> Enum.flat_map(& &1.metrics)
  end

  defp counter_for(event_name) do
    Enum.find(metrics(), fn m ->
      match?(%Telemetry.Metrics.Counter{}, m) and m.event_name == event_name
    end)
  end

  # Matches on the measurement too: one event carries several gauges, so the
  # event name alone would not distinguish depth from queued from topics.
  defp gauge_for(event_name, measurement) do
    Enum.find(metrics(), fn m ->
      match?(%Telemetry.Metrics.LastValue{}, m) and m.event_name == event_name and
        m.measurement == measurement
    end)
  end

  describe "event_metrics/1" do
    test "returns Event struct(s) prefixed [:engram, :prom_ex, :reliability]" do
      events = PromExMetrics.of(Plugin) |> List.wrap()
      assert Enum.all?(events, &match?(%Event{}, &1))
      assert Enum.any?(metrics(), fn m -> Enum.at(m.name, 2) == :reliability end)
    end

    test "counts attachment reconcile runs with versions unavailable, by reason" do
      assert %{tags: [:reason]} = counter_for([:engram, :attachments, :reconcile_unavailable])
    end

    # A per-user inactivity-sweep failure is swallowed so the run continues;
    # without this counter it shows nowhere but one log line.
    test "sums dropped client log lines by reason + level (not user or device)" do
      m =
        Enum.find(metrics(), fn m ->
          match?(%Telemetry.Metrics.Sum{}, m) and
            m.event_name == [:engram, :client_logs, :dropped]
        end)

      assert %{tags: [:reason, :level]} = m
    end

    test "counts inactivity sweep per-user failures by step + kind (not user_id)" do
      assert %{tags: [:step, :kind]} = counter_for([:engram, :abuse, :inactivity_sweep_failed])
    end

    test "counts auth rejections tagged by reason + source" do
      m = counter_for([:engram, :auth, :rejected])
      assert m, "expected a counter on [:engram, :auth, :rejected]"
      assert :reason in m.tags
      assert :source in m.tags
    end

    test "counts device refresh repeats by leeway (no user or family id)" do
      assert %{tags: [:leeway]} = counter_for([:engram, :auth, :device_refresh_repeat])
    end

    test "counts refresh window reuse and side-by-side refreshes, no user or family id" do
      assert %{tags: [:path, :successor]} = counter_for([:engram, :auth, :refresh_window_reuse])
      assert %{tags: [:path]} = counter_for([:engram, :auth, :refresh_side_by_side])
    end

    test "counts the RLS tenant-guard tripwire tagged by table" do
      assert %{tags: tags} = counter_for([:engram, :repo, :tenant_guard_violation])
      assert :table in tags
    end

    test "counts honored tenant-check bypasses tagged by table" do
      assert %{tags: tags} = counter_for([:engram, :repo, :tenant_check_skipped])
      assert :table in tags
    end

    test "counts crash-guard stamp snoozes by reason (no note or user id)" do
      assert %{tags: [:reason]} = counter_for([:engram, :embed, :crash_guard_snooze])
    end

    test "counts embed failures tagged by error_kind + status" do
      assert %{tags: tags} = counter_for([:engram, :embed, :failed])
      assert :error_kind in tags
      assert :status in tags
    end

    test "counts Oban discards tagged by worker/queue/error_kind (not job_id)" do
      assert %{tags: tags} = counter_for([:engram, :oban, :discarded])
      assert :worker in tags
      assert :queue in tags
      assert :error_kind in tags
    end

    # #1496: the discard counter is a LAGGING indicator — on `embed` it only
    # moves after five attempts of exponential backoff, hours after the queue
    # has stopped. Timeouts are the leading one, and occupancy metrics show
    # nothing at all while slots are held (`executing` pinned at the limit
    # reads as healthy). `job_id` is deliberately not a tag: unbounded.
    test "counts Oban timeouts tagged by worker/queue (not job_id)" do
      assert %{tags: tags} = counter_for([:engram, :oban, :timeout])
      assert :worker in tags
      assert :queue in tags
      refute :job_id in tags
    end

    # #1004: the pacer already emitted [:engram, :fanout_pacer, :drain] but
    # nothing exported it, so a cold queue backing up in prod was invisible.
    # These are last_value gauges, not counters — depth is a level, not a rate.
    test "gauges the fan-out pacer cold-queue depth" do
      m = gauge_for([:engram, :fanout_pacer, :drain], :max_topic_depth)
      assert m, "expected a last_value on the pacer drain event's :max_topic_depth"
      assert m.tags == [], "pacer depth must stay untagged — topic is per-vault"
    end

    test "gauges total queued frames and active topic count" do
      assert gauge_for([:engram, :fanout_pacer, :drain], :queued)
      assert gauge_for([:engram, :fanout_pacer, :drain], :topics)
    end

    test "no per-tenant / high-cardinality tags" do
      banned = [:user_id, :vault_id, :note_id, :tenant_id, :job_id]

      for m <- metrics(), tag <- m.tags do
        refute tag in banned,
               "Reliability metric #{inspect(m.name)} has banned tag #{inspect(tag)}"
      end
    end
  end

  describe "registration" do
    # Attachments v3 spec section 11: tags are format and mime class only.
    test "counts direct starts and sums direct complete bytes by format and mime class" do
      assert %{tags: [:format, :mime_class, :result, :kind]} =
               counter_for([:engram, :attachments, :direct_start])

      sums =
        for %Telemetry.Metrics.Sum{event_name: [:engram, :attachments, :direct_complete]} = m <-
              metrics(),
            do: {m.measurement, m.tags}

      assert Enum.sort(sums) == [
               {:plaintext_bytes, [:format, :mime_class]},
               {:sealed_bytes, [:format, :mime_class]}
             ]
    end

    # Spec section 6: the v3 lane's wait, polled every 30 s, alerted at 20 min.
    test "polls the v3 verify lane wait as an untagged gauge" do
      [%PromEx.MetricTypes.Polling{metrics: polled, poll_rate: rate}] =
        Plugin.polling_metrics(otp_app: :engram) |> List.wrap()

      assert rate == 30_000

      assert [%Telemetry.Metrics.LastValue{measurement: :wait_s, tags: []}] =
               Enum.filter(
                 polled,
                 &(&1.event_name == Engram.Attachments.VerifyLane.gauge_event())
               )
    end

    test "plugin is wired into Engram.PromEx" do
      assert Engram.PromEx.Reliability in Engram.PromEx.plugins()
    end
  end
end
