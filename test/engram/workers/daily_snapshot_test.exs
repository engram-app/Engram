defmodule Engram.Workers.DailySnapshotTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Analytics.Event
  alias Engram.Insights.Snapshot
  alias Engram.Insights.UserDailyMetric
  alias Engram.Insights.VaultDailyMetric
  alias Engram.Links.NoteLink
  alias Engram.Workers.DailySnapshot

  # One instant per test: the job's inserted_at and every expected day come
  # from it, so no test reads the wall clock twice (a run that straddles UTC
  # midnight would name two different days).
  setup do
    Process.put(:snapshot_now, DateTime.utc_now())
    :ok
  end

  defp now, do: Process.get(:snapshot_now)
  defp today, do: DateTime.to_date(now())
  defp yesterday, do: Date.add(today(), -1)
  defp days_ago(n), do: Date.add(today(), -n)

  # The nightly job as cron inserts it: it snapshots the day before now().
  defp run_job, do: build_job(DailySnapshot, %{}) |> Map.put(:inserted_at, now()) |> perform_job()

  defp at(date), do: DateTime.new!(date, ~T[12:00:00.000000], "Etc/UTC")

  defp event(user, name, props, date) do
    Repo.insert!(%Event{user_id: user.id, event: name, props: props, inserted_at: at(date)})
  end

  defp user_row(user, date \\ yesterday()),
    do: Repo.get_by(UserDailyMetric, user_id: user.id, date: date)

  defp link!(user, vault, note, position) do
    Repo.insert!(
      %NoteLink{
        user_id: user.id,
        vault_id: vault.id,
        source_note_id: note.id,
        target_text_ciphertext: "x",
        target_text_nonce: "n",
        target_basename_hmac: "h",
        link_type: "wikilink",
        position: position
      },
      skip_tenant_check: true
    )
  end

  test "snapshots each live user's account state for yesterday" do
    user = insert(:user)
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = insert(:vault, user: user)
    insert(:note, user: user, vault: vault)
    insert(:note, user: user, vault: vault)
    insert(:attachment, user: user, vault: vault, size_bytes: 700)
    insert(:api_key, user: user)
    event(user, "api_key_created", %{}, days_ago(30))
    event(user, "api_key_created", %{}, days_ago(20))

    assert :ok = run_job()

    row = user_row(user)
    assert %DateTime{} = row.captured_at
    assert row.plan == "pro"
    assert row.subscription_status == "active"
    assert row.vault_count == 1
    assert row.notes == 2
    assert row.note_bytes > 0
    assert row.attachments == 1
    assert row.attachment_bytes == 700
    assert row.api_keys_live == 1
    assert row.api_keys_created == 2
    assert row.mcp_clients == []
  end

  test "rolls up yesterday's searches, tool calls and web edits" do
    user = insert(:user)
    d = yesterday()
    event(user, "search_performed", %{"status" => "ok"}, d)
    event(user, "search_performed", %{"status" => "ok"}, d)
    event(user, "search_performed", %{"status" => "ok"}, today())
    event(user, "mcp_tool_called", %{"tool" => "search_notes", "calls" => 4}, d)
    event(user, "mcp_tool_called", %{"tool" => "search_notes", "calls" => 1}, d)
    event(user, "mcp_tool_called", %{"tool" => "read_notes", "calls" => 2}, d)
    # Counts the periodic flush sent on their own (Analytics.Folds).
    event(user, "mcp_tool_called_rollup", %{"tool" => "read_notes", "calls" => 3}, d)
    event(user, "surface_active", %{"surface" => "web", "client_type" => "web"}, d)

    assert :ok = run_job()

    row = user_row(user)
    assert row.searches == 2
    assert row.mcp_tool_calls == %{"search_notes" => 5, "read_notes" => 5}
    assert row.web_edited
  end

  test "browsing the web app is not a web edit" do
    user = insert(:user)
    event(user, "surface_active", %{"surface" => "web"}, yesterday())

    assert :ok = run_job()
    refute user_row(user).web_edited
  end

  test "the embed budget is the share of the user's bucket spent, override included" do
    free = insert(:user)
    comped = insert(:user)
    fresh = insert(:user)
    at = DateTime.utc_now()

    Repo.insert_all("usage_meters", [
      %{
        user_id: Ecto.UUID.dump!(free.id),
        lifetime_embed_tokens: 10_000_000,
        embed_bucket_tokens: 3_000_000.0,
        embed_bucket_at: at,
        notes_count: 0,
        updated_at: at
      },
      %{
        user_id: Ecto.UUID.dump!(comped.id),
        lifetime_embed_tokens: 10_000_000,
        embed_bucket_tokens: 30_000_000.0,
        embed_bucket_at: at,
        notes_count: 0,
        updated_at: at
      },
      # Spent the old lifetime allowance, never took from the bucket: full.
      %{
        user_id: Ecto.UUID.dump!(fresh.id),
        lifetime_embed_tokens: 19_000_000,
        notes_count: 0,
        updated_at: at
      }
    ])

    insert(:user_limit_override,
      user: comped,
      key: "embed_token_bucket",
      value: %{"v" => 40_000_000}
    )

    assert :ok = run_job()

    assert user_row(free).embed_tokens_used == 10_000_000
    assert user_row(free).embed_budget_pct == 50.0
    assert user_row(comped).embed_budget_pct == 25.0
    assert user_row(fresh).embed_budget_pct == 0.0
  end

  test "snapshots each live vault's size, by id only" do
    user = insert(:user)
    vault = insert(:vault, user: user)
    folder = :crypto.strong_rand_bytes(32)
    n1 = insert(:note, user: user, vault: vault, folder_hmac: folder, tags_hmac: ["a", "b"])
    insert(:note, user: user, vault: vault, folder_hmac: folder, tags_hmac: ["b"])
    insert(:note, user: user, vault: vault, deleted_at: DateTime.utc_now())
    insert(:attachment, user: user, vault: vault, size_bytes: 10)
    link!(user, vault, n1, 0)
    link!(user, vault, n1, 1)
    gone = insert(:vault, user: user, deleted_at: DateTime.utc_now(:second))

    assert :ok = run_job()

    row = Repo.get_by(VaultDailyMetric, vault_id: vault.id, date: yesterday())
    assert row.user_id == user.id
    assert row.notes == 2
    assert row.attachments == 1
    assert row.attachment_bytes == 10
    assert row.folders == 1
    assert row.tags == 2
    assert row.links == 2
    assert %DateTime{} = row.vault_created_at
    refute Repo.get_by(VaultDailyMetric, vault_id: gone.id)
  end

  test "snapshots vaults in chunks, each chunk its own query" do
    user = insert(:user)
    vaults = for _ <- 1..3, do: insert(:vault, user: user)

    assert %{vaults: 3} = Snapshot.run(day: yesterday(), chunk: 1)

    for v <- vaults, do: assert(Repo.get_by(VaultDailyMetric, vault_id: v.id, date: yesterday()))
  end

  defp vault_row(vault, date), do: Repo.get_by(VaultDailyMetric, vault_id: vault.id, date: date)

  # The vault sizes read every note row. A vault whose change_seq has not
  # moved since yesterday's row holds the same notes, so the row is copied.
  # The factory's inserts do not take a seq, so a copied row is visible as
  # one that missed them.
  describe "an unchanged vault" do
    setup do
      user = insert(:user)
      vault = insert(:vault, user: user)
      note = insert(:note, user: user, vault: vault)
      %{user: user, vault: vault, note: note}
    end

    test "copies yesterday's sizes; a write moves the seq and rescans", ctx do
      %{user: user, vault: vault, note: note} = ctx
      Snapshot.run(day: days_ago(2))
      insert(:note, user: user, vault: vault)
      # Links are written after the note's commit (ExtractNoteLinks), so a
      # copied row would miss late ones: they are always recounted.
      link!(user, vault, note, 0)

      Snapshot.run(day: yesterday())
      assert %{notes: 1, links: 1} = vault_row(vault, yesterday())

      Repo.with_tenant!(user.id, fn -> Engram.Vaults.next_seq!(vault.id) end)
      Snapshot.run(day: today())
      assert %{notes: 2, links: 1} = vault_row(vault, today())
    end

    test "is rescanned a week after its last scan anyway", %{user: user, vault: vault} do
      # A re-encode (DEK rotation, envelope format) changes stored bytes
      # without a seq; the weekly rescan bounds how long a copy can lag it.
      Snapshot.run(day: days_ago(8))
      insert(:note, user: user, vault: vault)

      for n <- 7..2//-1, do: Snapshot.run(day: days_ago(n))
      assert vault_row(vault, days_ago(2)).notes == 1

      Snapshot.run(day: yesterday())
      assert vault_row(vault, yesterday()).notes == 2
    end

    test "with no row for the day before is scanned", %{user: user, vault: vault} do
      Snapshot.run(day: days_ago(3))
      insert(:note, user: user, vault: vault)

      Snapshot.run(day: yesterday())
      assert vault_row(vault, yesterday()).notes == 2
    end
  end

  # A retry of a job that timed out half way keeps the chunks it already
  # wrote and does the rest, so the day is not lost to a timeout. The job
  # was inserted just before a midnight and retries after it, and the day
  # comes from inserted_at, never the wall clock, so the test holds at any
  # hour.
  test "a retry resumes: vaults this job already wrote are not redone" do
    user = insert(:user)
    done = insert(:vault, user: user)
    todo = insert(:vault, user: user)
    insert(:note, user: user, vault: done)
    inserted_at = DateTime.new!(yesterday(), ~T[23:59:30.000000], "Etc/UTC")
    day = Date.add(DateTime.to_date(inserted_at), -1)

    Repo.insert!(
      %VaultDailyMetric{vault_id: done.id, user_id: user.id, date: day, notes: 99},
      skip_tenant_check: true
    )

    job = build_job(DailySnapshot, %{}) |> Map.put(:inserted_at, inserted_at)
    assert :ok = perform_job(job)

    assert vault_row(done, day).notes == 99
    assert vault_row(todo, day)

    # A new run (no `since`, as a manual rerun) rewrites every vault.
    Snapshot.run(day: day)
    assert vault_row(done, day).notes == 1
  end

  test "writes the day before the job was inserted, even when it runs later" do
    user = insert(:user)
    insert(:vault, user: user)
    inserted_at = DateTime.add(now(), -1, :day)
    day = Date.add(DateTime.to_date(inserted_at), -1)

    job = build_job(DailySnapshot, %{}) |> Map.put(:inserted_at, inserted_at)
    assert :ok = perform_job(job)

    assert user_row(user, day)
    refute user_row(user, Date.add(day, 1))
  end

  test "skips users who opted out of analytics and deleted users" do
    opted = insert(:user, analytics_opt_out_at: DateTime.utc_now())
    insert(:vault, user: opted)
    deleted = insert(:user, deleted_at: DateTime.utc_now())

    assert :ok = run_job()

    refute user_row(opted)
    refute user_row(deleted)
    assert Repo.aggregate(VaultDailyMetric, :count) == 0
  end

  # Opt-outs from before the monthly totals were deleted with the rest: the
  # rows were kept. No step by hand: the next daily run clears them.
  test "deletes everything still held on users who opted out earlier, and only theirs" do
    alias Engram.Insights.{UserMonthlyMetric, VaultMonthlyMetric}

    opted = insert(:user, analytics_opt_out_at: DateTime.add(DateTime.utc_now(), -60, :day))
    other = insert(:user)
    month = ~D[2026-01-01]

    for u <- [opted, other] do
      vault = insert(:vault, user: u)
      Repo.insert!(%Event{user_id: u.id, event: "note_created", props: %{}})
      Repo.insert!(%UserDailyMetric{user_id: u.id, date: month})
      Repo.insert!(%UserMonthlyMetric{user_id: u.id, month: month, last_date: month})

      for row <- [
            %VaultDailyMetric{vault_id: vault.id, user_id: u.id, date: month},
            %VaultMonthlyMetric{vault_id: vault.id, user_id: u.id, month: month, last_date: month}
          ],
          do: Repo.insert!(row, skip_tenant_check: true)
    end

    for _ <- 1..2 do
      assert :ok = run_job()

      for schema <- [
            Event,
            UserDailyMetric,
            VaultDailyMetric,
            UserMonthlyMetric,
            VaultMonthlyMetric
          ] do
        owners = Repo.all(from(r in schema, distinct: true, select: r.user_id))
        assert owners == [other.id], "#{inspect(schema)} holds rows of #{inspect(owners)}"
      end
    end
  end

  test "is idempotent: a second run updates the same rows" do
    user = insert(:user)
    vault = insert(:vault, user: user)

    assert :ok = run_job()
    insert(:note, user: user, vault: vault)
    Snapshot.run(day: yesterday())

    assert Repo.aggregate(UserDailyMetric, :count) == 1
    assert Repo.aggregate(VaultDailyMetric, :count) == 1
    assert user_row(user).notes == 1
  end

  test "heals the activity of missed days and keeps their captured state" do
    user = insert(:user)
    missed = days_ago(3)
    captured = days_ago(4)

    Repo.insert!(%UserDailyMetric{
      user_id: user.id,
      date: captured,
      plan: "free",
      captured_at: at(captured)
    })

    event(user, "search_performed", %{}, missed)
    event(user, "search_performed", %{}, captured)
    event(user, "search_performed", %{}, days_ago(30))

    assert :ok = run_job()

    healed = user_row(user, missed)
    assert healed.searches == 1
    assert healed.captured_at == nil
    assert healed.plan == nil

    kept = user_row(user, captured)
    assert kept.plan == "free"
    assert kept.searches == 1
    refute user_row(user, days_ago(30))
  end
end
