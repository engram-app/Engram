defmodule Engram.Workers.CrdtCompactTest do
  @moduledoc """
  (f) The compaction job is gated twice: the `crdt_compaction` flag (off by
  default) and the plugin floor. Until the floor admits only plugins that
  speak `gen` (`CrdtGeneration.min_plugin_version/0`, nil until that release
  exists), no note is compacted, flag or not.

  async: false: the minimum plugin version is application env.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Notes.CrdtGeneration
  alias Engram.PluginVersion
  alias Engram.ServiceConfig
  alias Engram.Workers.CrdtCompact

  setup do
    on_exit(fn -> Application.delete_env(:engram, :crdt_gen_min_plugin) end)
    :ok
  end

  test "off by default" do
    refute CrdtCompact.enabled?()
  end

  test "the flag alone does not enable it while no plugin speaks gen" do
    ServiceConfig.put_override(:crdt_compaction, true)
    assert CrdtGeneration.min_plugin_version() == nil
    refute CrdtCompact.enabled?()
  end

  test "a floor below the first gen-speaking plugin keeps it off" do
    ServiceConfig.put_override(:crdt_compaction, true)
    Application.put_env(:engram, :crdt_gen_min_plugin, bump(PluginVersion.minimum()))
    refute CrdtCompact.enabled?()
  end

  test "flag on and floor at the first gen-speaking plugin enables it" do
    ServiceConfig.put_override(:crdt_compaction, true)
    Application.put_env(:engram, :crdt_gen_min_plugin, PluginVersion.minimum())
    assert CrdtCompact.enabled?()
  end

  test "the floor without the flag keeps it off" do
    Application.put_env(:engram, :crdt_gen_min_plugin, PluginVersion.minimum())
    refute CrdtCompact.enabled?()
  end

  test "compaction_allowed?/1 compares versions, not strings" do
    Application.put_env(:engram, :crdt_gen_min_plugin, "1.9.0")
    assert CrdtGeneration.compaction_allowed?("1.10.0")
    refute CrdtGeneration.compaction_allowed?("1.8.9")
    refute CrdtGeneration.compaction_allowed?("garbage")
  end

  test "a disabled run still succeeds (archive purge only)" do
    assert :ok = perform_job(CrdtCompact, %{})
  end

  defp bump(version) do
    %Version{} = v = Version.parse!(version)
    to_string(%{v | minor: v.minor + 1, patch: 0})
  end
end
