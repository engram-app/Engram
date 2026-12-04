defmodule Engram.Search.NameTermsLockOrderTest do
  @moduledoc """
  #2773: the drain's name-terms heal (`NameTerms.heal_user/2`) wrote a ref's
  `name_terms` rows and THEN stamped its `notes` row, while the index pass
  holds the note row (`FOR UPDATE`, the `ChunkRows` lock order) and THEN
  writes the same rows. Prod logged it as a 40P01 between
  `UPDATE notes SET name_terms_stamp` and `INSERT INTO name_terms ... ON
  CONFLICT DO NOTHING`, 8 times in 14 days, every one on a drain tick.

  Every `name_terms` writer must take the ref's row first. On REAL
  connections (see `Engram.CheckpointInterleave`), since the sandbox runs
  everything on one connection and can never deadlock.
  """
  use ExUnit.Case, async: false

  import Engram.Factory
  import Ecto.Query
  import ExUnit.CaptureLog

  alias Engram.{CheckpointInterleave, Crypto, Notes, Repo, Vaults}
  alias Engram.Indexing.ChunkRows
  alias Engram.Notes.Note
  alias Engram.Search.NameTerms
  alias Engram.Search.NameTerms.Row

  setup do
    CheckpointInterleave.checkout_real!()
    user_id = Ecto.UUID.generate()
    on_exit(fn -> CheckpointInterleave.cleanup(user_id) end)

    user =
      insert(:user, id: user_id, email: "nt-lock-#{System.unique_integer([:positive])}@t.com")

    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "NtLock", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => "Lab/Blood results.md", "content" => "x"},
        actor: "api"
      )

    %{user: user, vault: vault, note: note}
  end

  # The note as the drain finds it: live, its terms never written.
  defp make_stale!(user, note) do
    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.delete_all(from(r in Row, where: r.ref_id == ^note.id))

        Repo.update_all(from(n in Note, where: n.id == ^note.id),
          set: [name_terms_stamp: nil]
        )
      end)

    :ok
  end

  defp terms(user, id) do
    {:ok, n} =
      Repo.with_tenant(user.id, fn ->
        Repo.aggregate(from(r in Row, where: r.ref_id == ^id), :count)
      end)

    n
  end

  defp stale_count(user) do
    {:ok, n} =
      Repo.with_tenant(user.id, fn ->
        Repo.aggregate(where(NameTerms.stale_query(Note), [r], r.user_id == ^user.id), :count)
      end)

    n
  end

  defp lock_waiters do
    %{rows: [[n]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
      )

    n
  end

  # Until `task` has finished or some backend waits on a lock.
  defp await_done_or_waiting(task, tries \\ 100)
  defp await_done_or_waiting(_task, 0), do: flunk("neither finished nor waited")

  defp await_done_or_waiting(task, tries) do
    cond do
      Process.alive?(task.pid) == false -> :done
      lock_waiters() > 0 -> :waiting
      true -> Process.sleep(50) && await_done_or_waiting(task, tries - 1)
    end
  end

  defp await_lock_wait(tries \\ 100)
  defp await_lock_wait(0), do: flunk("never waited on a lock")

  defp await_lock_wait(tries) do
    if lock_waiters() > 0, do: :ok, else: Process.sleep(50) && await_lock_wait(tries - 1)
  end

  test "the drain heal and an index pass on the same note never deadlock",
       %{user: u, note: note} do
    :ok = make_stale!(u, note)
    assert stale_count(u) == 1
    test = self()

    log =
      capture_log(fn ->
        # The index pass: the note row first (`content_current!/1`), then its
        # name terms in the same transaction (`run_in_commit/6`).
        writer =
          Task.async(fn ->
            CheckpointInterleave.checkout_real!()

            Repo.with_tenant(u.id, fn ->
              :ok = ChunkRows.lock_notes!([note.id])
              send(test, :locked)
              receive do: (:go -> :ok), after: (15_000 -> Repo.rollback(:test_timeout))
              NameTerms.on_note_written(u, note)
            end)
          end)

        assert_receive :locked, 5_000

        drain =
          Task.async(fn ->
            CheckpointInterleave.checkout_real!()

            try do
              {:ok, NameTerms.heal_user(Note, u.id)}
            rescue
              e -> {:raised, e}
            end
          end)

        # Before the fix the heal inserts the note's terms and then waits on
        # the note row; the writer's insert then waits on the heal: 40P01.
        _ = await_done_or_waiting(drain)
        send(writer.pid, :go)

        assert {:ok, :ok} = Task.await(writer, 15_000)
        assert {:ok, n} = Task.await(drain, 15_000)
        assert is_integer(n)
      end)

    refute log =~ "name_terms write failed"
    assert terms(u, note.id) > 0
    assert stale_count(u) == 0
  end

  # The heal reads a stale note (its name and title), then locks it to
  # write. A writer that commits the note's terms in between (an index pass
  # with a new title) leaves the row current: the heal must pass over it, not
  # replace the writer's terms with the ones from its older read, which the
  # current stamp would then keep forever.
  test "the drain heal never overwrites terms a writer committed after its read",
       %{user: u, note: note} do
    :ok = make_stale!(u, note)
    test = self()
    {:ok, fk} = Crypto.dek_filter_key(u)
    written = %{note | title: "Zebra quartz"}
    want = MapSet.new(NameTerms.dims(["Zebra quartz", "Blood results"], fk))

    handler = "nt-heal-read-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:engram, :repo, :query],
        fn _event, _measure, meta, _ ->
          if Process.get(:nt_heal) && meta.query =~ "path_ciphertext" &&
               not (meta.query =~ "FOR UPDATE") do
            Process.delete(:nt_heal)
            send(test, {:heal_read, self()})
            receive do: (:go -> :ok), after: (10_000 -> :ok)
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    heal =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()
        Process.put(:nt_heal, true)
        NameTerms.heal_user(Note, u.id)
      end)

    assert_receive {:heal_read, pid}, 5_000
    :ok = NameTerms.on_note_written(u, written)
    send(pid, :go)
    assert is_integer(Task.await(heal, 15_000))

    {:ok, dims} =
      Repo.with_tenant(u.id, fn ->
        Repo.all(from(r in Row, where: r.ref_id == ^note.id, select: r.dim))
      end)

    assert MapSet.new(dims) == want
    assert stale_count(u) == 0
  end

  test "a note delete takes the note row before its name_terms rows",
       %{user: u, note: note} do
    :ok = NameTerms.on_note_written(u, note)
    assert terms(u, note.id) > 0
    test = self()

    holder =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()

        Repo.with_tenant(u.id, fn ->
          :ok = ChunkRows.lock_notes!([note.id])
          send(test, :held)
          receive do: (:release -> :ok), after: (15_000 -> Repo.rollback(:test_timeout))
        end)
      end)

    assert_receive :held, 5_000

    forget =
      Task.async(fn ->
        CheckpointInterleave.checkout_real!()
        NameTerms.on_note_deleted(u.id, note.id)
      end)

    await_lock_wait()

    # Waiting on the note, and holding none of its term rows: a heal that
    # holds the note and writes those rows can always finish.
    {:ok, _} =
      Repo.with_tenant(u.id, fn ->
        Repo.query!("SELECT 1 FROM name_terms WHERE ref_id = $1 FOR UPDATE NOWAIT", [
          Ecto.UUID.dump!(note.id)
        ])
      end)

    send(holder.pid, :release)
    assert {:ok, :ok} = Task.await(holder, 15_000)
    assert :ok = Task.await(forget, 15_000)
    assert terms(u, note.id) == 0
  end
end
