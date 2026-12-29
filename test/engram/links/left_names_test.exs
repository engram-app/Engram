defmodule Engram.Links.LeftNamesTest do
  # A note moves onto a path another note has only just left. The rename jobs
  # know links by the old path as text, and each runs again as a sweep, a retry
  # or a repair, so a link rewritten onto that path must not be taken for one to
  # the note that left it (#3456).
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.{Attachments, Folders, Links, Notes}
  alias Engram.Links.CanvasLinks
  alias Engram.Workers.RewriteNoteLinks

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
