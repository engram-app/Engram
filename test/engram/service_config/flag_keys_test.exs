defmodule Engram.ServiceConfig.FlagKeysTest do
  @moduledoc """
  A flags-only key missing from `flag_keys/0` is dropped by the flags parser
  as unknown, so a `false` in the reviewed file is silently ignored and the
  step it guards still runs (engram-infra PR 1972 review). Every flags-only
  key must be a flag key, and every flag key a typed key.
  """
  use ExUnit.Case, async: true

  alias Engram.Attachments.RemoteImport
  alias Engram.Attachments.UploadLinks
  alias Engram.ServiceConfig.Overrides

  test "every flags-only key is a flag key, and every flag key is typed" do
    assert Overrides.flags_only() -- Overrides.flag_keys() == []
    assert Overrides.flag_keys() -- Overrides.keys() == []
  end

  test "release L's, P's and R5's boot-step kill switches are flags-only flag keys" do
    for key <-
          ~w(notes_shape_relax notes_name_unique_build notes_manifest_name_build notes_path_contract
             chunks_contract)a do
      assert key in Overrides.flags_only(), "#{key} not flags-only"
      assert {:ok, ^key} = Overrides.flag_key(Atom.to_string(key))
      assert :ok = Overrides.validate(key, false)
    end
  end

  test "release P retired the name_reads kill switch" do
    refute :name_reads in Overrides.flag_keys()
  end

  # Nothing reads `folder_ops` since release Q2 (0.109.0, below the floor).
  # The join reply's `features.folder_ops` stays a hardcoded true.
  test "T1e retired the folder_ops key" do
    refute :folder_ops in Overrides.keys()
    assert Overrides.flag_key("folder_ops") == :error
  end

  test "the MCP upload links flag is a typed flag key with a DB fallback, default off" do
    assert {:ok, :mcp_upload_links} = Overrides.flag_key("mcp_upload_links")
    refute :mcp_upload_links in Overrides.flags_only()
    assert :ok = Overrides.validate(:mcp_upload_links, true)
    assert {:error, _} = Overrides.validate(:mcp_upload_links, "on")
    refute UploadLinks.enabled?()
  end

  test "the MCP upload widget flag is a typed flag key with a DB fallback, default off" do
    assert {:ok, :mcp_upload_widget} = Overrides.flag_key("mcp_upload_widget")
    refute :mcp_upload_widget in Overrides.flags_only()
    assert :ok = Overrides.validate(:mcp_upload_widget, true)
    assert {:error, _} = Overrides.validate(:mcp_upload_widget, "on")
    refute UploadLinks.enabled?(:widget)
  end

  test "the ChatGPT file import flag is a typed flag key with a DB fallback, default off" do
    assert {:ok, :mcp_file_params} = Overrides.flag_key("mcp_file_params")
    refute :mcp_file_params in Overrides.flags_only()
    assert :ok = Overrides.validate(:mcp_file_params, true)
    assert {:error, _} = Overrides.validate(:mcp_file_params, "on")
    refute UploadLinks.enabled?(:file_params)
    refute RemoteImport.enabled?()
  end

  test "the kwsearch repair's off switch is a typed flag key, default on" do
    assert {:ok, :keyword_reconcile} = Overrides.flag_key("keyword_reconcile")
    refute :keyword_reconcile in Overrides.flags_only()
    assert :ok = Overrides.validate(:keyword_reconcile, false)
    assert {:error, _} = Overrides.validate(:keyword_reconcile, "off")
    assert Engram.Workers.ReconcileKeywordIndex.enabled?()
  end

  test "paying to re-embed in that repair is a typed flag key, default off" do
    assert {:ok, :keyword_repair_reembed} = Overrides.flag_key("keyword_repair_reembed")
    assert :ok = Overrides.validate(:keyword_repair_reembed, true)
    assert {:error, _} = Overrides.validate(:keyword_repair_reembed, "on")
    refute Engram.KeywordStore.Tantivy.Unmatched.reembed?()
  end

  # Prod and staging flip keyword reads by a reviewed flags PR (with its
  # revert PR), never by an unreviewed DB row; self-host has no kwsearch.
  test "the keyword read switch is a typed flag key with a DB fallback, default sparse" do
    assert {:ok, :keyword_read} = Overrides.flag_key("keyword_read")
    refute :keyword_read in Overrides.flags_only()
    assert :ok = Overrides.validate(:keyword_read, "tantivy")
    assert :ok = Overrides.validate(:keyword_read, "sparse")
    assert {:error, _} = Overrides.validate(:keyword_read, "on")
    assert Engram.KeywordStore.read() == :sparse
  end

  test "the canvas heal kill switch is a flag key with a DB fallback" do
    assert {:ok, :canvas_shape_heal} = Overrides.flag_key("canvas_shape_heal")
    refute :canvas_shape_heal in Overrides.flags_only()
    assert :ok = Overrides.validate(:canvas_shape_heal, true)
  end

  # Attachments v3 (spec 2026-12-16 section 9): the write flag, the read
  # kill switch and the verify lane's backpressure thresholds are flipped by
  # a reviewed flags PR on prod, a DB row on self-host.
  test "the attachments v3 flags and thresholds are typed flag keys with a DB fallback" do
    for {key, ok, bad} <- [
          {:attachments_v3, true, 1},
          {:attachments_v3_direct_read, false, "off"},
          {:v3_backpressure_age, 600, 0},
          {:v3_backpressure_bytes, 200 * 1024 * 1024 * 1024, -1}
        ] do
      assert {:ok, ^key} = Overrides.flag_key(Atom.to_string(key))
      refute key in Overrides.flags_only()
      assert :ok = Overrides.validate(key, ok)
      assert {:error, _} = Overrides.validate(key, bad)
    end
  end

  # MCP staged uploads (spec 2026-12-18 section 12): default off, flipped by
  # a reviewed flags PR on prod, a DB row on self-host.
  test "the MCP staged uploads flag is a typed flag key with a DB fallback" do
    assert {:ok, :mcp_staged_uploads} = Overrides.flag_key("mcp_staged_uploads")
    refute :mcp_staged_uploads in Overrides.flags_only()
    assert :ok = Overrides.validate(:mcp_staged_uploads, true)
    assert {:error, _} = Overrides.validate(:mcp_staged_uploads, "on")
    assert Engram.ServiceConfig.get(:mcp_staged_uploads, false) == false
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
