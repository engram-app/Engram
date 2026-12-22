defmodule Engram.RebuildFlagsTest do
  @moduledoc """
  The rebuild's switch as a flag. Nothing may be paid for unless the reviewed
  flags file says `on`: not the DB row or env left from the v5 pass, not a node
  that has not loaded its flags. async: false: node-wide flags and ledger.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.ServiceFlagsHelpers
  import ExUnit.CaptureLog

  alias Engram.Cache
  alias Engram.Rebuild
  alias Engram.ServiceConfig

  setup do
    ServiceConfig.put_override(:service_overrides_enabled, true)
    Repo.query!("DELETE FROM rebuild_ledger")

    clear = fn ->
      for name <- [:service_overrides, :service_overrides_last_good, :rebuild],
          do: Cache.clear_local(name)
    end

    clear.()
    on_exit(clear)

    # Prod since the v5 pass: the row and the env both say `on`.
    :ok = ServiceConfig.override(:index_rebuild, "on", by: "t")
    ServiceConfig.put_override(:index_rebuild, "on")
    :ok
  end

  defp flags(doc) do
    capture_log(fn -> start_flags(doc) end)
    :ok
  end

  defp row do
    Repo.query!("SELECT value FROM service_overrides WHERE key = 'index_rebuild'").rows
  end

  defp budget!(chunker) do
    Repo.query!("DELETE FROM rebuild_ledger")

    Repo.query!(
      "INSERT INTO rebuild_ledger (id, budget_tokens, spent_tokens, chunker_version, updated_at) VALUES (true, 1000, 0, $1, now())",
      [chunker]
    )

    Cache.clear_local(:rebuild)
  end

  test "keys absent from the file: a v5 build keeps today's mode" do
    flags(%{})
    budget!(5)
    assert Rebuild.mode() == :on
    assert Rebuild.build_versions() |> elem(0) == 5
    assert Rebuild.target_versions() == Rebuild.build_versions()
    # Deploying it writes nothing.
    assert row() == [["on"]]
  end

  test "the flag beats the DB row and the env" do
    flags(%{"index_rebuild" => "dry_run", "chunk_2x" => true})
    budget!(6)
    assert Rebuild.mode() == :dry_run
  end

  test "off as a flag stops a sealed pass" do
    flags(%{"index_rebuild" => "off", "chunk_2x" => true})
    budget!(6)
    assert Rebuild.mode() == :off
  end

  test "chunk_2x without index_rebuild in the file never reads the env's or row's on" do
    flags(%{"chunk_2x" => true})
    budget!(6)
    assert Rebuild.mode() == :off
    assert elem(Rebuild.target_versions(), 0) < 6
  end

  test "a node that has not loaded its flags starts no 2x pass, whatever turns 2x on" do
    use_source({:file, "/nonexistent.json"})
    budget!(6)
    assert Rebuild.mode() == :off

    ServiceConfig.put_override(:chunk_2x, true)
    assert Rebuild.mode() == :off
  end

  test "a node that has not loaded its flags frees no held rotation" do
    ServiceConfig.put_override(:index_rebuild, "off")
    use_source({:file, "/nonexistent.json"})
    assert Rebuild.holding?()
    flags(%{"index_rebuild" => "off"})
    refute Rebuild.holding?()
  end

  test "on as a flag needs a budget sealed for 2x" do
    flags(%{"index_rebuild" => "on", "chunk_2x" => true})
    assert Rebuild.mode() == :off
    budget!(5)
    assert Rebuild.mode() == :off
    budget!(6)
    assert Rebuild.mode() == :on
  end

  test "the pause is a flag and beats a DB row" do
    :ok = ServiceConfig.override(:rebuild_max_disk_percent, 90, by: "t")
    flags(%{"rebuild_max_disk_percent" => 1})
    assert ServiceConfig.get(:rebuild_max_disk_percent, 75) == 1
  end

  # 0.124.0 and older read the switch from the row alone. With a 2x budget
  # sealed and the row still `on`, a rollback to one would start paying.
  test "the seal leaves the row an older release reads at dry_run" do
    flags(%{"index_rebuild" => "dry_run", "chunk_2x" => true})
    assert row() == [["on"]]
    capture_log(fn -> assert {:ok, _} = Rebuild.seal() end)
    assert row() == [["dry_run"]]
    assert Rebuild.sealed?()
  end

  test "without a flags source the row is the switch, and the seal leaves it" do
    :ok = ServiceConfig.override(:index_rebuild, "dry_run", by: "t")
    ServiceConfig.put_override(:chunk_2x, true)
    assert {:ok, _} = Rebuild.seal()
    :ok = ServiceConfig.override(:index_rebuild, "on", by: "t")
    :ok = Rebuild.set_budget(1_000)
    assert row() == [["on"]]
    assert Rebuild.mode() == :on
  end
end
