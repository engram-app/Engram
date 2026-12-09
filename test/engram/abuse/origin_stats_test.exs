defmodule Engram.Abuse.OriginStatsTest do
  use Engram.DataCase, async: true

  import ExUnit.CaptureLog

  alias Engram.Abuse.OriginStats

  describe "record/2" do
    test "stamps a new row on first call" do
      user = insert(:user)

      :ok = OriginStats.record(user.id, "Engram-Obsidian/0.5.0")
      OriginStats.flush(user.id)

      {total, by_class} = OriginStats.day_totals(user.id, Date.utc_today())
      assert total == 1
      assert by_class["plugin"] == 1
    end

    test "increments via on_conflict on repeat calls (no read-modify-write race)" do
      user = insert(:user)

      for _ <- 1..5, do: OriginStats.record(user.id, "Engram-Obsidian/0.5.0")
      OriginStats.flush(user.id)

      {total, by_class} = OriginStats.day_totals(user.id, Date.utc_today())
      assert total == 5
      assert by_class["plugin"] == 5
    end

    test "tracks distinct classes in separate rows" do
      user = insert(:user)

      OriginStats.record(user.id, "Engram-Obsidian/0.5.0")
      OriginStats.record(user.id, "Engram-Web/0.5.155")
      OriginStats.record(user.id, "Engram-Obsidian/0.5.0")
      OriginStats.record(user.id, "curl/7.81")
      OriginStats.flush(user.id)

      {total, by_class} = OriginStats.day_totals(user.id, Date.utc_today())
      assert total == 4
      assert by_class["plugin"] == 2
      assert by_class["web_spa"] == 1
      assert by_class["unknown"] == 1
    end

    test "nil user-agent classifies as :unknown" do
      user = insert(:user)
      :ok = OriginStats.record(user.id, nil)
      OriginStats.flush(user.id)

      {1, %{"unknown" => 1}} = OriginStats.day_totals(user.id, Date.utc_today())
    end
  end

  describe "record_bytes/4" do
    test "adds reply bytes to the class row without counting a request" do
      user = insert(:user)

      :ok = OriginStats.record(user.id, "Engram-Obsidian/0.5.0")
      :ok = OriginStats.record_bytes(user.id, "Engram-Obsidian/0.5.0", 1_000, 3_000)
      :ok = OriginStats.record_bytes(user.id, "Engram-Obsidian/0.5.0", 500, 500)
      OriginStats.flush(user.id)

      assert [%{class: "plugin", count: 1, bytes: 1_500, body_bytes: 3_500}] =
               OriginStats.summary(user.id, 1)
    end

    test "bytes before the first request count still land (row created by bytes)" do
      user = insert(:user)

      :ok = OriginStats.record_bytes(user.id, "Python-urllib/3.12", 10, 20)
      :ok = OriginStats.record(user.id, "Python-urllib/3.12")
      OriginStats.flush(user.id)

      assert [%{class: "unknown", count: 1, bytes: 10, body_bytes: 20}] =
               OriginStats.summary(user.id, 1)
    end

    test "a flush upserts rows in key order, so two nodes' flushes cannot deadlock" do
      # Every task flushes the same hot (user, day, class) rows every 30 s.
      # Two statements locking overlapping rows in different orders deadlock
      # (40P01) and drop a whole 5_000-row chunk. One global order (the
      # primary key) prevents that. A fresh row's heap position (ctid) shows
      # the order the statement processed it in.
      ids = for _ <- 1..40, do: insert(:user).id

      for id <- ids, do: OriginStats.record_bytes(id, "Engram-Obsidian/0.5.0", 1, 1)
      OriginStats.flush(ids)

      %{rows: processed} =
        Engram.Repo.query!(
          "SELECT user_id FROM client_origin_stats WHERE user_id = ANY($1) ORDER BY ctid",
          [Enum.map(ids, &Ecto.UUID.dump!/1)]
        )

      assert length(processed) == 40
      assert processed == Enum.sort(processed)
    end

    test "a second flush adds to the stored bytes" do
      user = insert(:user)

      OriginStats.record_bytes(user.id, nil, 7, 9)
      OriginStats.flush(user.id)
      OriginStats.record_bytes(user.id, nil, 3, 1)
      OriginStats.flush(user.id)

      assert [%{bytes: 10, body_bytes: 10, count: 0}] = OriginStats.summary(user.id, 1)
    end
  end

  describe "flush/2 heavy-account report" do
    setup do
      user = insert(:user)
      hash = Engram.Crypto.HMAC.hash_user_id(user.id)
      ref = make_ref()
      me = self()
      handler = "heavy-#{inspect(ref)}"

      :ok =
        :telemetry.attach(
          handler,
          [:engram, :egress, :heavy_account],
          fn _event, measurements, meta, _ ->
            if meta.user_id_hmac == hash, do: send(me, {:heavy, measurements, meta})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      %{user: user, hash: hash}
    end

    test "fires once each time a class row passes a multiple of the threshold", %{
      user: user,
      hash: hash
    } do
      ua = "Python-urllib/3.12"

      OriginStats.record_bytes(user.id, ua, 600, 1_200)
      OriginStats.flush(user.id, 1_000)
      refute_received {:heavy, _, _}

      OriginStats.record_bytes(user.id, ua, 600, 1_200)

      log = capture_log([level: :warning], fn -> OriginStats.flush(user.id, 1_000) end)

      assert_received {:heavy, %{count: 1}, %{class: "unknown", user_id_hmac: ^hash}}
      assert log =~ "egress_heavy_account"

      # 1_300: still under the next multiple (2_000).
      OriginStats.record_bytes(user.id, ua, 100, 100)
      OriginStats.flush(user.id, 1_000)
      refute_received {:heavy, _, _}

      # 2_200: passes 2_000, reported again.
      OriginStats.record_bytes(user.id, ua, 900, 900)
      OriginStats.flush(user.id, 1_000)
      assert_received {:heavy, %{count: 1}, %{class: "unknown"}}
    end

    test "the log line names the account by its HMAC only", %{user: user, hash: hash} do
      OriginStats.record_bytes(user.id, nil, 5_000, 9_000)

      log = capture_log([level: :warning], fn -> OriginStats.flush(user.id, 1_000) end)

      assert log =~ "egress_heavy_account"
      refute log =~ user.id
      assert_received {:heavy, _, %{user_id_hmac: ^hash}}
    end

    test "a light account is never reported", %{user: user} do
      OriginStats.record_bytes(user.id, nil, 10, 10)
      OriginStats.flush(user.id, 1_000)
      refute_received {:heavy, _, _}
    end
  end

  describe "summary/2" do
    test "returns rows ordered by day desc then count desc" do
      user = insert(:user)
      OriginStats.record(user.id, "Engram-Obsidian/0.5.0")
      OriginStats.record(user.id, "Engram-Obsidian/0.5.0")
      OriginStats.record(user.id, "Engram-Web/0.5.155")
      OriginStats.flush(user.id)

      rows = OriginStats.summary(user.id, 7)

      assert length(rows) == 2
      assert hd(rows).day == Date.utc_today()
      # plugin (count 2) before web_spa (count 1) on the same day
      assert hd(rows).class == "plugin"
    end

    test "filters by day window" do
      user = insert(:user)
      OriginStats.record(user.id, "Engram-Obsidian/0.5.0")

      # Plant a row from 30 days ago
      old_day = Date.add(Date.utc_today(), -30)
      now = DateTime.utc_now()

      Engram.Repo.insert_all(
        OriginStats.Row,
        [
          %{
            user_id: user.id,
            day: old_day,
            fingerprint_class: "plugin",
            request_count: 99,
            created_at: now,
            updated_at: now
          }
        ],
        skip_tenant_check: true
      )

      OriginStats.flush(user.id)

      assert length(OriginStats.summary(user.id, 7)) == 1
      assert length(OriginStats.summary(user.id, 60)) == 2
    end
  end

  describe "users_exceeding_cap/2" do
    test "returns users over the cap for N consecutive days" do
      heavy = insert(:user)
      light = insert(:user)

      now = DateTime.utc_now()
      today = Date.utc_today()
      days = [today, Date.add(today, -1), Date.add(today, -2)]

      # Heavy user: 11k on each of last 3 days
      rows_heavy =
        for d <- days do
          %{
            user_id: heavy.id,
            day: d,
            fingerprint_class: "unknown",
            request_count: 11_000,
            created_at: now,
            updated_at: now
          }
        end

      # Light user: 1k on each
      rows_light =
        for d <- days do
          %{
            user_id: light.id,
            day: d,
            fingerprint_class: "plugin",
            request_count: 1_000,
            created_at: now,
            updated_at: now
          }
        end

      Engram.Repo.insert_all(OriginStats.Row, rows_heavy ++ rows_light, skip_tenant_check: true)

      assert OriginStats.users_exceeding_cap(10_000, 3) == [heavy.id]
    end

    test "does NOT include users who exceeded on only 2 of 3 days" do
      user = insert(:user)
      now = DateTime.utc_now()
      today = Date.utc_today()

      rows = [
        %{
          user_id: user.id,
          day: today,
          fingerprint_class: "unknown",
          request_count: 20_000,
          created_at: now,
          updated_at: now
        },
        %{
          user_id: user.id,
          day: Date.add(today, -1),
          fingerprint_class: "unknown",
          request_count: 20_000,
          created_at: now,
          updated_at: now
        },
        # day -2 omitted entirely
        %{
          user_id: user.id,
          day: Date.add(today, -3),
          fingerprint_class: "unknown",
          request_count: 20_000,
          created_at: now,
          updated_at: now
        }
      ]

      Engram.Repo.insert_all(OriginStats.Row, rows, skip_tenant_check: true)

      assert OriginStats.users_exceeding_cap(10_000, 3) == []
    end
  end
end
