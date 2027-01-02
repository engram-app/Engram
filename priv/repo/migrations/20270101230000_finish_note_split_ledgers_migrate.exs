# Shared with other migrations; see the file for why it is not in lib/.
Code.require_file("migration_log.exs", __DIR__)

defmodule Engram.Repo.Migrations.FinishNoteSplitLedgersMigrate do
  use Ecto.Migration

  alias Engram.Repo.Migrations.MigrationLog

  @disable_ddl_transaction true
  @disable_migration_lock true

  @moduledoc """
  Finishes the `note_split`, `note_index_state` and `note_sizes` data
  migrations at boot (Engram#3055). This release removes their hourly
  passes and the reads that waited for them, so a note they had not reached
  would be found at no path, left out of counts, or never re-indexed.

  All three closed in the ledger (every SaaS install, and a self-host whose
  background work finished): one read, nothing else. A fresh install has no
  user to walk.

  Otherwise every user's notes are walked in id windows of #{1_000}, each its
  own transaction inside that user's RLS context (`app.current_tenant`), so
  the tenant policy admits the rows and no table lock is taken. Per window,
  only rows that lack something are written, by the code that fills new
  rows:

    1. `note_bodies` sizes and envelope flag: touching `content_ct` fires
       the `note_bodies_sizes` trigger.
    2. `notes` core keys: touching `kind` fires `notes_derive_core_keys`
       (and `notes_sync_index_state`).
    3. A missing `note_index_state` row: `note_index_state_sync`, fill-only.
    4. The state row's liveness and sizes, then its chunk counters.

  A live note with no folder reference fails ANY update while
  `notes_live_folder_ref_check` stands (20261203100000). Only a database
  that holds such a note keeps that check NOT VALID, so for a window with
  one the check is dropped and added back NOT VALID in the same
  transaction: new writes are checked as before.

  No deadline and no statement timeout: a large self-host may take minutes,
  once. Windows commit as they go, so a stopped run resumes. A lock wait over
  5 s, or a note still without keys after its window, raises: not recorded,
  and the next boot tries again.

  Leaves the ledger rows alone: a rollback finds them open and its own passes
  close them on the first run. Calls no app module (the N-1 gate runs it on
  the previous release's code). No `down` work.
  """

  @window 1_000

  @closed """
  SELECT count(*) = 3 FROM data_migrations
  WHERE completed_at IS NOT NULL
    AND ((name = 'note_split' AND version >= 1)
      OR (name = 'note_index_state' AND version >= 2)
      OR (name = 'note_sizes' AND version >= 1))
  """

  @ids "SELECT id FROM notes WHERE user_id = $1 AND ($2::uuid IS NULL OR id > $2) ORDER BY id LIMIT $3"

  @unkeyed "FROM notes WHERE id = ANY($1::uuid[]) AND is_folder IS NULL"

  @refless """
  SELECT EXISTS (
    SELECT 1 #{@unkeyed} AND kind = 'note' AND deleted_at IS NULL AND folder_ref_id IS NULL
  )
  """

  @drop_check "ALTER TABLE notes DROP CONSTRAINT IF EXISTS notes_live_folder_ref_check"

  # 20261203100000's text.
  @add_check """
  ALTER TABLE notes ADD CONSTRAINT notes_live_folder_ref_check
    CHECK (kind <> 'note' OR deleted_at IS NOT NULL OR folder_ref_id IS NOT NULL) NOT VALID
  """

  @bodies """
  UPDATE note_bodies SET content_ct = content_ct
  WHERE note_id = ANY($1::uuid[]) AND envelope_legacy IS NULL
  """

  @keys "UPDATE notes SET kind = kind WHERE id = ANY($1::uuid[]) AND is_folder IS NULL"

  @states """
  SELECT note_index_state_sync(n, false) FROM notes n
  WHERE n.id = ANY($1::uuid[]) AND n.kind = 'note'
    AND NOT EXISTS (SELECT 1 FROM note_index_state s WHERE s.note_id = n.id)
  """

  # LEFT JOIN: a note with no readable body row still gets its liveness.
  @sizes """
  UPDATE note_index_state s SET
    note_live = n.deleted_at IS NULL,
    content_bytes = b.content_bytes,
    state_bytes = b.state_bytes,
    has_state = b.state_bytes IS NOT NULL
  FROM notes n LEFT JOIN note_bodies b ON b.note_id = n.id
  WHERE n.id = s.note_id AND s.note_id = ANY($1::uuid[])
    AND (s.note_live IS NULL OR s.has_state IS NULL)
  """

  @counters """
  UPDATE note_index_state s SET points = c.p, len_rows = c.lr, len_sum = c.ls
  FROM (SELECT x.id, count(ch.note_id)::int AS p, count(ch.token_count)::int AS lr,
               coalesce(sum(ch.token_count), 0)::bigint AS ls
        FROM unnest($1::uuid[]) AS x(id)
        LEFT JOIN chunk_points ch ON ch.note_id = x.id
        GROUP BY x.id) c
  WHERE s.note_id = c.id AND (s.points, s.len_rows, s.len_sum) IS DISTINCT FROM (c.p, c.lr, c.ls)
  """

  def up, do: finish(repo())

  def down, do: :ok

  @doc false
  # The whole migration on `repo`. Tests pass `:window`.
  def finish(repo, opts \\ []) do
    %{rows: [[closed?]]} = repo.query!(@closed)

    unless closed? do
      started = MigrationLog.now()
      size = Keyword.get(opts, :window, @window)
      %{rows: users} = repo.query!("SELECT id FROM users ORDER BY id")
      written = users |> Enum.map(fn [user] -> walk(repo, user, nil, size, 0) end) |> Enum.sum()

      MigrationLog.done(
        "20270101230000 finish_note_split_ledgers",
        [users: length(users), rows_written: written],
        started
      )
    end

    :ok
  end

  defp walk(repo, user, after_id, size, written) do
    {ids, n} = window(repo, user, after_id, size)

    if length(ids) < size,
      do: written + n,
      else: walk(repo, user, List.last(ids), size, written + n)
  end

  defp window(repo, user, after_id, size) do
    {:ok, result} =
      repo.transaction(
        fn ->
          set(repo, "lock_timeout", "5s")
          set(repo, "app.current_tenant", Ecto.UUID.load!(user))
          ids = repo |> run(@ids, [user, after_id, size]) |> Map.fetch!(:rows) |> List.flatten()
          written = if ids == [], do: 0, else: fill(repo, ids)
          # Cleared before the end: a test's transaction is a savepoint.
          set(repo, "app.current_tenant", "")
          {ids, written}
        end,
        timeout: :infinity
      )

    result
  end

  defp fill(repo, ids) do
    bodies = run(repo, @bodies, [ids]).num_rows
    keys = touch_keys(repo, ids)

    case run(repo, "SELECT count(*) #{@unkeyed}", [ids]).rows do
      [[0]] -> :ok
      [[n]] -> raise "finish_note_split_ledgers: #{n} note(s) still without keys; not recorded"
    end

    rest = for sql <- [@states, @sizes, @counters], do: run(repo, sql, [ids]).num_rows
    bodies + keys + Enum.sum(rest)
  end

  defp touch_keys(repo, ids) do
    case run(repo, @refless, [ids]).rows do
      [[false]] ->
        run(repo, @keys, [ids]).num_rows

      [[true]] ->
        _ = run(repo, @drop_check, [])
        n = run(repo, @keys, [ids]).num_rows
        _ = run(repo, @add_check, [])
        n
    end
  end

  defp run(repo, sql, params), do: repo.query!(sql, params, timeout: :infinity)

  defp set(repo, name, value),
    do: repo.query!("SELECT set_config($1, $2, true)", [name, value])
end
