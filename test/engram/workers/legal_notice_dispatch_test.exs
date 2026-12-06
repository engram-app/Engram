defmodule Engram.Workers.LegalNoticeDispatchTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo
  import Ecto.Query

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
  # release carrying 2026-10-14 boots and seeds again. Nobody gets an email.
  test "deploying the silent 2026-10-14 privacy version emails nobody" do
    assert :ok = Engram.Legal.Seeder.seed()

    # Later announced versions (2026-12-05) are stamped too: this test is about
    # 2026-10-14 only, and the 12-05 send has its own test below.
    from(v in TermsVersion,
      where: v.document == "privacy_policy" and v.version in ["2026-10-12", "2026-12-05"]
    )
    |> Repo.update_all([set: [notified_at: DateTime.utc_now()]], skip_tenant_check: true)

    assert :ok = Engram.Legal.Seeder.seed()
    assert :ok = perform_job(LegalNoticeDispatch, %{})
    assert email_jobs() == []
    assert Engram.Legal.required_floor("privacy_policy") == nil
  end

  # The shipped 2026-12-05 entry: notice-only, so the first dispatch after a
  # deploy before its effective date emails each user once and a second run
  # sends nothing more. From 2026-12-19 on, the same row is no longer due: a
  # deploy that late announces nothing, and this test must not turn CI red.
  test "the shipped privacy 2026-12-05 version emails once, notice-only", %{live: live} do
    assert :ok = Engram.Legal.Seeder.seed()

    from(v in TermsVersion, where: v.document == "privacy_policy" and v.version != "2026-12-05")
    |> Repo.update_all([set: [notified_at: DateTime.utc_now()]], skip_tenant_check: true)

    assert :ok = perform_job(LegalNoticeDispatch, %{})

    if Date.before?(Date.utc_today(), ~D[2026-12-19]) do
      assert {live.id, "notice", "2026-12-05"} in email_jobs()
    else
      assert email_jobs() == []
    end

    sent = length(email_jobs())

    assert :ok = perform_job(LegalNoticeDispatch, %{})
    assert length(email_jobs()) == sent
    assert Engram.Legal.required_floor("privacy_policy") == nil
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
end
