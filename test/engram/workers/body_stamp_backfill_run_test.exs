defmodule Engram.Workers.BodyStampBackfillRunTest do
  @moduledoc """
  The flag-run that empties old stored bodies (#3039): a full copy goes only
  when the CRDT state gives exactly that text back, only while saves store
  stamps themselves, and no note, device or reader notices.

  async: false: it walks every tenant's notes, and the flags source and the
  pressure reading are node-wide.
  """
  use EngramWeb.ConnCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import ExUnit.CaptureLog

  alias Engram.{Crypto, Notes, Repo, ServiceConfig, Vaults}
  alias Engram.Crypto.HMAC
  alias Engram.Maintenance.Cursor

  alias Engram.Notes.{
    BodyDrift,
    BodyStamp,
    BodyStampBackfill,
    CrdtBridge,
    CrdtCheckpoint,
    CrdtRegistry,
    CrdtUpdateLog,
    NoteBody,
    NoteWalk,
    Revision,
    Revisions
  }

  alias Engram.Test.FakePressure
  alias Engram.Workers.BodyStampBackfillRun, as: Run

  @cursor "body_stamp_backfill"
  @event [:engram, :notes, :body_stamp_backfill]
  @text "---\ntitle: Once\n---\nSECRET body\n"
  @board ~s({"nodes":[{"id":"n","type":"text","text":"SECRET","x":0,"y":0,"width":9,"height":9}],"edges":[]})

  setup :authed_api_conn

  setup %{user: user, vault: vault} do
    {:ok, user} = Crypto.ensure_user_dek(user)
    level = Logger.level()
    Logger.configure(level: :info)
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, @event, &__MODULE__.forward/4, self())

    on_exit(fn ->
      Logger.configure(level: level)
      :telemetry.detach(handler)
      FakePressure.reset()
    end)

    %{user: user, vault: vault}
  end

  def forward(_event, counts, _meta, pid), do: send(pid, {:stamp_run, counts})

  defp flag(value), do: ServiceConfig.put_override(:body_stamp_backfill, value)

  defp switches(value) do
    ServiceConfig.put_override(:body_from_state, value)
    ServiceConfig.put_override(:body_write_stop, value)
  end

  # A whole run in `mode`, its counts and log.
  defp run!(mode, opts \\ []) do
    flag("off")
    capture_log(fn -> assert :ok = Run.run() end)
    flag(mode)
    log = capture_log(fn -> assert :ok = Run.run(opts) end)
    row = Cursor.get(@cursor)
    assert row["state"] == "done"
    {row["snapshot"], log}
  end

  # Saved with the switches off, as before the write stop.
  defp make(user, vault, path, text \\ @text) do
    {:ok, n} = Notes.upsert_note(user, vault, %{path: path, content: text}, actor: "api")
    on_exit(fn -> CrdtRegistry.terminate_room(n.id) end)
    CrdtRegistry.terminate_room(n.id)
    n.id
  end

  defp old_body!(user, id, text) do
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: text}, user, id)
    Engram.Fixtures.write_note_body!(id, Map.take(enc, [:content_ciphertext, :content_nonce]))
  end

  defp state!(user, id, doc) do
    {:ok, state} = Yex.encode_state_as_update(doc)
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, id)
    Engram.Fixtures.write_note_body!(id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
  end

  defp raw(user, id), do: Repo.with_tenant!(user.id, fn -> Engram.Fixtures.raw_note!(id) end)
  defp stamped?(user, id), do: BodyStamp.stamped?(raw(user, id).content_ciphertext)

  defp stored(user, id) do
    {:ok, %{content: text}} = Crypto.decrypt_note_fields_stored(raw(user, id), user)
    text
  end

  # Runs `fun` while a note is being compared, the first `times`.
  defp during_compare(times, fun) do
    handler = {__MODULE__, :derive, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:engram, :nif, :call, :stop],
        fn _, _, meta, _ ->
          n = Process.get(:fired, 0)

          if meta.nif == :crdt_text and n < times do
            Process.put(:fired, n + 1)
            fun.()
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp rest(conn, path),
    do: conn |> get("/api/notes/#{path}") |> json_response(200) |> Map.take(~w(content version))

  defp mcp(conn, path) do
    reply = conn |> call_tool("read_notes", %{"paths" => [path]}) |> json_response(200)
    assert reply["result"]["isError"] != true
    inspect(reply["result"]["content"], printable_limit: :infinity)
  end

  describe "the switches" do
    test "off by default: no walk, no row, no metric", %{user: u, vault: v} do
      switches(true)
      switches(false)
      id = make(u, v, "a.md")
      switches(true)
      assert capture_log(fn -> assert :ok = perform_job(Run, %{}) end) == ""
      assert Cursor.get(@cursor) == nil
      refute stamped?(u, id)
      refute_received {:stamp_run, _}
    end

    test "a dry run needs neither switch, counts and writes nothing", %{user: u, vault: v} do
      id = make(u, v, "Secret/a.md")
      make(u, v, "Secret/b.canvas", @board)
      make(u, v, "Secret/c.txt")
      before = raw(u, id)
      {counts, log} = run!("dry_run")

      assert %{"met" => 3, "would_stamp" => 2, "stamped" => 0, "kept" => 1} = counts
      assert counts["kinds"] == %{"text" => 1, "canvas" => 1}
      assert raw(u, id) == before
      assert_received {:stamp_run, %{completed: 1, dry_run: 1, would_stamp: 2, kept: 1}}
      for word <- ["SECRET", "Secret", id], do: refute(log =~ word)
    end

    test "on waits until both switches are on", %{user: u, vault: v} do
      id = make(u, v, "a.md")
      flag("on")

      for {read, stop} <- [{false, false}, {true, false}, {false, true}] do
        ServiceConfig.put_override(:body_from_state, read)
        ServiceConfig.put_override(:body_write_stop, stop)
        log = capture_log(fn -> assert :ok = Run.run() end)
        assert log =~ "body stamp backfill waiting"
        refute stamped?(u, id)
      end

      # Nor by its own function, whatever the caller asked.
      new = NoteWalk.new(BodyStampBackfill.spec())
      assert {:stopped, ^new} = BodyStampBackfill.advance(new, :on)
      refute stamped?(u, id)

      switches(true)
      assert :ok = Run.run()
      assert stamped?(u, id)
    end

    for key <- [:body_from_state, :body_write_stop, :body_stamp_backfill] do
      test "#{key} off while a note is compared: that note is not written",
           %{user: u, vault: v} do
        id = make(u, v, "a.md")
        switches(true)
        flag("on")
        value = if unquote(key) == :body_stamp_backfill, do: "off", else: false
        during_compare(1, fn -> ServiceConfig.put_override(unquote(key), value) end)

        capture_log(fn -> assert {:snooze, _} = Run.run() end)
        refute stamped?(u, id)
        # Not passed over: the next hop meets it first.
        assert %{"met" => 0, "last_id" => nil} = Cursor.get(@cursor)["snapshot"]

        switches(true)
        flag("on")
        assert :ok = Run.run()
        assert stamped?(u, id)
      end
    end
  end

  describe "what is stamped" do
    test "exactly what the state gives back; the rest keeps its text, by reason",
         %{user: u, vault: v} do
      md = make(u, v, "a.md")
      canvas = make(u, v, "b.canvas", @board)
      trashed = make(u, v, "gone.md")
      :ok = Notes.delete_note(u, v, "gone.md")

      kept = %{
        make(u, v, "c.txt") => "not_projectable",
        make(u, v, "UPPER.MD") => "not_projectable",
        make(u, v, "blank.canvas", BodyDrift.blank_canvas()) => "blank_canvas",
        make(u, v, "drift.md") => "text_differs",
        make(u, v, "space.md") => "text_differs",
        make(u, v, "nostate.md") => "no_state",
        make(u, v, "only.canvas", @board) => "text_differs",
        make(u, v, "old.md") => "old_key_format"
      }

      by = fn path -> Engram.Fixtures.raw_note_by_path!(u, path).id end
      old_body!(u, by.("drift.md"), @text <> "only here\n")
      # One byte of trailing space is not the same text.
      old_body!(u, by.("space.md"), @text <> " ")
      state!(u, by.("only.canvas"), CrdtBridge.new_doc())

      Engram.Fixtures.write_note_body!(by.("nostate.md"),
        crdt_state_ciphertext: nil,
        crdt_state_nonce: nil
      )

      empty = make(u, v, "empty.md", "")

      Repo.query!("UPDATE notes SET dek_version = 1 WHERE id = $1", [
        Ecto.UUID.dump!(by.("old.md"))
      ])

      before = for {id, _} <- kept, do: raw(u, id)

      switches(true)
      {counts, _} = run!("on")

      for id <- [md, canvas, trashed], do: assert(stamped?(u, id))
      assert raw(u, trashed).deleted_at
      assert before == for({id, _} <- kept, do: raw(u, id))
      refute stamped?(u, empty)

      assert %{"met" => 12, "stamped" => 3, "empty" => 1, "kept" => 8, "failed" => 0} = counts
      assert counts["why"] == kept |> Map.values() |> Enum.frequencies()
      assert counts["kinds"] == %{"text" => 2, "canvas" => 1}

      # Again: nothing left to do.
      {again, _} = run!("on")
      assert %{"stamped" => 0, "already_stamped" => 3, "kept" => 8} = again
    end

    test "a note in a trashed vault, and it reads right once the vault is back",
         %{user: u, vault: v} do
      id = make(u, v, "a.md")
      {:ok, _} = Vaults.delete_vault(u, v.id)
      switches(true)
      {%{"stamped" => 1}, _} = run!("on")
      assert stamped?(u, id)

      Repo.query!("UPDATE vaults SET deleted_at = NULL WHERE id = $1", [Ecto.UUID.dump!(v.id)])
      v = Repo.get!(Engram.Vaults.Vault, v.id, skip_tenant_check: true)
      assert {:ok, %{content: @text}} = Notes.get_note_by_id(u, v, id)
    end

    test "a note that does not open is counted and logged by hashed id", %{user: u, vault: v} do
      bad = make(u, v, "Secret/bad.md")
      Engram.Fixtures.write_note_body!(bad, content_ciphertext: :crypto.strong_rand_bytes(64))
      good = make(u, v, "a.md")
      switches(true)
      {counts, log} = run!("on")

      assert %{"stamped" => 1, "failed" => 1} = counts
      assert counts["failed_why"] == %{"unreadable" => 1}
      assert stamped?(u, good)
      assert log =~ "body stamp backfill failed"
      assert log =~ HMAC.hash_id(bad)
      for word <- ["SECRET", "Secret", bad, good], do: refute(log =~ word)
    end
  end

  describe "a save between the compare and the write" do
    test "of the text: the newer text is kept, and judged on its own", %{user: u, vault: v} do
      id = make(u, v, "a.md")
      newer = @text <> "typed meanwhile\n"
      switches(true)
      during_compare(1, fn -> old_body!(u, id, newer) end)

      {counts, _} = run!("on")
      assert %{"stamped" => 0, "kept" => 1} = counts
      assert stored(u, id) == newer
    end

    test "of the state alone: the text is kept", %{user: u, vault: v} do
      id = make(u, v, "a.md")
      switches(true)
      during_compare(1, fn -> state!(u, id, CrdtBridge.new_doc()) end)

      {counts, _} = run!("on")
      assert %{"stamped" => 0, "kept" => 1} = counts
      assert stored(u, id) == @text
    end

    test "every time: given up, counted, left alone", %{user: u, vault: v} do
      id = make(u, v, "a.md")
      switches(true)
      during_compare(100, fn -> old_body!(u, id, @text) end)

      {counts, _} = run!("on")
      assert %{"stamped" => 0, "failed" => 1} = counts
      assert counts["failed_why"] == %{"moving" => 1}
      assert stored(u, id) == @text
    end
  end

  test "stops after the note in hand and resumes there", %{user: u, vault: v} do
    ids = for n <- 1..3, do: make(u, v, "#{n}.md")
    switches(true)
    flag("on")
    one = [pause_ms: 0, hop_ms: -1]

    assert {:snooze, _} = Run.run(one)
    after_one = Cursor.get(@cursor)
    assert after_one["snapshot"]["met"] == 1
    assert Enum.count(ids, &stamped?(u, &1)) == 1
    assert {:snooze, _} = Run.run(one)
    # The second hop died before it stored its counts.
    :ok = Cursor.put(@cursor, after_one)
    assert :ok = Run.run(pause_ms: 0)

    assert %{"met" => 3, "stamped" => 2, "already_stamped" => 1} = Cursor.get(@cursor)["snapshot"]
    assert Enum.all?(ids, &stamped?(u, &1))

    flag("off")
    assert :ok = Run.run()
    assert Cursor.get(@cursor) == nil
  end

  test "waits while the database is under pressure", %{user: u, vault: v} do
    id = make(u, v, "a.md")
    switches(true)
    flag("on")
    FakePressure.set(%{xact_s: 10_000})
    log = capture_log(fn -> assert {:snooze, _} = Run.run(hold_ms: 1, hop_ms: 20) end)
    assert log =~ "body stamp backfill holding"
    refute stamped?(u, id)
  end

  test "changes the stored text and nothing else, and tells no device", %{user: u, vault: v} do
    id = make(u, v, "a.md")
    notes = fn -> Repo.query!("SELECT n::text, n.xmin::text FROM notes n ORDER BY id").rows end

    bodies = fn ->
      Repo.query!(
        "SELECT content_bytes, state_bytes, crdt_ct, crdt_head, key_version FROM note_bodies"
      ).rows
    end

    seqs = fn -> Repo.query!("SELECT v::text FROM vaults v").rows end
    jobs = fn -> Repo.query!("SELECT count(*) FROM oban_jobs").rows end
    before = {notes.(), bodies.(), seqs.(), jobs.()}
    EngramWeb.Endpoint.subscribe("sync:#{u.id}:#{v.id}")

    switches(true)
    {%{"stamped" => 1}, _} = run!("on")

    assert stamped?(u, id)
    assert {notes.(), bodies.(), seqs.(), jobs.()} == before
    refute_receive %Phoenix.Socket.Broadcast{}, 50
    assert Engram.Fixtures.note_body_divergence(u.id) == []
  end

  describe "a note with pending edits" do
    setup %{user: u, vault: v} do
      id = make(u, v, "tail.md")
      {:ok, state} = Crypto.decrypt_crdt_state(raw(u, id), u)
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      {:ok, vector} = Yex.encode_state_vector(doc)
      body = Yex.Doc.get_text(doc, CrdtBridge.text_name())
      Yex.Text.insert(body, 0, "pending ")
      {:ok, update} = Yex.encode_state_as_update(doc, vector)
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, u, id)

      Repo.with_tenant!(u.id, fn ->
        Repo.insert!(%CrdtUpdateLog{
          note_id: id,
          user_id: u.id,
          vault_id: v.id,
          update_ciphertext: ct,
          update_nonce: nonce,
          inserted_at: DateTime.utc_now()
        })
      end)

      %{id: id, doc: doc}
    end

    test "is stamped: every read still gives the edits, and the next checkpoint folds them",
         %{conn: conn, user: u, vault: v, id: id, doc: doc} do
      edited = String.replace(@text, "SECRET", "pending SECRET")
      switches(true)
      before = rest(conn, "tail.md")
      assert before["content"] == edited

      {%{"stamped" => 1}, _} = run!("on")
      assert stored(u, id) == @text

      for value <- [true, false] do
        switches(value)
        assert rest(conn, "tail.md") == before
        assert mcp(conn, "tail.md") =~ "pending SECRET"
        {:ok, %{changes: changes}} = Notes.list_changes_by_seq(u, v, 0)
        assert Enum.find(changes, &(&1.id == id)).content == edited
      end

      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, id, doc)
      assert {:ok, %{content: ^edited}} = Notes.get_note_by_id(u, v, id)
    end

    test "that do not open: a read gives what it gave before", %{
      conn: conn,
      user: u,
      vault: v,
      id: id
    } do
      Repo.query!("DELETE FROM crdt_update_log")
      Engram.Fixtures.opaque_tail_row!(u.id, v.id, id)
      switches(true)

      capture_log(fn ->
        before = rest(conn, "tail.md")
        assert before["content"] == @text
        {%{"stamped" => 1}, _} = run!("on")

        for value <- [true, false] do
          switches(value)
          assert rest(conn, "tail.md") == before
        end
      end)
    end

    test "and no state keeps its stored text", %{user: u, id: id} do
      Engram.Fixtures.write_note_body!(id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)
      switches(true)
      {counts, _} = run!("on")
      assert %{"stamped" => 0, "why" => %{"no_state" => 1}} = counts
      assert stored(u, id) == @text
    end
  end

  test "a stamped old row reads back the same text by REST, MCP and history, switches on or off",
       %{conn: conn, user: u, vault: v} do
    md = make(u, v, "a.md")
    board = make(u, v, "b.canvas", @board)
    paths = ["a.md", "b.canvas"]
    before = for p <- paths, do: {rest(conn, p), mcp(conn, p)}
    assert {%{"content" => @text}, _} = hd(before)

    switches(true)
    {%{"stamped" => 2}, _} = run!("on")

    for value <- [true, false] do
      switches(value)
      assert before == for(p <- paths, do: {rest(conn, p), mcp(conn, p)})
    end

    # With the switches off again, as the loop left them: history gets the
    # text a save replaces, and that save stores its text in full.
    for id <- [md, board] do
      row = raw(u, id)
      old = stored(u, id)

      Repo.with_tenant!(u.id, fn ->
        assert :ok = Revisions.record_write(row, "sync", true, DateTime.utc_now())
      end)

      revs = Repo.with_tenant!(u.id, fn -> Repo.all(Revision) end)
      rev = Enum.find(revs, &(&1.note_id == id and &1.origin == "baseline"))
      assert {:ok, ^old} = Revisions.decrypt_pending(rev, u)
    end

    {:ok, _} = Notes.upsert_note(u, v, %{path: "a.md", content: "after\n"}, actor: "api")
    refute stamped?(u, md)
    assert rest(conn, "a.md")["content"] == "after\n"
  end

  test "NoteBody.stamp/2 refuses a row that moved", %{user: u, vault: v} do
    id = make(u, v, "a.md")
    row = raw(u, id)

    for stale <- [
          %{row | content_nonce: <<1, 0::96>>},
          %{row | crdt_state_nonce: <<1, 0::96>>}
        ] do
      refute Repo.with_tenant!(u.id, fn -> NoteBody.stamp(stale, :text) end)
      assert raw(u, id) == row
    end

    assert Repo.with_tenant!(u.id, fn -> NoteBody.stamp(row, :text) end)
  end
end
