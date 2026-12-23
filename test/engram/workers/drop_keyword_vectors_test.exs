defmodule Engram.Workers.DropKeywordVectorsTest do
  @moduledoc """
  The one-off, irreversible drop of the stored keyword vectors, started by the
  flags file only. async: false: the flags live in node-wide :persistent_term.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.ServiceFlagsHelpers
  import ExUnit.CaptureLog

  alias Engram.KeywordStore.DropOrder
  alias Engram.Maintenance.Cursor
  alias Engram.ServiceConfig
  alias Engram.Workers.DropKeywordVectors, as: Drop
  alias Engram.Workers.ReconcileKeywordIndex

  @cursor "keyword_vector_drop"
  @col "engram_notes"
  @path "/collections/#{@col}/vectors/keyword"
  @peer :"engram@10.0.0.9"

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    test_pid = self()

    {:ok, server} =
      Agent.start_link(fn ->
        %{vector?: true, delete: 200, status: "green", epoch: "e1", rebuilding: false}
      end)

    Bypass.stub(bypass, :any, :any, fn conn ->
      state = Agent.get(server, & &1)

      {status, reply} =
        case {conn.method, conn.request_path} do
          {"GET", "/"} ->
            {200, %{version: "1.19.2"}}

          # kwsearch, at the epoch `walk/1`'s walk finished.
          {"GET", "/cursor"} ->
            {200, %{xid: "1", seq: 1, epoch: state.epoch, rebuilding: state.rebuilding}}

          {"GET", "/collections/" <> _} ->
            {200, %{result: collection(state)}}

          {"DELETE", @path} ->
            send(test_pid, {:deleted, Cursor.get(@cursor)["state"]})
            if state.delete == 200, do: Agent.update(server, &%{&1 | vector?: false})
            {state.delete, %{result: true}}
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(reply))
    end)

    ServiceConfig.put_override(:keyword_feed, true)

    ServiceConfig.put_override(:kwsearch,
      url: "http://localhost:#{bypass.port}",
      allow_http: true,
      token_keys: ["test-token-key-0123456789abcdef01234567"]
    )

    ServiceConfig.put_override(:keyword_read, :tantivy)
    ServiceConfig.put_override(:keyword_sparse_write, false)
    Cursor.reset(@cursor)
    walk(%{})

    level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Logger.configure(level: level)
      Engram.Cache.clear_local(:qdrant_keyword_vector)
    end)

    %{server: server, now: DateTime.utc_now(:second)}
  end

  defp collection(state) do
    sparse = if state.vector?, do: %{keyword: %{modifier: "idf"}}, else: %{}

    %{
      config: %{params: %{sparse_vectors: sparse}, optimizer_config: %{}},
      status: state.status,
      optimizer_status: "ok",
      points_count: 42
    }
  end

  defp walk(fields) do
    clean = %{
      "target" => "e1:1",
      "mode" => "diff",
      "done_at" => System.system_time(:second),
      "skipped" => 0,
      "repeats" => 0
    }

    Cursor.put("keyword_reconcile", Map.merge(clean, fields))
  end

  defp order(fields \\ %{}) do
    at = DateTime.utc_now(:second) |> DateTime.add(-3600) |> DateTime.to_iso8601()
    Map.merge(%{"collection" => @col, "backup" => "manual-1", "backup_at" => at}, fields)
  end

  defp both(order \\ order()),
    do: %{
      "keyword_vector_drop" => order,
      "keyword_vector_drop_confirm" => "no-undo:" <> order["collection"]
    }

  defp state, do: Cursor.get(@cursor)["state"]
  defp later(ctx, minutes \\ 30), do: DateTime.add(ctx.now, minutes * 60)

  defp run(now, opts \\ []) do
    capture_log(fn -> assert :ok = Drop.run([now: now] ++ opts) end)
  end

  defp refute_deleted, do: refute_received({:deleted, _})

  test "both flags: armed first, dropped 30 minutes later, then never again", ctx do
    path = start_flags(both())

    assert run(ctx.now) =~ "keyword vector drop armed"
    assert state() == "armed"
    for minutes <- [10, 20, 29], do: assert(run(later(ctx, minutes)) == "")
    refute_deleted()

    log = run(later(ctx))
    assert log =~ "deleting the stored keyword vectors, no undo"
    assert log =~ "keyword vector drop done"
    # Recorded before the request left, so a crash after it cannot repeat it.
    assert_received {:deleted, "called"}
    assert state() == "done"

    # The vector is back (an undo), and the flags are still there, or changed.
    Agent.update(ctx.server, &%{&1 | vector?: true})
    run(later(ctx, 60))
    write_flags(path, both(order(%{"backup" => "manual-2"})))
    run(later(ctx, 70))
    run(later(ctx, 110))
    refute_deleted()
  end

  test "does nothing without flags, with one of them, or with flags not loaded", ctx do
    use_source({:file, "/nonexistent.json"})
    assert run(ctx.now) == ""

    path = start_flags(%{})

    for doc <- [
          %{},
          Map.take(both(), ["keyword_vector_drop"]),
          Map.take(both(), ["keyword_vector_drop_confirm"]),
          %{both() | "keyword_vector_drop_confirm" => "no-undo:obsidian_notes"}
        ] do
      write_flags(path, doc)
      run(ctx.now)
      run(later(ctx))
      assert state() == nil
    end

    refute_deleted()
  end

  test "an env value or DB row cannot order it, and it is no DB key" do
    ServiceConfig.put_override(:keyword_vector_drop, order())
    ServiceConfig.put_override(:keyword_vector_drop_confirm, "no-undo:#{@col}")
    assert :ok = perform_job(Drop, %{})
    assert state() == nil

    assert {:error, :managed_by_flags} =
             ServiceConfig.override(:keyword_vector_drop, order(), by: "t")
  end

  test "the job queues its own next look only while armed" do
    path = start_flags(%{})
    assert :ok = perform_job(Drop, %{})
    refute_enqueued(worker: Drop)

    write_flags(path, both())
    capture_log(fn -> assert :ok = perform_job(Drop, %{}) end)
    assert state() == "armed"
    assert [%{scheduled_at: at}] = all_enqueued(worker: Drop)
    assert DateTime.diff(at, DateTime.utc_now()) in 590..600
  end

  test "a malformed value never becomes a flag" do
    capture_log(fn ->
      path = start_flags(%{})

      for bad <- [
            true,
            @col,
            Map.delete(order(), "backup"),
            Map.put(order(), "extra", 1),
            order(%{"backup" => ""}),
            order(%{"backup_at" => "yesterday"}),
            order(%{"collection" => "a/b"})
          ] do
        write_flags(path, %{"keyword_vector_drop" => bad})
        assert Engram.ServiceConfig.Flags.fetch(:keyword_vector_drop) == :error
      end

      write_flags(path, %{"keyword_vector_drop_confirm" => true})
      assert Engram.ServiceConfig.Flags.fetch(:keyword_vector_drop_confirm) == :error
    end)
  end

  test "removing either flag during the wait cancels it", ctx do
    path = start_flags(both())

    for key <- Map.keys(both()) do
      write_flags(path, both())
      run(ctx.now)
      assert state() == "armed"

      write_flags(path, Map.delete(both(), key))
      assert run(later(ctx)) =~ "cancelled"
      assert state() == nil
    end

    refute_deleted()
  end

  # A bad value of another key keeps the old one (`Flags`). Here the old one
  # is a delete with no undo, so an edit that breaks it must cancel.
  test "a value broken during the wait cancels it, like a removed one", ctx do
    path = start_flags(both())

    for key <- Map.keys(both()), bad <- [false, nil, "cancel"] do
      write_flags(path, both())
      run(ctx.now)
      assert state() == "armed"

      capture_log(fn -> write_flags(path, Map.put(both(), key, bad)) end)
      assert run(later(ctx)) =~ "cancelled"
      assert state() == nil
    end

    refute_deleted()
  end

  # The node's own copy is up to a minute old, and older while its source is
  # unreachable (it keeps the last good flags).
  test "a cancel this node has not polled yet stops the request", ctx do
    path = start_flags(both())
    run(ctx.now)
    File.write!(path, "{}")
    assert run(later(ctx)) =~ "refused"
    refute_deleted()
    assert state() == nil
  end

  test "a flags source it cannot read stops the request", ctx do
    path = start_flags(both())
    run(ctx.now)
    File.rm!(path)
    assert run(later(ctx)) =~ "refused"
    refute_deleted()
    assert state() == nil
  end

  # The last look is after every check, with the request next.
  test "a flag removed while the checks run stops the request", ctx do
    path = start_flags(both())
    run(ctx.now)

    # Asked for its peers' state, the last check before the store's own.
    multicall = fn [@peer] ->
      capture_log(fn -> write_flags(path, %{}) end)
      [{:ok, 1}]
    end

    log = run(later(ctx), peers: fn -> [@peer] end, multicall: multicall)
    assert log =~ "refused"
    assert state() == nil
    refute_deleted()
  end

  # A rollback that leaves the drop flags in place: until this node polls it,
  # every check still answers for the old store.
  describe "a store flag changed at the source" do
    @store_flags %{
      "keyword_read" => "tantivy",
      "keyword_sparse_write" => false,
      "kwsearch_read_gen" => 1
    }

    setup ctx do
      doc = Map.merge(both(), @store_flags)
      path = start_flags(doc)
      run(ctx.now)
      assert state() == "armed"
      %{path: path, doc: doc}
    end

    for {key, value} <- [
          {"keyword_read", "sparse"},
          {"keyword_sparse_write", true},
          {"kwsearch_read_gen", 2}
        ] do
      test "#{key}, not polled yet, stops the request", ctx do
        File.write!(ctx.path, Jason.encode!(%{ctx.doc | unquote(key) => unquote(value)}))
        assert run(later(ctx)) =~ "refused"
        refute_deleted()
        assert state() == nil
      end
    end

    for {key, value} <- [
          {"keyword_read", "Sparse"},
          {"keyword_sparse_write", "true"},
          {"kwsearch_read_gen", 9}
        ] do
      test "#{key}, with an invalid value, stops the request", ctx do
        File.write!(ctx.path, Jason.encode!(%{ctx.doc | unquote(key) => unquote(value)}))
        assert run(later(ctx)) =~ "refused"
        refute_deleted()
        assert state() == nil
      end
    end

    test "and polled while the checks run stops the request", ctx do
      multicall = fn [@peer] ->
        write_flags(ctx.path, %{ctx.doc | "keyword_read" => "sparse"})
        [{:ok, 1}]
      end

      assert run(later(ctx), peers: fn -> [@peer] end, multicall: multicall) =~ "refused"
      refute_deleted()
      assert state() == nil
    end

    test "is what refuses: the same flags let the request through", ctx do
      run(later(ctx))
      assert_received {:deleted, "called"}
      assert state() == "done"
    end
  end

  describe "refuses, and starts the wait over" do
    setup ctx do
      start_flags(both())
      run(ctx.now)
      assert state() == "armed"
      :ok
    end

    test "while any node uses the vectors, just booted, or does not answer", ctx do
      for answer <- [{:ok, 0}, {:error, {:exception, :undef, []}}, {:error, {:erpc, :timeout}}] do
        run(ctx.now)
        opts = [peers: fn -> [@peer] end, multicall: fn [@peer] -> [answer] end]
        log = run(later(ctx), opts)
        assert log =~ "refused"
        # A node name holds a private address.
        refute log =~ "10.0.0.9"
        assert state() == nil
      end

      refute_deleted()
    end

    test "while this node booted a moment ago", ctx do
      ServiceConfig.put_override(:keyword_drop_quiet_ms, 10 ** 12)
      assert run(later(ctx)) =~ "refused"
      assert state() == nil
      refute_deleted()
    end

    test "while this node writes or reads them", ctx do
      ServiceConfig.put_override(:keyword_sparse_write, true)
      assert run(later(ctx)) =~ "refused"
      assert state() == nil
      refute_deleted()
    end

    test "after a repair walk that repaired, skipped, is running, old or missing", ctx do
      old = DateTime.to_unix(ctx.now) - 27 * 3600

      for bad <- [
            %{"repaired" => 1},
            %{"skipped" => 1},
            # The walk before this one still repaired something.
            %{"repeats" => 1},
            %{"done_at" => nil},
            %{"done_at" => old},
            %{"mode" => "full"}
          ] do
        walk(%{})
        run(ctx.now)
        assert state() == "armed"
        walk(bad)
        assert run(later(ctx)) =~ "refused"
        assert state() == nil, inspect(bad)
      end

      refute_deleted()
    end
  end

  # The real walks, from the row a release without this job left: a repair, its
  # clean repeat an hour later, then the daily walk.
  test "the clean repeat of a repairing walk is not enough, the next daily walk is", ctx do
    start_flags(both())
    epoch = %{id: "e1", rebuilding: false}
    repaired_at = DateTime.to_unix(ctx.now) - 25 * 3600
    walk(%{"done_at" => repaired_at, "repaired" => 192})

    assert ReconcileKeywordIndex.run(epoch, repaired_at + 3600) == :done
    assert %{"repeats" => 1} = Cursor.get("keyword_reconcile")
    assert run(ctx.now) =~ "refused"
    assert state() == nil

    assert ReconcileKeywordIndex.run(epoch, repaired_at + 25 * 3600) == :done
    assert run(ctx.now) =~ "armed"
    assert state() == "armed"
  end

  # kwsearch lost its index after the walk: the stored vectors are the only
  # keyword data left until the reload ends.
  test "refuses while kwsearch serves another index than the walk checked", ctx do
    start_flags(both())

    for now <- [%{rebuilding: true}, %{epoch: "e2"}] do
      Agent.update(ctx.server, &Map.merge(&1, %{epoch: "e1", rebuilding: false}))
      run(ctx.now)
      assert state() == "armed"
      Agent.update(ctx.server, &Map.merge(&1, now))
      assert run(later(ctx)) =~ "refused"
      assert state() == nil
    end

    refute_deleted()
  end

  test "refuses another collection and a stale or future backup", ctx do
    path = start_flags(%{})
    ago = &(ctx.now |> DateTime.add(&1) |> DateTime.to_iso8601())

    for bad <- [
          order(%{"collection" => "obsidian_notes"}),
          order(%{"backup_at" => ago.(-25 * 3600)}),
          order(%{"backup_at" => ago.(3600)})
        ] do
      write_flags(path, both(bad))
      assert run(ctx.now) =~ "refused"
      assert state() == nil
    end

    refute_deleted()
  end

  test "a busy collection keeps its place and is dropped once idle", ctx do
    start_flags(both())
    run(ctx.now)
    Agent.update(ctx.server, &%{&1 | status: "yellow"})
    assert run(later(ctx)) =~ "refused"
    assert state() == "armed"
    refute_deleted()

    Agent.update(ctx.server, &%{&1 | status: "green"})
    run(later(ctx, 40))
    assert_received {:deleted, "called"}
    assert state() == "done"
  end

  describe "a request whose end nobody recorded" do
    defp called(ctx) do
      order = order()
      path = start_flags(both(order))

      Cursor.put(@cursor, %{
        "state" => "called",
        "order" => order,
        "at" => DateTime.to_unix(ctx.now)
      })

      path
    end

    test "is done when the vector is gone, also with the flags removed", ctx do
      path = called(ctx)
      write_flags(path, %{})
      Agent.update(ctx.server, &%{&1 | vector?: false})
      assert run(later(ctx)) =~ "done"
      assert state() == "done"
    end

    test "is never sent again under the same order", ctx do
      called(ctx)

      for minutes <- [10, 30, 60],
          do: assert(run(later(ctx, minutes)) =~ "still there")

      assert state() == "called"
      refute_deleted()
    end

    test "starts over, with a full wait, under a new order", ctx do
      path = called(ctx)
      write_flags(path, both(order(%{"backup" => "manual-2"})))
      run(later(ctx))
      assert state() == nil
      run(later(ctx, 40))
      assert state() == "armed"
      refute_deleted()
    end

    test "a failed request is left for the next run to read", ctx do
      start_flags(both())
      run(ctx.now)
      Agent.update(ctx.server, &%{&1 | delete: 500})
      assert run(later(ctx)) =~ "request failed"
      assert_received {:deleted, "called"}
      assert state() == "called"
      run(later(ctx, 40))
      refute_deleted()
    end
  end

  test "two nodes at once: the row lets one through", ctx do
    start_flags(both())
    run(ctx.now)
    armed = Cursor.get(@cursor)

    # The other node moves the row while this one runs its checks.
    multicall = fn [@peer] ->
      true = Cursor.swap(@cursor, armed, Map.put(armed, "state", "called"))
      [{:ok, 1}]
    end

    run(later(ctx), peers: fn -> [@peer] end, multicall: multicall)
    refute_deleted()
    assert state() == "called"
  end

  test "the confirmation names the ordered collection" do
    {:ok, order} = DropOrder.parse(order())
    assert DropOrder.confirms?("no-undo:#{@col}", order)
    refute DropOrder.confirms?(@col, order)
    refute DropOrder.confirms?("no-undo:other", order)
  end
end
