defmodule Engram.Links.CanvasRenameTest do
  @moduledoc """
  A rename updates the links inside a canvas: wikilinks and markdown links in
  its text cards, and the path of its file cards (Engram#3196). End to end:
  the extraction job stores the links, a real rename enqueues the rewrite.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Attachments, Fixtures, Folders, Links, Notes, Vaults}
  alias Engram.Links.Rewriter
  alias Engram.Notes.{CrdtBridge, CrdtPersistence, CrdtRegistry}
  alias Engram.Workers.{ExtractNoteLinks, RewriteNoteLinks}
  alias Yex.Sync.SharedDoc

  # A device's client id at its hardest: one above the highest id the rewrite
  # may draw (`CrdtBridge.yielding_doc/0`), so a rewrite that drew from the full
  # range would beat it nearly every time.
  @device_id 0x10_0001

  setup do
    tenant!()
  end

  defp tenant! do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Vaults.register_vault(user, "Boards", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp text(id, text), do: %{"id" => id, "type" => "text", "text" => text} |> placed()
  defp file(id, path), do: %{"id" => id, "type" => "file", "file" => path} |> placed()

  defp placed(node),
    do: Map.merge(%{"x" => 1.5, "y" => 0, "width" => 250, "height" => 60, "color" => "4"}, node)

  defp write!(%{user: user, vault: vault}, path, content) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    note
  end

  defp canvas!(ctx, path, nodes) do
    edges = [%{"id" => "e1", "fromNode" => "a", "toNode" => "b"}]
    note = write!(ctx, path, Jason.encode!(%{"nodes" => nodes, "edges" => edges}))
    extract!(ctx, note)
    note
  end

  defp extract!(%{user: user}, note),
    do: assert(:ok = perform_job(ExtractNoteLinks, %{note_id: note.id, user_id: user.id}))

  # Every rewrite the rename enqueued, its sweep and repairs included. The rows
  # stay, completed as Oban leaves them: the repair finds a rename by its row.
  defp settle! do
    case all_enqueued(worker: RewriteNoteLinks) do
      [] ->
        :ok

      jobs ->
        for job <- jobs do
          assert :ok = perform_job(RewriteNoteLinks, job.args)
          complete!(job.id)
        end

        settle!()
    end
  end

  defp complete!(job_id) do
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job_id),
      set: [state: "completed", completed_at: DateTime.utc_now()]
    )
  end

  defp rename!(%{user: user, vault: vault}, old, new) do
    {:ok, note} = Notes.rename_note(user, vault, old, new, actor: "mcp")
    settle!()
    note
  end

  defp board(%{user: user}, note) do
    {:ok, text} = Notes.authoritative_content(user, Fixtures.raw_note!(note.id))
    Jason.decode!(text)
  end

  defp card(ctx, note, id), do: Enum.find(board(ctx, note)["nodes"], &(&1["id"] == id))

  defp doc!(%{user: user}, note) do
    row = Fixtures.raw_note!(note.id)
    {:ok, state} = Engram.Crypto.decrypt_crdt_state(row, user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        CrdtPersistence.replay_tail(doc, user, note.id, row.vault_id)
      end)

    doc
  end

  # A device's own copy of the board as it is now, to edit offline.
  defp device_copy(ctx, note) do
    device = Yex.Doc.with_options(%{CrdtBridge.doc_options() | client_id: @device_id})
    :ok = Yex.apply_update(device, Yex.encode_state_as_update!(doc!(ctx, note)))
    device
  end

  defp edit!(doc, id, changes) do
    nodes = Yex.Doc.get_map(doc, "nodes")
    Yex.Map.set(nodes, id, Map.merge(Yex.Map.fetch!(nodes, id), changes))
  end

  # The device comes online: its edits reach the board, and the jobs they queue run.
  defp sync!(%{user: user, vault: vault} = ctx, device, note) do
    delta = Yex.encode_state_as_update!(device, Yex.encode_state_vector!(doc!(ctx, note)))
    state = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
    _ = CrdtPersistence.update_v1(state, delta, nil, device)

    # The column defaults to now(), which in the sandbox is when the TEST began,
    # so the edit would read as older than the rename before it.
    Repo.update_all(
      from(l in Engram.Notes.CrdtUpdateLog, where: l.note_id == ^note.id),
      [set: [inserted_at: DateTime.utc_now()]],
      skip_tenant_check: true
    )

    extract!(ctx, note)
    settle!()
  end

  defp attachment!(%{user: user, vault: vault}, path) do
    {:ok, _} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("png bytes"),
        "mime_type" => "image/png"
      })
  end

  defp nodes!(doc), do: Engram.Notes.CanvasCodec.nodes(doc)

  defp tail_count(note) do
    Repo.aggregate(
      from(l in Engram.Notes.CrdtUpdateLog, where: l.note_id == ^note.id),
      :count,
      skip_tenant_check: true
    )
  end

  describe "text cards" do
    test "a wikilink follows the rename, with its alias, heading and embed", ctx do
      write!(ctx, "Old.md", "# t")

      board =
        canvas!(ctx, "B.canvas", [
          text("a", "see [[Old]] and [[Old#H|shown]] and ![[Old]]"),
          text("b", "nothing here")
        ])

      before = board(ctx, board)
      rename!(ctx, "Old.md", "Fresh.md")

      assert card(ctx, board, "a")["text"] ==
               "see [[Fresh]] and [[Fresh#H|shown]] and ![[Fresh]]"

      # Nothing else on the board changed.
      assert put_text(board(ctx, board), "a", "") == put_text(before, "a", "")
    end

    test "a markdown link follows the rename, encoded", ctx do
      write!(ctx, "Notes/Old.md", "# t")
      board = canvas!(ctx, "B.canvas", [text("a", "go [there](Notes/Old.md#H) now")])

      rename!(ctx, "Notes/Old.md", "Notes/New name.md")

      assert card(ctx, board, "a")["text"] == "go [there](Notes/New%20name.md#H) now"
    end

    test "quotes, newlines and unicode around the link are kept", ctx do
      write!(ctx, "Old.md", "# t")
      board = canvas!(ctx, "B.canvas", [text("a", ~s(---\nsay "é𝄞"\t[[Old]]\n---\n\\ end))])

      rename!(ctx, "Old.md", "Fresh é𝄞.md")

      assert card(ctx, board, "a")["text"] ==
               ~s(---\nsay "é𝄞"\t[[Fresh é𝄞]]\n---\n\\ end)
    end

    test "a link in a code block and a card's other fields are left alone", ctx do
      write!(ctx, "Old.md", "# t")
      code = text("a", "```\n[[Old]]\n```\n[[Old]]")
      group = placed(%{"id" => "g", "type" => "group", "label" => "[[Old]]"})
      board = canvas!(ctx, "B.canvas", [code, group])

      rename!(ctx, "Old.md", "Fresh.md")

      assert card(ctx, board, "a")["text"] == "```\n[[Old]]\n```\n[[Fresh]]"
      assert card(ctx, board, "g")["label"] == "[[Old]]"
    end
  end

  describe "file cards" do
    test "the path follows a rename and a move; the subpath stays", ctx do
      write!(ctx, "Notes/Old.md", "# t")

      board =
        canvas!(ctx, "B.canvas", [
          file("a", "Notes/Old.md") |> Map.put("subpath", "#Heading"),
          text("b", "x")
        ])

      rename!(ctx, "Notes/Old.md", "Notes/Fresh.md")
      assert %{"file" => "Notes/Fresh.md", "subpath" => "#Heading"} = card(ctx, board, "a")

      rename!(ctx, "Notes/Fresh.md", "Fresh.md")
      assert %{"file" => "Fresh.md", "subpath" => "#Heading"} = card(ctx, board, "a")

      # A root-level card is a bare name: a folder-only move still changes it.
      rename!(ctx, "Fresh.md", "Archive/Fresh.md")
      assert %{"file" => "Archive/Fresh.md"} = card(ctx, board, "a")
    end

    test "an attachment's path follows its move", %{user: user, vault: vault} = ctx do
      attachment!(ctx, "img/old.png")
      board = canvas!(ctx, "B.canvas", [file("a", "img/old.png"), text("b", "![[old.png]]")])

      {:ok, _} = Attachments.move_attachment(user, vault, "img/old.png", "pics/new.png")
      settle!()

      assert card(ctx, board, "a")["file"] == "pics/new.png"
      assert card(ctx, board, "b")["text"] == "![[new.png]]"
    end

    test "a folder rename moves the path", %{user: user, vault: vault} = ctx do
      write!(ctx, "docs/A.md", "# a")
      write!(ctx, "docs/B.md", "# b")

      board =
        canvas!(ctx, "B.canvas", [file("a", "docs/A.md"), text("b", "[[docs/B]] and [[A]]")])

      {:ok, _} = Folders.rename(user, vault, "docs", "archive")
      settle!()

      assert card(ctx, board, "a")["file"] == "archive/A.md"
      assert card(ctx, board, "b")["text"] == "[[archive/B]] and [[A]]"
    end

    test "a same-named file elsewhere stays, and a card that only looks alike", ctx do
      write!(ctx, "One/Same.md", "# 1")
      write!(ctx, "Two/Same.md", "# 2")
      write!(ctx, "Deep/One/Same.md", "# 3")

      board =
        canvas!(ctx, "B.canvas", [
          file("a", "One/Same.md"),
          file("b", "Two/Same.md"),
          file("c", "Deep/One/Same.md"),
          file("d", "Same.md"),
          text("e", "[[Two/Same]]")
        ])

      rename!(ctx, "One/Same.md", "One/Moved.md")

      assert Enum.map(~w(a b c d), &card(ctx, board, &1)["file"]) ==
               ["One/Moved.md", "Two/Same.md", "Deep/One/Same.md", "Same.md"]

      assert card(ctx, board, "e")["text"] == "[[Two/Same]]"
    end

    test "a card is a backlink of its file", %{user: user, vault: vault} = ctx do
      target = write!(ctx, "Notes/T.md", "# t")

      board =
        canvas!(ctx, "B.canvas", [
          file("a", "Notes/T.md") |> Map.put("subpath", "#Heading"),
          text("b", "[[T]]")
        ])

      sources = Links.backlinks_for_note(user, target.id)
      assert Enum.map(sources, & &1.source_note_id) == [board.id, board.id]

      # Stored and read-time links agree.
      {:ok, note} = Notes.get_note(user, vault, "B.canvas")
      stored = Links.links_for_notes(user, [board.id])[board.id]
      assert Links.links_for_notes(user, [note])[board.id] == stored
      assert [%{target_text: "Notes/T.md", anchor: "Heading"}, %{target_text: "T"}] = stored
    end
  end

  test "a second run changes nothing", %{user: user, vault: vault} = ctx do
    renamed = write!(ctx, "Notes/Old.md", "# t")

    board =
      canvas!(ctx, "B.canvas", [file("a", "Notes/Old.md"), text("b", "[[Old]]")])

    rename!(ctx, "Notes/Old.md", "Notes/Fresh.md")
    assert card(ctx, board, "a")["file"] == "Notes/Fresh.md"
    after_first = {board(ctx, board), tail_count(board)}

    {:ok, target} = Rewriter.build_target(user, vault, :note, renamed.id, "Notes/Old.md")
    assert {:ok, :noop} = Rewriter.rewrite_source_note(user, vault, board.id, target)
    assert {board(ctx, board), tail_count(board)} == after_first
  end

  test "the rewritten links are stored, so the next rename finds the canvas", ctx do
    write!(ctx, "Old.md", "# t")
    board = canvas!(ctx, "B.canvas", [file("a", "Old.md"), text("b", "[[Old]]")])

    rename!(ctx, "Old.md", "Mid.md")
    rename!(ctx, "Mid.md", "End.md")

    assert card(ctx, board, "a")["file"] == "End.md"
    assert card(ctx, board, "b")["text"] == "[[End]]"
  end

  test "a canvas that cannot be read does not stop the others", ctx do
    write!(ctx, "Old.md", "# t")
    boards = for n <- 1..3, do: canvas!(ctx, "B#{n}.canvas", [file("a", "Old.md")])
    note = write!(ctx, "N.md", "[[Old]]")
    extract!(ctx, note)

    # The first one the walk meets.
    [broken | rest] = Enum.sort_by(boards, & &1.id)

    Fixtures.write_note_body!(broken.id,
      crdt_state_ciphertext: :crypto.strong_rand_bytes(64),
      crdt_state_nonce: :crypto.strong_rand_bytes(12)
    )

    ExUnit.CaptureLog.capture_log(fn -> rename!(ctx, "Old.md", "Fresh.md") end)
    |> then(fn log -> refute log =~ "Old.md" or log =~ "Fresh.md" end)

    for board <- rest, do: assert(card(ctx, board, "a")["file"] == "Fresh.md")
    {:ok, text} = Notes.authoritative_content(ctx.user, Fixtures.raw_note!(note.id))
    assert text == "[[Fresh]]"
  end

  # A device can store a number the BEAM cannot read (a double Infinity).
  test "a card that cannot be read is left as it is, and the others change", ctx do
    write!(ctx, "Old.md", "# t")
    board = canvas!(ctx, "B.canvas", [file("a", "Old.md")])
    %{"cases" => cases} = "test/fixtures/canvas/ts_seeded.json" |> File.read!() |> Jason.decode!()
    huge = Enum.find(cases, &(&1["name"] == "huge_int"))["update_b64"] |> Base.decode64!()

    doc = doc!(ctx, board)
    :ok = Yex.apply_update(doc, huge)

    {:ok, {ct, nonce}} =
      Engram.Crypto.encrypt_crdt_state(Yex.encode_state_as_update!(doc), ctx.user, board.id)

    Fixtures.write_note_body!(board.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
    ExUnit.CaptureLog.capture_log(fn -> rename!(ctx, "Old.md", "Fresh.md") end)

    after_rename = doc!(ctx, board)
    assert {"a", %{"file" => "Fresh.md"}} = List.keyfind(nodes!(after_rename), "a", 0)
    nodes = Yex.Doc.get_map(after_rename, "nodes")
    assert_raise ArgumentError, fn -> Yex.Map.fetch(nodes, "h") end
  end

  test "another account's canvas is untouched", ctx do
    other = tenant!()

    [mine, theirs] =
      for c <- [ctx, other] do
        write!(c, "Notes/Old.md", "# t")
        canvas!(c, "B.canvas", [file("a", "Notes/Old.md"), text("b", "[[Old]]")])
      end

    before = {board(other, theirs), tail_count(theirs)}
    rename!(ctx, "Notes/Old.md", "Notes/Fresh.md")

    assert card(ctx, mine, "a")["file"] == "Notes/Fresh.md"
    assert {board(other, theirs), tail_count(theirs)} == before
  end

  describe "someone edits the board at the same moment" do
    setup ctx do
      write!(ctx, "Old.md", "# t")

      board =
        canvas!(ctx, "B.canvas", [file("a", "Old.md"), text("b", "[[Old]]"), text("c", "mine")])

      # Taken before the rename and edited offline.
      device = device_copy(ctx, board)
      rename!(ctx, "Old.md", "Fresh.md")
      server = doc!(ctx, board)
      %{board: board, device: device, server: server}
    end

    defp delete!(doc, id), do: Yex.Map.delete(Yex.Doc.get_map(doc, "nodes"), id)

    defp merged(device, server) do
      :ok = Yex.apply_update(device, Yex.encode_state_as_update!(server))
      :ok = Yex.apply_update(server, Yex.encode_state_as_update!(device))
      json = CrdtBridge.project(server, "B.canvas")
      assert CrdtBridge.project(device, "B.canvas") == json
      Map.new(Jason.decode!(json)["nodes"], &{&1["id"], &1})
    end

    test "another card's edit and a new card survive", ctx do
      %{device: device, server: server} = ctx
      edit!(device, "c", %{"text" => "typed offline", "x" => 99})
      Yex.Map.set(Yex.Doc.get_map(device, "nodes"), "d", text("d", "new"))

      cards = merged(device, server)
      assert cards["a"]["file"] == "Fresh.md"
      assert %{"text" => "typed offline", "x" => 99} = cards["c"]
      assert cards["d"]["text"] == "new"
    end

    test "a card deleted offline that the rename does not touch stays deleted", ctx do
      %{device: device, server: server} = ctx
      delete!(device, "c")

      cards = merged(device, server)
      assert cards |> Map.keys() |> Enum.sort() == ["a", "b"]
      assert cards["a"]["file"] == "Fresh.md"
    end

    # Accepted: a map delete removes only the value it saw, so the rewrite's
    # write at the same moment brings the card back, as any other edit would.
    test "a card deleted offline that the rename rewrote comes back", ctx do
      %{device: device, server: server} = ctx
      delete!(device, "a")
      delete!(device, "b")

      cards = merged(device, server)
      assert cards |> Map.keys() |> Enum.sort() == ["a", "b", "c"]
      assert cards["a"]["file"] == "Fresh.md"
      assert cards["b"]["text"] == "[[Fresh]]"
    end

    # The whole card is one value: one of the two writes wins, and it must be
    # the person's. Their old link is fixed by the repair their edit triggers.
    test "the person's edit of the same card wins", ctx do
      %{device: device, server: server} = ctx
      edit!(device, "b", %{"text" => "[[Old]] plus my words"})

      assert merged(device, server)["b"]["text"] == "[[Old]] plus my words"
    end
  end

  # The rewrite gave way to a person's edit of the same card, so the old path is
  # back. A file card names one exact path: it is broken whenever no file is
  # there, also when its NAME still finds a file somewhere else.
  describe "a file card whose rewrite lost to an edit is repaired" do
    for {old, new, others} <- [
          {"docs/Old.md", "docs/Fresh.md", []},
          {"docs/Old.md", "other/Old.md", []},
          {"Old.md", "Archive/Old.md", []},
          {"docs/Old.md", "archive/docs/Old.md", []},
          {"Old.md", "Fresh.md", ["Else/Old.md"]},
          # The path differs by case alone.
          {"Old.md", "OLD.md", []}
        ] do
      test "#{old} -> #{new}, next to #{inspect(others)}", ctx do
        {old, new} = {unquote(old), unquote(new)}
        for path <- [old | unquote(others)], do: write!(ctx, path, "# #{path}")
        board = canvas!(ctx, "B.canvas", [file("a", old), text("b", "x")])
        device = device_copy(ctx, board)
        edit!(device, "a", %{"x" => 777})

        rename!(ctx, old, new)
        assert card(ctx, board, "a")["file"] == new

        sync!(ctx, device, board)
        assert %{"x" => 777, "file" => ^new} = card(ctx, board, "a")
      end
    end

    test "an attachment moved to another folder", %{user: user, vault: vault} = ctx do
      attachment!(ctx, "pic.png")
      board = canvas!(ctx, "B.canvas", [file("a", "pic.png")])
      device = device_copy(ctx, board)
      edit!(device, "a", %{"x" => 777})

      {:ok, _} = Attachments.move_attachment(user, vault, "pic.png", "img/pic.png")
      settle!()
      sync!(ctx, device, board)

      assert %{"x" => 777, "file" => "img/pic.png"} = card(ctx, board, "a")
    end

    test "a board that arrives after the move with the old path", ctx do
      write!(ctx, "Old.md", "# t")
      rename!(ctx, "Old.md", "Archive/Old.md")

      board = canvas!(ctx, "Late.canvas", [file("a", "Old.md"), text("b", "[[Old]]")])
      settle!()

      assert card(ctx, board, "a")["file"] == "Archive/Old.md"
      assert card(ctx, board, "b")["text"] == "[[Old]]"
    end

    test "only the card at the old path changes, not one of a same-named file", ctx do
      for path <- ["Old.md", "Else/Old.md"], do: write!(ctx, path, "# #{path}")

      others = [file("b", "Else/Old.md"), file("c", "Gone/Old.md"), file("d", "old.md")]
      board = canvas!(ctx, "B.canvas", [file("a", "Old.md") | others])
      device = device_copy(ctx, board)
      for id <- ~w(a b c d), do: edit!(device, id, %{"x" => 777})

      rename!(ctx, "Old.md", "Archive/Old.md")
      sync!(ctx, device, board)

      assert Enum.map(~w(a b c d), &card(ctx, board, &1)["file"]) ==
               ["Archive/Old.md", "Else/Old.md", "Gone/Old.md", "old.md"]
    end

    test "a card of a new file at the old path stays", ctx do
      write!(ctx, "Old.md", "# first")
      rename!(ctx, "Old.md", "Archive/Old.md")
      write!(ctx, "Old.md", "# second")

      board = canvas!(ctx, "New.canvas", [file("a", "Old.md"), file("b", "Gone/Old.md")])
      settle!()

      assert card(ctx, board, "a")["file"] == "Old.md"
    end

    test "not once the rename is over 10 minutes old", ctx do
      write!(ctx, "docs/Old.md", "# t")
      board = canvas!(ctx, "B.canvas", [file("a", "docs/Old.md")])
      device = device_copy(ctx, board)
      edit!(device, "a", %{"x" => 777})
      rename!(ctx, "docs/Old.md", "docs/Fresh.md")

      Repo.update_all(from(j in Oban.Job, where: j.worker == "Engram.Workers.RewriteNoteLinks"),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -11, :minute)]
      )

      sync!(ctx, device, board)
      assert %{"x" => 777, "file" => "docs/Old.md"} = card(ctx, board, "a")
    end
  end

  test "a canvas open in a live room gets the change there", ctx do
    %{user: user, vault: vault} = ctx
    write!(ctx, "Old.md", "# t")
    board = canvas!(ctx, "B.canvas", [file("a", "Old.md"), text("b", "[[Old]]")])

    {:ok, room} = CrdtRegistry.ensure_started(user.id, vault.id, board.id)
    Sandbox.allow(Repo, self(), room)
    on_exit(fn -> CrdtRegistry.terminate_room(board.id) end)

    rename!(ctx, "Old.md", "Fresh.md")

    nodes = room |> SharedDoc.get_doc() |> CrdtBridge.project("B.canvas") |> Jason.decode!()
    assert ["Fresh.md", nil] = Enum.map(nodes["nodes"], & &1["file"])
    assert [_, "[[Fresh]]"] = Enum.map(nodes["nodes"], & &1["text"])
  end

  test "a board stored before canvases had CRDT state", ctx do
    %{user: user, vault: vault} = ctx
    write!(ctx, "Old.md", "# t")
    json = Jason.encode!(%{"nodes" => [file("a", "Old.md"), text("b", "[[Old]]")], "edges" => []})
    board = Fixtures.insert_note!(user, vault, %{path: "L.canvas", content: json})
    extract!(ctx, board)

    rename!(ctx, "Old.md", "New one.md")

    assert card(ctx, board, "a")["file"] == "New one.md"
    assert card(ctx, board, "b")["text"] == "[[New one]]"
  end

  # What the server's first canvas writes left: the board in the doc's text,
  # which devices do not read. Its text-card links kept being rewritten there.
  test "a board still held as text in the doc is changed there", ctx do
    %{user: user, vault: vault} = ctx
    write!(ctx, "Old.md", "# t")
    board = canvas!(ctx, "T.canvas", [text("a", "[[Old]]")])

    doc = CrdtBridge.new_doc()
    json = Jason.encode!(%{"nodes" => [text("a", "[[Old]]")], "edges" => []})
    :ok = Yex.Text.insert(Yex.Doc.get_text(doc, CrdtBridge.text_name()), 0, json)

    {:ok, {ct, nonce}} =
      Engram.Crypto.encrypt_crdt_state(Yex.encode_state_as_update!(doc), user, board.id)

    Fixtures.write_note_body!(board.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)

    rename!(%{user: user, vault: vault}, "Old.md", "New one.md")

    assert card(ctx, board, "a")["text"] == "[[New one]]"
    assert Yex.Map.size(Yex.Doc.get_map(doc!(ctx, board), "nodes")) == 0
  end

  defp put_text(board, id, text) do
    Map.update!(board, "nodes", fn nodes ->
      Enum.map(nodes, &if(&1["id"] == id, do: Map.put(&1, "text", text), else: &1))
    end)
  end
end
