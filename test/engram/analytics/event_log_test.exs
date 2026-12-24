defmodule Engram.Analytics.EventLogTest do
  # async: false: flips the app-wide :analytics_event_log flag, and the
  # buffer is one table for the whole node.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Analytics
  alias Engram.Analytics.Event
  alias Engram.Analytics.EventLog
  alias Engram.Workers.AnalyticsEventsPrune

  setup do
    prior = Application.get_env(:engram, :analytics_event_log)
    Application.put_env(:engram, :analytics_event_log, true)
    on_exit(fn -> Application.put_env(:engram, :analytics_event_log, prior) end)
    EngramWeb.RateLimiter.reset_buckets!()
    :ok
  end

  # Rows wait in the buffer until a flush; tests flush by hand.
  defp events do
    :ok = EventLog.flush()
    Repo.all(from(e in Event, order_by: e.inserted_at))
  end

  describe "track/3" do
    test "stores the event with its props, without PostHog configured" do
      refute Analytics.enabled?()
      user = insert(:user)

      Analytics.track(user, "note_created", %{vault_id: "v1", surface: "web"})

      assert [%Event{user_id: id, event: "note_created", props: props}] = events()
      assert id == user.id
      assert props == %{"vault_id" => "v1", "surface" => "web"}
    end

    test "a failed tool call keeps its error code" do
      Analytics.track(insert(:user), "mcp_tool_called", %{
        tool: "get_notes",
        error_code: "invalid_cursor"
      })

      assert [%Event{props: props}] = events()
      assert props == %{"tool" => "get_notes", "error_code" => "invalid_cursor"}
    end

    test "stores nothing for a user who opted out after the struct was loaded" do
      stale = insert(:user)
      {:ok, _} = Engram.Accounts.set_analytics_opt_out(stale)

      Analytics.track(stale, "note_created")
      assert events() == []
    end

    test "stores nothing when the event log is off" do
      Application.put_env(:engram, :analytics_event_log, false)
      Analytics.track(insert(:user), "note_created")
      assert events() == []
    end

    test "is written after the caller's transaction commits, not inside it" do
      user = insert(:user)

      {:error, :rolled_back} =
        Repo.transaction_after_commit(fn ->
          Analytics.track(user, "note_created")
          Repo.rollback(:rolled_back)
        end)

      assert events() == []

      {:ok, _} = Repo.transaction_after_commit(fn -> Analytics.track(user, "vault_created") end)
      assert [%Event{event: "vault_created"}] = events()
    end
  end

  # Free text a user typed (feedback, survey details) and PostHog person
  # updates never reach our table: only the bounded props do.
  test "drops free-text and $-prefixed props" do
    Analytics.track(insert(:user), "user_feedback", %{
      "category" => "bug",
      "message" => "my note about X",
      "detail" => "d",
      "use_cases_detail" => "u",
      "heard_from_detail" => "h",
      "delete_detail" => "x",
      "user_agent" => "ua",
      "$set" => %{"heard_from" => "reddit"}
    })

    assert [%Event{props: %{"category" => "bug"} = props}] = events()
    assert map_size(props) == 1
  end

  # Only keys known to hold a bounded value are stored: a prop added later
  # (free text, an email) is dropped until someone allowlists it.
  test "a reply address given with contact_ok never reaches the table" do
    user = insert(:user, email: "reply-me@example.com")

    :ok =
      Engram.Feedback.submit(user, "general", %{
        "message" => "please call me",
        "contact_ok" => true,
        "category" => "bug"
      })

    assert [%Event{event: "user_feedback", props: props}] = events()
    assert props["contact_ok"] == true
    assert props["category"] == "bug"
    refute Map.has_key?(props, "contact_email")
    refute inspect(props) =~ "reply-me"
  end

  test "drops keys not on the allowlist and clamps long strings" do
    Analytics.track(insert(:user), "note_created", %{
      surface: String.duplicate("w", 500),
      some_future_prop: "free text",
      nested: %{"a" => 1},
      use_cases: ["work", String.duplicate("x", 500)]
    })

    assert [%Event{props: props}] = events()
    assert Map.keys(props) |> Enum.sort() == ["surface", "use_cases"]
    assert String.length(props["surface"]) == 64
    assert ["work", long] = props["use_cases"]
    assert String.length(long) == 64
  end

  # One statement per flush, not one task and insert per event.
  test "buffered events are written in one insert per flush" do
    user = insert(:user)
    for name <- ~w(a b c), do: Analytics.track(user, name)

    ref = make_ref()
    parent = self()

    :telemetry.attach(
      {__MODULE__, ref},
      [:engram, :repo, :query],
      # Handlers run in the querying process: this test's flush only.
      fn _event, _m, meta, _ ->
        if self() == parent and meta.query =~ "INSERT INTO analytics_events",
          do: send(parent, {:insert, ref})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

    assert Repo.aggregate(Event, :count) == 0
    assert length(events()) == 3
    assert_received {:insert, ^ref}
    refute_received {:insert, ^ref}
  end

  test "a buffered event of a user deleted before the flush is skipped, not fatal" do
    gone = insert(:user)
    kept = insert(:user)
    Analytics.track(gone, "note_created")
    Analytics.track(kept, "note_created")
    Repo.delete!(gone, skip_tenant_check: true)

    assert [%Event{user_id: id}] = events()
    assert id == kept.id
  end

  test "opting out drops the user's events still waiting in the buffer" do
    user = insert(:user)
    Analytics.track(user, "note_created")
    {:ok, _} = Engram.Accounts.set_analytics_opt_out(user)
    assert events() == []
  end

  test "keeps the time the event happened, not the flush time" do
    user = insert(:user)
    before = DateTime.utc_now()
    Analytics.track(user, "note_created")
    Process.sleep(5)
    flushed_at = DateTime.utc_now()

    assert [%Event{inserted_at: at}] = events()
    assert DateTime.compare(at, before) != :lt
    assert DateTime.compare(at, flushed_at) == :lt
  end

  test "throttled events are stored once per window, like PostHog" do
    user = insert(:user)
    Analytics.track_activity(user, :web)
    Analytics.track_activity(user, :web)

    assert [%Event{event: "surface_active", props: %{"surface" => "web", "events" => 1}}] =
             events()
  end

  # A deleted account's summary must not be joinable back to the deletion:
  # day precision, and a plan coarse enough not to single anyone out.
  test "account_deleted is stored at day precision with a free/paid plan" do
    for plan <- ["pro", "free"], do: Analytics.track_anonymous("account_deleted", %{plan: plan})

    rows = events()
    assert Enum.map(rows, & &1.props["plan"]) |> Enum.sort() == ["free", "paid"]

    for %Event{inserted_at: at} <- rows do
      assert DateTime.to_time(at) == ~T[00:00:00.000000]
      assert DateTime.to_date(at) == Date.utc_today()
    end
  end

  test "an anonymous event is stored with no user" do
    Analytics.track_anonymous("account_deleted", %{plan: "free"})
    assert [%Event{user_id: nil, props: %{"plan" => "free"}}] = events()
  end

  describe "AnalyticsEventsPrune" do
    test "deletes events older than two years and keeps the rest" do
      now = DateTime.utc_now()

      Repo.insert_all(Event, [
        %{event: "old", props: %{}, inserted_at: DateTime.add(now, -731, :day)},
        %{event: "kept", props: %{}, inserted_at: DateTime.add(now, -729, :day)},
        %{event: "new", props: %{}, inserted_at: now}
      ])

      assert {:ok, 1} = perform_job(AnalyticsEventsPrune, %{})
      assert Repo.all(from(e in Event, select: e.event, order_by: e.event)) == ["kept", "new"]
    end

    # The high-volume raw events (scale audit F1) keep 90 days; their
    # rollups and every funnel event keep two years. `surface_active` is raw
    # too (D4); its `_rollup` row stays.
    test "prunes high-volume raw events after 90 days, keeps rollups and funnel events" do
      now = DateTime.utc_now()
      old = DateTime.add(now, -91, :day)

      Repo.insert_all(
        Event,
        for event <-
              ~w(mcp_tool_called mcp_oauth_token_issued mcp_tool_called_rollup surface_active
                 surface_active_rollup signed_up vault_populated) do
          %{event: event, props: %{}, inserted_at: old}
        end ++
          [
            %{event: "mcp_tool_called", props: %{}, inserted_at: DateTime.add(now, -89, :day)},
            %{event: "surface_active", props: %{}, inserted_at: DateTime.add(now, -89, :day)}
          ]
      )

      assert {:ok, 3} = perform_job(AnalyticsEventsPrune, %{})

      assert Repo.all(from(e in Event, select: e.event, order_by: e.event)) ==
               ~w(mcp_tool_called mcp_tool_called_rollup signed_up surface_active
                  surface_active_rollup vault_populated)
    end

    test "the raw-event prune deletes at most max_batches batches a run" do
      old = DateTime.add(DateTime.utc_now(), -91, :day)
      batch = AnalyticsEventsPrune.batch()

      Repo.insert_all(
        Event,
        for(_ <- 1..(batch + 10), do: %{event: "mcp_tool_called", props: %{}, inserted_at: old})
      )

      assert AnalyticsEventsPrune.prune_raw(1) == batch
      assert Repo.aggregate(Event, :count) == 10
    end

    test "with the analytics_raw_retention flag false, raw events keep two years" do
      :ok = Engram.ServiceConfig.put_override(:analytics_raw_retention, false)
      now = DateTime.utc_now()

      Repo.insert_all(Event, [
        %{event: "mcp_tool_called", props: %{}, inserted_at: DateTime.add(now, -91, :day)},
        %{event: "mcp_tool_called", props: %{}, inserted_at: DateTime.add(now, -731, :day)}
      ])

      assert {:ok, 1} = perform_job(AnalyticsEventsPrune, %{})
      assert Repo.aggregate(Event, :count) == 1
    end

    # Daily metrics keep 90 days raw (D4). Each day is folded into its month
    # in the same transaction that deletes it, so the totals survive.
    test "folds user daily metrics into the month before deleting past 90 days" do
      alias Engram.Insights.{UserDailyMetric, UserMonthlyMetric}

      user = insert(:user)
      today = Date.utc_today()
      d1 = Date.add(today, -92)
      d2 = Date.add(d1, 1)
      kept = Date.add(today, -89)

      for {d, n} <- [{d1, 1}, {d2, 2}, {kept, 4}] do
        Repo.insert!(%UserDailyMetric{
          user_id: user.id,
          date: d,
          # A captured day: only those carry account state.
          captured_at: DateTime.utc_now(),
          searches: n,
          notes: n * 10,
          web_edited: n == 1,
          mcp_tool_calls: %{"search" => n, "write_note#{n}" => 1}
        })
      end

      assert {:ok, 0} = perform_job(AnalyticsEventsPrune, %{})
      assert Repo.all(from(m in UserDailyMetric, select: m.date)) == [kept]

      rollups = Repo.all(from(m in UserMonthlyMetric, where: m.user_id == ^user.id))
      assert Enum.sum(Enum.map(rollups, & &1.days)) == 2
      assert Enum.sum(Enum.map(rollups, & &1.searches)) == 3
      assert Enum.sum(Enum.map(rollups, & &1.web_edit_days)) == 1

      assert Enum.reduce(rollups, %{}, &Map.merge(&2, &1.mcp_tool_calls, fn _, a, b -> a + b end)) ==
               %{"search" => 3, "write_note1" => 1, "write_note2" => 1}

      assert Enum.find(rollups, &(&1.last_date == d2)).notes == 20

      # A second run adds nothing: the folded days are gone.
      assert {:ok, 0} = perform_job(AnalyticsEventsPrune, %{})
      assert Repo.aggregate(UserMonthlyMetric, :sum, :days) == 2
    end

    # A healed day (`captured_at` NULL, `Insights.Snapshot`) has no account
    # state. As the month's latest day it must not blank the state the last
    # captured day recorded.
    test "a healed day folded last keeps the captured day's state" do
      alias Engram.Insights.{UserDailyMetric, UserMonthlyMetric}

      user = insert(:user)
      d1 = Date.utc_today() |> Date.add(-120) |> Date.beginning_of_month()
      captured = DateTime.utc_now()

      Repo.insert!(%UserDailyMetric{
        user_id: user.id,
        date: d1,
        captured_at: captured,
        plan: "pro",
        notes: 7,
        searches: 1
      })

      Repo.insert!(%UserDailyMetric{user_id: user.id, date: Date.add(d1, 1), searches: 2})

      assert {:ok, 0} = perform_job(AnalyticsEventsPrune, %{})

      assert [%{days: 2, searches: 3, plan: "pro", notes: 7, state_date: ^d1}] =
               Repo.all(from(m in UserMonthlyMetric, where: m.user_id == ^user.id))

      # Folded in separate runs (the healed day after the captured one), too.
      Repo.delete_all(UserMonthlyMetric)

      Repo.insert!(%UserDailyMetric{
        user_id: user.id,
        date: d1,
        captured_at: captured,
        plan: "pro",
        notes: 7
      })

      assert {:ok, 0} = perform_job(AnalyticsEventsPrune, %{})
      Repo.insert!(%UserDailyMetric{user_id: user.id, date: Date.add(d1, 1)})
      assert {:ok, 0} = perform_job(AnalyticsEventsPrune, %{})

      assert [%{days: 2, plan: "pro", notes: 7}] =
               Repo.all(from(m in UserMonthlyMetric, where: m.user_id == ^user.id))
    end

    # Each statement folds and deletes one bounded batch, oldest first, so a
    # run never holds a whole day (a million rows at 1M users) in one
    # transaction, and a backlog spanning months folds into each month.
    test "a backlog across months folds each day once, oldest first" do
      alias Engram.Insights.{UserDailyMetric, UserMonthlyMetric}

      users = for _ <- 1..3, do: insert(:user)
      start = Date.utc_today() |> Date.add(-160) |> Date.beginning_of_month()
      days = for n <- 0..44, do: Date.add(start, n)

      for u <- users, d <- days do
        Repo.insert!(%UserDailyMetric{user_id: u.id, date: d, searches: 1})
      end

      assert {:ok, 0} = perform_job(AnalyticsEventsPrune, %{})
      assert Repo.aggregate(UserDailyMetric, :count) == 0
      assert Repo.aggregate(UserMonthlyMetric, :sum, :days) == 3 * 45
      assert Enum.sum(Repo.all(from(m in UserMonthlyMetric, select: m.searches))) == 3 * 45
      assert Repo.aggregate(UserMonthlyMetric, :count) == 3 * 2
    end

    test "folds vault daily metrics into the month before deleting past 90 days" do
      alias Engram.Insights.{VaultDailyMetric, VaultMonthlyMetric}

      user = insert(:user)
      vault = insert(:vault, user: user)
      today = Date.utc_today()
      d1 = Date.add(today, -92)
      d2 = Date.add(d1, 1)
      kept = Date.add(today, -89)

      for {d, n} <- [{d1, 1}, {d2, 2}, {kept, 4}] do
        Repo.insert!(
          %VaultDailyMetric{vault_id: vault.id, user_id: user.id, date: d, notes: n, tags: n},
          skip_tenant_check: true
        )
      end

      assert {:ok, 0} = perform_job(AnalyticsEventsPrune, %{})
      assert Repo.all(from(m in VaultDailyMetric, select: m.date)) == [kept]

      rollups = Repo.all(from(m in VaultMonthlyMetric, where: m.vault_id == ^vault.id))
      assert Enum.sum(Enum.map(rollups, & &1.days)) == 2
      assert Enum.find(rollups, &(&1.last_date == d2)).notes == 2
    end

    # A daily row can outlive an objection (a snapshot that read its users
    # just before it): it expires like any other, but leaves no monthly total.
    test "an opted-out user's daily rows are deleted without being folded" do
      alias Engram.Insights.{UserDailyMetric, UserMonthlyMetric}
      alias Engram.Insights.{VaultDailyMetric, VaultMonthlyMetric}

      opted = insert(:user, analytics_opt_out_at: DateTime.utc_now())
      other = insert(:user)
      old = Date.add(Date.utc_today(), -92)

      for u <- [opted, other] do
        vault = insert(:vault, user: u)
        Repo.insert!(%UserDailyMetric{user_id: u.id, date: old, searches: 1})

        Repo.insert!(
          %VaultDailyMetric{vault_id: vault.id, user_id: u.id, date: old, notes: 1},
          skip_tenant_check: true
        )
      end

      assert {:ok, 0} = perform_job(AnalyticsEventsPrune, %{})

      assert Repo.aggregate(UserDailyMetric, :count) == 0
      assert Repo.aggregate(VaultDailyMetric, :count) == 0
      assert Repo.all(from(m in UserMonthlyMetric, select: m.user_id)) == [other.id]
      assert Repo.all(from(m in VaultMonthlyMetric, select: m.user_id)) == [other.id]
    end

    test "with the analytics_raw_retention flag false, daily metrics keep the old windows" do
      alias Engram.Insights.{UserDailyMetric, UserMonthlyMetric}

      :ok = Engram.ServiceConfig.put_override(:analytics_raw_retention, false)
      user = insert(:user)
      today = Date.utc_today()

      for d <- [731, 729, 100] do
        Repo.insert!(%UserDailyMetric{user_id: user.id, date: Date.add(today, -d)})
      end

      assert {:ok, 0} = perform_job(AnalyticsEventsPrune, %{})
      assert Repo.aggregate(UserDailyMetric, :count) == 2
      assert Repo.aggregate(UserMonthlyMetric, :count) == 0
    end
  end
end
