defmodule Engram.PromEx.Notes do
  @moduledoc """
  PromEx plugin for note data-integrity signals.

  Subscribes to:

    * `[:engram, :notes, :utf8_scrub]` — `%{count: 1}`, metadata
      `%{boundary: :write | :read | :search | :backfill | :broadcast}`. Emitted on the scrub
      slow path (invalid UTF-8 found at a JSON-materializing boundary, see
      `Engram.Notes.Helpers.scrub_utf8/2`). A rising `boundary="write"` rate
      means new corruption is entering at rest — a buggy client — and is the
      ONLY alert-worthy series; `read`/`search` reflect legacy corrupt rows
      being read, and `backfill` is the #739 repair sweep cleaning them. All
      three drain to zero once the backfill completes.

      NB: the counter measures scrub *operations*, not corrupt notes — `:read`
      ticks once per corrupt FIELD (content/title/folder/each tag) per read,
      so its magnitude over-counts notes. For a true corrupt-note count use
      `Engram.Notes.Utf8Backfill.scan/1`.

    * `[:engram, :notes, :read_rebuild]`: `%{count: 1}`, no metadata. A
      user-facing read (`Notes.get_note/3`, `get_note_by_id/3`) found
      un-checkpointed tail rows and rebuilt the note's text from its CRDT
      snapshot and tail (a decrypt plus a Yjs doc rebuild). Its rate against
      the read rate is the share of reads paying that cost.

    * `[:engram, :note_body, :sync_wrote]`: `%{count: rows}`, no metadata.
      `Engram.Notes.NoteBody.put!/2` or `sync!/3` wrote body rows, the only writers of
      `note_bodies` since the `notes_sync_body` trigger was dropped
      (20261104000000): the body write rate. On a release that still has the
      trigger it reads zero (the trigger wrote first).

    * `[:engram, :notes, :canvas_healed]`: `%{count: 1}`, metadata
      `%{kind: "text_seeded" | "body_seeded" | "reprojected" | "conflict_skipped",
      source: "bind" | "sweep"}`. A `.canvas` room healed into the codec's shape
      (`Engram.Notes.CanvasHeal`), or, `conflict_skipped`, left because its two
      copies contradict. `conflict_skipped` counts events (every walk, and the
      first bind of a body on a node), not boards.

    * `[:engram, :notes, :drifted_body]`: `%{count: 1}`, metadata `%{result:
      "kept" | "already" | "full" | "failed", kind: :text | :canvas | :unknown}`. A
      save found text only the stored body held (`Engram.Notes.DriftedBody`).
      `failed` refused the save: alert on it. `full` saved without a copy: the
      note is at its maximum.

    * `[:engram, :notes, :canvas_unreadable]`: `%{count: 1}`, no metadata. A
      canvas entry the BEAM cannot read (a yjs Infinity/NaN), read as a stub.

    * `[:engram, :notes, :unreadable]`: `%{count: 1}`, no metadata. A read
      answered without a note's text, which did not decrypt.
      The note is damaged at rest: alert on any.

    * `[:engram, :links, :resolve]`: `%{decrypts: n}`, metadata `%{hub: bool}`.
      One link-candidate batch (`Engram.Links`): release O fetches and
      decrypts every live note of a target's basename, so a hub basename
      (733 `index.md`) costs one decrypt per same-named note. `hub` is true
      past 50.

    * `[:engram, :trash_purge, :failed]`: `%{count: 1}`, metadata
      `%{reason: "raised" | "index_delete" | "discarded"}`. A trash purge strip
      failed (`Engram.Workers.TrashPurgeOwner.count_failed/1`): `raised` handed the
      note to its own `TrashPurgeNote` job, `index_delete` is retried next
      run, `discarded` is a `TrashPurgeNote` job's last failed attempt (the
      alert-worthy one; its root cause is fixed by hand).

    * `[:engram, :notes, :body_shadow]`: `%{count: 1}`, metadata `%{class,
      kind, tail}`. One sampled B1 shadow compare (`Engram.Notes.BodyShadow`):
      the text derived from the CRDT state against `content_ct`, by class
      (`Engram.Notes.BodyDrift` classes plus the no-compare outcomes). The
      B2 gate is `class="unexplained"` at 0 for 7 days.

    * `[:engram, :notes, :body_read]`: `%{count: 1}`, metadata `%{source,
      reason, kind}`. One body read while the B2 switch is on
      (`Engram.Notes.BodyRead`): `source="state"` derived from the CRDT
      state, `source="stored"` fell back to `content_ct`, by reason,
      `source="unreadable"` had no stored text to fall back to (alert on it).

    * `[:engram, :notes, :body_write]`: `%{count: 1}`, metadata `%{stored,
      reason, kind}`. One save of note text while the B3 write stop is on
      (`Engram.Notes.BodyWrite`): `stored="state"` once, `stored="both"`
      kept `content_ct`, by reason.

    * `[:engram, :notes, :body_audit]`: the flag-run full body audit's
      cumulative counts and `completed` (0 or 1), no metadata
      (`Engram.Workers.BodyDriftAuditRun`), after every hop, and hourly from
      the stored result once done.

    * `[:engram, :notes, :body_audit_reason]`: `%{count: notes}`, metadata
      `%{scope, kind, reason, age}`, beside each `:body_audit`: that run's
      unexplained notes by why (`Engram.Notes.DriftReason`), all of them.

    * `[:engram, :notes, :body_keep]`: the same for the flag-run copy of old
      stored bodies into version history (`Engram.Workers.BodyKeepRun`), with
      `dry_run` (0 or 1).

    * `[:engram, :notes, :body_stamp_backfill]`: the same for the flag-run
      that empties old stored bodies (`Engram.Workers.BodyStampBackfillRun`).

    * `[:engram, :notes, :crdt_derive_bad_row]`: `%{count: rows}`, metadata
      `%{reason}`. `Engram.Notes.CrdtText` refused a state (`unsafe`,
      `undecodable`) or skipped tail rows (`tail_skipped`, `tail_decrypt`).

    * `[:engram, :notes, :write]`: `%{count: 1}`, metadata `%{cause}`. One
      note row update, first inserts excluded (`Engram.Notes.WriteMetric`,
      which lists the causes).

  Metrics:

    * `engram_prom_ex_notes_writes_total`: tags `[:cause]`.

    * `engram_prom_ex_notes_utf8_scrub_total` — tags `[:boundary]`.
    * `engram_prom_ex_notes_read_rebuild_total`: no tags.
    * `engram_prom_ex_notes_body_sync_wrote_rows_total`: no tags.
    * `engram_prom_ex_notes_canvas_healed_total`: tags `[:kind, :source]`.
    * `engram_prom_ex_notes_drifted_body_total`: tags `[:result, :kind]`.
    * `engram_prom_ex_notes_canvas_unreadable_total`: no tags.
    * `engram_prom_ex_notes_unreadable_total`: no tags. One per read of a
      damaged note (the catch-up feed, MCP `get_notes`).
    * `engram_prom_ex_notes_link_resolve_decrypts` (histogram) and
      `engram_prom_ex_notes_link_resolve_hub_total` (batches past 50): no tags.
    * `engram_prom_ex_notes_trash_purge_failed_total`: tags `[:reason]`.
    * `engram_prom_ex_notes_body_shadow_total`: tags `[:class, :kind, :tail]`.
    * `engram_prom_ex_notes_body_audit_<count>` (gauges), one per
      `BodyDriftAuditRun.measurements/0`: no tags. A result counts only where
      `engram_prom_ex_notes_body_audit_completed` is 1.
    * `engram_prom_ex_notes_body_audit_leftovers_<count>` (gauges), one per
      `BodyDriftAuditRun.leftover_measurements/0`: no tags. No series: not
      counted. A result only where its own `..._leftovers_completed` is 1.
    * `engram_prom_ex_notes_body_keep_<count>` (gauges), one per
      `BodyKeepRun.measurements/0`: no tags, valid as those are.
    * `engram_prom_ex_notes_body_stamp_backfill_<count>` (gauges), one per
      `BodyStampBackfillRun.measurements/0`: the same.
    * `engram_prom_ex_notes_crdt_derive_bad_rows_total`: tags `[:reason]`.
    * `engram_prom_ex_notes_body_read_total`: tags `[:source, :reason, :kind]`.
    * `engram_prom_ex_notes_body_write_total`: tags `[:stored, :reason, :kind]`.

  Also declared in `EngramWeb.Telemetry.metrics/0`, but that list feeds
  LiveDashboard only — this plugin is what puts it on the scraped `/metrics`
  endpoint that the Grafana Agent sidecar reads.

  Cardinality contract: only the bounded atoms above (boundaries, kinds,
  classes, reasons). NEVER add user_id, vault_id, or note ids.
  """

  use PromEx.Plugin

  alias Engram.Workers.{BodyDriftAuditRun, BodyKeepRun, BodyStampBackfillRun}

  @utf8_scrub_event [:engram, :notes, :utf8_scrub]
  @read_rebuild_event [:engram, :notes, :read_rebuild]
  @body_sync_wrote_event [:engram, :note_body, :sync_wrote]
  @keyless_unanchored_event [:engram, :location, :keyless_unanchored]
  @canvas_healed_event [:engram, :notes, :canvas_healed]
  @drifted_body_event [:engram, :notes, :drifted_body]
  @canvas_unreadable_event [:engram, :notes, :canvas_unreadable]
  @unreadable_event [:engram, :notes, :unreadable]
  @link_resolve_event [:engram, :links, :resolve]
  @trash_purge_failed_event [:engram, :trash_purge, :failed]
  @body_shadow_event [:engram, :notes, :body_shadow]
  @body_audit_event [:engram, :notes, :body_audit]
  @body_keep_event [:engram, :notes, :body_keep]
  @body_stamp_event [:engram, :notes, :body_stamp_backfill]
  @body_audit_reason_event [:engram, :notes, :body_audit_reason]
  @body_audit_leftovers_event [:engram, :notes, :body_audit_leftovers]
  @crdt_derive_bad_row_event [:engram, :notes, :crdt_derive_bad_row]
  @body_read_event [:engram, :notes, :body_read]
  @body_write_event [:engram, :notes, :body_write]

  @impl true
  def event_metrics(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app)
    metric_prefix = PromEx.metric_prefix(otp_app, :notes)

    Event.build(
      :engram_notes_event_metrics,
      [
        counter(
          metric_prefix ++ [:utf8_scrub, :total],
          event_name: @utf8_scrub_event,
          description:
            "Invalid-UTF-8 scrubs by boundary (write | read | search | backfill | broadcast).",
          tags: [:boundary]
        ),
        counter(
          metric_prefix ++ [:canvas_healed, :total],
          event_name: @canvas_healed_event,
          description: "Canvas rooms healed into the structural shape, by kind and source.",
          tags: [:kind, :source]
        ),
        sum(
          metric_prefix ++ [:writes, :total],
          event_name: Engram.Notes.WriteMetric.event(),
          measurement: :count,
          description: "Note row updates by cause (the save rate, attributed). Inserts excluded.",
          tags: [:cause]
        ),
        counter(
          metric_prefix ++ [:canvas_unreadable, :total],
          event_name: @canvas_unreadable_event,
          description: "Canvas entries the BEAM could not read (read as a stub, never written)."
        ),
        counter(
          metric_prefix ++ [:unreadable, :total],
          event_name: @unreadable_event,
          description: "Reads answered without a note's text: it did not decrypt."
        ),
        counter(
          metric_prefix ++ [:read_rebuild, :total],
          event_name: @read_rebuild_event,
          description: "Note reads that rebuilt the text from the CRDT snapshot and tail."
        ),
        sum(
          metric_prefix ++ [:body_sync_wrote, :rows, :total],
          event_name: @body_sync_wrote_event,
          measurement: :count,
          description:
            "note_bodies rows NoteBody wrote (every body write since the trigger drop)."
        ),
        sum(
          metric_prefix ++ [:keyless_unanchored, :rows, :total],
          event_name: @keyless_unanchored_event,
          measurement: :count,
          description:
            "Live notes with no stored path whose name stamp is not current (no path at all)."
        ),
        distribution(
          metric_prefix ++ [:link_resolve, :decrypts],
          event_name: @link_resolve_event,
          measurement: :decrypts,
          description: "Rows one link-candidate batch decrypted.",
          reporter_options: Engram.PromEx.Buckets.opts(Engram.PromEx.Notes.LinkDecryptBuckets)
        ),
        counter(
          metric_prefix ++ [:link_resolve, :hub, :total],
          event_name: @link_resolve_event,
          keep: &(&1.hub == true),
          description: "Link-candidate batches that decrypted more than 50 rows."
        ),
        counter(
          metric_prefix ++ [:trash_purge_failed, :total],
          event_name: @trash_purge_failed_event,
          description:
            "Trash purge strips that failed, by reason (raised | index_delete | discarded).",
          tags: [:reason]
        ),
        counter(
          metric_prefix ++ [:drifted_body, :total],
          event_name: @drifted_body_event,
          description: "Saves that found text only the stored body held, by result of the copy.",
          tags: [:result, :kind]
        ),
        counter(
          metric_prefix ++ [:body_shadow, :total],
          event_name: @body_shadow_event,
          description:
            "B1 shadow compares of the CRDT-derived note text against content_ct, by class.",
          tags: [:class, :kind, :tail]
        ),
        counter(
          metric_prefix ++ [:body_read, :total],
          event_name: @body_read_event,
          description:
            "B2 note text reads: derived from the CRDT state, or content_ct by fallback reason.",
          tags: [:source, :reason, :kind]
        ),
        last_value(
          metric_prefix ++ [:body_audit, :unexplained_by_reason],
          event_name: @body_audit_reason_event,
          measurement: :count,
          description: "Flag-run body audit: unexplained notes by reason, cumulative.",
          tags: [:scope, :kind, :reason, :age]
        ),
        counter(
          metric_prefix ++ [:body_write, :total],
          event_name: @body_write_event,
          description:
            "B3 note text saves: stored only in the CRDT state, or in both columns by reason.",
          tags: [:stored, :reason, :kind]
        ),
        sum(
          metric_prefix ++ [:crdt_derive_bad_rows, :total],
          event_name: @crdt_derive_bad_row_event,
          measurement: :count,
          description: "CRDT rows the text derive refused or skipped, by reason.",
          tags: [:reason]
        )
        | run_gauges(metric_prefix, :body_audit, @body_audit_event, BodyDriftAuditRun) ++
            run_gauges(metric_prefix, :body_keep, @body_keep_event, BodyKeepRun) ++
            run_gauges(
              metric_prefix,
              :body_stamp_backfill,
              @body_stamp_event,
              BodyStampBackfillRun
            ) ++
            leftover_gauges(metric_prefix)
      ]
    )
  end

  # The cumulative counts of a flag-run walk over every note.
  defp run_gauges(metric_prefix, name, event, worker) do
    for key <- worker.measurements() do
      last_value(
        metric_prefix ++ [name, key],
        event_name: event,
        measurement: key,
        description: "Flag-run #{name}, cumulative: #{key}. Valid once #{name}_completed is 1."
      )
    end
  end

  defp leftover_gauges(metric_prefix) do
    for key <- BodyDriftAuditRun.leftover_measurements() do
      last_value(
        metric_prefix ++ [:body_audit_leftovers, key],
        event_name: @body_audit_leftovers_event,
        measurement: key,
        description:
          "Leftover properties counted by the body audit: #{key}. Valid once body_audit_leftovers_completed is 1."
      )
    end
  end
end

defmodule Engram.PromEx.Notes.LinkDecryptBuckets do
  @moduledoc false
  use Engram.PromEx.Buckets, [1, 2, 5, 10, 25, 50, 100, 250, 500, 1_000]
end
