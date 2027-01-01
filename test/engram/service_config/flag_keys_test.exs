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
  alias EngramWeb.UserChannel

  test "every flags-only key is a flag key, and every flag key is typed" do
    assert Overrides.flags_only() -- Overrides.flag_keys() == []
    assert Overrides.flag_keys() -- Overrides.keys() == []
  end

  test "release L's, P's and R5's boot-step kill switches are flags-only flag keys" do
    for key <-
          ~w(notes_shape_relax notes_name_unique_build notes_manifest_name_build notes_path_contract
             chunks_contract index_contract)a do
      assert key in Overrides.flags_only(), "#{key} not flags-only"
      assert {:ok, ^key} = Overrides.flag_key(Atom.to_string(key))
      assert :ok = Overrides.validate(key, false)
    end
  end

  test "the index window's switch and abort are flags-only flag keys" do
    for key <- [:reindex_c3, :index_key_swap, :index_window_abort, :index_window_check] do
      assert key in Overrides.flags_only()
      assert {:ok, ^key} = Overrides.flag_key(Atom.to_string(key))
      assert :ok = Overrides.validate(key, true)
    end
  end

  test "the body audit's trigger is a flags-only boolean, default off" do
    assert {:ok, :body_drift_audit} = Overrides.flag_key("body_drift_audit")
    assert :body_drift_audit in Overrides.flags_only()
    assert :ok = Overrides.validate(:body_drift_audit, true)
    assert {:error, _} = Overrides.validate(:body_drift_audit, "on")
    assert Engram.ServiceConfig.get(:body_drift_audit, false) == false
  end

  test "the repair of listed notes is flags-only, default off, with a checked list" do
    for key <- [:body_repair, :body_repair_notes] do
      assert {:ok, ^key} = Overrides.flag_key(Atom.to_string(key))
      assert key in Overrides.flags_only()
    end

    for mode <- ~w(off dry_run on undo), do: assert(:ok = Overrides.validate(:body_repair, mode))
    assert {:error, _} = Overrides.validate(:body_repair, true)
    hmac = String.duplicate("a", 64)
    assert :ok = Overrides.validate(:body_repair_notes, [hmac])
    assert {:error, _} = Overrides.validate(:body_repair_notes, ["a note"])
  end

  test "the account export's switch is a flags-only boolean" do
    assert {:ok, :account_export} = Overrides.flag_key("account_export")
    assert :account_export in Overrides.flags_only()
    assert :ok = Overrides.validate(:account_export, true)
    assert {:error, _} = Overrides.validate(:account_export, "on")
  end

  test "the new access email's switch is a flags-only boolean, default off" do
    assert {:ok, :new_access_email} = Overrides.flag_key("new_access_email")
    assert :new_access_email in Overrides.flags_only()
    assert :ok = Overrides.validate(:new_access_email, true)
    assert {:error, _} = Overrides.validate(:new_access_email, "on")
    refute Engram.Workers.NewAccessEmail.sending?()
  end

  test "the plugin update email's switch is a flags-only boolean, default off" do
    assert {:ok, :plugin_update_email} = Overrides.flag_key("plugin_update_email")
    assert :plugin_update_email in Overrides.flags_only()
    assert :ok = Overrides.validate(:plugin_update_email, true)
    assert {:error, _} = Overrides.validate(:plugin_update_email, "on")
    refute Engram.PluginRefusals.sending?()
  end

  test "the welcome email's switch is a flags-only boolean, default off" do
    assert {:ok, :welcome_email} = Overrides.flag_key("welcome_email")
    assert :welcome_email in Overrides.flags_only()
    assert :ok = Overrides.validate(:welcome_email, true)
    assert {:error, _} = Overrides.validate(:welcome_email, "on")
    refute Engram.Workers.WelcomeEmail.sending?()
  end

  test "the rebuild's switch and pause are flag keys, the drop's two flags-only" do
    for {key, ok, bad} <- [{:index_rebuild, "dry_run", true}, {:rebuild_max_disk_percent, 1, 0}] do
      assert {:ok, ^key} = Overrides.flag_key(Atom.to_string(key))
      refute key in Overrides.flags_only()
      assert :ok = Overrides.validate(key, ok)
      assert {:error, _} = Overrides.validate(key, bad)
    end

    for key <- [:keyword_vector_drop, :keyword_vector_drop_confirm, :rebuild_report],
        do: assert(key in Overrides.flags_only())
  end

  test "the 4-bit vector's steps are flag keys, the drop's two flags-only, none set by default" do
    for key <- [
          :dense4_add,
          :dense4_write,
          :dense4_fill,
          :dense4_read,
          :dense4_create,
          :dense4_check
        ] do
      assert {:ok, ^key} = Overrides.flag_key(Atom.to_string(key))
      refute key in Overrides.flags_only()
      assert :ok = Overrides.validate(key, true)
      assert {:error, _} = Overrides.validate(key, "on")
      assert Engram.ServiceConfig.get(key, false) == false
    end

    # Qdrant's strict mode refuses a search above either ceiling.
    for {key, max} <- [dense4_oversampling: 4, dense4_hnsw_ef: 512] do
      assert :ok = Overrides.validate(key, max)
      assert {:error, _} = Overrides.validate(key, max + 1)
      assert {:error, _} = Overrides.validate(key, 0)
    end

    assert :ok = Overrides.validate(:dense4_fill_points_per_s, 250)

    # The compare's sample is a share of searches.
    assert {:ok, :dense4_shadow} = Overrides.flag_key("dense4_shadow")
    refute :dense4_shadow in Overrides.flags_only()
    for share <- [0, 0.05, 1], do: assert(:ok = Overrides.validate(:dense4_shadow, share))

    for bad <- [-0.1, 1.1, 50, true],
        do: assert({:error, _} = Overrides.validate(:dense4_shadow, bad))

    assert Engram.ServiceConfig.get(:dense4_shadow, 0) == 0

    for key <- [:dense_vector_drop, :dense_vector_drop_confirm],
        do: assert(key in Overrides.flags_only())
  end

  test "the trashed vectors' wait is a flag key in whole hours, default 0, at most 27 days" do
    assert {:ok, :trashed_vectors_keep_hours} = Overrides.flag_key("trashed_vectors_keep_hours")
    refute :trashed_vectors_keep_hours in Overrides.flags_only()

    for hours <- [0, 1, 648],
        do: assert(:ok = Overrides.validate(:trashed_vectors_keep_hours, hours))

    for bad <- [-1, 649, 1.5, true],
        do: assert({:error, _} = Overrides.validate(:trashed_vectors_keep_hours, bad))

    assert Engram.Indexing.TrashedVectors.keep_hours() == 0
  end

  test "the stamp backfill of old bodies is off by default, and a DB row can set it" do
    assert {:ok, :body_stamp_backfill} = Overrides.flag_key("body_stamp_backfill")
    refute :body_stamp_backfill in Overrides.flags_only()

    for mode <- ~w(off dry_run on),
        do: assert(:ok = Overrides.validate(:body_stamp_backfill, mode))

    assert {:error, _} = Overrides.validate(:body_stamp_backfill, true)
    assert Engram.ServiceConfig.get(:body_stamp_backfill, "off") == "off"
  end

  test "the empty points' switches are flags-only, default off, the confirmation a typed one" do
    for key <- [:empty_point_skip, :empty_point_purge] do
      assert key in Overrides.flags_only()
      assert :ok = Overrides.validate(key, true)
      assert {:error, _} = Overrides.validate(key, "on")
      assert Engram.ServiceConfig.get(key, false) == false
    end

    assert :empty_point_purge_confirm in Overrides.flags_only()
    assert :ok = Overrides.validate(:empty_point_purge_confirm, "no-undo:engram_notes")
    assert {:error, _} = Overrides.validate(:empty_point_purge_confirm, true)
  end

  test "the leftover count's switch is a flags-only boolean, default off" do
    assert {:ok, :body_audit_leftovers} = Overrides.flag_key("body_audit_leftovers")
    assert :body_audit_leftovers in Overrides.flags_only()
    assert :ok = Overrides.validate(:body_audit_leftovers, true)
    assert {:error, _} = Overrides.validate(:body_audit_leftovers, "on")
    assert Engram.ServiceConfig.get(:body_audit_leftovers, false) == false
  end

  test "the old-body copy's trigger is a flags-only mode, default off" do
    assert {:ok, :body_keep} = Overrides.flag_key("body_keep")
    assert :body_keep in Overrides.flags_only()
    for mode <- ~w(off dry_run on), do: assert(:ok = Overrides.validate(:body_keep, mode))
    assert {:error, _} = Overrides.validate(:body_keep, true)
    assert Engram.ServiceConfig.get(:body_keep, "off") == "off"
  end

  test "the tool folder cleanup's trigger is a flags-only mode, default off" do
    assert :tool_folder_cleanup in Overrides.flags_only()

    for mode <- ~w(off dry_run on),
        do: assert(:ok = Overrides.validate(:tool_folder_cleanup, mode))

    assert {:error, _} = Overrides.validate(:tool_folder_cleanup, true)
    assert Engram.ServiceConfig.get(:tool_folder_cleanup, "off") == "off"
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

  test "the paged vault tree flag is a typed flag key with a DB fallback, default off" do
    assert {:ok, :paged_vault_tree} = Overrides.flag_key("paged_vault_tree")
    refute :paged_vault_tree in Overrides.flags_only()
    assert :ok = Overrides.validate(:paged_vault_tree, true)
    assert {:error, _} = Overrides.validate(:paged_vault_tree, "on")
    assert UserChannel.features().paged_vault_tree == false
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

  test "the flag that keeps old tool names for ChatGPT is a typed flag key with a DB fallback" do
    assert {:ok, :mcp_chatgpt_old_tools} = Overrides.flag_key("mcp_chatgpt_old_tools")
    refute :mcp_chatgpt_old_tools in Overrides.flags_only()
    assert :ok = Overrides.validate(:mcp_chatgpt_old_tools, false)
    assert {:error, _} = Overrides.validate(:mcp_chatgpt_old_tools, "off")
  end

  test "the search and fetch flag is a typed flag key with a DB fallback, default off" do
    assert {:ok, :mcp_search_fetch} = Overrides.flag_key("mcp_search_fetch")
    refute :mcp_search_fetch in Overrides.flags_only()
    assert {:error, _} = Overrides.validate(:mcp_search_fetch, "on")
    refute Engram.MCP.Citations.enabled?()
  end

  test "the ChatGPT file import flag is a typed flag key with a DB fallback, default off" do
    assert {:ok, :mcp_file_params} = Overrides.flag_key("mcp_file_params")
    refute :mcp_file_params in Overrides.flags_only()
    assert :ok = Overrides.validate(:mcp_file_params, true)
    assert {:error, _} = Overrides.validate(:mcp_file_params, "on")
    assert {:ok, :mcp_images} = Overrides.flag_key("mcp_images")
    assert :ok = Overrides.validate(:mcp_images, true)
    assert {:ok, :mcp_vault_index} = Overrides.flag_key("mcp_vault_index")
    refute Engram.MCP.VaultIndex.enabled?()
    assert {:ok, :mcp_bulk_properties} = Overrides.flag_key("mcp_bulk_properties")
    refute Engram.MCP.BulkProperties.enabled?()
    assert {:ok, :mcp_mentions} = Overrides.flag_key("mcp_mentions")
    assert {:ok, :mcp_profile} = Overrides.flag_key("mcp_profile")
    refute Engram.MCP.Mentions.enabled?()
    refute Engram.MCP.Profile.enabled?()
    assert {:ok, :mcp_skills} = Overrides.flag_key("mcp_skills")
    refute Engram.MCP.Skills.enabled?()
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

  test "the keyword write stop is a typed flag key with a DB fallback, default on" do
    assert {:ok, :keyword_sparse_write} = Overrides.flag_key("keyword_sparse_write")
    refute :keyword_sparse_write in Overrides.flags_only()
    assert :ok = Overrides.validate(:keyword_sparse_write, false)
    assert {:error, _} = Overrides.validate(:keyword_sparse_write, "off")
    assert Engram.KeywordStore.sparse_written?()
  end

  test "the canvas heal kill switch is a flag key with a DB fallback" do
    assert {:ok, :canvas_shape_heal} = Overrides.flag_key("canvas_shape_heal")
    refute :canvas_shape_heal in Overrides.flags_only()
    assert :ok = Overrides.validate(:canvas_shape_heal, true)
  end

  test "the duplicate index path heal is a flag key with a DB fallback, default off" do
    assert {:ok, :index_duplicate_heal} = Overrides.flag_key("index_duplicate_heal")
    refute :index_duplicate_heal in Overrides.flags_only()
    assert :ok = Overrides.validate(:index_duplicate_heal, true)
    refute Engram.Workers.RecheckIndexDuplicates.heal_enabled?()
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

  # MCP direct downloads (spec 2026-12-24): same rollout as staged uploads.
  test "the MCP direct downloads flag is a typed flag key with a DB fallback" do
    assert {:ok, :mcp_direct_downloads} = Overrides.flag_key("mcp_direct_downloads")
    refute :mcp_direct_downloads in Overrides.flags_only()
    assert :ok = Overrides.validate(:mcp_direct_downloads, true)
    assert {:error, _} = Overrides.validate(:mcp_direct_downloads, "on")
    assert Engram.ServiceConfig.get(:mcp_direct_downloads, false) == false
  end

  # Body-once B3 (#3038): flipped by a reviewed flags PR on prod, a DB row on
  # self-host, and inert without `body_from_state`.
  test "the body write stop is a typed flag key with a DB fallback, default off" do
    assert {:ok, :body_write_stop} = Overrides.flag_key("body_write_stop")
    refute :body_write_stop in Overrides.flags_only()
    assert :ok = Overrides.validate(:body_write_stop, true)
    assert {:error, _} = Overrides.validate(:body_write_stop, "on")
    refute Engram.Notes.BodyWrite.on?()
  end

  # Engram#3052: a note write's folder copy, same shape as the body write stop.
  test "the folder copy write stop is a typed flag key with a DB fallback, default off" do
    assert {:ok, :folder_copy_write_stop} = Overrides.flag_key("folder_copy_write_stop")
    refute :folder_copy_write_stop in Overrides.flags_only()
    assert :ok = Overrides.validate(:folder_copy_write_stop, true)
    assert {:error, _} = Overrides.validate(:folder_copy_write_stop, "on")
    refute Engram.Notes.FolderCopy.stop?()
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

  # The flags file's keys are @flags, the typed keys are @types: two lists
  # that drifted (kwsearch_write_gens was typed, so a DB row worked, but the
  # flags parser dropped it as unknown and staging kept writing gen 1). A
  # new typed key must be a flag key, or be listed here as DB-only on purpose.
  @db_only ~w(attachment_name_key_max_fixed attachment_write_stop backfill_max_queue_ms
              backfill_max_xact_s embed_daily_ceiling file_times_backfill folder_post_filter_ids
              inactivity_delete_cap_per_run inactivity_delete_grace_days
              inactivity_email_cap_per_run inactivity_soft_delete
              keyword_reconcile keyword_refresh keyword_refresh_backlog
              keyword_shadow_permille link_rewrite name_terms_backfill_max_rows
              name_terms_backfill_writes_per_s name_terms_folder_slots name_terms_folder_weight_pct
              name_terms_search name_terms_title_weight_pct note_name_backfill_max_rows
              note_name_backfill_writes_per_s note_name_key_max_fixed note_path_blank_max_fixed
              orphan_sweep payload_backfill payload_backfill_points_per_min
              tenant_idf)a

  test "every typed key is a flag key unless listed as DB-only" do
    missing = (Overrides.keys() -- Overrides.flag_keys()) -- @db_only

    assert missing == [],
           "typed but not flag keys (add to @flags or @db_only): #{inspect(missing)}"

    assert @db_only -- Overrides.keys() == [], "stale @db_only entries"
  end

  test "kwsearch generations and ranking knobs are flag keys that validate" do
    for {key, ok, bad} <- [
          {:kwsearch_write_gens, "1,2", "3"},
          {:kwsearch_read_gen, 2, 3},
          {:kwsearch_w_quoted_pct, 100, 401},
          {:kwsearch_w_adjacent_pct, 0, -1},
          {:kwsearch_merged_avg_pct, 100, 99},
          {:kwsearch_body_avg_pct, 400, 401},
          {:fusion_rrf_k, 60, 0},
          {:fusion_keyword_weight_pct, 100, 1_001},
          {:fusion_exact_keyword_weight_pct, 100, "x"}
        ] do
      assert {:ok, ^key} = Overrides.flag_key(Atom.to_string(key))
      refute key in Overrides.flags_only()
      assert :ok = Overrides.validate(key, ok)
      assert {:error, _} = Overrides.validate(key, bad)
    end
  end
end
