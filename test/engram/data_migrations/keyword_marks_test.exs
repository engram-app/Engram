defmodule Engram.DataMigrations.KeywordMarksTest do
  @moduledoc """
  The one-time marking of what release 0.122.0 left: chunk rows it covered in
  kwsearch with the note's unmatched text, with their real checksum and no
  mark (`Engram.DataMigrations.KeywordMarks`).
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Mox

  alias Engram.DataMigrations
  alias Engram.DataMigrations.KeywordMarks
  alias Engram.KeywordStore.Tantivy.Bulk
  alias Engram.Maintenance.Cursor
  alias Engram.Notes
  alias Engram.Notes.ChunkPoint
  alias Engram.ServiceConfig
  alias Engram.Test.LogCapture
  alias Engram.Workers.{DataMigrationsRunner, EmbedNote}

  setup :set_mox_global
  setup :verify_on_exit!

  # Over 512 B: the min512 merge leaves each section its own chunk.
  @pad String.duplicate("filler words here ", 30)
  @cursor "keyword_covered_marks"
  @other_sum 1

  setup do
    vectors = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{vectors.port}")
    ServiceConfig.put_override(:keyword_feed, true)

    Bypass.stub(vectors, :any, :any, fn conn ->
      {:ok, _body, conn} = Plug.Conn.read_body(conn, length: 50_000_000)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true, "status": "ok"}))
    end)

    test_pid = self()

    embed = fn texts ->
      send(test_pid, :voyage)
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end

    stub(Engram.MockEmbedder, :embed_texts, fn texts -> embed.(texts) end)
    stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts -> embed.(texts) end)

    # `done?/2` caches in memory, which outlives a test's rolled-back row.
    DataMigrations.reset_cache()
    on_exit(&DataMigrations.reset_cache/0)

    previous = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous) end)

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    %{user: user, vault: insert(:vault, user: user)}
  end

  defp content,
    do: "# Iron\n\n" <> Enum.map_join(~w(Alpha Beta Gamma), "\n\n", &"## #{&1}\n\n#{&1} #{@pad}")

  defp put(ctx, path, content) do
    {:ok, note} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => path, "content" => content},
        actor: "api"
      )

    note
  end

  # The real job, so the note carries its index stamps.
  defp embed!(note, ctx) do
    assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: ctx.user.id})
    note
  end

  defp indexed!(ctx, path), do: ctx |> put(path, content()) |> embed!(ctx)

  # As 0.122.0 leaves a note it covered: the row at position 1 matches no
  # current chunk, by fingerprint or by text, and has the checksum of the text
  # it was built from. (The chunk's own checksum would match it by its text.)
  # Returns the note and the row's real fingerprint.
  defp covered!(ctx, path) do
    note = indexed!(ctx, path)
    [_, {1, sum, hmac}, _] = rows(note)
    assert sum not in [nil, 0, @other_sum], "HARNESS: no real checksum"
    set!(note, context_hmac: "unknown", slice_sum: @other_sum)
    {note, hmac}
  end

  defp set!(note, fields) do
    {1, _} =
      Repo.update_all(
        from(c in ChunkPoint, where: c.note_id == ^note.id and c.position == 1),
        [set: fields],
        skip_tenant_check: true
      )
  end

  defp rows(note) do
    Repo.all(
      from(c in ChunkPoint,
        where: c.note_id == ^note.id,
        order_by: c.position,
        select: {c.position, c.slice_sum, c.context_hmac}
      ),
      skip_tenant_check: true
    )
  end

  defp sums(note), do: Enum.map(rows(note), &elem(&1, 1))
  defp marked?(note), do: Enum.at(sums(note), 1) == 0

  # `ctid` moves on any write to a row.
  defp versions,
    do: Repo.query!("SELECT point_id, ctid::text FROM chunk_points ORDER BY point_id").rows

  # The pass's result and its closing lines.
  defp pass(opts \\ []), do: logged(fn -> KeywordMarks.run_pass(opts) end)

  defp logged(fun) do
    {result, events} = LogCapture.with_events(fun)

    lines =
      for %{msg: {:string, msg}, meta: meta} <- events,
          msg = IO.iodata_to_binary(msg),
          msg =~ "keyword marks walk" do
        assert meta.loki_ship, "the line does not reach Loki"
        send(self(), {:left_ids, meta[:note_ids]})
        msg
      end

    {result, lines}
  end

  defp flush_voyage do
    receive do
      :voyage -> flush_voyage()
    after
      0 -> :ok
    end
  end

  test "marks only the covered row of only the covered note, for free", ctx do
    {note, _hmac} = covered!(ctx, "Iron.md")
    fine = indexed!(ctx, "Fine.md")
    [first, _, third] = sums(note)
    before = sums(fine)
    flush_voyage()
    jobs = Repo.aggregate(Oban.Job, :count)
    fed = Repo.query!("SELECT count(*) FROM keyword_feed").rows

    assert {:done, ["keyword marks walk done: checked=2 marked=1 left=0 edited=0"]} = pass()

    assert sums(note) == [first, 0, third]
    assert sums(fine) == before
    assert Repo.aggregate(Oban.Job, :count) == jobs
    assert Repo.query!("SELECT count(*) FROM keyword_feed").rows == fed
    refute_received :voyage
    assert Cursor.get(@cursor) == nil
  end

  # The case the walk is for: a pass keeps the covered point (its fingerprint
  # fits again), and only the mark says kwsearch holds other text for it.
  for walked? <- [true, false] do
    @tag walked: walked?
    test "a later edit feeds the covered row its own text only after the walk (walked: #{walked?})",
         %{walked: walked?} = ctx do
      {note, hmac} = covered!(ctx, "Iron.md")
      if walked?, do: assert({:done, _} = pass())
      set!(note, context_hmac: hmac)

      kept =
        Repo.one!(
          from(c in ChunkPoint,
            where: c.note_id == ^note.id and c.position == 1,
            select: c.point_id
          ),
          skip_tenant_check: true
        )

      Repo.query!("DELETE FROM keyword_feed")
      _ = put(ctx, "Iron.md", content() <> "\n\n## Delta\n\nDelta #{@pad}")
      embed!(note, ctx)

      fed =
        Repo.query!("SELECT point_id::text FROM keyword_feed WHERE terms IS NOT NULL").rows
        |> List.flatten()

      assert to_string(kept) in Enum.map(points(note), &to_string/1), "HARNESS: not kept"
      assert to_string(kept) in fed == walked?
      # Real checksums again: fed whole once, not on every edit.
      refute Enum.any?(sums(note), &(&1 in [0, nil]))
    end
  end

  defp points(note) do
    Repo.all(from(c in ChunkPoint, where: c.note_id == ^note.id, select: c.point_id),
      skip_tenant_check: true
    )
  end

  test "stops at its budget and resumes where it was, each note once", ctx do
    notes = for i <- 1..3, do: ctx |> covered!("N#{i}.md") |> elem(0)
    notes = Enum.sort_by(notes, & &1.id)
    one = [budget_ms: 0, page: 1]

    assert {{:more, [hit_budget: true]}, ["keyword marks walk stopped: checked=1 marked=1" <> _]} =
             pass(one)

    assert Enum.map(notes, &marked?/1) == [true, false, false]
    assert %{"note" => at, "checked" => 1} = Cursor.get(@cursor)
    assert at == hd(notes).id

    # In another process: only the stored cursor carries over, as after a
    # restart or on the next node.
    resumed = Task.async(fn -> KeywordMarks.run_pass(one) end)
    assert {:more, [hit_budget: true]} = Task.await(resumed, 30_000)
    assert Enum.map(notes, &marked?/1) == [true, true, false]

    assert {:done, ["keyword marks walk done: checked=3 marked=3 left=0 edited=0"]} = pass()
    assert Enum.all?(notes, &marked?/1)
  end

  test "a note edited before the walk reaches it is counted, not marked", ctx do
    {note, _hmac} = covered!(ctx, "Iron.md")
    before = sums(note)
    # Its own index pass is due and has not run.
    _ = put(ctx, "Iron.md", content() <> "\n\n## Delta\n\nDelta #{@pad}")

    assert {:done, ["keyword marks walk done: checked=1 marked=0 left=0 edited=1"]} = pass()
    assert sums(note) == before
  end

  test "a note edited between the read and the mark is left to try again", ctx do
    {note, _hmac} = covered!(ctx, "Iron.md")
    before = sums(note)
    read = Bulk.read(to_string(ctx.user.id), [note.id])
    _ = put(ctx, "Iron.md", content() <> "\n\n## Delta\n\nDelta #{@pad}")

    assert Bulk.mark(ctx.user, [note.id], read) == %{marked: 0, edited: 0, left: [note.id]}
    assert sums(note) == before
  end

  test "a note it cannot read stays open, alone, until it can", ctx do
    :ok = Engram.KeylessNotes.install_shape!()
    {note, _hmac} = covered!(ctx, "Iron.md")
    _fine = indexed!(ctx, "Fine.md")
    :ok = Engram.KeylessNotes.keyless!(note.id)
    id = Ecto.UUID.dump!(note.id)
    %{rows: [[stamp]]} = Repo.query!("SELECT name_stamp FROM notes WHERE id = $1", [id])
    # A stale name stamp: no path derives, so its chunks cannot be cut.
    Repo.query!("UPDATE notes SET name_stamp = '\\x00'::bytea WHERE id = $1", [id])

    line = "keyword marks walk done: checked=2 marked=0 left=1 edited=0"
    assert {{:more, [left: 1]}, [^line]} = pass()
    # By id, or nobody could find the note that holds the line over 0.
    left = to_string(note.id)
    assert_received {:left_ids, ^left}
    # No second walk: the number of notes checked stays.
    assert {{:more, [left: 1]}, [^line]} = pass()
    refute 0 in sums(note)

    Repo.query!("UPDATE notes SET name_stamp = $2 WHERE id = $1", [id, stamp])
    assert {:done, ["keyword marks walk done: checked=2 marked=1 left=0 edited=0"]} = pass()
    assert marked?(note)
  end

  test "each tenant's notes are marked under their own user", ctx do
    {:ok, other} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    theirs = %{user: other, vault: insert(:vault, user: other)}
    {mine, _} = covered!(ctx, "Iron.md")
    {note, _} = covered!(theirs, "Iron.md")

    assert Bulk.mark(ctx.user, [mine.id]) == %{marked: 1, edited: 0, left: []}
    refute marked?(note)

    assert {:done, ["keyword marks walk done: checked=2 marked=1" <> _]} = pass()
    assert marked?(note)
  end

  test "through the runner: once, then a second run reads and writes nothing", ctx do
    {note, _hmac} = covered!(ctx, "Iron.md")

    assert {:done, [_]} = logged(fn -> DataMigrationsRunner.run(KeywordMarks) end)
    assert marked?(note)
    after_first = versions()

    assert {:skipped, []} = logged(fn -> DataMigrationsRunner.run(KeywordMarks) end)
    # A pass over marked notes writes nothing either.
    assert {:done, ["keyword marks walk done: checked=1 marked=0 left=0 edited=0"]} = pass()
    assert versions() == after_first
  end

  test "off with the repair's switch, then runs once it is on", ctx do
    {note, _hmac} = covered!(ctx, "Iron.md")

    ServiceConfig.put_override(:keyword_reconcile, false)
    assert DataMigrationsRunner.run(KeywordMarks) == :skipped
    refute marked?(note)

    ServiceConfig.put_override(:keyword_reconcile, true)
    assert DataMigrationsRunner.run(KeywordMarks) == :done
    assert marked?(note)
  end

  test "without the feed it stays open, never stuck, and runs once the feed is on", ctx do
    {note, _hmac} = covered!(ctx, "Iron.md")

    ServiceConfig.put_override(:keyword_feed, false)
    assert DataMigrationsRunner.run(KeywordMarks) == :more
    refute marked?(note)

    long_ago = DateTime.add(DateTime.utc_now(), -30, :day)
    entry = from(e in DataMigrations.Entry, where: e.name == ^KeywordMarks.name())
    assert {1, _} = Repo.update_all(entry, set: [opened_at: long_ago])
    assert DataMigrationsRunner.run(KeywordMarks) == :more
    assert DateTime.diff(DateTime.utc_now(), Repo.one!(entry).opened_at) < 60

    ServiceConfig.put_override(:keyword_feed, true)
    assert DataMigrationsRunner.run(KeywordMarks) == :done
    assert marked?(note)
  end
end
