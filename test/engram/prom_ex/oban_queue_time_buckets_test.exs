defmodule Engram.PromEx.ObanQueueTimeBucketsTest do
  # PromEx.Plugins.Oban hardcodes its job histograms at [10 .. 20_000] ms.
  # Embed queue wait was past that top bucket for more than 5% of jobs, so
  # the p95 read as "20 s or more" and its real value was invisible.
  # Not async: capture_io(:stderr) captures the whole VM's stderr.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Telemetry.Metrics.Distribution

  # PromEx.Plugins.Oban builds its own Bucket_N modules on every call, which
  # the VM reports as redefinitions; the app already did that at boot.
  defp distributions do
    {groups, _stderr} =
      with_io(:stderr, fn -> Engram.PromEx.Oban.event_metrics(otp_app: :engram) end)

    %{metrics: metrics} = Enum.find(groups, &(&1.group_name == :oban_job_event_metrics))

    for %Distribution{} = d <- metrics, into: %{}, do: {Enum.join(d.name, "_"), d}
  end

  test "queue-time histograms reach 300 s, keeping the old boundaries" do
    dists = distributions()

    for name <- ~w(engram_prom_ex_oban_job_queue_time_milliseconds
                   engram_prom_ex_oban_job_exception_queue_time_milliseconds) do
      buckets =
        dists |> Map.fetch!(name) |> Map.fetch!(:reporter_options) |> Keyword.fetch!(:buckets)

      assert Enum.all?([10, 100, 500, 1_000, 5_000, 20_000], &(&1 in buckets))
      assert Enum.max(buckets) == 300_000
    end
  end

  test "queue-time histograms use a compiled calculator that matches their buckets" do
    d = Map.fetch!(distributions(), "engram_prom_ex_oban_job_queue_time_milliseconds")
    opts = d.reporter_options
    calc = Keyword.fetch!(opts, :peep_bucket_calculator)

    assert calc.buckets() == opts[:buckets]
    # 100 s lands in the 120 s bucket, and the 20 s boundary is inclusive.
    le = fn ms -> elem(Float.parse(calc.upper_bound(calc.bucket_for(ms, %{}), %{})), 0) end
    assert le.(100_000) == 120_000.0
    assert le.(20_000) == 20_000.0
    assert calc.upper_bound(calc.bucket_for(301_000, %{}), %{}) == "+Inf"
  end

  # PromEx names these `metric_prefix ++ [...]`, and this module honours
  # `:metric_prefix` for its poll; the override must follow it too.
  test "queue-time histograms are widened under a custom metric_prefix" do
    {groups, _stderr} =
      with_io(:stderr, fn ->
        Engram.PromEx.Oban.event_metrics(otp_app: :engram, metric_prefix: [:custom, :oban])
      end)

    %{metrics: metrics} = Enum.find(groups, &(&1.group_name == :oban_job_event_metrics))

    %Distribution{reporter_options: opts} =
      Enum.find(metrics, &(&1.name == [:custom, :oban, :job, :queue, :time, :milliseconds]))

    assert Enum.max(Keyword.fetch!(opts, :buckets)) == 300_000
  end

  test "job duration histograms are left as PromEx ships them" do
    d = Map.fetch!(distributions(), "engram_prom_ex_oban_job_processing_duration_milliseconds")
    assert Keyword.fetch!(d.reporter_options, :buckets) == [10, 100, 500, 1_000, 5_000, 20_000]
  end
end
