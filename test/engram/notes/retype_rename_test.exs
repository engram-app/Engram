defmodule Engram.Notes.RetypeRenameTest do
  @moduledoc """
  A rename that changes the shape of a note's doc (`.canvas` to `.md` or back)
  converts the doc in the rename's transaction (#3492), so the first edit after
  it lands on the text instead of replacing it.

  Every test runs with each mix of the body switches (`BodyRead`, `BodyWrite`):
  the same text must be read whatever they say.
  """
  use Engram.DataCase,
    async: false,
    parameterize:
      for(from_state <- [false, true], stop <- [false, true], do: %{on: {from_state, stop}})

  use Oban.Testing, repo: Engram.Repo

  alias Engram.{Crypto, Fixtures, Notes, Repo, ServiceConfig, Vaults}

  alias Engram.Notes.{
    BodyStamp,
    CanvasCodec,
    CanvasHeal,
    CrdtBridge,
    CrdtCheckpoint,
    CrdtRegistry,
    CrdtUpdateLog
  }

  alias Yex.Sync.SharedDoc

  @board ~s({"nodes":[{"id":"a","type":"text","text":"Card","x":0,"y":0},{"id":"b","type":"text","text":"Bee","x":9,"y":9}],"edges":[{"id":"e","fromNode":"a","toNode":"b"}]})

  setup %{on: {from_state, stop}} do
    :ok = ServiceConfig.put_override(:body_from_state, from_state)
    :ok = ServiceConfig.put_override(:body_write_stop, stop)
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Vaults.register_vault(user, "Retype", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp note!(%{user: user, vault: vault}, path, content, opts \\ []) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{path: path, content: content}, [actor: "api"] ++ opts)

    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
    CrdtRegistry.terminate_room(note.id)
    note.id
  end

  defp rename!(%{user: user, vault: vault}, from, to) do
    {:ok, note} = Notes.rename_note(user, vault, from, to)
    note
  end

  defp raw(%{user: user}, id), do: Repo.with_tenant!(user.id, fn -> Fixtures.raw_note!(id) end)

  defp state(ctx, id) do
    {:ok, state} = Crypto.decrypt_crdt_state(raw(ctx, id), ctx.user)
    state
  end

  # What a device holds: the stored doc under its own client id.
  defp device(ctx, id) do
    {:ok, doc} = CrdtBridge.doc_from_state(state(ctx, id))
    doc
  end

  defp type!(doc, at, text), do: doc |> Yex.Doc.get_text("content") |> Yex.Text.insert(at, text)

  defp board!(doc, json), do: :ok = CanvasCodec.seed_into(doc, json)

  # The board of `json` with `fun` applied to its cards.
  defp with_cards(json, fun),
    do: json |> Jason.decode!() |> Map.update!("nodes", fun) |> Jason.encode!()

  defp card(id), do: %{"id" => id, "type" => "text", "text" => id, "x" => 1, "y" => 1}

  defp card_ids(text), do: text |> Jason.decode!() |> Map.fetch!("nodes") |> Enum.map(& &1["id"])

  defp tail!(%{user: user, vault: vault}, id, doc) do
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(Yex.encode_state_as_update!(doc), user, id)

    Repo.insert!(
      %CrdtUpdateLog{
        note_id: id,
        user_id: user.id,
        vault_id: vault.id,
        update_ciphertext: ct,
        update_nonce: nonce,
        inserted_at: DateTime.utc_now()
      },
      skip_tenant_check: true
    )
  end

  defp checkpoint!(%{user: user, vault: vault}, id, doc),
    do: CrdtCheckpoint.checkpoint(user.id, vault.id, id, doc)

  defp text(%{user: user, vault: vault}, id) do
    {:ok, note} = Notes.get_note_by_id(user, vault, id)
    note.content
  end

  # Every reader, with the switches as they were at the write and all others.
  defp assert_reads(%{user: user, vault: vault, on: {from_state, _}} = ctx, id, path, expected) do
    for read_state <- [from_state, not from_state] do
      :ok = ServiceConfig.put_override(:body_from_state, read_state)
      assert text(ctx, id) == expected
      assert {:ok, %{content: ^expected}} = Notes.get_note(user, vault, path)
      [{_, fetch}] = Notes.get_notes_within(user, vault, [path], 1_000_000)
      assert %{content: ^expected} = fetch.()
      {:ok, %{changes: changes}} = Notes.list_changes_by_seq(user, vault, 0)
      assert %{content: ^expected} = Enum.find(changes, &(&1.id == id))
      {:ok, worker} = Notes.fetch_note_for_worker(id, user.id)
      assert {:ok, %{content: ^expected}} = Crypto.maybe_decrypt_note_fields(worker, user)
    end

    :ok = ServiceConfig.put_override(:body_from_state, from_state)
  end

  describe "a canvas renamed to .md" do
    test "the doc holds the text, and the first edit keeps it", ctx do
      id = note!(ctx, "B.canvas", @board)
      json = text(ctx, id)
      renamed = rename!(ctx, "B.canvas", "B.md")

      assert renamed.content == json
      assert CrdtBridge.project(device(ctx, id), "B.md") == json
      assert_reads(ctx, id, "B.md", json)

      doc = device(ctx, id)
      type!(doc, 0, "typed ")
      checkpoint!(ctx, id, doc)
      assert_reads(ctx, id, "B.md", "typed " <> json)
    end

    test "a card only the update log holds is in the text", ctx do
      id = note!(ctx, "B.canvas", @board)
      doc = device(ctx, id)
      board!(doc, with_cards(@board, &(&1 ++ [card("late")])))
      tail!(ctx, id, doc)

      rename!(ctx, "B.canvas", "B.md")
      assert card_ids(text(ctx, id)) == ~w(a b late)
      assert_reads(ctx, id, "B.md", text(ctx, id))
    end

    test "a text that is no canvas goes into the doc", ctx do
      id = note!(ctx, "Bad.canvas", "not canvas JSON\n", keep_opaque_canvas: true)
      rename!(ctx, "Bad.canvas", "Bad.md")
      assert CrdtBridge.project(device(ctx, id), "Bad.md") == "not canvas JSON\n"
      assert_reads(ctx, id, "Bad.md", "not canvas JSON\n")
    end

    test "a board the server has not seen yet is not written as an empty one", ctx do
      {:ok, _} =
        Notes.genesis_crdt_note(ctx.user, ctx.vault, id = Ecto.UUID.generate(), "N.canvas")

      CrdtRegistry.terminate_room(id)
      rename!(ctx, "N.canvas", "N.md")
      assert_reads(ctx, id, "N.md", "")
    end

    test "the doc is only converted when the type changes", ctx do
      id = note!(ctx, "B.canvas", @board)
      before = raw(ctx, id)
      rename!(ctx, "B.canvas", "C.canvas")
      now = raw(ctx, id)
      assert now.crdt_state_nonce == before.crdt_state_nonce
      assert now.version == before.version
    end
  end

  describe "a .md renamed to .canvas" do
    test "board JSON reaches the maps, and nothing a client writes to its file", ctx do
      id = note!(ctx, "B.md", @board)
      rename!(ctx, "B.md", "B.canvas")
      doc = device(ctx, id)

      refute CanvasCodec.empty?(doc)
      assert Yex.Map.to_map(Yex.Doc.get_map(doc, "canvas_meta")) == %{}
      # Not cleared: a plugin that still shows the old type writes what it holds.
      assert CrdtBridge.body_of(doc) == @board
      assert_reads(ctx, id, "B.canvas", CanvasCodec.project(doc))
    end

    test "a card deleted after it does not come back", ctx do
      id = note!(ctx, "B.md", @board)
      rename!(ctx, "B.md", "B.canvas")
      doc = device(ctx, id)
      board!(doc, with_cards(@board, &Enum.take(&1, 1)))
      checkpoint!(ctx, id, doc)

      assert card_ids(text(ctx, id)) == ["a"]
      assert_reads(ctx, id, "B.canvas", text(ctx, id))

      # Nor by the sweep that lifts canvas JSON out of a doc's text.
      :ok = ServiceConfig.put_override(:canvas_shape_heal, true)
      assert CanvasHeal.heal_swept(ctx.user, ctx.vault.id, id) == :ok
      assert card_ids(text(ctx, id)) == ["a"]
    end

    test "the same after a move by a save", ctx do
      id = note!(ctx, "B.md", @board)
      {:ok, _} = Notes.genesis_crdt_note(ctx.user, ctx.vault, id, "B.canvas")
      doc = device(ctx, id)
      board!(doc, with_cards(@board, &Enum.take(&1, 1)))
      checkpoint!(ctx, id, doc)
      assert card_ids(text(ctx, id)) == ["a"]
    end

    test "text that is no canvas stays, with an edit only the update log holds", ctx do
      id = note!(ctx, "T.md", "some text\n")
      doc = device(ctx, id)
      type!(doc, 0, "new ")
      tail!(ctx, id, doc)

      rename!(ctx, "T.md", "T.canvas")
      assert_reads(ctx, id, "T.canvas", "new some text\n")
      checkpoint!(ctx, id, device(ctx, id))
      assert_reads(ctx, id, "T.canvas", "new some text\n")

      rename!(ctx, "T.canvas", "T.md")
      assert_reads(ctx, id, "T.md", "new some text\n")
    end
  end

  describe "renames in a row" do
    test "board, .md, board, edit, .md ends with the current text", ctx do
      id = note!(ctx, "B.canvas", @board)
      rename!(ctx, "B.canvas", "B.md")
      rename!(ctx, "B.md", "B.canvas")

      doc = device(ctx, id)
      board!(doc, with_cards(@board, &(&1 ++ [card("new")])))
      checkpoint!(ctx, id, doc)
      board = text(ctx, id)

      rename!(ctx, "B.canvas", "B.md")
      assert_reads(ctx, id, "B.md", board)
      checkpoint!(ctx, id, device(ctx, id))
      assert_reads(ctx, id, "B.md", board)
      assert card_ids(board) == ~w(a b new)
    end

    test "the same with the board edited as a .md in between", ctx do
      id = note!(ctx, "B.canvas", @board)
      rename!(ctx, "B.canvas", "B.md")
      # The save puts this text in the doc, where it stays through the next two.
      note!(ctx, "B.md", with_cards(@board, &(&1 ++ [card("md")])))
      rename!(ctx, "B.md", "B.canvas")
      assert card_ids(text(ctx, id)) == ~w(a b md)

      doc = device(ctx, id)
      board!(doc, with_cards(@board, &(&1 ++ [card("new")])))
      checkpoint!(ctx, id, doc)
      board = text(ctx, id)
      assert card_ids(board) == ~w(a b new)

      rename!(ctx, "B.canvas", "B.md")
      checkpoint!(ctx, id, device(ctx, id))
      assert_reads(ctx, id, "B.md", board)
    end

    test ".md edited to text that is no board, then back: the old board is not read", ctx do
      id = note!(ctx, "B.canvas", @board)
      rename!(ctx, "B.canvas", "B.md")
      note!(ctx, "B.md", "my notes\n")
      rename!(ctx, "B.md", "B.canvas")

      assert_reads(ctx, id, "B.canvas", "my notes\n")
      checkpoint!(ctx, id, device(ctx, id))
      assert_reads(ctx, id, "B.canvas", "my notes\n")
    end

    test "a card made offline during the rename is there after the undo", ctx do
      id = note!(ctx, "B.canvas", @board)
      offline = device(ctx, id)
      rename!(ctx, "B.canvas", "B.md")
      board!(offline, with_cards(@board, &(&1 ++ [card("offline")])))
      tail!(ctx, id, offline)
      refute text(ctx, id) == ""

      rename!(ctx, "B.md", "B.canvas")
      assert Enum.sort(card_ids(text(ctx, id))) == ~w(a b offline)
      assert_reads(ctx, id, "B.canvas", text(ctx, id))
    end

    for {name, body} <- [
          {"board JSON", @board},
          {"plain text", "---\ntags: [x]\n---\nsome text\n"}
        ] do
      test "text typed offline during the rename is there after the undo: #{name}", ctx do
        body = unquote(body)
        id = note!(ctx, "T.md", body)
        body = text(ctx, id)
        offline = device(ctx, id)
        rename!(ctx, "T.md", "T.canvas")
        at = offline |> Yex.Doc.get_text("content") |> Yex.Text.length()
        type!(offline, at, "offline\n")
        tail!(ctx, id, offline)

        rename!(ctx, "T.canvas", "T.md")
        assert_reads(ctx, id, "T.md", body <> "offline\n")
      end
    end

    test "undo gives the first text back", ctx do
      id = note!(ctx, "B.canvas", @board)
      json = text(ctx, id)

      for _ <- 1..2,
          {from, to} <- [{"B.canvas", "B.md"}, {"B.md", "B.canvas"}],
          do: rename!(ctx, from, to)

      assert_reads(ctx, id, "B.canvas", json)
    end
  end

  describe "with clients" do
    test "an open room gets the text, and typing in it keeps the text", ctx do
      id = note!(ctx, "B.canvas", @board)
      json = text(ctx, id)
      {:ok, room} = CrdtRegistry.ensure_started(ctx.user.id, ctx.vault.id, id)
      rename!(ctx, "B.canvas", "B.md")

      SharedDoc.update_doc(room, fn doc -> type!(doc, 0, "typed ") end)
      doc = SharedDoc.get_doc(room)
      assert CrdtBridge.project(doc, "B.md") == "typed " <> json
      assert text(ctx, id) == "typed " <> json
      checkpoint!(ctx, id, doc)
      assert_reads(ctx, id, "B.md", "typed " <> json)
    end

    test "a client that creates the note at its new path does not double the text", ctx do
      id = note!(ctx, "B.canvas", @board)
      json = text(ctx, id)
      rename!(ctx, "B.canvas", "B.md")
      {:ok, _} = Notes.genesis_crdt_note(ctx.user, ctx.vault, id, "B.md")
      assert_reads(ctx, id, "B.md", json)
    end

    test "a client that sends its own text on the renaming create sets the text once", ctx do
      id = note!(ctx, "B.canvas", @board)
      # The plugin's rename by REST: the old path goes, the id comes back at the new one.
      :ok = Notes.delete_note(ctx.user, ctx.vault, "B.canvas")
      attrs = %{path: "B.md", content: @board, id: id}
      {:ok, %{id: ^id}} = Notes.upsert_note(ctx.user, ctx.vault, attrs, actor: "sync")
      assert_reads(ctx, id, "B.md", @board)
      assert CrdtBridge.project(device(ctx, id), "B.md") == @board
    end
  end

  test "a changed text is indexed again and takes a version, an equal one keeps its hash", ctx do
    id = note!(ctx, "B.md", @board)
    before = raw(ctx, id)
    Repo.delete_all(Oban.Job, skip_tenant_check: true)

    # The board's own format is not the file's.
    rename!(ctx, "B.md", "B.canvas")
    now = raw(ctx, id)
    assert now.content_hash != before.content_hash
    assert now.version == before.version + 1
    assert [_] = all_enqueued(worker: Engram.Workers.NoteCommitted, args: %{note_id: id})

    Repo.delete_all(Oban.Job, skip_tenant_check: true)
    rename!(ctx, "B.canvas", "C.canvas")
    assert raw(ctx, id).content_hash == now.content_hash
    assert [] = all_enqueued(worker: Engram.Workers.NoteCommitted)
  end

  test "the stored body follows the write stop", %{on: on} = ctx do
    id = note!(ctx, "B.canvas", @board)
    rename!(ctx, "B.canvas", "B.md")
    assert BodyStamp.stamped?(raw(ctx, id).content_ciphertext) == (on == {true, true})
  end

  defp revisions(ctx, id) do
    Repo.with_tenant!(ctx.user.id, fn ->
      Repo.all(Ecto.Query.from(r in Notes.Revision, where: r.note_id == ^id))
    end)
  end

  defp history(ctx, id),
    do: ctx |> revisions(id) |> Enum.map(&Notes.Revisions.decrypt_pending(&1, ctx.user))

  test "a late edit in the old type is not lost without a copy", ctx do
    id = note!(ctx, "B.canvas", @board)
    device = device(ctx, id)
    rename!(ctx, "B.canvas", "B.md")
    board!(device, with_cards(@board, &(&1 ++ [card("late")])))
    tail!(ctx, id, device)
    checkpoint!(ctx, id, device(ctx, id))

    note!(ctx, "B.md", with_cards(@board, &(&1 ++ [card("md")])))
    rename!(ctx, "B.md", "B.canvas")

    kept = Enum.any?(history(ctx, id), &(match?({:ok, _}, &1) and elem(&1, 1) =~ "late"))
    assert "late" in card_ids(text(ctx, id)) or kept
  end

  test "a rename back over a half nobody wrote to keeps no copy", ctx do
    for {from, to, first, then} <- [
          {"T.md", "T.canvas", @board, with_cards(@board, &(&1 ++ [card("new")]))},
          {"B.canvas", "B.md", @board, with_cards(@board, &(&1 ++ [card("new")]))},
          {"C.canvas", "C.md", @board, "some text\n"}
        ] do
      id = note!(ctx, from, first)
      rename!(ctx, from, to)
      note!(ctx, to, then)
      rename!(ctx, to, from)
      assert {from, []} == {from, drifts(ctx, id)}
    end
  end

  test "a board only the text held is there after a rename and an undo", ctx do
    id = note!(ctx, "L.canvas", "")
    device = device(ctx, id)
    type!(device, 0, @board)
    tail!(ctx, id, device)
    rename!(ctx, "L.canvas", "L.md")
    assert card_ids(text(ctx, id)) == ["a", "b"]
    rename!(ctx, "L.md", "L.canvas")
    assert card_ids(text(ctx, id)) == ["a", "b"]
    assert card_ids(CanvasCodec.project(device(ctx, id))) == ["a", "b"]
  end

  test "a card deleted while the note is a .md stays deleted after the undo", ctx do
    id = note!(ctx, "D.canvas", @board)
    device = device(ctx, id)
    rename!(ctx, "D.canvas", "D.md")
    board!(device, with_cards(@board, &Enum.take(&1, 1)))
    tail!(ctx, id, device)
    checkpoint!(ctx, id, device(ctx, id))
    rename!(ctx, "D.md", "D.canvas")
    assert card_ids(text(ctx, id)) == ["a"]
    assert card_ids(CanvasCodec.project(device(ctx, id))) == ["a"]
  end

  test "a card in a half from a rename before the mark is not lost without a copy", ctx do
    id = note!(ctx, "O.md", @board)
    device = device(ctx, id)
    board!(device, with_cards("{\"nodes\":[]}", fn _ -> [card("late")] end))
    tail!(ctx, id, device)
    checkpoint!(ctx, id, device(ctx, id))
    rename!(ctx, "O.md", "O.canvas")

    kept = Enum.any?(history(ctx, id), &(match?({:ok, _}, &1) and elem(&1, 1) =~ "late"))
    assert "late" in card_ids(text(ctx, id)) or kept
  end

  test "an edit that commits while the rename runs is there after the undo", ctx do
    id = note!(ctx, "T.md", "some text\n")
    doc = device(ctx, id)
    type!(doc, 0, "TYPED ")
    me = self()
    fired = :counters.new(1, [])

    :telemetry.attach(
      "retype-race",
      [:engram, :repo, :query],
      fn _, _, %{query: sql}, _ ->
        if self() == me and sql =~ "SELECT" and sql =~ "crdt_update_log" and
             :counters.get(fired, 1) == 0 do
          :counters.add(fired, 1, 1)
          tail!(ctx, id, doc)
        end
      end,
      nil
    )

    try do
      rename!(ctx, "T.md", "T.canvas")
    after
      :telemetry.detach("retype-race")
    end

    assert :counters.get(fired, 1) == 1
    rename!(ctx, "T.canvas", "T.md")
    assert text(ctx, id) == "TYPED some text\n"
  end

  defp drifts(ctx, id), do: Enum.filter(revisions(ctx, id), &(&1.origin == "drift"))

  # Runs `fun` once, in this process, right after the first query that matches.
  defp once_after(match, fun, run) do
    me = self()
    n = :counters.new(1, [])

    :telemetry.attach(
      "delta-once",
      [:engram, :repo, :query],
      fn _, _, %{query: q}, _ ->
        if self() == me and q =~ match and :counters.get(n, 1) == 0 do
          :counters.add(n, 1, 1)
          fun.()
        end
      end,
      nil
    )

    try do
      run.()
    after
      :telemetry.detach("delta-once")
      assert :counters.get(n, 1) == 1
    end
  end

  # B.md whose board half got a card from a device with the old type.
  defp late!(ctx, name, card) do
    id = note!(ctx, name <> ".canvas", @board)
    device = device(ctx, id)
    rename!(ctx, name <> ".canvas", name <> ".md")
    board!(device, with_cards(@board, &(&1 ++ [card(card)])))
    tail!(ctx, id, device)
    checkpoint!(ctx, id, device(ctx, id))
    note!(ctx, name <> ".md", with_cards(@board, &(&1 ++ [card("md")])))
    id
  end

  test "a lost fence leaves one copy, not two", ctx do
    id = late!(ctx, "R", "late")

    bump = fn ->
      Repo.update_all(Ecto.Query.from(n in Notes.Note, where: n.id == ^id), [inc: [seq: 1]],
        skip_tenant_check: true
      )
    end

    once_after("change_seq = ", bump, fn -> rename!(ctx, "R.md", "R.canvas") end)
    assert length(drifts(ctx, id)) == 1
  end

  test "a rename that a key rotation overtook makes no copy", ctx do
    id = late!(ctx, "K", "late")

    lock = fn ->
      Repo.update_all(
        Ecto.Query.from(u in Engram.Accounts.User, where: u.id == ^ctx.user.id),
        [set: [dek_rotation_locked_at: DateTime.utc_now(:microsecond)]],
        skip_tenant_check: true
      )

      Engram.Accounts.evict_user(ctx.user.id)
    end

    assert_raise Crypto.RotationInProgressError, fn ->
      once_after("crdt_update_log", lock, fn ->
        Notes.rename_note(ctx.user, ctx.vault, "K.md", "K.canvas")
      end)
    end

    Repo.update_all(
      Ecto.Query.from(u in Engram.Accounts.User, where: u.id == ^ctx.user.id),
      [set: [dek_rotation_locked_at: nil]],
      skip_tenant_check: true
    )

    assert drifts(ctx, id) == []
  end

  test "a note holds at most max_drift_copies", ctx do
    id = late!(ctx, "M", "late0")
    rename!(ctx, "M.md", "M.canvas")

    for i <- 1..21 do
      dev = device(ctx, id)
      rename!(ctx, "M.canvas", "M.md")
      board!(dev, with_cards(@board, &(&1 ++ [card("late#{i}")])))
      tail!(ctx, id, dev)
      checkpoint!(ctx, id, device(ctx, id))
      note!(ctx, "M.md", with_cards(@board, &(&1 ++ [card("md#{i}")])))
      rename!(ctx, "M.md", "M.canvas")
    end

    assert length(drifts(ctx, id)) <= Notes.Revisions.max_drift_copies()
  end
end
