defmodule Engram.Workers.LegalNoticeDispatchTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo
  import Ecto.Query

  alias Engram.Legal.Seeder
  alias Engram.Legal.TermsVersion
  alias Engram.LegalFixtures
  alias Engram.Workers.LegalNoticeDispatch
  alias Engram.Workers.LegalNoticeEmail

  defp version(attrs), do: LegalFixtures.insert_version(attrs)
  defp reload(row), do: Repo.get!(TermsVersion, row.id, skip_tenant_check: true)
  defp days(n), do: Date.add(Date.utc_today(), n)

  defp email_jobs do
    all_enqueued(worker: LegalNoticeEmail)
    |> Enum.map(&{&1.args["user_id"], &1.args["kind"], &1.args["version"]})
    |> Enum.sort()
  end

  setup do
    live = insert(:user)
    _deleted = insert(:user, deleted_at: DateTime.utc_now())
    %{live: live}
  end

  test "emails every live user once about a future-dated version", %{live: live} do
    row =
      version(
        document: "privacy_policy",
        version: "2026-10-12",
        material: false,
        effective_date: days(29)
      )

    assert :ok = perform_job(LegalNoticeDispatch, %{})
    assert email_jobs() == [{live.id, "notice", "2026-10-12"}]
    assert reload(row).notified_at

    assert :ok = perform_job(LegalNoticeDispatch, %{})
    assert length(all_enqueued(worker: LegalNoticeEmail)) == 1
  end

  # Models the real deploy: the 2026-10-12 notice already went out, then the
  # release carrying a silent version boots and seeds again. Nobody gets an email.
  for version <- ["2026-10-14", "2026-12-31"] do
    test "deploying the silent #{version} privacy version emails nobody" do
      version = unquote(version)
      assert :ok = Seeder.seed()

      # The announced versions are stamped: this test is about one silent version,
      # and the later sends have their own test below.
      from(v in TermsVersion, where: v.document == "privacy_policy" and v.version != ^version)
      |> Repo.update_all([set: [notified_at: DateTime.utc_now()]], skip_tenant_check: true)

      assert :ok = Seeder.seed()
      assert :ok = perform_job(LegalNoticeDispatch, %{})
      assert email_jobs() == []
      assert Engram.Legal.required_floor("privacy_policy") == nil
    end
  end

  # The shipped notice-only entries: the first dispatch after a deploy before
  # the effective date emails each user once and a second run sends nothing
  # more. From that date on the same row is no longer due: a deploy that late
  # announces nothing, and this test must not turn CI red.
  for {version, effective} <- [{"2026-12-05", ~D[2026-12-19]}, {"2026-12-24", ~D[2027-01-07]}] do
    test "the shipped privacy #{version} version emails once, notice-only", %{live: live} do
      version = unquote(version)
      assert :ok = Seeder.seed()

      from(v in TermsVersion, where: v.document == "privacy_policy" and v.version != ^version)
      |> Repo.update_all([set: [notified_at: DateTime.utc_now()]], skip_tenant_check: true)

      assert :ok = perform_job(LegalNoticeDispatch, %{})

      if Date.before?(Date.utc_today(), unquote(Macro.escape(effective))) do
        assert {live.id, "notice", version} in email_jobs()
      else
        assert email_jobs() == []
      end

      sent = length(email_jobs())

      assert :ok = perform_job(LegalNoticeDispatch, %{})
      assert length(email_jobs()) == sent
      assert Engram.Legal.required_floor("privacy_policy") == nil
    end
  end

  # The claim and the job inserts commit together. A failed insert must leave
  # the version unclaimed, or the notice is never sent. The failure is injected
  # through `Engram.ObanFacade`: a trigger on the shared oban_jobs table took a
  # table lock that deadlocked (40P01) with concurrently running tests.
  test "a failed job insert rolls back the claim; the next run sends", %{live: live} do
    row = version(version: "2026-10-12", material: false, effective_date: days(29))

    Application.put_env(:engram, :oban_facade, Engram.ObanFacadeMock)
    on_exit(fn -> Application.delete_env(:engram, :oban_facade) end)
    Mox.expect(Engram.ObanFacadeMock, :insert_all, fn _jobs -> raise "refused" end)

    assert_raise RuntimeError, "refused", fn -> perform_job(LegalNoticeDispatch, %{}) end
    assert reload(row).notified_at == nil
    assert email_jobs() == []

    Application.delete_env(:engram, :oban_facade)
    assert :ok = perform_job(LegalNoticeDispatch, %{})
    assert email_jobs() == [{live.id, "notice", "2026-10-12"}]
  end

  test "ignores versions effective now, in the past, or with no date" do
    for {v, date} <- [{"2026-05-19", nil}, {"2026-06-01", days(-1)}, {"2026-07-01", days(0)}],
        do: version(version: v, effective_date: date)

    assert :ok = perform_job(LegalNoticeDispatch, %{})
    assert email_jobs() == []
  end

  test "reminds about a material change in its last 7 days", %{live: live} do
    row =
      version(version: "2026-10-12", material: true, effective_date: days(6))
      |> Ecto.Changeset.change(notified_at: DateTime.add(DateTime.utc_now(), -25, :day))
      |> Repo.update!(skip_tenant_check: true)

    assert :ok = perform_job(LegalNoticeDispatch, %{})
    assert email_jobs() == [{live.id, "reminder", "2026-10-12"}]
    assert reload(row).reminded_at

    assert :ok = perform_job(LegalNoticeDispatch, %{})
    assert length(all_enqueued(worker: LegalNoticeEmail)) == 1
  end

  test "no reminder for a notice-only change" do
    version(
      document: "privacy_policy",
      version: "2026-10-12",
      material: false,
      effective_date: days(6)
    )
    |> Ecto.Changeset.change(notified_at: DateTime.add(DateTime.utc_now(), -25, :day))
    |> Repo.update!(skip_tenant_check: true)

    assert :ok = perform_job(LegalNoticeDispatch, %{})
    assert email_jobs() == []
  end

  test "a version first noticed inside the reminder window gets the notice only", %{live: live} do
    version(version: "2026-10-12", material: true, effective_date: days(5))

    assert :ok = perform_job(LegalNoticeDispatch, %{})
    assert email_jobs() == [{live.id, "notice", "2026-10-12"}]
  end

  # 2026-12-09: 2282 notices went out at once; Resend took 200 and 429ed the
  # rest. Each job now gets its own send slot at `sends_per_second`.
  describe "pacing" do
    setup do
      prev = Application.get_env(:engram, LegalNoticeEmail)
      Application.put_env(:engram, LegalNoticeEmail, sends_per_second: 2)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:engram, LegalNoticeEmail, prev),
          else: Application.delete_env(:engram, LegalNoticeEmail)
      end)
    end

    defp offsets_ms do
      # `DateTime` sorter: a bare Enum.sort/min compares the struct's fields
      # (microsecond before second), not the instant.
      at =
        all_enqueued(worker: LegalNoticeEmail)
        |> Enum.map(& &1.scheduled_at)
        |> Enum.sort(DateTime)

      first = hd(at)
      Enum.map(at, &DateTime.diff(&1, first, :millisecond))
    end

    test "spreads one fan-out at the configured rate" do
      for _ <- 1..4, do: insert(:user)
      version(version: "2026-10-12", material: false, effective_date: days(29))

      before = DateTime.utc_now()
      assert :ok = perform_job(LegalNoticeDispatch, %{})

      # 5 live users (one from the outer setup) at 2 per second.
      assert offsets_ms() == [0, 500, 1000, 1500, 2000]

      first =
        all_enqueued(worker: LegalNoticeEmail)
        |> Enum.map(& &1.scheduled_at)
        |> Enum.min(DateTime)

      assert DateTime.diff(first, before, :second) in 0..2
    end

    test "a second fan-out in the same run queues after the first, not beside it" do
      version(version: "2026-10-12", material: false, effective_date: days(29))
      version(document: "privacy_policy", version: "2026-10-12", effective_date: days(29))
      insert(:user)

      assert :ok = perform_job(LegalNoticeDispatch, %{})
      # 2 live users x 2 versions, one slot each, the second run right after.
      assert offsets_ms() == [0, 500, 1000, 1500]
    end

    test "a snoozed job does not push new sends back" do
      # A job already attempted and snoozed to next month (quota) is not a slot.
      Oban.insert!(
        LegalNoticeEmail.new(%{"user_id" => Ecto.UUID.generate()},
          scheduled_at: DateTime.add(DateTime.utc_now(), 20, :day)
        )
      )
      |> Ecto.Changeset.change(attempted_at: DateTime.utc_now())
      |> Repo.update!()

      version(version: "2026-10-12", material: false, effective_date: days(29))
      before = DateTime.utc_now()
      assert :ok = perform_job(LegalNoticeDispatch, %{})

      [fresh] =
        all_enqueued(worker: LegalNoticeEmail) |> Enum.filter(&(&1.args["kind"] == "notice"))

      assert DateTime.diff(fresh.scheduled_at, before, :second) in 0..2
    end

    test "release_held re-paces a held set and gives each job its attempts back" do
      tag = "legal_notice_privacy_policy_2026-12-05"
      now = DateTime.utc_now()

      held =
        for attempt <- [10, 3, 0] do
          LegalNoticeEmail.new(%{"user_id" => Ecto.UUID.generate(), "version" => "2026-12-05"},
            state: "suspended",
            meta: %{"held" => tag}
          )
          |> Oban.insert!()
          |> Ecto.Changeset.change(attempt: attempt, max_attempts: 10)
          |> Repo.update!()
        end

      other =
        Oban.insert!(
          LegalNoticeEmail.new(%{"user_id" => Ecto.UUID.generate()},
            state: "suspended",
            meta: %{"held" => "something-else"}
          )
        )

      assert LegalNoticeEmail.release_held(tag) == 3

      released = Enum.map(held, &Repo.reload!/1)
      assert Enum.all?(released, &(&1.state == "scheduled" and &1.attempt == 0))

      at = released |> Enum.map(& &1.scheduled_at) |> Enum.sort(DateTime)
      assert Enum.map(at, &DateTime.diff(&1, hd(at), :millisecond)) == [0, 500, 1000]
      assert DateTime.diff(hd(at), now, :second) in 0..2
      assert Repo.reload!(other).state == "suspended"

      # Nothing left to release.
      assert LegalNoticeEmail.release_held(tag) == 0
    end

    test "a fan-out after release_held queues behind the released jobs" do
      # Held jobs were attempted (they spent attempts on 429s). Released, they
      # hold send slots like fresh ones, or a fan-out runs beside them at 2x.
      tag = "legal_notice_privacy_policy_2026-12-05"

      for _ <- 1..3 do
        LegalNoticeEmail.new(%{"user_id" => Ecto.UUID.generate(), "kind" => "held"},
          state: "suspended",
          meta: %{"held" => tag}
        )
        |> Oban.insert!()
        |> Ecto.Changeset.change(attempt: 10, attempted_at: DateTime.utc_now())
        |> Repo.update!()
      end

      assert LegalNoticeEmail.release_held(tag) == 3

      version(version: "2026-10-12", material: false, effective_date: days(29))
      assert :ok = perform_job(LegalNoticeDispatch, %{})

      # 3 released + 1 live user's notice, one slot each at 2 per second.
      assert offsets_ms() == [0, 500, 1000, 1500]
    end
  end

  # A dropped notice must never be silent: once an hour, one line per version
  # and kind counting the emails discarded in the previous clock hour.
  describe "dropped emails" do
    defp discarded!(args, discarded_at) do
      LegalNoticeEmail.new(args)
      |> Oban.insert!()
      |> Ecto.Changeset.change(state: "discarded", discarded_at: discarded_at, attempt: 10)
      |> Repo.update!()
    end

    test "logs one aggregate line per version and kind for the previous hour" do
      hour = %{DateTime.utc_now() | minute: 0, second: 0, microsecond: {0, 6}}
      last_hour = DateTime.add(hour, -30, :minute)
      args = %{"document" => "privacy_policy", "version" => "2026-12-05", "kind" => "notice"}

      for _ <- 1..3, do: discarded!(Map.put(args, "user_id", Ecto.UUID.generate()), last_hour)
      discarded!(Map.merge(args, %{"kind" => "reminder", "user_id" => "r"}), last_hour)
      # Outside the window: this hour (next run) and two hours ago (last run).
      discarded!(Map.put(args, "user_id", "now"), DateTime.add(hour, 1, :second))
      discarded!(Map.put(args, "user_id", "old"), DateTime.add(hour, -90, :minute))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = perform_job(LegalNoticeDispatch, %{})
        end)

      lines = log |> String.split("\n") |> Enum.filter(&(&1 =~ "Legal notice emails dropped"))
      assert length(lines) == 2

      assert Enum.any?(
               lines,
               &(&1 =~ "document=privacy_policy version=2026-12-05 kind=notice count=3")
             )

      assert Enum.any?(lines, &(&1 =~ "kind=reminder count=1"))
    end

    test "logs nothing when nothing was dropped" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = perform_job(LegalNoticeDispatch, %{})
        end)

      refute log =~ "Legal notice emails dropped"
    end
  end
end
