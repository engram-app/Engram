defmodule Engram.Notes.CanvasFeedEmptyTest do
  @moduledoc """
  A canvas whose row holds "" while its doc has cards: the catch-up feed
  must not send "", which a plugin with no CRDT channel writes over its file
  (Engram#3209). A doc with no board, and every row the feed sent as
  something else, stay as they were.

  Every test runs with the B2 body read (`body_from_state`) off and on. The
  switch may change two rows, both with a board in the state, "" stored and an
  edit still in the tail: the board emptied there, or a card added there. On,
  the feed sends those as of the last checkpoint.
  """
  use Engram.DataCase,
    async: false,
    parameterize: [%{body_from_state: false}, %{body_from_state: true}]

  alias Engram.{Crypto, Fixtures, KeylessNotes, Notes, QueryRecorder, Repo, ServiceConfig, Vaults}
  alias Engram.Notes.{CrdtBridge, CrdtRegistry, CrdtUpdateLog}

  @board ~s({"nodes":[{"id":"n1","type":"text","text":"one","x":0,"y":0}],"edges":[]})
  @emptied ~s({"nodes":[],"edges":[]})

  setup %{body_from_state: on?} do
    :ok = ServiceConfig.put_override(:body_from_state, on?)
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Vaults.register_vault(user, "Canvas", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp genesis!(%{user: user, vault: vault}, path) do
    id = Ecto.UUID.generate()
    {:ok, _} = Notes.genesis_crdt_note(user, vault, id, path)
    CrdtRegistry.terminate_room(id)
    id
  end

  defp doc!(boards) do
    doc = Yex.Doc.new()
    for board <- boards, do: :ok = CrdtBridge.ingest_for(doc, board, "New.canvas")
    doc
  end

  defp encode!(doc) do
    {:ok, update} = Yex.encode_state_as_update(doc)
    update
  end

  defp tail!(%{user: user, vault: vault}, id, update) do
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, user, id)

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

  defp state!(%{user: user}, id, state) do
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, id)
    Fixtures.write_note_body!(id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
  end

  defp feed(%{user: user, vault: vault}, opts \\ []) do
    {:ok, page} = Notes.list_changes_by_seq(user, vault, 0, opts)
    page
  end

  defp served(ctx, id) do
    [%{content: content}] = Enum.filter(feed(ctx).changes, &(&1.id == id))
    content
  end

  defp node_ids(content), do: Enum.map(Jason.decode!(content)["nodes"], & &1["id"])

  defp statements(fun) do
    {_, queries} = QueryRecorder.record(fun)
    Enum.count(queries, &(&1.pid == self()))
  end

  describe "a board only the CRDT copy holds is sent" do
    test "never checkpointed: the board is only in the tail", ctx do
      id = genesis!(ctx, "New.canvas")
      tail!(ctx, id, encode!(doc!([@board])))

      assert node_ids(served(ctx, id)) == ["n1"]
    end

    # What the structural checkpoint left before canvases were projected: the
    # board in the state, "" in the body.
    test "body never projected: the board is in the state", ctx do
      id = genesis!(ctx, "New.canvas")
      state!(ctx, id, encode!(doc!([@board])))

      assert node_ids(served(ctx, id)) == ["n1"]
    end

    test "the feed sends the text a GET serves", ctx do
      id = genesis!(ctx, "New.canvas")
      state!(ctx, id, encode!(doc!([@board])))

      {:ok, note} = Notes.get_note(ctx.user, ctx.vault, "New.canvas")
      assert served(ctx, id) == note.content
    end

    # Prod's shape: the type comes from the row's name.
    test "a row with no stored path", ctx do
      :ok = KeylessNotes.install_shape!()
      :ok = Fixtures.name_live_index!()
      :ok = ServiceConfig.put_override(:path_write_gate, true)
      id = genesis!(ctx, "New.canvas")
      assert %{path_ciphertext: nil} = Fixtures.raw_note!(id)
      tail!(ctx, id, encode!(doc!([@board])))

      assert node_ids(served(ctx, id)) == ["n1"]
    end

    test "a tail row that does not decrypt does not hide the others", ctx do
      id = genesis!(ctx, "New.canvas")
      tail!(ctx, id, encode!(doc!([@board])))
      bad = tail!(ctx, id, encode!(doc!([@board])))

      bad
      |> Ecto.Changeset.change(update_ciphertext: :crypto.strong_rand_bytes(40))
      |> Repo.update!(skip_tenant_check: true)

      assert node_ids(served(ctx, id)) == ["n1"]
    end

    # A node held as a Y.Text: valid Yjs, but not a shape the codec can write.
    test "a board that cannot be projected does not stop the page", ctx do
      odd = genesis!(ctx, "Odd.canvas")
      doc = Yex.Doc.new()
      :ok = Yex.Map.set(Yex.Doc.get_map(doc, "nodes"), "n1", Yex.TextPrelim.from("x"))
      tail!(ctx, odd, encode!(doc))
      good = genesis!(ctx, "Good.canvas")
      tail!(ctx, good, encode!(doc!([@board])))

      assert served(ctx, odd) == ""
      assert node_ids(served(ctx, good)) == ["n1"]
    end
  end

  # A stored empty board is never "" (`stored_current?/2`), so "" means the
  # body was never projected; whether the user emptied it is in the doc: ops,
  # but no card left.
  describe "a board the user emptied stays empty" do
    test "emptied before any checkpoint", ctx do
      id = genesis!(ctx, "New.canvas")
      doc = doc!([@board, @emptied])
      assert CrdtBridge.client_count(doc) > 0
      tail!(ctx, id, encode!(doc))

      assert served(ctx, id) == ""
    end

    test "emptied in the tail of a body that was never projected", ctx do
      id = genesis!(ctx, "New.canvas")
      doc = doc!([@board])
      state!(ctx, id, encode!(doc))
      before = Yex.encode_state_vector!(doc)
      :ok = CrdtBridge.ingest_for(doc, @emptied, "New.canvas")
      {:ok, update} = Yex.encode_state_as_update(doc, before)
      tail!(ctx, id, update)

      # On, the row reads as its state, so the feed is a checkpoint behind, as
      # it is for any stored board. A card added in the tail is the other such
      # case (below).
      if ctx.body_from_state,
        do: assert(node_ids(served(ctx, id)) == ["n1"]),
        else: assert(served(ctx, id) == "")
    end

    test "only top-level keys left", ctx do
      id = genesis!(ctx, "New.canvas")
      tail!(ctx, id, encode!(doc!([~s({"metadata":{"version":"1.0"},"nodes":[],"edges":[]})])))

      assert served(ctx, id) == ""
    end

    test "emptied and stored: the stored empty board", ctx do
      {:ok, note} =
        Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "B.canvas", "content" => @board},
          actor: "api"
        )

      {:ok, _} =
        Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "B.canvas", "content" => @emptied},
          actor: "api"
        )

      assert node_ids(served(ctx, note.id)) == []
    end
  end

  describe "a board the user added to" do
    # On, the row reads as its state, so a card still in the tail is missing
    # until the next checkpoint, as it is for any stored board.
    test "a card added in the tail of a body that was never projected", ctx do
      id = genesis!(ctx, "New.canvas")
      doc = doc!([@board])
      state!(ctx, id, encode!(doc))
      before = Yex.encode_state_vector!(doc)
      two = Jason.encode!(%{nodes: [%{id: "n1"}, %{id: "n2"}], edges: []})
      :ok = CrdtBridge.ingest_for(doc, two, "New.canvas")
      {:ok, update} = Yex.encode_state_as_update(doc, before)
      tail!(ctx, id, update)

      expected = if ctx.body_from_state, do: ["n1"], else: ["n1", "n2"]
      assert node_ids(served(ctx, id)) == expected
    end
  end

  describe "rows the feed did not send as \"\" are unchanged" do
    # A doc of the old server write path: JSON in the text, which the feed
    # sends as it stands, also beside a card in the maps.
    test "canvas JSON in the doc's text is sent byte for byte", ctx do
      id = genesis!(ctx, "New.canvas")
      doc = doc!([~s({"nodes":[{"id":"n2","type":"text"}],"edges":[]})])
      :ok = Yex.Text.insert(Yex.Doc.get_text(doc, CrdtBridge.text_name()), 0, @board)
      tail!(ctx, id, encode!(doc))

      assert served(ctx, id) == @board
    end

    test "a stored board is sent byte for byte when the doc holds another", ctx do
      {:ok, note} =
        Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "B.canvas", "content" => @board},
          actor: "api"
        )

      CrdtRegistry.terminate_room(note.id)
      stored = served(ctx, note.id)
      tail!(ctx, note.id, encode!(doc!([~s({"nodes":[{"id":"n2"}],"edges":[]})])))

      assert served(ctx, note.id) == stored
    end

    test "a markdown note with an empty body", ctx do
      id = genesis!(ctx, "New.md")
      # Maps a markdown doc never has: only the type decides.
      tail!(ctx, id, encode!(doc!([@board])))

      assert served(ctx, id) == ""
    end
  end

  test "more canvases on a page add no statement", ctx do
    tail!(ctx, genesis!(ctx, "C0.canvas"), encode!(doc!([@board])))
    _warm = feed(ctx)
    one = statements(fn -> feed(ctx) end)
    assert one > 0

    for i <- 1..9, do: tail!(ctx, genesis!(ctx, "C#{i}.canvas"), encode!(doc!([@board])))

    assert statements(fn ->
             assert Enum.all?(feed(ctx).changes, &(node_ids(&1.content) == ["n1"]))
           end) == one
  end

  test "boards read from the doc count toward the page's byte budget", ctx do
    big = Jason.encode!(%{nodes: [%{id: "n1", text: String.duplicate("a", 5_000)}], edges: []})
    for i <- 1..3, do: tail!(ctx, genesis!(ctx, "C#{i}.canvas"), encode!(doc!([big])))

    page = feed(ctx, max_bytes: 6_000)
    assert [%{path: "C1.canvas"}] = page.changes
    assert page.has_more
  end
end
