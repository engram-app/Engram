defmodule Engram.ObanLifelineTest do
  # Oban.Plugins.Lifeline puts any job still `executing` after `rescue_after`
  # back to `available` (60 min). Seven workers had a `timeout/1` of exactly
  # 60 minutes (AccountExport, CleanupVault, RotateUserMasterKey,
  # RotateUserDek, MigrateUserProvider, BackfillCrdtState, BackfillCrdtHead),
  # so a run that used its full budget could be rescued while still running
  # and started a second time beside itself.
  use ExUnit.Case, async: true

  alias Engram.Jobs
  alias Engram.Test.ObanWorkers

  defp lifeline_opts do
    [plugins: [Oban.Plugins.Lifeline]]
    |> Jobs.oban_config()
    |> Keyword.fetch!(:plugins)
    |> Enum.find_value(fn
      {Oban.Plugins.Lifeline, opts} -> opts
      _ -> nil
    end)
  end

  test "Lifeline waits longer than the slowest worker is allowed to run" do
    job = %Oban.Job{args: %{}}
    timeouts = for mod <- ObanWorkers.all(), do: {mod, mod.timeout(job)}
    {slowest, longest} = Enum.max_by(timeouts, &elem(&1, 1))

    assert is_integer(longest), "#{inspect(slowest)} has a non-finite timeout"

    assert Jobs.lifeline_rescue_after() > longest,
           "Lifeline rescues after #{Jobs.lifeline_rescue_after()} ms but " <>
             "#{inspect(slowest)} may run #{longest} ms: a full-length run would be " <>
             "rescued and started twice. Raise Engram.Jobs.lifeline_rescue_after/0."
  end

  test "oban_config hands that value to the Lifeline plugin" do
    assert lifeline_opts() == [rescue_after: Jobs.lifeline_rescue_after()]
  end

  # The live config, not a hand-built list: Oban 2.24 deprecates
  # `Oban.Plugins.Lifeline` for `Oban.Lifeline`, and a config that moves to
  # the new name must still get the explicit rescue_after.
  test "the configured Lifeline gets that value" do
    opts =
      :engram
      |> Application.fetch_env!(Oban)
      |> Jobs.oban_config()
      |> Keyword.fetch!(:plugins)
      |> Enum.find_value(fn
        {mod, opts} when mod in [Oban.Plugins.Lifeline, Oban.Lifeline] -> opts
        _ -> nil
      end)

    assert opts[:rescue_after] == Jobs.lifeline_rescue_after()
  end

  for plugin <- [Oban.Lifeline, {Oban.Lifeline, []}] do
    test "Oban.Lifeline (#{inspect(plugin)}) gets that value too" do
      assert [plugins: [{Oban.Lifeline, opts} | _]] =
               Jobs.oban_config(plugins: [unquote(Macro.escape(plugin))])
               |> Keyword.take([:plugins])

      assert opts[:rescue_after] == Jobs.lifeline_rescue_after()
    end
  end

  # Every deploy replaces the one worker node; a job cut past the 45 s grace
  # stays `executing` until Lifeline rescues it. Attachment verify treats a
  # row pending past 75 min as stuck (log error, and the prod Grafana alert
  # at 4500 s in engram-infra grafana_alerts.tf). A rescue later than that
  # pages on every deploy that cuts a verify and keeps the file 503 longer.
  test "Lifeline rescues a deploy-cut verify before the verify-stuck alert" do
    assert Jobs.lifeline_rescue_after() <
             :timer.seconds(Engram.Attachments.Verify.stuck_after_seconds())
  end

  test "the long workers share one timeout below the rescue" do
    assert Jobs.longest_timeout() < Jobs.lifeline_rescue_after()
  end

  test "a node with plugins: false is left alone" do
    assert Jobs.oban_config(plugins: false) == [plugins: false]
  end
end
