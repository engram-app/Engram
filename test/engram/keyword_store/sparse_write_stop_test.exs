defmodule Engram.KeywordStore.SparseWriteStopTest do
  @moduledoc """
  `keyword_sparse_write: false`: once kwsearch serves keyword reads, no path
  writes a keyword vector to Qdrant any more, the feed keeps every write, and
  flipping the setting either way never re-embeds a note. Then the drop of
  the stored vectors, and what the app does when they are gone
  (docs/context/qdrant-keyword-vector-drop.md).
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.ServiceFlagsHelpers
  import Mox

  alias Engram.Crypto
  alias Engram.DataMigrations
  alias Engram.DataMigrations.IndexVersions
  alias Engram.Indexing
  alias Engram.KeywordStore
  alias Engram.KeywordStore.Tantivy.Feed
  alias Engram.Maintenance.Cursor
  alias Engram.Notes
  alias Engram.Parsers.Markdown
  alias Engram.Rebuild
  alias Engram.ServiceConfig
  alias Engram.ServiceConfig.Flags
  alias Engram.Vector.Qdrant
  alias Engram.Workers.EmbedNote
  alias Engram.Workers.RebuildStaleNote
  alias Engram.Workers.ReconcileEmbeddings
  alias Engram.Workers.RefreshKeywordVectors

  setup :set_mox_global
  setup :verify_on_exit!

  @content "# Plan\n\nRunning containers in production.\n\n## Notes\n\nDeploying daily."
  @upsert_op Feed.ops().upsert

  setup tags do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    test_pid = self()

    # `collection_info` answers whatever the test stores here; nil is the
    # unreadable shape every other request gets. Not linked: a background
    # check (`Qdrant.keyword_vector?/1`) may still ask it when the test process
    # is gone, so it stops only once the test's tasks have ended.
    {:ok, info} = Agent.start(fn -> nil end)

    on_exit(fn ->
      await_tasks(test_pid)
      Agent.stop(info)
      Engram.Cache.clear_local(:qdrant_keyword_vector)
    end)

    Bypass.stub(bypass, :any, :any, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 50_000_000)
      send(test_pid, {:qdrant, conn.method, conn.request_path, body})

      reply =
        case {conn.method, conn.request_path, Agent.get(info, & &1)} do
          {"GET", "/collections/engram_notes", %{} = result} -> %{result: result}
          {"GET", "/", _} -> %{version: "1.19.2"}
          _ -> %{result: true, status: "ok"}
        end

      # Creating the collection: it exists, as on every boot but the first.
      exists? = {conn.method, conn.request_path} == {"PUT", "/collections/engram_notes"}

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(if(exists?, do: 409, else: 200), Jason.encode!(reply))
    end)

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      send(test_pid, {:embedded, length(texts)})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    Engram.KeywordStoreRecorder.install()
    ServiceConfig.put_override(:keyword_feed, true)
    ServiceConfig.put_override(:keyword_read, :tantivy)

    # `:stop_by_flag`: a flags file says so instead, and before it loads, nothing does.
    if !tags[:stop_by_flag], do: ServiceConfig.put_override(:keyword_sparse_write, false)

    %{user: user, vault: vault, info: info, bypass: bypass}
  end

  defp write(ctx, content, path \\ "plan.md") do
    {:ok, note} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{"path" => path, "content" => content, "mtime" => 1.0},
        actor: "api"
      )

    {:ok, note} = Crypto.maybe_decrypt_note_fields(note, ctx.user)
    note
  end

  defp index(ctx, note, opts \\ []),
    do: Indexing.index_note_with_usage(note, ctx.vault, ctx.user, opts)

  # Every point sent to Qdrant since the last call, and the vector-only
  # rewrites (`PUT /points/vectors`) as their own list.
  defp sent(acc \\ {[], []}) do
    {points, rewrites} = acc

    receive do
      {:qdrant, "PUT", path, body} ->
        cond do
          String.ends_with?(path, "/points") ->
            sent({points ++ Jason.decode!(body)["points"], rewrites})

          String.ends_with?(path, "/points/vectors") ->
            sent({points, rewrites ++ Jason.decode!(body)["points"]})

          true ->
            sent(acc)
        end

      {:qdrant, _, _, _} ->
        sent(acc)
    after
      0 -> acc
    end
  end

  defp embeds(n \\ 0) do
    receive do
      {:embedded, m} -> embeds(n + m)
    after
      0 -> n
    end
  end

  defp stored_point_ids(note) do
    Repo.query!("SELECT point_id::text FROM chunk_points WHERE note_id = $1", [
      Ecto.UUID.dump!(note.id)
    ]).rows
    |> List.flatten()
    |> Enum.sort()
  end

  defp fed_point_ids(note) do
    Repo.query!(
      "SELECT DISTINCT point_id::text FROM keyword_feed WHERE note_id = $1 AND op = $2",
      [Ecto.UUID.dump!(note.id), @upsert_op]
    ).rows
    |> List.flatten()
    |> Enum.sort()
  end

  defp clear_feed, do: Repo.query!("DELETE FROM keyword_feed")

  # The refresh runs only against a healthy, caught-up collection
  # (`Rebuild.qdrant_pace/1`).
  defp refresh(ctx, note) do
    Engram.QdrantStub.stub_healthy(ctx.bypass)
    perform_job(RefreshKeywordVectors, %{note_id: note.id, user_id: ctx.user.id})
  end

  defp collection(ctx, sparse_vectors, optimizer \\ %{}) do
    Agent.update(ctx.info, fn _ ->
      %{
        config: %{
          params: %{vectors: %{dense: %{size: 3}}, sparse_vectors: sparse_vectors},
          optimizer_config: optimizer
        },
        payload_schema: %{},
        status: "green",
        optimizer_status: "ok"
      }
    end)
  end

  # The probe is off suite-wide (config/test.exs) so other Bypass suites see
  # no extra GET.
  defp probe_on do
    ServiceConfig.put_override(:qdrant_keyword_probe, true)
    Engram.Cache.clear_local(:qdrant_keyword_vector)
  end

  # Waits for the supervised tasks `test_pid` started, the background check
  # among them. Production never waits for that one, by design.
  defp await_tasks(test_pid) do
    for pid <- Task.Supervisor.children(Engram.TaskSupervisor), started_by?(pid, test_pid) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    end
  end

  # A task that has not noted its callers yet counts too.
  defp started_by?(pid, test_pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} ->
        {_, callers} = List.keyfind(dict, :"$callers", 0, {:"$callers", [test_pid]})
        test_pid in callers

      nil ->
        false
    end
  end

  # A node's boot check: the read of the collection that nothing waits for.
  defp boot, do: Qdrant.ensure_collection(Qdrant.collection_name(), 3)

  defp target, do: elem(Rebuild.target_versions(), 1)

  defp stamp(note) do
    sql = "SELECT keyword_version FROM notes WHERE id = $1"
    [[version]] = Repo.query!(sql, [Ecto.UUID.dump!(note.id)]).rows
    version
  end

  defp embed(ctx, note),
    do: perform_job(EmbedNote, %{"note_id" => note.id, "user_id" => ctx.user.id})

  # The notes one plain reconcile run queues for a keyword refresh.
  defp swept do
    assert :ok = perform_job(ReconcileEmbeddings, %{})
    for job <- all_enqueued(worker: RefreshKeywordVectors), do: job.args["note_id"]
  end

  describe "writers" do
    test "an index pass writes the dense vector only; the feed gets every chunk", ctx do
      note = write(ctx, @content)
      assert {:ok, count, _bytes, true} = index(ctx, note)
      assert count > 0

      {points, []} = sent()
      assert length(points) == count
      assert Enum.all?(points, &(Map.keys(&1["vector"]) == ["dense"]))
      refute_received {:keyword_store, :index, _}

      assert stored_point_ids(note) == points |> Enum.map(& &1["id"]) |> Enum.sort()
      assert fed_point_ids(note) == stored_point_ids(note)
    end

    test "an edit writes no keyword vector either", ctx do
      {:ok, _, _, _} = index(ctx, write(ctx, @content))
      _ = sent()

      note = write(ctx, @content <> "\n\n## More\n\nRollback steps.")
      assert {:ok, _, _, _} = index(ctx, note)

      {[_ | _] = points, []} = sent()
      refute Enum.any?(points, &Map.has_key?(&1["vector"], "keyword"))
      assert Enum.all?(points, &(&1["id"] in fed_point_ids(note)))
    end

    # A row without a checksum may have been covered with other text, so its
    # kept point is fed again (`Indexing`, Engram#3157): to kwsearch alone.
    test "kept points fed again reach kwsearch only and leave the stamp alone", ctx do
      pad = String.duplicate("filler words here ", 40)
      content = Enum.map_join(~w(Alpha Beta Gamma), "\n\n", &"## #{&1}\n\n#{&1} #{pad}")

      [old, current] =
        for path <- ["old.md", "current.md"] do
          note = write(ctx, content, path)
          assert :ok = embed(ctx, note)
          note
        end

      Repo.query!("UPDATE chunk_points SET slice_sum = NULL WHERE note_id = $1", [
        Ecto.UUID.dump!(old.id)
      ])

      clear_feed()

      [{old_sent, old_kept}, {_sent, current_kept}] =
        for {note, path} <- [{old, "old.md"}, {current, "current.md"}] do
          before = stored_point_ids(note)
          _ = sent()
          write(ctx, content <> "\n\n## Delta\n\nDelta #{pad}", path)
          assert :ok = embed(ctx, note)
          {points, []} = sent()
          assert Enum.all?(points, &(Map.keys(&1["vector"]) == ["dense"]))
          {Enum.map(points, & &1["id"]), Enum.filter(before, &(&1 in stored_point_ids(note)))}
        end

      assert length(old_kept) == 3
      refute Enum.any?(old_kept, &(&1 in old_sent))
      assert fed_point_ids(old) == stored_point_ids(old)
      refute Enum.any?(current_kept, &(&1 in fed_point_ids(current)))
      refute_received {:keyword_store, :index, _}
      assert stamp(old) == stamp(current)
      assert stamp(old) < 0
    end

    # OrphanSweep re-indexes a note whose chunk rows name a point Qdrant does
    # not hold, so a keyword-only chunk keeps its point, with no vector.
    test "a keyword-only chunk still gets its point, with an empty vector map", ctx do
      note = write(ctx, @content)
      assert {:ok, count, 0, false} = index(ctx, note, dense: false)

      {points, []} = sent()
      assert length(points) == count
      assert Enum.all?(points, &(&1["vector"] == %{} and map_size(&1["payload"]) > 0))
      assert stored_point_ids(note) == points |> Enum.map(& &1["id"]) |> Enum.sort()
      assert fed_point_ids(note) == stored_point_ids(note)
    end

    test "a keyword refresh feeds kwsearch, sends Qdrant nothing and stamps the note", ctx do
      note = write(ctx, @content)
      {:ok, count, _, _} = index(ctx, note)
      _ = {sent(), embeds(), clear_feed()}

      assert :ok = refresh(ctx, note)

      assert sent() == {[], []}
      refute_received {:keyword_store, :upsert, _}
      assert length(fed_point_ids(note)) == count
      assert embeds() == 0

      # Stamped, for the feed only.
      assert stamp(note) == -target()
    end
  end

  describe "a note written during the stop" do
    # The version pass is closed, as in prod: nothing sweeps by itself.
    setup do
      :ok = DataMigrations.mark_done(IndexVersions.name(), IndexVersions.version())
    end

    test "is left alone while stopped, and refreshed by itself once writes are back", ctx do
      ServiceConfig.put_override(:keyword_sparse_write, true)
      before = write(ctx, @content, "before.md")
      :ok = embed(ctx, before)
      assert stamp(before) == target()

      ServiceConfig.put_override(:keyword_sparse_write, false)
      during = write(ctx, @content <> "\n\nDuring the stop.", "during.md")
      :ok = embed(ctx, during)
      assert stamp(during) == -target()

      # Even a fleet version check leaves it while stopped: no loop.
      {:ok, _} = ReconcileEmbeddings.version_check()
      assert swept() == []
      assert IndexVersions.run_pass() == :done

      ServiceConfig.put_override(:keyword_sparse_write, true)
      assert IndexVersions.run_pass() == :more
      _ = {sent(), embeds()}

      # The plain 3-hour run, with no operator step.
      assert swept() == [during.id]
      assert :ok = refresh(ctx, during)

      {[], [_ | _] = rewrites} = sent()
      assert Enum.all?(rewrites, &(Map.keys(&1["vector"]) == ["keyword"]))
      assert embeds() == 0
      assert stamp(during) == target()
      assert IndexVersions.run_pass() == :done
      assert Cursor.get("keyword:sparse_gap") == nil
    end

    # A restart during the stop: jobs run before the flags reader's first load,
    # so the boot sweep reads the default, "written".
    test "a boot sweep before the flags load keeps the marker, and the undo still heals", ctx do
      :ok = DataMigrations.mark_done(IndexVersions.name(), IndexVersions.version())
      skipped = write(ctx, @content)
      :ok = embed(ctx, skipped)
      assert stamp(skipped) == -target()
      marker = Cursor.get("keyword:sparse_gap")
      assert marker
      Repo.delete_all(Oban.Job)

      use_source({:file, "/nonexistent.json"})
      ServiceConfig.put_override(:keyword_sparse_write, true)
      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert Cursor.get("keyword:sparse_gap") == marker

      # The flags load (the stop), then the undo.
      ServiceConfig.put_override(:keyword_sparse_write, false)
      ExUnit.CaptureLog.capture_log(fn -> start_flags(%{}) end)
      Repo.delete_all(Oban.Job)
      ServiceConfig.put_override(:keyword_sparse_write, true)
      assert swept() == [skipped.id]
      assert :ok = refresh(ctx, skipped)
      assert IndexVersions.run_pass() == :done
    end

    # The same restart through the app's own boot child and a real flags file.
    # On staging the first load came 0.9 s after the sweep could start.
    @tag :stop_by_flag
    test "the node's boot sweep waits for the flags, and the undo still heals", ctx do
      ServiceConfig.put_override(:service_overrides_enabled, true)
      path = start_flags(%{"keyword_sparse_write" => false})
      skipped = write(ctx, @content)
      :ok = embed(ctx, skipped)
      assert stamp(skipped) == -target()
      marker = Cursor.get("keyword:sparse_gap")
      assert marker
      Repo.delete_all(Oban.Job)

      :ok = stop_supervised(Flags)
      :persistent_term.erase({Flags, :flags})
      assert KeywordStore.sparse_written?(), "HARNESS: the default is not the wrong answer"

      {Task, sweep} = Engram.Application.boot_sweep_child(queues: [maintenance: 2])
      booting = Task.async(sweep)
      assert Task.yield(booting, 1_000) == nil
      refute_enqueued(worker: ReconcileEmbeddings)

      # Another sweep, the cron's, on the node at that moment.
      assert :ok = perform_job(ReconcileEmbeddings, %{})
      assert Cursor.get("keyword:sparse_gap") == marker

      start_supervised!({Flags, {:file, path}})
      assert {:ok, _} = Task.yield(booting, 10_000)
      assert_enqueued(worker: ReconcileEmbeddings)
      assert_enqueued(worker: Engram.Workers.TrashPurge)
      refute KeywordStore.sparse_written?()
      assert swept() == []
      assert Cursor.get("keyword:sparse_gap") == marker

      Repo.delete_all(Oban.Job)
      write_flags(path, %{"keyword_sparse_write" => true})
      assert swept() == [skipped.id]
      assert :ok = refresh(ctx, skipped)
      assert stamp(skipped) == target()
      assert Cursor.get("keyword:sparse_gap") == nil
      assert IndexVersions.run_pass() == :done
    end

    # A sweep that ran just before such a restart left the note a cooldown and
    # no refresh. The check must not close before the cooldown ends.
    test "a note in a cooldown at the undo is refreshed by a later plain run", ctx do
      :ok = DataMigrations.mark_done(IndexVersions.name(), IndexVersions.version())
      note = write(ctx, @content)
      :ok = embed(ctx, note)
      Repo.delete_all(Oban.Job)
      cooldown = "UPDATE notes SET embed_retry_after = now() + $1::int * interval '1 minute'"
      Repo.query!(cooldown, [30])

      ServiceConfig.put_override(:keyword_sparse_write, true)
      assert swept() == []
      assert :ok = perform_job(ReconcileEmbeddings, %{"mode" => "reverify"})

      Repo.query!(cooldown, [-1])
      Repo.delete_all(Oban.Job)
      assert swept() == [note.id]
    end

    test "an edit after the stop does not vouch for the points it kept", ctx do
      note = write(ctx, @content)
      :ok = embed(ctx, note)

      ServiceConfig.put_override(:keyword_sparse_write, true)
      :ok = embed(ctx, write(ctx, @content <> "\n\n## More\n\nRollback steps."))
      assert stamp(note) == -target()
    end
  end

  # Both facts about one pass: cut at 2x (chunker 6) and not in the sparse
  # store (a negative keyword stamp). The heal must read the first to undo
  # the second: cut at the 1x sizes, the note would not match its points.
  describe "a 2x note written during the stop" do
    setup ctx do
      Repo.query!("DELETE FROM rebuild_ledger")
      Engram.Cache.clear_local(:rebuild)
      on_exit(fn -> Engram.Cache.clear_local(:rebuild) end)
      ServiceConfig.put_override(:chunk_2x, true)
      :ok = Rebuild.set_budget(1_000_000)
      ServiceConfig.put_override(:index_rebuild, "on")
      :ok = DataMigrations.mark_done(IndexVersions.name(), IndexVersions.version())

      sentences =
        for who <- ~w(gardener baker sailor teacher painter miller),
            verb <- ~w(repairs carries studies measures borrows),
            what <- ~w(ladder basket window journal lantern compass kettle),
            do: "The #{who} #{verb} an old #{what} before the long walk home."

      content = "# Plan\n\n" <> Enum.join(sentences, " ")
      note = write(ctx, content)
      :ok = embed(ctx, note)

      cut = &length(Markdown.parse(content, "plan.md", chunker: &1))
      assert length(stored_point_ids(note)) == cut.(6)
      assert cut.(6) < cut.(5), "HARNESS: both sizes cut this note alike"
      assert stamps(note) == {6, -target()}

      Repo.delete_all(Oban.Job)
      _ = {sent(), embeds()}
      %{note: note}
    end

    test "is refreshed once writes are back, as 2x and for free", %{note: note} = ctx do
      ServiceConfig.put_override(:keyword_sparse_write, true)
      assert IndexVersions.run_pass() == :more
      assert swept() == [note.id]
      # Behind in the sparse store only, not a 1x note the rebuild has to do.
      refute_enqueued(worker: RebuildStaleNote)
      refute_enqueued(worker: EmbedNote)

      assert :ok = refresh(ctx, note)
      assert_refreshed(note)
      assert IndexVersions.run_pass() == :done

      # Settled: indexing it again sends nothing.
      assert :ok = embed(ctx, note)
      assert sent() == {[], []}
      assert embeds() == 0
      assert stamps(note) == {6, target()}
    end

    test "is refreshed as 2x after chunk_2x went off too", %{note: note} = ctx do
      ServiceConfig.put_override(:chunk_2x, false)
      ServiceConfig.put_override(:keyword_sparse_write, true)

      assert :ok = refresh(ctx, note)
      assert_refreshed(note)
    end

    # Every point got its keyword vector, and none was paid for.
    defp assert_refreshed(note) do
      {[], rewrites} = sent()
      assert rewrites |> Enum.map(& &1["id"]) |> Enum.sort() == stored_point_ids(note)
      assert Enum.all?(rewrites, &(Map.keys(&1["vector"]) == ["keyword"]))
      assert embeds() == 0
      assert stamps(note) == {6, target()}
    end

    defp stamps(note) do
      sql = "SELECT chunker_version FROM notes WHERE id = $1"
      [[chunker]] = Repo.query!(sql, [Ecto.UUID.dump!(note.id)]).rows
      {chunker, stamp(note)}
    end
  end

  describe "flipping the setting" do
    test "never re-embeds or rewrites an indexed note, in either direction", ctx do
      ServiceConfig.put_override(:keyword_sparse_write, true)
      note = write(ctx, @content)
      {:ok, _, _, _} = index(ctx, note)
      {[_ | _] = points, []} = sent()
      assert Enum.all?(points, &Map.has_key?(&1["vector"], "keyword"))
      assert embeds() > 0

      for written? <- [false, true] do
        ServiceConfig.put_override(:keyword_sparse_write, written?)
        assert {:ok, _, 0, _} = index(ctx, note)
        assert sent() == {[], []}
        assert embeds() == 0
      end
    end

    test "writes resume when the setting is back on, and a refresh fills the gap", ctx do
      note = write(ctx, @content)
      {:ok, count, _, _} = index(ctx, note)
      _ = {sent(), embeds()}

      ServiceConfig.put_override(:keyword_sparse_write, true)

      assert :ok = refresh(ctx, note)

      {[], rewrites} = sent()
      assert length(rewrites) == count
      assert Enum.all?(rewrites, &(Map.keys(&1["vector"]) == ["keyword"]))
      assert embeds() == 0
    end
  end

  describe "the setting is ignored" do
    test "while searches read the sparse store", ctx do
      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.sparse_written?()

      {:ok, _, _, _} = index(ctx, write(ctx, @content))
      {[_ | _] = points, []} = sent()
      assert Enum.all?(points, &Map.has_key?(&1["vector"], "keyword"))
    end

    test "with the feed off (self-host), whatever keyword_read says", ctx do
      ServiceConfig.put_override(:keyword_feed, false)
      assert KeywordStore.sparse_written?()

      {:ok, _, _, _} = index(ctx, write(ctx, @content))
      {[_ | _] = points, []} = sent()
      assert Enum.all?(points, &Map.has_key?(&1["vector"], "keyword"))
    end
  end

  describe "a collection whose keyword vector is gone" do
    setup ctx do
      probe_on()
      collection(ctx, %{})
      boot()
    end

    # Qdrant answers 400 to a write or search that names a vector the
    # collection does not have: the revert PRs of the stop and of the read
    # switch would otherwise take indexing and search down.
    test "reads stay on kwsearch and writes stay stopped, whatever the flags say", ctx do
      ServiceConfig.put_override(:keyword_sparse_write, true)
      refute KeywordStore.sparse_written?()

      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.read() == :tantivy
      refute KeywordStore.sparse_written?()

      {:ok, _, _, _} = index(ctx, write(ctx, @content))
      {[_ | _] = points, []} = sent()
      refute Enum.any?(points, &Map.has_key?(&1["vector"], "keyword"))
    end

    test "with the vector back, both flags work again", ctx do
      collection(ctx, %{keyword: %{modifier: "idf"}})
      :ok = boot()
      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.read() == :sparse
      assert KeywordStore.sparse_written?()
    end

    test "the feed off is never probed (self-host pays no request)" do
      Engram.Cache.clear_local(:qdrant_keyword_vector)
      _ = sent()
      ServiceConfig.put_override(:keyword_feed, false)
      assert KeywordStore.read() == :sparse
      assert KeywordStore.sparse_written?()
      refute_receive {:qdrant, "GET", _, _}, 50
    end

    test "a collection never read yet counts as having it", ctx do
      Engram.Cache.clear_local(:qdrant_keyword_vector)
      Agent.update(ctx.info, fn _ -> nil end)
      ServiceConfig.put_override(:keyword_read, :sparse)
      :ok = boot()
      assert KeywordStore.read() == :sparse
    end

    # Counting it as there would send a minute of searches and writes to a
    # vector Qdrant answers 400 for.
    test "a failed read keeps the last answer: the vector is still gone", ctx do
      Agent.update(ctx.info, fn _ -> nil end)
      :ok = boot()
      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.read() == :tantivy
      refute KeywordStore.sparse_written?()
    end

    # Every search asks (`sparse_written?/0`), so a hung Qdrant must not hold it.
    test "asking never waits for Qdrant, and starts one read", ctx do
      Engram.Cache.clear_local(:qdrant_keyword_vector)
      test_pid = self()

      Bypass.stub(ctx.bypass, "GET", "/collections/engram_notes", fn conn ->
        send(test_pid, {:probed, self()})

        receive do
          :go -> :ok
        after
          2_000 -> send(test_pid, :gave_up)
        end

        Plug.Conn.send_resp(conn, 500, "")
      end)

      for _ <- 1..5, do: assert(Qdrant.keyword_vector?())
      refute_received :gave_up
      assert_receive {:probed, held}, 1_000
      refute_receive {:probed, _}, 50
      send(held, :go)
    end

    # At shutdown Oban's jobs outlive the task supervisor: an index pass
    # that asks then must not fail after paying for its embed.
    test "with no task supervisor it keeps the last answer and says so" do
      sup = Engram.TaskSupervisor
      Engram.Cache.clear_local(:qdrant_keyword_vector)
      :ok = Supervisor.terminate_child(Engram.Supervisor, sup)
      on_exit(fn -> Supervisor.restart_child(Engram.Supervisor, sup) end)
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)

      log = ExUnit.CaptureLog.capture_log(fn -> assert Qdrant.keyword_vector?() end)
      assert log =~ "keyword vector check not started"
    end
  end

  describe "drop_sparse_vectors/2" do
    setup ctx do
      collection(ctx, %{keyword: %{modifier: "idf"}})
      :ok
    end

    @col "engram_notes"
    @drop "/collections/#{@col}/vectors/keyword"

    test "drops the keyword vector and nothing else" do
      assert KeywordStore.drop_sparse_vectors(@col) == :ok
      assert_received {:qdrant, "DELETE", @drop, _}
    end

    test "refuses while keyword vectors are written, or read" do
      ServiceConfig.put_override(:keyword_sparse_write, true)
      assert KeywordStore.drop_sparse_vectors(@col) == {:error, :sparse_store_in_use}

      ServiceConfig.put_override(:keyword_sparse_write, false)
      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.drop_sparse_vectors(@col) == {:error, :sparse_store_in_use}

      ServiceConfig.put_override(:keyword_feed, false)
      assert KeywordStore.drop_sparse_vectors(@col) == {:error, :sparse_store_in_use}
      refute_received {:qdrant, "DELETE", _, _}
    end

    @peer :"engram@10.0.0.9"

    # The flags are read per node: a peer that has not polled them, or runs a
    # release without them, still writes or reads the vectors.
    test "refuses while any other node still uses them, or cannot say" do
      for {answer, reason} <- [
            {{:ok, 0}, {:peer_behind, @peer}},
            {{:error, {:exception, :undef, []}}, {:peer_behind, @peer}},
            {{:error, {:erpc, :timeout}}, {:peer_unreachable, @peer}}
          ] do
        opts = [peers: fn -> [@peer] end, multicall: fn [@peer] -> [answer] end]
        assert KeywordStore.drop_sparse_vectors(@col, opts) == {:error, reason}
      end

      opts = [role: :web, peers: fn -> [] end, sync: fn -> :ok end]
      assert KeywordStore.drop_sparse_vectors(@col, opts) == {:error, {:members_missing, nil}}
      refute_received {:qdrant, "DELETE", _, _}

      opts = [peers: fn -> [@peer] end, multicall: fn [@peer] -> [{:ok, 1}] end]
      assert KeywordStore.drop_sparse_vectors(@col, opts) == :ok
      assert_received {:qdrant, "DELETE", @drop, _}
    end

    test "what a node answers its peers: 1 only when it neither reads nor writes them" do
      assert KeywordStore.sparse_quiet() == 1
      ServiceConfig.put_override(:keyword_sparse_write, true)
      assert KeywordStore.sparse_quiet() == 0
      ServiceConfig.put_override(:keyword_sparse_write, false)
      ServiceConfig.put_override(:keyword_read, :sparse)
      assert KeywordStore.sparse_quiet() == 0
    end

    test "refuses a collection that is not idle and healthy", ctx do
      for {key, value} <- [status: "yellow", status: "red", optimizer_status: %{error: "disk"}] do
        collection(ctx, %{keyword: %{modifier: "idf"}})
        Agent.update(ctx.info, &Map.put(&1, key, value))
        assert {:error, {:not_settled, _, _}} = KeywordStore.drop_sparse_vectors(@col)
      end

      refute_received {:qdrant, "DELETE", _, _}
    end

    # The indexing profile would send it four times, 120 s each.
    test "is sent once when Qdrant fails", ctx do
      ServiceConfig.put_override(:qdrant_retry, :transient)
      test_pid = self()

      Bypass.stub(ctx.bypass, "DELETE", @drop, fn conn ->
        send(test_pid, {:drop, Plug.Conn.fetch_query_params(conn).query_params})
        Plug.Conn.send_resp(conn, 500, "")
      end)

      assert {:error, {500, _}} = KeywordStore.drop_sparse_vectors(@col)
      # Without a timeout of its own Qdrant stops waiting after 10 s.
      assert_received {:drop, %{"wait" => "true", "timeout" => "110"}}
      refute_received {:drop, _}
    end

    test "refuses without the collection's name typed out" do
      assert KeywordStore.drop_sparse_vectors("engram") == {:error, {:confirm_with, @col}}
      refute_received {:qdrant, "DELETE", _, _}
    end

    # Qdrant below 1.20.4 blocks for good on this delete when the collection
    # holds back unoptimized points (qdrant#12140).
    test "refuses a collection with prevent_unoptimized", ctx do
      collection(ctx, %{keyword: %{modifier: "idf"}}, %{prevent_unoptimized: true})
      assert KeywordStore.drop_sparse_vectors(@col) == {:error, :prevent_unoptimized}
      refute_received {:qdrant, "DELETE", _, _}
    end

    test "is a no-op once dropped", ctx do
      collection(ctx, %{})
      assert KeywordStore.drop_sparse_vectors(@col) == :ok
      refute_received {:qdrant, "DELETE", _, _}
    end

    test "refuses a collection it cannot read", ctx do
      Agent.update(ctx.info, fn _ -> nil end)
      assert KeywordStore.drop_sparse_vectors(@col) == {:error, :collection_unreadable}
      refute_received {:qdrant, "DELETE", _, _}
    end

    test "Qdrant below 1.19 is refused (points lost on a restart after the drop)" do
      assert {:error, {:qdrant_version, _}} =
               Qdrant.drop_keyword_vector(@col, Version.parse!("1.18.3"))

      assert {:error, {:qdrant_version, nil}} = Qdrant.drop_keyword_vector(@col, nil)
      refute_received {:qdrant, "DELETE", _, _}
    end
  end
end
