defmodule Engram.JobsTest do
  use Engram.DataCase, async: true
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Jobs
  alias Engram.Workers.RefreshKeywordVectors

  defp job!(note_id, state) do
    %{note_id: note_id, user_id: Ecto.UUID.generate()}
    |> RefreshKeywordVectors.new()
    |> Oban.insert!()
    |> Ecto.Changeset.change(state: state)
    |> Repo.update!()
  end

  describe "schedule_for_user/3" do
    alias Engram.Workers.WakeBudgetParked

    setup do
      %{id: Ecto.UUID.generate(), now: DateTime.utc_now()}
    end

    defp times(id) do
      for job <- all_enqueued(worker: WakeBudgetParked, args: %{"user_id" => id}),
          do: job.scheduled_at
    end

    test "inserts one job, moves it earlier, never later", %{id: id, now: now} do
      [soon, mid, late] = for h <- [1, 2, 3], do: DateTime.add(now, h, :hour)

      :ok = Jobs.schedule_for_user(WakeBudgetParked, id, mid)
      assert times(id) == [mid]
      :ok = Jobs.schedule_for_user(WakeBudgetParked, id, late)
      assert times(id) == [mid]
      :ok = Jobs.schedule_for_user(WakeBudgetParked, id, soon)
      assert times(id) == [soon]
    end

    # An earlier job lands between this call's statements.
    test "a job inserted by a racing caller is not pushed later", %{id: id, now: now} do
      soon = DateTime.add(now, 1, :hour)
      me = self()
      handler = "schedule-race-#{id}"

      :telemetry.attach(
        handler,
        [:engram, :repo, :query],
        fn _event, _measurements, %{source: source}, _ ->
          if self() == me and source == "oban_jobs" and not Process.get(:raced, false) do
            Process.put(:raced, true)
            Oban.insert!(WakeBudgetParked.new(%{user_id: id}, scheduled_at: soon))
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      :ok = Jobs.schedule_for_user(WakeBudgetParked, id, DateTime.add(now, 28, :day))

      assert Process.get(:raced), "the race never happened"
      assert soon in times(id)
    end

    # The UPDATE locks the pending job, so Oban cannot start it before the
    # caller's transaction commits. A read in front of it would not.
    test "its first statement writes the pending job", %{id: id, now: now} do
      :ok = Jobs.schedule_for_user(WakeBudgetParked, id, now)

      {_, queries} =
        Engram.QueryRecorder.record(fn ->
          Jobs.schedule_for_user(WakeBudgetParked, id, DateTime.add(now, 1, :hour))
        end)

      # The recorder hears every process; this module is async.
      mine = Enum.filter(queries, &(&1.pid == self() and &1.sql =~ "oban_jobs"))
      assert [%{sql: "UPDATE" <> _}] = mine
    end
  end

  describe "capped_backoff/3" do
    test "doubles from the base per step and stops at the cap" do
      assert Jobs.capped_backoff(30, 0, 600) == 30
      assert Jobs.capped_backoff(30, 1, 600) == 60
      assert Jobs.capped_backoff(30, 4, 600) == 480
      assert Jobs.capped_backoff(30, 5, 600) == 600
      # A huge step count must not build a huge integer first.
      assert Jobs.capped_backoff(30, 10_000_000, 600) == 600
    end

    test "jitter only adds, by at most the given share" do
      for _ <- 1..200 do
        assert Jobs.capped_backoff(30, 1, 600, 0.25) in 60..75
        assert Jobs.capped_backoff(30, 40, 600, 0.25) in 600..750
      end
    end
  end

  describe "pending_note_ids_for_vault/4" do
    alias Engram.Workers.CheckpointNote

    defp checkpoint!(vault_id, state) do
      {:ok, job} =
        %{
          "user_id" => Ecto.UUID.generate(),
          "vault_id" => vault_id,
          "note_id" => Ecto.UUID.generate()
        }
        |> CheckpointNote.new()
        |> Oban.insert()

      job |> Ecto.Changeset.change(state: state) |> Repo.update!()
    end

    test "reads at most `limit` ids, only this vault's, only the asked states" do
      vault_id = Ecto.UUID.generate()
      for _ <- 1..5, do: checkpoint!(vault_id, "available")
      checkpoint!(vault_id, "completed")
      checkpoint!(Ecto.UUID.generate(), "available")

      states = ~w(available executing retryable scheduled)
      assert {ids, false} = Jobs.pending_note_ids_for_vault(CheckpointNote, vault_id, states)
      assert length(ids) == 5

      assert {first, true} = Jobs.pending_note_ids_for_vault(CheckpointNote, vault_id, states, 3)
      assert length(first) == 3
      # Stable subset: the same call returns the same ids.
      assert {^first, true} = Jobs.pending_note_ids_for_vault(CheckpointNote, vault_id, states, 3)

      assert {_, false} = Jobs.pending_note_ids_for_vault(CheckpointNote, vault_id, states, 5)
    end
  end

  describe "reject_pending/3" do
    test "drops ids with a pending job of that worker, keeps the rest" do
      [queued, running, done, fresh] = for _ <- 1..4, do: Ecto.UUID.generate()
      job!(queued, "available")
      job!(running, "executing")
      job!(done, "completed")

      assert Jobs.reject_pending(RefreshKeywordVectors, [queued, running, done, fresh]) ==
               [done, fresh]
    end

    test "executing: false lets a running job through" do
      running = Ecto.UUID.generate()
      job!(running, "executing")

      assert Jobs.reject_pending(RefreshKeywordVectors, [running], executing: false) ==
               [running]
    end

    test "promote_to lowers a worse-ranked pending job's priority" do
      id = Ecto.UUID.generate()
      job = job!(id, "available") |> Ecto.Changeset.change(priority: 9) |> Repo.update!()

      assert Jobs.reject_pending(RefreshKeywordVectors, [id], promote_to: 0) == []
      assert Repo.reload!(job).priority == 0
    end

    test "finds a pending job at the end of a long id list" do
      ids = for _ <- 1..500, do: Ecto.UUID.generate()
      last = List.last(ids)
      job!(last, "scheduled")
      assert length(Jobs.reject_pending(RefreshKeywordVectors, ids)) == 499
    end

    test "another worker's job does not count" do
      id = Ecto.UUID.generate()
      job!(id, "available")
      assert Jobs.reject_pending(Engram.Workers.RebuildStaleNote, [id]) == [id]
    end
  end

  # The index only helps if the planner can match it: the key and the states
  # must be literals in the SQL, not parameters. A plain EXPLAIN with bound
  # values cannot tell: Postgres plans a one-off statement with the values
  # inlined, so a parameter matches the partial predicate there. A prepared
  # statement under a forced generic plan keeps every parameter opaque, which
  # is how a parameter would reach the planner for a reused query plan.
  describe "oban_jobs_pending_note_id_index" do
    for executing? <- [true, false] do
      test "backs the lookup under a generic plan (executing: #{executing?})" do
        # A pending backlog, so the state index alone is not the cheap path.
        Oban.insert_all(
          for _ <- 1..2_000,
              do: RefreshKeywordVectors.new(%{note_id: Ecto.UUID.generate(), user_id: "u"})
        )

        query =
          Jobs.pending_query_for_test(
            "Engram.Workers.RefreshKeywordVectors",
            [Ecto.UUID.generate()],
            unquote(executing?)
          )

        {sql, params} = Repo.to_sql(:all, query)
        # Literals in EXECUTE's argument list: the generic plan ignores them.
        args = Enum.map_join(params, ", ", &literal/1)

        plan =
          Repo.transaction(fn ->
            Repo.query!("ANALYZE oban_jobs")
            Repo.query!("SET LOCAL plan_cache_mode = force_generic_plan")
            Repo.query!("SET LOCAL enable_seqscan = off")
            Repo.query!("PREPARE pending_lookup AS " <> sql)

            try do
              Repo.query!("EXPLAIN EXECUTE pending_lookup(#{args})").rows
              |> List.flatten()
              |> Enum.join("\n")
            after
              Repo.query!("DEALLOCATE pending_lookup")
            end
          end)

        assert {:ok, text} = plan
        assert text =~ "oban_jobs_pending_note_id_index", text
      end
    end
  end

  defp literal(list) when is_list(list),
    do: "ARRAY[" <> Enum.map_join(list, ", ", &literal/1) <> "]::text[]"

  defp literal(value) when is_binary(value), do: "'" <> value <> "'"
end
