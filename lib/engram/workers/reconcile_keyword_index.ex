defmodule Engram.Workers.ReconcileKeywordIndex do
  @moduledoc """
  Keeps the kwsearch keyword index equal to Postgres with no operator step
  (search storage roadmap P2 tasks 3 and 5): the first bulk load of existing
  notes, every reload after an index change, and the drift and orphan
  repair. All of it through the bulk endpoint
  (`Engram.KeywordStore.Tantivy.Bulk`), never through `keyword_feed` (F2).

  ## Version stamp + reconcile

  The walk's target is `"<kwsearch epoch>:<@version>"`. kwsearch starts a new
  epoch for a new index and after a feed gap, and stays `rebuilding` (not
  serving) until told the epoch is loaded. `@version` is bumped here when the
  docs a note produces change. A target the stored cursor has not finished
  is a FULL walk: every note with chunk rows plus every note kwsearch lists.
  A full walk that skipped no note tells a rebuilding kwsearch
  (`Client.rebuilt/1`); one that skipped notes does not, and runs again a
  day later (a partial index never serves).

  A kwsearch that reports `rebuilding` for a target this cursor already
  finished (a snapshot restored from before the load ended, or a lost
  `rebuilt` call) gets a new full walk, never a bare `rebuilt` (review M4).

  After that, a DIFF walk runs daily. Per user first: kwsearch's doc count
  and point digest (`Client.digest/1`, `Engram.KeywordStore.Tantivy.Digest`)
  against the user's chunk rows on live notes; an equal user is skipped
  whole. A user that differs is walked per page of notes: kwsearch's doc
  count and digest per note (`Client.notes/4`, the same id range) against
  the chunk rows. Embedded point ids are content-derived, so an edit at an
  equal chunk count still differs; floor (keyword-only) point ids are not,
  so a floor note's equal-count edit does not (Engram#2933). Only notes that differ are pushed; a note
  kwsearch holds that Postgres no longer has (gone or trashed) is pushed
  with an empty point set, the Tantivy orphan pass (index docs vs chunk
  rows). Every note a diff pushes is a repair the feed should have made:
  `[:engram, :keyword_reconcile, :repair]` (`notes`) and a warning with
  the user and note ids, one of each per `note` state: `live`, or `gone`
  (trashed or missing: leftovers no search shows). Users miss results only
  through a `live` one.

  Two things bring the next diff forward (Engram#3157):

    * a release that repairs notes the older one could not bumps `@recheck`:
      a finished cursor without it is due at the next hourly run. The walk
      stores it, so that is once per generation, whatever restarts after.
    * a diff that repaired a note runs again about an hour later, to prove the
      repair held (no walk re-indexes or embeds anything): at most #{3}
      times in a row, counted until a walk repairs nothing. A note that never heals so costs one walk a day, not 24.

  ## Per generation, and the verify pass before a side load serves

  Each kwsearch generation in `:kwsearch_write_gens`
  (`Engram.KeywordStore.Tantivy.Gens`) is walked against its own epoch with
  its own cursor (gen 1 keeps the `keyword_reconcile` cursor; gen N uses
  `keyword_reconcile:gN`), the read generation first; one generation per
  run. A generation that is NOT the read one (a new format loading beside
  the served one) does not say `rebuilt` right after its full walk: a
  verify walk follows, the diff walk's per-user digest against Postgres
  (doc count and point digest), pushing any note that differs. That pass
  catches a write whose transaction still read the old `write_gens`, so it
  wrote no row for the new generation, after the full walk had read its
  note. Only a verify walk that skipped no note says `rebuilt`; reads
  switch afterwards, by the `:kwsearch_read_gen` setting.

  ## Bounded per job (review H2)

  The cursor names a user AND a note inside them (`Engram.Maintenance.Cursor`),
  so a walk resumes mid-user. Postgres pages are #{500} notes; reads are
  grouped to at most #{8_000_000} content bytes (`note_bodies.content_bytes`)
  and #{200} notes, one tenant per transaction; one job stops after
  #{64_000_000} bytes or #{4} minutes and chains the next 60 s out. A note
  bigger than a read goes alone. So a huge user makes steady progress and no
  job holds more than one read group's content.

  A user mid DEK rotation or a kwsearch error halts the run where it is; a
  run's outcome is `[:engram, :keyword_reconcile, :run]` (`outcome`, notes
  pushed and skipped).

  ## One walk at a time

  One queued job (`Engram.Jobs`: by worker, any args), and the body runs
  under a session advisory lock, so the hourly cron landing on a running
  walk exits at once (review M7).

  A no-op unless the feed is written (`Engram.KeywordStore.feed?/0`, off by
  default) and `:keyword_reconcile` is not false (kill switch, default on:
  a reviewed flags PR on prod and staging, read before every job). It never changes what searches read. Soft-deleted accounts
  are not walked; their kwsearch docs stay until the purge (as the feed
  writes nothing for a reversible soft delete).
  """
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: Engram.Jobs.unique(__MODULE__)

  import Bitwise
  import Ecto.Query
  import Engram.KeywordStore.Tantivy.Digest, only: [point_sql: 1]

  alias Engram.Accounts.User
  alias Engram.Crypto.RotationGate
  alias Engram.KeywordStore
  alias Engram.KeywordStore.Tantivy.Bulk
  alias Engram.KeywordStore.Tantivy.Client
  alias Engram.KeywordStore.Tantivy.Digest
  alias Engram.KeywordStore.Tantivy.Gens
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.{ChunkPoint, Note, NoteBody}
  alias Engram.Repo
  alias Engram.ServiceConfig

  require Logger

  # Bump when the docs a note produces change shape (not for tokenizer
  # changes: those re-upsert through the resparse and the feed).
  @version 1
  @cursor "keyword_reconcile"
  @lock "keyword_reconcile"
  @page 500
  @read_bytes 8_000_000
  @read_notes 200
  @job_bytes 64_000_000
  @job_ms :timer.minutes(4)
  @every_s 60
  @diff_every_s 86_400
  # Bump when a release repairs notes the older one pushed in vain.
  @recheck 1
  # Under an hour, so the next hourly cron takes it.
  @repeat_after_s 3_300
  @max_repeats 3
  # The per-user digest read's statement_timeout: past it the user is
  # walked page by page instead (review Low 5).
  @digest_ms 5_000
  # A note that kwsearch's listing does not hold: no vault, no docs, no
  # digest.
  @unlisted {nil, 0, nil}
  # A page that pushed nothing.
  @nothing %{pushed: 0, skipped: 0, repaired: 0}

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(10)

  @doc "False while the `:keyword_reconcile` kill switch is off."
  @spec enabled?() :: boolean()
  def enabled?, do: ServiceConfig.get(:keyword_reconcile, true) != false

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    # The epochs are read before the lock, as before generations: a
    # kwsearch that answers for no generation (unreachable, off) never
    # takes the lock, and a run that finds the lock held reads nothing past
    # `/cursor` (review M7).
    with true <- KeywordStore.feed?() and enabled?(),
         [_ | _] = epochs <- epochs(Gens.walk_order()) do
      case with_lock(fn -> run_gens(epochs, System.system_time(:second)) end) do
        :busy ->
          :ok

        result ->
          _ =
            if result == :more, do: {:ok, _} = %{} |> new(schedule_in: @every_s) |> Oban.insert()

          {:ok, result}
      end
    else
      _off_or_unreachable -> :ok
    end
  end

  # Each walked generation kwsearch reports, with its gen; one it cannot
  # report (unreachable, or not held) is left out.
  defp epochs(gens) do
    for gen <- gens, {:ok, epoch} <- [Client.epoch(gen)], do: Map.put(epoch, :gen, gen)
  end

  # The first generation with work due runs; the rest wait for a later run.
  defp run_gens(epochs, now) do
    Enum.reduce_while(epochs, :idle, fn epoch, idle ->
      case run(epoch, now) do
        :idle -> {:cont, idle}
        result -> {:halt, result}
      end
    end)
  end

  defp gen(epoch), do: Map.get(epoch, :gen, 1)

  defp cursor_name(epoch) do
    case gen(epoch) do
      1 -> @cursor
      g -> "#{@cursor}:g#{g}"
    end
  end

  @doc """
  The last finished walk of the generation searches read, or nil while none
  has finished or one is running, and while kwsearch does not answer, is
  loading, or serves another index than that walk checked (it lost its data
  since). `repaired` counts live notes and leftovers of deleted ones alike.
  `repeats` is 0 when the walk before it repaired nothing, nil when unknown.
  """
  @spec last_walk() ::
          %{
            done_at: integer(),
            repaired: non_neg_integer(),
            skipped: non_neg_integer(),
            repeats: non_neg_integer() | nil
          }
          | nil
  def last_walk do
    gen = Gens.read_gen()

    with {:ok, %{rebuilding: false} = epoch} <- Client.epoch(gen),
         %{"done_at" => at, "mode" => mode} = walk
         when is_integer(at) and mode in ~w(diff verify) <- Cursor.get(cursor_name(%{gen: gen})),
         true <- walk["target"] == target(epoch) do
      %{
        done_at: at,
        repaired: walk["repaired"] || 0,
        skipped: walk["skipped"] || 0,
        repeats: walk["repeats"]
      }
    else
      _none_running_or_other_index -> nil
    end
  end

  defp target(epoch), do: "#{epoch.id}:#{@version}"

  # A side load (not the read generation) verifies before it says rebuilt.
  defp verify?(epoch), do: gen(epoch) != Gens.read_gen()

  # A session advisory lock held for the whole run, so a second job (the
  # cron landing on a running walk) gets `:busy`. It sits on a session of
  # its own (`Engram.Release.lock_session/1`), never a pooled checkout: a
  # run that kept one pool connection for its walk hit the pool's 15 s
  # checkout limit and was disconnected mid walk (staging job 575454,
  # 2026-12-17). Closing the session releases the lock, even after a raise
  # or a killed job; a session that loses its backend kills the job rather
  # than walk on unlocked.
  @doc false
  @spec with_lock((-> result)) :: result | :busy when result: term()
  def with_lock(fun) do
    Engram.Release.with_lock_session(Repo.config(), fn conn ->
      %{rows: [[got?]]} =
        Postgrex.query!(conn, "SELECT pg_try_advisory_lock(hashtextextended($1, 0))", [@lock])

      if got?, do: fun.(), else: :busy
    end)
  end

  @doc """
  One run against kwsearch at `epoch` (`Client.epoch/0`): `:more` while the
  walk has work left, `:done` when this run finished it, `:idle` when there
  was nothing due, `:halted` when it stopped on an error. A run that raises
  emits a `crashed` run event, then raises.
  """
  @spec run(
          %{
            required(:id) => String.t(),
            required(:rebuilding) => boolean(),
            optional(:gen) => pos_integer()
          },
          integer()
        ) ::
          :more | :done | :idle | :halted | :rebuilt_failed
  def run(epoch, now) do
    target = target(epoch)
    cursor = Cursor.get(cursor_name(epoch)) || %{}

    case walk(cursor, target, epoch, now) do
      :idle -> :idle
      :retry_rebuilt -> retry_rebuilt(cursor, epoch)
      walk -> counted_step(walk, epoch, now)
    end
  end

  # A raise discards the job (max_attempts 1) with no run event, which hid
  # staging's hourly crash for days (Engram#3021): count it as `crashed`
  # (`keyword_reconcile_runs_total`), then let it raise as before.
  defp counted_step(walk, epoch, now) do
    step(walk, epoch, now)
  rescue
    e ->
      run_event(%{pushed: 0, skipped: 0}, :crashed, walk["mode"])

      reraise e, __STACKTRACE__
  end

  # The last walk finished but its `rebuilt` failed: say it once more before
  # any reload. Failing again, the flag clears, so the next run reloads in
  # full (M4) rather than retrying forever (review L3).
  defp retry_rebuilt(cursor, epoch) do
    result = rebuilt(epoch)
    :ok = Cursor.put(cursor_name(epoch), Map.delete(cursor, "rebuilt_failed"))

    run_event(%{pushed: 0, skipped: 0}, result, "rebuilt")

    result
  end

  defp rebuilt(epoch) do
    case Client.rebuilt(epoch.id, gen(epoch)) do
      :ok ->
        :done

      {:error, reason} ->
        Logger.warning(
          "keyword reconcile: rebuilt refused",
          Metadata.with_category(:warning, :search, reason: Metadata.safe_reason(reason))
        )

        :rebuilt_failed
    end
  end

  defp walk(cursor, target, epoch, now) do
    done_at = cursor["done_at"]
    full = %{"target" => target, "mode" => "full", "skipped" => 0, "recheck" => @recheck}
    repeats = if (cursor["repaired"] || 0) > 0, do: (cursor["repeats"] || 0) + 1, else: 0
    diff = Map.merge(full, %{"mode" => "diff", "repeats" => repeats})

    cond do
      cursor["target"] != target -> full
      is_nil(done_at) -> cursor
      epoch.rebuilding and cursor["rebuilt_failed"] == true -> :retry_rebuilt
      # Finished, yet kwsearch still waits: a restored mid-load snapshot or a
      # lost `rebuilt`. Reload (a walk that skipped notes waits a day first).
      epoch.rebuilding and (cursor["skipped"] || 0) == 0 -> full
      now - done_at >= @diff_every_s and epoch.rebuilding -> full
      now - done_at >= @diff_every_s -> diff
      epoch.rebuilding -> :idle
      cursor["recheck"] != @recheck -> diff
      repeats in 1..@max_repeats and now - done_at >= @repeat_after_s -> diff
      true -> :idle
    end
  end

  defp step(walk, epoch, now) do
    budget = %{
      bytes: @job_bytes,
      until: System.monotonic_time(:millisecond) + @job_ms,
      gen: gen(epoch),
      cursor: cursor_name(epoch)
    }

    {result, walk, stats} = advance(walk, budget, %{pushed: 0, skipped: 0})
    result = settle(result, walk, epoch, now)

    run_event(stats, result, walk["mode"])
    result
  end

  # `advance/3` ends a run `:finished`, `:more` (budget spent) or `:halted`
  # (error); only a finished walk is settled into `:more`, `:done` or a
  # `rebuilt` result.
  defp settle(:finished, walk, epoch, now), do: finished(walk, epoch, now)
  defp settle(result, _walk, _epoch, _now) when result in [:more, :halted], do: result

  # A finished walk. A clean full walk of a rebuilding generation says
  # rebuilt, except a side load's, which runs its verify walk first
  # (moduledoc); a clean verify walk then says it.
  defp finished(walk, epoch, now) do
    clean? = (walk["skipped"] || 0) == 0 and epoch.rebuilding

    cond do
      clean? and walk["mode"] == "full" and verify?(epoch) ->
        # A fresh walk, from the first user.
        verify = %{
          "target" => walk["target"],
          "mode" => "verify",
          "skipped" => 0,
          "recheck" => @recheck
        }

        :ok = Cursor.put(cursor_name(epoch), verify)
        :more

      clean? and walk["mode"] in ["full", "verify"] ->
        say_rebuilt(walk, epoch, now)

      true ->
        :ok = Cursor.put(cursor_name(epoch), Map.merge(walk, %{"done_at" => now, "user" => nil}))
        :done
    end
  end

  defp say_rebuilt(walk, epoch, now) do
    done = Map.merge(walk, %{"done_at" => now, "user" => nil})
    result = rebuilt(epoch)

    :ok =
      Cursor.put(cursor_name(epoch), Map.put(done, "rebuilt_failed", result == :rebuilt_failed))

    result
  end

  # The one run event (`keyword_reconcile_runs_total` and its sums).
  defp run_event(stats, outcome, mode),
    do:
      :telemetry.execute([:engram, :keyword_reconcile, :run], stats, %{
        outcome: outcome,
        mode: mode
      })

  # Users in id order; inside one, its notes in pages from `walk["note"]`.
  defp advance(walk, budget, stats) do
    user = walk["user"] || next_user(walk["after_user"])

    cond do
      is_nil(user) ->
        {:finished, walk, stats}

      spent?(budget) ->
        {:more, walk, stats}

      true ->
        walk = Map.put(walk, "user", user)

        case sync_page(user, page_mode(walk["mode"]), walk["note"], budget) do
          {:ok, next_note, budget, got} ->
            stats = add(stats, got)

            walk =
              Map.merge(walk, %{
                "skipped" => (walk["skipped"] || 0) + got.skipped,
                "repaired" => (walk["repaired"] || 0) + got.repaired
              })

            walk =
              if next_note == :end,
                do: Map.merge(walk, %{"after_user" => user, "user" => nil, "note" => nil}),
                else: Map.put(walk, "note", next_note)

            :ok = Cursor.put(Map.get(budget, :cursor, @cursor), walk)
            advance(walk, budget, stats)

          {:error, reason} ->
            Logger.warning(
              "keyword reconcile halted",
              Metadata.with_category(:warning, :search,
                user_id: user,
                reason: Metadata.safe_reason(reason)
              )
            )

            {:halted, walk, stats}
        end
    end
  end

  # A verify walk compares and repairs exactly as the diff walk does.
  defp page_mode("verify"), do: "diff"
  defp page_mode(mode), do: mode

  defp spent?(budget),
    do: budget.bytes <= 0 or System.monotonic_time(:millisecond) >= budget.until

  defp add(stats, got),
    do: %{pushed: stats.pushed + got.pushed, skipped: stats.skipped + got.skipped}

  # `users` carries no RLS (Engram.Backfill.TenantScan): the id walk needs no
  # tenant.
  defp next_user(after_id) do
    from(u in User, where: is_nil(u.deleted_at), order_by: u.id, limit: 1, select: u.id)
    |> then(fn q -> if after_id, do: where(q, [u], u.id > ^after_id), else: q end)
    |> Repo.one()
  end

  @doc "A whole user in one call, unbudgeted (tests and the console)."
  @spec sync_user(String.t(), String.t()) :: :ok | {:error, term()}
  def sync_user(user_id, mode), do: sync_from(to_string(user_id), mode, nil)

  defp sync_from(user_id, mode, after_note) do
    budget = %{bytes: 1 <<< 62, until: System.monotonic_time(:millisecond) + :timer.hours(24)}

    case sync_page(user_id, mode, after_note, budget) do
      {:ok, :end, _budget, _got} -> :ok
      {:ok, next, _budget, _got} -> sync_from(user_id, mode, next)
      {:error, _} = error -> error
    end
  end

  @doc """
  One page of `user_id`'s notes after `after_note` (nil: the first page):
  compares, reads and pushes what differs (`"diff"`) or all of it
  (`"full"`), in byte-bounded read groups, within `budget` (`:bytes` left,
  a monotonic `:until`; optional `:page` and `:read_bytes` override the
  page and read-group sizes; optional `:gen`, the kwsearch generation,
  default 1). Returns the note
  id to resume after (`:end` once the user is done) with the budget left.
  """
  @spec sync_page(String.t(), String.t(), String.t() | nil, map()) ::
          {:ok, String.t() | :end, map(),
           %{
             required(:pushed) => integer(),
             required(:skipped) => integer(),
             required(:repaired) => integer(),
             optional(:last) => String.t()
           }}
          | {:error, term()}
  def sync_page(user_id, mode, after_note, budget) do
    with %User{} = user <- Repo.get(User, user_id) || :gone,
         :ok <- RotationGate.check(to_string(user_id)),
         gen = Map.get(budget, :gen, 1),
         false <- mode == "diff" and is_nil(after_note) and same_digest?(user_id, gen) do
      size = Map.get(budget, :page, @page)
      pg = page(user_id, after_note, size)
      until = if length(pg) == size, do: pg |> List.last() |> elem(0)

      with {:ok, index} <- listing(to_string(user_id), after_note, until, %{}, gen) do
        user
        |> push_groups(
          mode,
          groups(candidates(mode, pg, index), pg, Map.get(budget, :read_bytes, @read_bytes)),
          index,
          MapSet.new(pg, &elem(&1, 0)),
          budget
        )
        |> finish_page(until)
      end
    else
      :gone -> {:ok, :end, budget, @nothing}
      # The diff found the user equal to kwsearch: nothing to page.
      true -> {:ok, :end, budget, @nothing}
      {:error, _} = error -> error
    end
  end

  defp finish_page({:ok, :all, budget, got}, nil), do: {:ok, :end, budget, got}
  defp finish_page({:ok, :all, budget, got}, until), do: {:ok, until, budget, got}
  defp finish_page({:ok, {:at, note}, budget, got}, _until), do: {:ok, note, budget, got}
  defp finish_page({:error, _} = error, _until), do: error

  # Read groups in note-id order; stops between groups once the job budget
  # is spent, resuming after the last pushed note. `live`: the ids of the
  # page's live notes in Postgres.
  defp push_groups(user, mode, groups, index, live, budget) do
    Enum.reduce_while(groups, {:ok, :all, budget, @nothing}, fn
      {ids, bytes}, {:ok, _, budget, got} ->
        if spent?(budget) and got.pushed + got.skipped > 0 do
          {:halt, {:ok, {:at, last_done(got)}, budget, got}}
        else
          vaults = Map.new(ids, &{&1, index |> Map.get(&1, @unlisted) |> elem(0)})

          case Bulk.push(user, ids, vaults, Map.get(budget, :gen, 1)) do
            {:ok, counts} ->
              # Stale or tombstoned: a newer feed write won, a race, not
              # a repair.
              applied = length(ids) - counts.skipped - counts.stale - counts.tomb
              repaired = repaired(mode, user, Enum.split_with(ids, &(&1 in live)), applied)

              got = %{
                pushed: got.pushed + length(ids) - counts.skipped,
                skipped: got.skipped + counts.skipped,
                repaired: got.repaired + repaired,
                last: List.last(ids)
              }

              {:cont, {:ok, :all, %{budget | bytes: budget.bytes - bytes}, got}}

            {:error, _} = error ->
              {:halt, error}
          end
        end
    end)
  end

  defp last_done(%{last: last}), do: last

  # Outside a full (rebuild) walk every note the feed wrote is already in
  # kwsearch, so any note a diff pushes means a feed row went missing (or a
  # race with a write still in the feed): a bug to see, not routine. Ids
  # only, never content.
  #
  # kwsearch reports how many notes it applied, not which. When it refused
  # some of a mixed group, the live count is an upper bound: a live repair is
  # never reported as `gone`.
  defp repaired("diff", user, {live, gone}, pushed) when pushed > 0 do
    live_count = min(length(live), pushed)

    for {state, ids, count} <- [
          {:live, live, live_count},
          {:gone, gone, pushed - live_count}
        ],
        count > 0 do
      :telemetry.execute([:engram, :keyword_reconcile, :repair], %{notes: count}, %{
        mode: "diff",
        note: state
      })

      Logger.warning(
        "keyword reconcile repaired notes",
        # One string: every formatter prints it (the text one drops lists).
        Metadata.with_category(:warning, :search,
          user_id: user.id,
          note_ids: Enum.join(ids, " "),
          total_count: count,
          reason: state
        )
      )
    end

    pushed
  end

  defp repaired(_mode, _user, _ids, _pushed), do: 0

  # The diff's first look at a user: kwsearch's doc count and point digest
  # against the chunk rows of the user's live notes. Equal: the user is
  # skipped whole. A kwsearch that predates `/digest` (404), any kwsearch
  # error, or a failed or timed-out read here (one unbounded statement per
  # user, review Low 5): not equal, so the bounded page walk runs (and
  # halts on a real kwsearch error).
  defp same_digest?(user_id, gen) do
    with {:ok, kw} <- Client.digest(to_string(user_id), gen),
         {:ok, pg} <- pg_digest(user_id) do
      pg == kw
    else
      _ -> false
    end
  end

  defp pg_digest(user_id) do
    timeout = Application.get_env(:engram, :keyword_reconcile_digest_timeout_ms, @digest_ms)

    Repo.with_tenant(user_id, fn ->
      _ = Repo.query!("SELECT set_config('statement_timeout', $1, true)", [to_string(timeout)])
      {docs, sum} = Repo.one(user_digest_query(user_id))
      {docs, Digest.from_db(sum)}
    end)
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.warning(
        "keyword reconcile digest read failed; walking the user's pages",
        Metadata.with_category(:warning, :search,
          user_id: user_id,
          reason: Metadata.safe_reason(e)
        )
      )

      {:error, e}
  end

  @doc """
  The user's chunk rows on live notes: `{count, sum of point_sql}` (the
  app side of `Client.digest/1`). One read of the user's rows, once per
  user per daily diff.
  """
  @spec user_digest_query(String.t()) :: Ecto.Query.t()
  def user_digest_query(user_id) do
    from(p in ChunkPoint,
      join: n in Note,
      on: n.id == p.note_id,
      where: p.user_id == ^user_id and n.kind == "note" and is_nil(n.deleted_at),
      select: {count(), sum(point_sql(p.point_id))}
    )
  end

  defp candidates("full", pg, index),
    do: Enum.sort(Enum.uniq(for({id, n, _b, _d} <- pg, n > 0, do: id) ++ Map.keys(index)))

  # A note differs when its doc count or its point digest does (embedded
  # point ids are content-derived, so an equal-count edit still differs;
  # floor ids are not, Engram#2933). A kwsearch with no digest (nil) is
  # compared by count alone.
  defp candidates("diff", pg, index) do
    in_pg = MapSet.new(pg, &elem(&1, 0))

    from_pg =
      for {id, n, _b, d} <- pg, differs?(n, d, Map.get(index, id, @unlisted)), do: id

    from_index = for {id, _} <- index, not MapSet.member?(in_pg, id), do: id
    Enum.sort(from_pg ++ from_index)
  end

  defp differs?(n, _d, {_v, c, nil}), do: n != c
  defp differs?(n, d, {_v, c, kd}), do: n != c or d != kd

  # Contiguous groups of at most @read_notes notes and @read_bytes content
  # bytes; a note over the byte bound goes alone.
  defp groups(ids, pg, read_bytes) do
    bytes = Map.new(pg, fn {id, _n, b, _d} -> {id, b} end)

    ids
    |> Enum.chunk_while(
      {[], 0},
      fn id, {acc, total} ->
        size = Map.get(bytes, id, 0)

        if acc != [] and (total + size > read_bytes or length(acc) >= @read_notes),
          do: {:cont, {Enum.reverse(acc), total}, {[id], size}},
          else: {:cont, {[id | acc], total + size}}
      end,
      fn
        {[], _} -> {:cont, {[], 0}}
        {acc, total} -> {:cont, {Enum.reverse(acc), total}, {[], 0}}
      end
    )
    |> Enum.reject(&match?({[], _}, &1))
  end

  # kwsearch's notes of the user in (after_note, until]:
  # %{note_id => {vault_id, doc_count, digest | nil}}.
  defp listing(user_id, after_note, until, acc, gen) do
    with {:ok, got} <- Client.notes(user_id, after_note, until, 10_000, gen) do
      acc = Enum.reduce(got, acc, fn {n, v, c, d}, acc -> Map.put(acc, n, {v, c, d}) end)

      if length(got) == 10_000,
        do: listing(user_id, got |> List.last() |> elem(0), until, acc, gen),
        else: {:ok, acc}
    end
  end

  # One page of live notes after `after_note`: [{note_id, chunk rows with a
  # point, content bytes, their point digest}], by id, under the user's tenant, sorts off
  # (`page_query/3`).
  defp page(user_id, after_note, size) do
    {:ok, rows} =
      Repo.with_tenant(user_id, fn ->
        Repo.index_order_only(fn ->
          Repo.all(page_query(user_id, after_note, size), prepare: :unnamed)
        end)
      end)

    for {id, n, bytes, d} <- rows, do: {id, n, bytes, Digest.from_db(d)}
  end

  @doc """
  The page read: `size` live notes after `after_note` by id, each with its
  chunk count and point digest (one correlated aggregate) and content
  bytes. No GROUP BY, so the
  plan streams an index and stops at the LIMIT instead of aggregating the
  whole user first (review L4).

  Constant per page (Engram#2873): driven by the note's body row, whose
  `note_bodies_user_note_head (user_id, note_id)` yields the user's notes
  in id order from the cursor (every note has one, `Engram.Notes.NoteBody`).
  `notes` has no index leading with (user_id, id): the old read took the
  user's every note after the cursor off `notes_recent_index` and sorted
  them, O(user's notes) a page. Liveness is one `notes_pkey` probe per row
  (a LIMIT 1 lateral). Run under `Repo.index_order_only/2`, so the plan is
  an ordered index walk, never a scan plus a Sort: the user-led index, or
  for a tenant holding much of the table a `note_bodies_pkey` walk from
  the cursor to the user's last note (about page / tenant share rows,
  which the planner then costs cheaper). No new `notes` index: a plain (user_id, id) one won the
  name_terms id probe over `notes_pkey`, and `notes_manifest` (user_id,
  vault_id, id) is dropped by release P. Pinned by a plan test.
  """
  @spec page_query(String.t(), String.t() | nil, pos_integer()) :: Ecto.Query.t()
  def page_query(user_id, after_note, size) do
    # The note's chunk rows: count and point digest (`Digest`), one
    # aggregate over `chunk_points_note_position_cover` per note.
    chunks =
      from(p in ChunkPoint,
        where: p.note_id == parent_as(:body).note_id,
        select: %{n: count(), d: sum(point_sql(p.point_id))}
      )

    # A LIMIT 1 lateral (as `NameTerms.live_ref/1`): liveness stays one
    # `notes_pkey` probe per body row. A plain join let the planner hash
    # every note of the tenant (the RLS policy bounds `notes` by user).
    live =
      from(n in Note,
        where: n.id == parent_as(:body).note_id and n.kind == "note" and is_nil(n.deleted_at),
        limit: 1,
        select: %{id: n.id}
      )

    # The user's last note: an upper bound, so a `note_bodies_pkey` walk (a
    # tenant holding much of the table) stops at the user's end on the last
    # page instead of reading every later note of the table.
    last =
      from(l in NoteBody,
        where: l.user_id == ^user_id,
        order_by: [desc: l.note_id],
        limit: 1,
        select: l.note_id
      )

    from(b in NoteBody,
      as: :body,
      inner_lateral_join: _n in subquery(live),
      on: true,
      inner_lateral_join: c in subquery(chunks),
      on: true,
      where: b.user_id == ^user_id and b.note_id <= subquery(last),
      order_by: b.note_id,
      limit: ^size,
      select: {b.note_id, c.n, coalesce(b.content_bytes, 0), c.d}
    )
    |> then(fn q -> if after_note, do: where(q, [b], b.note_id > ^after_note), else: q end)
  end
end
