defmodule Engram.Workers.BackfillCrdtHead do
  @moduledoc """
  Warm NULL note heads (`crdt_head`, read from the body row) so the sync manifest
  (`SyncController.manifest`) serves a real head marker per note instead of
  `nil`. The manifest passes `crdt_head` through as-is (a NULL flows as `nil`),
  so a cold client can only diff its per-note heads once the column is
  populated; this worker fills NULLs off the request path.

  Two job shapes, both per (user, vault):

    * `"note_ids"`: the hourly shape. `enqueue_all/1` already found which
      notes are cold, so the job re-checks only those ids by primary key
      (`IdWindows.by_id/2`) and rebuilds the cold ones: O(cold notes), not
      O(notes in the vault). Prod 2026-12-12: one new note made the old
      shape walk a whole 12.6k-note vault, 2 to 11.6 s per run.
    * `"cursor"`: the vault walk. Walks notes whose head is cold,
      cursor-batched, re-enqueuing itself until the vault is drained. Used
      after a sweep that rewrote every state (`enqueue_user/1`) and by the
      daily `enqueue_all(walk: true)`, which also catches a split
      (`NoteBody.head_cold/0`) that no discovery path names by id.

  Each cold note's doc is rebuilt ONCE via `CrdtTransport.backfill_head/3`
  (which persists the computed head).

  Idempotent: the `is_nil(crdt_head)` predicate drops any note already set (by
  `update_v1` or a prior batch), so a retry or a second `enqueue_all/0` never
  re-rebuilds a note.

  Enqueued hourly by `Engram.Workers.WarmCrdtHeads`, and per user after a DEK
  rotation or an envelope re-encode (`enqueue_user/1`), never by hand.
  """

  # No `unique`: a cursor worker re-enqueues its own successor mid-run, which
  # collides with `:incomplete` uniqueness (the running job counts) and would
  # drop the successor, killing the loop after one batch. The `is_nil(crdt_head)`
  # filter already makes the work idempotent, so a duplicate enqueue_all just
  # does converging, harmless re-scans. The hourly `WarmCrdtHeads` cron skips
  # its enqueue while any job of this worker is in flight.
  use Oban.Worker, queue: :crdt_backfill, max_attempts: 5

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Backfill.IdWindows
  alias Engram.Backfill.TenantScan
  alias Engram.Crypto.RotationGate
  alias Engram.Jobs
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.{CrdtTransport, Note, NoteBody}
  alias Engram.Repo
  alias Engram.Vaults
  alias Engram.Vaults.Vault

  @default_batch_size 100
  # NULL-head notes examined per hourly run (see `enqueue_all/0`).
  @candidate_cap 5_000
  @cursor "warm_crdt_heads"
  @start_cursor "00000000-0000-0000-0000-000000000000"

  # `Jobs.longest_timeout/0` (55 min), just under the Lifeline `rescue_after`. This walks every row it
  # owns, and none of the long queues (crdt_backfill/export/cleanup) is
  # user-facing — a slot held here costs nothing, while a kill mid-rotation
  # costs a lot. Finite is the point, not tight. See #1496.
  @impl Oban.Worker
  def timeout(_job), do: Engram.Jobs.longest_timeout()

  # Config-overridable so a test can exercise the cursor re-enqueue loop without
  # inserting @default_batch_size+1 notes. Prod uses the default.
  defp batch_size,
    do: Application.get_env(:engram, :crdt_head_backfill_batch_size, @default_batch_size)

  @doc """
  Enqueue the head backfill for every live vault that still has a cold
  candidate note (the worker discards a deleted vault's jobs). Returns the
  job count. Run by `Engram.Workers.WarmCrdtHeads`.

  By default each job carries the cold note ids of its vault (at most
  `batch_size/0` per job) and checks only those. `walk: true` (daily)
  enqueues one cursor walk per such vault instead.
  """
  @spec enqueue_all(keyword()) :: non_neg_integer()
  def enqueue_all(opts \\ []) do
    # Candidates, with no index on the head (a partial index on
    # `crdt_head IS NULL` makes every CRDT append, which clears the head, and
    # every warm a non-HOT body write; `NoteBodyReadTest` guards that):
    #   * recent: notes written since the last run, from the sync change
    #     sequence (`Engram.Maintenance.ChangeFeed`, index reads only); a
    #     checkpoint that changes the note takes a seq. Heads re-checked by
    #     primary key in `live_pairs/1`.
    #   * backstop: the next `candidate_cap/0` body rows in key order from a
    #     persisted cursor (`Engram.Maintenance.Cursor`), wrapping at the end:
    #     bounded rows per run, and the whole table every N/cap hours.
    # Not the hourly walk of every `notes` row (Job Load Audit 2026-11-03:
    # 2.7 GB). `TenantScan.all/2`: the maintenance pool on SaaS, per tenant
    # elsewhere (never a cross-tenant read on the app pool, #1349).
    cap = candidate_cap()

    from = Cursor.get(@cursor)

    window =
      cap
      |> null_head_query(from && {from["user_id"], from["note_id"]})
      |> TenantScan.all()
      |> Enum.sort_by(&{&1.user_id, &1.note_id})
      |> Enum.take(cap)

    last = List.last(window)

    :ok =
      Cursor.advance(
        @cursor,
        last && %{"user_id" => last.user_id, "note_id" => last.note_id},
        length(window),
        cap
      )

    {changed, commit} = Engram.Maintenance.ChangeFeed.changed("warm_crdt_heads:feed")
    recent = for n <- changed, do: %{user_id: n.user_id, note_id: n.id}

    candidates = Enum.uniq(Enum.filter(window, & &1.null?) ++ recent)

    cold = live_cold(candidates)

    # No `unique` on this worker, so bulk insert drops nothing a single one
    # deduped (#2169: one hourly tick must not be one insert per vault).
    count =
      cold
      |> job_args(Keyword.get(opts, :walk, false))
      |> Enum.map(&__MODULE__.new/1)
      |> Jobs.insert_chunked()

    # The feed moves only once its candidates are queued.
    :ok = commit.()
    count
  end

  @doc false
  # The next `cap` body rows in key order, flagged when the head is NULL.
  # Public so the plan test pins the primary key.
  def null_head_query(cap, after_key \\ nil) do
    from(b in NoteBody,
      order_by: [b.user_id, b.note_id],
      select: %{user_id: b.user_id, note_id: b.note_id, null?: is_nil(b.crdt_head)},
      limit: ^cap
    )
    |> after_key(after_key)
  end

  defp after_key(query, nil), do: query

  defp after_key(query, {user_id, note_id}) do
    where(
      query,
      [b],
      fragment(
        "(?, ?) > (?::uuid, ?::uuid)",
        b.user_id,
        b.note_id,
        type(^user_id, Ecto.UUID),
        type(^note_id, Ecto.UUID)
      )
    )
  end

  defp candidate_cap,
    do: Application.get_env(:engram, :crdt_head_candidate_cap, @candidate_cap)

  # The daily walk: one cursor job per vault with a cold candidate.
  defp job_args(cold, true = _walk) do
    cold
    |> Enum.map(fn {user_id, vault_id, _id} -> {user_id, vault_id} end)
    |> Enum.uniq()
    |> Enum.map(fn {user_id, vault_id} ->
      %{"user_id" => user_id, "vault_id" => vault_id, "cursor" => @start_cursor}
    end)
  end

  # Hourly: the cold ids themselves, `batch_size/0` per job, so a job's
  # args and its re-check stay bounded however many notes went cold.
  defp job_args(cold, false) do
    cold
    |> Enum.group_by(fn {user_id, vault_id, _id} -> {user_id, vault_id} end, &elem(&1, 2))
    |> Enum.flat_map(fn {{user_id, vault_id}, ids} ->
      ids
      |> Enum.sort()
      |> Enum.chunk_every(batch_size())
      |> Enum.map(&%{"user_id" => user_id, "vault_id" => vault_id, "note_ids" => &1})
    end)
  end

  # The live candidate notes whose head is cold, as `{user_id, vault_id,
  # note_id}`: one primary-key probe per note.
  defp live_cold([]), do: []

  defp live_cold(candidates) do
    # The candidates are read by primary key (`IdWindows.by_id/2`), with the
    # predicate `IdWindows.all/2` used here before (#2403): no join to
    # `note_bodies`, whose user-leading index the planner otherwise walked
    # once per candidate under a tenant's RLS (CI: one statement past the
    # 15 s checkout). A head is cold when either copy is (`NoteBody.head_cold/0`,
    # a primary-key probe of the body row).
    query = fn ids ->
      from(n in Note,
        as: :note,
        join: v in Vault,
        on: v.id == n.vault_id and is_nil(v.deleted_at),
        where: n.kind == "note" and is_nil(n.deleted_at),
        where: ^NoteBody.head_cold(),
        distinct: true,
        select: {n.user_id, n.vault_id, n.id}
      )
      |> IdWindows.by_id(ids)
    end

    case TenantScan.pool() do
      {:fleet, repo} ->
        repo.all(query.(Enum.map(candidates, & &1.note_id)))

      # Per tenant: each user's own candidates only, never every id per user.
      :per_user ->
        candidates
        |> Enum.group_by(& &1.user_id, & &1.note_id)
        |> Enum.flat_map(fn {user_id, ids} ->
          Repo.with_tenant!(user_id, fn -> Repo.all(query.(ids)) end)
        end)
    end
    |> Enum.uniq()
  end

  @doc """
  Enqueue one job per vault of `user_id`, right after a sweep that rewrote
  every `crdt_state_ciphertext` (DEK rotation, envelope re-encode), so the
  heads the trigger NULLed do not wait for the hourly run.
  """
  @spec enqueue_user(Ecto.UUID.t()) :: :ok
  def enqueue_user(user_id) do
    # `vaults` is RLS-scoped, so an unscoped read returns [] and silently
    # enqueues nothing. The inserts stay OUTSIDE the tenant scope: `oban_jobs`
    # has no RLS, and `with_tenant/2` drops the connection to `engram_app`.
    {:ok, vault_ids} =
      Repo.with_tenant(user_id, fn ->
        from(v in Vault, where: v.user_id == ^user_id, select: v.id)
        |> Repo.all(skip_tenant_check: true)
      end)

    vault_ids
    |> Enum.map(&__MODULE__.new(%{"user_id" => user_id, "vault_id" => &1}))
    |> Jobs.insert_chunked()

    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id, "vault_id" => vault_id} = args}) do
    # A job without `note_ids` (enqueue_user, the daily walk, or one queued
    # by an older release) walks the vault from its cursor.
    work =
      case args do
        %{"note_ids" => ids} when is_list(ids) -> {:ids, ids}
        _ -> {:cursor, args["cursor"] || @start_cursor}
      end

    # Gate DEK-touching work during a per-user rotation window (parity with
    # the other DEK-touching workers): backfill_head -> load_doc decrypts crdt_state,
    # which can transiently fail mid-rotation. crdt_head itself is rotation-
    # invariant (a hash of plaintext clock counts), so this is quiet-during-
    # rotation, not a correctness gate.
    case RotationGate.check(user_id) do
      {:error, :rotation_in_progress} -> {:snooze, 60}
      {:error, :user_not_found} -> {:discard, :user_deleted}
      :ok -> run(user_id, vault_id, work)
    end
  end

  defp run(user_id, vault_id, work) do
    case Accounts.get_user(user_id) do
      nil ->
        {:discard, :user_deleted}

      user ->
        case Vaults.get_vault(user, vault_id) do
          {:ok, vault} -> backfill(user, vault, work)
          {:error, :not_found} -> {:discard, :vault_deleted}
        end
    end
  end

  # Only the named notes, each re-read by primary key: still in this vault,
  # live, and still cold (an edit or a peer warm since discovery drops it).
  defp backfill(user, vault, {:ids, ids}) do
    {:ok, cold} =
      Repo.with_tenant(user.id, fn ->
        from(n in Note,
          as: :note,
          where: n.vault_id == ^vault.id and n.kind == "note" and is_nil(n.deleted_at),
          where: ^NoteBody.head_cold(),
          select: n.id
        )
        |> IdWindows.by_id(ids)
        |> Repo.all()
      end)

    Enum.each(cold, fn id -> CrdtTransport.backfill_head(user, vault, id) end)
    :ok
  end

  defp backfill(user, vault, {:cursor, cursor}) do
    limit = batch_size()

    {:ok, ids} =
      Repo.with_tenant(user.id, fn ->
        from(n in Note,
          as: :note,
          where:
            n.vault_id == ^vault.id and n.kind == "note" and n.id > ^cursor and
              is_nil(n.deleted_at),
          where: ^NoteBody.head_cold(),
          order_by: [asc: n.id],
          select: n.id,
          limit: ^limit
        )
        |> Repo.all()
      end)

    # backfill_head/3 manages its own tenant scoping (load_doc + store_head), so
    # it is called outside the batch-select transaction, once per note.
    Enum.each(ids, fn id -> CrdtTransport.backfill_head(user, vault, id) end)

    # A full batch means more remain — re-enqueue the next cursor. Bind the whole
    # `if` (it yields the insert result or nil) so its value isn't a discarded
    # non-trivial return (:unmatched_returns).
    _ =
      if length(ids) == limit do
        %{"user_id" => user.id, "vault_id" => vault.id, "cursor" => List.last(ids)}
        |> __MODULE__.new()
        |> Oban.insert()
      end

    :ok
  end
end
