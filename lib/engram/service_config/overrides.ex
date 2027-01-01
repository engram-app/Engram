defmodule Engram.ServiceConfig.Overrides do
  @moduledoc """
  Runtime overrides of an allowlist of config keys, stored in the global
  `service_overrides` table and read through `Engram.ServiceConfig.get/2`.

  Why: a TF env flip plus the ECS rollout measured 6m46s to 8m49s after
  merge, and while it rolls old and new tasks serve side by side. A row here
  moves every node within seconds and a task booted later reads the same
  row, so there is no split brain between old and new tasks. The keys left
  are the rebuild switch (`index_rebuild`, a flag key) and the v5 step not
  taken yet (`tenant_idf`), plus the data migrations' kill switches
  (`file_times_backfill`, `attachment_name_key`): every data migration
  added since 2026-11-06 has one (`docs/context/data-migrations-ledger.md`).
  Retired ledgers' keys are gone (`note_body_columns_null*`, and in release J
  `note_folder_hash_null*`, `explicit_folder_reconcile`,
  `folder_marker_delete*`, and the marker stop's `folder_marker_stop`): a row
  left under one is ignored with the warning below.

  ## Reads

  The whole table (a handful of rows) is one `Engram.Cache` entry per node,
  `:service_overrides`, TTL 15s. A write evicts it on this node and, through
  `Engram.Cluster.CacheSync`, on every peer; the TTL bounds a lost eviction
  (and a raw-SQL edit, which evicts nothing).

  Outside a transaction the load runs in a short-lived task with a 2s
  budget, so a hung database never blocks a Qdrant call for longer; inside
  one it reads on the caller's connection. Neither path raises. On a
  failed load the node keeps the overrides it last read
  (`:service_overrides_last_good`) and retries after the TTL; a node that has
  never read the table falls back to env. Keeping the last read values
  rather than env is deliberate: a DB blip must not flip one node back to
  env while its peers keep the override.

  A row whose key is not in `keys/0` (a key a later or earlier release
  allows, e.g. a retired v5 flag written by an old node mid-rollout) is
  ignored, with one warning per node per distinct set of such keys.

  ## Writes

  `put/3` and `delete/2` validate the key against `keys/0` and the value
  against its type, log key, old and new value and the operator, then evict
  cluster-wide. Values are booleans, short enums and bounded numbers, so nothing logged is a
  secret.

  ## Flags

  The keys in `flag_keys/0` are also read from the reviewed flags file
  (`Engram.ServiceConfig.Flags`, `docs/context/service-flags.md`). `fetch/1`
  is the one place precedence lives. Where a flags source is configured
  (prod, staging) a flag key reads flag, then env: a DB row for it is ignored
  (one warning per key per node) and `put/3` and `delete/2` refuse it with
  `{:error, :managed_by_flags}`. Every other key, and every key on self-host,
  reads DB row, then env. `flags_only/0` (`paused_accounts` and the boot steps' kill
  switches) never take a DB row.
  """

  import Ecto.Query

  alias Engram.Cache
  alias Engram.KeywordStore.DropOrder
  alias Engram.Logger.Metadata
  alias Engram.Notes.BodyRepair
  alias Engram.Repo
  alias Engram.ServiceConfig.Flags

  require Logger

  @types %{
    tenant_idf: :boolean,
    index_rebuild: {:enum, ~w(off dry_run on)},
    keyword_refresh: :boolean,
    # The kwsearch reconcile's kill switch, and the shadow compare's sample
    # rate in per mille (search storage roadmap P2; review M1).
    keyword_reconcile: :boolean,
    keyword_shadow_permille: {:integer, 0..1000},
    # The store keyword searches read (`Engram.KeywordStore.read/0`): a flag
    # key, so prod moves by a reviewed flags PR. Reads kwsearch only while
    # the feed is on; kwsearch errors fall back to the sparse store.
    keyword_read: {:enum, ~w(sparse tantivy)},
    # false stops the Qdrant keyword vector writes; ignored unless reads are
    # `tantivy` (`Engram.KeywordStore.sparse_written?/0`).
    keyword_sparse_write: :boolean,
    # kwsearch index generations: written (one feed row per listed gen) and
    # read (`Engram.KeywordStore.Tantivy.Gens`). A new format loads as a new
    # generation beside the served one; switching reads is `kwsearch_read_gen`.
    kwsearch_write_gens: {:enum, Engram.KeywordStore.Tantivy.Gens.write_gens_values()},
    kwsearch_read_gen: {:integer, 1..2},
    keyword_refresh_backlog: {:integer, 0..1_000_000},
    # The `n` backfill (`ReconcileNotePayloads`): kill switch and pace.
    payload_backfill: :boolean,
    payload_backfill_points_per_min: {:integer, 1..100_000},
    rebuild_max_disk_percent: {:integer, 1..100},
    # Doubled chunk sizes, chunker version 6 (`Engram.Parsers.Markdown`), and
    # the version rebuild's Voyage tokens a minute (`Engram.Rebuild`).
    chunk_2x: :boolean,
    rebuild_tokens_per_minute: {:integer, 1_000..10_000_000},
    # Emergency plugin-version floor (`Engram.PluginVersion.effective_minimum/0`)
    # and its kill switch (absent = on; false = every lock is ignored). The lock
    # value is a validated JSON map, never free-form.
    plugin_floor: :plugin_lock,
    plugin_floor_enabled: :boolean,
    file_times_backfill: :boolean,
    folder_table_backfill: :boolean,
    # Every paced backfill chain's pressure gate (`Engram.Backfill.Throttle`).
    backfill_max_queue_ms: {:integer, 1..60_000},
    backfill_max_xact_s: {:integer, 1..86_400},
    # `name_terms` backfill kill switch and the search leg's (`Engram.Search.NameTerms`).
    name_terms_backfill: :boolean,
    name_terms_search: :boolean,
    # Its pace: refs per hop and refs a second (`BackfillNameTerms`).
    name_terms_backfill_max_rows: {:integer, 1..100_000},
    name_terms_backfill_writes_per_s: {:integer, 1..10_000},
    # The name leg's fusion weights (percent of a Qdrant leg's) and its cap on
    # folder-only page slots (`Engram.Search.NameTerms.weights/0`), tuned by the
    # search-quality eval without a deploy.
    name_terms_title_weight_pct: {:integer, 0..1_000},
    name_terms_folder_weight_pct: {:integer, 0..1_000},
    name_terms_folder_slots: {:integer, 0..1_000},
    # kwsearch word-pair weights in percent, 0 = off (kwsearch refuses over
    # 400): `Engram.KeywordStore.Tantivy.Ranking.weights/0`.
    kwsearch_w_quoted_pct: {:integer, 0..400},
    kwsearch_w_adjacent_pct: {:integer, 0..400},
    # Hybrid fusion (`Engram.Search.Fusion`): the RRF k every fusion uses and
    # the keyword leg's weight (percent of the dense leg's) per query shape.
    fusion_rrf_k: {:integer, 1..1_000},
    fusion_keyword_weight_pct: {:integer, 0..1_000},
    fusion_exact_keyword_weight_pct: {:integer, 0..1_000},
    # kwsearch v2 ranking knobs (`Engram.KeywordStore.Tantivy.Ranking`), in
    # percent; the ranges are kwsearch's own bounds (`shard::Rank`).
    kwsearch_merged_avg_pct: {:integer, 100..400},
    kwsearch_body_avg_pct: {:integer, 100..400},
    # A search's folder scope past this many notes (and 1/8 of the vault)
    # post-filters instead of sending its ids (`NoteFilter.post_filter_ids/0`,
    # default 1,024). At `Qdrant.max_note_ids/0` (10,240) or more: off.
    folder_post_filter_ids: {:integer, 1..1_000_000},
    # The `NoteName` backfill (`BackfillNoteNames`): kill switch, rows per hop, rows a second.
    note_name_backfill: :boolean,
    note_name_backfill_max_rows: {:integer, 1..100_000},
    note_name_backfill_writes_per_s: {:integer, 1..10_000},
    # `Engram.Workers.InactivityCleanup` (#2566): the soft-delete kill switch
    # (default on) and the days between the final notice and the delete.
    inactivity_soft_delete: :boolean,
    inactivity_delete_grace_days: {:integer, 0..365},
    # Most notices one sweep run mails (#3117, default 1,000); the rest wait a day.
    inactivity_email_cap_per_run: {:integer, 0..100_000},
    # Most accounts each delete rung removes per run (default 1,000); 0 stops both.
    inactivity_delete_cap_per_run: {:integer, 0..100_000},
    # The `NoteMeta` migration's kill switch (title/tags/links rule heal), default off.
    note_meta_backfill: :boolean,
    # F4 canvas heal (`Engram.Notes.CanvasHeal`): the bind-time heal and the
    # `CanvasShape` sweep, default off (prod needs the owner's yes).
    canvas_shape_heal: :boolean,
    # `Engram.Workers.ProjectVaultIndex`: remove a note's extra index paths
    # (#3216), default off (prod needs the owner's yes).
    index_duplicate_heal: :boolean,
    # `Engram.Notes.DriftedBody`: the history copy before a save replaces text
    # only the stored body holds. Default ON; off is the kill switch.
    drifted_body_copy: :boolean,
    # Direct-to-S3 client-sealed attachments (Engram #2896,
    # `Engram.Attachments.Direct.enabled?/0`), default OFF: the kill switch.
    # Off, direct start refuses every file `via: "server"` and
    # download-targets answers every row so; sessions already started still
    # finish. Turn on only once every node runs the direct routes.
    direct_attachments: :boolean,
    # The web app reads the vault tree in pages into a copy in the browser
    # (spec 2026-12-24), default OFF: off, it reads the whole tree in one
    # reply. Turn on only once every node has the `/vault/tree/page` routes.
    paged_vault_tree: :boolean,
    # MCP upload links (spec 2026-12-18, `Engram.Attachments.UploadLinks.enabled?/0`),
    # default OFF: off, `create_upload_link` is unlisted and refused, redeem
    # answers 410 and a live link session's next call 401.
    mcp_upload_links: :boolean,
    # The MCP Apps upload widget (spec 2026-12-18 section 6,
    # `UploadLinks.enabled?(:widget)`), default OFF and only effective with
    # `mcp_upload_links` on: off, `create_upload_link` carries no `_meta.ui`,
    # its result no token for a view, and `resources/read` refuses `ui://`.
    mcp_upload_widget: :boolean,
    # The ChatGPT file import (spec 2026-12-18 section 7,
    # `UploadLinks.enabled?(:file_params)`), default OFF and only
    # effective with `mcp_upload_links` on and `STORAGE_STAGING_BUCKET` set
    # (`RemoteImport.enabled?/0`); files over the single request also need
    # `mcp_staged_uploads`. Off, `import_chat_files` is
    # unlisted and refused, and queued imports end `disabled`.
    mcp_file_params: :boolean,
    # `read_notes` on one image path also returns the picture
    # (`Engram.MCP.Images`), default OFF.
    mcp_images: :boolean,
    # A folder's `_index.md` in vault lists, folder lists and saves
    # (`Engram.MCP.VaultIndex`), default OFF.
    mcp_vault_index: :boolean,
    # One property change over many notes, with a preview
    # (`Engram.MCP.BulkProperties`), default OFF.
    mcp_bulk_properties: :boolean,
    # Engram's skills over the MCP skills extension (`Engram.MCP.Skills`),
    # default OFF: not declared, not listed, not readable.
    mcp_skills: :boolean,
    # ChatGPT's @ picker (`Engram.MCP.Mentions`), default OFF: not declared, not
    # listed, refused.
    mcp_mentions: :boolean,
    # ChatGPT's account label (`Engram.MCP.Profile`), default OFF: unlisted, refused.
    mcp_profile: :boolean,
    # The tool names replaced by the 15-tool list stay listed for ChatGPT
    # (`Engram.MCP.Tools.wire_replaced/0`), default ON. Off once OpenAI has
    # approved every new tool of the published plugin.
    mcp_chatgpt_old_tools: :boolean,
    # `search` and `fetch` for ChatGPT (`Engram.MCP.Citations.enabled?/0`),
    # default OFF: off, both are unlisted and refused.
    mcp_search_fetch: :boolean,
    # Attachment format v3 (spec 2026-12-16 sections 6 and 9).
    # `attachments_v3`, the write flag, default OFF (`Direct.v3_enabled?/0`):
    # off, no advert of 3 and start answers a v3 file `format_unsupported`;
    # open v3 sessions finish and v3 rows are still served and verified.
    # `attachments_v3_direct_read`, the read kill switch, default on
    # (`Direct.direct_read?/0`): off, every v3 download target is
    # `via: "server"`. The v3 verify lane's backpressure thresholds
    # (`Engram.Attachments.VerifyLane`): the oldest available job's wait in
    # seconds (default 600) and the available jobs' summed plaintext bytes
    # (default 200 GiB); past either, a new v3 file goes v2.
    attachments_v3: :boolean,
    attachments_v3_direct_read: :boolean,
    v3_backpressure_age: {:integer, 1..86_400},
    v3_backpressure_bytes: {:integer, 0..17_592_186_044_416},
    # MCP staged direct uploads (spec 2026-12-18 section 12), default OFF
    # (`Engram.Attachments.Direct.staged_enabled?/0`): off, the MCP tool
    # offers no staged section and staged start answers
    # `staged_unavailable/disabled`; open staged sessions still complete and
    # seal. Also off while `STORAGE_STAGING_BUCKET` is unset.
    mcp_staged_uploads: :boolean,
    # MCP direct downloads (spec 2026-12-24,
    # `Engram.Attachments.DownloadCopies.enabled?/0`), default OFF: off, the
    # download tools name `GET /api/attachments/*path`; live copies still
    # expire. Also off while `STORAGE_STAGING_BUCKET` is unset. Turn on only
    # once the staging bucket's policy lets a presigned GET read `downloads/`.
    mcp_direct_downloads: :boolean,
    # Format 1 attachments re-sealed as format 2
    # (`Engram.DataMigrations.AttachmentReseal`), default OFF. On, it takes
    # `attachment_reseal_scope`'s users: `admins` (the default, operators
    # included) or `all`.
    # `attachment_reseal_undo` (default off) puts re-sealed files back while
    # their old object is kept, and holds the re-seal.
    attachment_reseal: :boolean,
    attachment_reseal_scope: {:enum, ~w(admins all)},
    attachment_reseal_per_s: {:integer, 1..20},
    attachment_reseal_undo: :boolean,
    # The daily embed token ceiling's kill switch (`Engram.EmbedCeiling`),
    # default on; off is the uncapped behaviour from before it.
    embed_daily_ceiling: :boolean,
    # Rename link rewrites (`RewriteNoteLinks.enabled?/0`), default on: off,
    # queued rewrites snooze, none is dropped.
    link_rewrite: :boolean,
    # `Engram.Workers.OrphanSweep.enabled?/0`, default on: off, the daily
    # sweep returns before any pass (no Qdrant, S3 or DB deletes).
    orphan_sweep: :boolean,
    # S6 step 6: the attachment name key fill ledger, kill switch and pace.
    attachment_name_key: :boolean,
    attachment_name_key_max_fixed: {:integer, 1..1_000_000},
    # The note name key fill ledger (`DataMigrations.NoteNameKey`), kill
    # switch and pace. Names-only reads wait on it (`Location.names_only?/0`).
    note_name_key: :boolean,
    note_name_key_max_fixed: {:integer, 1..1_000_000},
    # T2d: the live-note path blanking ledger (`DataMigrations.NotePathBlank`),
    # kill switch (ships off) and pace.
    note_path_blank: :boolean,
    note_path_blank_max_fixed: {:integer, 1..1_000_000},
    # S6 step 1b: the root folder reference fill (`DataMigrations.RootRefs`).
    root_refs: :boolean,
    # S6 step 6 phase 2: folder renames leave attachments in place (kill switch).
    attachment_write_stop: :boolean,
    # SaaS only (`Engram.Logs`): true, `POST /api/logs` writes no `client_logs`
    # rows; lines still ship to Loki. Default off. CI and self-host always
    # write, whatever this says.
    client_logs_stop_writes: :boolean,
    # Release K's owner-run boot drop of the folder path hash
    # (`Engram.Release.FolderHashDrop`), default on. Flag-owned: the step reads
    # the flags source once at boot, before the reader starts.
    folder_path_hash_drop: :boolean,
    # Release L's owner-run boot steps (`Engram.Release.NotesPathExpand`),
    # flag-owned the same way, all default on: the shape check relax, the name
    # collision guard build (`notes_name_live`; release P's drop waits for it)
    # and the manifest name index build.
    notes_shape_relax: :boolean,
    notes_name_unique_build: :boolean,
    notes_manifest_name_build: :boolean,
    # Release P's owner-run boot drop of the live `notes.path_*` indexes
    # and link-key columns (`Engram.Release.NotesPathContract`), default on.
    # Flag-owned: the step reads the flags source once at boot.
    notes_path_contract: :boolean,
    # Release R5's owner-run boot drop of the `chunks` table
    # (`Engram.Release.ChunksContract`), default on. Flag-owned the same way.
    chunks_contract: :boolean,
    # SQL phase 2 T2a's owner-run boot step (`Engram.Release.IndexContract`):
    # old index drops, default on.
    index_contract: :boolean,
    # The one-off `pg_repack` of `notes` (`Engram.Release.NotesRepack`),
    # flags-only, default OFF: `true` lets the run start, `false` or absent
    # aborts a running one.
    notes_repack: :boolean,
    # The one-off REINDEX of SQL phase 2 batch C3 (`Engram.Release.IndexWindow`),
    # flags-only, default OFF, same rules as `notes_repack`.
    reindex_c3: :boolean,
    # The window's `name_terms`/`chunk_points` primary key swap
    # (`IndexContract.swap_keys/1`), flags-only, default OFF.
    index_key_swap: :boolean,
    # Stops every `IndexWindow` step, whatever its own switch says. A key of
    # its own so the abort PR never touches the trigger PR's lines.
    index_window_abort: :boolean,
    index_window_check: :boolean,
    # Release N's note path write stop (`Engram.Notes.PathWrites.stop?/0`),
    # flags-only, default on: `false` writes `notes.path_*` again, until
    # release P's drop has run (then ignored).
    path_write_stop: :boolean,
    # `Engram.Workers.AnalyticsEventsPrune`'s 90-day retention of the
    # high-volume raw events, flags-only, default on: `false` keeps them
    # two years like every other event.
    analytics_raw_retention: :boolean,
    # `Engram.Workers.TrashPurgeOwner`, the hard delete of notes past the trash
    # window (`Engram.Trash`), and its daily sweep `Engram.Workers.TrashPurge`,
    # flags-only, default OFF.
    trash_purge: :boolean,
    # `Engram.Workers.CrdtCompact`, the rebuild of bloated CRDT docs as a new
    # lineage generation, flags-only, default OFF. Also refuses to run until
    # the plugin floor admits only plugins that speak `gen`
    # (`Engram.Notes.CrdtGeneration.compaction_allowed?/1`).
    crdt_compaction: :boolean,
    # `Engram.Workers.NormalizeFrontmatter`, the off-peak rewrite of stored
    # frontmatter into the canonical form (#3065), flags-only, default OFF.
    # Stays off until the plugin that renders with the shared serializer is
    # live and adopted (Trap 0b, `crdt-bloat-measurement-traps.md`).
    frontmatter_normalize: :boolean,
    # SQL phase 2 B1 (`Engram.Notes.BodyShadow`): body reads sampled per
    # 1,000 for the derived-text shadow compare. Default 0: off (the kill
    # switch). Metrics only, never changes a read.
    body_shadow_permille: {:integer, 0..1000},
    # The one-off full body audit (`Engram.Workers.BodyDriftAuditRun`),
    # flags-only, default OFF: `true` runs it once, `false` or absent stops a
    # running one after the note in hand and re-arms it.
    body_drift_audit: :boolean,
    # Whether that audit also counts leftover properties
    # (`Engram.Notes.LeftoverProperties`), flags-only, default OFF. Turning it
    # on starts the audit over; off never does.
    body_audit_leftovers: :boolean,
    # Old stored bodies into version history (`Engram.Workers.BodyKeepRun`),
    # flags-only, default OFF: `dry_run` counts, `on` copies.
    body_keep: {:enum, ~w(off dry_run on)},
    # Stored `node_modules`-like empty folders (`Engram.Workers.ToolFolderCleanup`),
    # flags-only, default OFF: `dry_run` counts, `on` deletes.
    tool_folder_cleanup: {:enum, ~w(off dry_run on)},
    # SQL phase 2 B2 (`Engram.Notes.BodyRead`): note text reads derive from
    # the CRDT state instead of decrypting `content_ct`. Default false (the
    # kill switch); writes still store both columns.
    body_from_state: :boolean,
    # The one-off drop of the stored keyword vectors
    # (`Engram.Workers.DropKeywordVectors`), flags-only, NO undo: the order
    # (collection and backup) and, apart from it, the confirmation.
    keyword_vector_drop: :vector_drop_order,
    keyword_vector_drop_confirm: :vector_drop_confirm,
    # The move from 16-bit to 4-bit dense vectors
    # (`docs/context/qdrant-4bit-vectors.md`), in rollout order, all default
    # OFF: add the vector, write both, copy the old points (and its pace),
    # search it (and how widely), create new collections with it.
    dense4_add: :boolean,
    dense4_write: :boolean,
    dense4_fill: :boolean,
    dense4_fill_points_per_s: {:integer, 1..5_000},
    dense4_read: :boolean,
    dense4_oversampling: {:integer, 1..4},
    dense4_hnsw_ef: {:integer, 1..512},
    dense4_create: :boolean,
    # The share of live searches compared on both vectors, before
    # `dense4_read` goes on (`Engram.Search.Dense4Shadow`). Default 0: off.
    # Metrics only, never changes a search.
    dense4_shadow: :share,
    # The same compare on stored points of the larger accounts
    # (`Engram.Workers.CheckDense4`), default OFF: `true` runs it once.
    dense4_check: :boolean,
    # The one-off drop of the 16-bit vectors (`Engram.Workers.DropDenseVectors`),
    # flags-only, NO undo: the order and its confirmation.
    dense_vector_drop: :vector_drop_order,
    dense_vector_drop_confirm: :vector_drop_confirm,
    # Hours a trashed note keeps its vectors, so a restore embeds nothing
    # (`Engram.Indexing.TrashedVectors`). Default 0: they go with the delete. At
    # most 27 days: the trash purge (28 days) deletes them note by note.
    trashed_vectors_keep_hours: {:integer, 0..648},
    # Points that hold no vector (`Engram.Indexing.EmptyPoints`), flags-only,
    # default OFF: stop writing them; count, then with the confirmation
    # delete, the stored ones (`Engram.Workers.PurgeEmptyPoints`).
    empty_point_skip: :boolean,
    empty_point_purge: :boolean,
    empty_point_purge_confirm: :vector_drop_confirm,
    # `Engram.Workers.RebuildReport`'s hourly state line, flags-only,
    # default OFF.
    rebuild_report: :boolean,
    # The account export (`Engram.Accounts.Export.enabled?/0`), flags-only,
    # default OFF: off hides the button, refuses every endpoint and stops a
    # running export at its next part. Self-host reads `ACCOUNT_EXPORT_ENABLED`.
    account_export: :boolean,
    # The "new device" and "new API key" emails, and the time in the "app is
    # connected" one (`Engram.Workers.NewAccessEmail`), flags-only, default OFF.
    new_access_email: :boolean,
    # The "your plugin is too old to sync" email (`Engram.PluginRefusals`),
    # flags-only, default OFF: off only logs who is due.
    plugin_update_email: :boolean,
    # The welcome email (`Engram.Workers.WelcomeEmail`), flags-only, default OFF.
    welcome_email: :boolean,
    # B3 (`Engram.Notes.BodyWrite`): saves stop storing the text of a note its
    # state gives back. Default false; no effect unless `body_from_state` is on.
    body_write_stop: :boolean,
    # The same for rows saved before it (`Engram.Workers.BodyStampBackfillRun`),
    # default OFF: `dry_run` counts, `on` empties while both switches are on.
    body_stamp_backfill: {:enum, ~w(off dry_run on)},
    # Engram#3052 (`Engram.Notes.FolderCopy`): note writes stop storing their
    # copy of the folder's name. Default false.
    folder_copy_write_stop: :boolean,
    # The repair of listed notes whose two text copies contradict
    # (`Engram.Notes.BodyRepair`), flags-only, default OFF: the mode, and the
    # notes as hashed ids with the copy a person chose.
    body_repair: {:enum, ~w(off dry_run on undo)},
    body_repair_notes: :body_repair_notes,
    # Flags-only (`Engram.ServiceConfig.Flags.paused?/1`, `Engram.ClientGate`):
    # `[%{"id" => uuid, "until" => UTC ISO 8601}]`. Never a DB row.
    paused_accounts: :paused_accounts
  }

  # The keys the reviewed flags file owns: exactly the `properties` of
  # engram-infra `service_flags/schema.json`. Change both together. One map,
  # so a key cannot be flags-only without being a flag key (the flags parser
  # drops a non-flag key as unknown: a `false` would be ignored and the step
  # it guards would still run). `:flags_only` keys never take a DB row:
  # `paused_accounts`, and the owner-run boot steps' kill switches
  # (`Engram.Release.BootStep`), which read the flags source only.
  @flags %{
    client_logs_stop_writes: :db_fallback,
    plugin_floor_enabled: :db_fallback,
    plugin_floor: :db_fallback,
    # The canvas heal's kill switch (`Engram.DataMigrations.CanvasShape.enabled?/0`,
    # also gating the bind-time heal in `Engram.Notes.CanvasHeal`), default
    # off: a reviewed flags PR turns it on for prod and staging, a DB row on
    # self-host.
    canvas_shape_heal: :db_fallback,
    index_duplicate_heal: :db_fallback,
    # The drifted-body history copy's kill switch, default on.
    drifted_body_copy: :db_fallback,
    # The keyword read switch (`Engram.KeywordStore.read/0`), default sparse:
    # a reviewed flags PR (with its revert PR) moves prod and staging reads to
    # kwsearch; self-host never runs kwsearch.
    keyword_read: :db_fallback,
    # The Qdrant keyword write stop, default true (written): a reviewed flags
    # PR on prod and staging, once reads are proven on kwsearch.
    keyword_sparse_write: :db_fallback,
    # Direct attachments' kill switch, default off: a reviewed flags PR on
    # prod and staging, a DB row on self-host (MinIO presigns too).
    direct_attachments: :db_fallback,
    # The paged vault tree's switch, default off: a reviewed flags PR on prod
    # and staging, a DB row on self-host.
    paged_vault_tree: :db_fallback,
    # MCP upload links' flag, default off: a reviewed flags PR on prod and
    # staging, a DB row on self-host.
    mcp_upload_links: :db_fallback,
    # The upload widget's flag, same rollout as `mcp_upload_links`.
    mcp_upload_widget: :db_fallback,
    # The ChatGPT file import's flag, same rollout as `mcp_upload_links`.
    mcp_file_params: :db_fallback,
    # The picture in `read_notes`, same rollout as `mcp_upload_links`.
    mcp_images: :db_fallback,
    # The folder index in replies, same rollout as `mcp_upload_links`.
    mcp_vault_index: :db_fallback,
    # Property changes over many notes, same rollout as `mcp_upload_links`.
    mcp_bulk_properties: :db_fallback,
    # The skills extension, same rollout as `mcp_upload_links`.
    mcp_skills: :db_fallback,
    # ChatGPT's @ picker and account label, same rollout as `mcp_upload_links`.
    mcp_mentions: :db_fallback,
    mcp_profile: :db_fallback,
    # The old tool names for ChatGPT, same rollout as `mcp_upload_links`.
    mcp_chatgpt_old_tools: :db_fallback,
    # ChatGPT's `search` and `fetch`, same rollout as `mcp_upload_links`.
    mcp_search_fetch: :db_fallback,
    # Attachments v3's write flag, read kill switch and backpressure
    # thresholds: a reviewed flags PR on prod and staging, a DB row on
    # self-host.
    attachments_v3: :db_fallback,
    attachments_v3_direct_read: :db_fallback,
    v3_backpressure_age: :db_fallback,
    v3_backpressure_bytes: :db_fallback,
    # MCP staged uploads: a reviewed flags PR (with its revert PR) on prod
    # and staging, a DB row on self-host.
    mcp_staged_uploads: :db_fallback,
    # MCP direct downloads, same rollout as `mcp_staged_uploads`.
    mcp_direct_downloads: :db_fallback,
    # The kwsearch reconcile's off switch (`ReconcileKeywordIndex.enabled?/0`),
    # default on: a reviewed flags PR stops the repair on prod and staging.
    keyword_reconcile: :db_fallback,
    # Every other DataMigration kill switch (each `enabled?/0` reading a
    # ServiceConfig key) is a flag key too, so a prod stop is a reviewed
    # flags PR, never an rpc. FlagKeysTest fails on any one left out.
    attachment_name_key: :db_fallback,
    attachment_reseal: :db_fallback,
    attachment_reseal_scope: :db_fallback,
    attachment_reseal_per_s: :db_fallback,
    attachment_reseal_undo: :db_fallback,
    note_name_key: :db_fallback,
    note_path_blank: :db_fallback,
    folder_table_backfill: :db_fallback,
    name_terms_backfill: :db_fallback,
    note_meta_backfill: :db_fallback,
    note_name_backfill: :db_fallback,
    root_refs: :db_fallback,
    # The B1 body shadow compare's sample rate and kill switch: a reviewed
    # flags PR on prod and staging, a DB row on self-host.
    body_shadow_permille: :db_fallback,
    # The B2 body read switch: a reviewed flags PR on prod and staging, a DB
    # row on self-host.
    body_from_state: :db_fallback,
    # The 2x re-chunk's switch, default off, and the rebuild's token pace: a
    # reviewed flags PR on prod and staging, a DB row on self-host. On alone
    # it embeds nothing: the pass also needs a budget sealed for chunker 6.
    chunk_2x: :db_fallback,
    rebuild_tokens_per_minute: :db_fallback,
    # The rebuild's switch and its pause (a disk ceiling of 1 shuts the pace
    # gate): prod has no rpc, so a DB row could never be changed there. In
    # one file with `chunk_2x`, so a node loads all of them or none.
    index_rebuild: :db_fallback,
    rebuild_max_disk_percent: :db_fallback,
    # kwsearch generations and the search-ranking knobs (gen 2 bundle #3095,
    # read switch #3111): a reviewed flags PR on prod and staging, a DB row on
    # self-host. Without these the flags parser dropped them as unknown.
    kwsearch_write_gens: :db_fallback,
    kwsearch_read_gen: :db_fallback,
    kwsearch_w_quoted_pct: :db_fallback,
    kwsearch_w_adjacent_pct: :db_fallback,
    kwsearch_merged_avg_pct: :db_fallback,
    kwsearch_body_avg_pct: :db_fallback,
    fusion_rrf_k: :db_fallback,
    fusion_keyword_weight_pct: :db_fallback,
    fusion_exact_keyword_weight_pct: :db_fallback,
    # The B3 write stop, same shape. Inert without `body_from_state`.
    body_write_stop: :db_fallback,
    folder_copy_write_stop: :db_fallback,
    body_stamp_backfill: :db_fallback,
    paused_accounts: :flags_only,
    folder_path_hash_drop: :flags_only,
    notes_shape_relax: :flags_only,
    notes_name_unique_build: :flags_only,
    notes_manifest_name_build: :flags_only,
    notes_path_contract: :flags_only,
    chunks_contract: :flags_only,
    index_contract: :flags_only,
    notes_repack: :flags_only,
    reindex_c3: :flags_only,
    index_key_swap: :flags_only,
    index_window_abort: :flags_only,
    index_window_check: :flags_only,
    body_drift_audit: :flags_only,
    body_repair: :flags_only,
    body_repair_notes: :flags_only,
    body_audit_leftovers: :flags_only,
    keyword_vector_drop: :flags_only,
    keyword_vector_drop_confirm: :flags_only,
    # The 4-bit vector's steps: reviewed flags PRs on prod and staging, a DB
    # row on self-host. The delete at the end is flags-only.
    dense4_add: :db_fallback,
    dense4_write: :db_fallback,
    dense4_fill: :db_fallback,
    dense4_fill_points_per_s: :db_fallback,
    dense4_read: :db_fallback,
    dense4_oversampling: :db_fallback,
    dense4_hnsw_ef: :db_fallback,
    dense4_create: :db_fallback,
    dense4_shadow: :db_fallback,
    dense4_check: :db_fallback,
    # A reviewed flags PR on prod and staging, a DB row on self-host.
    trashed_vectors_keep_hours: :db_fallback,
    dense_vector_drop: :flags_only,
    dense_vector_drop_confirm: :flags_only,
    empty_point_skip: :flags_only,
    empty_point_purge: :flags_only,
    empty_point_purge_confirm: :flags_only,
    rebuild_report: :flags_only,
    account_export: :flags_only,
    new_access_email: :flags_only,
    plugin_update_email: :flags_only,
    welcome_email: :flags_only,
    body_keep: :flags_only,
    tool_folder_cleanup: :flags_only,
    path_write_stop: :flags_only,
    analytics_raw_retention: :flags_only,
    trash_purge: :flags_only,
    crdt_compaction: :flags_only,
    frontmatter_normalize: :flags_only
  }
  @flag_keys Map.keys(@flags)
  @flags_only for {key, :flags_only} <- @flags, do: key

  # And every flag key is typed (`validate/2` checks its values).
  case @flag_keys -- Map.keys(@types) do
    [] -> :ok
    untyped -> raise CompileError, description: "flag keys without a type: #{inspect(untyped)}"
  end

  @by_name Map.new(Map.keys(@types), &{Atom.to_string(&1), &1})

  @load_timeout_ms 2_000

  @doc "The keys that can be overridden at runtime."
  # No @spec: dialyzer's :underspecs flags `[atom()]` against the literal list.
  def keys, do: Map.keys(@types)

  @doc "The keys the reviewed flags file owns (`Engram.ServiceConfig.Flags`)."
  def flag_keys, do: @flag_keys

  @doc "The flag keys that never take a DB row."
  def flags_only, do: @flags_only

  @doc "`{:ok, key}` when the flags-file `name` is a flag key, else `:error`."
  # No @spec: dialyzer's :underspecs flags `atom()` against the literal keys.
  def flag_key(name) do
    case resolve(name) do
      {:ok, key} when key in @flag_keys -> {:ok, key}
      _ -> :error
    end
  end

  @doc """
  `{:ok, value}` when `key` is overridden, else `:error` (the caller's env,
  then its default, applies). Where a flags source is configured a flag key
  reads ONLY the flags (a DB row for it is ignored, `managed/1`); every other
  key, and every key on self-host, reads the DB override.
  """
  @spec fetch(atom()) :: {:ok, term()} | :error
  def fetch(key) do
    if managed?(key),
      do: Flags.fetch(key),
      else: Map.fetch(Cache.fetch(:service_overrides, :all, &load/0), key)
  end

  @doc "Whether `key` is read from the flags file only (a source is configured)."
  @spec managed?(atom()) :: boolean()
  def managed?(key), do: key in @flag_keys and Flags.configured?()

  @spec put(atom() | String.t(), term(), keyword()) :: :ok | {:error, term()}
  def put(key, value, opts \\ []) do
    with {:ok, key} <- resolve(key),
         :ok <- writable(key),
         :ok <- validate(key, value) do
      change(key, {:set, value}, opts)
    end
  end

  @spec delete(atom() | String.t(), keyword()) :: :ok | {:error, term()}
  def delete(key, opts \\ []) do
    with {:ok, key} <- resolve(key), :ok <- writable(key), do: change(key, :clear, opts)
  end

  @doc """
  Writes the DB row of a key the flags file owns, which this release ignores,
  as the value a rollback to an older release must read (that release may know
  the key as DB-only). A no-op where no flags source is configured: there the
  row is the live switch, and the operator's.
  """
  @spec pin_for_rollback(atom(), term()) :: :ok | {:error, {:invalid_value, atom(), term()}}
  def pin_for_rollback(key, value) do
    with true <- managed?(key), :ok <- validate(key, value) do
      _ = write(key, {:set, value}, "rollback-pin")
      :ok = Cache.evict(:service_overrides, :all)

      Logger.warning(
        "service override pinned for a rollback key=#{key} new=#{inspect(value)}",
        Metadata.with_category(:warning, :data)
      )
    else
      false -> :ok
      {:error, _} = error -> error
    end
  end

  # A DB write to a key the flags file owns would be shadowed by it (or, on a
  # failed flags read, surface as a value nobody reviewed).
  defp writable(key) do
    if key in @flags_only or managed?(key),
      do: {:error, :managed_by_flags},
      else: :ok
  end

  # No @spec: the inferred row map is narrower than any spec worth writing.
  def list do
    from(o in "service_overrides",
      order_by: o.key,
      select: %{key: o.key, value: o.value, updated_by: o.updated_by, updated_at: o.updated_at}
    )
    |> Repo.all()
    |> Enum.flat_map(fn row ->
      case resolve(row.key) do
        {:ok, key} -> [%{row | key: key}]
        {:error, _} -> []
      end
    end)
  end

  # -- reads ------------------------------------------------------------------

  # ponytail: no single-flight; concurrent misses after a TTL or eviction each
  # run one tiny SELECT. Add a per-node loader process if traces show a herd.
  defp load do
    if Process.whereis(Repo) do
      case read() do
        {:ok, overrides} ->
          :ok = Cache.put(:service_overrides_last_good, :all, overrides)
          overrides

        {:error, reason} ->
          fallback(reason)
      end
    else
      # Compile time (a module attribute reading a flag) or boot before the
      # repo starts: nothing to read yet and nothing worth a warning. Not
      # stored, so the first read once the repo is up goes to the table.
      Cache.no_store(last_good())
    end
  end

  # Inside a transaction the caller already holds a connection: read on it.
  # A task would need a second one, and N workers each holding one inside
  # `with_tenant` could drain the pool waiting on themselves. In a savepoint:
  # a failed SELECT (table not migrated yet, a cancelled statement) would
  # otherwise abort the CALLER's transaction, failing whatever write path
  # read the flag.
  defp read do
    if in_transaction?(), do: guarded_read(mode: :savepoint), else: read_in_task()
  end

  # `Repo.in_transaction?/0` raises once the repo is gone (shutdown).
  defp in_transaction? do
    Repo.in_transaction?()
  rescue
    _ -> false
  end

  # Outside one, a task bounds a hung database to @load_timeout_ms.
  defp read_in_task do
    task = Task.async(fn -> guarded_read([]) end)

    case Task.yield(task, @load_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, reason}
      nil -> {:error, :timeout}
    end
  end

  defp guarded_read(opts) do
    {:ok, read_table(opts)}
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, reason}
  end

  defp read_table(opts \\ []) do
    {known, ignored} =
      from(o in "service_overrides", select: {o.key, o.value})
      |> Repo.all(opts)
      |> Enum.split_with(fn {name, value} ->
        # A row a newer or older release wrote, or a bad raw-SQL edit.
        match?({:ok, _}, resolve(name)) and validate(@by_name[name], value) == :ok
      end)

    :ok = warn_ignored(Enum.map(ignored, &elem(&1, 0)))

    {managed, read} =
      known
      |> Enum.map(fn {name, value} -> {@by_name[name], value} end)
      |> Enum.split_with(fn {key, _} -> managed?(key) end)

    :ok = warn_managed(Enum.map(managed, &elem(&1, 0)))
    Map.new(read)
  end

  @managed_key {__MODULE__, :managed}

  # A row left under a flag key from before flags shipped: ignored, and
  # visible once per key per node (persistent_term, written only on change).
  defp warn_managed(keys) do
    seen = :persistent_term.get(@managed_key, [])

    case Enum.sort(keys) -- seen do
      [] ->
        :ok

      new ->
        :persistent_term.put(@managed_key, Enum.sort(seen ++ new))

        Enum.each(new, fn key ->
          Logger.warning(
            "db override ignored, managed by flags key=#{key}",
            Metadata.with_category(:warning, :data)
          )
        end)
    end
  end

  @ignored_key {__MODULE__, :ignored}

  # ponytail: persistent_term written only when the set changes (a handful of
  # times per release), so its global GC is noise.
  defp warn_ignored(names) do
    names = Enum.sort(names)

    if names != :persistent_term.get(@ignored_key, []) do
      :persistent_term.put(@ignored_key, names)

      if names != [],
        do:
          Logger.warning(
            "service overrides ignored, not overridable in this release: " <>
              Enum.map_join(names, ", ", &inspect/1),
            Metadata.with_category(:warning, :data)
          )
    end

    :ok
  end

  defp fallback(reason) do
    Logger.warning(
      "service overrides unreadable; serving the last values read, or env",
      Metadata.with_category(:warning, :data, reason: safe(reason))
    )

    last_good()
  end

  defp last_good do
    case Cache.get(:service_overrides_last_good, :all) do
      {:ok, overrides} -> overrides
      :miss -> %{}
    end
  end

  defp safe(%{__exception__: true} = e), do: Metadata.safe_reason(e)
  defp safe(reason), do: Metadata.safe_exit_reason(reason)

  # -- writes -----------------------------------------------------------------

  defp change(key, op, opts) do
    by = operator(opts)

    {:ok, {old, new}} =
      Repo.transaction(fn ->
        current = read_table()

        next =
          case op do
            {:set, value} -> Map.put(current, key, value)
            :clear -> Map.delete(current, key)
          end

        _ = write(key, op, by)
        {Map.fetch(current, key), Map.fetch(next, key)}
      end)

    :ok = Cache.evict(:service_overrides, :all)
    log_change(key, old, new, by)
  end

  defp write(key, {:set, value}, by) do
    Repo.query!(
      """
      INSERT INTO service_overrides (key, value, updated_by, updated_at)
      VALUES ($1, $2, $3, now())
      ON CONFLICT (key) DO UPDATE
        SET value = EXCLUDED.value, updated_by = EXCLUDED.updated_by, updated_at = now()
      """,
      [Atom.to_string(key), value, by]
    )
  end

  defp write(key, :clear, _by),
    do: Repo.query!("DELETE FROM service_overrides WHERE key = $1", [Atom.to_string(key)])

  defp log_change(key, old, new, by) do
    verb = if new == :error, do: "cleared", else: "set"

    Logger.warning(
      "service override #{verb} key=#{key} old=#{shown(old)} new=#{shown(new)} by=#{by}",
      Metadata.with_category(:warning, :data)
    )
  end

  defp shown({:ok, value}), do: inspect(value)
  defp shown(:error), do: "(env)"

  # Operator names are free text from a remote shell: keep them to a short
  # identifier so the log line cannot be forged or carry anything else.
  defp operator(opts) do
    raw = Keyword.get(opts, :by) || System.get_env("ENGRAM_OPERATOR") || "unknown"
    cleaned = String.replace(to_string(raw), ~r/[^A-Za-z0-9@._-]/, "")
    if cleaned == "", do: "unknown", else: String.slice(cleaned, 0, 64)
  end

  # -- validation -------------------------------------------------------------

  defp resolve(key) when is_atom(key),
    do: if(Map.has_key?(@types, key), do: {:ok, key}, else: {:error, {:unknown_key, key}})

  defp resolve(key) when is_binary(key) do
    case Map.fetch(@by_name, key) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, {:unknown_key, key}}
    end
  end

  defp resolve(key), do: {:error, {:unknown_key, key}}

  @doc """
  Checks `value` against `key`'s type. The one validator for DB writes, DB
  reads and the flags file (`Engram.ServiceConfig.Flags`).
  """
  @spec validate(atom(), term()) :: :ok | {:error, {:invalid_value, atom(), term()}}
  def validate(key, value) do
    ok? =
      case Map.fetch!(@types, key) do
        :boolean -> is_boolean(value)
        {:enum, allowed} -> value in allowed
        {:integer, range} -> is_integer(value) and value in range
        :share -> is_number(value) and value >= 0 and value <= 1
        :plugin_lock -> match?({:ok, _}, Engram.PluginVersion.parse_lock(value))
        :paused_accounts -> match?({:ok, _}, Flags.parse_paused(value))
        :body_repair_notes -> match?({:ok, _}, BodyRepair.parse(value))
        :vector_drop_order -> match?({:ok, _}, DropOrder.parse(value))
        :vector_drop_confirm -> DropOrder.confirmation?(value)
      end

    if ok?, do: :ok, else: {:error, {:invalid_value, key, value}}
  end
end
