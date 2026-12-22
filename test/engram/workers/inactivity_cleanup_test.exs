defmodule Engram.Workers.InactivityCleanupTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Mox
  import Engram.Test.ObanEmail, only: [deliver_account_notices: 0]

  alias Engram.Accounts
  alias Engram.Repo
  alias Engram.Storage.InMemory
  alias Engram.Test.LogCapture
  alias Engram.UsageMeters
  alias Engram.UsageMeters.Meter
  alias Engram.Workers.InactivityCleanup

  setup :verify_on_exit!

  setup do
    InMemory.ensure_table()

    prev_provider = Application.get_env(:engram, :email_provider)
    prev_storage = Application.get_env(:engram, :storage)
    Application.put_env(:engram, :email_provider, Engram.Email.ProviderMock)
    Application.put_env(:engram, :storage, InMemory)

    on_exit(fn ->
      if is_nil(prev_provider),
        do: Application.delete_env(:engram, :email_provider),
        else: Application.put_env(:engram, :email_provider, prev_provider)

      if is_nil(prev_storage),
        do: Application.delete_env(:engram, :storage),
        else: Application.put_env(:engram, :storage, prev_storage)
    end)

    :ok
  end

  defp set_last_active(user_id, days_ago) do
    ts = DateTime.utc_now() |> DateTime.add(-days_ago * 86_400, :second)
    UsageMeters.bump_last_active(user_id)

    Engram.Repo.update_all(
      from(m in Meter, where: m.user_id == ^user_id),
      [set: [last_active_at: ts]],
      skip_tenant_check: true
    )
  end

  # A user whose final notice went out `days` ago: past the grace period by
  # default, so the soft-delete sweep may delete them.
  defp final_noticed_user(days \\ 11) do
    insert(:user, inactivity_warning_80_at: DateTime.add(DateTime.utc_now(), -days * 86_400))
  end

  # Makes Postgres refuse to mark `users` deleted, inside this test's sandbox
  # transaction: the one step of a soft delete whose failure fails the delete.
  defp refuse_mark(users) do
    emails = Enum.map_join(users, ", ", &"'#{&1.email}'")

    Repo.query!(
      "ALTER TABLE users ADD CONSTRAINT refuse_mark " <>
        "CHECK (deleted_at IS NULL OR email NOT IN (#{emails})) NOT VALID"
    )
  end

  defp idle_users(n, days \\ 65) do
    for _ <- 1..n do
      user = insert(:user)
      set_last_active(user.id, days)
      user
    end
  end

  describe "60-day warning sweep" do
    test "sends warning #1 + stamps timestamp for Free user inactive 60-79 days" do
      user = insert(:user)
      set_last_active(user.id, 65)

      expect(Engram.Email.ProviderMock, :send, fn to, subject, _html, _opts ->
        assert to == user.email
        assert subject =~ "60 days"
        :ok
      end)

      InactivityCleanup.__sweep_60__()

      reloaded = Accounts.get_user!(user.id)
      assert %DateTime{} = reloaded.inactivity_warning_60_at
    end

    # A raise or exit in one user's warning used to abort the whole run, so
    # every later user went unwarned (and stayed so while the bad row did).
    test "one user's failing warning does not abort the sweep, raise or exit" do
      a = insert(:user)
      b = insert(:user)
      set_last_active(a.id, 65)
      set_last_active(b.id, 65)
      a_email = a.email

      stub(Engram.Email.ProviderMock, :send, fn
        ^a_email, _subject, _html, _opts -> raise "provider down"
        _to, _subject, _html, _opts -> exit(:provider_timeout)
      end)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :abuse, :inactivity_sweep_failed]
        ])

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_60__() end)

      kinds =
        for _ <- 1..2 do
          assert_receive {[:engram, :abuse, :inactivity_sweep_failed], ^ref, %{count: 1},
                          %{step: :warning_60, kind: kind}}

          kind
        end

      assert Enum.sort(kinds) == [:error, :exit]
    end

    test "a throw in one user's warning is caught and counted" do
      user = insert(:user)
      set_last_active(user.id, 65)

      stub(Engram.Email.ProviderMock, :send, fn _to, _subject, _html, _opts -> throw(:boom) end)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :abuse, :inactivity_sweep_failed]
        ])

      {_, events} = LogCapture.with_events(fn -> InactivityCleanup.__sweep_60__() end)

      assert_receive {[:engram, :abuse, :inactivity_sweep_failed], ^ref, _,
                      %{step: :warning_60, kind: :throw}}

      # The reason carries the argument-free stacktrace location.
      failure = Enum.find(events, &(&1.level == :error and &1.meta[:step] == :warning_60))
      assert failure.meta[:kind] == :throw
      assert failure.meta[:reason] =~ ~r/^:boom at=Engram\./
    end

    test "does not re-send when warning already stamped" do
      user = insert(:user, inactivity_warning_60_at: DateTime.utc_now())
      set_last_active(user.id, 65)

      # No expect — Mox would fail if send/4 is called
      InactivityCleanup.__sweep_60__()
    end

    test "skips users inactive < 60 days" do
      user = insert(:user)
      set_last_active(user.id, 30)
      InactivityCleanup.__sweep_60__()

      reloaded = Accounts.get_user!(user.id)
      assert is_nil(reloaded.inactivity_warning_60_at)
    end
  end

  describe "80-day warning sweep" do
    test "sends final notice for Free user inactive 80-89 days" do
      user = insert(:user)
      set_last_active(user.id, 85)

      expect(Engram.Email.ProviderMock, :send, fn _to, subject, _html, _opts ->
        assert subject =~ "final notice"
        :ok
      end)

      InactivityCleanup.__sweep_80__()

      reloaded = Accounts.get_user!(user.id)
      assert %DateTime{} = reloaded.inactivity_warning_80_at
    end
  end

  describe "90-day soft-delete sweep" do
    test "drops Qdrant + stamps users.deleted_at + emails the user" do
      user = final_noticed_user()
      set_last_active(user.id, 95)

      expect(Engram.Email.ProviderMock, :send, fn _to, subject, _html, _opts ->
        assert subject =~ "auto-deleted"
        :ok
      end)

      # Qdrant call goes to live HTTP; in tests we run without a Qdrant URL,
      # which causes the call to fail. The worker catches that as best-effort.
      InactivityCleanup.__sweep_soft__()
      deliver_account_notices()

      reloaded = Accounts.get_user!(user.id)
      assert %DateTime{} = reloaded.deleted_at
    end

    test "skips users with active subscription (paid tier exempt)" do
      user = insert(:user)
      set_last_active(user.id, 95)

      insert(:subscription, user: user, tier: "starter", status: "active")

      # No expect — paid tier should not be touched
      InactivityCleanup.__sweep_soft__()

      reloaded = Accounts.get_user!(user.id)
      assert is_nil(reloaded.deleted_at)
    end
  end

  # #2566: the soft delete used to fire on the inactivity threshold alone, so
  # a user who reached it without a final notice was deleted unwarned.
  describe "soft delete needs a final notice in this idle period" do
    defp expect_final_notice(user) do
      expect(Engram.Email.ProviderMock, :send, fn to, subject, _html, _opts ->
        assert to == user.email
        assert subject =~ "final notice"
        :ok
      end)
    end

    defp assert_warned_not_deleted(user) do
      reloaded = Repo.reload!(user)
      assert is_nil(reloaded.deleted_at)
      assert %DateTime{} = reloaded.inactivity_warning_80_at
    end

    test "120 days idle with no warning stamps: final notice, not deleted" do
      user = insert(:user)
      set_last_active(user.id, 120)
      expect_final_notice(user)

      InactivityCleanup.__sweep_soft__()

      assert_warned_not_deleted(user)
    end

    test "a lapsed paid user, now Free and idle past 90 days: warned, not deleted" do
      user = insert(:user)
      set_last_active(user.id, 120)
      insert(:subscription, user: user, tier: "pro", status: "canceled")
      expect_final_notice(user)

      InactivityCleanup.__sweep_soft__()

      assert_warned_not_deleted(user)
    end

    test "an inactivity_delete_days override below the rungs: warned, not deleted" do
      user = insert(:user)
      set_last_active(user.id, 35)

      insert(:user_limit_override,
        user: user,
        key: "inactivity_delete_days",
        value: %{"v" => 30}
      )

      expect_final_notice(user)

      InactivityCleanup.__sweep_soft__()

      assert_warned_not_deleted(user)
    end

    test "a final notice that failed to send is not stamped, so no delete" do
      user = insert(:user)
      set_last_active(user.id, 120)

      expect(Engram.Email.ProviderMock, :send, fn _to, _s, _h, _o ->
        {:error, {:http_error, 503}}
      end)

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_soft__() end)

      reloaded = Repo.reload!(user)
      assert is_nil(reloaded.inactivity_warning_80_at)
      assert is_nil(reloaded.deleted_at)
    end

    test "a suppressed address is still stamped, so it cannot block the delete forever" do
      user = insert(:user)
      set_last_active(user.id, 120)
      expect(Engram.Email.ProviderMock, :send, 0, fn _to, _s, _h, _o -> :ok end)
      {:ok, _} = Engram.Email.Suppression.suppress(user.email, :bounced)

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_soft__() end)

      assert %DateTime{} = Repo.reload!(user).inactivity_warning_80_at
    end

    test "a final notice from an earlier idle period does not count" do
      user = final_noticed_user(200)
      set_last_active(user.id, 120)
      expect_final_notice(user)

      InactivityCleanup.__sweep_soft__()

      reloaded = Repo.reload!(user)
      assert is_nil(reloaded.deleted_at)
      assert DateTime.diff(DateTime.utc_now(), reloaded.inactivity_warning_80_at) < 60
    end

    test "a final notice inside the grace period: neither deleted nor mailed again" do
      user = final_noticed_user(3)
      set_last_active(user.id, 120)

      # No Mox expect: send/4 must not be called.
      InactivityCleanup.__sweep_soft__()

      assert is_nil(Repo.reload!(user).deleted_at)
    end

    test "a final notice older than the grace period: deleted" do
      user = final_noticed_user(11)
      set_last_active(user.id, 120)
      expect(Engram.Email.ProviderMock, :send, fn _to, _subject, _html, _opts -> :ok end)

      InactivityCleanup.__sweep_soft__()
      deliver_account_notices()

      assert %DateTime{} = Repo.reload!(user).deleted_at
    end

    test "the grace period is read from ServiceConfig" do
      Engram.ServiceConfig.put_override(:inactivity_delete_grace_days, 20)
      user = final_noticed_user(11)
      set_last_active(user.id, 120)

      InactivityCleanup.__sweep_soft__()

      assert is_nil(Repo.reload!(user).deleted_at)
    end

    test "kill switch off: nobody deleted, the warning rungs still run" do
      Engram.ServiceConfig.put_override(:inactivity_soft_delete, false)
      due = final_noticed_user(11)
      set_last_active(due.id, 120)
      rung = insert(:user)
      set_last_active(rung.id, 85)
      expect_final_notice(rung)

      assert :ok = perform_job(InactivityCleanup, %{})

      assert is_nil(Repo.reload!(due).deleted_at)
      assert %DateTime{} = Repo.reload!(rung).inactivity_warning_80_at
    end
  end

  describe "hard-delete sweep" do
    test "wipes user row + S3 prefix when soft-deleted >30 days ago" do
      user = insert(:user)
      thirty_one_days_ago = DateTime.utc_now() |> DateTime.add(-31 * 86_400, :second)

      InMemory.put("#{user.id}/vault1/file.png", "binary")

      user
      |> Ecto.Changeset.change(%{deleted_at: thirty_one_days_ago})
      |> Repo.update!(skip_tenant_check: true)

      InactivityCleanup.__sweep_hard__()

      assert {:error, :user_not_found} = Accounts.find_by_external_id(user.external_id || "")
      assert is_nil(Accounts.get_user(user.id))

      refute InMemory.exists?("#{user.id}/vault1/file.png")
    end

    test "cascades the usage_meters row (notes_count counter) on hard-delete" do
      # The notes_count counter relies on the meter row vanishing with the user
      # rather than an explicit decrement. Pin that FK cascade so a future
      # on_delete change can't silently strand the counter.
      user = insert(:user)
      Repo.insert!(%Meter{user_id: user.id, notes_count: 5})
      assert UsageMeters.notes_count(user.id) == 5

      thirty_one_days_ago = DateTime.utc_now() |> DateTime.add(-31 * 86_400, :second)

      user
      |> Ecto.Changeset.change(%{deleted_at: thirty_one_days_ago})
      |> Repo.update!(skip_tenant_check: true)

      InactivityCleanup.__sweep_hard__()

      refute Repo.get(Meter, user.id, skip_tenant_check: true)
    end

    test "leaves soft-deleted users <30 days alone" do
      user = insert(:user)
      ten_days_ago = DateTime.utc_now() |> DateTime.add(-10 * 86_400, :second)

      user
      |> Ecto.Changeset.change(%{deleted_at: ten_days_ago})
      |> Repo.update!(skip_tenant_check: true)

      InactivityCleanup.__sweep_hard__()

      refute is_nil(Accounts.get_user(user.id))
    end
  end

  describe "per-user limit overrides" do
    # The soft-delete sweep runs before the 60-day rung. A delete override
    # below 80 puts an unwarned user in both: they get the final notice, and
    # must not then get the milder first warning after it in the same run.
    test "a delete override below 80: one final notice, no 60-day after it" do
      user = insert(:user)
      set_last_active(user.id, 65)

      insert(:user_limit_override,
        user: user,
        key: "inactivity_delete_days",
        value: %{"v" => 60}
      )

      test_pid = self()

      # A stub, not an expect: an over-call raise would be swallowed by the
      # sweep's per-user catch, so count the sends instead.
      stub(Engram.Email.ProviderMock, :send, fn _to, subject, _html, _opts ->
        send(test_pid, {:sent, subject})
        :ok
      end)

      assert :ok = perform_job(InactivityCleanup, %{})

      assert_received {:sent, final}
      assert final =~ "final notice"
      refute_received {:sent, _}

      reloaded = Repo.reload!(user)
      assert %DateTime{} = reloaded.inactivity_warning_80_at
      assert is_nil(reloaded.inactivity_warning_60_at)
      assert is_nil(reloaded.deleted_at)
    end

    test "inactivity_warnings_exempt=true override suppresses 60-day warning" do
      user = insert(:user)
      set_last_active(user.id, 65)

      insert(:user_limit_override,
        user: user,
        key: "inactivity_warnings_exempt",
        value: %{"v" => true}
      )

      # No Mox expect — send/4 must not be called.
      InactivityCleanup.__sweep_60__()

      reloaded = Accounts.get_user!(user.id)
      assert is_nil(reloaded.inactivity_warning_60_at)
    end

    test "inactivity_warnings_exempt=true override suppresses 80-day warning" do
      user = insert(:user)
      set_last_active(user.id, 85)

      insert(:user_limit_override,
        user: user,
        key: "inactivity_warnings_exempt",
        value: %{"v" => true}
      )

      InactivityCleanup.__sweep_80__()

      reloaded = Accounts.get_user!(user.id)
      assert is_nil(reloaded.inactivity_warning_80_at)
    end

    test "inactivity_delete_days=180 override defers soft-delete past Free default" do
      user = insert(:user)
      set_last_active(user.id, 95)

      insert(:user_limit_override,
        user: user,
        key: "inactivity_delete_days",
        value: %{"v" => 180}
      )

      InactivityCleanup.__sweep_soft__()

      reloaded = Accounts.get_user!(user.id)
      assert is_nil(reloaded.deleted_at)
    end

    test "inactivity_delete_days=60 override soft-deletes earlier than Free default" do
      user = final_noticed_user()
      set_last_active(user.id, 65)

      insert(:user_limit_override,
        user: user,
        key: "inactivity_delete_days",
        value: %{"v" => 60}
      )

      expect(Engram.Email.ProviderMock, :send, fn _to, _subject, _html, _opts -> :ok end)

      InactivityCleanup.__sweep_soft__()
      deliver_account_notices()

      reloaded = Accounts.get_user!(user.id)
      assert %DateTime{} = reloaded.deleted_at
    end
  end

  describe "after Lifecycle refactor" do
    test "sweep_soft_delete fires :account telemetry with :inactivity reason" do
      user = final_noticed_user()
      set_last_active(user.id, 95)

      expect(Engram.Email.ProviderMock, :send, fn _to, _subject, _html, _opts -> :ok end)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :account, :soft_deleted]
        ])

      InactivityCleanup.__sweep_soft__()
      deliver_account_notices()

      assert_receive {[:engram, :account, :soft_deleted], ^ref, _, %{reason: :inactivity}}
    end

    test "sweep_hard_delete fires :account telemetry with :inactivity reason" do
      user = insert(:user)
      thirty_one_days_ago = DateTime.utc_now() |> DateTime.add(-31 * 86_400, :second)

      user
      |> Ecto.Changeset.change(%{deleted_at: thirty_one_days_ago})
      |> Repo.update!(skip_tenant_check: true)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :account, :deleted]
        ])

      InactivityCleanup.__sweep_hard__()

      assert_receive {[:engram, :account, :deleted], ^ref, _, %{reason: :inactivity}}
    end

    # A raise inside one user's soft delete used to abort the whole run, so
    # every later user waited for tomorrow (and forever, if the bad row stayed).
    test "one user's failing soft delete does not abort the sweep" do
      a = final_noticed_user()
      b = final_noticed_user()
      set_last_active(a.id, 95)
      set_last_active(b.id, 95)

      # Both blow up, so the order the sweep visits them in cannot matter.
      refuse_mark([a, b])

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :abuse, :inactivity_sweep_failed]
        ])

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_soft__() end)

      assert is_nil(Repo.reload!(a).deleted_at)
      assert is_nil(Repo.reload!(b).deleted_at)

      for _ <- 1..2,
          do:
            assert_receive(
              {[:engram, :abuse, :inactivity_sweep_failed], ^ref, _,
               %{step: :soft_delete, kind: :error}}
            )
    end

    # The index drop runs once the mark is committed, so its failure is not the
    # delete's: counted as failed, it would never spend the run's delete cap.
    test "an index drop that exits still counts as a delete against the cap" do
      Engram.ServiceConfig.put_override(:inactivity_delete_cap_per_run, 1)
      users = for _ <- 1..2, do: final_noticed_user()
      Enum.each(users, &set_last_active(&1.id, 95))

      Engram.KeywordStoreRecorder.install(
        on_call: fn
          :delete_user, _ -> exit(:index_down)
          _, _ -> :ok
        end
      )

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_soft__() end)

      assert Enum.count(users, &Repo.reload!(&1).deleted_at) == 1
    end

    # A hard delete that RETURNS an error was only logged, so the sweep-failure
    # counter never saw it. A rolled-back purge returns `{:error, :pg_failed}`;
    # only a failed vector-purge enqueue causes that and there is no seam to
    # force it, so the classification is driven directly.
    test "a hard delete that returns :pg_failed is counted as an error" do
      user = insert(:user)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :abuse, :inactivity_sweep_failed]
        ])

      {_, events} =
        LogCapture.with_events(fn ->
          InactivityCleanup.__per_user__(user, :hard_delete, fn -> {:error, :pg_failed} end)
        end)

      assert_receive {[:engram, :abuse, :inactivity_sweep_failed], ^ref, %{count: 1},
                      %{step: :hard_delete, kind: :error}}

      assert Enum.any?(events, &(&1.level == :error and &1.meta[:reason] == ":pg_failed"))
    end

    # The last-admin guard recurs every day until ops promotes another admin:
    # counted (a stranded account), but as `refused` at warning, never paging.
    test "the last-admin refusal is counted as refused, logged at warning" do
      admin =
        insert(:user, role: "admin")
        |> Ecto.Changeset.change(%{deleted_at: DateTime.add(DateTime.utc_now(), -31 * 86_400)})
        |> Repo.update!(skip_tenant_check: true)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :abuse, :inactivity_sweep_failed]
        ])

      {_, events} =
        LogCapture.with_events(fn -> InactivityCleanup.__sweep_hard__() end)

      assert_receive {[:engram, :abuse, :inactivity_sweep_failed], ^ref, %{count: 1},
                      %{step: :hard_delete, kind: :refused}}

      failure = Enum.find(events, &(&1.meta[:step] == :hard_delete))
      assert failure.level == :warning
      assert failure.meta[:kind] == :refused
      refute Enum.any?(events, &(&1.level == :error))
      assert Repo.get(Engram.Accounts.User, admin.id, skip_tenant_check: true)
    end

    test "legacy :abuse telemetry still fires alongside" do
      user = final_noticed_user()
      set_last_active(user.id, 95)

      expect(Engram.Email.ProviderMock, :send, fn _to, _subject, _html, _opts -> :ok end)

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:engram, :abuse, :inactivity_soft_delete]
        ])

      InactivityCleanup.__sweep_soft__()
      deliver_account_notices()

      assert_receive {[:engram, :abuse, :inactivity_soft_delete], ^ref, _, _}
    end
  end

  # The core claim: a LATER user is still processed after an EARLIER one fails.
  # The sweeps have no ORDER BY, so the failure is keyed on call order, not on
  # a user: whichever user the sweep reaches first fails, and the other must
  # still get the step's effect. On main the first failure escapes the sweep,
  # so the second user is never reached.
  describe "a later user is processed after an earlier one fails" do
    # Runs `fail.()` on the first call and `ok.(arg)` on every later one,
    # recording the args that succeeded.
    defp first_call_fails(fail, ok) do
      {:ok, agent} = Agent.start_link(fn -> {0, []} end)

      handler = fn arg ->
        n = Agent.get_and_update(agent, fn {n, done} -> {n, {n + 1, done}} end)

        if n == 0 do
          fail.()
        else
          Agent.update(agent, fn {n, done} -> {n, [arg | done]} end)
          ok.(arg)
        end
      end

      {handler, fn -> agent |> Agent.get(& &1) |> elem(1) end}
    end

    test "warning sweep" do
      users = for _ <- 1..2, do: insert(:user)
      Enum.each(users, &set_last_active(&1.id, 65))

      {handler, succeeded} = first_call_fails(fn -> raise "provider down" end, fn _ -> :ok end)
      stub(Engram.Email.ProviderMock, :send, fn to, _subject, _html, _opts -> handler.(to) end)

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_60__() end)

      assert [email] = succeeded.()
      healthy = Enum.find(users, &(&1.email == email))
      assert %DateTime{} = Accounts.get_user!(healthy.id).inactivity_warning_60_at
    end

    test "soft-delete sweep" do
      # Oldest first, so the failing user is the one the sweep reaches first.
      [failing, healthy] =
        for days <- [96, 95] do
          user = final_noticed_user()
          set_last_active(user.id, days)
          user
        end

      refuse_mark([failing])

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_soft__() end)

      assert is_nil(Repo.reload!(failing).deleted_at)
      assert %DateTime{} = Repo.reload!(healthy).deleted_at
    end

    test "hard-delete sweep" do
      cutoff = DateTime.add(DateTime.utc_now(), -31 * 86_400)

      users =
        for i <- 1..2 do
          insert(:user, external_id: "user_clerk_sweep_#{i}")
          |> Ecto.Changeset.change(%{deleted_at: cutoff})
          |> Repo.update!(skip_tenant_check: true)
        end

      # An exit, not a raise: Lifecycle rescues exceptions from the Clerk call,
      # so only an exit or throw reaches the sweep.
      {handler, succeeded} = first_call_fails(fn -> exit(:clerk_timeout) end, fn _ -> :ok end)
      stub(Engram.Auth.Clerk.ApiMock, :delete_user, fn clerk_id -> handler.(clerk_id) end)

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_hard__() end)

      assert [clerk_id] = succeeded.()
      healthy = Enum.find(users, &(&1.external_id == clerk_id))
      refute Repo.get(Engram.Accounts.User, healthy.id, skip_tenant_check: true)
    end
  end

  describe "bounded queries" do
    setup do
      prev = Application.get_env(:engram, :inactivity_page_size)
      Application.put_env(:engram, :inactivity_page_size, 2)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:engram, :inactivity_page_size, prev),
          else: Application.delete_env(:engram, :inactivity_page_size)
      end)

      stub(Engram.Email.ProviderMock, :send, fn _to, _s, _h, _o -> :ok end)
      :ok
    end

    # The row count of every SELECT on `users` that `fun` runs.
    defp user_read_sizes(fun) do
      test_pid = self()
      handler = "user-reads-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:engram, :repo, :query],
        fn _event, _measurements, meta, _config ->
          with "users" <- meta.source,
               {:ok, %{command: :select, num_rows: n}} <- meta.result,
               do: send(test_pid, {:user_read, n})
        end,
        nil
      )

      try do
        fun.()
      after
        :telemetry.detach(handler)
      end

      collect_sizes([])
    end

    defp collect_sizes(acc) do
      receive do
        {:user_read, n} -> collect_sizes([n | acc])
      after
        0 -> acc
      end
    end

    defp soft_deleted_users(n) do
      deleted_at = DateTime.add(DateTime.utc_now(), -31 * 86_400)
      for _ <- 1..n, do: insert(:user, deleted_at: deleted_at, external_id: nil)
    end

    defp remaining(users),
      do: Enum.count(users, &Repo.get(Engram.Accounts.User, &1.id, skip_tenant_check: true))

    test "the warning rung reads users a page at a time and still reaches all of them" do
      users = for days <- 61..65, do: hd(idle_users(1, days))

      sizes = user_read_sizes(fn -> InactivityCleanup.__sweep_60__() end)

      assert Enum.max(sizes) <= 2
      assert Enum.all?(users, &Repo.reload!(&1).inactivity_warning_60_at)
    end

    test "exempt users at the head of a rung do not starve the ones behind them" do
      for user <- idle_users(3, 75),
          do: insert(:subscription, user: user, tier: "starter", status: "active")

      [free] = idle_users(1, 62)

      InactivityCleanup.__sweep_60__()

      assert Repo.reload!(free).inactivity_warning_60_at
    end

    test "the soft-delete rung reads a page at a time and stops at the delete cap" do
      Engram.ServiceConfig.put_override(:inactivity_delete_cap_per_run, 3)

      users =
        for _ <- 1..5 do
          user = final_noticed_user()
          set_last_active(user.id, 95)
          user
        end

      deleted = fn -> Enum.count(users, &Repo.reload!(&1).deleted_at) end

      sizes =
        user_read_sizes(fn ->
          ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_soft__() end)
        end)

      assert Enum.max(sizes) <= 2
      assert deleted.() == 3

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_soft__() end)
      assert deleted.() == 5
    end

    # Someone who comes back while the sweep works through the page it already
    # read must be neither warned (the stamp would count as the final notice of
    # their next idle period) nor deleted.
    test "a user who returns after the page was read is not warned" do
      [first, second] = for days <- [66, 65], do: hd(idle_users(1, days))
      test_pid = self()

      stub(Engram.Email.ProviderMock, :send, fn to, _s, _h, _o ->
        set_last_active(second.id, 0)
        send(test_pid, {:mailed, to})
        :ok
      end)

      InactivityCleanup.__sweep_60__()

      assert_received {:mailed, to}
      assert to == first.email
      refute_received {:mailed, _}
      assert is_nil(Repo.reload!(second).inactivity_warning_60_at)
    end

    test "a user who returns after the page was read is not deleted" do
      [first, second] =
        for days <- [96, 95] do
          user = final_noticed_user()
          set_last_active(user.id, days)
          user
        end

      Engram.KeywordStoreRecorder.install(
        on_call: fn
          :delete_user, _ -> set_last_active(second.id, 0)
          _, _ -> :ok
        end
      )

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_soft__() end)

      assert Repo.reload!(first).deleted_at
      assert is_nil(Repo.reload!(second).deleted_at)
    end

    # The page re-check alone left a gap: the vector drop and the grant revoke
    # ran between it and the mark, seconds on a slow vector store.
    test "a user who returns while their own delete is running is not deleted" do
      user = final_noticed_user()
      set_last_active(user.id, 95)
      Engram.KeywordStoreRecorder.install()

      on_first_query("oauth", fn -> set_last_active(user.id, 0) end)
      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_soft__() end)

      assert_received :returned_mid_delete
      assert is_nil(Repo.reload!(user).deleted_at)
      assert [] = all_enqueued(worker: Engram.Workers.AccountDeletedEmail)
      # A live account keeps its search index.
      refute_received {:keyword_store, :delete_user, _}
    end

    # The mail waits on the pacer and on 429 retries, up to minutes. A stamp
    # newer than the return would pass as the final notice of the next idle
    # period, and the user would be deleted without one.
    test "a user who returns while their notice is being sent is not stamped" do
      user = insert(:user)
      set_last_active(user.id, 85)

      stub(Engram.Email.ProviderMock, :send, fn _to, _s, _h, _o ->
        set_last_active(user.id, 0)
        :ok
      end)

      InactivityCleanup.__sweep_80__()

      assert is_nil(Repo.reload!(user).inactivity_warning_80_at)
    end

    test "an account restored after the page was read is not purged" do
      [first, second] =
        for days <- [33, 32] do
          at = DateTime.add(DateTime.utc_now(), -days * 86_400)
          insert(:user, deleted_at: at, external_id: nil)
        end

      handler = "restore-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:engram, :abuse, :inactivity_hard_delete],
        fn _, _, _, _ ->
          second
          |> Ecto.Changeset.change(deleted_at: nil)
          |> Repo.update!(skip_tenant_check: true)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_hard__() end)

      assert remaining([first]) == 0
      assert remaining([second]) == 1
    end

    # Runs `fun` once, in the sweep's own process, right after its first query
    # whose SQL names `text`.
    defp on_first_query(text, fun) do
      handler = "first-query-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:engram, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if meta.query =~ text do
            :telemetry.detach(handler)
            fun.()
            send(test_pid, :returned_mid_delete)
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "idle paid users cost no query each" do
      count = fn n ->
        for user <- idle_users(n, 120),
            do: insert(:subscription, user: user, tier: "pro", status: "active")

        {_, queries} =
          Engram.QueryRecorder.record(fn -> InactivityCleanup.__sweep_soft__() end)

        me = self()
        Enum.count(queries, &(&1.pid == me))
      end

      Application.put_env(:engram, :inactivity_page_size, 50)
      assert count.(2) == count.(8)
    end

    # A row comparison is an index range only when both columns are the index's
    # own table's. With `users.id` in it every page re-read all earlier ones.
    # The SQL, not the plan: three test rows never make the planner choose it.
    test "a later page compares its cursor on usage_meters columns only" do
      idle_users(3)

      {_, queries} = Engram.QueryRecorder.record(fn -> InactivityCleanup.__sweep_60__() end)

      assert Enum.any?(
               queries,
               &(&1.sql =~ ~r/\((\w+)\."last_active_at", \1\."user_id"\) > \(/)
             )
    end

    test "the hard-delete rung reads a page at a time and stops at the delete cap" do
      Engram.ServiceConfig.put_override(:inactivity_delete_cap_per_run, 3)
      users = soft_deleted_users(5)

      sizes =
        user_read_sizes(fn ->
          ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_hard__() end)
        end)

      # The per-user re-reads inside the delete return one row each.
      assert Enum.max(sizes) <= 2
      assert remaining(users) == 2

      ExUnit.CaptureLog.capture_log(fn -> InactivityCleanup.__sweep_hard__() end)
      assert remaining(users) == 0
    end
  end

  # Engram #3117, 2026-12-19: the sweep mailed in a tight loop, Resend
  # answered 429 (10 requests a second), and 23 users went unwarned that run.
  describe "sending under the provider's limit" do
    setup do
      prev = Application.get_env(:engram, :email_retry_base_ms)
      Application.put_env(:engram, :email_retry_base_ms, 1)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:engram, :email_retry_base_ms),
          else: Application.put_env(:engram, :email_retry_base_ms, prev)
      end)
    end

    defp recorder do
      {:ok, agent} = Agent.start_link(fn -> [] end)
      record = fn entry -> Agent.update(agent, &[entry | &1]) end
      {record, fn -> agent |> Agent.get(& &1) |> Enum.reverse() end}
    end

    test "a burst of 11 notices never puts more than 10 sends in one second" do
      prev = Application.get_env(:engram, :email_send_rate)
      Application.put_env(:engram, :email_send_rate, Engram.Email.SendRate.defaults())

      on_exit(fn -> Application.put_env(:engram, :email_send_rate, prev) end)

      idle_users(11)
      {record, sent} = recorder()

      stub(Engram.Email.ProviderMock, :send, fn _to, _s, _h, _o ->
        record.(System.monotonic_time(:millisecond))
        :ok
      end)

      InactivityCleanup.__sweep_60__()

      times = sent.()
      assert length(times) == 11

      busiest =
        times
        |> Enum.map(fn t -> Enum.count(times, &(&1 >= t and &1 < t + 1_000)) end)
        |> Enum.max()

      assert busiest <= 10, "#{busiest} sends inside one second"
    end

    test "a 429 is retried after Retry-After and the user is stamped, sent once" do
      [user] = idle_users(1)
      {record, calls} = recorder()

      stub(Engram.Email.ProviderMock, :send, fn _to, _s, _h, opts ->
        record.(opts[:idempotency_key])
        if length(calls.()) == 1, do: {:error, {:rate_limited, 0}}, else: :ok
      end)

      {_, events} = LogCapture.with_events(fn -> InactivityCleanup.__sweep_60__() end)

      assert [key, key] = calls.()
      assert key == "inactivity-warning_60-#{user.id}-#{Date.utc_today()}"
      assert %DateTime{} = Repo.reload!(user).inactivity_warning_60_at
      refute Enum.any?(events, &(&1.level == :error))
    end

    test "still rate limited after the retries: unstamped for the next run, no error, the rest wait" do
      users = idle_users(3)
      {record, calls} = recorder()

      stub(Engram.Email.ProviderMock, :send, fn to, _s, _h, _o ->
        record.(to)
        {:error, {:rate_limited, nil}}
      end)

      {_, events} = LogCapture.with_events(fn -> InactivityCleanup.__sweep_60__() end)

      # One user's retries, then the run stops mailing: the other two are not
      # hammered into the same limit.
      assert [only | _] = calls.()
      assert Enum.all?(calls.(), &(&1 == only))
      assert length(calls.()) == 4
      assert Enum.all?(users, &is_nil(Repo.reload!(&1).inactivity_warning_60_at))
      refute Enum.any?(events, &(&1.level == :error))
      assert Enum.any?(events, &(&1.level == :warning and &1.meta[:deferred] == 3))

      # The next run retries every one of them.
      stub(Engram.Email.ProviderMock, :send, fn _to, _s, _h, _o -> :ok end)
      InactivityCleanup.__sweep_60__()
      assert Enum.all?(users, &match?(%DateTime{}, Repo.reload!(&1).inactivity_warning_60_at))
    end

    test "a quota 429 stops the run's mail without retrying" do
      idle_users(2)
      {record, calls} = recorder()

      stub(Engram.Email.ProviderMock, :send, fn to, _s, _h, _o ->
        record.(to)
        {:error, {:quota_exceeded, :daily}}
      end)

      LogCapture.with_events(fn -> InactivityCleanup.__sweep_60__() end)

      assert length(calls.()) == 1
    end

    test "a rerun the same day sends nobody a second notice" do
      idle_users(3)
      {record, calls} = recorder()

      stub(Engram.Email.ProviderMock, :send, fn to, _s, _h, _o ->
        record.(to)
        :ok
      end)

      assert :ok = perform_job(InactivityCleanup, %{})
      assert :ok = perform_job(InactivityCleanup, %{})

      assert length(calls.()) == 3
      assert calls.() == Enum.uniq(calls.())
    end

    test "one run mails at most the per-run cap; the rest go out next run" do
      Engram.ServiceConfig.put_override(:inactivity_email_cap_per_run, 2)
      users = idle_users(3)

      stub(Engram.Email.ProviderMock, :send, fn _to, _s, _h, _o -> :ok end)

      LogCapture.with_events(fn -> assert :ok = perform_job(InactivityCleanup, %{}) end)
      stamped = Enum.count(users, &Repo.reload!(&1).inactivity_warning_60_at)
      assert stamped == 2

      LogCapture.with_events(fn -> assert :ok = perform_job(InactivityCleanup, %{}) end)
      assert Enum.all?(users, &Repo.reload!(&1).inactivity_warning_60_at)
    end

    # The final notice gates the delete: a 60-day backlog bigger than the cap
    # must not starve it run after run, or nobody past 80 days is ever warned
    # (or deleted). Within a rung the oldest go first, before they age out.
    test "the cap goes to the final notice first, then the oldest 60-day users" do
      Engram.ServiceConfig.put_override(:inactivity_email_cap_per_run, 2)
      [newer, older] = [idle_users(1, 62), idle_users(1, 75)] |> Enum.map(&hd/1)
      [final] = idle_users(1, 85)

      stub(Engram.Email.ProviderMock, :send, fn _to, _s, _h, _o -> :ok end)

      LogCapture.with_events(fn -> assert :ok = perform_job(InactivityCleanup, %{}) end)

      assert %DateTime{} = Repo.reload!(final).inactivity_warning_80_at
      assert %DateTime{} = Repo.reload!(older).inactivity_warning_60_at
      assert is_nil(Repo.reload!(newer).inactivity_warning_60_at)
    end

    # A returning user keeps both old stamps, so neither rung sweep matches
    # them again: their final notice comes only from the soft-delete sweep.
    # A 60-day backlog bigger than the cap must not starve that one either.
    test "the cap reaches a returning user's final notice before 60-day users" do
      Engram.ServiceConfig.put_override(:inactivity_email_cap_per_run, 1)
      [fresh] = idle_users(1, 62)
      old = DateTime.add(DateTime.utc_now(), -200 * 86_400)
      returning = insert(:user, inactivity_warning_60_at: old, inactivity_warning_80_at: old)
      set_last_active(returning.id, 120)

      stub(Engram.Email.ProviderMock, :send, fn _to, _s, _h, _o -> :ok end)

      LogCapture.with_events(fn -> assert :ok = perform_job(InactivityCleanup, %{}) end)

      reloaded = Repo.reload!(returning)
      assert is_nil(reloaded.deleted_at)
      assert DateTime.diff(DateTime.utc_now(), reloaded.inactivity_warning_80_at) < 60
      assert is_nil(Repo.reload!(fresh).inactivity_warning_60_at)
    end
  end
end
