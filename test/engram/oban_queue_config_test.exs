defmodule Engram.ObanQueueConfigTest do
  # Guard: every Oban worker must enqueue to a queue that is actually
  # registered in `config :engram, Oban, queues: [...]`. A worker pointed
  # at an unregistered queue has no producer on any node, so its jobs sit
  # `available` forever and never execute (the orphaned-queue failure mode
  # that stranded :cleanup + :indexing + :default in prod). Catches it at
  # compile/CI time instead of via a Grafana backlog days later.
  use ExUnit.Case, async: true

  alias Engram.Test.ObanWorkers

  test "every Oban worker's queue is registered in the Oban queues config" do
    configured = MapSet.new(configured_queues())

    offenders =
      for mod <- ObanWorkers.all(),
          queue = worker_queue(mod),
          queue not in configured,
          do: {mod, queue}

    assert offenders == [],
           "Oban workers target queues missing from `config :engram, Oban, queues:`.\n" <>
             "Jobs in an unregistered queue have no producer and never execute.\n" <>
             "Add the queue to config/config.exs (or fix the worker's queue:).\n\n" <>
             Enum.map_join(offenders, "\n", fn {mod, q} ->
               "  #{inspect(mod)} -> #{inspect(q)}"
             end)
  end

  # `maintenance` holds the cron backstops, and only them. A user-triggered
  # follow-up (a vault-deleted email, a Paddle cancel, an index-cap sweep)
  # shares its 2 slots and can wait behind a 15-minute OrphanSweep; those
  # belong on `events`.
  #
  # Expand/contract: `events` ships one release before the workers move onto
  # it. Moved in the same release, a rollback to a build with no `events`
  # queue strands their jobs, a Paddle cancel among them. Move these, then
  # empty this list, in the release after `events` first ships.
  @moving_to_events [
    Engram.Workers.IndexCapMaintenance,
    Engram.Workers.PaddleCancelSubscription,
    Engram.Workers.VaultDeletedEmail
  ]

  # Cron workers with a queue of their own, and why. Each needs a reason a
  # 2-slot shared lane is wrong for it. Not the JWKS sweep: its cron entry is
  # CimdJwksSchedule, a millisecond insert that belongs on `maintenance`.
  #
  # BodyDriftAuditRun, BodyKeepRun and BodyStampBackfillRun walk every note in
  # 20 s hops for as long as that takes; on `maintenance` each would hold half the backstops' slots
  # meanwhile. FillDense4 is the same over every stored point, for hours, and
  # rewrites Qdrant segments as the index rebuild does: it takes one of its slots.
  # CheckDense4, which its job starts, reads for about an hour on the same slot.
  # PurgeEmptyPoints deletes stored points on the same terms, minutes to an hour.
  # ToolFolderCleanup walks every vault with an explicit folder, minutes a run.
  @own_queue_crons %{
    Engram.Workers.BodyDriftAuditRun => :crdt_backfill,
    Engram.Workers.BodyKeepRun => :crdt_backfill,
    Engram.Workers.BodyStampBackfillRun => :crdt_backfill,
    Engram.Workers.ToolFolderCleanup => :crdt_backfill,
    Engram.Workers.FillDense4 => :rebuild,
    Engram.Workers.CheckDense4 => :rebuild,
    Engram.Workers.PurgeEmptyPoints => :rebuild
  }

  test "the cron workers with their own queue run there" do
    for {mod, queue} <- @own_queue_crons, do: assert(worker_queue(mod) == queue)
  end

  # NoteCommitted runs after every note write, and `events` has 2 slots: a
  # worker that may run for minutes holds a user's write behind it (prod
  # 2026-12-23: RebuildDryRun there, NoteCommitted waited 28 s on average).
  # Maintenance and rebuild work goes elsewhere. Listed here, not yet moved:
  # FinalizeRevision (one note's pending copies), PurgeExports (one account's
  # archives, at its deletion) and PersonOriginSync (its one-time backfill
  # runs 100 users a job).
  @long_on_note_committed_queue [
    Engram.Workers.FinalizeRevision,
    Engram.Workers.PersonOriginSync,
    Engram.Workers.PurgeExports
  ]

  test "no long-running worker joins NoteCommitted's queue" do
    queue = worker_queue(Engram.Workers.NoteCommitted)

    long =
      for mod <- ObanWorkers.all(),
          worker_queue(mod) == queue,
          # `:infinity` is an atom, which sorts above every number.
          mod.timeout(%Oban.Job{args: %{}}) > :timer.minutes(2),
          do: mod

    assert Enum.sort(long) == Enum.sort(@long_on_note_committed_queue),
           "a worker that can run over 2 minutes holds one of the 2 #{queue} slots " <>
             "NoteCommitted waits for: put it on another queue"
  end

  # CimdJwksRefresh: every 5 min, up to 4 vendor fetches in flight (#1974
  # review). On `maintenance` it would hold a slot most of every hour and push
  # the daily backstops behind it; on its own 1-slot queue a slow vendor delays
  # only the next JWKS sweep.
  # #2896: direct-upload read-backs are I/O bound and burst after a sync of
  # many files; their own lane keeps them off the attachment and sync work.
  test "attachment verifies run on their own queue of 4" do
    assert worker_queue(Engram.Workers.VerifyAttachment) == :attachment_verify
    assert configured_queue_limit(:attachment_verify) == 4
  end

  # Spec 2026-12-16 section 6: format-3 read-backs inflate, so they get
  # their own lane, 1 per node by default (about 48 MiB a job), raised only
  # by ATTACHMENT_VERIFY_V3_LIMIT in the task definition. The worker's static
  # queue stays the v2 one; `Verify.job/2` picks the queue per row.
  test "v3 attachment verifies run on their own queue of 1 by default" do
    assert configured_queue_limit(:attachment_verify_v3) == 1
    assert Engram.Attachments.Format.queue_for(3) == "attachment_verify_v3"
    assert Engram.Attachments.Format.queue_for(2) == "attachment_verify"
  end

  # The env override must be read before the node-role case: a web node's
  # `queues: false` has to replace it, not be merged into by it.
  test "ATTACHMENT_VERIFY_V3_LIMIT is read in runtime.exs before the node role" do
    runtime = File.read!(Path.expand("../../config/runtime.exs", __DIR__))
    {env_at, _} = :binary.match(runtime, ~s[System.get_env("ATTACHMENT_VERIFY_V3_LIMIT")])
    {role_at, _} = :binary.match(runtime, ~s[case System.get_env("ENGRAM_NODE_ROLE")])
    assert env_at < role_at
    assert runtime =~ "queues: [attachment_verify_v3: n]"
  end

  # Spec 2026-12-18 section 7.2: ChatGPT file pulls are network bound, so
  # they get their own lane of 2 per node and never take a v3 seal slot.
  test "ChatGPT file imports run on their own queue of 2" do
    assert worker_queue(Engram.Workers.ImportRemoteAttachments) == :attachment_import
    assert configured_queue_limit(:attachment_import) == 2
  end

  # #3331 review: a small staged upload never stands behind a multi-GB seal.
  test "small staged seals have their own queue of 2, large ones the v3 lane" do
    alias Engram.Attachments.Seal
    alias Engram.Attachments.Upload
    small = EngramWeb.BodyLimits.max_bytes()
    queue = fn size -> Seal.job(%Upload{size_bytes: size}).changes.queue end

    assert configured_queue_limit(:attachment_seal_small) == 2
    assert queue.(small) == "attachment_seal_small"
    assert queue.(small + 1) == "attachment_verify_v3"
  end

  # Spec 2026-12-24: an agent waits for its download copy, so it never
  # stands behind a v3 seal; 2 per node bounds the plaintext in memory.
  test "MCP download copies run on their own queue of 2, their deletes on events" do
    assert worker_queue(Engram.Workers.CopyAttachment) == :attachment_copy
    assert configured_queue_limit(:attachment_copy) == 2
    assert worker_queue(Engram.Workers.DropDownloadCopy) == :events
  end

  test "the JWKS sweep runs on its own queue" do
    assert worker_queue(Engram.Workers.CimdJwksRefresh) == :cimd_refresh
  end

  test "maintenance runs exactly the cron workers" do
    crons =
      ObanWorkers.crontab()
      |> MapSet.new(fn {_expr, worker} -> worker end)
      |> MapSet.difference(MapSet.new(Map.keys(@own_queue_crons)))

    on_maintenance =
      for mod <- ObanWorkers.all(),
          worker_queue(mod) == :maintenance,
          into: MapSet.new(),
          do: mod

    assert MapSet.difference(crons, on_maintenance) |> MapSet.to_list() == [],
           "cron workers off the maintenance queue"

    assert on_maintenance |> MapSet.difference(crons) |> MapSet.to_list() |> Enum.sort() ==
             Enum.sort(@moving_to_events),
           "non-cron workers on the maintenance queue: move them to :events"
  end

  # The CRDT backfills run hourly; on crypto_backfill they would hold its single
  # slot and delay a DEK or master-key rotation queued behind them.
  # ReencodeEnvelopes is the one backfill here. Queue limits are per node (Oban
  # OSS), so sharing the queue does NOT keep it from running beside a rotation;
  # its per-batch RotationGate check and CAS write do. It is here at priority 3
  # with ~30 s jobs, so a rotation queued on the same node waits at most one
  # short job.
  test "crypto_backfill runs only the key-rotation workers and the re-encode" do
    on_crypto =
      for mod <- ObanWorkers.all(), worker_queue(mod) == :crypto_backfill, do: mod

    assert Enum.sort(on_crypto) ==
             Enum.sort([
               Engram.Workers.MigrateUserProvider,
               Engram.Workers.ReencodeEnvelopes,
               Engram.Workers.RotateUserDek,
               Engram.Workers.RotateUserMasterKey
             ])

    assert Engram.Workers.ReencodeEnvelopes.new(%{}).changes.priority == 3
    assert worker_queue(Engram.Workers.BackfillCrdtHead) == :crdt_backfill
    assert worker_queue(Engram.Workers.BackfillCrdtState) == :crdt_backfill
    assert configured_queue_limit(:crdt_backfill) == 1
  end

  # Link extraction is what makes a just-written link resolve, and it waited
  # behind other `indexing` work (prod, 7d to 2026-11-15: queue wait p50
  # 2.7 s, p99 5-16 s). It outranks the lane's other workers rather than
  # taking a queue of its own: the worker pool (16) already equals the lanes
  # that can hold a connection across CPU work, so a new lane would overrun
  # it. Rename rewrites have their own `link_rewrite` lane (limit 1).
  test "link extraction outranks the other indexing work, on the same lane" do
    # Unset is the column default, 0.
    priority = &(Ecto.Changeset.get_field(&1.new(%{}), :priority) || 0)

    assert worker_queue(Engram.Workers.ExtractNoteLinks) == :indexing
    assert priority.(Engram.Workers.ExtractNoteLinks) == 0

    others = for mod <- ObanWorkers.all(), worker_queue(mod) == :indexing, do: mod
    others = others -- [Engram.Workers.ExtractNoteLinks]
    assert Enum.sort(others) == [Engram.Workers.DeleteNoteIndex, Engram.Workers.RebindNoteLinks]
    for mod <- others, do: assert(priority.(mod) > 0, "#{inspect(mod)} must yield to extraction")

    assert worker_queue(Engram.Workers.RewriteNoteLinks) == :link_rewrite
    assert configured_queue_limit(:link_rewrite) == 1
  end

  # Tripwire against unbounded embed concurrency. The 2026-07-03 OOM crash-loop
  # was NOT caused by embed concurrency itself — it was the Lingua language
  # detector loading ~945 MB of full-accuracy models off-heap during indexing
  # (fixed via `low_accuracy_mode: true`, re-measured at ~55 MB; see LangDetect +
  # docs/context/lingua-language-detection-memory.md). With that bounded, embed: 5
  # is safe (peak ≈ 560 MB under the then 1024 MB task; now `memory_mib`
  # in engram-infra main/envs/prod/ecs.tf). This ceiling just stops the
  # value being cranked into a new memory problem without a fresh measurement.
  # Prod 7d to 2026-12-18 (0.27 jobs/s average, 17/s peak): embed queue wait
  # p50 3.3 s, p95 at or past the 20 s top bucket, with no Voyage 429s (15
  # retries in 40,753 calls). Bursts overflowed 5 slots, not the upstream.
  # A debounced embed is a `scheduled` job, and only the leader's stager
  # promotes it, once per tick: a 5 s tick added 0-5 s to every one.
  test "the stager promotes scheduled jobs every second" do
    assert Application.fetch_env!(:engram, Oban)[:stage_interval] == :timer.seconds(1)
  end

  test "embed runs 10 at a time" do
    assert configured_queue_limit(:embed) == 10
  end

  test "embed queue concurrency stays within a memory-safe ceiling" do
    embed_limit = configured_queue_limit(:embed)

    assert is_integer(embed_limit) and embed_limit >= 1 and embed_limit <= 10,
           "embed queue concurrency should be 1..10 (got #{inspect(embed_limit)}).\n" <>
             "Above ~10, re-measure the per-node indexing footprint (Lingua models +\n" <>
             "embed working set) against the ECS task memory before raising further —\n" <>
             "see docs/context/lingua-language-detection-memory.md."
  end

  # Tripwire against sizing crdt_checkpoint for the WRONG node.
  #
  # This lane is the overflow for CRDT unbind checkpoints; the inline half is
  # Engram.Notes.CheckpointGate. On a split fleet they live on different nodes,
  # so the worker can afford a big lane (it never runs the gate, and its pool is
  # larger). But config/config.exs is the DEFAULT — it is what an unsplit node
  # runs, and an unsplit node runs BOTH. There the two stack on one pool:
  #
  #     sum(queues) + CheckpointGate.limit()  must fit POOL_SIZE
  #
  # A value tuned for the worker landing here is exactly how you rebuild the
  # 2026-07-09 pool-exhaustion loop on every node that has no role set. Raise
  # the lane for the worker in config/runtime.exs (the ENGRAM_NODE_ROLE=worker
  # arm), never here.
  test "crdt_checkpoint default is sized for a node that ALSO runs the inline gate" do
    lane = configured_queue_limit(:crdt_checkpoint)

    assert is_integer(lane) and lane >= 1 and lane <= 3,
           "crdt_checkpoint default should be 1..3 (got #{inspect(lane)}).\n" <>
             "This is the default every UNSPLIT node runs, and an unsplit node also\n" <>
             "runs the inline CheckpointGate — the two stack on one pool. If you are\n" <>
             "raising this for the dedicated worker, do it in config/runtime.exs\n" <>
             "under the ENGRAM_NODE_ROLE=worker arm instead."
  end

  # The whole point of the runtime override is that it raises ONE queue without
  # dropping the others. Config deep-merges nested keyword lists, but that
  # is a language guarantee this config leans on hard enough to pin down: get it
  # wrong and the worker silently boots with crdt_checkpoint as its ONLY queue,
  # and embeds stop for everyone.
  test "a partial queues override merges into the base list rather than replacing it" do
    base = Application.fetch_env!(:engram, Oban)

    merged =
      Config.__merge__(
        [engram: [{Oban, base}]],
        engram: [{Oban, [queues: [crdt_checkpoint: 6]]}]
      )

    queues = merged[:engram][Oban][:queues]

    assert Keyword.get(queues, :crdt_checkpoint) == 6
    assert Keyword.get(queues, :embed) == configured_queue_limit(:embed)

    assert Enum.sort(Keyword.keys(queues)) ==
             Enum.sort(Keyword.keys(Application.fetch_env!(:engram, Oban)[:queues])),
           "the override dropped or added a queue — the worker would boot with the wrong set"
  end

  defp configured_queue_limit(queue) do
    Application.fetch_env!(:engram, Oban)[:queues] |> Keyword.get(queue)
  end

  # The configured queue list. `testing: :manual` (config/test.exs) deep-merges
  # into the base `config/config.exs` Oban config, so `:queues` is the real
  # base list here. Guard against an env that stubs it to `false`/`nil` — that
  # would mean NO worker can run, which is itself a misconfiguration, not a
  # silently-empty allowlist that passes the test vacuously.
  defp configured_queues do
    case Application.fetch_env!(:engram, Oban)[:queues] do
      queues when is_list(queues) and queues != [] ->
        Keyword.keys(queues)

      other ->
        flunk(
          "config :engram, Oban, queues: must be a non-empty keyword list, got: " <>
            inspect(other)
        )
    end
  end

  # Pull the worker's actual queue from a built changeset so it reflects the
  # real `use Oban.Worker, queue:` value (no reliance on private internals).
  # If a worker overrides `new/1` to require args and raises on `%{}`, surface
  # that as its own offender instead of crashing the whole guard.
  defp worker_queue(mod) do
    mod.new(%{})
    |> Ecto.Changeset.get_field(:queue)
    |> String.to_existing_atom()
  rescue
    error -> {:could_not_build, Exception.message(error)}
  end
end
