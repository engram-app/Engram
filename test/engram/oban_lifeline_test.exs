defmodule Engram.ObanLifelineTest do
  # Oban.Plugins.Lifeline puts any job still `executing` after `rescue_after`
  # back to `available`. Its default is 60 minutes, and seven workers have a
  # `timeout/1` of exactly 60 minutes (AccountExport, CleanupVault,
  # RotateUserMasterKey, RotateUserDek, MigrateUserProvider, BackfillCrdtState,
  # BackfillCrdtHead). A run that uses its full budget was rescued while
  # still running, and started a second time beside itself.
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

  test "a node with plugins: false is left alone" do
    assert Jobs.oban_config(plugins: false) == [plugins: false]
  end
end
