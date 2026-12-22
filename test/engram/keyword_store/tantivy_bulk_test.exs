defmodule Engram.KeywordStore.TantivyBulkTest do
  @moduledoc """
  The kwsearch bulk path (roadmap P2 tasks 3 and 5, security F2/F3): the
  locked read and its stamps (the Elixir half of the bulk ordering contract;
  kwsearch's half is `native/kwsearch` `shard_tests`), what a push sends, the
  reconcile walk (full load, diff, orphan repair, rebuild hand-off), the
  Welcome note guard, one tokenizing pass, stamped-or-absent bare deletes,
  and the shadow compare. kwsearch and the vector store are Bypass stubs.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Bitwise

  import Engram.RlsCase
  import Mox

  alias Engram.Indexing
  alias Engram.KeywordStore.Shadow
  alias Engram.KeywordStore.Tantivy.Bulk
  alias Engram.KeywordStore.Tantivy.Digest
  alias Engram.KeywordStore.Tantivy.Feed
  alias Engram.Maintenance.Cursor
  alias Engram.Notes
  alias Engram.ServiceConfig
  alias Engram.Vaults.WelcomeNote
  alias Engram.Workers.ReconcileKeywordIndex

  setup :verify_on_exit!

  @key "test-token-key-0123456789abcdef01234567"
  @ops Feed.ops()

  setup do
    qdrant = Bypass.open()
    kw = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{qdrant.port}")
    ServiceConfig.put_override(:keyword_feed, true)

    ServiceConfig.put_override(:kwsearch,
      url: "http://localhost:#{kw.port}",
      allow_http: true,
      token_keys: [@key],
      timeout_ms: 5_000
    )

    # Bypass ports are reused across tests; the breaker is keyed by URL.
    :ok = Engram.KeywordStore.Tantivy.Breaker.reset()

    Bypass.stub(qdrant, :any, :any, fn conn ->
      {:ok, _body, conn} = Plug.Conn.read_body(conn, length: 10_000_000)

      if String.ends_with?(conn.request_path, "/points/query"),
        do: json(conn, 200, %{"result" => %{"points" => []}}),
        else: json(conn, 200, %{"result" => true})
    end)

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    vault = insert(:vault, user: user)
    %{kw: kw, qdrant: qdrant, user: user, vault: vault}
  end

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  # kwsearch stub: `/notes` answers `listing` (`[[note, vault, count]]`, or
  # `[[note, vault, count, digest]]` as kwsearch with digests answers) and
  # reports each read, `/digest` answers the listing's totals (404, as an
  # older kwsearch, when an entry has no digest), `/bulk` records each
  # request body (answering every note applied, or stale with
  # `bulk_reply: :stale`), `/cursor` reports `epoch`.
  defp kwsearch(
         kw,
         listing \\ [],
         epoch \\ %{"epoch" => "e1", "rebuilding" => true},
         status \\ 200,
         rebuilt_status \\ 200,
         bulk_reply \\ :applied
       ) do
    test_pid = self()

    Bypass.stub(kw, :any, :any, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
      ["Bearer " <> token] = Plug.Conn.get_req_header(conn, "authorization")
      body = if raw == "", do: nil, else: Jason.decode!(raw)

      case conn.request_path do
        "/bulk" when status != 200 ->
          json(conn, status, %{"error" => "too_large"})

        # `:bad_count`: a count the push cannot add (a run that raises).
        "/bulk" when bulk_reply == :bad_count ->
          json(conn, 200, %{"applied" => "1"})

        "/bulk" ->
          send(test_pid, {:bulk, token, body})
          notes = length(body["notes"])

          # `:stale`: kwsearch already holds a newer stamp for every note.
          {applied, stale} = if bulk_reply == :stale, do: {0, notes}, else: {notes, 0}

          json(conn, 200, %{"applied" => applied, "stale" => stale, "tomb" => 0, "malformed" => 0})

        "/notes" ->
          send(test_pid, :notes_read)
          json(conn, 200, %{"notes" => listing})

        "/digest" ->
          if Enum.all?(listing, &(length(&1) == 4)),
            do:
              json(conn, 200, %{
                "docs" => listing |> Enum.map(&Enum.at(&1, 2)) |> Enum.sum(),
                "sum" => listing |> Enum.map(&Enum.at(&1, 3)) |> Enum.sum() |> rem(1 <<< 64)
              }),
            else: json(conn, 404, %{"error" => "not_found"})

        "/cursor" ->
          json(conn, 200, Map.merge(%{"xid" => "1", "seq" => 1}, epoch))

        "/rebuilt" ->
          send(test_pid, {:rebuilt, body["epoch"]})
          json(conn, rebuilt_status, %{"ok" => rebuilt_status == 200})
      end
    end)
  end

  defp indexed_note!(user, vault, path, content) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content, "mtime" => 1.0},
        actor: "api"
      )

    {:ok, _} = Indexing.index_note(note, vault)
    note
  end

  defp chunk_points(note) do
    %{rows: rows} =
      Repo.query!(
        "SELECT point_id::text FROM chunk_points WHERE note_id = $1",
        [Ecto.UUID.dump!(note.id)]
      )

    rows |> List.flatten() |> Enum.sort()
  end

  # How kwsearch lists a note it holds exactly: its points' count and digest.
  defp listed(note, vault) do
    points = chunk_points(note)
    [note.id, vault.id, length(points), Digest.sum(points)]
  end

  defp flush_notes_reads do
    receive do
      :notes_read -> flush_notes_reads()
    after
      0 -> :ok
    end
  end

  # How kwsearch lists a pushed note: one doc per pushed doc's point.
  defp held(%{"note" => n, "vault" => v, "docs" => docs}) do
    points = Enum.map(docs, & &1["point"])
    [n, v, length(points), Digest.sum(points)]
  end

  defp feed_terms(note_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT op, terms FROM keyword_feed WHERE note_id = $1 ORDER BY xid, seq",
        [Ecto.UUID.dump!(note_id)]
      )

    for [op, terms] <- rows, do: %{op: op, terms: terms}
  end

  # Each point's terms in its latest upsert row (the feed's last word).
  defp latest_upserts(note_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT point_id, terms FROM keyword_feed WHERE note_id = $1 AND op = $2 ORDER BY xid, seq",
        [Ecto.UUID.dump!(note_id), @ops.upsert]
      )

    Map.new(rows, fn [id, terms] -> {Ecto.UUID.cast!(id), terms} end)
  end

  defp feed_count, do: hd(hd(Repo.query!("SELECT count(*) FROM keyword_feed").rows))

  defp feed_rows(note_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT op, stamp FROM keyword_feed WHERE note_id = $1 ORDER BY xid, seq",
        [Ecto.UUID.dump!(note_id)]
      )

    for [op, stamp] <- rows, do: %{op: op, stamp: stamp}
  end

  defp pushed_notes do
    receive do
      {:bulk, _token, body} -> body["notes"] ++ pushed_notes()
    after
      0 -> []
    end
  end

  defp keep(n), do: n["keep_b64"] |> Base.decode64!() |> ids()
  defp ids(<<>>), do: []
  defp ids(<<id::binary-16, rest::binary>>), do: [Ecto.UUID.load!(id) | ids(rest)]

  describe "the locked read (ordering against live traffic)" do
    test "the batch's stamp sits between the passes before and after its read", %{
      user: user,
      vault: vault
    } do
      note = indexed_note!(user, vault, "Iron.md", "# Iron\n\nFerritin levels are low.")
      [before | _] = feed_rows(note.id) |> Enum.map(& &1.stamp)

      read = Bulk.read(to_string(user.id), [note.id])
      bulk = read.stamps[note.id]
      assert bulk > before, "a pass committed before the read must be older than the batch"

      # A live edit and a trash after the read: both newer than the batch,
      # so kwsearch drops the batch against either (Shard::bulk).
      scope = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
      :ok = Feed.note_pass(scope, :current, [])
      :ok = Feed.delete_note(scope)
      after_read = note.id |> feed_rows() |> Enum.map(& &1.stamp) |> Enum.filter(&(&1 > before))
      assert length(after_read) >= 2 and Enum.all?(after_read, &(&1 > bulk))

      assert Enum.sort(Enum.map(Map.fetch!(read.rows, note.id), &elem(&1, 1))) ==
               chunk_points(note)

      assert is_integer(read.xmax) and read.xmax > 0
    end

    test "RLS: as engram_app the read sees the user's rows under its own tenant", %{
      user: user,
      vault: vault
    } do
      note = indexed_note!(user, vault, "Iron.md", "# Iron\n\nFerritin levels are low.")
      assert chunk_points(note) != []

      assert {:returned, read} = as_prod_role(fn -> Bulk.read(to_string(user.id), [note.id]) end)
      assert Map.has_key?(read.notes, note.id)
      assert length(Map.fetch!(read.rows, note.id)) == length(chunk_points(note))
    end

    test "CONTROL: another user's read of this user's note sees no note and no rows (M6)", %{
      user: user,
      vault: vault
    } do
      note = indexed_note!(user, vault, "Iron.md", "# Iron\n\nFerritin levels are low.")
      assert chunk_points(note) != [], "precondition: the note has rows"
      {:ok, other} = insert(:user) |> Engram.Crypto.ensure_user_dek()

      assert {:returned, read} = as_prod_role(fn -> Bulk.read(to_string(other.id), [note.id]) end)
      assert read.notes == %{} and read.rows == %{}
    end

    test "CONTROL: engram_app with no tenant sees zero chunk_points and note rows", %{
      user: user,
      vault: vault
    } do
      note = indexed_note!(user, vault, "Iron.md", "# Iron\n\nFerritin levels are low.")
      assert chunk_points(note) != [], "precondition: the note has rows"

      assert {:returned, [[0, 0]]} =
               as_prod_role(fn ->
                 Repo.query!(
                   "SELECT (SELECT count(*) FROM chunk_points), (SELECT count(*) FROM notes)"
                 ).rows
               end)
    end
  end

  describe "push and the reconcile walk" do
    test "a full load pushes every note whole through /bulk and writes no keyword_feed row (F2)",
         %{kw: kw, user: user, vault: vault} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin levels are low.\n\n## B\n\nIron.")
      b = indexed_note!(user, vault, "B.md", "# B\n\nMagnesium.")
      kwsearch(kw)
      before = feed_count()

      assert :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "full")
      assert feed_count() == before, "the backfill wrote keyword_feed rows"

      pushed = Map.new(pushed_notes(), &{&1["note"], &1})
      assert Map.keys(pushed) |> Enum.sort() == Enum.sort([a.id, b.id])

      for note <- [a, b] do
        n = pushed[note.id]
        assert Enum.sort(keep(n)) == chunk_points(note)
        assert Enum.sort(Enum.map(n["docs"], & &1["point"])) == chunk_points(note)
        assert Enum.all?(n["docs"], &(byte_size(Base.decode64!(&1["terms_b64"])) > 0))
        assert n["vault"] == vault.id and n["stamp"] > 0 and n["xmax"] > 0
      end

      assert_received_nothing_else()
    end

    test "the token names the user; the body never does", %{kw: kw, user: user, vault: vault} do
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw)
      :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "full")
      assert_received {:bulk, token, body}
      refute Map.has_key?(body, "user")

      assert {:ok, %{"s" => "bulk", "u" => u}} =
               Engram.KeywordStore.Tantivy.Token.verify(token, [@key])

      assert u == to_string(user.id)
    end

    test "diff: only notes whose counts differ, and kwsearch's orphans with an empty set",
         %{kw: kw, user: user, vault: vault} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin levels are low.")
      b = indexed_note!(user, vault, "B.md", "# B\n\nMagnesium.")
      c = indexed_note!(user, vault, "C.md", "# C\n\nZinc.")
      :ok = Notes.delete_note(user, vault, "C.md")
      gone = Ecto.UUID.generate()

      kwsearch(kw, [
        [a.id, vault.id, length(chunk_points(a))],
        [b.id, vault.id, 0],
        [c.id, vault.id, 1],
        [gone, vault.id, 2]
      ])

      :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "diff")
      pushed = Map.new(pushed_notes(), &{&1["note"], &1})

      assert Enum.sort(Map.keys(pushed)) == Enum.sort([b.id, c.id, gone]),
             "an equal count is left alone"

      assert Enum.sort(keep(pushed[b.id])) == chunk_points(b)
      # The trashed note and the vanished one: their docs go (orphan pass).
      for id <- [c.id, gone],
          do: assert(pushed[id]["keep_b64"] == "" and pushed[id]["docs"] == [])
    end

    test "diff: an equal count with other points is pushed (the digest), an equal digest is not",
         %{kw: kw, user: user, vault: vault} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin levels are low.")
      b = indexed_note!(user, vault, "B.md", "# B\n\nMagnesium.")
      n = length(chunk_points(a))
      stale = for _ <- 1..n, do: Ecto.UUID.generate()

      kwsearch(kw, [
        [a.id, vault.id, n, Digest.sum(stale)],
        listed(b, vault)
      ])

      :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "diff")
      assert Enum.map(pushed_notes(), & &1["note"]) == [a.id]
    end

    test "diff: a user whose digest equals kwsearch's is skipped without a page read",
         %{kw: kw, user: user, vault: vault} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      b = indexed_note!(user, vault, "B.md", "# B\n\nMagnesium.")
      kwsearch(kw, [listed(a, vault), listed(b, vault)])

      :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "diff")
      assert pushed_notes() == []
      refute_received :notes_read
    end

    test "a repair outside a full walk is a bug: counted and logged with ids only",
         %{kw: kw, user: user, vault: vault} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin levels are low.")
      b = indexed_note!(user, vault, "B.md", "# B\n\nMagnesium.")
      kwsearch(kw, [listed(a, vault)])

      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :keyword_reconcile, :repair]])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "diff")
        end)

      assert_received {[:engram, :keyword_reconcile, :repair], ^ref, %{notes: 1},
                       %{mode: "diff", note: :live}}

      assert log =~ "keyword reconcile repaired notes"
      assert log =~ b.id and log =~ to_string(user.id)
      refute log =~ "Magnesium"

      # A full (rebuild) walk loads every note: not a repair.
      _ = pushed_notes()
      :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "full")
      assert [_ | _] = pushed_notes()
      refute_received {[:engram, :keyword_reconcile, :repair], ^ref, _, _}
    end

    test "a repair counts live notes apart from trashed and missing ones",
         %{kw: kw, user: user, vault: vault} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      b = indexed_note!(user, vault, "B.md", "# B\n\nMagnesium.")
      :ok = Notes.delete_note(user, vault, "B.md")
      missing = Ecto.UUID.generate()
      kwsearch(kw, [[b.id, vault.id, 1], [missing, vault.id, 2]])

      event = [:engram, :keyword_reconcile, :repair]
      ref = :telemetry_test.attach_event_handlers(self(), [event])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "diff")
        end)

      assert_received {^event, ^ref, %{notes: 1}, %{note: :live}}
      assert_received {^event, ^ref, %{notes: 2}, %{note: :gone}}
      refute_received {^event, ^ref, _, _}

      lines =
        log |> String.split("\n") |> Enum.filter(&(&1 =~ "keyword reconcile repaired notes"))

      assert [_, _] = lines
      # The live note's line names it alone.
      assert [live] = Enum.filter(lines, &(&1 =~ a.id))
      refute live =~ b.id or live =~ missing

      # Only leftovers: no live repair.
      kwsearch(kw, [listed(a, vault), [missing, vault.id, 2]])
      :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "diff")
      assert_received {^event, ^ref, %{notes: 1}, %{note: :gone}}
      refute_received {^event, ^ref, _, _}
    end

    test "a diff push kwsearch refuses as stale (a newer feed write won) is not a repair",
         %{kw: kw, user: user, vault: vault} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      _ = indexed_note!(user, vault, "B.md", "# B\n\nMagnesium.")

      kwsearch(
        kw,
        [listed(a, vault)],
        %{"epoch" => "e1", "rebuilding" => false},
        200,
        200,
        :stale
      )

      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :keyword_reconcile, :repair]])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "diff")
        end)

      assert [_] = pushed_notes()
      refute_received {[:engram, :keyword_reconcile, :repair], ^ref, _, _}
      refute log =~ "keyword reconcile repaired notes"
    end

    test "a failed digest read falls back to the bounded page walk",
         %{kw: kw, user: user, vault: vault} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      b = indexed_note!(user, vault, "B.md", "# B\n\nMagnesium.")
      kwsearch(kw, [listed(a, vault)])
      # An invalid statement_timeout makes the digest read itself fail.
      Application.put_env(:engram, :keyword_reconcile_digest_timeout_ms, -1)
      on_exit(fn -> Application.delete_env(:engram, :keyword_reconcile_digest_timeout_ms) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "diff")
        end)

      assert log =~ "keyword reconcile digest read failed"
      assert_received :notes_read
      assert Enum.map(pushed_notes(), & &1["note"]) == [b.id]
    end

    test "a full walk over every user tells a rebuilding kwsearch, then idles", %{
      kw: kw,
      user: user,
      vault: vault
    } do
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw)
      epoch = %{id: "e1", rebuilding: true}

      assert ReconcileKeywordIndex.run(epoch, 1_000) == :done
      assert_received {:rebuilt, "e1"}
      assert [_ | _] = pushed_notes()

      assert %{"target" => "e1:1", "mode" => "full", "done_at" => 1_000} =
               Cursor.get("keyword_reconcile")

      assert ReconcileKeywordIndex.run(%{epoch | rebuilding: false}, 2_000) == :idle
      assert pushed_notes() == []

      # A new epoch (a gap, a new index) is a full reload with no operator step.
      assert ReconcileKeywordIndex.run(%{id: "e2", rebuilding: true}, 3_000) == :done
      assert_received {:rebuilt, "e2"}
      assert [_ | _] = pushed_notes()
      # A day later: a diff walk.
      assert ReconcileKeywordIndex.run(%{id: "e2", rebuilding: false}, 3_000 + 86_400) == :done
      refute_received {:rebuilt, _}
    end

    # Engram#3157: notes an older release could not repair must not wait out
    # the day the last walk of that release started.
    test "a release that repairs more checks at once, once: not on a restart or a later deploy",
         %{kw: kw, user: user, vault: vault} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw, [listed(a, vault)])
      epoch = %{id: "e1", rebuilding: false}
      old = %{"target" => "e1:1", "mode" => "diff", "skipped" => 0, "done_at" => 1_000}
      :ok = Cursor.put("keyword_reconcile", old)

      assert ReconcileKeywordIndex.run(epoch, 1_060) == :done

      # The other node, a restart, the next deploy: the finished walk is
      # stored, nothing in memory.
      assert ReconcileKeywordIndex.run(epoch, 1_060) == :idle
      assert ReconcileKeywordIndex.run(epoch, 1_060 + 86_000) == :idle
      assert ReconcileKeywordIndex.run(epoch, 1_060 + 86_400) == :done
    end

    test "a walk the older release left midway is finished, then checked once more",
         %{kw: kw, user: user, vault: vault} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw, [listed(a, vault)])
      epoch = %{id: "e1", rebuilding: false}

      :ok =
        Cursor.put("keyword_reconcile", %{"target" => "e1:1", "mode" => "diff", "skipped" => 0})

      assert ReconcileKeywordIndex.run(epoch, 1_000) == :done
      assert ReconcileKeywordIndex.run(epoch, 1_060) == :done
      assert ReconcileKeywordIndex.run(epoch, 1_120) == :idle
    end

    test "a walk that repaired repeats about hourly, 3 times in a row, then daily",
         %{kw: kw, user: user, vault: vault} do
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      epoch = %{id: "e1", rebuilding: false}
      :ok = Cursor.put("keyword_reconcile", %{"target" => "e1:1", "done_at" => 0})
      # kwsearch never holds the note: every walk repairs it.
      kwsearch(kw)

      ExUnit.CaptureLog.capture_log(fn ->
        assert ReconcileKeywordIndex.run(epoch, 100) == :done
        assert ReconcileKeywordIndex.run(epoch, 100 + 3_200) == :idle

        for n <- 1..3, do: assert(ReconcileKeywordIndex.run(epoch, 100 + n * 3_600) == :done)

        last = 100 + 3 * 3_600
        assert ReconcileKeywordIndex.run(epoch, last + 3_600) == :idle

        # Still broken a day later: daily, no new row of repeats.
        assert ReconcileKeywordIndex.run(epoch, last + 86_400) == :done
        assert ReconcileKeywordIndex.run(epoch, last + 86_400 + 3_600) == :idle

        # A clean walk ends the row; the next repair may repeat again.
        a =
          Repo.one!(from(n in Engram.Notes.Note, where: n.user_id == ^user.id),
            skip_tenant_check: true
          )

        kwsearch(kw, [listed(a, vault)])
        clean = last + 2 * 86_400
        assert ReconcileKeywordIndex.run(epoch, clean) == :done
        assert ReconcileKeywordIndex.run(epoch, clean + 3_600) == :idle

        kwsearch(kw)
        assert ReconcileKeywordIndex.run(epoch, clean + 86_400) == :done
        assert ReconcileKeywordIndex.run(epoch, clean + 86_400 + 3_600) == :done
      end)
    end

    test "a push kwsearch refused as stale is no reason to repeat",
         %{kw: kw, user: user, vault: vault} do
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw, [], %{"epoch" => "e1", "rebuilding" => false}, 200, 200, :stale)
      epoch = %{id: "e1", rebuilding: false}
      :ok = Cursor.put("keyword_reconcile", %{"target" => "e1:1", "done_at" => 0})

      assert ReconcileKeywordIndex.run(epoch, 100) == :done
      assert [_ | _] = pushed_notes()
      assert ReconcileKeywordIndex.run(epoch, 100 + 3_600) == :idle
    end

    test "switched off, neither the release check nor a repeat runs",
         %{kw: kw, user: user, vault: vault} do
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw, [], %{"epoch" => "e1", "rebuilding" => false})
      old = %{"target" => "e1:1", "done_at" => System.system_time(:second)}
      :ok = Cursor.put("keyword_reconcile", old)
      ServiceConfig.put_override(:keyword_reconcile, false)

      assert :ok = perform_job(ReconcileKeywordIndex, %{})
      assert pushed_notes() == []
      assert Cursor.get("keyword_reconcile") == old
    end

    test "kwsearch still rebuilding after a finished walk gets a new full walk, not a bare rebuilt (M4)",
         %{kw: kw, user: user, vault: vault} do
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw)
      assert ReconcileKeywordIndex.run(%{id: "e1", rebuilding: true}, 1_000) == :done
      assert_received {:rebuilt, "e1"}
      assert [_ | _] = pushed_notes()

      # A snapshot from before the load ended: same epoch, rebuilding again.
      assert ReconcileKeywordIndex.run(%{id: "e1", rebuilding: true}, 1_100) == :done
      assert [_ | _] = pushed_notes(), "the reload pushed nothing"
      assert_received {:rebuilt, "e1"}
    end

    test "a refused rebuilt is a run outcome, retried once before any reload (delta L3)",
         %{kw: kw, user: user, vault: vault} do
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw, [], %{"epoch" => "e1", "rebuilding" => true}, 200, 403)
      epoch = %{id: "e1", rebuilding: true}

      assert ReconcileKeywordIndex.run(epoch, 1_000) == :rebuilt_failed
      assert_received {:rebuilt, "e1"}
      assert [_ | _] = pushed_notes()
      assert %{"rebuilt_failed" => true} = Cursor.get("keyword_reconcile")

      # Next run: only the rebuilt again, no walk.
      kwsearch(kw)
      assert ReconcileKeywordIndex.run(epoch, 1_100) == :done
      assert_received {:rebuilt, "e1"}
      assert pushed_notes() == [], "a lost rebuilt re-ran the full walk"
      refute Map.has_key?(Cursor.get("keyword_reconcile"), "rebuilt_failed")
    end

    test "a walk that skipped notes never says rebuilt (L2)", %{kw: kw, user: user, vault: vault} do
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw, [], %{"epoch" => "e1", "rebuilding" => true}, 413)
      assert ReconcileKeywordIndex.run(%{id: "e1", rebuilding: true}, 1_000) == :done
      refute_received {:rebuilt, _}
      assert %{"skipped" => 1} = Cursor.get("keyword_reconcile")
      # Not straight again (it waits a day), then a full walk.
      assert ReconcileKeywordIndex.run(%{id: "e1", rebuilding: true}, 1_100) == :idle
    end

    # Engram#3021: staging's walk crashed every hour (`Path.extname(nil)`) on
    # two live notes with no stored path (release N's keyless shape), so it
    # never said rebuilt. Such a note is pushed at its derived path.
    test "a keyless note (no stored path) is pushed whole and the walk says rebuilt", %{
      kw: kw,
      user: user,
      vault: vault
    } do
      :ok = Engram.KeylessNotes.install_shape!()
      keyed = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")

      note =
        indexed_note!(user, vault, "Labs/Iron.md", "# Iron\n\nFerritin is low.\n\n## B\n\nB12.")

      :ok = Engram.KeylessNotes.keyless!(note.id)

      assert %{rows: [[nil]]} =
               Repo.query!("SELECT path_ciphertext FROM notes WHERE id = $1", [
                 Ecto.UUID.dump!(note.id)
               ])

      kwsearch(kw)
      assert ReconcileKeywordIndex.run(%{id: "e1", rebuilding: true}, 1_000) == :done
      assert_received {:rebuilt, "e1"}
      assert %{"skipped" => 0} = Cursor.get("keyword_reconcile")

      pushed = Map.new(pushed_notes(), &{&1["note"], &1})
      assert Enum.sort(Map.keys(pushed)) == Enum.sort([keyed.id, note.id])
      n = pushed[note.id]
      assert Enum.sort(keep(n)) == chunk_points(note)
      assert Enum.sort(Enum.map(n["docs"], & &1["point"])) == chunk_points(note)
    end

    # Prod's walk was discarded on every run (ArgumentError in
    # `keyword_feed_terms_nif/3`): a note merged over its points cap keeps
    # its merged chunk's keyword text as iodata, and the NIF takes binaries.
    test "a note merged over its points cap (iodata keyword text) is pushed whole", %{
      kw: kw,
      user: user,
      vault: vault
    } do
      insert(:user_limit_override, user: user, key: "note_points_cap", value: %{"v" => 2})
      pad = String.duplicate("lorem ipsum dolor ", 30)

      content =
        "# Big\n\n" <>
          Enum.map_join(1..6, "\n\n", &"## S#{&1}\n\nsection#{&1} ferritin body. #{pad}")

      note = indexed_note!(user, vault, "Big.md", content)

      assert %{rows: [[merged]]} =
               Repo.query!(
                 "SELECT count(*) FROM chunk_points WHERE note_id = $1 AND member_fps IS NOT NULL",
                 [Ecto.UUID.dump!(note.id)]
               )

      assert merged > 0, "precondition: the note holds a merged point"

      kwsearch(kw)
      assert ReconcileKeywordIndex.run(%{id: "e1", rebuilding: true}, 1_000) == :done
      assert %{"skipped" => 0} = Cursor.get("keyword_reconcile")

      [n] = pushed_notes()
      assert n["note"] == note.id
      assert Enum.sort(Enum.map(n["docs"], & &1["point"])) == chunk_points(note)
      assert Enum.all?(n["docs"], &(byte_size(Base.decode64!(&1["terms_b64"])) > 0))
    end

    test "a keyless note whose path does not derive is skipped, and the walk never says rebuilt",
         %{kw: kw, user: user, vault: vault} do
      :ok = Engram.KeylessNotes.install_shape!()
      note = indexed_note!(user, vault, "Labs/Iron.md", "# Iron\n\nFerritin is low.")
      :ok = Engram.KeylessNotes.keyless!(note.id)
      # A stale name stamp: the name is not trusted, so no path derives.
      Repo.query!("UPDATE notes SET name_stamp = '\\x00'::bytea WHERE id = $1", [
        Ecto.UUID.dump!(note.id)
      ])

      kwsearch(kw)
      assert ReconcileKeywordIndex.run(%{id: "e1", rebuilding: true}, 1_000) == :done
      refute_received {:rebuilt, _}
      assert %{"skipped" => 1} = Cursor.get("keyword_reconcile")
      refute Enum.any?(pushed_notes(), &(&1["note"] == note.id))
    end

    test "a reconcile run that raises is counted as crashed before it re-raises", %{
      kw: kw,
      user: user,
      vault: vault
    } do
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw, [], %{"epoch" => "e1", "rebuilding" => true}, 200, 200, :bad_count)
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :keyword_reconcile, :run]])

      assert_raise ArithmeticError, fn ->
        ReconcileKeywordIndex.run(%{id: "e1", rebuilding: true}, 1_000)
      end

      assert_received {[:engram, :keyword_reconcile, :run], ^ref, _, %{outcome: :crashed}}
    end

    test "a page resumes mid user once the job budget is spent (H2)", %{
      kw: kw,
      user: user,
      vault: vault
    } do
      notes =
        for n <- ~w(A B C), do: indexed_note!(user, vault, "#{n}.md", "# #{n}\n\nFerritin #{n}.")

      kwsearch(kw)
      [first | rest] = notes |> Enum.map(& &1.id) |> Enum.sort()
      # One note per read group, and the budget is spent after the first.
      budget = %{bytes: 1, until: System.monotonic_time(:millisecond) + 60_000, read_bytes: 1}

      assert {:ok, ^first, _budget, %{pushed: 1}} =
               ReconcileKeywordIndex.sync_page(to_string(user.id), "full", nil, budget)

      assert [%{"note" => ^first}] = pushed_notes()
      budget = %{budget | bytes: 1 <<< 40}

      assert {:ok, :end, _budget, %{pushed: 2}} =
               ReconcileKeywordIndex.sync_page(to_string(user.id), "full", first, budget)

      assert Enum.sort(Enum.map(pushed_notes(), & &1["note"])) == rest
    end

    # Staging 2026-12-17 (job 575454): the run held one pooled connection
    # (`Repo.checkout`) for its whole walk to keep a session lock, so the
    # pool's 15 s checkout limit disconnected it mid walk. The lock now sits
    # on a session of its own: the walk holds no pool connection between
    # its queries.
    test "the run lock holds no pool connection while the walk runs" do
      assert ReconcileKeywordIndex.with_lock(fn -> Repo.checked_out?() end) == false
    end

    test "the run lock: a second run is busy while one holds it, free after a raise" do
      parent = self()

      holder =
        Task.async(fn ->
          ReconcileKeywordIndex.with_lock(fn ->
            send(parent, :held)
            receive do: (:release -> :done)
          end)
        end)

      assert_receive :held, 5_000
      assert ReconcileKeywordIndex.with_lock(fn -> :ran end) == :busy
      send(holder.pid, :release)
      assert Task.await(holder) == :done

      # A closed session's backend ends asynchronously, so the next run may
      # briefly still see the old holder: retry while busy.
      assert_raise RuntimeError, fn -> with_lock_once_free(fn -> raise "boom" end) end
      assert with_lock_once_free(fn -> :ran end) == :ran
    end

    test "one queued walk at a time, whatever its args (M7)" do
      assert {:ok, %Oban.Job{conflict?: false}} = Oban.insert(ReconcileKeywordIndex.new(%{}))

      assert {:ok, %Oban.Job{conflict?: true}} =
               Oban.insert(ReconcileKeywordIndex.new(%{"hop" => 2}))
    end

    test "a user mid DEK rotation halts the walk before it can report done", %{
      kw: kw,
      user: user
    } do
      kwsearch(kw)

      Repo.update_all(Engram.Accounts.User |> where(id: ^user.id),
        set: [dek_rotation_locked_at: DateTime.utc_now()]
      )

      assert ReconcileKeywordIndex.run(%{id: "e1", rebuilding: true}, 1_000) == :halted
      refute_received {:rebuilt, _}
      refute Map.has_key?(Cursor.get("keyword_reconcile") || %{}, "done_at")
    end

    test "off by default: no feed, no walk", %{kw: kw} do
      ServiceConfig.put_override(:keyword_feed, false)
      kwsearch(kw)
      assert :ok = perform_job(ReconcileKeywordIndex, %{})
      assert Cursor.get("keyword_reconcile") == nil
    end
  end

  describe "seed sections (security F3)" do
    # The rule is per section: a chunk whose text is one of the Welcome
    # template's seed sections (`WelcomeNote.seed_chunk?/1`, any template,
    # frontmatter date and checkbox normalised) is fed with EMPTY terms, at
    # any path and whatever the rest of the note holds; every other chunk
    # gets real terms. kwsearch's point set still equals the chunk rows.

    test "unedited: every point is a doc with empty terms, in the feed and the full load", %{
      kw: kw,
      user: user,
      vault: vault
    } do
      note = indexed_note!(user, vault, WelcomeNote.path(), WelcomeNote.content())
      assert chunk_points(note) != [], "precondition: the note has chunk rows"

      rows = feed_terms(note.id)
      assert @ops.delete_note_except in Enum.map(rows, & &1.op)
      upserts = for %{op: op, terms: t} <- rows, op == @ops.upsert, do: t
      assert length(upserts) == length(chunk_points(note))
      assert Enum.all?(upserts, &(&1 == <<>>)), "a seed section wrote keyword terms"

      kwsearch(kw)
      :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "full")
      assert [%{"docs" => docs}] = pushed_notes()
      assert Enum.sort(Enum.map(docs, & &1["point"])) == chunk_points(note)
      assert Enum.all?(docs, &(&1["terms_b64"] == ""))
    end

    test "rows that match no chunk are covered without seed text", %{
      kw: kw,
      user: user,
      vault: vault
    } do
      note = indexed_note!(user, vault, WelcomeNote.path(), WelcomeNote.content())

      Repo.query!(
        "UPDATE chunk_points SET context_hmac = 'unknown', slice_sum = 1 WHERE note_id = $1",
        [Ecto.UUID.dump!(note.id)]
      )

      Repo.query!("UPDATE notes SET embed_hash = content_hash WHERE id = $1", [
        Ecto.UUID.dump!(note.id)
      ])

      kwsearch(kw)

      ExUnit.CaptureLog.capture_log(fn ->
        :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "full")
      end)

      assert [%{"docs" => docs}] = pushed_notes()
      assert Enum.sort(Enum.map(docs, & &1["point"])) == chunk_points(note)
      assert Enum.all?(docs, &(&1["terms_b64"] == ""))
    end

    test "edited: only the changed section gets terms; the untouched ones are not re-fed",
         %{kw: kw, user: user, vault: vault} do
      seed = WelcomeNote.content()
      note = indexed_note!(user, vault, WelcomeNote.path(), seed)
      before = chunk_points(note)
      upserts_before = length(for %{op: op} <- feed_rows(note.id), op == @ops.upsert, do: op)

      # The user's own words in one section (a tick alone is not: see
      # "ticked" below).
      worded =
        String.replace(seed, "- [ ] Click this line.", "- [x] Own words.", global: false)

      edited = indexed_note!(user, vault, WelcomeNote.path(), worded)
      fresh = chunk_points(edited) -- before
      kept = chunk_points(edited) -- fresh
      assert fresh != [] and kept != [], "precondition: one section changed, others reused"

      latest = latest_upserts(note.id)
      assert Enum.all?(fresh, &(latest[&1] != <<>>)), "the changed section has no terms"
      assert Enum.all?(kept, &(latest[&1] == <<>>)), "an untouched seed section got terms"
      upserts = length(for %{op: op} <- feed_rows(note.id), op == @ops.upsert, do: op)
      assert upserts - upserts_before == length(fresh), "a reused point was re-fed"

      # The full load agrees with the feed, point by point.
      kwsearch(kw)
      :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "full")
      [n] = pushed_notes()
      empty = for d <- n["docs"], d["terms_b64"] == "", do: d["point"]
      assert Enum.sort(empty) == Enum.sort(kept)
    end

    test "ticked: the note's own first suggestion leaves every section without terms",
         %{user: user, vault: vault} do
      seed = WelcomeNote.content()
      note = indexed_note!(user, vault, WelcomeNote.path(), seed)
      before = chunk_points(note)

      # This tick also flips the first section's merge boundary: its merged
      # chunk splits in two, and both halves are still seed text.
      ticked =
        String.replace(seed, "- [ ] Click this line.", "- [x] Click this line.", global: false)

      edited = indexed_note!(user, vault, WelcomeNote.path(), ticked)
      assert chunk_points(edited) -- before != [], "precondition: the tick wrote a new point"

      latest = Map.take(latest_upserts(note.id), chunk_points(edited))
      assert Enum.sort(Map.keys(latest)) == chunk_points(edited)
      assert Enum.all?(Map.values(latest), &(&1 == <<>>)), "a ticked seed section got terms"
    end

    test "moved (renamed into a folder) unedited: still empty, nothing re-fed",
         %{user: user, vault: vault} do
      note = indexed_note!(user, vault, WelcomeNote.path(), WelcomeNote.content())
      before = chunk_points(note)
      rows_before = length(feed_rows(note.id))

      moved_path = "Inbox/Start here.md"
      assert {:ok, _} = Notes.rename_note(user, vault, WelcomeNote.path(), moved_path)
      {:ok, moved} = Notes.get_note(user, vault, moved_path)
      {:ok, _} = Indexing.index_note(moved, vault)
      assert chunk_points(moved) == before, "precondition: the move reuses every point"

      new_upserts =
        for %{op: op} <- Enum.drop(feed_rows(note.id), rows_before), op == @ops.upsert, do: op

      assert new_upserts == [], "a moved seed section was re-fed"
      assert Enum.all?(Map.values(Map.take(latest_upserts(note.id), before)), &(&1 == <<>>))
    end

    test "edited back to the seed: empty again", %{user: user, vault: vault} do
      seed = WelcomeNote.content()
      note = indexed_note!(user, vault, WelcomeNote.path(), seed)
      ticked = String.replace(seed, "- [ ] Click this line.", "- [x] Own words.", global: false)
      _ = indexed_note!(user, vault, WelcomeNote.path(), ticked)

      back = indexed_note!(user, vault, WelcomeNote.path(), seed)
      latest = Map.take(latest_upserts(note.id), chunk_points(back))
      assert Enum.sort(Map.keys(latest)) == chunk_points(back)
      assert Enum.all?(Map.values(latest), &(&1 == <<>>)), "a seed section kept terms"
    end

    test "a note with no seed section: every point gets terms, only embedded points are fed",
         %{user: user, vault: vault} do
      section = fn name, word ->
        "## #{name}\n\n" <> String.duplicate("#{word} ", 700) <> "\n\n"
      end

      body = section.("One", "alpha") <> section.("Two", "beta")
      note = indexed_note!(user, vault, "Plain.md", body)
      before = chunk_points(note)
      upserts = length(for %{op: op} <- feed_rows(note.id), op == @ops.upsert, do: op)

      edited = indexed_note!(user, vault, "Plain.md", body <> section.("Three", "gamma"))
      fresh = chunk_points(edited) -- before
      assert chunk_points(edited) -- fresh != [], "precondition: the edit reuses points"

      rows = for %{op: op} <- feed_rows(note.id), op == @ops.upsert, do: op
      assert length(rows) - upserts == length(fresh), "a reused point was re-fed"

      assert Enum.all?(Map.values(latest_upserts(note.id)), &(&1 != <<>>)),
             "a plain note's point got empty terms"
    end

    test "a user holding only the unedited Welcome note matches kwsearch: skipped, no repair",
         %{kw: kw, user: user, vault: vault} do
      _ = indexed_note!(user, vault, WelcomeNote.path(), WelcomeNote.content())

      # kwsearch holds what the full load pushed: one doc per pushed point.
      kwsearch(kw)
      :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "full")
      kwsearch(kw, for(n <- pushed_notes(), n["docs"] != [], do: held(n)))
      # The full walk's own listing reads.
      flush_notes_reads()

      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :keyword_reconcile, :repair]])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :ok = ReconcileKeywordIndex.sync_user(to_string(user.id), "diff")
        end)

      assert pushed_notes() == []
      refute_received :notes_read
      refute_received {[:engram, :keyword_reconcile, :repair], ^ref, _, _}
      refute log =~ "keyword reconcile repaired notes"
    end

    test "a floor point feeds only its non-seed members' text", %{user: user, vault: vault} do
      own = "## Mine\n\nZymurgy is the study of fermentation."
      content = WelcomeNote.content() <> "\n" <> own <> "\n"
      note = indexed_note!(user, vault, WelcomeNote.path(), content)
      chunks = Engram.Parsers.Markdown.parse(content, note.path)
      mine = Enum.reject(chunks, &WelcomeNote.seed_chunk?/1)
      assert length(mine) == 1 and length(chunks) > 1, "precondition: one non-seed section"

      %{entries: [{:embed, floor}]} = Indexing.floor_plan(note, chunks)
      assert floor.keyword_text == IO.iodata_to_binary(hd(mine).context_text)

      seed_only = Engram.Parsers.Markdown.parse(WelcomeNote.content(), note.path)
      %{entries: [{:embed, seed_floor}]} = Indexing.floor_plan(note, seed_only)
      assert seed_floor.keyword_text == ""

      # And the pass feeds it so: an all-seed floor point (a copy, any path)
      # has empty terms.
      seeded = indexed_note!(user, vault, "Copy.md", WelcomeNote.content())
      {:ok, _n, _, _} = Indexing.index_note_with_usage(seeded, vault, user, index_tier: "floor")
      assert [<<>>] = Map.values(Map.take(latest_upserts(seeded.id), chunk_points(seeded)))
    end
  end

  describe "index pass" do
    test "one tokenizing pass: feed entries carry the encoder's terms, never the text (review #13)",
         %{user: user, vault: vault} do
      Engram.KeywordStoreRecorder.install()
      _ = indexed_note!(user, vault, "Iron.md", "# Iron\n\nFerritin levels are low.")
      assert_received {:keyword_store, :index, [_scope, [_ | _] = entries]}
      assert Enum.all?(entries, &(is_binary(&1.terms) and not Map.has_key?(&1, :text)))
    end

    test "an edit's stale points write no unstamped bare point delete (review #16)", %{
      user: user,
      vault: vault
    } do
      note = indexed_note!(user, vault, "Iron.md", "# Iron\n\nFerritin.\n\n## Two\n\nMagnesium.")
      _ = indexed_note!(user, vault, "Iron.md", "# Iron\n\nFerritin.\n\n## Two\n\nZinc instead.")
      ops = note.id |> feed_rows() |> Enum.map(& &1.op)
      assert Enum.count(ops, &(&1 == @ops.delete_note_except)) == 2

      %{rows: [[bare]]} =
        Repo.query!("SELECT count(*) FROM keyword_feed WHERE op = $1", [@ops.delete_points])

      assert bare == 0
    end
  end

  describe "shadow compare (P2 task 8)" do
    setup %{user: user} do
      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        "shadow-#{inspect(ref)}",
        [:engram, :search, :keyword_shadow],
        fn _e, m, meta, _ -> send(test_pid, {:shadow, m, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("shadow-#{inspect(ref)}") end)
      %{opts: [user_id: user.id, limit: 5]}
    end

    test "overlap: the share of the sparse top 10 kwsearch also found" do
      set = &MapSet.new/1
      assert Shadow.overlap(set.(~w(a b)), set.(~w(a b c d))) == 0.5
      assert Shadow.overlap(set.([]), set.([])) == 1.0
      assert Shadow.overlap(set.(~w(a)), set.([])) == 0.0
    end

    test "an ok compare emits its quality and keeps the ranked notes for the next open",
         %{kw: kw, qdrant: qdrant, user: user, vault: vault, opts: opts} do
      a = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.\n\n## Two\n\nMagnesium.")
      b = indexed_note!(user, vault, "B.md", "# B\n\nZinc.")
      [a1, a2 | _] = chunk_points(a)
      [b1 | _] = chunk_points(b)

      # kwsearch: A, A again (a second chunk), B. Sparse: B, then A.
      Bypass.stub(kw, "POST", "/search", fn conn ->
        json(conn, 200, %{"hits" => [[a1, 3.0], [a2, 2.0], [b1, 1.0]]})
      end)

      Bypass.stub(qdrant, "POST", "/collections/engram_notes/points/query", fn conn ->
        points = [%{"id" => b1, "score" => 2.0}, %{"id" => a1, "score" => 1.0}]
        json(conn, 200, %{"result" => %{"points" => points}})
      end)

      open = [:engram, :search, :keyword_shadow_open]
      ref = :telemetry_test.attach_event_handlers(self(), [open])

      :ok =
        Shadow.compare(%{indices: [1], values: [1.0]}, Keyword.put(opts, :vault_id, vault.id))

      assert_received {:shadow, m, %{outcome: :ok, top1: :different} = meta}
      assert Map.keys(meta) |> Enum.sort() == [:outcome, :top1]
      # Sparse top 10 {b1, a1}, kwsearch {a1, a2, b1}: every sparse hit found
      # (overlap 100), 2 shared of the longer top 3 and of the union (67).
      assert %{overlap_pct: 100, overlap_top3_pct: 67, jaccard_pct: 67} = m
      assert is_float(m.sparse_ms)
      refute inspect({m, meta}) =~ a1

      :ok = Engram.KeywordStore.Shadow.Opens.opened(user.id, a.id)
      assert_received {^open, ^ref, %{tantivy_rank: 1, sparse_rank: 2}, %{found_by: :both}}
    end

    test "off by default: no compare runs, the search is unchanged", %{opts: opts} do
      assert ServiceConfig.get(:keyword_shadow_permille, 0) == 0
      assert :ok = Shadow.maybe_compare(%{indices: [1], values: [1.0]}, opts)
      refute_receive {:shadow, _, _}, 50
    end

    test "a kwsearch failure is a shadow error, never a live fallback", %{kw: kw, opts: opts} do
      Bypass.down(kw)
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :keyword_fallback]])

      :ok =
        Shadow.compare(
          %{indices: [1], values: [1.0]},
          Keyword.put(opts, :vault_id, Ecto.UUID.generate())
        )

      assert_received {:shadow, %{overlap: +0.0}, %{outcome: :error}}
      refute_received {[:engram, :search, :keyword_fallback], ^ref, _, _}
    end
  end

  describe "shadow compare with the kwsearch breaker open" do
    test "the compare is skipped: no kwsearch call, no sparse leg", %{kw: kw, user: user} do
      ServiceConfig.put_override(
        :kwsearch,
        Keyword.put(ServiceConfig.get(:kwsearch), :breaker_failures, 1)
      )

      Bypass.down(kw)
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :keyword_shadow]])
      opts = [user_id: user.id, limit: 5, vault_id: Ecto.UUID.generate()]

      ExUnit.CaptureLog.capture_log(fn ->
        :ok = Shadow.compare(%{indices: [1], values: [1.0]}, opts)
      end)

      assert_received {[:engram, :search, :keyword_shadow], ^ref, _, %{outcome: :error}}
      assert Engram.KeywordStore.Tantivy.Breaker.open?()

      :ok = Shadow.compare(%{indices: [1], values: [1.0]}, opts)

      assert_received {[:engram, :search, :keyword_shadow], ^ref, %{tantivy_ms: +0.0},
                       %{outcome: :skipped}}
    end
  end

  describe "shadow compare beside live searches (delta N1)" do
    setup %{kw: kw, user: user} do
      # kwsearch's leg errors; only the sparse leg's slot is under test.
      Bypass.down(kw)
      {:ok, gate} = Engram.ConcurrencyGate.start_link(limit: 4, per_key: 2)
      ServiceConfig.put_override(:search_gate, gate: gate)
      ServiceConfig.put_override(:keyword_shadow_permille, 1000)
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :gate]])
      %{gate: gate, ref: ref, opts: [user_id: user.id, limit: 5, vault_id: Ecto.UUID.generate()]}
    end

    # `n` processes holding a slot each under `key` until the test ends.
    defp hold(gate, key, n) do
      test_pid = self()

      for _ <- 1..n do
        spawn_link(fn ->
          :ok = Engram.ConcurrencyGate.acquire(gate, key, 1_000)
          send(test_pid, :held)
          Process.sleep(:infinity)
        end)
      end

      for _ <- 1..n, do: assert_receive(:held, 1_000)
    end

    test "with the node one slot from its limit the shadow is dropped, and a live search still gets the last slot at once",
         %{gate: gate, ref: ref, opts: opts, user: user} do
      hold(gate, :others, 2)
      hold(gate, user.id, 1)

      shadow =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :keyword_shadow]])

      :ok = Shadow.compare(%{indices: [1], values: [1.0]}, opts)
      assert_received {[:engram, :search, :keyword_shadow], ^shadow, _, %{outcome: :busy}}

      assert_received {[:engram, :search, :gate], ^ref, %{wait: 0},
                       %{gate: :shadow, outcome: :busy}}

      {us, :live} = :timer.tc(fn -> Engram.Search.Gate.run(user.id, fn -> :live end) end)
      assert us < 100_000, "the live search waited #{us} us behind a shadow"
    end

    test "on an idle node the shadow runs under its own key, never a user's slots",
         %{gate: gate, ref: ref, opts: opts, user: user} do
      hold(gate, user.id, 1)
      :ok = Shadow.compare(%{indices: [1], values: [1.0]}, opts)
      assert_received {[:engram, :search, :gate], ^ref, _, %{gate: :shadow, outcome: :ok}}
      # The user's second slot is still theirs.
      assert Engram.ConcurrencyGate.acquire(gate, user.id, 1_000) == :ok
    end
  end

  defp assert_received_nothing_else, do: refute_received({:bulk, _, _})

  defp with_lock_once_free(fun, tries \\ 50) do
    case ReconcileKeywordIndex.with_lock(fun) do
      :busy when tries > 0 ->
        Process.sleep(100)
        with_lock_once_free(fun, tries - 1)

      result ->
        result
    end
  end
end
