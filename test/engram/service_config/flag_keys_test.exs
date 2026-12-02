defmodule Engram.ServiceConfig.FlagKeysTest do
  @moduledoc """
  A flags-only key missing from `flag_keys/0` is dropped by the flags parser
  as unknown, so a `false` in the reviewed file is silently ignored and the
  step it guards still runs (engram-infra PR 1972 review). Every flags-only
  key must be a flag key, and every flag key a typed key.
  """
  use ExUnit.Case, async: true

  alias Engram.ServiceConfig.Overrides

  test "every flags-only key is a flag key, and every flag key is typed" do
    assert Overrides.flags_only() -- Overrides.flag_keys() == []
    assert Overrides.flag_keys() -- Overrides.keys() == []
  end

  test "release L's and P's boot-step kill switches are flags-only flag keys" do
    for key <-
          ~w(notes_shape_relax notes_name_unique_build notes_manifest_name_build notes_path_contract)a do
      assert key in Overrides.flags_only(), "#{key} not flags-only"
      assert {:ok, ^key} = Overrides.flag_key(Atom.to_string(key))
      assert :ok = Overrides.validate(key, false)
    end
  end

  test "release M's name_reads kill switch is a flag key with a DB fallback" do
    assert {:ok, :name_reads} = Overrides.flag_key("name_reads")
    refute :name_reads in Overrides.flags_only()
    assert :ok = Overrides.validate(:name_reads, false)
  end

  test "the canvas heal kill switch is a flag key with a DB fallback" do
    assert {:ok, :canvas_shape_heal} = Overrides.flag_key("canvas_shape_heal")
    refute :canvas_shape_heal in Overrides.flags_only()
    assert :ok = Overrides.validate(:canvas_shape_heal, true)
  end

  # `name_reads` and `canvas_shape_heal` each shipped without a flag key, so
  # a flags PR could not flip them (the parser drops unknown keys). Every
  # DataMigration's kill switch, the ServiceConfig key its `enabled?/0`
  # reads, must be a flag key.
  test "every DataMigration kill-switch key is a flag key" do
    keys =
      for path <- Path.wildcard("lib/engram/data_migrations/*.ex"),
          [_, body] <- Regex.scan(~r/def enabled\?(.*?)(?:\n\s*\n|\n\s*@)/s, File.read!(path)),
          [_, key] <- Regex.scan(~r/ServiceConfig\.get\(:(\w+)/, body),
          uniq: true,
          do: String.to_existing_atom(key)

    assert :canvas_shape_heal in keys, "the scan found no kill switches: #{inspect(keys)}"
    assert keys -- Overrides.flag_keys() == []
  end
end
