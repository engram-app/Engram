defmodule Engram.Links.LeftNamesTest do
  # A note moves onto a path another note has only just left. The rename jobs
  # know links by the old path as text, and each runs again as a sweep, a retry
  # or a repair, so a link rewritten onto that path must not be taken for one to
  # the note that left it (#3456).
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.{Attachments, Folders, Links, Notes, ServiceConfig}
  alias Engram.Links.CanvasLinks
  alias Engram.Workers.{ExtractNoteLinks, RewriteNoteLinks}

  setup do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp note!(%{user: u, vault: v}, path, content \\ "# t") do
    {:ok, note} = Notes.upsert_note(u, v, %{"path" => path, "content" => content}, actor: "api")
    note
  end

  defp source!(%{user: u, vault: v} = ctx, path, content) do
    note = note!(ctx, path, content)
    index!(u, v, note, content)
    note
  end

  defp index!(u, v, note, content),
    do: :ok = Links.replace_links(u, v, note.id, CanvasLinks.extract(content, note.path))

  defp file!(%{user: u, vault: v}, path) do
    {:ok, att} =
      Attachments.upsert_attachment(u, v, %{
        "path" => path,
        "content_base64" => Base.encode64("bytes of " <> path)
      })

    att
  end

  defp jobs, do: [worker: RewriteNoteLinks] |> all_enqueued() |> Enum.sort_by(& &1.id)

  # The job `fun` queues.
  defp job!(fun) do
    before = MapSet.new(jobs(), & &1.id)
    {:ok, _} = fun.()
    assert [job] = Enum.reject(jobs(), &(&1.id in before))
    job
  end

  defp rename!(%{user: u, vault: v}, old, new),
    do: job!(fn -> Notes.rename_note(u, v, old, new) end)

  defp rename_folder!(%{user: u, vault: v}, old, new),
    do: job!(fn -> Folders.rename(u, v, old, new) end)

  # Runs `job` as Oban does: it stays, completed. Its sweep keeps waiting.
  defp run!(job) do
    assert :ok = perform_job(RewriteNoteLinks, job.args)

    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
      set: [state: "completed", completed_at: DateTime.utc_now()]
    )
  end

  # Every job that waits, sweeps included, until none does.
  defp drain! do
    case jobs() do
      [] ->
        :ok

      waiting ->
        Enum.each(waiting, &run!/1)
        drain!()
    end
  end

  # `jobs` in the order of their ids, or the other way, then all that waits.
  defp run_all!(jobs, order) do
    jobs |> Enum.sort_by(& &1.id, order) |> Enum.each(&run!/1)
    drain!()
  end

  defp text!(%{user: user}, note) do
    {:ok, raw} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(note.id) end)
    {:ok, text} = Notes.authoritative_content(user, raw)
    text
  end

  # `x` leaves p/x and `y`'s note takes that path; `s` links both.
  defp take_left_path!(ctx, text \\ "[[p/x]] [[q/x]]") do
    note!(ctx, "p/x.md")
    note!(ctx, "q/x.md")
    s = source!(ctx, "S.md", text)
    {s, rename!(ctx, "p/x.md", "r/x.md"), rename!(ctx, "q/x.md", "p/x.md")}
  end

  describe "a note renamed onto a path another note left, both jobs waiting" do
    for {label, order} <- [{"in order", :asc}, {"newest first", :desc}] do
      test "each link follows its own note, jobs run #{label}", ctx do
        {s, first, second} = take_left_path!(ctx)

        [first, second] |> Enum.sort_by(& &1.id, unquote(order)) |> Enum.each(&run!/1)
        assert text!(ctx, s) == "[[r/x]] [[p/x]]"

        drain!()
        assert text!(ctx, s) == "[[r/x]] [[p/x]]"
      end

      test "links in properties follow too, jobs run #{label}", ctx do
        {s, first, second} =
          take_left_path!(ctx, ~s(---\na: "[[p/x]]"\nb: "[[q/x]]"\n---\n[[q/x]] [[p/x]]\n))

        [first, second] |> Enum.sort_by(& &1.id, unquote(order)) |> Enum.each(&run!/1)
        drain!()

        assert text!(ctx, s) == "---\na: '[[r/x]]'\nb: '[[p/x]]'\n---\n[[p/x]] [[r/x]]\n"
      end

      test "file cards and embeds of attachments follow too, jobs run #{label}", ctx do
        file!(ctx, "p/x.png")
        file!(ctx, "q/x.png")
        s = source!(ctx, "S.md", "![[p/x.png]] ![](q/x.png)")

        board =
          source!(
            ctx,
            "Board.canvas",
            Jason.encode!(%{
              nodes:
                for {id, file} <- [{"a", "p/x.png"}, {"b", "q/x.png"}] do
                  %{id: id, type: "file", file: file, x: 0, y: 0, width: 1, height: 1}
                end,
              edges: []
            })
          )

        %{user: u, vault: v} = ctx
        first = job!(fn -> Attachments.move_attachment(u, v, "p/x.png", "r/x.png") end)
        second = job!(fn -> Attachments.move_attachment(u, v, "q/x.png", "p/x.png") end)

        [first, second] |> Enum.sort_by(& &1.id, unquote(order)) |> Enum.each(&run!/1)
        drain!()

        assert text!(ctx, s) == "![[r/x.png]] ![](p/x.png)"
        cards = ctx |> text!(board) |> Jason.decode!() |> Map.fetch!("nodes")
        assert Map.new(cards, &{&1["id"], &1["file"]}) == %{"a" => "r/x.png", "b" => "p/x.png"}
      end

      test "two folders, jobs run #{label}", ctx do
        for path <- ["p/b/x.md", "q/p/b/x.md"], do: note!(ctx, path)
        s = source!(ctx, "S.md", "[[p/b/x]] [[q/p/b/x]]")
        only_first = source!(ctx, "T.md", "[[p/b/x]]")
        first = rename_folder!(ctx, "p/b", "b")
        second = rename_folder!(ctx, "q/p", "p")

        [first, second] |> Enum.sort_by(& &1.id, unquote(order)) |> Enum.each(&run!/1)
        drain!()

        assert text!(ctx, s) == "[[b/x]] [[p/b/x]]"
        assert text!(ctx, only_first) == "[[b/x]]"
      end
    end

    test "two notes that swap paths", ctx do
      note!(ctx, "p.md")
      note!(ctx, "q.md")
      s = source!(ctx, "S.md", "[[p]] [[q]] [[p]]")
      rename!(ctx, "p.md", "tmp.md")
      rename!(ctx, "q.md", "p.md")
      rename!(ctx, "tmp.md", "q.md")

      drain!()
      assert text!(ctx, s) == "[[q]] [[p]] [[q]]"
    end

    test "a row of notes, each onto the path the one before it left", ctx do
      for n <- 1..4, do: note!(ctx, "n#{n}/x.md")
      s = source!(ctx, "S.md", "[[n1/x]] [[n2/x]] [[n3/x]] [[n4/x]]")
      renames = for n <- 1..4, do: rename!(ctx, "n#{n}/x.md", "n#{n - 1}/x.md")

      renames |> Enum.reverse() |> Enum.each(&run!/1)
      drain!()
      assert text!(ctx, s) == "[[n0/x]] [[n1/x]] [[n2/x]] [[n3/x]]"
    end
  end

  # `[[x]]` says nothing about which x it means: the vault as it was when the
  # link was written does.
  describe "a bare link follows the note it named when it was written" do
    for {label, order} <- [{"in order", :asc}, {"newest first", :desc}] do
      test "its note's path is taken by another, jobs run #{label}", ctx do
        note!(ctx, "p/x.md")
        note!(ctx, "q/x.md")
        s = source!(ctx, "S.md", "[[x]]")
        renames = [rename!(ctx, "p/x.md", "r/x.md"), rename!(ctx, "q/x.md", "p/x.md")]

        renames |> Enum.sort_by(& &1.id, unquote(order)) |> Enum.each(&run!/1)
        drain!()
        assert text!(ctx, s) == "[[r/x]]"
      end

      test "its note takes a path another left, jobs run #{label}", ctx do
        note!(ctx, "p/x.md")
        note!(ctx, "a/x.md")
        s = source!(ctx, "S.md", "[[x]]")
        renames = [rename!(ctx, "p/x.md", "r/x.md"), rename!(ctx, "a/x.md", "p/x.md")]

        renames |> Enum.sort_by(& &1.id, unquote(order)) |> Enum.each(&run!/1)
        drain!()
        assert text!(ctx, s) == "[[p/x]]"
      end

      test "a folder moves, then another note takes its note's path, #{label}", ctx do
        note!(ctx, "p/x.md")
        note!(ctx, "q/x.md")
        s = source!(ctx, "S.md", "[[x]]")
        renames = [rename_folder!(ctx, "p", "r"), rename!(ctx, "q/x.md", "p/x.md")]

        renames |> Enum.sort_by(& &1.id, unquote(order)) |> Enum.each(&run!/1)
        drain!()
        assert text!(ctx, s) == "[[r/x]]"
      end

      test "two notes of one name swap paths, jobs run #{label}", ctx do
        note!(ctx, "p/x.md")
        note!(ctx, "q/x.md")
        s = source!(ctx, "S.md", "[[x]] [[q/x]]")

        renames = [
          rename!(ctx, "p/x.md", "tmp/x.md"),
          rename!(ctx, "q/x.md", "p/x.md"),
          rename!(ctx, "tmp/x.md", "q/x.md")
        ]

        renames |> Enum.sort_by(& &1.id, unquote(order)) |> Enum.each(&run!/1)
        drain!()
        assert text!(ctx, s) == "[[q/x]] [[p/x]]"
      end

      # The first rename leaves another path of that name, so no path is shared.
      test "both notes move elsewhere, jobs run #{label}", ctx do
        note!(ctx, "p/x.md")
        note!(ctx, "q/x.md")
        s = source!(ctx, "S.md", "[[x]]")
        renames = [rename!(ctx, "p/x.md", "r/x.md"), rename!(ctx, "q/x.md", "s/x.md")]

        renames |> Enum.sort_by(& &1.id, unquote(order)) |> Enum.each(&run!/1)
        drain!()
        assert text!(ctx, s) == "[[r/x]]"
      end
    end

    test "a note that goes away and comes back keeps its links", ctx do
      note!(ctx, "a/x.md")
      note!(ctx, "b/x.md")
      s = source!(ctx, "S.md", "[[x]]")
      rename!(ctx, "a/x.md", "q/x.md")
      last = rename!(ctx, "b/x.md", "z/x.md")
      rename!(ctx, "q/x.md", "a/x.md")

      run!(last)
      drain!()
      assert text!(ctx, s) in ["[[x]]", "[[a/x]]"]
    end

    test "a note created after the first rename is not the one meant", ctx do
      note!(ctx, "m/n/x.md")
      s = source!(ctx, "S.md", "[[x]]")
      first = rename!(ctx, "m/n/x.md", "x.md")
      note!(ctx, "a/x.md")
      second = rename!(ctx, "a/x.md", "b/x.md")
      third = rename!(ctx, "x.md", "w.md")

      for job <- [first, third, second], do: run!(job)
      drain!()
      assert text!(ctx, s) == "[[w]]"
    end
  end

  # The first job finds nothing to change and ends, so it no longer bounds the
  # jobs of the note that used the path in between.
  test "a note that comes back to its path keeps its links", ctx do
    note!(ctx, "b/x.md")
    note!(ctx, "c/x.md")
    s = source!(ctx, "S.md", "[[b/x]] [[c/x]]")

    jobs =
      for {from, to} <- [{"b", "e"}, {"c", "b"}, {"b", "d"}, {"e", "b"}],
          do: rename!(ctx, "#{from}/x.md", "#{to}/x.md")

    for job <- jobs, do: run!(job)
    drain!()
    assert text!(ctx, s) == "[[b/x]] [[d/x]]"
  end

  # A rewrite made the first link read like the second, which means another note.
  test "two copies of one spelling that meant different notes", ctx do
    note!(ctx, "a/x.md")
    note!(ctx, "a/y.md")
    note!(ctx, "c/y.md")
    s = source!(ctx, "S.md", "[[x]] [[y]]")
    run!(rename!(ctx, "a/x.md", "y.md"))
    assert text!(ctx, s) == "[[y]] [[y]]"
    jobs = [rename!(ctx, "a/y.md", "c/x.md"), rename!(ctx, "c/x.md", "b/y.md")]

    for job <- jobs, do: run!(job)
    drain!()
    # The second one's own note is at b/y now, but which copy is which is unknown.
    assert text!(ctx, s) == "[[y]] [[y]]"
  end

  # Two nodes: the second job runs once the first has read its page and written
  # one note.
  test "a job that runs while another job's page is being written", ctx do
    note!(ctx, "p/x.md")
    note!(ctx, "q/x.md")
    sources = for n <- 1..2, do: source!(ctx, "S#{n}.md", "[[p/x]] [[q/x]]")
    first = rename!(ctx, "p/x.md", "r/x.md")
    second = rename!(ctx, "q/x.md", "p/x.md")

    :telemetry.attach(
      "left-names-overlap",
      [:engram, :notes, :write],
      fn _, _, _, _ -> if Process.put(:overlapped, true) == nil, do: run!(second) end,
      nil
    )

    run!(first)
    :telemetry.detach("left-names-overlap")
    assert Process.get(:overlapped)
    drain!()
    for s <- sources, do: assert(text!(ctx, s) == "[[r/x]] [[p/x]]")
  end

  test "the first rename's sweep leaves a link rewritten onto its old path", ctx do
    note!(ctx, "p/x.md")
    note!(ctx, "q/y.md")
    s = source!(ctx, "S.md", "[[y]] [y](q/y.md)")
    run!(rename!(ctx, "p/x.md", "r/z.md"))
    run!(rename!(ctx, "q/y.md", "p/x.md"))
    assert text!(ctx, s) == "[[x]] [y](p/x.md)"

    drain!()
    assert text!(ctx, s) == "[[x]] [y](p/x.md)"
  end

  test "running every job again changes nothing", ctx do
    {s, first, second} = take_left_path!(ctx)
    drain!()
    assert text!(ctx, s) == "[[r/x]] [[p/x]]"

    for job <- [second, first, first, second], do: run!(job)
    assert text!(ctx, s) == "[[r/x]] [[p/x]]"
  end

  test "the note that took the path can itself be renamed after", ctx do
    {s, first, second} = take_left_path!(ctx)
    run!(second)
    third = rename!(ctx, "p/x.md", "last/x.md")
    run!(third)
    run!(first)
    drain!()

    assert text!(ctx, s) == "[[r/x]] [[last/x]]"
  end

  # Moves of one operation, in one job: both notes sit back at their old paths.
  test "one job that holds both renames, run twice", ctx do
    %{user: user, vault: vault} = ctx
    {s, first, second} = take_left_path!(ctx)
    keys = ~w(target_kind target_id old_path_hmac old_basename_hmac)

    args =
      second.args
      |> Map.drop(keys)
      |> Map.put("targets", Enum.map([second, first], &Map.take(&1.args, keys)))

    Repo.delete_all(Oban.Job)
    assert args["user_id"] == user.id and args["vault_id"] == vault.id
    {:ok, job} = args |> RewriteNoteLinks.new() |> Oban.insert()

    run!(job)
    assert text!(ctx, s) == "[[r/x]] [[p/x]]"
    run!(job)
    drain!()
    assert text!(ctx, s) == "[[r/x]] [[p/x]]"
  end

  # A rename in place (web app) has no tombstone: its job carries the old path.
  test "a waiting rename in place is taken along", ctx do
    %{user: user, vault: vault} = ctx
    x = note!(ctx, "p/x.md")
    note!(ctx, "q/x.md")
    s = source!(ctx, "S.md", "[[p/x]] [[q/x]]")
    first = job!(fn -> Notes.genesis_crdt_note(user, vault, x.id, "r/x.md") end)
    assert first.args["old_path_ciphertext"]
    second = rename!(ctx, "q/x.md", "p/x.md")

    run!(second)
    assert text!(ctx, s) == "[[r/x]] [[p/x]]"
    drain!()
    assert text!(ctx, s) == "[[r/x]] [[p/x]]"
  end

  test "a job queued by an older release still runs", ctx do
    note!(ctx, "p/x.md")
    s = source!(ctx, "S.md", "[[p/x]]")
    job = rename!(ctx, "p/x.md", "r/x.md")
    old_args = Map.drop(job.args, ~w(renamed_at rewrite_vault seq cursor))
    Repo.delete_all(Oban.Job)

    # Its insert time is its rename's time. The database would fill in the start
    # of the test's transaction.
    {:ok, old} =
      old_args
      |> RewriteNoteLinks.new()
      |> Ecto.Changeset.change(inserted_at: DateTime.utc_now())
      |> Oban.insert()

    assert %{success: 2, failure: 0} =
             Oban.drain_queue(queue: :link_rewrite, with_scheduled: true, with_recursion: true)

    assert Repo.reload!(old).state == "completed"
    assert text!(ctx, s) == "[[r/x]]"
  end

  test "a page's reads do not grow with the renames of other notes of that name", ctx do
    {_s, _first, second} = take_left_path!(ctx)
    run!(second)
    small = count_queries(fn -> run!(second) end)

    for n <- 1..10 do
      note!(ctx, "f#{n}/x.md")
      rename!(ctx, "f#{n}/x.md", "g#{n}/x.md")
    end

    # The same page again, with ten more waiting renames of that basename.
    assert count_queries(fn -> run!(second) end) == small
  end

  # A folder move leaves no copy of its notes' old paths: the job works each one
  # out from where the note was under the folder, which a later rename changes
  # (#3469).
  describe "a note renamed around a move of its folder, every job waiting" do
    for {label, order} <- [{"in order", :asc}, {"newest first", :desc}] do
      test "folder first, jobs run #{label}", ctx do
        note!(ctx, "b/c/x.md")
        s = source!(ctx, "S.md", "[[b/c/x]] [[x]] [x](b/c/x.md)")
        jobs = [rename_folder!(ctx, "b/c", "d"), rename!(ctx, "d/x.md", "d/y.md")]
        typed_between = source!(ctx, "T.md", "[[b/c/x]]")

        run_all!(jobs, unquote(order))
        assert text!(ctx, s) == "[[d/y]] [[y]] [x](d/y.md)"
        assert text!(ctx, typed_between) == "[[d/y]]"
      end

      test "folder first, then the note leaves it, jobs run #{label}", ctx do
        note!(ctx, "b/c/x.md")
        s = source!(ctx, "S.md", "[[b/c/x]]")
        jobs = [rename_folder!(ctx, "b/c", "d"), rename!(ctx, "d/x.md", "e/f/y.md")]

        run_all!(jobs, unquote(order))
        assert text!(ctx, s) == "[[e/f/y]]"
      end

      test "note first, jobs run #{label}", ctx do
        note!(ctx, "b/c/x.md")
        s = source!(ctx, "S.md", "[[b/c/x]]")
        jobs = [rename!(ctx, "b/c/x.md", "b/c/y.md"), rename_folder!(ctx, "b/c", "d")]

        run_all!(jobs, unquote(order))
        assert text!(ctx, s) == "[[d/y]]"
      end

      test "the folder moves twice, then the note is renamed, jobs run #{label}", ctx do
        note!(ctx, "b/c/x.md")
        s = source!(ctx, "S.md", "[[b/c/x]]")

        jobs = [
          rename_folder!(ctx, "b/c", "d"),
          rename_folder!(ctx, "d", "e/f"),
          rename!(ctx, "e/f/x.md", "e/f/y.md")
        ]

        run_all!(jobs, unquote(order))
        assert text!(ctx, s) == "[[e/f/y]]"
      end

      # The path the note left in the inner move is known only from the rename
      # after it.
      test "a folder and then one inside it move, then the note, jobs run #{label}", ctx do
        for path <- ["b/c/x.md", "b/keep.md"], do: note!(ctx, path)
        s = source!(ctx, "S.md", "[[b/c/x]]")

        jobs = [
          rename_folder!(ctx, "b", "d"),
          rename_folder!(ctx, "d/c", "e"),
          rename!(ctx, "e/x.md", "y.md")
        ]

        run_all!(jobs, unquote(order))
        assert text!(ctx, s) == "[[y]]"
      end

      test "renamed in place by the web app, jobs run #{label}", ctx do
        %{user: user, vault: vault} = ctx
        x = note!(ctx, "b/c/x.md")
        s = source!(ctx, "S.md", "[[b/c/x]]")
        folder = rename_folder!(ctx, "b/c", "d")
        rename = job!(fn -> Notes.genesis_crdt_note(user, vault, x.id, "d/y.md") end)
        assert rename.args["old_path_ciphertext"]

        run_all!([folder, rename], unquote(order))
        assert text!(ctx, s) == "[[d/y]]"
      end

      test "an embed and a file card follow an attachment, jobs run #{label}", ctx do
        %{user: user, vault: vault} = ctx
        # Attachments stay in place too, as in production.
        ServiceConfig.put_override(:attachment_name_key_ledger, :done)
        note!(ctx, "b/c/keep.md")
        file!(ctx, "b/c/x.png")
        s = source!(ctx, "S.md", "![[b/c/x.png]]")
        node = %{id: "a", type: "file", file: "b/c/x.png", x: 0, y: 0, width: 1, height: 1}
        board = source!(ctx, "Board.canvas", Jason.encode!(%{nodes: [node], edges: []}))

        before = MapSet.new(jobs(), & &1.id)
        {:ok, _} = Folders.rename(user, vault, "b/c", "d")
        folder = Enum.reject(jobs(), &(&1.id in before))
        assert Enum.all?(folder, & &1.args["folder_move"])
        rename = job!(fn -> Attachments.move_attachment(user, vault, "d/x.png", "d/y.png") end)

        run_all!(folder ++ [rename], unquote(order))
        assert text!(ctx, s) == "![[d/y.png]]"
        assert %{"nodes" => [%{"file" => "d/y.png"}]} = ctx |> text!(board) |> Jason.decode!()
      end

      test "a note of the same name elsewhere keeps its links, jobs run #{label}", ctx do
        for path <- ["b/c/x.md", "q/x.md"], do: note!(ctx, path)
        s = source!(ctx, "S.md", "[[q/x]] [[b/c/x]]")
        jobs = [rename_folder!(ctx, "b/c", "d"), rename!(ctx, "d/x.md", "d/y.md")]

        run_all!(jobs, unquote(order))
        assert text!(ctx, s) == "[[q/x]] [[d/y]]"
      end

      test "a note that takes the old path keeps its links, jobs run #{label}", ctx do
        for path <- ["b/c/x.md", "q/x.md"], do: note!(ctx, path)
        s = source!(ctx, "S.md", "[[q/x]] [[b/c/x]]")

        jobs = [
          rename_folder!(ctx, "b/c", "d"),
          rename!(ctx, "d/x.md", "d/y.md"),
          rename!(ctx, "q/x.md", "b/c/x.md")
        ]

        run_all!(jobs, unquote(order))
        assert text!(ctx, s) == "[[b/c/x]] [[d/y]]"
      end
    end

    test "the reads do not grow with the notes renamed after the move", ctx do
      for n <- 1..12, do: note!(ctx, "b/n#{n}.md")
      source!(ctx, "S.md", Enum.map_join(1..12, " ", &"[[b/n#{&1}]]"))
      folder = rename_folder!(ctx, "b", "d")
      reads = fn -> count_queries(fn -> run!(folder) end) end

      for n <- 1..2, do: rename!(ctx, "d/n#{n}.md", "e/n#{n}.md")
      # The first run writes the note; the next ones only read.
      reads.()
      few = reads.()
      for n <- 3..12, do: rename!(ctx, "d/n#{n}.md", "e/n#{n}.md")
      reads.()
      assert reads.() == few
    end
  end

  # Typed offline, or extracted late: the rename's jobs, sweeps included, are done
  # (#3471).
  describe "a link to the old path that arrives after its folder moved" do
    test "to a note", ctx do
      note!(ctx, "b/c/x.md")
      rename_folder!(ctx, "b/c", "d")
      drain!()

      assert late!(ctx, "Late.md", "[[b/c/x]] [x](b/c/x.md)") == "[[d/x]] [x](d/x.md)"
    end

    test "to an attachment, as an embed and as a file card", ctx do
      %{user: user, vault: vault} = ctx
      ServiceConfig.put_override(:attachment_name_key_ledger, :done)
      note!(ctx, "b/c/keep.md")
      file!(ctx, "b/c/x.png")
      {:ok, _} = Folders.rename(user, vault, "b/c", "d")
      assert Enum.all?(jobs(), & &1.args["folder_move"])
      drain!()

      assert late!(ctx, "Late.md", "![[b/c/x.png]]") == "![[d/x.png]]"
      node = %{id: "a", type: "file", file: "b/c/x.png", x: 0, y: 0, width: 1, height: 1}
      board = late!(ctx, "Late.canvas", Jason.encode!(%{nodes: [node], edges: []}))
      assert %{"nodes" => [%{"file" => "d/x.png"}]} = Jason.decode!(board)
    end

    test "to a note renamed since", ctx do
      note!(ctx, "b/c/x.md")
      rename_folder!(ctx, "b/c", "d")
      rename!(ctx, "d/x.md", "d/y.md")
      drain!()

      assert late!(ctx, "Late.md", "[[b/c/x]] [[d/x]]") == "[[d/y]] [[d/y]]"
    end

    test "to a note renamed since, whose sweep still waits", ctx do
      note!(ctx, "b/c/x.md")
      rename_folder!(ctx, "b/c", "d")
      drain!()
      run!(rename!(ctx, "d/x.md", "d/y.md"))
      assert [%{args: %{"sweep" => true}}] = jobs()

      assert late!(ctx, "Late.md", "[[b/c/x]]") == "[[d/y]]"
    end

    test "to notes of one name, from a note written before the move", ctx do
      for path <- ["b/c/x.md", "b/c/e/x.md"], do: note!(ctx, path)
      late = note!(ctx, "Late.md", "[[b/c/x]] [[b/c/e/x]]")
      rename_folder!(ctx, "b/c", "d")
      drain!()
      extract!(ctx, late)

      drain!()
      assert text!(ctx, late) == "[[d/x]] [[d/e/x]]"
    end

    # The rule for every rename (`link-rewrite-link-age.md`): a link newer than
    # it is left alone while another file has the name.
    test "stays when it was typed after the move and another note has the name", ctx do
      for path <- ["b/c/x.md", "q/x.md"], do: note!(ctx, path)
      rename_folder!(ctx, "b/c", "d")
      drain!()

      assert late!(ctx, "Late.md", "[[b/c/x]]") == "[[b/c/x]]"
    end

    test "to a note whose folder moved twice", ctx do
      note!(ctx, "b/c/x.md")
      rename_folder!(ctx, "b/c", "d")
      rename_folder!(ctx, "d", "e/f")
      drain!()

      assert late!(ctx, "Late.md", "[[b/c/x]]") == "[[e/f/x]]"
    end

    test "stays when another note has the old path", ctx do
      for path <- ["b/c/x.md", "q/x.md"], do: note!(ctx, path)
      rename_folder!(ctx, "b/c", "d")
      rename!(ctx, "q/x.md", "b/c/x.md")
      drain!()

      assert late!(ctx, "Late.md", "[[b/c/x]]") == "[[b/c/x]]"
    end

    test "stays when another note takes the old path before the repair runs", ctx do
      for path <- ["b/c/x.md", "q/y.md"], do: note!(ctx, path)
      rename_folder!(ctx, "b/c", "d")
      drain!()
      late = extract_late!(ctx, "Late.md", "[[b/c/x]]")
      assert [%{args: %{"sweep" => true}}] = jobs()
      rename!(ctx, "q/y.md", "b/c/x.md")

      drain!()
      assert text!(ctx, late) == "[[b/c/x]]"
    end

    test "a repair queued by an older release ends without a change", ctx do
      note!(ctx, "b/c/x.md")
      rename_folder!(ctx, "b/c", "d")
      drain!()
      late = extract_late!(ctx, "Late.md", "[[b/c/x]]")
      assert [%{args: args}] = jobs()

      assert {:discard, :old_path_unrecoverable} =
               perform_job(RewriteNoteLinks, Map.delete(args, "folder_move"))

      assert text!(ctx, late) == "[[b/c/x]]"
    end
  end

  defp extract_late!(ctx, path, content) do
    note = note!(ctx, path, content)
    extract!(ctx, note)
    note
  end

  defp extract!(%{user: user}, note),
    do: assert(:ok = perform_job(ExtractNoteLinks, %{note_id: note.id, user_id: user.id}))

  # The text of a note that arrives now, once every job it queued has run.
  defp late!(ctx, path, content) do
    note = extract_late!(ctx, path, content)
    drain!()
    text!(ctx, note)
  end

  defp count_queries(fun) do
    me = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:engram, :repo, :query],
      fn _, _, _, _ -> if self() == me, do: send(me, ref) end,
      nil
    )

    fun.()
    :telemetry.detach(ref)
    count_messages(ref, 0)
  end

  defp count_messages(ref, n) do
    receive do
      ^ref -> count_messages(ref, n + 1)
    after
      0 -> n
    end
  end
end
