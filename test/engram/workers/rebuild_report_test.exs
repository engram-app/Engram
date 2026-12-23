defmodule Engram.Workers.RebuildReportTest do
  # async: false: raises the global log level and reads the one ledger row.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import ExUnit.CaptureLog

  alias Engram.Rebuild
  alias Engram.ServiceConfig
  alias Engram.Workers.RebuildReport

  setup do
    level = Logger.level()
    Logger.configure(level: :info)
    Repo.query!("DELETE FROM rebuild_ledger")
    Engram.Cache.clear_local(:rebuild)

    on_exit(fn ->
      Logger.configure(level: level)
      Engram.Cache.clear_local(:rebuild)
    end)

    user = insert(:user)
    vault = insert(:vault, user: user)

    note =
      insert(:note,
        user: user,
        vault: vault,
        path: "Secret/plan.md",
        chunker_version: 5,
        keyword_version: -5
      )

    %{user: user, note: note}
  end

  defp report do
    {_, metadata} =
      with_log_metadata(fn -> assert :ok = perform_job(RebuildReport, %{}) end)

    metadata
  end

  # What the line carries, whatever the formatter prints.
  defp with_log_metadata(fun) do
    handler = :rebuild_report_test
    :ok = :logger.add_handler(handler, __MODULE__, %{config: %{pid: self()}})
    log = capture_log(fun)
    :ok = :logger.remove_handler(handler)

    receive do
      {:report, metadata} -> {log, metadata}
    after
      0 -> {log, nil}
    end
  end

  def log(%{msg: {:string, "rebuild report"}, meta: meta}, %{config: %{pid: pid}}),
    do: send(pid, {:report, meta})

  def log(_event, _config), do: :ok

  test "off by default: reads and logs nothing" do
    assert report() == nil
  end

  test "counts, versions and settings, and nobody's id", %{user: user, note: note} do
    ServiceConfig.put_override(:rebuild_report, true)
    :ok = Rebuild.set_budget(115_000_000)
    meta = report()

    assert meta.notes =~ "5,-5=1"
    assert meta.budget_tokens == 115_000_000
    assert meta.spent_tokens == 0
    # 100M voyage-4-large tokens at $0.12 per million: the budget less 15%.
    assert meta.estimate_usd == 12.0
    assert meta.sealed == true
    assert meta.skipped == 0
    assert meta.nodes =~ ~r/^mode=\w+ build=\d,\d target=\d,\d .*: 1$/

    printed = inspect(Map.take(meta, ~w(nodes notes planners skipped)a))
    for private <- [user.id, note.id, note.vault_id, "Secret"], do: refute(printed =~ private)
    refute printed =~ Atom.to_string(node())
  end
end
