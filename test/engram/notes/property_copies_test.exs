defmodule Engram.Notes.PropertyCopiesTest do
  @moduledoc """
  A note's text is kept twice: derived from its CRDT state, and stored as
  `content_ct`. Every writer must leave both saying the same for each property,
  whatever its value: `BodyDriftAudit` is the judge, as in prod.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo
  use ExUnitProperties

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

  # The rewrite changes the links in the text and in the properties (Engram#3231).
  # The property values beside them must stay as they are.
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

    renamed = fn properties ->
      for {key, value} <- properties do
        case value do
          items when is_list(items) -> {key, Enum.map(items, &fresh/1)}
          one -> {key, fresh(one)}
        end
      end
    end

    for {id, properties} <- notes do
      {_, stored} = copies(u, id)
      assert String.ends_with?(stored, "\n---\nsee [[Fresh]]\n")
      assert held(u, id) == renamed.(properties)
    end

    ids = for {id, _} <- notes, do: id
    assert_same(u, :rename, ids)
  end

  defp fresh("[[Old" <> rest), do: "[[Fresh" <> rest
  defp fresh(value), do: value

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
    store!(user, n.id, old)
    {n.id, old}
  end

  defp store!(user, id, old) do
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: old}, user, id)
    {:ok, key} = Crypto.dek_content_hash_key(user)

    Engram.Fixtures.write_note_body!(id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )

    {1, _} =
      Engram.Repo.update_all(
        from(x in Notes.Note, where: x.id == ^id),
        [set: [content_hash: Crypto.hmac_content_hash(key, old)]],
        skip_tenant_check: true
      )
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
              {"this", "p: .5", "p: .7", [{"p", ".7"}, {"q", "a\t#x"}, {"r", "plain"}]},
              {"quoted", "p: .5", "p: '.7'", [{"p", ".7"}, {"q", "a\t#x"}, {"r", "plain"}]},
              {"removed", "p: .5\n", "", [{"q", "a\t#x"}, {"r", "plain"}]},
              {"added", "p: .5", "n: .5\np: .5",
               [{"n", ".5"}, {"p", ".5"}, {"q", "a\t#x"}, {"r", "plain"}]},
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

  test "update_frontmatter changes no property it was not given", %{user: u, vault: v} do
    # With a base_hash the edit runs on the stored text, else on the state's.
    # Stored text that is not YAML is refused, and nothing is written.
    refused =
      for {text, i} <- Enum.with_index(@bare),
          base? <- [false, true],
          not updated?(u, v, text, i, base?),
          do: {text, base?}

    assert refused == [{":,x", true}, {"-\tx", true}, {"a:\tx", true}]
  end

  defp updated?(u, v, text, i, base?) do
    path = "F/#{i}#{base?}.md"
    {id, _old} = old!(u, v, path, [{"p", text}, {"r", "plain"}])
    {:ok, %{content_hash: hash}} = Notes.get_note(u, v, path)
    args = %{"path" => path, "set" => %{"r" => "new"}}
    args = if base?, do: Map.put(args, "base_hash", hash), else: args

    case Handlers.handle("update_frontmatter", u, v, args) do
      {:ok, _, _} ->
        assert {text, base?, held(u, id)} == {text, base?, [{"p", text}, {"r", "new"}]}
        true

      {:error, "The note's frontmatter is not valid YAML." <> _} ->
        assert {text, base?, held(u, id)} == {text, base?, [{"p", text}, {"r", "plain"}]}
        false
    end
  end

  # Its text is no longer what the server serves, so nothing says it was left
  # alone. A bare `.5` is read as typed all the same (#3392), so nothing is lost.
  # A version check refuses the write.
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
    assert held(u, id) == [{"p", ".5"}]
  end

  # `doc`: the state's own text. `old`: what is stored and served instead.
  defp stored_as!(user, vault, path, doc, old) do
    n = put!(user, vault, path, doc)
    store!(user, n.id, old)
    n.id
  end

  # A value may go on at the start of a line. The cut into properties splits it
  # there, and putting half of one back would break the block or add a key.
  test "a value over several lines is never cut", %{user: u, vault: v} do
    for {{clean, old}, i} <-
          Enum.with_index([
            {"p: [a, b]", "p: [a,\nb]"},
            {"p: [a, b]", "p: [\na, b\n]"},
            {"p: {a: 1, b: 2}", "p: {a: 1,\nb: 2}"},
            {~s(p: "a b: c"), ~s(p: "a\nb: c")},
            {~s(p: "a b c"), ~s(p: "a\nb c")},
            {"p: [a, b]", "p:\n- a\n- b"},
            {~s(p: "a\\n# b\\n"), "p: |\n  a\n  # b"},
            {"p: 1\nq: 1", "p: &x 1\nq: *x"}
          ]) do
      path = "M/#{i}.md"
      text = &"---\n#{&1}\nz: 1\n---\nbody\n"
      id = stored_as!(u, v, path, text.(clean), text.(old))
      want = held(u, id)
      write!(:rest, u, v, path, text.(old) <> "more\n")
      assert {old, held(u, id)} == {old, want}
    end

    # A change in the second line is a change.
    for {{clean, old, new, want}, i} <-
          Enum.with_index([
            {~s(p: "a b: c"), ~s(p: "a\nb: c"), ~s(p: "a\nb: d"), "a b: d"},
            {~s(p: "a b c"), ~s(p: "a\nb c"), ~s(p: "a\nb d"), "a b d"},
            {"p: [a, b]", "p: [a,\nb]", "p: [a,\nc]", ["a", "c"]}
          ]) do
      path = "N/#{i}.md"
      text = &"---\n#{&1}\nz: 1\n---\nbody\n"
      id = stored_as!(u, v, path, text.(clean), text.(old))
      write!(:rest, u, v, path, text.(new))
      assert held(u, id) == [{"p", want}, {"z", 1}]
    end
  end

  test "a comment or blank line after a property does not change it", %{user: u, vault: v} do
    for {added, i} <- Enum.with_index(["# note\n", "\n", "# a\n\n# b\n"]) do
      path = "C/#{i}.md"
      {id, old} = old!(u, v, path, [{"p", ".5"}, {"q", "a\t#x"}])
      write!(:rest, u, v, path, String.replace(old, "p: .5\n", "p: .5\n" <> added))
      assert {added, held(u, id)} == {added, [{"p", ".5"}, {"q", "a\t#x"}]}
    end
  end

  test "an apostrophe in another property changes nothing", %{user: u, vault: v} do
    for door <- [:rest, :mcp] do
      path = "A/#{door}.md"
      {id, old} = old!(u, v, path, [{"title", "it's"}, {"p", ".5"}, {"q", "5\" pipe"}])
      assert old =~ "title: it's\n"
      write!(door, u, v, path, old <> "more\n")
      assert held(u, id) == [{"title", "it's"}, {"p", ".5"}, {"q", "5\" pipe"}]
    end
  end

  test "a comment above the first property is not a property", %{user: u, vault: v} do
    {id, old} = old!(u, v, "C/top.md", [{"p", ".5"}, {"q", "x"}])
    write!(:rest, u, v, "C/top.md", String.replace(old, "---\np:", "---\n# note: one\np:"))
    assert held(u, id) == [{"p", ".5"}, {"q", "x"}]
  end

  # A line can be the inside of another value, or its value come from another
  # line. Then nothing is kept: the write does what it did before this rule.
  # One test each, so that each shows its own failure.
  for {name, clean, old, new, want} <- [
        {"a # line in double quotes", "p: 'a #b'", ~s(p: "a\n#b"), ~s(p: "a\n#c"),
         [{"p", "a #c"}]},
        {"a # line in single quotes", "p: 'a #b'", "p: 'a\n#b'", "p: 'a\n#c'", [{"p", "a #c"}]},
        {"a # line in a quoted entry", "p:\n  - 'a #b'", ~s(p:\n  - "a\n#b"), ~s(p:\n  - "a\n#c"),
         [{"p", ["a #c"]}]},
        {"an alias", "a: 1\nb: 1", "a: &x 1\nb: *x", "a: &x 2\nb: *x", [{"a", 2}, {"b", 2}]},
        {"a text that goes on", "p: '.5'", "p: .5", "p: .5\n  - x", [{"p", ".5 - x"}]},
        {"a line moved into a list of maps", "p: '.5'\nx: 1", "p: .5\nx: 1",
         ~s(x:\n  - a: "one\np: .5\ntwo: end"), [{"x", [%{"a" => "one p: .5 two: end"}]}]},
        {"a line moved into a list of lists", "p: '.5'\nx: 1", "p: .5\nx: 1",
         ~s(x:\n  - - "one\np: .5\ntwo: end"), [{"x", [["one p: .5 two: end"]]}]},
        {"a line moved into a list of ? keys", "p: '.5'\nx: 1", "p: .5\nx: 1",
         ~s(x:\n  - ? "one\np: .5\ntwo: end"), [{"x", [%{"one p: .5 two: end" => nil}]}]}
      ],
      door <- [:rest, :mcp] do
    @door door
    @shape {clean, old, new, want}
    test "not certain, so as sent: #{name} (#{door})", %{user: u, vault: v} do
      {clean, old, new, want} = @shape
      text = &"---\nz: 1\n#{&1}\n---\nbody\n"
      id = stored_as!(u, v, "U.md", text.(clean), text.(old))
      write!(@door, u, v, "U.md", text.(new))
      assert held(u, id) == [{"z", 1} | want]
    end
  end

  test "a quote opens a value only where one can start" do
    keep = &Frontmatter.keep_unchanged("p: .5\n" <> &1, "p: .5\n", "p: '.5'\n")

    # Only a character: the value is plain and ends on its line.
    for line <- [
          "x: it's\n",
          "x: 5\" pipe\n",
          "x: rock 'n' roll\n",
          "x: a, \"b\n",
          "x: a - 'b # it's\n",
          "x:\n  - it's\n  - 5\" pipe\n",
          "x:\n  - a: it's\n    b: 5\"\n",
          "x: [it's, 5\" pipe, rock 'n' roll]\n",
          "x: \"it's\"\n",
          "x: 'it''s'\n",
          "# it's\n"
        ],
        do: assert(keep.(line) == "p: '.5'\n" <> line)

    # It opens one, or may: also beside a line that is only `it's`.
    for line <- [
          "x: \"a\nb: c\"\n",
          "x:\n  - 'a\nb: c'\n",
          "x:\n  - - \"a\nb: c\"\n",
          "x:\n  - ? \"a\nb: c\"\n",
          "x:\n  - a: 'b\nc: d'\n",
          "x: [\"a\nb: c\"]\n",
          "x: [a, 'b\nc: d']\n",
          "x: {a: \"b\nc: d\"}\n",
          "x: [it's,\nb: c]\n",
          "x: it's\n  more\n"
        ],
        do: assert(keep.("t: it's\n" <> line) == "p: .5\nt: it's\n" <> line)
  end

  test "a line inside a value of the served block was never a property" do
    for text <- [~s("a\np: .5\nb"), "[a,\np: .5\n]", "{a: 1,\np: .5\n}"],
        do:
          assert(Frontmatter.keep_unchanged("p: .5\n", "x: #{text}\n", "p: '.5'\n") == "p: .5\n")
  end

  test "a block over 16 KB is taken as sent" do
    # `bytes` long, the served and the sent one alike.
    block = &("p: .5\n#" <> String.duplicate("c", &1 - 8) <> "\n")
    keep = &Frontmatter.keep_unchanged(block.(&1), block.(&1), "p: '.5'\n")

    assert byte_size(block.(16_384)) == 16_384
    assert "p: '.5'\n#c" <> _ = keep.(16_384)
    assert keep.(16_385) == block.(16_385)

    # Any of the three over it.
    long = block.(16_385)
    assert Frontmatter.keep_unchanged("p: .5\n", long, "p: '.5'\n") == "p: .5\n"
    ours = String.replace(long, ".5", "'.5'")
    assert Frontmatter.keep_unchanged("p: .5\n", "p: .5\n", ours) == "p: .5\n"
  end

  # Shapes of one property: `{spelling served, spelling of ours, sure?}`. `sure`
  # ones are the texts an old release stored bare; the rest must act as if the
  # rule were not there.
  @shapes for(t <- @bare ++ [":[x", "12e3"], do: {t, "'#{t}'", true}) ++
            [
              {"x", "x", false},
              {"1", "1", false},
              {"'.5'", "'.5'", false},
              {"[a, b]", "\n  - a\n  - b", false},
              {"\n- .5\n- a", "\n  - '.5'\n  - a", false},
              {"\n  a: .5\n  # c\n  b: x", "\n  a: '.5'\n  b: x", false},
              {"\"a\n#b\"", "'a #b'", false},
              {"\"a\nk1: .5\"", "'a k1: .5'", false},
              {"'a\n  b'", "a b", false},
              {"[a,\nb]", "\n  - a\n  - b", false},
              {"{a: 1,\nb: 2}", "\n  a: 1\n  b: 2", false},
              {"|\n  a\n  # b", "|\n  a\n  # b", false},
              {">-\n  a\n  b", "a b", false},
              {"&x 1", "1", false},
              {"&x .5", "'.5'", false},
              {"!!str 1", "'1'", false},
              {"a\n  b", "a b", false},
              {"x # c", "x", false},
              {"\n  - a: b\n    c:\n      - d", "\n  - a: b\n    c:\n      - d", false},
              {"\n  - a: \"b\nc: d\"", "\n  - a: 'b c: d'", false},
              {"\n  - - \"b\nc: d\"\n    - e", "\n  - - 'b c: d'\n    - e", false},
              {"\n  - ? \"b\nc: d\"\n    : e", "\n  - 'b c: d': e", false},
              {"\n  - a: [b,\nc]", "\n  - a:\n      - b\n      - c", false},
              {"\n  - - {b: 1,\nc: 2}", "\n  - - b: 1\n      c: 2", false},
              {"\n  - a: |\n      b", "\n  - a: b", false},
              {"it's", "it's", false},
              {"5\" pipe", "5\" pipe", false},
              {"rock 'n' roll", "rock 'n' roll", false},
              {"\n- it's\n- 5\" pipe", "\n  - it's\n  - 5\" pipe", false},
              {"[it's, 5\" pipe]", "\n  - it's\n  - 5\" pipe", false},
              {"[it's,\nb]", "\n  - it's\n  - b", false},
              {"[x", "'[x'", false},
              {"*x", "'*x'", false},
              {"\"x", "'\"x'", false}
            ]

  # What stands in the property's place after the edit.
  defp edited(:same, key, old), do: "#{key}: #{old}\n"
  defp edited(:gone, _key, _old), do: ""
  defp edited(:comment_below, key, old), do: "#{key}: #{old}\n# n: 1\n\n"
  defp edited(:comment_beside, key, old), do: "#{key}: #{old} # n\n"
  defp edited(:goes_on, key, old), do: "#{key}: #{old}\n  - x\n"
  defp edited(:quoted_key, key, old), do: "\"#{key}\": #{old}\n"
  defp edited(:twice, key, old), do: "#{key}: #{old}\n#{key}: .7\n"
  defp edited(:number, key, _old), do: "#{key}: 0.7\n"
  defp edited(:open_quote, key, _old), do: "#{key}: \"a\n"
  defp edited(:alias, key, _old), do: "#{key}: *x\n"
  defp edited(:hash, key, old), do: "#{key}: #{String.replace(old, "#b", "#c")}\n"

  # Another property's line, now the inside of this one's value.
  defp edited(:holds_k0, key, _old), do: "#{key}: \"a\nk0: .5\nb\"\n"

  defp edited({:holds_k0, open, close}, key, _old),
    do: "#{key}:\n  #{open}one\nk0: .5\ntwo: end#{close}\n"

  # No bare text holds `#b`, so `:hash` changes none of them.
  defp left_alone?(edit), do: edit in [:same, :comment_below, :hash]

  # Main's own reading of the sent block is the judge. Only a property in an
  # allowed spelling whose line was sent back as it was may differ from it.
  property "a write differs from a plain read only in bare texts left alone" do
    edits =
      [:same, :same, :same, :gone, :comment_below, :comment_beside, :goes_on] ++
        [:quoted_key, :twice, :number, :open_quote, :alias, :hash, :holds_k0] ++
        for(
          {open, close} <- [
            {"- a: \"", "\""},
            {"- - \"", "\""},
            {"- ? \"", "\""},
            {"- - a: '", "' # end"},
            {"- a:\n    - \"", "\""},
            {"- a: [", "]"},
            {"- - {", "}"},
            {"- ? [", "]"},
            {"- it's: \"", "\""},
            {"- [it's, \"", "\"]"},
            {"- [it's, ", "]"}
          ],
          do: {:holds_k0, open, close}
        )

    check all(
            picks <-
              list_of({member_of(@shapes), member_of(edits)}, min_length: 1, max_length: 5),
            # Often enough: k0 is `.5` and gone, so its line can stand elsewhere.
            picks <-
              member_of([picks, [{hd(@shapes), :gone} | picks]]),
            new_order <- member_of([:kept, :reversed]),
            max_runs: 3_000
          ) do
      picks = for {{shape, edit}, i} <- Enum.with_index(picks), do: {"k#{i}", shape, edit}
      served = Enum.map_join(picks, fn {k, {old, _, _}, _} -> "#{k}: #{old}\n" end)
      ours = Enum.map_join(picks, fn {k, {_, ours, _}, _} -> "#{k}: #{ours}\n" end)
      lines = for {k, {old, _, _}, edit} <- picks, do: edited(edit, k, old)
      sent = Enum.join(if new_order == :kept, do: lines, else: Enum.reverse(lines))

      stored = Frontmatter.keep_unchanged(sent, served, ours)

      sure =
        for {k, {old, _, true}, edit} <- picks, left_alone?(edit), into: %{} do
          {k, Jason.encode!(old)}
        end

      if stored != sent do
        # Exactly the sure lines, and nothing else, are spelled another way.
        for {was, now} <- Enum.zip(String.split(sent, "\n"), String.split(stored, "\n")),
            was != now do
          [key, text] = String.split(was, ": ", parts: 2)
          assert {sent, sure[key]} == {sent, Jason.encode!(text)}
          assert now == "#{key}: '#{text}'"
        end

        assert {:ok, order, values, raws} = Frontmatter.parse_for_ingest(stored)

        case Frontmatter.parse_for_ingest(sent) do
          {:ok, sent_order, sent_values, sent_raws} ->
            assert {sent, order} == {sent, sent_order}
            keys = Map.keys(sure)
            assert {sent, Map.drop(values, keys)} == {sent, Map.drop(sent_values, keys)}
            assert Map.drop(raws, keys) == Map.drop(sent_raws, keys)

          # A bare text no reader takes: main keeps the block as body text.
          :error ->
            :ok
        end

        assert {sent, Map.take(values, Map.keys(sure))} == {sent, sure}
      end

      # Where each property is a sure one or plain, it must be kept.
      plain? = fn {_, {old, _, sure?}, edit} ->
        (sure? or
           old in [
             "x",
             "1",
             "'.5'",
             "[a, b]",
             "it's",
             "5\" pipe",
             "rock 'n' roll",
             "[it's, 5\" pipe]",
             "\n- it's\n- 5\" pipe"
           ]) and
          edit in [:same, :gone, :comment_below, :number]
      end

      if Enum.all?(picks, plain?) and sure != %{} do
        {:ok, _, values, _} = Frontmatter.parse_for_ingest(stored)
        assert {sent, Map.take(values, Map.keys(sure))} == {sent, sure}
      end
    end
  end

  # With an edit waiting in the update log, reads serve the state's own text.
  # A number typed without the quotes we served is still its characters.
  test "quotes the client was served and removed change no value", %{user: u, vault: v} do
    for door <- [:rest, :mcp, :rest_no_hash] do
      path = "T/#{door}.md"
      {id, _old} = old!(u, v, path, [{"p", ".5"}, {"q", "x"}])
      log_body!(u, v, id, "body\ntyped\n")
      {:ok, %{content: served, content_hash: base}} = Notes.get_note(u, v, path)
      assert served =~ "p: '.5'\n"
      args = %{"path" => path, "content" => String.replace(served, "'.5'", ".5")}
      args = if door == :rest_no_hash, do: args, else: Map.put(args, "base_hash", base)

      if door == :mcp,
        do: mcp!(u, v, "write_note", args),
        else: assert({:ok, _} = Notes.upsert_note(u, v, args, actor: "api"))

      assert {door, held(u, id)} == {door, [{"p", ".5"}, {"q", "x"}]}
    end
  end

  defp log_body!(user, vault, id, text) do
    doc = doc_of(user, id)
    :ok = CrdtBridge.diff_into_text(Yex.Doc.get_text(doc, CrdtBridge.text_name()), text)
    {:ok, update} = Yex.encode_state_as_update(doc)
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, user, id)

    Engram.Repo.insert!(
      %Notes.CrdtUpdateLog{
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

  # An agent may write again without a read, with the hash its write returned.
  # Its own text would now cut the kept property at the `#`.
  test "write_note returns no hash when the note kept another value", %{user: u, vault: v} do
    {id, old} = old!(u, v, "W.md", [{"p", "a\t#x"}])
    {:ok, %{content_hash: base}} = Notes.get_note(u, v, "W.md")

    write = fn text, base ->
      Handlers.handle("write_note", u, v, %{
        "path" => "W.md",
        "content" => text,
        "base_hash" => base
      })
    end

    {:ok, said, reply} = write.(old <> "first\n", base)
    assert said =~ "another value than in the text you sent. Read it with read_notes"
    refute Map.has_key?(reply, "content_hash")
    assert {:error, _} = write.(old <> "second\n", reply["content_hash"])
    assert held(u, id) == [{"p", "a\t#x"}]

    {:ok, %{content: now, content_hash: base}} = Notes.get_note(u, v, "W.md")
    {:ok, _, reply} = write.(now <> "second\n", base)
    # Only spelled another way (`"x"` is stored as `x`): the hash is there.
    {:ok, _, reply} = write.(now <> "third\n", reply["content_hash"])
    respelled = String.replace(now, "p: 'a\t#x'", ~s(p: "a\t#x"))
    {:ok, _, reply} = write.(respelled <> "fourth\n", reply["content_hash"])
    assert is_binary(reply["content_hash"])
    assert held(u, id) == [{"p", "a\t#x"}]
  end

  # The open loss: REST returns the hash all the same, so a client can write its
  # own text again. The body as it was before both writes stays in history,
  # with each value as it stood there.
  test "a REST client writing twice changes the property, history has the old body",
       %{user: u, vault: v} do
    for with_hash? <- [true, false] do
      path = "D/#{with_hash?}.md"
      {id, old} = old!(u, v, path, [{"p", ".5"}, {"q", "a\t#x"}])

      write = fn text, base ->
        args = %{"path" => path, "content" => text}
        args = if with_hash?, do: Map.put(args, "base_hash", base), else: args
        Notes.upsert_note(u, v, args, actor: "api")
      end

      {:ok, first} = write.(old <> "first\n", hash_of(u, v, path))
      assert first.content =~ "p: '.5'\n"
      assert held(u, id) == [{"p", ".5"}, {"q", "a\t#x"}]
      assert kept(u, id) == [old]

      {:ok, _} = write.(old <> "first\nsecond\n", first.content_hash)
      assert held(u, id) == [{"p", ".5"}, {"q", "a"}]
      assert kept(u, id) == [old]
    end
  end

  test "a write whose properties are only spelled another way returns its hash",
       %{user: u, vault: v} do
    for {fm, i} <-
          Enum.with_index([
            "p:   \"x\"",
            "p: \"a\\nb\"",
            "tags: [a,\nb]",
            "tags:\n- a\n- b",
            "m: {b: 1, a: .5}",
            "p: '.5'\n# note\n\nq: 1.0",
            "p: 2026-12-05\nq: yes\nr: ~\ns:"
          ]),
        {tool, args} <- [
          {"write_note", %{"path" => "H/#{i}.md"}},
          {"create_note", %{"title" => "H#{i}", "suggested_folder" => "H2"}}
        ] do
      text = "---\n#{fm}\n---\nbody\n"
      {:ok, said, reply} = Handlers.handle(tool, u, v, Map.put(args, "content", text))
      refute said =~ "another value"
      assert {tool, fm, reply["content_hash"]} == {tool, fm, hash_of(u, v, reply["path"])}
    end
  end

  defp hash_of(user, vault, path) do
    {:ok, %{content_hash: hash}} = Notes.get_note(user, vault, path)
    hash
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
