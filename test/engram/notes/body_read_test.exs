defmodule Engram.Notes.BodyReadTest do
  @moduledoc """
  B2 of "store the note body once" (#3037): with `:body_from_state` on,
  every server read of a note's text derives it from `crdt_ct`
  (`CrdtText.derive/4`) through `Engram.Notes.BodyRead`, the one function
  both decrypt points call. Off (the default), reads decrypt `content_ct`
  as before. A row with no state, a non-projectable note or a failed derive
  falls back to `content_ct` and is counted, never logged with text.

  The reader tests corrupt `content_ct` behind the writers' back: off, the
  read fails; on, every reader still serves the right text, which proves it
  reads through the switch.
  """
  use Engram.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Engram.{Crypto, Indexing, Notes, ServiceConfig}
  alias Engram.Crypto.HMAC
  alias Engram.Notes.{ChunkPoint, CrdtBridge, CrdtCheckpoint, CrdtRegistry}
  alias Engram.Parsers.Markdown

  setup :verify_on_exit!

  @event [:engram, :notes, :body_read]

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "BodyRead", Ecto.UUID.generate())

    me = self()
    id = "body-read-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      @event,
      fn event, measurements, meta, _ -> send(me, {event, measurements, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    %{user: user, vault: vault}
  end

  defp note(user, vault, path, content) do
    {:ok, note} = Notes.upsert_note(user, vault, %{path: path, content: content}, actor: "api")
    on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
    CrdtRegistry.terminate_room(note.id)
    note
  end

  defp on!, do: ServiceConfig.put_override(:body_from_state, true)
  defp off!, do: ServiceConfig.put_override(:body_from_state, false)

  # Re-seal a different body into content_ct behind the writers' back.
  defp drift!(user, note_id, text) do
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: text}, user, note_id)

    Engram.Fixtures.write_note_body!(note_id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )
  end

  # content_ct that no longer opens (its tag fails): the stored copy is lost.
  defp corrupt!(note_id) do
    Engram.Fixtures.write_note_body!(note_id, content_ciphertext: :crypto.strong_rand_bytes(48))
  end

  defp no_state!(note_id) do
    Engram.Fixtures.write_note_body!(note_id, crdt_state_ciphertext: nil, crdt_state_nonce: nil)
  end

  # The embed worker's read: the stored row (`fetch_note_for_worker/2`),
  # decrypted as `EmbedNote.run_embed/5` decrypts it.
  defp worker_read(user, note_id) do
    {:ok, raw} = Notes.fetch_note_for_worker(note_id, user.id)
    Crypto.maybe_decrypt_note_fields(raw, user)
  end

  defp worker_text(user, note_id) do
    {:ok, read} = worker_read(user, note_id)
    read.content
  end

  # What the index pass sends and keys on: every chunk's display, keyword
  # and dense input (the dense prefix included), and which are dense.
  defp chunk_inputs(content, path) do
    content
    |> Markdown.parse(path, frontmatter: Engram.Notes.FlatFields.frontmatter(content))
    |> Enum.map(&{&1.kind, &1.text, &1.context_text, &1.embed_text})
  end

  defp dense_inputs(inputs),
    do: for({kind, _, _, embed} <- inputs, Markdown.dense_kind?(kind), do: embed)

  describe "the switch" do
    test "off by default: a corrupted content_ct fails the read", %{user: user, vault: vault} do
      n = note(user, vault, "A/Off.md", "the real body\n")
      corrupt!(n.id)

      assert {:error, _} = worker_read(user, n.id)
      refute_received {@event, _, _}
    end

    test "on: a corrupted content_ct still reads the right text", %{user: user, vault: vault} do
      n = note(user, vault, "A/On.md", "---\ntitle: Hi\n---\nthe real body\n")
      corrupt!(n.id)
      on!()

      assert worker_text(user, n.id) == "---\ntitle: Hi\n---\nthe real body\n"
      assert_received {@event, %{count: 1}, %{source: :state, reason: :derived, kind: :text}}
    end

    test "on: the text comes from the state, not content_ct", %{user: user, vault: vault} do
      n = note(user, vault, "A/Dup.md", "---\ntitle: Hi\nreviewed: true\n---\nbody\n")
      drift!(user, n.id, "---\ntitle: Hi\nreviewed: true\ntitle: Hi\nreviewed: true\n---\nbody\n")

      off!()
      assert worker_text(user, n.id) =~ "title: Hi\nreviewed: true\ntitle: Hi"
      on!()
      assert worker_text(user, n.id) == "---\ntitle: Hi\nreviewed: true\n---\nbody\n"
    end

    test "on: a non-projectable note keeps content_ct and is counted",
         %{user: user, vault: vault} do
      n = note(user, vault, "C/data.txt", "plain\n")
      on!()

      assert worker_text(user, n.id) == "plain\n"
      assert_received {@event, _, %{source: :stored, reason: :not_projectable}}
    end

    test "on: a row with no state falls back to content_ct and is counted",
         %{user: user, vault: vault} do
      n = note(user, vault, "D/Legacy.md", "legacy body\n")
      no_state!(n.id)
      on!()

      assert worker_text(user, n.id) == "legacy body\n"
      assert_received {@event, _, %{source: :stored, reason: :no_state}}
    end

    test "on: a state the derive refuses falls back, logged with an HMAC id only",
         %{user: user, vault: vault} do
      n = note(user, vault, "D/Bad.md", "SECRET stored body\n")
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(<<0xFF, 0xFF, 0xFF, 0xFF, 0x0F>>, user, n.id)
      Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
      on!()

      log = capture_log(fn -> assert worker_text(user, n.id) == "SECRET stored body\n" end)

      assert log =~ "body read fallback"
      assert log =~ HMAC.hash_id(n.id)
      refute log =~ n.id
      refute log =~ "SECRET"
      refute log =~ "Bad.md"
      assert_received {@event, _, %{source: :stored, reason: :derive_failed}}
    end

    test "on: the metadata-only read decrypts no body", %{user: user, vault: vault} do
      n = note(user, vault, "E/Meta.md", "body\n")
      on!()

      {:ok, raw} = Notes.fetch_note_for_worker(n.id, user.id)
      assert {:ok, meta} = Crypto.maybe_decrypt_note_meta(raw, user)
      assert meta.content == nil
      refute_received {@event, _, _}
    end
  end

  describe "every reader goes through the switch (content_ct corrupted, flag on)" do
    setup %{user: user, vault: vault} do
      n = note(user, vault, "R/Reader.md", "---\ntitle: Reader\n---\nreader body text\n")
      corrupt!(n.id)
      on!()
      %{n: n, text: "---\ntitle: Reader\n---\nreader body text\n"}
    end

    test "API get note by id and by path", %{user: user, vault: vault, n: n, text: text} do
      assert {:ok, %{content: ^text}} = Notes.get_note_by_id(user, vault, n.id)
      assert {:ok, %{content: ^text}} = Notes.get_note(user, vault, "R/Reader.md")
    end

    test "MCP read_notes", %{user: user, vault: vault, text: text} do
      [{_, fetch}] = Notes.get_notes_within(user, vault, ["R/Reader.md"], 1_000_000)
      assert %{content: ^text} = fetch.()
    end

    test "sync pull (the seq change feed)", %{user: user, vault: vault, n: n, text: text} do
      {:ok, %{changes: changes}} = Notes.list_changes_by_seq(user, vault, 0)
      assert %{content: ^text} = Enum.find(changes, &(&1.id == n.id))
    end

    test "the embed and chunk input", %{user: user, n: n, text: text} do
      assert worker_text(user, n.id) == text
    end
  end

  # The state keeps the shape of the old type: a board, or text. The new
  # type's projection of it is blank, and `content_ct` is the only text.
  describe "a rename that changes the type" do
    @board ~s({"nodes":[{"id":"a","type":"text","text":"Card","x":0,"y":0,"width":9,"height":9}],"edges":[]})

    for stop <- [false, true],
        {from, to, text} <- [
          {"T/Board.canvas", "T/Board.md", @board},
          {"T/Note.md", "T/Note.canvas", "---\ntitle: Hi\n---\nsome text\n"},
          {"T/Plain.md", "T/Plain.canvas", "some text\n"}
        ] do
      test "#{from} to #{to}: every read and rename keeps it (write stop #{stop})",
           %{user: user, vault: vault} do
        ServiceConfig.put_override(:body_write_stop, unquote(stop))
        on!()
        n = note(user, vault, unquote(from), unquote(text))
        {:ok, %{content: before}} = Notes.get_note_by_id(user, vault, n.id)
        {:ok, _} = Notes.rename_note(user, vault, unquote(from), unquote(to))

        assert_everywhere(user, vault, n.id, unquote(to), before)
        off!()
        assert_everywhere(user, vault, n.id, unquote(to), before)
        on!()

        # A second rename writes back what it reads.
        again = Path.rootname(unquote(to)) <> "2" <> Path.extname(unquote(to))
        {:ok, _} = Notes.rename_note(user, vault, unquote(to), again)
        assert_everywhere(user, vault, n.id, again, before)
      end
    end

    for on <- [false, true] do
      test "Board.canvas to Board.md: a checkpoint, then edits (body_from_state #{on})",
           %{user: user, vault: vault} do
        ServiceConfig.put_override(:body_from_state, unquote(on))
        n = note(user, vault, "T/Board.canvas", @board)
        {:ok, %{content: json}} = Notes.get_note_by_id(user, vault, n.id)
        {:ok, _} = Notes.rename_note(user, vault, "T/Board.canvas", "T/Board.md")
        text = fn -> with {:ok, r} <- Notes.get_note_by_id(user, vault, n.id), do: r.content end

        checkpoint!(user, vault, n.id, & &1)
        assert text.() == json

        # A save lands on the text it was read from.
        longer = json <> "\nmore\n"
        note(user, vault, "T/Board.md", longer)
        assert text.() == longer

        # From here the doc holds the text, so emptying it is an edit.
        checkpoint!(user, vault, n.id, fn doc ->
          body = Yex.Doc.get_text(doc, CrdtBridge.text_name())
          :ok = Yex.Text.delete(body, 0, Yex.Text.length(body))
          doc
        end)

        assert text.() == ""
      end
    end

    # The doc holds no board and no text: `content_ct` is the only copy.
    for {name, seed} <- [
          {"not canvas JSON", :opaque},
          {"a board only the body holds", :blank_state},
          {"cards deleted after the rename", :emptied}
        ] do
      test "Bad.canvas to Bad.md keeps its text at a checkpoint: #{name}",
           %{user: user, vault: vault} do
        n = only_in_body(user, vault, unquote(seed))
        {:ok, %{content: before}} = Notes.get_note_by_id(user, vault, n.id)
        assert before != ""
        {:ok, _} = Notes.rename_note(user, vault, "T/Bad.canvas", "T/Bad.md")

        checkpoint!(user, vault, n.id, fn doc ->
          if unquote(seed) == :emptied,
            do: CrdtBridge.ingest_for(doc, ~s({"nodes":[],"edges":[]}), "T/Bad.canvas")

          doc
        end)

        assert {:ok, %{content: ^before}} = Notes.get_note_by_id(user, vault, n.id)
      end
    end

    defp only_in_body(user, vault, :opaque) do
      {:ok, n} =
        Notes.upsert_note(user, vault, %{path: "T/Bad.canvas", content: "not canvas JSON\n"},
          actor: "sync",
          keep_opaque_canvas: true
        )

      n
    end

    defp only_in_body(user, vault, :emptied), do: note(user, vault, "T/Bad.canvas", @board)

    defp only_in_body(user, vault, :blank_state) do
      n = note(user, vault, "T/Bad.canvas", @board)
      blank = Yex.encode_state_as_update!(CrdtBridge.new_doc())
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(blank, user, n.id)

      Engram.Fixtures.write_note_body!(n.id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)

      n
    end

    defp checkpoint!(user, vault, id, edit) do
      raw = Repo.with_tenant!(user.id, fn -> Engram.Fixtures.raw_note!(id) end)
      {:ok, state} = Crypto.decrypt_crdt_state(raw, user)
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      CrdtCheckpoint.checkpoint(user.id, vault.id, id, edit.(doc))
    end

    test "an emptied note still reads empty", %{user: user, vault: vault} do
      n = note(user, vault, "T/Gone.md", "text\n")
      n2 = note(user, vault, "T/Gone.md", "")
      assert n2.id == n.id
      on!()
      assert worker_text(user, n.id) == ""
      assert_received {@event, _, %{source: :state, reason: :derived}}
    end

    defp assert_everywhere(user, vault, id, path, text) do
      assert {:ok, %{content: ^text}} = Notes.get_note_by_id(user, vault, id)
      assert {:ok, %{content: ^text}} = Notes.get_note(user, vault, path)
      [{_, fetch}] = Notes.get_notes_within(user, vault, [path], 1_000_000)
      assert %{content: ^text} = fetch.()
      {:ok, %{changes: changes}} = Notes.list_changes_by_seq(user, vault, 0)
      assert %{content: ^text} = Enum.find(changes, &(&1.id == id))
      assert worker_text(user, id) == text
    end
  end

  describe "search hit text" do
    setup %{user: user} do
      bypass = Bypass.open()
      ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

      Bypass.stub(bypass, :any, :any, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result": true}))
      end)

      stub(Engram.MockEmbedder, :embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
      end)

      %{user: user}
    end

    test "derives each hit's chunk from the state", %{user: user, vault: vault} do
      n = note(user, vault, "S/Hit.md", "# Hit\n\nFerritin levels are low.\n")
      assert {:ok, _} = Indexing.index_note(n, vault)
      corrupt!(n.id)
      on!()

      ids =
        Repo.all(
          from(p in ChunkPoint, where: p.note_id == ^n.id, select: p.point_id),
          skip_tenant_check: true
        )
        |> Enum.map(&to_string/1)

      assert ids != []
      user = Repo.reload!(user, skip_tenant_check: true)
      {:ok, hits} = Notes.search_hits_by_qdrant_points(user, ids)
      assert Enum.any?(ids, fn id -> is_map(hits[id]) and hits[id].text =~ "Ferritin" end)
    end
  end

  # The paid lite re-embed runs after this ships: with the flag on, every
  # note whose state and content_ct agree must send Voyage exactly the
  # bytes it sends today (chunk text, keyword input and dense input with
  # its prefix). The one expected delta is #3036's properties-only note.
  describe "embedding input is byte-identical" do
    @fixtures [
      {"frontmatter", "F/Front.md",
       "---\ntitle: Plan\ntags:\n  - work\n  - q4\nowner: Ada\n---\n# Plan\n\nShip it by Friday.\n"},
      {"properties-only", "F/Props.md", "---\nproject: Apollo\nowner: Ada\n---\n"},
      {"canvas", "F/Board.canvas",
       ~s({"nodes":[{"id":"a","type":"text","text":"Card one","x":0,"y":0,"width":200,"height":60}],"edges":[]})},
      {"empty", "F/Empty.md", ""},
      {"unicode", "F/Uni.md",
       "---\ntitle: Ünïcödé 日本語\n---\n# 見出し\n\nCafé naïve 🚀 emoji, Ελληνικά, עברית.\n"}
    ]

    for {name, path, content} <- @fixtures do
      test "#{name}: off and on read the same text and the same chunk inputs",
           %{user: user, vault: vault} do
        n = note(user, vault, unquote(path), unquote(content))

        off!()
        off_text = worker_text(user, n.id)
        on!()
        on_text = worker_text(user, n.id)

        assert on_text == off_text,
               "#{unquote(name)}: derive drifted (#{byte_size(on_text || "")} vs " <>
                 "#{byte_size(off_text || "")} bytes)"

        assert chunk_inputs(on_text || "", unquote(path)) ==
                 chunk_inputs(off_text || "", unquote(path))
      end
    end

    # #3036: a properties-only note whose stored block the chunker's fast
    # YAML reader cannot read (here a value on a continuation line, which an
    # older writer could store) embeds its head alone today. Its state holds
    # the values, so the derived (canonical) block gives the frontmatter
    # dense input its values: that one dense input changes, nothing else.
    test "properties-only drift: only the frontmatter dense input changes, and gains the values",
         %{user: user, vault: vault} do
      path = "F/PropsDrift.md"
      n = note(user, vault, path, "---\nproject: Apollo\n---\n")
      drift!(user, n.id, "---\nproject:\n    Apollo\n---\n")

      off!()
      off_inputs = worker_text(user, n.id) |> chunk_inputs(path)
      on!()
      on_text = worker_text(user, n.id)
      on_inputs = chunk_inputs(on_text, path)

      assert on_text == "---\nproject: Apollo\n---\n"

      off_dense = dense_inputs(off_inputs)
      on_dense = dense_inputs(on_inputs)
      assert length(on_dense) in [length(off_dense), length(off_dense) + 1]
      assert [gained] = on_dense -- off_dense
      assert gained =~ "Apollo"
      refute Enum.any?(off_dense, &(&1 =~ "Apollo"))
    end
  end
end
