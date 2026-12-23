defmodule Engram.KeywordStore.TantivyGensTest do
  @moduledoc """
  kwsearch index generations on the app side (`Engram.KeywordStore.Tantivy.Gens`):
  a new format loads as gen 2 beside the served gen 1. Every write lands in
  each written generation's feed at one stamp, the reconcile loads and then
  verifies gen 2 on its own cursor before it says rebuilt, and searches read
  the one generation `:kwsearch_read_gen` names. kwsearch and the vector
  store are Bypass stubs (kwsearch's half: `native/kwsearch` tests).
  """
  use Engram.DataCase, async: false

  import Mox

  alias Engram.Indexing
  alias Engram.KeywordStore.Tantivy.Client
  alias Engram.KeywordStore.Tantivy.Feed
  alias Engram.KeywordStore.Tantivy.Gens
  alias Engram.Maintenance.Cursor
  alias Engram.Notes
  alias Engram.ServiceConfig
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
    %{kw: kw, user: user, vault: vault}
  end

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  # kwsearch with gen 1 served and gen 2 loading. `/notes` lists nothing (so
  # a verify walk finds every note missing), `/digest` reports an empty
  # user, every request's gen is reported to the test.
  defp kwsearch(kw) do
    test_pid = self()

    Bypass.stub(kw, :any, :any, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
      body = if raw == "", do: nil, else: Jason.decode!(raw)

      case conn.request_path do
        "/bulk" ->
          send(test_pid, {:bulk, body["gen"], Enum.map(body["notes"], & &1["note"])})
          n = length(body["notes"])
          json(conn, 200, %{"applied" => n, "stale" => 0, "tomb" => 0, "malformed" => 0})

        "/notes" ->
          send(test_pid, {:notes, body["gen"]})
          json(conn, 200, %{"notes" => []})

        "/digest" ->
          send(test_pid, {:digest, body["gen"]})
          json(conn, 200, %{"docs" => 0, "sum" => 0})

        "/search" ->
          send(test_pid, {:search, body["gen"]})
          json(conn, 200, %{"hits" => []})

        "/cursor" ->
          json(conn, 200, %{
            "xid" => "1",
            "seq" => 1,
            "epoch" => "e1",
            "rebuilding" => false,
            "gens" => %{
              "1" => %{"epoch" => "e1", "rebuilding" => false},
              "2" => %{"epoch" => "e2", "rebuilding" => true}
            }
          })

        "/rebuilt" ->
          send(test_pid, {:rebuilt, body["gen"], body["epoch"]})
          json(conn, 200, %{"ok" => true})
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

  defp feed_rows_unscoped(note_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT index_set, op, stamp, point_id::text, terms FROM keyword_feed WHERE note_id = $1 ORDER BY seq",
        [Ecto.UUID.dump!(note_id)]
      )

    rows
  end

  defp drain(tag) do
    receive do
      {^tag, _, _} = m -> [m | drain(tag)]
      {^tag, _} = m -> [m | drain(tag)]
    after
      0 -> []
    end
  end

  describe "feed writes per generation" do
    test "a write while gen 2 loads lands in both generations' feed, at one stamp", %{
      user: user,
      vault: vault
    } do
      ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
      note = Ecto.UUID.generate()
      point = Ecto.UUID.generate()
      scope = %{user_id: user.id, vault_id: vault.id, note_id: note}

      :ok =
        Feed.note_pass(scope, {:given, [point]}, [
          {point, %{1 => <<1, 0, 0, 0, 1, 0, 0, 0>>, 2 => <<2, 0, 0, 0, 1, 0, 0, 0>>}}
        ])

      rows = feed_rows_unscoped(note)
      by_gen = Enum.group_by(rows, &hd/1)
      assert Map.keys(by_gen) |> Enum.sort() == [1, 2]

      for gen <- [1, 2] do
        assert [[^gen, op_except, s1, nil, nil], [^gen, op_upsert, s2, ^point, terms]] =
                 by_gen[gen]

        assert op_except == @ops.delete_note_except and op_upsert == @ops.upsert
        assert s1 == s2
        assert terms == <<gen, 0, 0, 0, 1, 0, 0, 0>>, "gen #{gen} got another format's terms"
      end

      [[_, _, stamp1 | _] | _] = by_gen[1]
      [[_, _, stamp2 | _] | _] = by_gen[2]
      assert stamp1 == stamp2
    end

    test "an indexed Russian note: gen 1 keeps raw terms, gen 2 gets the script stems, and a bulk load of gen 2 too",
         %{kw: kw, user: user, vault: vault} do
      ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
      text = "Московские библиотеки открылись после ремонта"
      note = indexed_note!(user, vault, "Р.md", text)
      {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)

      # Gen 2 rows are kwfeed v2: their body section holds the terms.
      dims = fn gen, terms ->
        body = if gen == 2, do: Engram.KeywordStore.Tantivy.Ranking.v1_of(terms), else: terms
        for <<d::little-32, _::little-32 <- body>>, into: MapSet.new(), do: d
      end

      [stem] =
        Engram.KeywordIndex.QdrantSparse.encode_query("библиотек", filter_key, :ru).indices

      upserts =
        for [gen, op, _, _, terms] <- feed_rows_unscoped(note.id),
            op == @ops.upsert,
            do: {gen, dims.(gen, terms)}

      by_gen = Enum.group_by(upserts, &elem(&1, 0), &elem(&1, 1))
      assert Enum.any?(by_gen[2], &(stem in &1))
      refute Enum.any?(by_gen[1], &(stem in &1)), "gen 1 must keep today's raw tokens"

      kwsearch(kw)
      test_pid = self()

      Bypass.stub(kw, "POST", "/bulk", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
        body = Jason.decode!(raw)
        docs = for n <- body["notes"], d <- n["docs"] || [], do: Base.decode64!(d["terms_b64"])
        send(test_pid, {:bulk_docs, body["gen"], docs})
        json(conn, 200, %{"applied" => 1, "stale" => 0, "tomb" => 0, "malformed" => 0})
      end)

      for gen <- [1, 2] do
        {:ok, _} = Engram.KeywordStore.Tantivy.Bulk.push(user, [note.id], %{}, gen)
        assert_receive {:bulk_docs, ^gen, docs}
        assert docs != []
        assert Enum.any?(docs, &(stem in dims.(gen, &1))) == (gen == 2), "gen #{gen}"
      end
    end

    test "by default only gen 1 is written, deletes included", %{user: user, vault: vault} do
      note = Ecto.UUID.generate()
      :ok = Feed.delete_note(%{user_id: user.id, vault_id: vault.id, note_id: note})
      assert [[1, op | _]] = feed_rows_unscoped(note)
      assert op == @ops.delete_note
    end
  end

  # A gen's feed rows refused by Postgres, as any failed statement would be.
  # Lasts until the test's sandbox transaction rolls back.
  defp refuse_rows!(condition) do
    Repo.query!("ALTER TABLE keyword_feed ADD CONSTRAINT kw_refuse CHECK (NOT (#{condition}))")
  end

  defp watch_lost do
    :telemetry_test.attach_event_handlers(self(), [[:engram, :keyword_feed, :gen_lost]])
  end

  defp note_scope(user, vault),
    do: %{user_id: user.id, vault_id: vault.id, note_id: Ecto.UUID.generate()}

  defp gens_written(note_id),
    do: note_id |> feed_rows_unscoped() |> Enum.map(&hd/1) |> Enum.uniq() |> Enum.sort()

  # kwsearch takes a held generation out of service when a feed transaction
  # wrote another one but not it (`feed::Index::check_writes`), so "every
  # row of the lost generation is absent, gen 1's are there" is what makes a
  # loss a rebuild and never a hole.
  describe "a gen 2 feed failure (Engram#3115)" do
    setup do
      ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
      :ok
    end

    test "never fails the index pass: gen 1 commits, the loss is counted and logged, the next epoch reloads the note",
         %{kw: kw, user: user, vault: vault} do
      ref = watch_lost()
      refuse_rows!("index_set = 2")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(self(), {:note, indexed_note!(user, vault, "A.md", "# A\n\nFerritin is low.")})
        end)

      assert_received {:note, note}

      assert %{rows: [[chunks]]} =
               Repo.query!("SELECT count(*) FROM chunk_points WHERE note_id = $1", [
                 Ecto.UUID.dump!(note.id)
               ])

      assert chunks > 0
      assert gens_written(note.id) == [1]

      assert_received {[:engram, :keyword_feed, :gen_lost], ^ref, %{count: 1},
                       %{gen: 2, reason: :check_violation}}

      assert log =~ "keyword feed: gen 2 rows lost"
      refute log =~ "Ferritin"

      # kwsearch's answer to the missing gen is a new epoch: a full load.
      kwsearch(kw)

      :ok =
        Cursor.put("keyword_reconcile:g2", %{
          "target" => "e2:1",
          "mode" => "verify",
          "done_at" => 900
        })

      assert ReconcileKeywordIndex.run(%{id: "e3", rebuilding: true, gen: 2}, 1_000) == :more
      assert [{:bulk, 2, [id]}] = drain(:bulk)
      assert id == note.id
    end

    test "takes the generation's other rows out of the same transaction, before and after it",
         %{user: user, vault: vault} do
      ref = watch_lost()
      [a, b, c] = scopes = for _ <- 1..3, do: note_scope(user, vault)
      refuse_rows!("index_set = 2 AND note_id = '#{b.note_id}'")

      Repo.with_tenant!(user.id, fn ->
        :ok = Feed.note_pass(a, {:given, []}, [])
        assert gens_written(a.note_id) == [1, 2]
        :ok = Feed.note_pass(b, {:given, []}, [])
        :ok = Feed.delete_note(c)
      end)

      # One surviving gen 2 row would hide the loss from kwsearch.
      for s <- scopes, do: assert(gens_written(s.note_id) == [1])
      assert_received {[:engram, :keyword_feed, :gen_lost], ^ref, _, _}
    end

    test "a stalled gen 2 insert is cancelled by its own timeout, and the caller's comes back",
         %{user: user, vault: vault} do
      ref = watch_lost()
      Application.put_env(:engram, :keyword_feed_beside_timeout_ms, 50)
      on_exit(fn -> Application.delete_env(:engram, :keyword_feed_beside_timeout_ms) end)

      Repo.query!("""
      CREATE FUNCTION kw_stall() RETURNS trigger LANGUAGE plpgsql AS
      $$ BEGIN PERFORM pg_sleep(5); RETURN NEW; END $$
      """)

      scope = note_scope(user, vault)

      Repo.query!("""
      CREATE TRIGGER kw_stall BEFORE INSERT ON keyword_feed FOR EACH ROW
      WHEN (NEW.index_set = 2 AND NEW.note_id = '#{scope.note_id}') EXECUTE FUNCTION kw_stall()
      """)

      ok = note_scope(user, vault)

      Repo.with_tenant!(user.id, fn ->
        Repo.query!("SELECT set_config('statement_timeout', '7s', true)")
        :ok = Feed.note_pass(ok, {:given, []}, [])
        assert %{rows: [["7s"]]} = Repo.query!("SHOW statement_timeout")
        :ok = Feed.note_pass(scope, {:given, []}, [])
        assert %{rows: [["7s"]]} = Repo.query!("SHOW statement_timeout")
      end)

      assert gens_written(scope.note_id) == [1]

      assert_received {[:engram, :keyword_feed, :gen_lost], ^ref, _,
                       %{gen: 2, reason: :query_canceled}}
    end

    test "a big gen 2 set goes in more than one bounded insert, all of it",
         %{user: user, vault: vault} do
      scope = note_scope(user, vault)
      upserts = for _ <- 1..3, do: {Ecto.UUID.generate(), :binary.copy(<<0>>, 5_000_000)}
      :ok = Feed.note_pass(scope, {:given, Enum.map(upserts, &elem(&1, 0))}, upserts)

      by_gen = scope.note_id |> feed_rows_unscoped() |> Enum.group_by(&hd/1, &Enum.at(&1, 3))
      assert by_gen[2] == by_gen[1] and length(by_gen[2]) == 4
    end

    test "a gen 1 failure still fails the write, and so does gen 2's when it is the only one",
         %{user: user, vault: vault} do
      _ref = watch_lost()
      scope = note_scope(user, vault)
      refuse_rows!("true")

      for gens <- ["1", "1,2", "2"] do
        ServiceConfig.put_override(:kwsearch_write_gens, gens)
        assert_raise Postgrex.Error, fn -> Feed.note_pass(scope, {:given, []}, []) end
      end

      refute_received {[:engram, :keyword_feed, :gen_lost], _, _, _}
    end

    test "a programming error is not rescued", %{user: user, vault: vault} do
      point = Ecto.UUID.generate()

      assert_raise KeyError, fn ->
        Feed.note_pass(note_scope(user, vault), {:given, [point]}, [{point, %{1 => <<>>}}])
      end
    end

    # A reload walks live users only, so it could not remove a purged
    # user's docs from gen 2: the purge fails and its job retries.
    test "a purge tombstone gen 2 refuses fails the purge", %{user: user, vault: vault} do
      refuse_rows!("index_set = 2")
      assert_raise Postgrex.Error, fn -> Feed.delete_user(user.id) end
      assert_raise Postgrex.Error, fn -> Feed.delete_vault(user.id, vault.id) end
    end
  end

  describe "reconcile per generation" do
    test "gen 2 loads on its own cursor, then a verify walk repairs what the load missed, then rebuilt",
         %{kw: kw, user: user, vault: vault} do
      ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
      note = indexed_note!(user, vault, "A.md", "# A\n\nFerritin levels are low.")
      kwsearch(kw)
      epoch = %{id: "e2", rebuilding: true, gen: 2}

      # The full walk: every request names gen 2; no rebuilt yet.
      assert ReconcileKeywordIndex.run(epoch, 1_000) == :more
      assert [{:bulk, 2, [id]}] = drain(:bulk)
      assert id == note.id
      refute_received {:rebuilt, _, _}
      assert %{"target" => "e2:1", "mode" => "verify"} = Cursor.get("keyword_reconcile:g2")
      assert Cursor.get("keyword_reconcile") == nil, "gen 2's walk moved gen 1's cursor"

      # The verify walk: kwsearch's gen 2 digest differs from Postgres (a
      # write the load missed), so the note is pushed again; then rebuilt.
      assert ReconcileKeywordIndex.run(epoch, 1_100) == :done
      assert [{:digest, 2} | _] = drain(:digest)
      assert [{:bulk, 2, [^id]}] = drain(:bulk)
      assert_received {:rebuilt, 2, "e2"}

      assert %{"mode" => "verify", "done_at" => 1_100} = Cursor.get("keyword_reconcile:g2")
      assert ReconcileKeywordIndex.run(%{epoch | rebuilding: false}, 1_200) == :idle
    end

    test "the read generation reloads without a verify walk (its not-ready window stays short)",
         %{kw: kw, user: user, vault: vault} do
      ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
      ServiceConfig.put_override(:kwsearch_read_gen, 2)
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw)

      assert ReconcileKeywordIndex.run(%{id: "e2", rebuilding: true, gen: 2}, 1_000) == :done
      assert_received {:rebuilt, 2, "e2"}
    end

    test "the job walks the read generation first, then a loading one", %{
      kw: kw,
      user: user,
      vault: vault
    } do
      ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
      _ = indexed_note!(user, vault, "A.md", "# A\n\nFerritin.")
      kwsearch(kw)
      assert Gens.walk_order() == [1, 2]
      ServiceConfig.put_override(:kwsearch_read_gen, 2)
      assert Gens.walk_order() == [2, 1]
      ServiceConfig.put_override(:kwsearch_read_gen, 1)

      # Gen 1 has no cursor yet: its walk runs first (gen 1 is served, so a
      # full walk with no rebuilt); gen 2 waits for a later run.
      assert {:ok, _} = perform_job(ReconcileKeywordIndex, %{})
      bulks = drain(:bulk)
      assert bulks != [] and Enum.all?(bulks, &match?({:bulk, 1, _}, &1))
      refute_received {:rebuilt, _, _}
      assert Cursor.get("keyword_reconcile:g2") == nil
    end
  end

  describe "reads" do
    test "searches read the generation :kwsearch_read_gen names; epochs are per generation", %{
      kw: kw,
      user: user,
      vault: vault
    } do
      kwsearch(kw)
      assert {:ok, []} = Client.search(to_string(user.id), [vault.id], [7], limit: 5)
      assert_received {:search, 1}

      ServiceConfig.put_override(:kwsearch_write_gens, "1,2")
      ServiceConfig.put_override(:kwsearch_read_gen, 2)
      assert {:ok, []} = Client.search(to_string(user.id), [vault.id], [7], limit: 5)
      assert_received {:search, 2}

      assert Client.epoch(1) == {:ok, %{id: "e1", rebuilding: false}}
      assert Client.epoch(2) == {:ok, %{id: "e2", rebuilding: true}}
      assert Client.epoch(3) == {:error, :kwsearch_no_gen}
    end
  end

  describe "read rollback" do
    # Rollback by `:kwsearch_read_gen` alone after gen 1 left
    # `:kwsearch_write_gens`: kwsearch still serves gen 1 under its finished
    # epoch, but it got no write or delete since, so the search must fall
    # back rather than read it.
    test "a read generation that is no longer written is never read", %{
      kw: kw,
      user: user,
      vault: vault
    } do
      kwsearch(kw)
      ServiceConfig.put_override(:kwsearch_write_gens, "2")
      ServiceConfig.put_override(:kwsearch_read_gen, 1)

      assert {:error, :kwsearch_gen_not_written} =
               Client.search(to_string(user.id), [vault.id], [7], limit: 5)

      refute_received {:search, _}

      ServiceConfig.put_override(:kwsearch_read_gen, 2)
      assert {:ok, []} = Client.search(to_string(user.id), [vault.id], [7], limit: 5)
      assert_received {:search, 2}
    end
  end

  defp perform_job(worker, args), do: Oban.Testing.perform_job(worker, args, repo: Repo)
end
