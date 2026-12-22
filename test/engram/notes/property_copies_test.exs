defmodule Engram.Notes.PropertyCopiesTest do
  @moduledoc """
  A note's text is kept twice: derived from its CRDT state, and stored as
  `content_ct`. Every writer must leave both saying the same for each property,
  whatever its value: `BodyDriftAudit` is the judge, as in prod.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Engram.Crypto
  alias Engram.MCP.Handlers
  alias Engram.Notes

  alias Engram.Notes.{
    BodyDriftAudit,
    CrdtBridge,
    CrdtCheckpoint,
    CrdtRegistry,
    CrdtText,
    Frontmatter
  }

  alias Engram.Workers.{CheckpointNote, ExtractNoteLinks}

  # Values as a client puts them in the map: JSON.
  @texts [
           ".5",
           "5.",
           "+.5",
           "1e400",
           ".NaN",
           "-0x1F",
           "+",
           ":,x",
           ":[x",
           "-\tx",
           "a:\tx",
           "a\t#x"
         ] ++
           [
             "\uFEFFx",
             "yes",
             "no",
             "null",
             "007",
             "1.0",
             "2026-12-05",
             "2026-12-05T10:30",
             "10:30"
           ] ++
           [
             "",
             " x",
             "x ",
             "#x",
             "a: b",
             "a #b",
             "it's",
             "\"q\"",
             "[[Old]]",
             "[x]",
             "{x}",
             "a\n b"
           ] ++
           ["  a\nb", "a\r\nb", "é", "😀", "- x", "---", "~", "1_000", "0b1", "1,5", "12:30:45"]
  @json ~w(1.0 1 -0.0 0.1 1e21 100.0 1.5e-7 12345678901234567890 true false null) ++
          [~s([1,"1",1.0,null]), ~s({"b":1,"a":".5"}), "[]", "{}", ~s([".5",[".5"]])]

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Copies", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp values, do: Enum.map(@texts, &Jason.encode!/1) ++ @json

  defp put!(user, vault, path, content) do
    {:ok, n} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    on_exit(fn -> CrdtRegistry.terminate_room(n.id) end)
    CrdtRegistry.terminate_room(n.id)
    n
  end

  defp note_of(json, body \\ "body\n"), do: Frontmatter.project(["p"], %{"p" => json}, body)

  # {derived from the state, stored}
  defp copies(user, id) do
    {:ok, raw} = Engram.Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(id) end)
    {:ok, state} = Crypto.decrypt_crdt_state(raw, user)
    {:ok, %{content: stored}} = Crypto.decrypt_note_fields_stored(raw, user)
    {:ok, derived, _} = CrdtText.derive(state, [], :text, note_id: id)
    {derived, stored}
  end

  defp doc_of(user, id) do
    {:ok, raw} = Engram.Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(id) end)
    {:ok, state} = Crypto.decrypt_crdt_state(raw, user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    doc
  end

  defp set(doc, json), do: Yex.Map.set(Yex.Doc.get_map(doc, "frontmatter"), "p", json)

  defp assert_same(user, step, ids) do
    bad = for id <- ids, {d, s} = copies(user, id), d != s, do: {step, d, s}
    assert bad == []
    {result, _log} = with_log(fn -> BodyDriftAudit.run(user_id: user.id) end)
    assert {:ok, %{mismatched: 0, errors: errors} = r} = result
    assert {step, errors} == {step, %{}}
    assert r.tail.mismatched == 0
  end

  defp mcp!(user, vault, tool, args),
    do: assert({:ok, _, _} = Handlers.handle(tool, user, vault, args))

  test "REST, MCP and a device's save keep both copies equal", %{user: u, vault: v} do
    notes =
      for {json, i} <- Enum.with_index(values()),
          do: {put!(u, v, "P/#{i}.md", note_of(json)), i, json}

    ids = for {n, _, _} <- notes, do: n.id
    assert_same(u, :rest_create, ids)

    for {_, i, json} <- notes, do: put!(u, v, "P/#{i}.md", note_of(json, "other body\n"))
    assert_same(u, :rest_update, ids)

    for {_, i, _} <- notes,
        do: mcp!(u, v, "append_to_note", %{"path" => "P/#{i}.md", "text" => "more"})

    assert_same(u, :mcp_append, ids)

    # A device sets the property to every value in turn, two at once each time.
    for {n, i, _} <- notes do
      a = doc_of(u, n.id)
      b = doc_of(u, n.id)
      set(a, Enum.at(values(), rem(i + 1, length(notes))))
      set(b, Enum.at(values(), rem(i + 7, length(notes))))
      {:ok, update} = Yex.encode_state_as_update(b)
      :ok = Yex.apply_update(a, update)
      CrdtCheckpoint.checkpoint(u.id, v.id, n.id, a)
    end

    assert_same(u, :two_devices, ids)

    for {_, i, _} <- notes,
        do: mcp!(u, v, "append_to_note", %{"path" => "P/#{i}.md", "text" => "again"})

    assert_same(u, :mcp_after_device, ids)
  end

  # The rewrite changes the links in the text. It leaves those in properties as
  # they are (the parser skips them), and must keep the properties beside them.
  test "a rename that rewrites links keeps both copies equal", %{user: u, vault: v} do
    put!(u, v, "Old.md", "# t\n")

    notes =
      for {fm, i} <-
            Enum.with_index([
              ~s(up: "[[Old]]"),
              ~s(up: '[[Old|x]]'),
              ~s(up:\n  - "[[Old]]"\n  - .5),
              ~s(up: "[[Old]]"\nq: ".5"\nr: 1.0)
            ]) do
        n = put!(u, v, "L/#{i}.md", "---\n#{fm}\n---\nsee [[Old]]\n")
        :ok = perform_job(ExtractNoteLinks, %{note_id: n.id, user_id: u.id})
        {n.id, held(u, n.id)}
      end

    {:ok, _} = Notes.rename_note(u, v, "Old.md", "Fresh.md")
    assert %{failure: 0} = Oban.drain_queue(queue: :link_rewrite)
    # The rewrite sits in the update log until the note's checkpoint.
    for {id, _} <- notes,
        do: :ok = perform_job(CheckpointNote, %{user_id: u.id, vault_id: v.id, note_id: id})

    for {id, properties} <- notes do
      {_, stored} = copies(u, id)
      assert String.ends_with?(stored, "\n---\nsee [[Fresh]]\n")
      assert held(u, id) == properties
    end

    ids = for {id, _} <- notes, do: id
    assert_same(u, :rename, ids)
  end

  # A canvas made by the plugin once kept an empty stored body: its save wrote
  # the state alone (until #2737).
  test "every way to save a canvas stores its board in both copies", %{user: u, vault: v} do
    alias Engram.Notes.CanvasCodec
    board = &~s({"nodes":[{"id":"#{&1}","type":"text","text":"t"}],"edges":[]})

    stored_board = fn step, id ->
      {:ok, raw} = Engram.Repo.with_tenant(u.id, fn -> Engram.Fixtures.raw_note(id) end)
      {:ok, state} = Crypto.decrypt_crdt_state(raw, u)
      {:ok, %{content: stored}} = Crypto.decrypt_note_fields_stored(raw, u)
      {:ok, derived, _} = CrdtText.derive(state, [], :canvas, note_id: id)
      assert {step, stored} == {step, derived}
      assert stored =~ "nodes"
    end

    device = fn id, json ->
      {:ok, room} = CrdtRegistry.ensure_observed(u.id, v.id, id)
      ref = Process.monitor(room)
      Yex.Sync.SharedDoc.update_doc(room, fn doc -> CanvasCodec.seed_into(doc, json) end)
      Yex.Sync.SharedDoc.unobserve(room)
      assert_receive {:DOWN, ^ref, _, _, _}, 30_000
    end

    n = put!(u, v, "C/a.canvas", board.("n1"))
    stored_board.(:rest, n.id)
    device.(n.id, board.("n2"))
    stored_board.(:device, n.id)
    {:ok, _} = Notes.rename_note(u, v, "C/a.canvas", "C/b.canvas")
    stored_board.(:rename, n.id)
    device.(n.id, board.("n3"))
    stored_board.(:device_after_rename, n.id)

    # A bare row first, the board after it, as a device creates one.
    {:ok, empty} = Notes.genesis_crdt_note(u, v, Ecto.UUID.generate(), "C/new.canvas")
    device.(empty.id, board.("n1"))
    stored_board.(:device_on_empty, empty.id)

    # A file that becomes a canvas by its new name.
    t = put!(u, v, "C/c.txt", board.("n1"))
    {:ok, _} = Notes.rename_note(u, v, "C/c.txt", "C/c.canvas")
    device.(t.id, board.("n2"))
    stored_board.(:txt_renamed, t.id)
    {{:ok, r}, _} = with_log(fn -> BodyDriftAudit.run(user_id: u.id) end)
    assert {r.mismatched, r.errors} == {0, %{}}
  end

  # The stored body as a release before 0.122.0 (#3163) wrote it: text without
  # the quotes it needs.
  @bare [".5", "5.", "1e400", ".NaN", "+", ":,x", "-\tx", "a:\tx", "a\t#x", "\uFEFFx"]

  defp old!(user, vault, path, values, body \\ "body\n") do
    keys = Enum.map(values, &elem(&1, 0))
    json = Map.new(values, fn {k, v} -> {k, Jason.encode!(v)} end)
    n = put!(user, vault, path, Frontmatter.project(keys, json, body))
    old = "---\n" <> Enum.map_join(values, fn {k, v} -> "#{k}: #{v}\n" end) <> "---\n" <> body
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: old}, user, n.id)
    {:ok, key} = Crypto.dek_content_hash_key(user)

    Engram.Fixtures.write_note_body!(n.id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )

    {1, _} =
      Engram.Repo.update_all(
        from(x in Notes.Note, where: x.id == ^n.id),
        [set: [content_hash: Crypto.hmac_content_hash(key, old)]],
        skip_tenant_check: true
      )

    {n.id, old}
  end

  # The properties as the state holds them, decoded, in order.
  defp held(user, id) do
    {order, values} = user |> doc_of(id) |> CrdtBridge.frontmatter_of()
    for k <- order, do: {k, values |> Map.fetch!(k) |> Jason.decode!()}
  end

  defp kept(user, id) do
    {:ok, revs} =
      Engram.Repo.with_tenant(user.id, fn ->
        Engram.Repo.all(
          from(r in Notes.Revision, where: r.note_id == ^id and r.origin == "drift")
        )
      end)

    for r <- revs do
      {:ok, text} = Notes.Revisions.decrypt_pending(r, user)
      text
    end
  end

  # REST, and the MCP tool that writes a whole note.
  defp write!(:rest, u, v, path, text), do: put!(u, v, path, text)

  defp write!(:mcp, u, v, path, text) do
    {:ok, %{content_hash: base}} = Notes.get_note(u, v, path)
    mcp!(u, v, "write_note", %{"path" => path, "content" => text, "base_hash" => base})
  end

  for door <- [:rest, :mcp] do
    describe "a whole note written back in its old spelling (#{door})" do
      @door door

      test "changes no property the client left alone", %{user: u, vault: v} do
        for {text, i} <- Enum.with_index(@bare), edit <- [:none, :body] do
          path = "O/#{edit}#{i}.md"
          {id, old} = old!(u, v, path, [{"p", text}])
          {:ok, %{content: served}} = Notes.get_note(u, v, path)
          assert served == old

          write!(@door, u, v, path, if(edit == :body, do: served <> "more\n", else: served))

          assert {text, edit, held(u, id)} == {text, edit, [{"p", text}]}
          {derived, stored} = copies(u, id)

          if edit == :body do
            assert derived == stored
            assert String.ends_with?(derived, "body\nmore\n")
            # What the write replaced is in version history.
            assert {text, kept(u, id)} == {text, [old]}
          else
            # The served text itself: nothing is written, so nothing is replaced.
            assert stored == old
            assert kept(u, id) == []
          end
        end
      end

      test "takes the property it did change, and only that", %{user: u, vault: v} do
        values = [{"p", ".5"}, {"q", "a\t#x"}, {"r", "plain"}]

        for {name, from, to, want} <- [
              {"another", "r: plain", "r: new", [{"p", ".5"}, {"q", "a\t#x"}, {"r", "new"}]},
              {"this", "p: .5", "p: .7", [{"p", 0.7}, {"q", "a\t#x"}, {"r", "plain"}]},
              {"quoted", "p: .5", "p: '.7'", [{"p", ".7"}, {"q", "a\t#x"}, {"r", "plain"}]},
              {"removed", "p: .5\n", "", [{"q", "a\t#x"}, {"r", "plain"}]},
              {"added", "p: .5", "n: .5\np: .5",
               [{"n", 0.5}, {"p", ".5"}, {"q", "a\t#x"}, {"r", "plain"}]},
              {"order", "p: .5\nq: a\t#x\n", "q: a\t#x\np: .5\n",
               [{"q", "a\t#x"}, {"p", ".5"}, {"r", "plain"}]}
            ] do
          path = "E/#{name}.md"
          {id, old} = old!(u, v, path, values)
          {:ok, %{content: served}} = Notes.get_note(u, v, path)
          written = String.replace(served, from, to)
          assert written != served
          write!(@door, u, v, path, written)
          assert {name, held(u, id)} == {name, want}
          assert {name, kept(u, id)} == {name, [old]}
        end
      end
    end
  end

  # Its text is no longer what the server serves, so nothing says it was left
  # alone: the bare value is read as YAML reads it. A version check refuses it.
  test "a client that read before the last save", %{user: u, vault: v} do
    {id, old} = old!(u, v, "V.md", [{"p", ".5"}])
    {:ok, %{content_hash: base}} = Notes.get_note(u, v, "V.md")
    write!(:rest, u, v, "V.md", old <> "first\n")
    assert held(u, id) == [{"p", ".5"}]

    late = %{"path" => "V.md", "content" => old <> "late\n"}

    assert {:error, :version_conflict, _} =
             Notes.upsert_note(u, v, Map.put(late, "base_hash", base), actor: "api")

    assert held(u, id) == [{"p", ".5"}]
    {:ok, _} = Notes.upsert_note(u, v, late, actor: "api")
    assert held(u, id) == [{"p", 0.5}]
  end

  test "the audit counts them apart, as a type change", %{user: u, vault: v} do
    for {text, i} <- Enum.with_index(@bare),
        do: old!(u, v, "O/#{i}.md", [{"a", "1x"}, {"p", text}])

    {{:ok, r}, _} = with_log(fn -> BodyDriftAudit.run(user_id: u.id) end)

    # `1e400` reads as the same text either way.
    assert r.classes == %{frontmatter_quotes_only: 9, frontmatter_format_only: 1}
    assert {r.unexplained, r.at_risk} == {0, 0}
  end
end
