defmodule Engram.Workers.RotateUserDekTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]

  alias Engram.Repo
  alias Engram.Workers.{ResumeDekRotations, RotateUserDek}

  # Stub Qdrant scroll with empty results so the Qdrant sweep phase passes
  # without a real Qdrant instance. Mirrors the pattern in user_dek_rotation_test.exs.
  setup do
    bypass = Bypass.open()
    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/scroll", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{"result" => %{"points" => [], "next_page_offset" => nil}})
      )
    end)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture(dek_version: 1)
    {:ok, bypass: bypass, user: user}
  end

  describe "perform/1" do
    test "rotates DEK and advances dek_version", %{user: user} do
      assert :ok = perform_job(RotateUserDek, %{"user_id" => user.id})

      reloaded =
        Repo.one!(from(u in Engram.Accounts.User, where: u.id == ^user.id),
          skip_tenant_check: true
        )

      assert reloaded.dek_version == 2
    end

    test "a rotation held by the rebuild runs once released", %{user: user} do
      Engram.ServiceConfig.put_override(:index_rebuild, "on")
      assert :ok = perform_job(RotateUserDek, %{"user_id" => user.id})
      assert [%{state: "suspended"}] = all_enqueued(worker: RotateUserDek)

      Engram.ServiceConfig.put_override(:index_rebuild, "off")
      assert :ok = perform_job(Engram.Workers.ReleaseRebuildHeld, %{})
      assert %{success: 1} = Oban.drain_queue(queue: :crypto_backfill)

      reloaded =
        Repo.one!(from(u in Engram.Accounts.User, where: u.id == ^user.id),
          skip_tenant_check: true
        )

      assert reloaded.dek_version == 2
    end

    # The original re-runs after the switch goes off (crash after the hold,
    # or a manual retry): it rotates, so its held copy must not rotate again
    # on the next release (#2380 delta check).
    test "a held rotation's original running first drops the held copy", %{user: user} do
      Engram.ServiceConfig.put_override(:index_rebuild, "on")
      assert :ok = perform_job(RotateUserDek, %{"user_id" => user.id})
      assert [%{state: "suspended"}] = all_enqueued(worker: RotateUserDek)

      Engram.ServiceConfig.put_override(:index_rebuild, "off")
      assert :ok = perform_job(RotateUserDek, %{"user_id" => user.id})
      # Only its standby, which starts nothing.
      assert [%{state: "scheduled", args: %{"resume" => true}}] =
               all_enqueued(worker: RotateUserDek)

      assert :ok = perform_job(Engram.Workers.ReleaseRebuildHeld, %{})
      assert %{success: 0} = Oban.drain_queue(queue: :crypto_backfill)

      reloaded =
        Repo.one!(from(u in Engram.Accounts.User, where: u.id == ^user.id),
          skip_tenant_check: true
        )

      assert reloaded.dek_version == 2
    end

    test "discards on missing user (no retry storms)" do
      assert {:discard, :user_deleted} =
               perform_job(RotateUserDek, %{"user_id" => Ecto.UUID.generate()})
    end

    test "discards on malformed args" do
      assert {:discard, {:invalid_args, _}} =
               perform_job(RotateUserDek, %{"unrelated_key" => "value"})
    end

    test "snoozes with 60s and emits telemetry when rotation_in_progress", %{user: user} do
      # Hold the lock so rotate_user returns {:error, :rotation_in_progress}.
      Repo.update_all(
        from(u in Engram.Accounts.User, where: u.id == ^user.id),
        [set: [dek_rotation_locked_at: DateTime.utc_now()]],
        skip_tenant_check: true
      )

      handler_id = "snooze-telemetry-#{:erlang.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:engram, :crypto, :rotate, :dek, :snoozed],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:snooze_telemetry, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert {:snooze, 60} = perform_job(RotateUserDek, %{"user_id" => user.id})

      user_id = user.id
      assert_receive {:snooze_telemetry, %{count: 1, attempt: _}, %{user_id: ^user_id}}, 500
    end
  end

  describe "slices and restarts (#3198)" do
    setup do
      Application.put_env(:engram, :dek_rotation_slice_ms, 0)
      on_exit(fn -> Application.delete_env(:engram, :dek_rotation_slice_ms) end)
    end

    defp row(user), do: Repo.get!(Engram.Accounts.User, user.id, skip_tenant_check: true)
    defp drain(opts \\ []), do: Oban.drain_queue([queue: :crypto_backfill] ++ opts)

    defp drain_all, do: drain(with_scheduled: true, with_recursion: true, with_limit: 1)

    # Runs one slice of a queued job, and leaves the rest of the rotation.
    defp first_slice!(user) do
      {:ok, job} = Oban.insert(RotateUserDek.new(%{"user_id" => user.id}))
      assert %{snoozed: 1} = drain()
      assert row(user).encrypted_dek_pending
      job
    end

    defp heartbeat!(user, ago_seconds) do
      at = DateTime.add(DateTime.utc_now(), -ago_seconds, :second)

      Repo.with_tenant!(user.id, fn ->
        %{num_rows: 1} =
          Repo.query!("UPDATE dek_rotation_progress SET heartbeat_at = $2 WHERE user_id = $1", [
            Ecto.UUID.dump!(user.id),
            at
          ])
      end)
    end

    defp set_state!(job, state) do
      {1, _} = Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: state])
    end

    defp standby(user) do
      Repo.all(
        from(j in Oban.Job,
          where: j.worker == "Engram.Workers.RotateUserDek" and j.state == "scheduled",
          where: fragment("?->>'user_id'", j.args) == ^user.id,
          order_by: j.id
        )
      )
    end

    test "one job rotates once, slice after slice", %{user: user} do
      Engram.Fixtures.insert_vault!(user, "Rewarmed")
      {:ok, _} = Oban.insert(RotateUserDek.new(%{"user_id" => user.id}))

      # One at a time, as the queue runs them. The second is the standby,
      # which finds nothing left to do.
      assert %{success: 2, snoozed: snoozed, failure: 0} = drain_all()

      # The re-warm is queued right after a saved position, where a slice ends.
      assert_enqueued(worker: Engram.Workers.BackfillCrdtHead)

      assert snoozed > 3
      assert row(user).dek_version == 2
      assert row(user).dek_rotation_locked_at == nil
    end

    test "a job whose rotation another job finished does not start a second", %{user: user} do
      job = first_slice!(user)
      assert %{"resume" => true} = Repo.reload!(job).args

      assert :ok = Engram.Crypto.UserDekRotation.rotate_user(user.id)
      assert row(user).dek_version == 2

      assert %{success: 2} = drain(with_scheduled: true)
      assert row(user).dek_version == 2
      assert row(user).encrypted_dek_pending == nil
    end

    test "a job that may only resume starts nothing", %{user: user} do
      assert :ok = perform_job(RotateUserDek, %{"user_id" => user.id, "resume" => true})
      assert row(user).dek_version == 1
      assert row(user).encrypted_dek_pending == nil
    end

    test "a killed job's rotation is finished by its standby, without the cron", %{user: user} do
      job = first_slice!(user)
      # Killed: the row says executing, the heartbeat has stopped.
      set_state!(job, "executing")
      heartbeat!(user, 700)
      assert [%{args: %{"resume" => true}, scheduled_at: at}] = standby(user)
      assert DateTime.diff(at, DateTime.utc_now(), :second) <= 120

      assert %{success: success, failure: 0} = drain_all()
      assert success >= 1
      assert row(user).dek_version == 2

      # Lifeline puts the dead job back later.
      set_state!(job, "available")
      assert %{success: 1} = drain()
      assert row(user).dek_version == 2
      assert row(user).encrypted_dek_pending == nil
    end

    test "a standby leaves a live run alone and looks again in 2 minutes", %{user: user} do
      job = first_slice!(user)
      set_state!(job, "executing")
      heartbeat!(user, 5)

      assert %{snoozed: 1} = drain(with_scheduled: true)
      assert [%{scheduled_at: at}] = standby(user)
      assert DateTime.diff(at, DateTime.utc_now(), :second) in 100..121
      assert row(user).dek_version == 1
    end

    test "the cron replaces a lost standby, once", %{user: user} do
      job = first_slice!(user)
      set_state!(job, "executing")
      [standby] = standby(user)
      Repo.delete!(standby)
      heartbeat!(user, 700)

      assert :ok = perform_job(ResumeDekRotations, %{})
      assert :ok = perform_job(ResumeDekRotations, %{})
      assert [%{args: %{"resume" => true}}] = standby(user)

      drain_all()
      assert row(user).dek_version == 2
    end

    # A deploy, with a real Oban: the node stops while the job is mid-slice.
    test "a node that stops hands over at once, without standby or cron", %{user: user} do
      Application.put_env(:engram, :dek_rotation_slice_ms, 60_000)
      on_exit(&Engram.Drainer.reset_draining_for_test/0)
      test_pid = self()

      :telemetry.attach(
        "stop-mid-slice",
        [:engram, :repo, :query],
        fn _, _, %{query: query}, _ ->
          if query =~ ~r/UPDATE "dek_rotation_progress".*"cursor"/s and !Process.get(:held) do
            Process.put(:held, true)
            send(test_pid, {:mid_slice, self()})

            receive do
              :go_on -> :ok
            after
              10_000 -> :ok
            end
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("stop-mid-slice") end)
      {:ok, job} = Oban.insert(RotateUserDek.new(%{"user_id" => user.id}))

      first = start_node!(:first_node)
      assert_receive {:mid_slice, worker}, 10_000
      :telemetry.detach("stop-mid-slice")

      # The order of a real stop: prep_stop, then the supervision tree.
      Engram.Application.prep_stop(nil)
      stopping = Task.async(fn -> Supervisor.stop(first) end)
      send(worker, :go_on)
      Task.await(stopping, 15_000)

      assert %{state: "scheduled", args: %{"resume" => true}} = Repo.reload!(job)
      assert row(user).encrypted_dek_pending
      assert row(user).dek_version == 1

      # Neither may help.
      Repo.delete_all(from(j in Oban.Job, where: j.id != ^job.id))
      Engram.Drainer.reset_draining_for_test()
      second = start_node!(:second_node)

      done? =
        Enum.any?(1..100, fn _ ->
          Process.sleep(100)
          row(user).dek_version == 2
        end)

      Supervisor.stop(second)
      assert done?
      assert row(user).dek_rotation_locked_at == nil
    end

    defp start_node!(name) do
      {:ok, pid} =
        Oban.start_link(
          name: name,
          repo: Repo,
          queues: [crypto_backfill: 1],
          # Not `false`: that also turns off the staging of scheduled jobs.
          plugins: [],
          testing: :disabled,
          notifier: Oban.Notifiers.PG,
          peer: Oban.Peers.Isolated,
          stage_interval: 50,
          shutdown_grace_period: 10_000
        )

      pid
    end

    test "the cron queues nothing without an unfinished rotation" do
      assert :ok = perform_job(ResumeDekRotations, %{})
      assert [] = all_enqueued(worker: RotateUserDek)
    end

    test "the rebuild does not hold a rotation that has started", %{user: user} do
      first_slice!(user)
      Engram.ServiceConfig.put_override(:index_rebuild, "on")

      assert %{success: 2} = drain_all()
      assert row(user).dek_version == 2
    end
  end

  describe "uniqueness" do
    test "duplicate enqueues for same user_id collapse to one job", %{user: user} do
      {:ok, job_a} = Oban.insert(RotateUserDek.new(%{"user_id" => user.id}))
      {:ok, job_b} = Oban.insert(RotateUserDek.new(%{"user_id" => user.id}))

      assert job_a.id == job_b.id
    end
  end
end
