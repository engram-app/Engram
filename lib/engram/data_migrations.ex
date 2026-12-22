defmodule Engram.DataMigrations do
  @moduledoc """
  Completion ledger for self-healing data migrations. See
  `docs/context/data-migrations-ledger.md`.

  A migration is done for `version` when its row holds that version or a
  higher one (a rollback to older code must not redo newer work) and
  `completed_at` is set. Bumping the version in code reopens it.

  The ledger only saves work: every reader must still handle rows in any
  older format, so a row an old node writes after `mark_done/2` is readable
  and the next version bump picks it up.
  """
  import Ecto.Query

  alias Engram.Backfill.IdWindows
  alias Engram.DataMigrations.Entry
  alias Engram.Notes.Note
  alias Engram.Repo

  @in_flight ~w(available scheduled executing retryable)
  # Notes per `any_row?/1` window.
  @window 1_000

  @spec done?(String.t(), pos_integer()) :: boolean()
  def done?(name, version) do
    # Only `true` is cached: done goes back to not-done only through a code
    # change (which restarts the node) or `reopen/2` (which drops the entry
    # on every node, `forget/2`).
    case :persistent_term.get({__MODULE__, name, version}, false) do
      true ->
        true

      false ->
        done =
          Repo.exists?(
            from(e in Entry,
              where: e.name == ^name and e.version >= ^version and not is_nil(e.completed_at)
            )
          )

        if done, do: :persistent_term.put({__MODULE__, name, version}, true)
        done
    end
  end

  @doc """
  When `name` was last verified complete at `version` (or higher): the
  `completed_at` every `mark_done/2` rewrites, `nil` while it is open (never
  done, bumped, or reopened by a re-verify that found work). A read, not the
  cached `done?/2`: a reopened migration must stop being trusted at once.
  """
  @spec completed_at(String.t(), pos_integer()) :: DateTime.t() | nil
  def completed_at(name, version) do
    Repo.one(
      from(e in Entry,
        where: e.name == ^name and e.version >= ^version and not is_nil(e.completed_at),
        select: e.completed_at
      )
    )
  end

  @doc """
  Marks `name` done at `version`. A no-op on a row already at a higher
  version: during a rolling deploy an old node finishing its older version
  must neither lower the version nor close the newer version's work.
  """
  @spec mark_done(String.t(), pos_integer()) :: :ok
  def mark_done(name, version) do
    now = DateTime.utc_now()

    # insert_all, not insert!: a conflict the WHERE filters out updates no row,
    # which insert! reports as a stale entry.
    {_, _} =
      Repo.insert_all(
        Entry,
        [%{name: name, version: version, completed_at: now, inserted_at: now, updated_at: now}],
        on_conflict:
          from(e in Entry,
            where: e.version <= ^version,
            update: [set: [version: ^version, completed_at: ^now, updated_at: ^now]]
          ),
        conflict_target: :name
      )

    # The readers cache "not done" for a minute (`Location.on?/0`). Left
    # alone, a ledger that completed kept names off and refused every folder
    # move `not_ready` (REST 503) until it expired (Engram#2863).
    Engram.Notes.Location.done_everywhere(name)
  end

  @doc "True when `name` was started at `version` and is not done: `note_open/2` ran, `mark_done/2` did not."
  @spec open?(String.t(), pos_integer()) :: boolean()
  def open?(name, version) do
    Repo.exists?(
      from(e in Entry,
        where: e.name == ^name and e.version == ^version and is_nil(e.completed_at)
      )
    )
  end

  @doc """
  Records that a pass left `name` unfinished and returns the row. `opened_at`
  is set on insert and whenever the work (re)opens (a higher version, or a
  row that was closed); otherwise it keeps the original first-seen time, so
  age since `opened_at` measures how long it has been stuck. The stored
  version only ever rises: an old node in a mixed-version fleet must not
  lower it, or the new node's next call would read a bump and reset the
  clock.
  """
  @spec note_open(String.t(), pos_integer()) :: struct()
  def note_open(name, version) do
    now = DateTime.utc_now()

    update =
      from(e in Entry,
        update: [
          set: [
            opened_at:
              fragment(
                "CASE WHEN ? < ? OR ? IS NOT NULL OR ? IS NULL THEN ? ELSE ? END",
                e.version,
                ^version,
                e.completed_at,
                e.opened_at,
                ^now,
                e.opened_at
              ),
            alerted_at:
              fragment(
                "CASE WHEN ? < ? OR ? IS NOT NULL OR ? IS NULL THEN NULL ELSE ? END",
                e.version,
                ^version,
                e.completed_at,
                e.opened_at,
                e.alerted_at
              ),
            version: fragment("GREATEST(?, ?)", e.version, ^version),
            completed_at: nil,
            updated_at: ^now
          ]
        ]
      )

    Repo.insert!(
      %Entry{name: name, version: version, opened_at: now},
      on_conflict: update,
      conflict_target: :name,
      returning: true
    )
  end

  @doc """
  True when `name` is done and its last verification (`completed_at`, set by
  every `mark_done/2`) is older than `cutoff`.
  """
  @spec verified_before?(String.t(), DateTime.t()) :: boolean()
  def verified_before?(name, cutoff) do
    Repo.exists?(from(e in Entry, where: e.name == ^name and e.completed_at < ^cutoff))
  end

  @doc """
  Reopens a done migration (a re-verify found work, or an operator after a
  restore with triggers disabled): `note_open/2` clears `completed_at` and
  restarts the stuck clock, and every node drops its cached `done?`: this
  one at once, its peers on the cache-sync broadcast
  (`Engram.Cluster.CacheSync`, applied by `Engram.Cache.Server`). Without
  the broadcast a peer that cached `true` kept skipping the migration until
  it restarted, which mattered once the trigger-kept ledgers stopped
  re-verifying daily.
  """
  @spec reopen(String.t(), pos_integer()) :: :ok
  def reopen(name, version) do
    _ = note_open(name, version)
    :ok = forget(name, version)

    Engram.Cluster.CacheSync.broadcast_from(
      Process.whereis(Engram.Cache.Server),
      {:data_migration_reopen, name, version}
    )
  end

  @doc """
  Drops this node's cached `done?` for `name` at `version` (a reopen, here or
  on a peer), and its id-window walk of that name: a reopen means work exists
  again, so a walk already past it must start over rather than close the
  ledger clean.
  """
  @spec forget(String.t(), pos_integer()) :: :ok
  def forget(name, version) do
    _ = :persistent_term.erase({__MODULE__, name, version})
    # The readers' own cache of the ledger row (`Location.names_only?/0`):
    # left alone, a reopened `note_name_key` kept names the only address
    # for its TTL, and the rows it reopened for were found at no path.
    :ok = Engram.Notes.Location.forget_done(name)
    Engram.Backfill.IdWindows.reset_walk(name)
  end

  @doc """
  True when this node holds a cached `done?` for `name` at `version`. For the
  reopen runbook: after `reopen/2`, every node must answer `false`.
  """
  @spec cached_done?(String.t(), pos_integer()) :: boolean()
  def cached_done?(name, version), do: :persistent_term.get({__MODULE__, name, version}, false)

  @doc """
  Holds an OPEN row's stuck clock while its migration is disabled: resets
  `opened_at` to now and clears `alerted_at`. Never creates a row and never
  touches a done one.
  """
  @spec hold_clock(String.t()) :: :ok
  def hold_clock(name) do
    now = DateTime.utc_now()

    Repo.update_all(
      from(e in Entry,
        where: e.name == ^name and is_nil(e.completed_at) and not is_nil(e.opened_at)
      ),
      set: [opened_at: now, alerted_at: nil, updated_at: now]
    )

    :ok
  end

  @doc """
  `hold_clock/1` for every OPEN row no migration in `names` owns (an
  `index_versions:*` key a deploy left behind, #2494): reviving one later
  must not page "stuck" for the span nobody ran it. Returns how many.
  """
  @spec hold_orphans([String.t()]) :: non_neg_integer()
  def hold_orphans(names) do
    now = DateTime.utc_now()

    {count, _} =
      Repo.update_all(
        from(e in Entry,
          where: e.name not in ^names and is_nil(e.completed_at) and not is_nil(e.opened_at)
        ),
        set: [opened_at: now, alerted_at: nil, updated_at: now]
      )

    count
  end

  @spec mark_alerted(String.t()) :: :ok
  def mark_alerted(name) do
    now = DateTime.utc_now()
    Repo.update_all(from(e in Entry, where: e.name == ^name), set: [alerted_at: now])
    :ok
  end

  @doc """
  True if `queryable`, a `notes` query, returns a row in any tenant. Walks
  `notes` in id windows (`Engram.Backfill.IdWindows.any?/3`) and asks only
  inside each window, the window's rows read by primary key
  (`IdWindows.by_id/2`), stopping at the first hit: each statement reads one
  window, so "is anything left?" stays bounded however rare the answer is
  (#2276). The old single EXISTS walked the whole table, slowest when
  almost done. Fleet-wide on the maintenance pool, else per user inside that
  user's RLS context; never a cross-tenant read on the app pool, which FORCE
  RLS turns into zero rows (#1349).
  """
  @spec any_row?(Ecto.Queryable.t()) :: boolean()
  def any_row?(queryable) do
    query = Ecto.Queryable.to_query(queryable)

    IdWindows.any?(
      Note,
      fn ids, %{repo: repo} -> repo.exists?(IdWindows.by_id(query, ids)) end,
      batch_size: @window
    )
  end

  @doc "True while any job of `worker` is queued or running."
  @spec jobs_in_flight?(module()) :: boolean()
  def jobs_in_flight?(worker) do
    name = worker |> Atom.to_string() |> String.replace_prefix("Elixir.", "")
    Repo.exists?(from(j in Oban.Job, where: j.worker == ^name and j.state in @in_flight))
  end

  @doc false
  def reset_cache do
    for {{__MODULE__, _, _} = key, _} <- :persistent_term.get(), do: :persistent_term.erase(key)
    IdWindows.reset_walks()
  end
end
