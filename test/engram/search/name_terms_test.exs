defmodule Engram.Search.NameTermsTest do
  @moduledoc """
  S1, the Postgres name leg (`Engram.Search.NameTerms`). After a rename the
  Qdrant vectors keep the old title and folder words (R3a writes nothing to
  Qdrant on rename), so here Qdrant answers NOTHING for the new name unless a
  test says otherwise: a hit can only come from the leg.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.RlsCase
  import ExUnit.CaptureLog

  alias Engram.Bookkeeping.Drain
  alias Engram.Crypto
  alias Engram.Crypto.DekCache
  alias Engram.Crypto.UserDekRotation
  alias Engram.DataMigrations
  alias Engram.DataMigrations.NameTerms, as: Ledger
  alias Engram.Folders.Folder
  alias Engram.Notes
  alias Engram.QueryPlan
  alias Engram.QueryRecorder
  alias Engram.Repo
  alias Engram.Search
  alias Engram.Search.NameTerms
  alias Engram.Search.NameTerms.Row
  alias Engram.ServiceConfig
  alias Engram.StalledDekLoad
  alias Engram.Test.{FakePressure, LogCapture}
  alias Engram.Workers.BackfillNameTerms

  defmodule ScopeFilter do
    @moduledoc false
    # The note-filter seam: the test process names the in-scope note ids.
    @keys ~w(folder tags type)a
    def any?(opts), do: Enum.any?(opts, fn {k, v} -> k in @keys and v not in [nil, [], ""] end)

    def resolve(_user, _vaults, _filter, opts) do
      ids = Process.get(:in_scope, [])

      case Keyword.get(opts, :within) do
        nil -> {:ok, {:ids, ids}}
        within -> {:ok, {:ids, Enum.filter(within, &(&1 in ids))}}
      end
    end
  end

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    Engram.Cache.clear_local(:note_id_filter)
    on_exit(fn -> Engram.Cache.clear_local(:note_id_filter) end)
    test_pid = self()
    {:ok, answer} = Agent.start_link(fn -> [] end)

    # Every ranked query: the points the test put in `answer` (none by default).
    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
      send(test_pid, :qdrant_called)
      points = Agent.get(answer, & &1)
      json(conn, %{"result" => %{"points" => points}})
    end)

    Bypass.stub(bypass, "POST", "/collections/engram_notes/points/scroll", fn conn ->
      json(conn, %{"result" => %{"points" => [], "next_page_offset" => nil}})
    end)

    Bypass.stub(bypass, "GET", "/collections/engram_notes", fn conn ->
      json(conn, %{
        "status" => "ok",
        "result" => %{"status" => "green", "payload_schema" => %{"n" => %{"data_type" => "uuid"}}}
      })
    end)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Names", Ecto.UUID.generate())
    %{user: user, vault: vault, bypass: bypass, answer: answer}
  end

  defp json(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(body))
  end

  defp write!(user, vault, path, content \\ "lab results") do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    note
  end

  # A note as the index pass leaves it: a chunk point and its name terms.
  defp indexed!(user, note) do
    point = Ecto.UUID.generate()
    Engram.Fixtures.insert_chunk!(user, note, point, text: "lab results", heading: "")
    :ok = NameTerms.on_note_written(user, note)
    point
  end

  defp keyword(user, vault, query, opts \\ []) do
    {:ok, hits} =
      Search.search(user, vault, query, Keyword.merge([mode: :keyword, limit: 5], opts))

    hits
  end

  defp rows(ref_id) do
    Repo.all(from(r in Row, where: r.ref_id == ^ref_id), skip_tenant_check: true)
  end

  defp stamp(note_id) do
    Repo.query!("SELECT name_terms_stamp FROM notes WHERE id = $1", [Ecto.UUID.dump!(note_id)]).rows
    |> hd()
    |> hd()
  end

  defp dead_rows!(user, vault, dim, n) do
    rows =
      for _ <- 1..n,
          do: %{
            vault_id: vault.id,
            dim: dim,
            ref_kind: 0,
            # All after any live note's id: the scan reads newest first.
            ref_id: "ffffffff-" <> String.slice(Ecto.UUID.generate(), 9..-1//1),
            user_id: user.id
          }

    {:ok, _} = Repo.with_tenant(user.id, fn -> Repo.insert_all(Row, rows) end)
  end

  defp tenant(user, fun) do
    {:ok, result} = Repo.with_tenant(user.id, fun)
    result
  end

  describe "the leg finds renamed names" do
    test "a renamed note is found by its NEW title though Qdrant holds the old one", ctx do
      note = write!(ctx.user, ctx.vault, "Health/Iron.md")
      point = indexed!(ctx.user, note)

      {:ok, renamed} =
        Notes.rename_note(ctx.user, ctx.vault, "Health/Iron.md", "Health/Ferritin Levels.md")

      assert renamed.id == note.id

      hits = keyword(ctx.user, ctx.vault, "ferritin")
      assert_received :qdrant_called
      assert Enum.map(hits, & &1.qdrant_id) == [point]
      assert hd(hits).source_path == "Health/Ferritin Levels.md"

      # The old name's terms are gone: only that note's rows were replaced.
      assert keyword(ctx.user, ctx.vault, "iron") == []
    end

    test "the leg is on before the backfill has finished", ctx do
      note = write!(ctx.user, ctx.vault, "Iron.md")
      point = indexed!(ctx.user, note)
      _other = write!(ctx.user, ctx.vault, "Unwritten.md")
      {:ok, _} = Notes.rename_note(ctx.user, ctx.vault, "Iron.md", "Ferritin.md")

      refute Ledger.done?()
      assert Enum.map(keyword(ctx.user, ctx.vault, "ferritin"), & &1.qdrant_id) == [point]
    end

    test "a renamed folder is found by its new name, through notes at any depth", ctx do
      a = write!(ctx.user, ctx.vault, "Projects/a.md")
      b = write!(ctx.user, ctx.vault, "Projects/Deep/Deeper/b.md")
      pa = indexed!(ctx.user, a)
      pb = indexed!(ctx.user, b)

      assert {:ok, _} = Notes.rename_folder(ctx.user, ctx.vault, "Projects", "Zanzibar")

      assert keyword(ctx.user, ctx.vault, "zanzibar") |> Enum.map(& &1.qdrant_id) |> Enum.sort() ==
               Enum.sort([pa, pb])

      # The old folder name no longer matches through name_terms.
      assert keyword(ctx.user, ctx.vault, "projects") == []
    end

    test "the name_terms_search override turns the leg off", ctx do
      note = write!(ctx.user, ctx.vault, "Ferritin.md")
      indexed!(ctx.user, note)
      ServiceConfig.put_override(:name_terms_search, false)
      assert keyword(ctx.user, ctx.vault, "ferritin") == []
    end

    test "a filtered search keeps every in-scope Qdrant hit", ctx do
      ServiceConfig.put_override(:note_filter, ScopeFilter)

      in_scope =
        for i <- 1..5 do
          note = write!(ctx.user, ctx.vault, "In/n#{i}.md")
          {note, indexed!(ctx.user, note)}
        end

      # Ten out-of-scope notes the name leg matches.
      for i <- 1..10, do: indexed!(ctx.user, write!(ctx.user, ctx.vault, "Out/zeta #{i}.md"))

      Process.put(:in_scope, Enum.map(in_scope, &elem(&1, 0).id))

      Agent.update(ctx.answer, fn _ ->
        for {{_n, p}, i} <- Enum.with_index(in_scope), do: %{"id" => p, "score" => 10 - i}
      end)

      hits = keyword(ctx.user, ctx.vault, "zeta", folder: "In")

      assert Enum.map(hits, & &1.qdrant_id) == Enum.map(in_scope, &elem(&1, 1))
    end
  end

  describe "match gate: a name must hold every non-stopword query word" do
    # Shapes from the R10.1 eval (reports/2026-10-18-qdrant-eval/r10-name-queries.jsonl).
    test "a stopword-heavy query does not lift a name that shares only stopwords", ctx do
      indexed!(ctx.user, write!(ctx.user, ctx.vault, "To Do.md"))
      content = write!(ctx.user, ctx.vault, "Travel/itinerary.md", "how we plan the trip")
      point = indexed!(ctx.user, content)
      Agent.update(ctx.answer, fn _ -> [%{"id" => point, "score" => 9.0}] end)

      assert Enum.map(keyword(ctx.user, ctx.vault, "how to plan the trip"), & &1.qdrant_id) ==
               [point]
    end

    test "a query of only stopwords matches only an exact name", ctx do
      about = indexed!(ctx.user, write!(ctx.user, ctx.vault, "About.md"))
      indexed!(ctx.user, write!(ctx.user, ctx.vault, "About this.md"))
      indexed!(ctx.user, write!(ctx.user, ctx.vault, "About/inside.md"))

      assert [%{qdrant_id: ^about, via: :name}] =
               NameTerms.recall(ctx.user, {:vault, ctx.vault}, "About")
    end

    test "a word matches its raw form or its stem: inflections find each other", ctx do
      note = indexed!(ctx.user, write!(ctx.user, ctx.vault, "Meeting note.md"))
      plan = indexed!(ctx.user, write!(ctx.user, ctx.vault, "Plan.md"))

      assert [%{qdrant_id: ^note}] =
               NameTerms.recall(ctx.user, {:vault, ctx.vault}, "meeting notes")

      assert [%{qdrant_id: ^plan}] = NameTerms.recall(ctx.user, {:vault, ctx.vault}, "plans")
    end

    test "a one-letter piece of an apostrophe split is not required: o'clock", ctx do
      five = indexed!(ctx.user, write!(ctx.user, ctx.vault, "Five o'clock.md"))
      indexed!(ctx.user, write!(ctx.user, ctx.vault, "Five O ring.md"))

      assert [%{qdrant_id: ^five}] =
               NameTerms.recall(ctx.user, {:vault, ctx.vault}, "five o'clock")
    end

    test "matches come newest first", ctx do
      old = write!(ctx.user, ctx.vault, "Zebra one.md")
      new = write!(ctx.user, ctx.vault, "Zebra two.md")
      for n <- [old, new], do: :ok = NameTerms.on_note_written(ctx.user, n)
      {:ok, fk} = Crypto.dek_filter_key(ctx.user)

      assert tenant(ctx.user, fn ->
               NameTerms.hits([ctx.vault.id], NameTerms.query_terms("zebra", fk), 0)
             end) == [new.id, old.id]
    end

    test "a partial-word overlap returns nothing", ctx do
      indexed!(ctx.user, write!(ctx.user, ctx.vault, "Sync encryption.md"))
      indexed!(ctx.user, write!(ctx.user, ctx.vault, "Regions/notes.md"))
      assert NameTerms.recall(ctx.user, {:vault, ctx.vault}, "sync regions") == []
    end

    test "a name holding every word is recalled, stopwords in the query ignored", ctx do
      point =
        indexed!(ctx.user, write!(ctx.user, ctx.vault, "Files/Symbolic links and junctions.md"))

      _partial = indexed!(ctx.user, write!(ctx.user, ctx.vault, "Symbolic links.md"))

      assert [%{qdrant_id: ^point, via: :name}] =
               NameTerms.recall(ctx.user, {:vault, ctx.vault}, "junctions and the symbolic links")

      assert Enum.map(
               keyword(ctx.user, ctx.vault, "symbolic links and junctions"),
               & &1.qdrant_id
             )
             |> hd() == point
    end

    test "an exact filename gets the top slot", ctx do
      exact = indexed!(ctx.user, write!(ctx.user, ctx.vault, "Refund policy.md"))
      other = indexed!(ctx.user, write!(ctx.user, ctx.vault, "Billing/terms.md", "refund policy"))

      Agent.update(ctx.answer, fn _ ->
        [%{"id" => other, "score" => 9.0}, %{"id" => exact, "score" => 5.0}]
      end)

      assert hd(keyword(ctx.user, ctx.vault, "refund policy")).qdrant_id == exact
    end

    test "a contraction's fragment is not required: \"Alex's notes\" finds both spellings",
         ctx do
      plain = indexed!(ctx.user, write!(ctx.user, ctx.vault, "Alex notes.md"))
      quoted = indexed!(ctx.user, write!(ctx.user, ctx.vault, "Alex's notes.md"))

      got = NameTerms.recall(ctx.user, {:vault, ctx.vault}, "Alex's notes")
      assert got |> Enum.map(& &1.qdrant_id) |> Enum.sort() == Enum.sort([plain, quoted])
    end

    test ~s(a contraction matches its joined spelling: "don't panic" finds "Dont panic"),
         ctx do
      point = indexed!(ctx.user, write!(ctx.user, ctx.vault, "Dont panic.md"))

      assert [%{qdrant_id: ^point}] =
               NameTerms.recall(ctx.user, {:vault, ctx.vault}, "don't panic")
    end

    test "a single character outside a contraction stays required: Part 2 is not Part 3",
         ctx do
      indexed!(ctx.user, write!(ctx.user, ctx.vault, "Part 3.md"))
      assert NameTerms.recall(ctx.user, {:vault, ctx.vault}, "Part 2") == []
    end

    test "a folder must hold every word too", ctx do
      indexed!(ctx.user, write!(ctx.user, ctx.vault, "Sync/a.md"))
      inside = indexed!(ctx.user, write!(ctx.user, ctx.vault, "Sync regions/b.md"))

      assert [%{qdrant_id: ^inside, via: :folder}] =
               NameTerms.recall(ctx.user, {:vault, ctx.vault}, "sync regions")
    end
  end

  describe "dead refs" do
    test "a trashed note never surfaces, and its delete hook drops its rows", ctx do
      note = write!(ctx.user, ctx.vault, "Ferritin.md")
      indexed!(ctx.user, note)
      assert rows(note.id) != []

      :ok = Notes.delete_note(ctx.user, ctx.vault, "Ferritin.md")
      # Rows still there (the delete job has not run): the read skips them.
      assert keyword(ctx.user, ctx.vault, "ferritin") == []

      :ok = NameTerms.on_note_deleted(ctx.user.id, note.id)
      assert rows(note.id) == []
      assert stamp(note.id) == nil
    end

    test "a purged note never surfaces, and the drain sweeps its orphan rows", ctx do
      note = write!(ctx.user, ctx.vault, "Ferritin.md")
      indexed!(ctx.user, note)
      Repo.query!("DELETE FROM notes WHERE id = $1", [Ecto.UUID.dump!(note.id)])

      assert NameTerms.recall(ctx.user, {:vault, ctx.vault}, "ferritin") == []
      assert %{name_terms_orphans: removed} = Drain.run()
      assert removed > 0
      assert rows(note.id) == []
    end

    test "a live renamed note surfaces though 600 dead rows share its term", ctx do
      {:ok, fk} = Crypto.dek_filter_key(ctx.user)
      [dim] = NameTerms.dims(["common"], fk)
      note = write!(ctx.user, ctx.vault, "Old.md")
      point = indexed!(ctx.user, note)
      {:ok, _} = Notes.rename_note(ctx.user, ctx.vault, "Old.md", "common.md")
      dead_rows!(ctx.user, ctx.vault, dim, 600)

      assert [%{qdrant_id: ^point}] = NameTerms.recall(ctx.user, {:vault, ctx.vault}, "common")
      # Through the postings, not only the exact-filename probe.
      nid = note.id
      assert [^nid] = tenant(ctx.user, fn -> NameTerms.hits([ctx.vault.id], [dim], 0) end)
    end

    test "3,000 dead rows: the scan stops at its cap, counts it, and the sweep restores recall",
         ctx do
      {:ok, fk} = Crypto.dek_filter_key(ctx.user)
      [dim] = NameTerms.dims(["common"], fk)
      note = write!(ctx.user, ctx.vault, "common.md")
      point = indexed!(ctx.user, note)
      dead_rows!(ctx.user, ctx.vault, dim, 3_000)

      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        "#{inspect(ref)}",
        [:engram, :search, :name_terms, :scan_capped],
        fn _e, m, meta, _ -> send(test_pid, {ref, m, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("#{inspect(ref)}") end)

      # Honest limit: 2,000 postings scanned, all dead, before the live one.
      # Bounded and counted; the note's exact-filename probe still finds it.
      assert [%{qdrant_id: ^point}] = NameTerms.recall(ctx.user, {:vault, ctx.vault}, "common")
      assert_received {^ref, %{count: 1}, %{kind: 0}}
      assert tenant(ctx.user, fn -> NameTerms.hits([ctx.vault.id], [dim], 0) end) == []

      # The orphan sweep removes the dead rows; the term reads the note again.
      sweep = fn sweep, after_id ->
        case tenant(ctx.user, fn -> NameTerms.sweep_orphans(Repo, after_id) end) do
          {4_000, last, _} -> sweep.(sweep, last)
          _ -> :ok
        end
      end

      sweep.(sweep, nil)
      assert tenant(ctx.user, fn -> NameTerms.hits([ctx.vault.id], [dim], 0) end) == [note.id]
    end
  end

  describe "bounds" do
    test "33 distinct terms write 32 rows", ctx do
      words = for i <- 1..33, do: "w#{i}x"
      note = write!(ctx.user, ctx.vault, Enum.join(words, " ") <> ".md", "")
      :ok = NameTerms.on_note_written(ctx.user, note)

      assert length(rows(note.id)) == NameTerms.max_terms()
      assert NameTerms.max_terms() == 32
    end

    test "a query reads at most 16 terms", ctx do
      words = for c <- ?a..?t, do: "q" <> <<c>>
      # Holds the first 16 words only: the 17th to 20th are past the cap.
      first16 = write!(ctx.user, ctx.vault, Enum.join(Enum.take(words, 16), " ") <> ".md")
      first15 = write!(ctx.user, ctx.vault, Enum.join(Enum.take(words, 15), " ") <> ".md")
      p16 = indexed!(ctx.user, first16)
      indexed!(ctx.user, first15)

      {:ok, fk} = Crypto.dek_filter_key(ctx.user)
      assert length(NameTerms.dims([Enum.join(words, " ")], fk, 16)) == 16

      assert [%{qdrant_id: ^p16}] =
               NameTerms.recall(ctx.user, {:vault, ctx.vault}, Enum.join(words, " "))
    end

    test "a crafted query stays at 32 terms or fewer (16 words, 4 forms a word)", ctx do
      {:ok, fk} = Crypto.dek_filter_key(ctx.user)
      pieces = Enum.map_join(1..40, "-", &"w#{&1}x")
      query = Enum.map_join(1..16, " ", &"z#{&1} z'#{pieces}")

      terms = NameTerms.query_terms(query, fk)
      assert length(List.flatten(terms)) <= 32
      assert Enum.all?(terms, &(length(&1) <= 4))
    end

    test "a term with more than 500 live postings reads 500; a rarer word drives the match",
         ctx do
      {:ok, fk} = Crypto.dek_filter_key(ctx.user)
      [beta] = NameTerms.dims(["beta"], fk)
      b_dims = NameTerms.dims(["beta yak"], fk)

      # The target, then 501 live fillers on `beta` (UUIDv7: every filler
      # is newer, so the newest-first scan reads them first).
      b = write!(ctx.user, ctx.vault, "beta yak.md")
      :ok = NameTerms.on_note_written(ctx.user, b)
      postings!(ctx.user, ctx.vault, beta, 501)
      hits = &tenant(ctx.user, fn -> NameTerms.hits([ctx.vault.id], &1, 0) end)

      # `beta` alone: its 500 live postings stop before the target.
      beta_hits = hits.([beta])
      refute b.id in beta_hits
      assert length(beta_hits) == 50

      # `beta yak`: the rarest word (`yak`, one posting) drives, `beta` is
      # checked on the target's own key, so the 501 fillers never count.
      assert hits.(b_dims) == [b.id]
    end

    test "folder postings have their own budget", ctx do
      {:ok, fk} = Crypto.dek_filter_key(ctx.user)
      [dim] = NameTerms.dims(["Zanzibar"], fk)
      # 600 notes' postings on the same word, before the folder's in time.
      postings!(ctx.user, ctx.vault, dim, 600)
      note = write!(ctx.user, ctx.vault, "Zanzibar/inside.md")
      point = indexed!(ctx.user, note)

      assert [_folder] = tenant(ctx.user, fn -> NameTerms.hits([ctx.vault.id], [dim], 1) end)

      assert point in Enum.map(
               NameTerms.recall(ctx.user, {:vault, ctx.vault}, "zanzibar"),
               & &1.id
             )
    end

    test "a folder reaches at most 50 notes, newest first", ctx do
      notes = for i <- 1..60, do: write!(ctx.user, ctx.vault, "Bulk/n#{i}.md")

      [folder] =
        Repo.all(from(f in Folder, where: f.user_id == ^ctx.user.id), skip_tenant_check: true)

      got = tenant(ctx.user, fn -> NameTerms.under_folders([ctx.vault.id], [folder.id]) end)

      assert got == notes |> Enum.map(& &1.id) |> Enum.sort(:desc) |> Enum.take(50)
    end

    test "a move keeps the basename and writes no name terms", ctx do
      note = write!(ctx.user, ctx.vault, "A/x.md")
      # The target folder exists already: creating it would write its terms.
      write!(ctx.user, ctx.vault, "B/other.md")
      :ok = NameTerms.on_note_written(ctx.user, note)
      before = {rows(note.id), stamp(note.id)}

      {{:ok, _}, queries} =
        QueryRecorder.record(fn -> Notes.rename_note(ctx.user, ctx.vault, "A/x.md", "B/x.md") end)

      refute Enum.any?(queries, &(&1.sql =~ ~r/(INSERT INTO|DELETE FROM) "name_terms"/))
      refute Enum.any?(queries, &(&1.sql =~ ~r/"name_terms_stamp" =/))
      assert {rows(note.id), stamp(note.id)} == before
    end

    test "inside a transaction a failing write rolls back only itself", ctx do
      note = write!(ctx.user, ctx.vault, "Ferritin.md")
      # A vault that does not exist: the term insert violates its foreign key.
      bad = %{note | vault_id: Ecto.UUID.generate()}

      {:ok, :alive} =
        Repo.with_tenant(ctx.user.id, fn ->
          :ok = NameTerms.on_note_written(ctx.user, bad)
          %{rows: [[1]]} = Repo.query!("SELECT 1")
          :alive
        end)
    end
  end

  describe "query plans (index-bounded)" do
    # The postings key, `(vault_id, dim, ref_kind, ref_id)`: the primary key,
    # or `name_terms_key_cover` (the same unique key with `user_id`, SQL
    # phase 2 T1a), which T2 makes the primary key. Without RLS either can
    # serve a read; under RLS only the cover is index-only.
    @key "name_terms_(pkey|key_cover)"

    setup ctx do
      for i <- 1..50,
          do: indexed!(ctx.user, write!(ctx.user, ctx.vault, "P#{rem(i, 5)}/n#{i}.md"))

      # Realistic folder statistics: many folders under a few parents.
      {:ok, _} =
        Repo.with_tenant(ctx.user.id, fn ->
          Engram.Folders.Rows.ensure_all(
            ctx.user,
            ctx.vault.id,
            for(i <- 1..300, do: "Q#{rem(i, 3)}/f#{i}")
          )
        end)

      :ok
    end

    test "postings are scanned newest first: a backward primary-key scan, no sort", ctx do
      plan =
        plan(NameTerms.counts_query([ctx.vault.id, Ecto.UUID.generate()], [1, 2], 0), [
          "name_terms"
        ])

      assert plan =~ ~r/Index Only Scan Backward using #{@key}/, plan
      refute plan =~ "Sort", plan
    end

    # Spec A4 (SQL phase 2 T1a): under RLS the policy needs `user_id`, which
    # `name_terms_pkey` lacks, so each posting was a heap fetch (prod
    # 2026-12-12: 1,894 buffers for 2,000 postings, ~1.2 s cold).
    # `name_terms_key_cover` includes it: the backward scan is index-only.
    # Planned as a vacuumed prod table (a sandbox heap is never all-visible).
    test "under RLS postings are read index-only on name_terms_key_cover", ctx do
      {sql, params} = Repo.to_sql(:all, NameTerms.counts_query([ctx.vault.id], [1, 2], 0))
      QueryPlan.vacuumed!(["name_terms"])
      plans = QueryPlan.rls_plans(ctx.user.id, sql, params, analyze: false, bitmapscan: false)

      for {_kind, plan} <- plans,
          do: assert(plan =~ "Index Only Scan Backward using name_terms_key_cover", plan)
    end

    test "the rarest term is picked by bounded counts on the primary key", ctx do
      for kind <- [0, 1] do
        plan = plan(NameTerms.counts_query([ctx.vault.id], [1, 2], kind), ["name_terms"])
        assert plan =~ ~r/using #{@key} on/, plan
        assert plan =~ "Limit", plan
        refute plan =~ "Seq Scan", plan
      end
    end

    test "postings of the rarest term: each ref probed by its key, every other term by the key index",
         ctx do
      # A vault of 50 notes is read whole through `notes_recent_index` for the
      # cost of one probe (19.59 against 19.52).
      Engram.Fixtures.insert_notes!(ctx.user, ctx.vault, for(_ <- 1..500, do: build(:note)),
        folders: 50
      )

      for {kind, ref_pkey} <- [{0, "notes_pkey"}, {1, "folders_pkey"}] do
        plan =
          plan(NameTerms.hits_query([ctx.vault.id], [1], [1, 2], [0, 1], kind), [
            "name_terms",
            "notes",
            "folders"
          ])

        assert plan =~ ~r/#{@key}/, plan
        assert plan =~ ref_pkey, plan
        assert plan =~ "Limit", plan
        refute plan =~ "Seq Scan", plan
      end
    end

    test "folder notes: the module's query reads notes_folder_ref_live_id backward, no sort",
         ctx do
      tree = [{Ecto.UUID.generate(), ctx.vault.id}]
      plan = plan(NameTerms.under_folders_query(tree), ["notes"])
      assert plan =~ "using notes_folder_ref_live_id on", plan
      # Per folder: a backward index read, no sort of the folder's notes.
      assert plan =~ "Index Only Scan Backward using notes_folder_ref_live_id", plan
    end

    test "the descendant walk reads folders_live_parent_id per parent", ctx do
      frontier = [{Ecto.UUID.generate(), ctx.vault.id}]
      plan = plan(NameTerms.children_query(frontier, 200), ["folders"])
      assert plan =~ "using folders_live_parent_id on", plan
      assert plan =~ "Limit", plan
    end

    test "the first chunk is one LIMIT 1 probe on a (note_id, position) index" do
      plan = plan(NameTerms.first_points_query([Ecto.UUID.generate()]), ["chunk_points"])

      assert plan =~ ~r/chunk_points_note_(id_position_index|position_cover) on chunk_points/,
             plan

      assert plan =~ "Limit", plan
    end

    test "an orphan page is a bounded range read of name_terms_ref" do
      plan = plan(NameTerms.orphan_page_query(Ecto.UUID.generate()), ["name_terms"])
      assert plan =~ "using name_terms_ref on", plan
      assert plan =~ "Limit", plan
      refute plan =~ "HashAggregate", plan
    end
  end

  describe "self-heal and rotation" do
    test "the backfill chain heals refs a previous release left unwritten, then the ledger closes",
         ctx do
      note = write!(ctx.user, ctx.vault, "Inbox/Ferritin.md")
      assert rows(note.id) == []

      assert {:more, _} = Ledger.run_pass()
      assert [%{args: args}] = all_enqueued(worker: BackfillNameTerms)
      # Each hop is taken off the queue first, as Oban does, so its successor
      # is not a unique conflict.
      Repo.delete_all(Oban.Job)
      assert :ok = perform_job(BackfillNameTerms, Map.put(args, "pause_ms", 0))
      [%{args: next}] = all_enqueued(worker: BackfillNameTerms)
      assert next["table"] == "folders"
      Repo.delete_all(Oban.Job)
      assert :ok = perform_job(BackfillNameTerms, Map.put(next, "pause_ms", 0))
      assert all_enqueued(worker: BackfillNameTerms) == []

      assert rows(note.id) != []
      assert :done = Ledger.run_pass()
    end

    test "a hop stops on its time budget and resumes at its cursor", ctx do
      for i <- 1..3, do: write!(ctx.user, ctx.vault, "n#{i}.md")

      :ok = perform_job(BackfillNameTerms, %{"table" => "notes", "hop_ms" => 0, "pause_ms" => 0})

      assert [%{args: %{"after" => after_id, "table" => "notes"}}] =
               all_enqueued(worker: BackfillNameTerms)

      assert is_binary(after_id)
    end

    test "a previous-release write (no terms, stale stamp) is healed by the drain", ctx do
      note = write!(ctx.user, ctx.vault, "Iron.md")
      :ok = NameTerms.on_note_written(ctx.user, note)
      :ok = DataMigrations.mark_done(Ledger.name(), Ledger.version())

      Repo.query!("UPDATE notes SET name_terms_stamp = NULL WHERE id = $1", [
        Ecto.UUID.dump!(note.id)
      ])

      Repo.query!("DELETE FROM name_terms WHERE ref_id = $1", [Ecto.UUID.dump!(note.id)])

      assert ctx.user.id in Drain.candidates(:name_terms)
      assert %{name_terms: 1} = Drain.run()
      refute ctx.user.id in Drain.candidates(:name_terms)
      assert rows(note.id) != []
    end

    test "DEK rotation rewrites the user's rows under the new key", ctx do
      note = write!(ctx.user, ctx.vault, "Folder One/Ferritin.md")
      :ok = NameTerms.on_note_written(ctx.user, note)
      before = rows(note.id) |> Enum.map(& &1.dim) |> Enum.sort()
      assert before != []

      assert :ok = UserDekRotation.rotate_user(ctx.user.id)

      user = Engram.Accounts.get_user_uncached(ctx.user.id)
      {:ok, fk} = Crypto.dek_filter_key(user)
      expected = NameTerms.dims(["Ferritin", "Ferritin"], fk) |> Enum.sort()

      assert rows(note.id) |> Enum.map(& &1.dim) |> Enum.sort() == expected
      refute expected == before

      folder_dims =
        from(r in Row, where: r.ref_kind == 1 and r.user_id == ^user.id, select: r.dim)
        |> Repo.all(skip_tenant_check: true)
        |> Enum.sort()

      assert folder_dims == Enum.sort(NameTerms.dims(["Folder One"], fk))
      refute ctx.user.id in Drain.candidates(:name_terms)
    end
  end

  describe "ranking: folder recall never floods a page" do
    test "searching a folder's name: a content match ranks first, folder notes take at most 5 slots",
         ctx do
      for i <- 1..8, do: indexed!(ctx.user, write!(ctx.user, ctx.vault, "Projects/n#{i}.md"))
      content = write!(ctx.user, ctx.vault, "Other/meeting.md", "the projects we run")
      point = indexed!(ctx.user, content)
      Agent.update(ctx.answer, fn _ -> [%{"id" => point, "score" => 9.0}] end)

      hits = keyword(ctx.user, ctx.vault, "projects", limit: 10)

      assert hd(hits).qdrant_id == point
      assert length(hits) == 1 + 5
      assert NameTerms.weights() == %{title: 1.0, folder: 0.5, folder_slots: 5}
    end

    test "the folder slots are a service knob", ctx do
      for i <- 1..3, do: indexed!(ctx.user, write!(ctx.user, ctx.vault, "Projects/n#{i}.md"))
      ServiceConfig.put_override(:name_terms_folder_slots, 0)
      assert keyword(ctx.user, ctx.vault, "projects", limit: 10) == []
    end
  end

  describe "the backfill always closes" do
    test "a row whose stored hmac disagrees with its name is still written and stamped", ctx do
      note = write!(ctx.user, ctx.vault, "Drift.md")

      Repo.query!("UPDATE notes SET basename_hmac = $2 WHERE id = $1", [
        Ecto.UUID.dump!(note.id),
        :crypto.strong_rand_bytes(32)
      ])

      run_chain!()

      assert rows(note.id) != []
      assert :done = Ledger.run_pass()
    end

    test "a user with no DEK is skipped and stamped, and the ledger closes", ctx do
      note = write!(ctx.user, ctx.vault, "Keyless.md")

      Repo.query!("UPDATE users SET encrypted_dek = NULL WHERE id = $1", [
        Ecto.UUID.dump!(ctx.user.id)
      ])

      DekCache.invalidate(ctx.user.id)

      run_chain!()

      assert <<0, _::binary>> = stamp(note.id)
      assert :done = Ledger.run_pass()
    end

    test "a complete walk that fixed nothing closes the ledger, the drain takes the rest",
         ctx do
      note = write!(ctx.user, ctx.vault, "Stuck.md")
      :ok = Ledger.walked(0)
      assert :done = Ledger.run_pass()
      assert all_enqueued(worker: BackfillNameTerms) == []

      :ok = DataMigrations.mark_done(Ledger.name(), Ledger.version())
      assert %{name_terms: 1} = Drain.run()
      assert rows(note.id) != []
    end

    test "a wrapped key no provider can read is skipped and stamped, and the ledger closes",
         ctx do
      note = write!(ctx.user, ctx.vault, "Corrupt.md")

      # Not a blob shape any provider reads: permanent (:unrecognised_blob).
      Repo.query!("UPDATE users SET encrypted_dek = $2 WHERE id = $1", [
        Ecto.UUID.dump!(ctx.user.id),
        <<5, 5, 5, 5, 5, 5, 5, 5, 5, 5>>
      ])

      DekCache.invalidate(ctx.user.id)
      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        "#{inspect(ref)}",
        [:engram, :name_terms, :skipped],
        fn _e, m, meta, _ -> send(test_pid, {ref, m, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("#{inspect(ref)}") end)

      run_chain!()

      assert <<0, _::binary>> = stamp(note.id)
      assert_received {^ref, %{count: 1}, %{reason: :unrecognised_blob}}
      assert :done = Ledger.run_pass()
    end

    test "a transient key error leaves the rows stale and unstamped; a later pass heals them",
         ctx do
      note = write!(ctx.user, ctx.vault, "Throttled.md")
      {:ok, dek} = Crypto.get_dek(ctx.user)
      token = StalledDekLoad.stall!(ctx.user.id)

      ref = make_ref()
      test_pid = self()

      :telemetry.attach_many(
        "#{inspect(ref)}",
        [[:engram, :name_terms, :deferred], [:engram, :name_terms, :skipped]],
        fn e, m, meta, _ -> send(test_pid, {ref, e, m, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("#{inspect(ref)}") end)

      run_chain!()

      assert stamp(note.id) == nil
      assert rows(note.id) == []

      assert_received {^ref, [:engram, :name_terms, :deferred], %{count: 1},
                       %{reason: :dek_load_timeout}}

      refute_received {^ref, [:engram, :name_terms, :skipped], _, _}

      # The key loads again: the drain retries the still-stale rows.
      _ = DekCache.put_if_claimed(ctx.user.id, token, dek)
      :ok = DataMigrations.mark_done(Ledger.name(), Ledger.version())
      assert %{name_terms: 1} = Drain.run()
      assert <<1, _::binary>> = stamp(note.id)
      assert rows(note.id) != []
    end

    test "only a missing user, a missing DEK or an unreadable blob parks" do
      assert Crypto.key_outcome(nil) == :park

      for reason <- [:no_dek, :unrecognised_blob, :malformed_wrapped_blob],
          do: assert(Crypto.key_outcome({:error, reason}) == :park)

      for reason <- [
            :invalid_wrapping,
            :kms_throttled,
            :kms_access_denied,
            :kms_key_not_found,
            :dek_load_timeout,
            :dek_load_contended,
            {:kms_decrypt_failed, :econnrefused}
          ],
          do: assert(Crypto.key_outcome({:error, reason}) == :later)
    end

    test "the kill switch stops a running chain at its next window", ctx do
      note = write!(ctx.user, ctx.vault, "Paused.md")
      ServiceConfig.put_override(:name_terms_backfill, false)
      :ok = perform_job(BackfillNameTerms, %{"table" => "notes", "pause_ms" => 0})
      assert all_enqueued(worker: BackfillNameTerms) == []
      assert rows(note.id) == []
    end

    test "a hop heals at most name_terms_backfill_max_rows refs (one window past it at most)",
         ctx do
      notes = for i <- 1..5, do: write!(ctx.user, ctx.vault, "cap#{i}.md")
      ServiceConfig.put_override(:name_terms_backfill_max_rows, 2)

      :ok =
        perform_job(BackfillNameTerms, %{
          "table" => "notes",
          "pause_ms" => 0,
          "batch_size" => 2
        })

      assert Enum.count(notes, &(rows(&1.id) != [])) == 2

      assert [%{args: %{"table" => "notes", "after" => after_id, "fixed" => 2}}] =
               all_enqueued(worker: BackfillNameTerms)

      assert is_binary(after_id)
    end

    test "a hop keeps to name_terms_backfill_writes_per_s", ctx do
      notes = for i <- 1..3, do: write!(ctx.user, ctx.vault, "rate#{i}.md")
      ServiceConfig.put_override(:name_terms_backfill_writes_per_s, 2)

      {us, :ok} =
        :timer.tc(fn ->
          perform_job(BackfillNameTerms, %{"table" => "notes", "pause_ms" => 0})
        end)

      assert Enum.all?(notes, &(rows(&1.id) != []))
      # 3 refs at 2 a second: the window is followed by a 1.5 s wait.
      assert div(us, 1000) >= 1_500
    end

    test "a hop the row cap stops still keeps to the ceiling before its successor", ctx do
      for i <- 1..5, do: write!(ctx.user, ctx.vault, "capped#{i}.md")
      ServiceConfig.put_override(:name_terms_backfill_max_rows, 2)
      ServiceConfig.put_override(:name_terms_backfill_writes_per_s, 2)

      {us, :ok} =
        :timer.tc(fn ->
          perform_job(BackfillNameTerms, %{"table" => "notes", "pause_ms" => 0, "batch_size" => 2})
        end)

      assert [%{args: %{"fixed" => 2}}] = all_enqueued(worker: BackfillNameTerms)
      # 2 refs at 2 a second: the stopping window waits ~1 s before the
      # successor is inserted.
      assert div(us, 1000) >= 950
    end

    test "a failing pressure probe holds the hop: nothing written, re-inserted, logged", ctx do
      note = write!(ctx.user, ctx.vault, "Probe.md")
      FakePressure.fail()
      on_exit(&FakePressure.reset/0)
      args = %{"table" => "notes", "pause_ms" => 0}

      log = capture_log(fn -> assert :ok = perform_job(BackfillNameTerms, args) end)

      assert rows(note.id) == []
      assert [%{args: ^args}] = all_enqueued(worker: BackfillNameTerms)
      assert log =~ "backfill pressure probe failed, hop held"
    end

    test "database pressure holds a hop: nothing written, the same hop re-inserted later",
         ctx do
      note = write!(ctx.user, ctx.vault, "Held.md")
      FakePressure.set(%{xact_s: 100_000})
      on_exit(&FakePressure.reset/0)
      args = %{"table" => "notes", "pause_ms" => 0}

      :ok = perform_job(BackfillNameTerms, args)

      assert rows(note.id) == []
      assert [%{args: ^args, scheduled_at: at}] = all_enqueued(worker: BackfillNameTerms)
      assert DateTime.diff(at, DateTime.utc_now()) >= 50
    end

    test "a slow pool queue holds a hop too, and an off chain is never re-inserted", ctx do
      note = write!(ctx.user, ctx.vault, "Queued.md")
      FakePressure.set(%{queue_ms: 10_000})
      on_exit(&FakePressure.reset/0)

      :ok = perform_job(BackfillNameTerms, %{"table" => "notes", "pause_ms" => 0})
      assert rows(note.id) == []
      assert [_held] = all_enqueued(worker: BackfillNameTerms)

      Repo.delete_all(Oban.Job)
      ServiceConfig.put_override(:name_terms_backfill, false)
      :ok = perform_job(BackfillNameTerms, %{"table" => "notes", "pause_ms" => 0})
      assert all_enqueued(worker: BackfillNameTerms) == []
    end

    test "each pass logs one summary line: written, held, elapsed, left", ctx do
      for i <- 1..2, do: write!(ctx.user, ctx.vault, "sum#{i}.md")
      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)
      on_exit(&FakePressure.reset/0)

      pass_lines = fn fun ->
        {_, events} = LogCapture.with_events(fun)

        for %{msg: {:string, msg}, meta: meta} <- events,
            IO.iodata_to_binary(msg) == "backfill pass",
            do: meta
      end

      assert [meta] =
               pass_lines.(fn ->
                 perform_job(BackfillNameTerms, %{"table" => "notes", "pause_ms" => 0})
               end)

      assert %{backfill: "name_terms", written: 2, held: :none, result: :walked} = meta
      assert is_integer(meta.elapsed_ms)
      assert meta.left in [0, :unknown]

      Repo.delete_all(Oban.Job)
      FakePressure.set(%{queue_ms: 10_000})

      assert [%{written: 0, held: :pool_queue}] =
               pass_lines.(fn ->
                 perform_job(BackfillNameTerms, %{"table" => "notes", "pause_ms" => 0})
               end)
    end

    test "a restore racing the delete hook: the live note is stale and the drain rewrites it",
         ctx do
      note = write!(ctx.user, ctx.vault, "Back.md")
      :ok = NameTerms.on_note_written(ctx.user, note)
      :ok = DataMigrations.mark_done(Ledger.name(), Ledger.version())

      # The hook ran after the note came back (its live? check lost the race).
      :ok = NameTerms.on_note_deleted(ctx.user.id, note.id)
      assert rows(note.id) == [] and stamp(note.id) == nil

      assert %{name_terms: 1} = Drain.run()
      assert rows(note.id) != []
    end
  end

  describe "RLS" do
    setup ctx do
      note = write!(ctx.user, ctx.vault, "Ferritin.md")
      :ok = NameTerms.on_note_written(ctx.user, note)
      %{note: note}
    end

    test "control: the dropped role sees zero rows", %{note: note} do
      assert rows(note.id) != []

      assert as_prod_role(fn ->
               Repo.one(from(r in Row, where: r.ref_id == ^note.id, select: count(r.ref_id)),
                 skip_tenant_check: true
               )
             end) == {:returned, 0}
    end

    test "the leg's read is tenant-scoped: another tenant reads none of the rows", ctx do
      {:ok, fk} = Crypto.dek_filter_key(ctx.user)
      dims = NameTerms.dims(["Ferritin"], fk)
      {:ok, other} = Engram.Fixtures.user_with_dek_fixture()

      read = fn tenant ->
        as_prod_role(fn ->
          {:ok, hits} =
            Repo.with_tenant(tenant, fn -> NameTerms.hits([ctx.vault.id], dims, 0) end)

          hits
        end)
      end

      assert read.(ctx.user.id) == {:returned, [ctx.note.id]}
      assert read.(other.id) == {:returned, []}
    end
  end

  # `n` live notes in `vault` (bulk fixture), each with one posting on `dim`.
  defp postings!(user, vault, dim, n) do
    ids =
      Engram.Fixtures.insert_notes!(
        user,
        vault,
        for(i <- 1..n, do: %{"path" => "filler/#{dim}-#{i}.md", "content" => "x"})
      )

    rows =
      for id <- ids,
          do: %{vault_id: vault.id, dim: dim, ref_kind: 0, ref_id: id, user_id: user.id}

    {:ok, _} = Repo.with_tenant(user.id, fn -> Repo.insert_all(Row, rows) end)
  end

  # The ledger's chain, hop by hop, each taken off the queue first (as Oban does).
  defp run_chain! do
    assert {:more, _} = Ledger.run_pass()
    drain_chain!()
  end

  defp drain_chain! do
    case all_enqueued(worker: BackfillNameTerms) do
      [] ->
        :ok

      [%{args: args}] ->
        Repo.delete_all(Oban.Job)
        assert :ok = perform_job(BackfillNameTerms, Map.put(args, "pause_ms", 0))
        drain_chain!()
    end
  end

  defp plan(query, tables) do
    {sql, _} = Repo.to_sql(:all, query)

    QueryPlan.generic_plan(sql,
      analyze: tables,
      fresh: true,
      bitmapscan: false,
      all_visible: true
    )
  end
end
