defmodule Engram.Workers.CheckDense4Test do
  @moduledoc """
  The check of the 4-bit vector on stored points of the larger accounts: which
  accounts and points, once per flip, bounded, and that it gives way.
  async: false: the caches, the fill's state and the flags source are node-wide.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.Fixtures, only: [insert_note!: 3]
  import Engram.ServiceFlagsHelpers
  import ExUnit.CaptureLog

  alias Engram.DataMigrations
  alias Engram.DataMigrations.Entry
  alias Engram.DataMigrations.NoteIndexState, as: Ledger
  alias Engram.FakeDenseStore, as: Store
  alias Engram.Maintenance.Cursor
  alias Engram.ServiceConfig
  alias Engram.Vector.FilterId
  alias Engram.Workers.CheckDense4
  alias Engram.Workers.FillDense4

  @query "/collections/engram_notes/points/query"
  @caches [
    :qdrant_keyword_vector,
    :dense4_verified,
    :qdrant_version,
    :qdrant_pressure,
    :rebuild,
    :tenant_points,
    :dense4_shadow_user
  ]
  @vector [1.0, 0.0, 0.0, 0.0]
  @done [:engram, :search, :dense4_shadow]
  @hours_3 3 * 3600
  @now 1_800_000_000

  setup do
    clear()
    level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      clear()
      DataMigrations.reset_cache()
      Logger.configure(level: level)
    end)

    Repo.insert!(
      %Entry{name: Ledger.name(), version: Ledger.version(), completed_at: DateTime.utc_now()},
      skip_tenant_check: true
    )

    DataMigrations.reset_cache()
    accounts = %{small: account(4_999), middle: account(5_000), large: account(25_000)}

    points =
      for {_, account} <- accounts, id <- account.points, into: %{} do
        {id, %{"dense" => @vector, "dense4_512" => @vector}}
      end

    payloads =
      for {_, account} <- accounts, id <- account.points, into: %{} do
        {id, %{"u" => FilterId.uuid(account.id)}}
      end

    store =
      Store.start(%{
        vectors: ["dense", "dense4_512"],
        points: points,
        payloads: payloads,
        hits: &hits(&1, accounts)
      })

    fill("verified")
    ServiceConfig.put_override(:dense4_write, true)
    ServiceConfig.put_override(:dense4_check, true)

    ref = :telemetry_test.attach_event_handlers(self(), [@done])
    on_exit(fn -> :telemetry.detach(ref) end)

    Map.merge(accounts, %{store: store, ref: ref})
  end

  defp clear, do: Enum.each(@caches, &Engram.Cache.clear_local/1)

  defp fill(state) do
    row = %{"collection" => "engram_notes", "state" => state, "on_disk" => true}
    Cursor.put("dense4_512_fill", row)
    Engram.Cache.clear_local(:dense4_verified)
  end

  # Three points stored, `counted` of them by the notes' own counters.
  defp account(counted) do
    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    note = insert_note!(user, insert(:vault, user: user), %{path: "a.md", title: "a"})

    Repo.query!("UPDATE note_index_state SET points = $2 WHERE note_id = $1", [
      Ecto.UUID.dump!(note.id),
      counted
    ])

    %{id: user.id, points: for(_ <- 1..3, do: Ecto.UUID.generate())}
  end

  # Every point of the account the filter names, but those another filter asks for.
  defp hits(query, accounts) do
    {_, account} = Enum.find(accounts, fn {_, a} -> mine?(query, a) end)
    only = Enum.find_value(query["filter"]["must"], & &1["has_id"]) || account.points
    for id <- account.points, id in only, do: {id, 0.9}
  end

  defp mine?(query, account),
    do: inspect(query["filter"]) =~ String.replace(account.id, "-", "")

  defp run(opts \\ []) do
    [pause_ms: 0, now: @now, per_size: 3, per_account: 3]
    |> Keyword.merge(opts)
    |> CheckDense4.run()
  end

  defp row, do: Cursor.get("dense4_check")

  defp queries(acc \\ []) do
    receive do
      {:store, "POST", @query, body} -> queries([body | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp compares(ref, acc \\ []) do
    receive do
      {@done, ^ref, %{count: 1}, meta} -> compares(ref, [meta | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Calls `fun` in the test process after its `n`th compare.
  defp after_compare(n, fun) do
    seen = :counters.new(1, [])
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      @done,
      fn _, _, _, _ ->
        :counters.add(seen, 1, 1)
        if :counters.get(seen, 1) == n, do: fun.()
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  test "off, the default: no request and no row", ctx do
    ServiceConfig.put_override(:dense4_check, false)
    assert :ok = run()
    assert queries() == []
    assert row() == nil
    assert compares(ctx.ref) == []
  end

  test "compares stored points of the accounts with 5,000 points and more", ctx do
    test_pid = self()

    Mox.stub(Engram.MockEmbedder, :embed_texts, fn _, _ ->
      send(test_pid, :embedded)
      {:error, :never}
    end)

    log = capture_log(fn -> assert :ok = run() end)

    done = compares(ctx.ref)
    assert Enum.all?(done, &(&1.outcome == :ok and &1.source == :check))

    assert Enum.frequencies_by(done, &{&1.size, &1.reference}) ==
             %{{:under_25k, :exact} => 3, {:under_100k, :union} => 3}

    # Every read is for one user's points, never the small account's.
    sent = queries()
    assert Enum.all?(sent, &(mine?(&1, ctx.middle) or mine?(&1, ctx.large)))
    refute Enum.any?(sent, &mine?(&1, ctx.small))
    refute_received :embedded

    # A compare leaves out the very point it asks with.
    points = ctx.middle.points ++ ctx.large.points

    for q <- sent, q["query"] != %{"sample" => "random"} do
      assert [%{"has_id" => [id]}] = q["filter"]["must_not"]
      assert id in points
    end

    assert log =~ "4-bit check started: accounts under_100k=1 under_25k=1"

    assert log =~
             "4-bit check ended (completed): compares under_100k=3 under_25k=3, " <>
               "failed 0, accounts under_100k=1 under_25k=1"

    for id <- [ctx.middle.id, ctx.large.id | points], do: refute(log =~ id)
  end

  test "a finished run keeps no user id, and does not run again until the flag was off", ctx do
    assert :ok = run()
    assert row()["state"] == "done"
    refute inspect(row()) =~ ctx.large.id
    _ = queries()

    # As after a deploy or a restart.
    assert :ok = run()
    assert queries() == []

    ServiceConfig.put_override(:dense4_check, false)
    assert capture_log(fn -> assert :ok = run() end) =~ "4-bit check armed again"
    assert row() == nil
    ServiceConfig.put_override(:dense4_check, true)
    assert :ok = run()
    assert queries() != []
  end

  test "the flag going off stops it before its next compare", ctx do
    after_compare(2, fn -> ServiceConfig.put_override(:dense4_check, false) end)
    log = capture_log(fn -> assert :ok = run() end)

    assert length(compares(ctx.ref)) == 2
    assert row() == nil
    assert log =~ "4-bit check ended (flag_off)"
  end

  describe "the caps" do
    test "per account and per size", ctx do
      assert :ok = run(per_account: 2)
      assert length(compares(ctx.ref)) == 4

      Cursor.reset("dense4_check")
      assert :ok = run(per_size: 1)
      assert length(compares(ctx.ref)) == 2
    end

    test "three hours after its start it ends, however far it is", ctx do
      after_compare(1, fn -> fill("filling") end)
      assert {:snooze, 60} = run()
      fill("verified")

      assert length(compares(ctx.ref)) == 1
      log = capture_log(fn -> assert :ok = run(now: @now + @hours_3) end)
      assert compares(ctx.ref) == []
      assert log =~ "4-bit check ended (time_box)"
      assert row()["state"] == "done"
    end
  end

  describe "it gives way" do
    # A web node that says whether it has a search slot to spare.
    defp peer(answers) do
      [
        peers: [
          peers: fn -> [:"engram@10.0.0.9"] end,
          multicall: fn [_peer] -> [answers.()] end
        ]
      ]
    end

    test "to live searches on another node, and goes on where it was", ctx do
      asked = :counters.new(1, [])

      busy_third = fn ->
        :counters.add(asked, 1, 1)
        {:ok, if(:counters.get(asked, 1) == 3, do: 0, else: 1)}
      end

      assert {:snooze, 60} = run(peer(busy_third))
      assert length(compares(ctx.ref)) == 2
      started = row()

      # The next hop, on any node, from the row alone.
      log = capture_log(fn -> assert :ok = run(peer(busy_third)) end)
      assert length(compares(ctx.ref)) == 4
      assert row()["run_id"] == started["run_id"]
      refute log =~ "4-bit check started"
    end

    test "while a node does not answer", ctx do
      down = fn -> {:error, {:erpc, :timeout}} end
      assert {:snooze, 60} = run(peer(down))
      assert compares(ctx.ref) == []
      assert queries() == []
    end

    test "while Qdrant is behind", ctx do
      Store.set(ctx.store, %{status: "yellow"})
      assert {:snooze, 60} = run()
      assert queries() == []
    end

    test "with no search slot to spare here, and counts nothing", ctx do
      config = [limit: 1, per_user: 1, max_waiting: 8, max_waiting_per_user: 8, name: nil]

      gate =
        start_supervised!(%{id: make_ref(), start: {Engram.Search.Gate, :start_link, [config]}})

      ServiceConfig.put_override(:search_gate, gate: gate)
      assert Engram.Search.Gate.spare() == 0
      assert {:snooze, 10} = run()
      assert queries() == []
      assert row()["done"] == %{"under_100k" => 0, "under_25k" => 0}
      assert compares(ctx.ref) == []
    end

    test "for a minute after a failed compare, which counts", ctx do
      before = Store.get(ctx.store).hits

      Store.set(ctx.store, %{
        hits: fn q -> if q["using"] == "dense4_512", do: :down, else: before.(q) end
      })

      assert {:snooze, 60} = run()
      assert [%{outcome: :error, failed: :dense4}] = compares(ctx.ref)
      assert %{"failed" => 1} = row()
    end
  end

  test "an account whose points are gone is left out", ctx do
    for id <- ctx.large.points, do: Store.delete_point(ctx.store, id)
    assert :ok = run()
    assert Enum.map(compares(ctx.ref), & &1.size) == List.duplicate(:under_25k, 3)
  end

  test "an account whose points cannot be read is left out after three tries", ctx do
    Store.set(ctx.store, %{fail: {"POST", @query}})

    log =
      capture_log(fn ->
        for _ <- 1..6, do: assert({:snooze, 60} = run())
        assert :ok = run()
      end)

    assert log =~ "4-bit check could not read a point"
    assert compares(ctx.ref) == []
  end

  test "failed reads with good compares between them leave no account out", ctx do
    asked = :counters.new(1, [])

    # Asked before every compare: each other one cannot read its point.
    each_other = fn ->
      :counters.add(asked, 1, 1)
      down? = rem(:counters.get(asked, 1), 2) == 1
      Store.set(ctx.store, %{fail: if(down?, do: {"POST", @query})})
      {:ok, 1}
    end

    opts = [per_size: 6, per_account: 6] ++ peer(each_other)

    capture_log(fn ->
      ends = Stream.repeatedly(fn -> run(opts) end) |> Enum.take_while(&(&1 != :ok))
      assert ends == List.duplicate({:snooze, 60}, 12)
    end)

    assert length(compares(ctx.ref)) == 12
  end

  test "it waits, armed, while the two vectors cannot be compared" do
    fill("filling")
    assert capture_log(fn -> assert :ok = run() end) =~ "cannot be compared yet"
    assert row() == nil
    assert queries() == []
  end

  test "a node that has not loaded its flags forgets nothing", ctx do
    assert :ok = run()
    done = row()
    ServiceConfig.put_override(:dense4_check, false)
    use_source({:file, "/nonexistent"})

    assert :ok = run()
    assert :ok = CheckDense4.tick()
    assert row() == done
    refute_enqueued(worker: CheckDense4)
    assert length(compares(ctx.ref)) == 6
  end

  describe "tick/0" do
    test "queues one job while a run is due, none once it is done" do
      assert :ok = CheckDense4.tick()
      assert :ok = CheckDense4.tick()
      assert [_one] = all_enqueued(worker: CheckDense4)

      assert :ok = run()
      Repo.delete_all(Oban.Job)
      assert :ok = CheckDense4.tick()
      refute_enqueued(worker: CheckDense4)

      # Off, with a run to forget; then off with nothing to do.
      ServiceConfig.put_override(:dense4_check, false)
      assert :ok = CheckDense4.tick()
      assert_enqueued(worker: CheckDense4)
      assert :ok = run()
      Repo.delete_all(Oban.Job)
      assert :ok = CheckDense4.tick()
      refute_enqueued(worker: CheckDense4)
    end

    test "comes with the fill's hourly job" do
      assert :ok = perform_job(FillDense4, %{})
      assert_enqueued(worker: CheckDense4)
    end
  end
end
