defmodule Engram.Workers.RewriteNoteLinksFolderTest do
  # A folder rename queues ONE link-rewrite chain grouped by linking note, not
  # one chain per moved note (#2523 S5). Before this, a note path-linking N
  # moved notes was rewritten N times: on staging a 1k-note move gave one index
  # note 1,000 version bumps in 8 min and 1.13 GB of WAL.
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.Links
  alias Engram.Links.Parser
  alias Engram.Notes
  alias Engram.Notes.CrdtUpdateLog
  alias Engram.ServiceConfig
  alias Engram.Test.FakePressure
  alias Engram.Workers.{ExtractNoteLinks, RewriteNoteLinks}

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  # Bulk insert (`insert_notes!/3`): 1,000 upserts run past the sandbox's
  # 120 s ownership timeout. Returns `%{id: id}` maps, in path order.
  # Folder moves here run the cascade (`Notes.rename_folder/4`, which batch
  # moves and merges still take, release Q2) over fixture rows written
  # before names: they pin the cascade's link chain. The write stop's chain
  # is the "folder moved without a cascade" describe.
  defp seed_folder!(user, vault, folder, n) do
    user
    |> Engram.Fixtures.insert_notes!(
      vault,
      for(i <- 1..n, do: %{path: "#{folder}/n#{i}.md", content: "#{i}"})
    )
    |> Enum.map(&%{id: &1})
  end

  # Through the real writer: a row with a current name and folder reference,
  # the shape the S5 write stop moves (the bulk fixture's rows cascade).
  defp seed_written!(user, vault, folder, n) do
    for i <- 1..n do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "#{folder}/n#{i}.md", "content" => "#{i}"},
          actor: "api"
        )

      %{id: note.id}
    end
  end

  defp seed_source!(user, vault, path, content) do
    {:ok, source} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    :ok = Links.replace_links(user, vault, source.id, Parser.extract(content))
    source
  end

  defp authoritative!(user, note_id) do
    {:ok, raw} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(note_id) end)
    {:ok, text} = Notes.authoritative_content(user, raw)
    text
  end

  # Every write a rewrite makes to a note: a CRDT tail append, or (legacy row)
  # a version bump through upsert_note.
  defp writes(user, note) do
    {:ok, {log, version}} =
      Repo.with_tenant(user.id, fn ->
        {Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note.id), :count),
         Repo.one(from(n in Engram.Notes.Note, where: n.id == ^note.id, select: n.version))}
      end)

    log + version
  end

  defp drain! do
    case all_enqueued(worker: RewriteNoteLinks) do
      [] ->
        :ok

      jobs ->
        Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"))
        for %{args: args} <- jobs, do: assert(:ok = perform_job(RewriteNoteLinks, args))
        drain!()
    end
  end

  defp links(prefix, n), do: Enum.map_join(1..n, " ", &"[[#{prefix}/n#{&1}]]")

  # `move`: the cascade over fixture rows, or `Folders.rename/5` (the write
  # stop) over rows a writer named.
  defp folder_move_rewrites_once(user, vault, n, seed \\ &seed_folder!/4, move \\ :cascade) do
    moved = seed.(user, vault, "docs", n)
    index = seed_source!(user, vault, "Index.md", links("docs", n))
    before = writes(user, index)

    case move do
      :cascade -> {:ok, ^n} = Notes.rename_folder(user, vault, "docs", "archive")
      :stop -> {:ok, %{notes: ^n}} = Engram.Folders.rename(user, vault, "docs", "archive")
    end

    # One chain, on its own queue, not one per moved note.
    assert [job] = all_enqueued(worker: RewriteNoteLinks)
    assert job.queue == "link_rewrite"
    assert length(job.args["targets"]) == n
    refute inspect(job.args) =~ "docs/"

    drain!()

    assert authoritative!(user, index.id) == links("archive", n)
    assert writes(user, index) - before == 1, "index note must be written exactly once"

    ids = MapSet.new(moved, & &1.id)
    resolved = for l <- Links.links_for_note(user, index.id), do: l.target_note_id
    assert length(resolved) == n
    assert Enum.all?(resolved, &MapSet.member?(ids, &1))
  end

  test "a 50-note folder move rewrites the index note once, in one chain", ctx do
    folder_move_rewrites_once(ctx.user, ctx.vault, 50)
  end

  test "every link form follows; bare links and other notes' links are untouched", ctx do
    %{user: user, vault: vault} = ctx
    seed_folder!(user, vault, "docs", 3)

    text =
      "q [[docs/n1]] alias [[docs/n1|One]] anchor [[docs/n2#H|Two]] embed ![[docs/n3.md]] " <>
        "md [x](docs/n2.md) bare [[n1]] other [[elsewhere/n1]]"

    refs = seed_source!(user, vault, "Refs.md", text)
    bare = seed_source!(user, vault, "Bare.md", "only [[n1]] and [[n2]]")
    bare_before = writes(user, bare)

    # A linking note inside the moved folder moves in the same cascade.
    inside = seed_source!(user, vault, "docs/inside.md", "sib [[docs/n1]] [[docs/n2]]")

    {:ok, _} = Notes.rename_folder(user, vault, "docs", "archive")
    assert [_one_chain] = all_enqueued(worker: RewriteNoteLinks)
    drain!()

    assert authoritative!(user, refs.id) ==
             "q [[archive/n1]] alias [[archive/n1|One]] anchor [[archive/n2#H|Two]] " <>
               "embed ![[archive/n3.md]] md [x](archive/n2.md) bare [[n1]] other [[elsewhere/n1]]"

    assert authoritative!(user, bare.id) == "only [[n1]] and [[n2]]"
    assert writes(user, bare) == bare_before
    assert authoritative!(user, inside.id) == "sib [[archive/n1]] [[archive/n2]]"
  end

  # S5 (Engram#2523): with the write stop on, a folder rename writes no
  # tombstone, so each moved note's old path comes from the chain's
  # `folder_move` (the folder's old path, as ciphertext) plus where the note
  # sits now. The same two proofs as above.
  describe "S5: a folder moved without a cascade" do
    setup do
      :ok
    end

    test "the index note is rewritten once, in one chain", ctx do
      folder_move_rewrites_once(ctx.user, ctx.vault, 20, &seed_written!/4, :stop)

      assert Engram.Repo.with_tenant!(ctx.user.id, fn ->
               Repo.exists?(from(f in Engram.Folders.Folder, where: not f.notes_cascaded))
             end)
    end

    test "every link form follows, inside and outside the folder", ctx do
      %{user: user, vault: vault} = ctx
      seed_written!(user, vault, "docs", 3)
      text = "q [[docs/n1]] alias [[docs/n1|One]] anchor [[docs/n2#H|Two]] embed ![[docs/n3.md]]"
      refs = seed_source!(user, vault, "Refs.md", text)
      inside = seed_source!(user, vault, "docs/inside.md", "sib [[docs/n1]] [[docs/n2]]")

      {:ok, _} = Engram.Folders.rename(user, vault, "docs", "archive")
      assert [job] = all_enqueued(worker: RewriteNoteLinks)
      assert job.args["folder_move"]
      drain!()

      assert authoritative!(user, refs.id) ==
               "q [[archive/n1]] alias [[archive/n1|One]] anchor [[archive/n2#H|Two]] " <>
                 "embed ![[archive/n3.md]]"

      assert authoritative!(user, inside.id) == "sib [[archive/n1]] [[archive/n2]]"
    end
  end

  # S5 gate 7 (#3060): the staging shape that failed (1k moved notes, one
  # index note written 1,000 times). Several linkers, paged, so every linking
  # note is checked across successors and the sweep.
  @tag timeout: :timer.minutes(10)
  test "a 1,000-note folder move: one chain on a capped queue, each linker written once", ctx do
    %{user: user, vault: vault} = ctx
    seed_folder!(user, vault, "docs", 1_000)

    linkers =
      for {path, range} <- [{"Index.md", 1..1_000}, {"A.md", 1..3}, {"B.md", 998..1_000}] do
        content = Enum.map_join(range, " ", &"[[docs/n#{&1}]]")
        note = seed_source!(user, vault, path, content)
        {note, content, writes(user, note)}
      end

    {:ok, 1_000} = Notes.rename_folder(user, vault, "docs", "archive")

    assert Application.fetch_env!(:engram, Oban)[:queues][:link_rewrite] == 1
    assert [%{queue: "link_rewrite"} = job] = all_enqueued(worker: RewriteNoteLinks)
    assert length(job.args["targets"]) == 1_000

    # Page size 2: the three linkers take a head page and one successor.
    Repo.delete_all(from(j in Oban.Job, where: j.id == ^job.id))
    assert :ok = perform_job(RewriteNoteLinks, Map.put(job.args, "batch_size", 2))
    assert [_successor] = all_enqueued(worker: RewriteNoteLinks)
    drain!()

    for {note, content, before} <- linkers do
      assert authoritative!(user, note.id) == String.replace(content, "docs/", "archive/")
      assert writes(user, note) - before == 1, "each linking note is written exactly once"
    end
  end

  test "database under pressure: the job snoozes, rewrites nothing and lands once calm", ctx do
    %{user: user, vault: vault} = ctx
    seed_folder!(user, vault, "docs", 2)
    index = seed_source!(user, vault, "Index.md", links("docs", 2))
    {:ok, _} = Notes.rename_folder(user, vault, "docs", "archive")
    [job] = all_enqueued(worker: RewriteNoteLinks)

    on_exit(&FakePressure.reset/0)
    FakePressure.set(%{queue_ms: 10_000})
    assert {:snooze, first} = perform_job(RewriteNoteLinks, job.args)
    assert first in 60..75

    # The wait grows with the snoozes the job already took, up to the cap.
    assert {:snooze, later} = perform_job(RewriteNoteLinks, job.args, meta: %{"snoozed" => 3})
    assert later in 480..600
    assert authoritative!(user, index.id) == links("docs", 2)

    FakePressure.reset()
    assert :ok = perform_job(RewriteNoteLinks, job.args)
    assert authoritative!(user, index.id) == links("archive", 2)
  end

  test "kill switch off: the job snoozes and rewrites nothing; on again, it lands", ctx do
    %{user: user, vault: vault} = ctx
    seed_folder!(user, vault, "docs", 2)
    index = seed_source!(user, vault, "Index.md", links("docs", 2))
    {:ok, _} = Notes.rename_folder(user, vault, "docs", "archive")
    [job] = all_enqueued(worker: RewriteNoteLinks)

    ServiceConfig.put_override(:link_rewrite, false)
    refute RewriteNoteLinks.enabled?()
    assert {:snooze, _} = perform_job(RewriteNoteLinks, job.args)
    assert authoritative!(user, index.id) == links("docs", 2)

    ServiceConfig.put_override(:link_rewrite, true)
    assert :ok = perform_job(RewriteNoteLinks, job.args)
    assert authoritative!(user, index.id) == links("archive", 2)
  end

  test "pages by linking note: a small batch walks every linker through successors", ctx do
    %{user: user, vault: vault} = ctx
    seed_folder!(user, vault, "docs", 3)
    sources = for i <- 1..5, do: seed_source!(user, vault, "S#{i}.md", links("docs", 3))
    {:ok, _} = Notes.rename_folder(user, vault, "docs", "archive")
    [job] = all_enqueued(worker: RewriteNoteLinks)
    Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"))

    {:ok, _} = job.args |> Map.put("batch_size", 2) |> RewriteNoteLinks.new() |> Oban.insert()
    result = Oban.drain_queue(queue: :link_rewrite, with_recursion: true)
    assert result.failure == 0

    # 5 linkers at 2 a page: 3 pages, then the delayed sweep (scheduled).
    assert result.success == 3
    for s <- sources, do: assert(authoritative!(user, s.id) == links("archive", 3))
  end

  test "old per-note args queued on :indexing by an old node still perform", ctx do
    %{user: user, vault: vault} = ctx

    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "#"}, actor: "api")

    {:ok, renamed} = Notes.rename_note(user, vault, "Old.md", "Fresh.md")
    [new_job] = all_enqueued(worker: RewriteNoteLinks)
    assert new_job.queue == "link_rewrite"
    Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"))
    src = seed_source!(user, vault, "S.md", "see [[Old]]")

    # Exactly the row an old node inserts: per-note args, :indexing queue.
    {:ok, _} = new_job.args |> RewriteNoteLinks.new(queue: :indexing) |> Oban.insert()
    assert new_job.args["target_id"] == renamed.id

    assert %{failure: 0, success: 1} = Oban.drain_queue(queue: :indexing)
    assert authoritative!(user, src.id) == "see [[Fresh]]"
  end

  test "a late edge to a folder-moved note is repaired from the folder chain's row", ctx do
    %{user: user, vault: vault} = ctx
    [n1 | _] = seed_folder!(user, vault, "docs", 2)
    {:ok, _} = Notes.rename_folder(user, vault, "docs", "archive")
    [folder_job] = all_enqueued(worker: RewriteNoteLinks)

    Repo.update_all(
      from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"),
      set: [state: "completed", completed_at: DateTime.utc_now()]
    )

    {:ok, late} =
      Notes.upsert_note(user, vault, %{"path" => "Late.md", "content" => "see [[docs/n1]]"},
        actor: "api"
      )

    assert :ok = perform_job(ExtractNoteLinks, %{note_id: late.id})
    assert [repair] = all_enqueued(worker: RewriteNoteLinks)
    assert repair.args["sweep"] == true
    # For the late note only, with the linked file's own entry of the chain.
    assert repair.args["source_note_id"] == late.id
    entry = Enum.find(folder_job.args["targets"], &(&1["target_id"] == n1.id))
    assert repair.args["targets"] == [entry]

    assert :ok = perform_job(RewriteNoteLinks, repair.args)
    assert authoritative!(user, late.id) == "see [[archive/n1]]"
  end

  test "two moved notes sharing a basename: each link keeps its note, one write", ctx do
    %{user: user, vault: vault} = ctx

    for p <- ["docs/a/x.md", "docs/b/x.md"],
        do:
          {:ok, _} = Notes.upsert_note(user, vault, %{"path" => p, "content" => p}, actor: "api")

    refs = seed_source!(user, vault, "Refs.md", "[[a/x]] [[b/x]] [[x]]")
    before = writes(user, refs)

    {:ok, _} = Engram.Folders.rename(user, vault, "docs", "archive")
    drain!()

    # The bare [[x]] collides, so it is qualified toward its pre-move winner:
    # the shortest path, then lexicographic, `docs/a/x`.
    assert authoritative!(user, refs.id) == "[[archive/a/x]] [[archive/b/x]] [[archive/a/x]]"
    assert writes(user, refs) - before == 1
  end

  test "a moved note gone by run time is counted; the others still rewrite", ctx do
    %{user: user, vault: vault} = ctx
    seed_folder!(user, vault, "docs", 3)
    index = seed_source!(user, vault, "Index.md", links("docs", 3))
    {:ok, _} = Notes.rename_folder(user, vault, "docs", "archive")
    :ok = Notes.delete_note(user, vault, "archive/n2.md")

    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :links, :rewrite, :failed]])
    on_exit(fn -> :telemetry.detach(ref) end)
    drain!()

    assert authoritative!(user, index.id) == "[[archive/n1]] [[docs/n2]] [[archive/n3]]"

    assert_received {[:engram, :links, :rewrite, :failed], ^ref, %{count: 1},
                     %{reason: :target_gone}}
  end

  test "a note embedding N moved attachments is written once, by one chain", ctx do
    %{user: user, vault: vault} = ctx
    n = 20

    # Real uploads (AAD-bound rows): the fixture writes legacy v1 rows.
    for i <- 1..n do
      {:ok, _} =
        Engram.Attachments.upsert_attachment(user, vault, %{
          "path" => "media/img#{i}.png",
          "content_base64" => Base.encode64("img#{i}"),
          "mime_type" => "image/png"
        })
    end

    # Every attachment link form: a path embed per image, plus a bare
    # wikilink (a move keeps the basename, so it stays) and a markdown image.
    embeds = fn prefix ->
      Enum.map_join(1..n, " ", &"![[#{prefix}/img#{&1}.png]]") <>
        " [[img1.png]] ![](#{prefix}/img2.png)"
    end

    gallery = seed_source!(user, vault, "Gallery.md", embeds.("media"))
    before = writes(user, gallery)

    {:ok, %{attachments: ^n}} = Engram.Folders.rename(user, vault, "media", "assets")

    assert [chain] = all_enqueued(worker: RewriteNoteLinks)
    assert length(chain.args["targets"]) == n
    assert Enum.all?(chain.args["targets"], &(&1["target_kind"] == "attachment"))

    drain!()
    assert authoritative!(user, gallery.id) == embeds.("assets")
    assert writes(user, gallery) - before == 1
  end

  test "folder chains run behind single renames; successors and sweeps keep it", ctx do
    %{user: user, vault: vault} = ctx
    seed_folder!(user, vault, "docs", 2)
    for i <- 1..3, do: seed_source!(user, vault, "S#{i}.md", links("docs", 2))

    {:ok, _} =
      Notes.upsert_note(user, vault, %{"path" => "Old.md", "content" => "#"}, actor: "api")

    {:ok, _} = Notes.rename_folder(user, vault, "docs", "archive")
    {:ok, _} = Notes.rename_note(user, vault, "Old.md", "Fresh.md")

    jobs = all_enqueued(worker: RewriteNoteLinks)
    assert [folder] = Enum.filter(jobs, &Map.has_key?(&1.args, "targets"))
    assert [single] = Enum.reject(jobs, &Map.has_key?(&1.args, "targets"))
    assert folder.priority == RewriteNoteLinks.folder_priority()
    assert folder.priority > single.priority

    Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"))
    assert :ok = perform_job(RewriteNoteLinks, Map.put(folder.args, "batch_size", 2))
    assert [successor] = all_enqueued(worker: RewriteNoteLinks)
    assert successor.priority == RewriteNoteLinks.folder_priority()

    Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"))
    assert :ok = perform_job(RewriteNoteLinks, successor.args)
    assert [sweep] = all_enqueued(worker: RewriteNoteLinks)
    assert sweep.args["sweep"] == true
    assert sweep.priority == RewriteNoteLinks.folder_priority()
  end

  test "a page builds its targets in a constant number of queries", ctx do
    %{user: user} = ctx

    count = fn n ->
      vault = insert(:vault, user: user)
      seed_folder!(user, vault, "docs", n)
      seed_source!(user, vault, "Index.md", links("docs", n))
      {:ok, _} = Notes.rename_folder(user, vault, "docs", "archive")
      [job] = all_enqueued(worker: RewriteNoteLinks, args: %{"vault_id" => vault.id})

      {_, queries} =
        Engram.QueryRecorder.record(fn -> perform_job(RewriteNoteLinks, job.args) end)

      length(queries)
    end

    # Warm the key caches first; then 5x the targets adds no query (the old
    # per-target build was ~6 tenant transactions each).
    _ = count.(2)
    small = count.(2)
    big = count.(10)
    assert big - small <= 2, "#{big} queries for 10 targets vs #{small} for 2"
  end

  # 1,000 links into a just-moved folder, all written after the rename, so each
  # is "newer" (#3155). The old name is asked about once per page, and only
  # when a link would change.
  for {label, prefix, checks} <- [{"bare", "", 0}, {"path", "docs/", 1}] do
    test "#{label} links written after a folder move: a constant number of queries", ctx do
      %{user: user} = ctx

      run = fn n ->
        vault = insert(:vault, user: user)
        seed_folder!(user, vault, "docs", n)
        {:ok, _} = Notes.rename_folder(user, vault, "docs", "archive")
        [job] = all_enqueued(worker: RewriteNoteLinks, args: %{"vault_id" => vault.id})
        text = Enum.map_join(1..n, " ", &"[[#{unquote(prefix)}n#{&1}]]")
        seed_source!(user, vault, "Index.md", text)

        {_, queries} =
          Engram.QueryRecorder.record(fn -> perform_job(RewriteNoteLinks, job.args) end)

        queries
      end

      # The "was the name taken" read of notes.
      trashed = fn queries ->
        Enum.count(queries, &(&1.sql =~ ~r/FROM "notes" .*ORDER BY \w+\."seq" DESC/s))
      end

      # Warm the key caches first.
      _ = run.(2)
      small = run.(10)
      big = run.(1_000)

      assert {trashed.(small), trashed.(big)} == {unquote(checks), unquote(checks)}
      assert length(big) - length(small) <= 2, "#{length(big)} vs #{length(small)} queries"
    end
  end

  test "a malformed or keyless folder entry is skipped, logged and counted once per walk", ctx do
    %{user: user, vault: vault} = ctx
    seed_folder!(user, vault, "docs", 2)
    index = seed_source!(user, vault, "Index.md", links("docs", 2))
    {:ok, _} = Notes.rename_folder(user, vault, "docs", "archive")
    [job] = all_enqueued(worker: RewriteNoteLinks)
    Repo.delete_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"))
    good = hd(job.args["targets"])

    bad = [
      Map.merge(good, %{"target_id" => Ecto.UUID.generate(), "old_path_hmac" => "not base64!"}),
      good |> Map.put("target_id", Ecto.UUID.generate()) |> Map.delete("old_basename_hmac")
    ]

    args = Map.update!(job.args, "targets", &(bad ++ &1))
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :links, :rewrite, :failed]])
    on_exit(fn -> :telemetry.detach(ref) end)
    before = exported_invalid_hmac()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = perform_job(RewriteNoteLinks, args)
      end)

    assert log =~ "link rewrite skipped a malformed folder entry"
    assert authoritative!(user, index.id) == links("archive", 2)

    assert_received {[:engram, :links, :rewrite, :failed], ^ref, %{count: 2},
                     %{reason: :invalid_hmac_base64}}

    # The exported series sums the measurement: two entries, +2.
    assert exported_invalid_hmac() == before + 2

    # A later page of the same walk repeats the entries but not the count.
    later = Map.put(args, "cursor", "ffffffff-ffff-ffff-ffff-ffffffffffff")
    assert :ok = perform_job(RewriteNoteLinks, later)

    # Nor does the delayed sweep, a second walk of the same entries.
    assert :ok = perform_job(RewriteNoteLinks, Map.put(args, "sweep", true))

    refute_received {[:engram, :links, :rewrite, :failed], ^ref, _,
                     %{reason: :invalid_hmac_base64}}

    assert exported_invalid_hmac() == before + 2
  end

  # The series as /metrics exports it (global PromEx state; this module is
  # async: false).
  defp exported_invalid_hmac do
    series =
      ~s(engram_prom_ex_indexing_link_rewrite_failures_total\{reason="invalid_hmac_base64"\})

    scrape = Engram.PromEx |> PromEx.get_metrics() |> IO.iodata_to_binary()

    case Regex.run(~r/^#{series} (\S+)$/m, scrape) do
      [_, v] -> v |> Float.parse() |> elem(0)
      nil -> 0.0
    end
  end
end
