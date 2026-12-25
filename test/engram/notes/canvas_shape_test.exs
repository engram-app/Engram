defmodule Engram.Notes.CanvasShapeTest do
  @moduledoc """
  F4 (docs/context/rest-canvas-empty-on-device.md): a `.canvas` room holds the
  plugin's structural shape (`Engram.Notes.CanvasCodec`), whoever writes it.

    * REST/MCP/web writes seed the maps, never the `content` Y.Text.
    * Reads, the checkpoint and search see a plugin canvas's JSON.
    * Bad-shape rooms (JSON in the Y.Text) heal by the `CanvasShape` data
      migration, a board only the stored body holds also on bind, both behind
      the `canvas_shape_heal` kill switch (default off), after a history
      snapshot of the old body.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Engram.{Crypto, Notes, QueryPlan, QueryRecorder, Repo, ServiceConfig}
  alias Engram.DataMigrations.CanvasShape

  alias Engram.Notes.{
    CanvasCodec,
    CanvasHeal,
    CanvasUndo,
    CrdtBridge,
    CrdtCheckpoint,
    CrdtPersistence,
    CrdtRegistry,
    CrdtUpdateLog,
    Revision,
    Revisions
  }

  alias Engram.Crypto.HMAC
  alias Engram.Test.FakePressure
  alias Engram.Workers.{CheckpointNote, NoteCommitted}
  alias Yex.Sync.SharedDoc

  @json ~s({"nodes":[{"id":"n1","type":"text","text":"hello","x":0,"y":0},) <>
          ~s({"id":"n2","type":"text","text":"world","x":200,"y":0}],) <>
          ~s("edges":[{"id":"e1","fromNode":"n1","toNode":"n2"}]})

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Canvas", Ecto.UUID.generate())

    test_pid = self()
    handler = "canvas-healed-#{inspect(test_pid)}"

    :telemetry.attach(
      handler,
      [:engram, :notes, :canvas_healed],
      fn _event, %{count: 1}, meta, pid ->
        send(pid, {:canvas_healed, meta.kind, meta.source})
      end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    %{user: user, vault: vault}
  end

  defp write(user, vault, path, content) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    note
  end

  defp room_doc(user, note_id) do
    {:ok, raw} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(note_id) end)
    {:ok, state} = Crypto.decrypt_crdt_state(raw, user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    doc
  end

  defp put_state!(user, note_id, doc) do
    {:ok, state} = Yex.encode_state_as_update(doc)
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, note_id)
    Engram.Fixtures.write_note_body!(note_id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
  end

  # A room the pre-fix REST path left: the JSON in the Y.Text, maps empty,
  # notes.content the JSON.
  defp bad_shape!(user, vault, path) do
    note = write(user, vault, path, @json)
    {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, @json)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    put_state!(user, note.id, doc)
    note
  end

  # A canvas the plugin made before the fix: maps in the room, notes.content "".
  defp plugin_canvas!(user, vault, path) do
    note = write(user, vault, path, "")
    doc = CrdtBridge.new_doc()
    :ok = CanvasCodec.seed_into(doc, @json)
    put_state!(user, note.id, doc)
    note
  end

  # A bare live room, registered as production rooms are (crdt_deliver_test).
  defp live_room(note_id) do
    {:ok, room} =
      SharedDoc.start(
        [doc_name: note_id, doc_option: %Yex.Doc.Options{offset_kind: :utf16}, auto_exit: false],
        name: CrdtRegistry.global_name(note_id)
      )

    on_exit(fn -> if Process.alive?(room), do: Process.exit(room, :kill) end)
    room
  end

  # Prod's setting (`HISTORY_RECORDING` unset).
  defp history_off!, do: app_env!(:history_recording, false)

  # The heal switch as a real room reads it: the registry's supervisor starts
  # the room, so a `ServiceConfig.put_override/2` of the test process, which
  # only its `$callers` descendants see, never reaches it.
  defp heal_switch!(on?), do: app_env!(:canvas_shape_heal, on?)

  defp app_env!(key, value) do
    previous = Application.fetch_env(:engram, key)
    Application.put_env(:engram, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:engram, key, old)
        :error -> Application.delete_env(:engram, key)
      end
    end)
  end

  defp nodes(text), do: text |> Jason.decode!() |> Map.fetch!("nodes") |> Enum.map(& &1["id"])

  defp get!(user, vault, path) do
    {:ok, note} = Notes.get_note(user, vault, path)
    note
  end

  describe "write path" do
    test "a REST canvas write lands in the maps, not the Y.Text", %{user: u, vault: v} do
      note = write(u, v, "board.canvas", @json)
      doc = room_doc(u, note.id)

      assert CrdtBridge.body_of(doc) == ""
      refute CanvasCodec.empty?(doc)
      # What the plugin's projectCanvas reads from the room.
      assert Jason.decode!(CanvasCodec.project(doc)) == Jason.decode!(@json)
      assert get!(u, v, "board.canvas").content == CanvasCodec.project(doc)
    end

    test "an update reconciles by id, as the plugin's save does", %{user: u, vault: v} do
      note = write(u, v, "board.canvas", @json)
      write(u, v, "board.canvas", ~s({"nodes":[{"id":"n3"},{"id":"n1","x":9}],"edges":[]}))

      doc = room_doc(u, note.id)
      assert CrdtBridge.body_of(doc) == ""
      assert nodes(CanvasCodec.project(doc)) == ["n3", "n1"]
    end

    test "CRLF and extra top-level keys", %{user: u, vault: v} do
      note =
        write(
          u,
          v,
          "m.canvas",
          "{\r\n\"nodes\": [{\"id\": \"a\"}],\r\n\"edges\": [],\r\n\"x\": 1\r\n}"
        )

      assert %{"x" => 1, "nodes" => [%{"id" => "a"}]} =
               Jason.decode!(get!(u, v, "m.canvas").content)

      assert CrdtBridge.body_of(room_doc(u, note.id)) == ""
    end

    test "empty canvases store the skeleton", %{user: u, vault: v} do
      for {json, path} <- [{"{}", "e1.canvas"}, {~s({"nodes":[],"edges":[]}), "e2.canvas"}] do
        write(u, v, path, json)
        assert get!(u, v, path).content == "{\n\t\"nodes\": [],\n\t\"edges\": []\n}"
      end
    end

    test "not a canvas (invalid JSON, an id-less node): bytes kept, board untouched",
         %{user: u, vault: v} do
      note = write(u, v, "board.canvas", @json)

      for bad <- ["{broken", ~s({"nodes":[{"type":"text"}],"edges":[]})] do
        {:ok, _} =
          Notes.upsert_note(u, v, %{"path" => "board.canvas", "content" => bad},
            actor: "api",
            keep_opaque_canvas: true
          )

        assert get!(u, v, "board.canvas").content == bad
        doc = room_doc(u, note.id)
        assert CrdtBridge.body_of(doc) == ""
        assert nodes(CanvasCodec.project(doc)) == ["n1", "n2"]
      end
    end
  end

  test "by default an invalid canvas body is refused and the stored board is kept",
       %{user: u, vault: v} do
    write(u, v, "board.canvas", @json)
    before = get!(u, v, "board.canvas").content

    assert {:error, {:invalid_canvas, _}} =
             Notes.upsert_note(u, v, %{"path" => "board.canvas", "content" => "{broken"},
               actor: "api"
             )

    assert get!(u, v, "board.canvas").content == before
  end

  describe "blind overwrite (#2480)" do
    test "an MCP write with no base_hash on an existing canvas is refused; a device node survives",
         %{user: u, vault: v} do
      note = write(u, v, "board.canvas", @json)

      # A device added n9 through the room (checkpointed into the state).
      doc = room_doc(u, note.id)
      board = doc |> CanvasCodec.project() |> Jason.decode!()
      board = Map.update!(board, "nodes", &(&1 ++ [%{"id" => "n9"}]))
      :ok = CanvasCodec.seed_into(doc, Jason.encode!(board))
      put_state!(u, note.id, doc)

      blind = %{"path" => "board.canvas", "content" => ~s({"nodes":[{"id":"n1"}],"edges":[]})}

      assert {:error, :version_conflict, _} =
               Notes.upsert_note(u, v, blind, actor: "mcp", require_base: true)

      assert nodes(CanvasCodec.project(room_doc(u, note.id))) == ["n1", "n2", "n9"]
    end
  end

  describe "read path" do
    test "a plugin-created canvas reads back non-empty over GET", %{user: u, vault: v} do
      plugin_canvas!(u, v, "p.canvas")
      assert nodes(get!(u, v, "p.canvas").content) == ["n1", "n2"]
    end

    test "the checkpoint projects a plugin canvas into notes.content", %{user: u, vault: v} do
      note = plugin_canvas!(u, v, "p.canvas")
      doc = room_doc(u, note.id)

      :ok =
        CanvasCodec.seed_into(doc, ~s({"nodes":[{"id":"n1"},{"id":"n2"},{"id":"n4"}],"edges":[]}))

      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, doc)

      {:ok, raw} = Repo.with_tenant(u.id, fn -> Engram.Fixtures.raw_note(note.id) end)
      {:ok, dec} = Crypto.maybe_decrypt_note_fields(raw, u)
      assert nodes(dec.content) == ["n1", "n2", "n4"]
    end

    test "a checkpoint of a bad-shape room keeps the REST board in notes.content",
         %{user: u, vault: v} do
      note = bad_shape!(u, v, "b.canvas")
      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, room_doc(u, note.id))
      assert nodes(get!(u, v, "b.canvas").content) == ["n1", "n2"]
    end
  end

  describe "heal on bind" do
    defp bind(u, note) do
      doc = CrdtBridge.new_doc()

      _ =
        CrdtPersistence.bind(
          %{user_id: u.id, vault_id: note.vault_id, note_id: note.id},
          note.id,
          doc
        )

      doc
    end

    test "kill switch off (the default): a bad-shape room is left untouched", %{user: u, vault: v} do
      refute CanvasShape.enabled?()
      note = bad_shape!(u, v, "b.canvas")
      doc = bind(u, note)

      assert CrdtBridge.body_of(doc) == @json
      assert CanvasCodec.empty?(doc)
      refute_received {:canvas_healed, _, _}
    end

    test "kill switch on: an open leaves the text to the sweep, which heals it after a snapshot",
         %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      note = bad_shape!(u, v, "b.canvas")
      before = get!(u, v, "b.canvas").content

      assert CrdtBridge.body_of(bind(u, note)) == @json
      refute_received {:canvas_healed, _, _}

      assert CanvasHeal.heal_swept(u, v.id, note.id) == :fixed
      assert_received {:canvas_healed, "text_seeded", "sweep"}
      doc = bind(u, note)
      assert CrdtBridge.body_of(doc) == ""
      assert nodes(CanvasCodec.project(doc)) == ["n1", "n2"]

      [rev] =
        Repo.with_tenant!(u.id, fn ->
          Repo.all(from(r in Revision, where: r.note_id == ^note.id and r.origin == "baseline"))
        end)

      assert {:ok, ^before} = Revisions.decrypt_pending(rev, u)
      refute_received {:canvas_healed, _, _}
    end
  end

  describe "the heal never picks a winner between two copies that contradict (#3136)" do
    # A board a device shows empty (JSON only in the text) whose stored body
    # holds `stored` instead of what the state holds.
    defp text_beside!(user, vault, stored) do
      note = write(user, vault, "c.canvas", stored)
      {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, @json)
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      put_state!(user, note.id, doc)
      note
    end

    defp healed_copies(user, note_id) do
      Repo.with_tenant!(user.id, fn ->
        Repo.all(from(r in Revision, where: r.note_id == ^note_id and r.actor == "canvas_heal"))
      end)
    end

    defp differs, do: String.replace(@json, "hello", "HELLO")

    defp extra_card,
      do: String.replace(@json, ~s("nodes":[), ~s("nodes":[{"id":"n9","type":"text"},))

    for {name, stored} <- [
          {"same card, other text", :differs},
          {"a card only the body has", :extra}
        ] do
      test "#{name} is skipped, counted and logged by hashed id", %{user: u, vault: v} do
        ServiceConfig.put_override(:canvas_shape_heal, true)
        stored = if unquote(stored) == :differs, do: differs(), else: extra_card()
        note = text_beside!(u, v, stored)
        before = get!(u, v, "c.canvas").content

        {:ok, log} = with_log(fn -> CanvasHeal.heal_swept(u, v.id, note.id) end)
        doc = room_doc(u, note.id)

        assert CrdtBridge.body_of(doc) == @json
        assert CanvasCodec.empty?(doc)
        assert_received {:canvas_healed, "conflict_skipped", "sweep"}
        refute_received {:canvas_healed, "text_seeded", _}
        assert log =~ "canvas heal skipped"
        assert log =~ HMAC.hash_id(note.id)
        refute log =~ note.id
        assert healed_copies(u, note.id) == []
        assert get!(u, v, "c.canvas").content == before
      end
    end

    test "sweep: skipped, the stored body untouched, and the walk still finishes",
         %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      note = text_beside!(u, v, differs())
      before = get!(u, v, "c.canvas").content

      drain(10)

      assert_received {:canvas_healed, "conflict_skipped", "sweep"}
      refute_received {:canvas_healed, "text_seeded", _}
      assert get!(u, v, "c.canvas").content == before
      assert CrdtBridge.body_of(room_doc(u, note.id)) == @json
      assert CanvasShape.run_pass(batch: 1) == :done
    end

    test "a state with more cards than the body, the shared ones equal, still heals",
         %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)

      one =
        ~s({"nodes":[{"id":"n1","type":"text","text":"hello","x":0,"y":0}],"edges":[]})

      note = text_beside!(u, v, one)
      assert CanvasHeal.heal_swept(u, v.id, note.id) == :fixed

      assert nodes(CanvasCodec.project(room_doc(u, note.id))) == ["n1", "n2"]
      assert_received {:canvas_healed, "text_seeded", "sweep"}
    end

    # The stored body alone (`content_ct`), as an old write left it: a save
    # through the API would store the codec's own text.
    defp stored!(user, note_id, text) do
      {:ok, b} = Crypto.encrypt_note_fields(%{content: text}, user, note_id)

      Engram.Fixtures.write_note_body!(note_id,
        content_ciphertext: b.content_ciphertext,
        content_nonce: b.content_nonce
      )
    end

    defp stored_text(user, note_id) do
      {:ok, raw} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(note_id) end)
      {:ok, stored} = Crypto.decrypt_note_fields_stored(raw, user)
      stored.content || ""
    end

    defp state_bytes(user, note_id) do
      {:ok, raw} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(note_id) end)
      {:ok, bytes} = Crypto.decrypt_crdt_state(raw, user)
      bytes
    end

    # A board only the stored body holds, beside a doc that never held an op.
    defp only_body!(user, note_id, text) do
      put_state!(user, note_id, CrdtBridge.new_doc())
      stored!(user, note_id, text)
    end

    @twin_cards ~s({"nodes":[{"id":"a","type":"text","text":"FIRST"},{"id":"a","type":"text","text":"SECOND"}],"edges":[]})
    @twin_edges ~s({"nodes":[{"id":"a"},{"id":"b"}],"edges":[{"id":"e","fromNode":"a","toNode":"b"},{"id":"e","fromNode":"b","toNode":"a"}]})

    for {what, attr} <- [{"card", :cards}, {"edge", :edges}] do
      test "a stored-body-only board with one #{what} id twice is skipped and keeps both",
           %{user: u, vault: v} do
        ServiceConfig.put_override(:canvas_shape_heal, true)
        twins = if unquote(attr) == :cards, do: @twin_cards, else: @twin_edges
        note = write(u, v, "c.canvas", @json)
        only_body!(u, note.id, twins)

        assert CanvasHeal.heal_swept(u, v.id, note.id) == :ok
        assert_received {:canvas_healed, "conflict_skipped", "sweep"}
        assert CanvasCodec.empty?(bind(u, note))
        assert_received {:canvas_healed, "conflict_skipped", "bind"}
        refute_received {:canvas_healed, "body_seeded", _}
        assert stored_text(u, note.id) == twins
        assert healed_copies(u, note.id) == []
      end
    end

    # The JSON sits in the doc's text, a card of it with another value in the
    # maps (a device's edit), and nothing in the stored body.
    defp text_and_map!(user, vault, text, card, path \\ "c.canvas") do
      note = write(user, vault, path, "")
      {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, text)
      {:ok, doc} = CrdtBridge.doc_from_state(state)

      if card do
        Yex.Map.set(Yex.Doc.get_map(doc, "nodes"), card["id"], card)
        Yex.Array.insert_list(Yex.Doc.get_array(doc, "nodes_order"), 0, [card["id"]])
      end

      put_state!(user, note.id, doc)
      note
    end

    test "text and maps that differ on a card, no stored body: skipped, the state untouched",
         %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      device = %{"id" => "n1", "type" => "text", "text" => "DEVICE"}

      for {path, text, card} <- [{"a.canvas", @json, device}, {"b.canvas", @twin_cards, nil}] do
        note = text_and_map!(u, v, text, card, path)
        before = state_bytes(u, note.id)

        assert CanvasHeal.heal_swept(u, v.id, note.id) == :ok
        assert_received {:canvas_healed, "conflict_skipped", "sweep"}
        assert state_bytes(u, note.id) == before
        assert healed_copies(u, note.id) == []
      end
    end

    test "no stored body: the copy holds the text and the maps, and there is nothing to undo",
         %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      note = text_and_map!(u, v, @json, %{"id" => "device", "type" => "text", "text" => "mine"})

      assert CanvasHeal.heal_swept(u, v.id, note.id) == :fixed
      [copy] = healed_copies(u, note.id)
      {:ok, text} = Repo.with_tenant!(u.id, fn -> Revisions.read_text(copy, u) end)
      assert Enum.sort(nodes(text)) == ["device", "n1", "n2"]
      assert text =~ "hello"
      assert %{counts: %{same_as_before: 1}} = CanvasUndo.run(note_id: note.id, dry_run: false)
    end

    test "an open judges no text, and a refused body only once", %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      text = text_beside!(u, v, differs())
      {_, queries} = QueryRecorder.record(fn -> bind(u, text) end)
      refute Enum.any?(queries, &(&1.pid == self() and &1.sql =~ "content_ct"))
      refute_received {:canvas_healed, _, _}

      twins = write(u, v, "twins.canvas", @json)
      only_body!(u, twins.id, @twin_cards)
      reads = fn -> Enum.count(body_reads(fn -> bind(u, twins) end), &(&1 =~ "content_ct")) end

      assert reads.() == 1
      assert_received {:canvas_healed, "conflict_skipped", "bind"}
      assert reads.() == 0
      refute_received {:canvas_healed, _, _}

      # Another body is judged anew.
      write(u, v, "twins.canvas", String.replace(@json, "hello", "other"))
      put_state!(u, twins.id, CrdtBridge.new_doc())
      assert reads.() == 1
    end
  end

  describe "a repaired board reaches devices that do not have it open (#3136)" do
    setup %{user: u, vault: v} do
      heal_switch!(true)
      EngramWeb.Endpoint.subscribe("sync:#{u.id}:#{v.id}")
      EngramWeb.Endpoint.subscribe("crdt:#{u.id}:#{v.id}")
      :ok
    end

    defp seq(user, vault), do: get!(user, vault, "i.canvas").seq

    defp drop_mail do
      receive do
        _ -> drop_mail()
      after
        0 -> :ok
      end
    end

    # Text in the doc whose stored body is already the board the repair writes
    # (any checkpoint since the read fix leaves that).
    defp idle!(user, vault, :text) do
      note = bad_shape!(user, vault, "i.canvas")
      :ok = CrdtCheckpoint.checkpoint(user.id, vault.id, note.id, room_doc(user, note.id))
      note
    end

    defp idle!(user, vault, :body) do
      note = write(user, vault, "i.canvas", @json)
      put_state!(user, note.id, CrdtBridge.new_doc())
      note
    end

    for shape <- [:text, :body] do
      test "swept (#{shape}), the text unchanged: one push, one seq, no embed job",
           %{user: u, vault: v} do
        note = idle!(u, v, unquote(shape))
        %{seq: seq, content_hash: hash, version: version} = get!(u, v, "i.canvas")
        jobs = length(all_enqueued(worker: NoteCommitted))
        drop_mail()
        id = note.id

        assert CanvasHeal.heal_swept(u, v.id, note.id) == :fixed

        assert_receive %Phoenix.Socket.Broadcast{
          event: "note_yjs_update",
          payload: %{"note_id" => ^id, "b64" => b64, "seq" => pushed}
        }

        assert_receive %Phoenix.Socket.Broadcast{event: "crdt_doc_ready"}
        {:ok, device} = CrdtBridge.doc_from_state(Base.decode64!(b64))
        assert CrdtBridge.body_of(device) == ""
        assert nodes(CanvasCodec.project(device)) == ["n1", "n2"]

        healed = get!(u, v, "i.canvas")
        assert healed.seq > seq
        assert healed.seq == pushed
        assert {healed.content_hash, healed.version} == {hash, version}
        assert length(all_enqueued(worker: NoteCommitted)) == jobs

        # Once: neither a second pass nor another checkpoint sends it again.
        assert CanvasHeal.heal_swept(u, v.id, note.id) == :ok
        :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, room_doc(u, note.id))
        assert seq(u, v) == healed.seq
        refute_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}, 50
      end
    end

    test "seeded on open: the room's checkpoint takes one seq", %{user: u, vault: v} do
      note = idle!(u, v, :body)
      seq = seq(u, v)
      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      {:ok, room} = CrdtRegistry.ensure_started(u.id, v.id, note.id)
      doc = SharedDoc.get_doc(room)

      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, doc)
      healed = seq(u, v)
      assert healed > seq
      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, doc)
      assert seq(u, v) == healed
    end

    # The repair tells its checkpoint; the checkpoint does not ask the switch.
    for shape <- [:text, :body] do
      test "swept (#{shape}), the switch turned off before the checkpoint: still pushed once",
           %{user: u, vault: v} do
        note = idle!(u, v, unquote(shape))
        seq = seq(u, v)
        drop_mail()
        inside_next_checkpoint(fn -> Application.put_env(:engram, :canvas_shape_heal, false) end)

        assert CanvasHeal.heal_swept(u, v.id, note.id) == :fixed
        refute CanvasHeal.enabled?()
        assert seq(u, v) > seq
        assert_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}
      end
    end

    test "seeded on open, the switch turned off before the save: still pushed once",
         %{user: u, vault: v} do
      note = idle!(u, v, :body)
      seq = seq(u, v)
      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      {:ok, room} = CrdtRegistry.ensure_started(u.id, v.id, note.id)
      Application.put_env(:engram, :canvas_shape_heal, false)

      doc = SharedDoc.get_doc(room)
      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, doc)
      healed = seq(u, v)
      assert healed > seq
      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, doc)
      assert seq(u, v) == healed
    end
  end

  test "switch off: a device that gives a blank doc the stored board moves no seq",
       %{user: u, vault: v} do
    refute CanvasShape.enabled?()
    note = write(u, v, "off.canvas", @json)
    put_state!(u, note.id, CrdtBridge.new_doc())
    before = get!(u, v, "off.canvas")
    EngramWeb.Endpoint.subscribe("sync:#{u.id}:#{v.id}")

    device = CrdtBridge.new_doc()
    :ok = CanvasCodec.seed_into(device, @json)
    :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, device)

    assert nodes(CanvasCodec.project(room_doc(u, note.id))) == ["n1", "n2"]
    assert get!(u, v, "off.canvas").seq == before.seq
    refute_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}, 50
  end

  describe "undo of a repair (#3136)" do
    @card ~s({"id":"n1","type":"text","text":"hello","x":0,"y":0})
    @meta ~s("metadata":{"v":"1.0"})
    # The stored body holds less than the state, so the repair changes what the
    # board holds. Both carry an unknown top-level key.
    @older ~s({#{@meta},"nodes":[#{@card}],"edges":[]})
    @newer String.replace(@json, ~s({"nodes"), ~s({#{@meta},"nodes"))
    # The repaired board plus a card someone added after the repair.
    @edited String.replace(@newer, ~s(}],"edges"), ~s(},{"id":"late","type":"text"}],"edges"))

    setup do
      history_off!()
      ServiceConfig.put_override(:canvas_shape_heal, true)
      %{since: DateTime.add(DateTime.utc_now(), -60)}
    end

    defp repaired!(user, vault, stored, path \\ "u.canvas") do
      note = write(user, vault, path, stored)
      {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, @newer)
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      put_state!(user, note.id, doc)
      :fixed = CanvasHeal.heal_swept(user, vault.id, note.id)
      note
    end

    defp board(user, vault, path \\ "u.canvas"),
      do: Jason.decode!(get!(user, vault, path).content)

    defp pair(user, note_id) do
      [before, after_] =
        Repo.with_tenant!(user.id, fn ->
          Repo.all(
            from(r in Revision,
              where: r.note_id == ^note_id and r.actor in ["canvas_heal", "canvas_heal_result"],
              order_by: r.id
            )
          )
        end)

      {before, after_}
    end

    defp version(user, vault), do: get!(user, vault, "u.canvas").version

    test "dry run reports by hashed id and writes nothing", %{user: u, vault: v, since: since} do
      note = repaired!(u, v, @older)
      healed = version(u, v)

      assert %{dry_run: true, counts: %{would_restore: 1}, stopped: nil} =
               report = CanvasUndo.run(since: since)

      assert report.notes.would_restore == [HMAC.hash_id(note.id)]
      refute inspect(report) =~ note.id
      assert report.note =~ "nothing to undo"
      assert version(u, v) == healed
    end

    test "round trip: the same cards, edges and unknown keys; twice is harmless",
         %{user: u, vault: v} do
      note = repaired!(u, v, @older)
      healed = board(u, v)
      assert Enum.map(healed["nodes"], & &1["id"]) == ["n1", "n2"]

      assert %{counts: %{restored: 1}} = CanvasUndo.run(note_id: note.id, dry_run: false)
      assert board(u, v) == Jason.decode!(@older)
      assert CrdtBridge.body_of(room_doc(u, note.id)) == ""
      assert Jason.decode!(CanvasCodec.project(room_doc(u, note.id))) == Jason.decode!(@older)

      # The replaced board is in history, so the undo can be undone.
      kept =
        Repo.with_tenant!(u.id, fn ->
          [rev] =
            Repo.all(
              from(r in Revision, where: r.note_id == ^note.id and r.actor == "maintenance")
            )

          {:ok, text} = Revisions.read_text(rev, u)
          Jason.decode!(text)
        end)

      assert kept == healed

      restored = version(u, v)
      assert %{counts: %{same_as_before: 1}} = CanvasUndo.run(note_id: note.id, dry_run: false)
      assert version(u, v) == restored
      # And the repair does not redo itself on the restored board.
      assert CanvasHeal.heal_swept(u, v.id, note.id) == :ok
      assert board(u, v) == Jason.decode!(@older)
    end

    test "a board the repair did not change in content needs no write",
         %{user: u, vault: v} do
      note = repaired!(u, v, @newer)
      healed = version(u, v)

      assert %{counts: %{same_as_before: 1}} = CanvasUndo.run(note_id: note.id, dry_run: false)
      assert version(u, v) == healed
      assert board(u, v) == Jason.decode!(@newer)
    end

    test "copies relabelled drift by a later save are still found",
         %{user: u, vault: v, since: since} do
      note = repaired!(u, v, @older)
      {before, after_} = pair(u, note.id)

      # What a save does that finds the stored body drifted (`DriftedBody`).
      Repo.with_tenant!(u.id, fn ->
        row = Engram.Fixtures.raw_note(note.id)
        for rev <- [before, after_], do: :already = Revisions.keep_drifted(row, rev.content_hash)
      end)

      {before, after_} = pair(u, note.id)
      assert {before.origin, after_.origin} == {"drift", "drift"}

      assert %{counts: %{restored: 1}} = CanvasUndo.run(since: since, dry_run: false)
      assert board(u, v) == Jason.decode!(@older)
    end

    test "a board changed after the repair is left alone", %{user: u, vault: v, since: since} do
      repaired!(u, v, @older)
      write(u, v, "u.canvas", ~s({"nodes":[{"id":"new"}],"edges":[]}))
      newer = board(u, v)

      assert %{counts: %{changed_since: 1}} = CanvasUndo.run(since: since)
      assert %{counts: %{changed_since: 1}} = CanvasUndo.run(since: since, dry_run: false)
      assert board(u, v) == newer
    end

    test "an edit only the update log holds, no room open, counts as changed",
         %{user: u, vault: v, since: since} do
      note = repaired!(u, v, @older)
      edited!(u, v, note.id, room_doc(u, note.id), @edited)
      assert CrdtRegistry.lookup(note.id) == nil
      assert stored_nodes(u, note.id) == ["n1", "n2"]

      assert %{counts: %{changed_since: 1}} = CanvasUndo.run(since: since)
      assert %{counts: %{changed_since: 1}} = CanvasUndo.run(since: since, dry_run: false)
      assert nodes(get!(u, v, "u.canvas").content) == ["n1", "n2", "late"]
    end

    test "an edit that lands between the undo's read and its write is kept",
         %{user: u, vault: v, since: since} do
      note = repaired!(u, v, @older)
      test_pid = self()
      handler = "edit-mid-undo-#{inspect(test_pid)}"
      on_exit(fn -> :telemetry.detach(handler) end)

      # The undo copies the board into history right before it writes.
      :telemetry.attach(
        handler,
        [:engram, :repo, :query],
        fn _, _, %{query: sql}, _ ->
          if self() == test_pid and sql =~ ~s(INSERT INTO "note_revisions") do
            :telemetry.detach(handler)
            edited!(u, v, note.id, room_doc(u, note.id), @edited)
            send(test_pid, :edited)
          end
        end,
        nil
      )

      assert %{counts: %{changed_since: 1}} = CanvasUndo.run(since: since, dry_run: false)
      assert_received :edited
      assert nodes(get!(u, v, "u.canvas").content) == ["n1", "n2", "late"]
    end

    test "an edit still in the update log of a live room counts as changed",
         %{user: u, vault: v, since: since} do
      note = repaired!(u, v, @older)
      {:ok, room} = CrdtRegistry.ensure_started(u.id, v.id, note.id)

      SharedDoc.update_doc(room, fn doc ->
        Yex.Map.set(Yex.Doc.get_map(doc, "nodes"), "new", %{"id" => "new", "type" => "text"})
      end)

      # Barrier: the room has appended the update.
      _ = SharedDoc.get_doc(room)

      assert %{counts: %{changed_since: 1}} = CanvasUndo.run(since: since)
      assert %{counts: %{changed_since: 1}} = CanvasUndo.run(since: since, dry_run: false)
      assert "new" in nodes(get!(u, v, "u.canvas").content)
    end

    test "a copy already moved to storage still restores", %{user: u, vault: v} do
      note = repaired!(u, v, @older)
      {before, after_} = pair(u, note.id)

      for rev <- [before, after_],
          do: :ok = Engram.Workers.FinalizeRevision.finalize_one(rev.id, u)

      assert %{counts: %{restored: 1}} = CanvasUndo.run(note_id: note.id, dry_run: false)
      assert board(u, v) == Jason.decode!(@older)
    end

    test "a missing or unreadable copy is skipped and counted",
         %{user: u, vault: v, since: since} do
      gone = repaired!(u, v, @older)
      bad = repaired!(u, v, @older, "bad.canvas")
      {gone_before, _} = pair(u, gone.id)
      {bad_before, _} = pair(u, bad.id)

      Repo.with_tenant!(u.id, fn ->
        Repo.delete!(gone_before)

        Repo.update_all(from(r in Revision, where: r.id == ^bad_before.id),
          set: [content_hash: "not-what-the-repair-saw"]
        )
      end)

      assert %{counts: %{copy_missing: 1, copy_unreadable: 1}} =
               CanvasUndo.run(since: since, dry_run: false)

      assert length(board(u, v)["nodes"]) == 2
      assert length(board(u, v, "bad.canvas")["nodes"]) == 2
    end

    test "a write limit stops and returns where to resume", %{user: u, vault: v, since: since} do
      repaired!(u, v, @older)
      repaired!(u, v, @older, "two.canvas")

      assert %{counts: %{restored: 1}, stopped: :limit, next: next} =
               CanvasUndo.run(since: since, dry_run: false, limit: 1)

      assert %{counts: %{restored: 1}} =
               CanvasUndo.run(since: since, dry_run: false, from: next)

      assert board(u, v, "two.canvas") == Jason.decode!(@older)
    end

    test "an empty old body: the state is untouched and there is nothing to undo",
         %{user: u, vault: v, since: since} do
      note = plugin_canvas!(u, v, "u.canvas")

      state = fn ->
        {:ok, raw} = Repo.with_tenant(u.id, fn -> Engram.Fixtures.raw_note(note.id) end)
        {:ok, bytes} = Crypto.decrypt_crdt_state(raw, u)
        bytes
      end

      before = state.()
      :fixed = CanvasHeal.heal_swept(u, v.id, note.id)

      assert state.() == before
      assert %{counts: counts} = CanvasUndo.run(since: since, dry_run: false)
      assert counts == %{}
    end

    test "the key rotation lock refuses the undo, counted, and nothing is written",
         %{user: u, vault: v, since: since} do
      repaired!(u, v, @older)
      healed = version(u, v)

      lock = fn at ->
        Repo.update_all(from(x in Engram.Accounts.User, where: x.id == ^u.id),
          set: [dek_rotation_locked_at: at]
        )
      end

      lock.(DateTime.utc_now())
      assert %{counts: counts} = CanvasUndo.run(since: since, dry_run: false)
      assert counts == %{rotation_locked: 1}
      lock.(nil)
      assert version(u, v) == healed

      assert %{counts: %{restored: 1}} = CanvasUndo.run(since: since, dry_run: false)
    end

    test "an old board with an id twice is not written, however often it runs",
         %{user: u, vault: v} do
      note =
        write(
          u,
          v,
          "u.canvas",
          ~s({"nodes":[{"id":"a","type":"text","text":"SECOND"}],"edges":[]})
        )

      now = get!(u, v, "u.canvas")

      Repo.with_tenant!(u.id, fn ->
        row = Engram.Fixtures.raw_note(note.id)
        old = %{actor: "canvas_heal", origin: "baseline"}
        {:ok, id} = Revisions.keep_text(row, u, @twin_cards, old)
        new = %{actor: "canvas_heal_result", origin: "edit", restored_from_id: id}
        {:ok, _} = Revisions.keep_text(row, u, now.content, new)
      end)

      for _ <- 1..2 do
        assert %{counts: counts} = CanvasUndo.run(note_id: note.id, dry_run: false)
        assert counts == %{not_restorable: 1}
      end

      assert version(u, v) == now.version
    end

    test "restored is said only when the board read back is the old one",
         %{user: u, vault: v} do
      note = repaired!(u, v, @older)
      late = String.replace(@older, ~s(}],"edges"), ~s(},{"id":"late","type":"text"}],"edges"))
      after_body_write!(fn -> edited!(u, v, note.id, room_doc(u, note.id), late) end)

      assert %{counts: counts} = CanvasUndo.run(note_id: note.id, dry_run: false)
      assert_received :ran
      assert counts == %{not_confirmed: 1}
      assert nodes(get!(u, v, "u.canvas").content) == ["n1", "late"]
    end

    # Runs `fun` once, right after the next save stored a note's body.
    defp after_body_write!(fun) do
      test_pid = self()
      handler = "after-body-write-#{inspect(test_pid)}"
      on_exit(fn -> :telemetry.detach(handler) end)

      :telemetry.attach(
        handler,
        [:engram, :repo, :query],
        fn _, _, %{query: sql}, _ ->
          if self() == test_pid and sql =~ "INSERT INTO note_bodies" do
            :telemetry.detach(handler)
            fun.()
            send(test_pid, :ran)
          end
        end,
        nil
      )
    end

    test "pressure is asked before each board, and the run resumes where it stopped",
         %{user: u, vault: v, since: since} do
      repaired!(u, v, @older)
      repaired!(u, v, @older, "two.canvas")
      on_exit(&FakePressure.reset/0)
      after_body_write!(fn -> FakePressure.set(%{xact_s: 100_000}) end)

      assert %{counts: %{restored: 1} = counts, stopped: :long_xact, next: next} =
               CanvasUndo.run(since: since, dry_run: false)

      assert map_size(counts) == 1
      FakePressure.reset()

      assert %{counts: %{restored: 1}, stopped: nil} =
               CanvasUndo.run(since: since, dry_run: false, from: next)

      assert board(u, v) == Jason.decode!(@older)
      assert board(u, v, "two.canvas") == Jason.decode!(@older)
    end

    test "one board's undo reads by index, whatever the size of the history",
         %{user: u, vault: v} do
      note = repaired!(u, v, @older)
      other = write(u, v, "other.md", "x")

      history_reads = fn ->
        {%{counts: %{would_restore: 1}}, queries} =
          QueryRecorder.record(fn -> CanvasUndo.run(note_id: note.id) end)

        for %{sql: sql, pid: pid} <- queries,
            pid == self(),
            sql =~ ~s(FROM "note_revisions"),
            do: sql
      end

      small = history_reads.()
      now = DateTime.utc_now()

      Repo.insert_all(
        Revision,
        for _ <- 1..500 do
          %{
            note_id: other.id,
            user_id: u.id,
            vault_id: v.id,
            actor: "sync",
            origin: "edit",
            session_started_at: now,
            closed_at: now,
            inserted_at: now,
            updated_at: now
          }
        end,
        skip_tenant_check: true
      )

      assert history_reads.() == small

      find = Enum.find(small, &(&1 =~ "NOT (exists("))
      plan = QueryPlan.generic_plan(find, analyze: ["note_revisions"])
      assert plan =~ ~r/Index Cond: \(?\(?note_id = /
      refute plan =~ "Seq Scan"
    end

    test "it needs a board or a run" do
      assert_raise ArgumentError, fn -> CanvasUndo.run(dry_run: false) end
    end
  end

  describe "the repair's copy and brakes (#3136)" do
    setup do
      history_off!()
      ServiceConfig.put_override(:canvas_shape_heal, true)
      :ok
    end

    test "a body changed within the history session gap is copied again",
         %{user: u, vault: v} do
      second =
        ~s({"nodes":[{"id":"n2","type":"text","text":"world","x":200,"y":0}],"edges":[]})

      first =
        ~s({"nodes":[{"id":"n1","type":"text","text":"hello","x":0,"y":0}],"edges":[]})

      # An open copies and seeds, and the room dies before the seed is stored.
      note = write(u, v, "c.canvas", @json)
      only_body!(u, note.id, first)
      _ = bind(u, note)
      only_body!(u, note.id, second)
      _ = bind(u, note)
      assert copied_nodes(u, note.id) == [["n1"], ["n2"]]

      # Back to the first body: its old pair is not the newest one, and the undo
      # reads only the newest.
      only_body!(u, note.id, first)
      _ = bind(u, note)
      assert copied_nodes(u, note.id) == [["n1"], ["n2"], ["n1"]]
    end

    test "a repair that runs again before it was stored uses its pair again, dated now",
         %{user: u, vault: v} do
      one = ~s({"nodes":[{"id":"n1","type":"text","text":"hello","x":0,"y":0}],"edges":[]})
      note = write(u, v, "c.canvas", @json)
      only_body!(u, note.id, one)
      _ = bind(u, note)

      Repo.with_tenant!(u.id, fn ->
        Repo.update_all(from(r in Revision, where: r.note_id == ^note.id),
          set: [inserted_at: ~U[2026-01-01 00:00:00.000000Z]]
        )
      end)

      since = DateTime.add(DateTime.utc_now(), -60)
      :fixed = CanvasHeal.heal_swept(u, v.id, note.id)

      assert copied_nodes(u, note.id) == [["n1"]]
      assert %{counts: %{same_as_before: 1}} = CanvasUndo.run(since: since)
    end

    test "a failed copy is logged by hashed id", %{user: u, vault: v} do
      note = write(u, v, "c.canvas", @json)
      row = Repo.with_tenant!(u.id, fn -> Engram.Fixtures.raw_note(note.id) end)
      attrs = %{actor: "canvas_heal", origin: "baseline"}

      gone = Ecto.UUID.generate()

      raises =
        with_log(fn ->
          Repo.with_tenant!(u.id, fn ->
            Revisions.keep_text(%{row | id: gone}, u, @json, attrs)
          end)
        end)

      refuses =
        with_log(fn ->
          Repo.with_tenant!(u.id, fn ->
            Revisions.keep_text(row, u, @json, %{attrs | origin: "x"})
          end)
        end)

      for {{result, log}, id} <- [{raises, gone}, {refuses, note.id}] do
        assert result == :error
        assert log =~ HMAC.hash_id(id)
        refute log =~ id
      end
    end

    test "the sweep waits after each repair, 200 ms unless configured", %{user: u, vault: v} do
      previous = Application.fetch_env!(:engram, :canvas_heal_pause_ms)
      Application.delete_env(:engram, :canvas_heal_pause_ms)
      on_exit(fn -> Application.put_env(:engram, :canvas_heal_pause_ms, previous) end)
      ids = for name <- ["one", "two"], do: bad_shape!(u, v, "#{name}.canvas").id

      {us, result} =
        :timer.tc(fn -> CanvasShape.heal_window(ids, %{repo: Repo, user_id: u.id}) end)

      assert result == {2, false}
      assert us >= 400_000
    end

    # The bodies the repair copied, oldest first.
    defp copied_nodes(user, note_id) do
      Repo.with_tenant!(user.id, fn ->
        from(r in Revision,
          where: r.note_id == ^note_id and r.actor == "canvas_heal",
          order_by: r.id
        )
        |> Repo.all()
        |> Enum.map(fn rev ->
          {:ok, text} = Revisions.read_text(rev, user)
          nodes(text)
        end)
      end)
    end

    test "database pressure holds the sweep", %{user: u, vault: v} do
      note = bad_shape!(u, v, "b.canvas")
      FakePressure.set(%{xact_s: 100_000})
      on_exit(&FakePressure.reset/0)

      assert {:more, _} = CanvasShape.run_pass(batch: 1)
      assert CrdtBridge.body_of(room_doc(u, note.id)) == @json
      refute_received {:canvas_healed, _, _}
    end

    test "pressure holds a window, and stops one between two heals", %{user: u, vault: v} do
      ids = for name <- ["one", "two"], do: bad_shape!(u, v, "#{name}.canvas").id
      ctx = %{repo: Repo, user_id: u.id}
      on_exit(&FakePressure.reset/0)

      FakePressure.set(%{xact_s: 100_000})
      assert CanvasShape.heal_window(ids, ctx) == {0, true}
      refute_received {:canvas_healed, _, _}
      FakePressure.reset()

      handler = "pressure-after-heal-#{inspect(self())}"
      on_exit(fn -> :telemetry.detach(handler) end)

      :telemetry.attach(
        handler,
        [:engram, :notes, :canvas_healed],
        fn _, _, _, _ -> FakePressure.set(%{xact_s: 100_000}) end,
        nil
      )

      assert CanvasShape.heal_window(ids, ctx) == {1, true}
      assert Enum.count(ids, &(CrdtBridge.body_of(room_doc(u, &1)) == @json)) == 1
    end

    test "the walk reads no body of a note that is not a canvas", %{user: u, vault: v} do
      md = write(u, v, "note.md", "# just markdown")
      canvas = write(u, v, "b.canvas", @json)
      ctx = %{repo: Repo, user_id: u.id}

      assert CanvasHeal.canvases(u, [md.id, canvas.id]) == [canvas.id]

      # Control: the probe sees the body read of a canvas, on both paths.
      assert [_ | _] =
               body_reads(fn -> {0, false} = CanvasShape.heal_window([canvas.id], ctx) end)

      assert [_ | _] = body_reads(fn -> :ok = CanvasHeal.heal_swept(u, v.id, canvas.id) end)

      assert body_reads(fn -> {0, false} = CanvasShape.heal_window([md.id], ctx) end) == []
      assert body_reads(fn -> :ok = CanvasHeal.heal_swept(u, v.id, md.id) end) == []
    end
  end

  # The SQL this process ran against the body table while `fun` ran. Not a
  # call trace: a decrypt marks the process `:sensitive`, which hides its calls.
  defp body_reads(fun) do
    {_result, queries} = QueryRecorder.record(fun)
    for %{sql: sql, pid: pid} <- queries, pid == self(), sql =~ "note_bodies", do: sql
  end

  describe "two copies that contradict: ids and stacking (#3136)" do
    alias Engram.Notes.BodyDrift

    defp card(id, x), do: %{"id" => id, "x" => x, "y" => 0, "width" => 100, "height" => 100}
    defp cards(list), do: Jason.encode!(%{"nodes" => list, "edges" => []})

    test "overlapping cards swapped contradict; apart, or with extras between, not" do
      over = [card("a", 0), card("b", 50)]
      apart = [card("a", 0), card("b", 500)]

      assert BodyDrift.contradicts?(cards(Enum.reverse(over)), cards(over))
      refute BodyDrift.contradicts?(cards(Enum.reverse(apart)), cards(apart))

      [a, b] = over
      refute BodyDrift.contradicts?(cards([a, card("new", 10), b]), cards(over))
    end

    test "a swapped pair without geometry counts as overlapping" do
      bare = [%{"id" => "a"}, %{"id" => "b"}]
      assert BodyDrift.contradicts?(cards(Enum.reverse(bare)), cards(bare))
    end

    test "no id and an id twice contradict" do
      for bad <- [[%{"x" => 1}], [card("a", 0), card("a", 0)]] do
        assert BodyDrift.contradicts?(cards(bad), cards(bad))
      end
    end

    test "the compare grows with the board, not with its square" do
      cost = fn n ->
        board = cards(for i <- 1..n, do: card("c#{i}", i * 200))
        {:reductions, before} = Process.info(self(), :reductions)
        refute BodyDrift.contradicts?(board, board)
        {:reductions, later} = Process.info(self(), :reductions)
        later - before
      end

      _warm = cost.(100)
      # 8 times the cards: 8 times the work, 64 times if every pair is compared.
      assert cost.(8_000) < 24 * cost.(1_000)
    end

    test "null nodes and edges are empty lists" do
      refute BodyDrift.contradicts?(cards([card("a", 0)]), ~s({"nodes":null,"edges":null}))
    end
  end

  describe "heal snapshot failure" do
    setup do
      Application.put_env(:engram, :canvas_heal_snapshot, fn _note -> :error end)
      on_exit(fn -> Application.delete_env(:engram, :canvas_heal_snapshot) end)
      ServiceConfig.put_override(:canvas_shape_heal, true)
      :ok
    end

    test "sweep: no snapshot, the note is left for a later pass", %{user: u, vault: v} do
      note = bad_shape!(u, v, "b.canvas")
      assert CanvasHeal.heal_swept(u, v.id, note.id) == :left
      assert CrdtBridge.body_of(room_doc(u, note.id)) == @json
      refute_received {:canvas_healed, _, _}
    end
  end

  describe "sweep and live rooms" do
    test "a note with a live room is left for a later pass", %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      note = bad_shape!(u, v, "b.canvas")
      _room = live_room(note.id)

      assert CanvasHeal.heal_swept(u, v.id, note.id) == :left
      assert CrdtBridge.body_of(room_doc(u, note.id)) == @json
    end

    # Each race runs this often: a merge that picks its winner by a random
    # client id would pass a single run half the time.
    @races 24

    # The save here mints other ops under the repair's own client id and clocks,
    # so a merge of the two would drop one of them: only the fence keeps it.
    test "a save between the heal and its checkpoint is not overwritten, #{@races} times",
         %{user: u, vault: v} do
      for i <- 1..@races do
        path = "b#{i}.canvas"

        {note, result} =
          heal_with_save(u, v, path, fn note, json ->
            {:ok, saved} = CrdtBridge.seed_doc(room_doc(u, note.id))
            :ok = CanvasCodec.seed_into(saved, json)
            :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, saved)
          end)

        assert result == :left
        refute_received {:canvas_healed, _, _}
        assert_save_kept(u, v, note, path)
        drop_mail()
      end
    end

    test "a REST save between the heal and its checkpoint is kept, #{@races} times",
         %{user: u, vault: v} do
      for i <- 1..@races do
        path = "b#{i}.canvas"
        {note, result} = heal_with_save(u, v, path, fn _note, json -> write(u, v, path, json) end)

        assert result == :left
        assert_save_kept(u, v, note, path)
      end
    end

    # `save` runs after the heal judged the board, before its checkpoint.
    defp heal_with_save(user, vault, path, save) do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      note = bad_shape!(user, vault, path)

      Application.put_env(:engram, :canvas_heal_snapshot, fn _raw ->
        _ = save.(note, String.replace(@json, "hello", "edited"))
        :ok
      end)

      on_exit(fn -> Application.delete_env(:engram, :canvas_heal_snapshot) end)
      result = CanvasHeal.heal_swept(user, vault.id, note.id)
      Application.delete_env(:engram, :canvas_heal_snapshot)
      {note, result}
    end

    # In the stored body and in the doc, now and after the next pass.
    defp assert_save_kept(user, vault, note, path) do
      for pass <- [:first, :next] do
        if pass == :next, do: CanvasHeal.heal_swept(user, vault.id, note.id)
        stored = get!(user, vault, path).content

        for board <- [stored, CanvasCodec.project(room_doc(user, note.id))] do
          assert nodes(board) == ["n1", "n2"]
          assert board =~ "edited"
          refute board =~ "hello"
        end
      end
    end

    # `fun` runs once, inside the next checkpoint: after its row read, before
    # it asks whether it stores a repair and before its write.
    defp inside_next_checkpoint(fun) do
      on_exit(fn -> Application.delete_env(:engram, :checkpoint_interleave_hook) end)

      Application.put_env(:engram, :checkpoint_interleave_hook, fn
        :after_row_read ->
          Application.delete_env(:engram, :checkpoint_interleave_hook)
          fun.()

        _ ->
          :ok
      end)
    end

    # The card, the edge and the top-level key of a text board, all changed by a
    # device that shows the board empty but has the file.
    @keyed String.replace(@json, ~s({"nodes"), ~s({"look":"old","nodes"))
    @device_edit @keyed
                 |> String.replace("hello", "edited")
                 |> String.replace(~s("toNode":"n2"), ~s("toNode":"n2","label":"edited"))
                 |> String.replace("old", "edited")

    defp keyed_text!(user, vault, path) do
      note = write(user, vault, path, @keyed)
      {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, @keyed)
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      put_state!(user, note.id, doc)
      note
    end

    defp data(json), do: Jason.decode!(json)

    defp merged(docs) do
      doc = CrdtBridge.new_doc()
      for d <- docs, do: :ok = Yex.apply_update(doc, Yex.encode_state_as_update!(d))
      data(CanvasCodec.project(doc))
    end

    # No version moves on an append to the update log, so no fence sees either
    # edit. `gap`: appended while the repair's checkpoint runs. `offline`: made
    # before the repair on a copy without it, arriving after it.
    for arrival <- [:gap, :offline] do
      test "a device edit only in the update log wins over the repair (#{arrival}), #{@races} times",
           %{user: u, vault: v} do
        ServiceConfig.put_override(:canvas_shape_heal, true)
        want = data(@device_edit)

        lost =
          for i <- 1..@races, reduce: [] do
            lost ->
              path = "d#{i}.canvas"
              note = keyed_text!(u, v, path)
              device = room_doc(u, note.id)
              edit = fn -> edited!(u, v, note.id, device, @device_edit) end

              if unquote(arrival) == :gap, do: inside_next_checkpoint(edit)
              assert CanvasHeal.heal_swept(u, v.id, note.id) == :fixed
              repaired = room_doc(u, note.id)
              assert data(CanvasCodec.project(repaired)) == data(@keyed)
              if unquote(arrival) == :offline, do: edit.()

              read = data(get!(u, v, path).content)
              orders = [merged([repaired, device]), merged([device, repaired])]

              # The next checkpoint folds the edit in, then nothing is left.
              {:ok, token} = CheckpointNote.rebuild_detached(u.id, v.id, note.id)
              :ok = CheckpointNote.finalize(token)
              stored = data(get!(u, v, path).content)
              assert CanvasHeal.heal_swept(u, v.id, note.id) == :ok

              undo = CanvasUndo.run(note_id: note.id, dry_run: false)
              after_undo = data(get!(u, v, path).content)

              if Enum.all?([read, stored, after_undo | orders], &(&1 == want)) do
                # The repair changed nothing the stored body lacked, so an
                # edited board is the only reason not to be `same_as_before`.
                assert undo.counts == %{changed_since: 1}
                lost
              else
                [i | lost]
              end
          end

        assert {length(lost), @races} == {0, @races}
      end
    end

    # A device's delete of a card the maps hold, in the gap: the repair does not
    # write that card, so nothing brings it back.
    test "a device's delete in the gap holds, #{@races} times", %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)

      for i <- 1..@races do
        path = "x#{i}.canvas"
        note = keyed_text!(u, v, path)
        device = room_doc(u, note.id)
        :ok = CanvasCodec.seed_into(device, @keyed)
        put_state!(u, note.id, device)

        inside_next_checkpoint(fn ->
          edited!(u, v, note.id, device, ~s({"look":"old","nodes":[{"id":"n2"}],"edges":[]}))
        end)

        assert CanvasHeal.heal_swept(u, v.id, note.id) == :fixed
        assert nodes(get!(u, v, path).content) == ["n2"]
      end
    end

    # Without the state fence the second repair's ops, other ones under the same
    # id and clocks, are partly dropped and partly added.
    test "a repair that meets another node's repair writes nothing", %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      note = bad_shape!(u, v, "two.canvas")
      # The stored body is what the repair writes, so its version does not move.
      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, room_doc(u, note.id))
      version = get!(u, v, "two.canvas").version

      app_env!(:canvas_heal_snapshot, fn _raw ->
        Application.delete_env(:engram, :canvas_heal_snapshot)
        # The other node reads one more device update than this one did.
        edited!(u, v, note.id, room_doc(u, note.id), @json)
        send(self(), {:other, CanvasHeal.heal_swept(u, v.id, note.id)})
        send(self(), {:state, Yex.encode_state_as_update!(room_doc(u, note.id))})
        :ok
      end)

      assert CanvasHeal.heal_swept(u, v.id, note.id) == :left
      assert_received {:other, :fixed}
      assert_received {:state, state}
      {:ok, other} = CrdtBridge.doc_from_state(state)

      now = room_doc(u, note.id)
      assert Yex.encode_state_vector!(now) == Yex.encode_state_vector!(other)
      assert get!(u, v, "two.canvas").version == version
      assert data(get!(u, v, "two.canvas").content) == data(@json)
      assert CanvasHeal.heal_swept(u, v.id, note.id) == :ok
    end
  end

  # The repair writes under the lowest client id. A doc may already hold ops of
  # that id, and a reader of the id must not take a repaired board for one
  # seeded a moment ago, nor for one that never held a board.
  describe "the repair's client id (#3136)" do
    setup do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      :ok
    end

    defp low_id_text!(user, vault, path, text, stored) do
      note = write(user, vault, path, stored)
      {:ok, doc} = CrdtBridge.seed_doc(CrdtBridge.new_doc())
      :ok = Yex.Text.insert(Yex.Doc.get_text(doc, CrdtBridge.text_name()), 0, text)
      assert CrdtBridge.clock_of(doc, 1) > 0
      put_state!(user, note.id, doc)
      note
    end

    test "text already written under that id: a device that has it gets every card",
         %{user: u, vault: v} do
      note = low_id_text!(u, v, "low.canvas", @json, @json)
      device = room_doc(u, note.id)
      offline = room_doc(u, note.id)
      clock = CrdtBridge.clock_of(device, 1)

      assert CanvasHeal.heal_swept(u, v.id, note.id) == :fixed
      repaired = room_doc(u, note.id)
      assert CrdtBridge.clock_of(repaired, 1) > clock

      :ok = Yex.apply_update(device, Yex.encode_state_as_update!(repaired))
      assert CrdtBridge.body_of(device) == ""
      assert Jason.decode!(CanvasCodec.project(device)) == Jason.decode!(@json)
      # The maps alone, as a device reads them.
      assert Yex.Map.size(Yex.Doc.get_map(device, "nodes")) == 2

      edited = String.replace(@json, "hello", "edited")
      edited!(u, v, note.id, offline, edited)
      assert Jason.decode!(get!(u, v, "low.canvas").content) == Jason.decode!(edited)
      assert CanvasHeal.heal_swept(u, v.id, note.id) == :ok
    end

    test "ops of that id with no board do not pass for a seed: the stored board is kept",
         %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, false)
      note = low_id_text!(u, v, "low.canvas", ~s({"nodes":[],"edges":[]}), @json)
      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, room_doc(u, note.id))
      assert stored_nodes(u, note.id) == ["n1", "n2"]
    end

    test "a repaired board emptied on a device stays empty, read and stored",
         %{user: u, vault: v} do
      note = bad_shape!(u, v, "e.canvas")
      assert CanvasHeal.heal_swept(u, v.id, note.id) == :fixed
      edited!(u, v, note.id, room_doc(u, note.id), ~s({"nodes":[],"edges":[]}))
      assert nodes(get!(u, v, "e.canvas").content) == []

      {:ok, token} = CheckpointNote.rebuild_detached(u.id, v.id, note.id)
      :ok = CheckpointNote.finalize(token)
      assert stored_nodes(u, note.id) == []
      assert CanvasHeal.heal_swept(u, v.id, note.id) == :ok
      assert nodes(get!(u, v, "e.canvas").content) == []
    end

    # Text that is not a canvas is kept only in the stored body.
    test "a repaired board, emptied, then saved as text that is no canvas: the text is kept",
         %{user: u, vault: v} do
      note = bad_shape!(u, v, "t.canvas")
      assert CanvasHeal.heal_swept(u, v.id, note.id) == :fixed
      write(u, v, "t.canvas", ~s({"nodes":[],"edges":[]}))

      {:ok, _} =
        Notes.upsert_note(u, v, %{"path" => "t.canvas", "content" => "not a canvas"},
          actor: "api",
          keep_opaque_canvas: true
        )

      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, room_doc(u, note.id))
      assert get!(u, v, "t.canvas").content == "not a canvas"
    end
  end

  describe "deliver-out" do
    test "a REST canvas write reaches a live room", %{user: u, vault: v} do
      note = write(u, v, "board.canvas", ~s({"nodes":[{"id":"a"}],"edges":[]}))
      room = live_room(note.id)

      write(u, v, "board.canvas", ~s({"nodes":[{"id":"a"},{"id":"b"}],"edges":[]}))

      assert nodes(CanvasCodec.project(SharedDoc.get_doc(room))) == ["a", "b"]
    end
  end

  describe "CanvasShape data migration" do
    test "ships disabled" do
      refute CanvasShape.enabled?()
    end

    test "heals bad shapes, re-projects plugin canvases, counts, then is done",
         %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      bad = bad_shape!(u, v, "bad.canvas")
      plugin = plugin_canvas!(u, v, "plugin.canvas")
      write(u, v, "note.md", "# just markdown")
      before = get!(u, v, "bad.canvas").content

      result = CanvasShape.run_pass(batch: 1)
      assert match?({:more, _}, result) or result == :done
      drain(10)

      assert_received {:canvas_healed, "text_seeded", "sweep"}
      assert_received {:canvas_healed, "reprojected", "sweep"}
      assert CrdtBridge.body_of(room_doc(u, bad.id)) == ""

      {:ok, raw} = Repo.with_tenant(u.id, fn -> Engram.Fixtures.raw_note(plugin.id) end)
      {:ok, dec} = Crypto.maybe_decrypt_note_fields(raw, u)
      assert nodes(dec.content) == ["n1", "n2"]

      [rev] =
        Repo.with_tenant!(u.id, fn ->
          Repo.all(from(r in Revision, where: r.note_id == ^bad.id and r.origin == "baseline"))
        end)

      assert {:ok, ^before} = Revisions.decrypt_pending(rev, u)

      # Idempotent: another walk fixes nothing and closes the ledger.
      assert CanvasShape.run_pass(batch: 1) == :done
      refute_received {:canvas_healed, _, _}
    end

    # B2 (#3037): with `body_from_state` on, a read derives a canvas's text
    # from its state, so an empty `content_ct` no longer reads "". The sweep
    # must still judge the STORED body, or it never re-projects the row and
    # turning the flag off (the rollback) serves the board blank again.
    test "re-projects a plugin canvas while the B2 body read is on", %{user: u, vault: v} do
      ServiceConfig.put_override(:canvas_shape_heal, true)
      ServiceConfig.put_override(:body_from_state, true)
      plugin = plugin_canvas!(u, v, "plugin-b2.canvas")

      assert CanvasHeal.heal_swept(u, v.id, plugin.id) == :fixed
      assert_received {:canvas_healed, "reprojected", "sweep"}

      {:ok, raw} = Repo.with_tenant(u.id, fn -> Engram.Fixtures.raw_note(plugin.id) end)
      {:ok, stored} = Crypto.decrypt_note_fields_stored(raw, u)
      assert nodes(stored.content) == ["n1", "n2"]
    end
  end

  # `BodyDrift` `:canvas_blank_with_body`: the doc has no board, the stored
  # body is the only copy. With `body_from_state` on, reads derived the empty
  # board, and a rename wrote it back over that copy.
  describe "a board only the stored body holds, B2 body read on" do
    setup %{user: u, vault: v} do
      note = write(u, v, "B/only.canvas", @json)
      put_state!(u, note.id, CrdtBridge.new_doc())
      ServiceConfig.put_override(:body_from_state, true)
      %{id: note.id}
    end

    defp stored_nodes(user, note_id) do
      {:ok, raw} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(note_id) end)
      {:ok, stored} = Crypto.decrypt_note_fields_stored(raw, user)
      nodes(stored.content)
    end

    test "reads the board", %{user: u, vault: v} do
      assert nodes(get!(u, v, "B/only.canvas").content) == ["n1", "n2"]
    end

    test "a rename keeps it", %{user: u, vault: v, id: id} do
      assert {:ok, _} = Notes.rename_note(u, v, "B/only.canvas", "B/moved.canvas")

      assert stored_nodes(u, id) == ["n1", "n2"]
      assert nodes(get!(u, v, "B/moved.canvas").content) == ["n1", "n2"]
    end

    test "a folder rename keeps it", %{user: u, vault: v, id: id} do
      assert {:ok, _} = Notes.rename_folder(u, v, "B", "C")

      assert stored_nodes(u, id) == ["n1", "n2"]
      assert nodes(get!(u, v, "C/only.canvas").content) == ["n1", "n2"]
    end

    test "a device's move keeps it", %{user: u, vault: v, id: id} do
      assert {:ok, _} = Notes.genesis_crdt_note(u, v, id, "B/device.canvas")

      assert stored_nodes(u, id) == ["n1", "n2"]
      assert nodes(get!(u, v, "B/device.canvas").content) == ["n1", "n2"]
    end

    test "delete and restore keep it", %{user: u, vault: v, id: id} do
      op = Ecto.UUID.generate()
      assert {:ok, %{notes: 1}} = Engram.Folders.delete(u, v, "B", recursive: true, op_id: op)
      {:ok, plan} = Notes.plan_restore(u, v, op, DateTime.add(DateTime.utc_now(), -1, :day))
      assert {:ok, %{restored: [%{id: ^id}]}} = Notes.restore_notes(u, v, op, plan.notes)

      assert stored_nodes(u, id) == ["n1", "n2"]
    end

    test "an MCP edit changes the board it read", %{user: u, vault: v, id: id} do
      edit = &String.replace(&1, "hello", "edited")
      assert {{:ok, _}, _} = Notes.rmw_note(u, v, "B/only.canvas", edit, actor: "mcp")

      assert stored_nodes(u, id) == ["n1", "n2"]
      assert get!(u, v, "B/only.canvas").content =~ "edited"
    end

    # The room a device joins binds the blank doc; its checkpoint projects it.
    # Not specific to the flag: off, it overwrote the board too.
    test "a joined room's checkpoint keeps it", %{user: u, vault: v, id: id} do
      for on? <- [true, false] do
        ServiceConfig.put_override(:body_from_state, on?)
        :ok = CrdtCheckpoint.checkpoint(u.id, v.id, id, room_doc(u, id))
        assert stored_nodes(u, id) == ["n1", "n2"]
      end
    end

    # Prod records no history, and the checkpoint then does not fetch the
    # stored body, so the guard must read it itself.
    test "a joined room's checkpoint keeps it with history off", %{user: u, vault: v, id: id} do
      history_off!()

      for on? <- [true, false] do
        ServiceConfig.put_override(:body_from_state, on?)
        :ok = CrdtCheckpoint.checkpoint(u.id, v.id, id, room_doc(u, id))
        assert stored_nodes(u, id) == ["n1", "n2"]
      end
    end

    # A device can save its blank-looking canvas with top-level keys and no
    # card. The doc then projects those keys, not the blank canvas.
    test "a save of top-level keys only keeps it", %{user: u, vault: v, id: id} do
      history_off!()

      for on? <- [false, true] do
        Application.put_env(:engram, :history_recording, on?)
        doc = room_doc(u, id)
        :ok = CanvasCodec.seed_into(doc, ~s({"metadata":{"version":"1.0"},"nodes":[],"edges":[]}))
        :ok = CrdtCheckpoint.checkpoint(u.id, v.id, id, doc)
        assert stored_nodes(u, id) == ["n1", "n2"]
      end
    end

    # Such a doc may already be stored (the pre-F4 checkpoint saved the doc and
    # left the body). Its read must not give a rename the empty board.
    test "a stored doc of top-level keys only: read and renamed without losing it",
         %{user: u, vault: v, id: id} do
      doc = CrdtBridge.new_doc()
      :ok = CanvasCodec.seed_into(doc, ~s({"metadata":{"version":"1.0"},"nodes":[],"edges":[]}))
      put_state!(u, id, doc)

      assert nodes(get!(u, v, "B/only.canvas").content) == ["n1", "n2"]
      assert {:ok, _} = Notes.rename_note(u, v, "B/only.canvas", "B/moved.canvas")
      assert stored_nodes(u, id) == ["n1", "n2"]
    end

    # The pre-codec REST path kept a canvas's JSON in the `content` text. With
    # top-level keys there and no card, the doc is not `blank?`, but it has no
    # board either.
    for state? <- [true, false] do
      test "top-level keys in the old text never empty it (row state: #{state?})",
           %{user: u, vault: v, id: id} do
        history_off!()
        ServiceConfig.put_override(:body_from_state, false)
        doc = keys_in_text()

        if unquote(state?),
          do: put_state!(u, id, doc),
          else:
            Engram.Fixtures.write_note_body!(id,
              crdt_state_ciphertext: nil,
              crdt_state_nonce: nil
            )

        :ok = CrdtCheckpoint.checkpoint(u.id, v.id, id, doc)
        assert stored_nodes(u, id) == ["n1", "n2"]
      end
    end

    test "top-level keys in the old text: moved and edited without losing it",
         %{user: u, vault: v, id: id} do
      put_state!(u, id, keys_in_text())
      assert {:ok, _} = Notes.genesis_crdt_note(u, v, id, "B/keys.canvas")
      assert stored_nodes(u, id) == ["n1", "n2"]

      put_state!(u, id, keys_in_text())
      edit = &String.replace(&1, "hello", "edited")
      assert {{:ok, _}, _} = Notes.rmw_note(u, v, "B/keys.canvas", edit, actor: "mcp")
      assert stored_nodes(u, id) == ["n1", "n2"]
      assert get!(u, v, "B/keys.canvas").content =~ "edited"
    end

    defp keys_in_text do
      keys = ~s({"metadata":{"version":"1.0"},"nodes":[],"edges":[]})
      {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, keys)
      {:ok, doc} = CrdtBridge.doc_from_state(state)
      doc
    end

    test "top-level keys still save on a canvas with no board", %{user: u, vault: v} do
      history_off!()
      board = &~s({"metadata":{"version":"#{&1}"},"nodes":[],"edges":[]})
      note = write(u, v, "B/empty.canvas", board.("1.0"))
      doc = room_doc(u, note.id)
      :ok = CanvasCodec.seed_into(doc, board.("2.0"))
      :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, doc)

      assert get!(u, v, "B/empty.canvas").content =~ "2.0"
      assert stored_nodes(u, note.id) == []
    end

    test "the canvas repair sweep puts it in the doc", %{user: u, vault: v, id: id} do
      ServiceConfig.put_override(:canvas_shape_heal, true)

      assert CanvasHeal.heal_swept(u, v.id, id) == :fixed
      assert_received {:canvas_healed, "body_seeded", "sweep"}
      assert stored_nodes(u, id) == ["n1", "n2"]
      assert nodes(CanvasCodec.project(room_doc(u, id))) == ["n1", "n2"]
    end
  end

  # #3136: a device opens the canvas above, sees no board and adds a card.
  describe "opening a canvas whose board only the stored body holds" do
    setup %{user: u, vault: v} do
      heal_switch!(true)
      note = write(u, v, "open.canvas", @json)
      put_state!(u, note.id, CrdtBridge.new_doc())
      on_exit(fn -> CrdtRegistry.terminate_room(note.id) end)
      %{note: note}
    end

    defp open(user, note) do
      {:ok, room} = CrdtRegistry.ensure_started(user.id, note.vault_id, note.id)
      room
    end

    defp shown(room), do: nodes(CanvasCodec.project(SharedDoc.get_doc(room)))

    defp save(user, note, room) do
      doc = SharedDoc.get_doc(room)
      :ok = CrdtCheckpoint.checkpoint(user.id, note.vault_id, note.id, doc)
    end

    defp empty_board(room) do
      SharedDoc.update_doc(room, fn doc ->
        :ok = CanvasCodec.seed_into(doc, ~s({"nodes":[],"edges":[]}))
      end)
    end

    test "adding a card keeps the old board", %{user: u, note: note} do
      room = open(u, note)
      assert shown(room) == ["n1", "n2"]
      assert_received {:canvas_healed, "body_seeded", "bind"}

      SharedDoc.update_doc(room, fn doc ->
        Yex.Map.set(Yex.Doc.get_map(doc, "nodes"), "new", %{"id" => "new", "type" => "text"})
      end)

      save(u, note, room)
      assert Enum.sort(stored_nodes(u, note.id)) == ["n1", "n2", "new"]
    end

    test "the old body goes to version history first", %{user: u, note: note} do
      before = note.content
      _ = open(u, note)

      [rev] =
        Repo.with_tenant!(u.id, fn ->
          Repo.all(from(r in Revision, where: r.note_id == ^note.id and r.origin == "baseline"))
        end)

      assert {:ok, text} = Revisions.decrypt_pending(rev, u)
      assert nodes(text) == nodes(before)
    end

    # The heal's copy does not depend on the history switch.
    test "history off: still copied, then seeded", %{user: u, note: note} do
      history_off!()

      assert shown(open(u, note)) == ["n1", "n2"]

      [rev] =
        Repo.with_tenant!(u.id, fn ->
          Repo.all(from(r in Revision, where: r.note_id == ^note.id and r.origin == "baseline"))
        end)

      assert {:ok, text} = Revisions.decrypt_pending(rev, u)
      assert nodes(text) == ["n1", "n2"]
    end

    # `bind/2` runs no room, so the seed is in the doc and not in the tail:
    # a device got it, the server has not saved it.
    test "an MCP edit before the seed is saved reaches a device that has the seed",
         %{user: u, vault: v, note: note} do
      device = bind(u, note)
      assert nodes(CanvasCodec.project(device)) == ["n1", "n2"]

      edit = &String.replace(&1, "hello", "edited")
      assert {{:ok, _}, _} = Notes.rmw_note(u, v, "open.canvas", edit, actor: "mcp")

      {:ok, state} = Yex.encode_state_as_update(room_doc(u, note.id))
      :ok = Yex.apply_update(device, state)
      assert nodes(CanvasCodec.project(device)) == ["n1", "n2"]
      assert CanvasCodec.project(device) =~ "edited"

      # The device's copy folded back in: the edit still wins.
      :ok = CrdtCheckpoint.checkpoint(u.id, note.vault_id, note.id, device)
      assert get!(u, v, "open.canvas").content =~ "edited"
      assert stored_nodes(u, note.id) == ["n1", "n2"]
    end

    test "a crash after the seed reached a device: the next open seeds the same ops",
         %{user: u, note: note} do
      device = bind(u, note)
      Yex.Map.set(Yex.Doc.get_map(device, "nodes"), "new", %{"id" => "new", "type" => "text"})

      # Nothing was saved: the next room starts from the blank row again.
      assert CrdtBridge.client_count(room_doc(u, note.id)) == 0
      room = open(u, note)
      assert shown(room) == ["n1", "n2"]

      {:ok, update} = Yex.encode_state_as_update(device)
      SharedDoc.update_doc(room, &(:ok = Yex.apply_update(&1, update)))

      doc = SharedDoc.get_doc(room)
      assert Yex.Array.to_list(Yex.Doc.get_array(doc, "nodes_order")) == ["n1", "n2"]
      save(u, note, room)
      assert Enum.sort(stored_nodes(u, note.id)) == ["n1", "n2", "new"]
    end

    test "no snapshot, no seed", %{user: u, note: note} do
      Application.put_env(:engram, :canvas_heal_snapshot, fn _note -> :error end)
      on_exit(fn -> Application.delete_env(:engram, :canvas_heal_snapshot) end)

      assert shown(open(u, note)) == []
      refute_received {:canvas_healed, _, _}
    end

    test "the switch off: the room is left as it was", %{user: u, note: note} do
      heal_switch!(false)

      assert shown(open(u, note)) == []
      refute_received {:canvas_healed, _, _}
    end

    test "emptied after the seed: stays empty when saved and reopened", %{user: u, note: note} do
      room = open(u, note)
      empty_board(room)
      assert shown(room) == []

      # Reopened before any save: the seed and the deletes are in the tail.
      assert nodes(CanvasCodec.project(bind(u, note))) == []

      save(u, note, room)
      assert stored_nodes(u, note.id) == []
      assert nodes(CanvasCodec.project(bind(u, note))) == []
    end

    # A parser keeps the first `nodes`: the seed would hold no card.
    test "a stored board under a second nodes key is not seeded away", %{user: u, note: note} do
      twice = ~s({"nodes":[],"nodes":[{"id":"z"}],"edges":[]})
      {:ok, body} = Crypto.encrypt_note_fields(%{content: twice}, u, note.id)

      Engram.Fixtures.write_note_body!(note.id,
        content_ciphertext: body.content_ciphertext,
        content_nonce: body.content_nonce
      )

      room = open(u, note)
      assert_received {:canvas_healed, "conflict_skipped", "bind"}
      refute_received {:canvas_healed, "body_seeded", _}
      save(u, note, room)

      {:ok, raw} = Repo.with_tenant(u.id, fn -> Engram.Fixtures.raw_note(note.id) end)
      assert {:ok, %{content: ^twice}} = Crypto.decrypt_note_fields_stored(raw, u)
    end

    test "emptied by its user, with an old board left in the stored body: not seeded",
         %{user: u, note: note} do
      doc = CrdtBridge.new_doc()
      :ok = CanvasCodec.seed_into(doc, @json)
      :ok = CanvasCodec.seed_into(doc, ~s({"nodes":[],"edges":[]}))
      put_state!(u, note.id, doc)

      assert nodes(CanvasCodec.project(bind(u, note))) == []
      refute_received {:canvas_healed, _, _}
    end
  end

  # The row still holds the board; only the tail says the user emptied it.
  describe "a board emptied since the last checkpoint" do
    setup %{user: u, vault: v} do
      note = write(u, v, "E/tail.canvas", @json)
      CrdtRegistry.terminate_room(note.id)
      edited!(u, v, note.id, room_doc(u, note.id), ~s({"nodes":[],"edges":[]}))
      %{id: note.id}
    end

    # A device whose copy is `doc` makes the board `json`: its update is a row
    # of the note's tail.
    defp edited!(user, vault, note_id, doc, json) do
      before = Yex.encode_state_vector!(doc)
      :ok = CrdtBridge.ingest_for(doc, json, "E/tail.canvas")
      {:ok, update} = Yex.encode_state_as_update(doc, before)
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, user, note_id)

      Repo.insert!(
        %CrdtUpdateLog{
          note_id: note_id,
          user_id: user.id,
          vault_id: vault.id,
          update_ciphertext: ct,
          update_nonce: nonce,
          inserted_at: DateTime.utc_now()
        },
        skip_tenant_check: true
      )
    end

    test "reads empty", %{user: u, vault: v} do
      assert nodes(get!(u, v, "E/tail.canvas").content) == []
    end

    test "a device's move leaves it empty", %{user: u, vault: v, id: id} do
      assert {:ok, _} = Notes.genesis_crdt_note(u, v, id, "E/moved.canvas")
      assert nodes(get!(u, v, "E/moved.canvas").content) == []
      assert nodes(CanvasCodec.project(room_doc(u, id))) == []
    end

    test "an MCP edit reads it empty and brings no card back", %{user: u, vault: v, id: id} do
      me = self()
      card = ~s({"nodes":[{"id":"n3","type":"text","text":"new","x":0,"y":0}],"edges":[]})

      edit = fn text ->
        send(me, {:read, nodes(text)})
        card
      end

      assert {{:ok, _}, _} = Notes.rmw_note(u, v, "E/tail.canvas", edit, actor: "mcp")
      assert_received {:read, []}
      assert nodes(CanvasCodec.project(room_doc(u, id))) == ["n3"]
    end

    test "a stale device's new card is the only one left", %{user: u, vault: v, id: id} do
      # Its copy is the row's: it never saw the board emptied.
      stale = room_doc(u, id)
      board = Jason.decode!(CanvasCodec.project(stale))
      card = %{"id" => "n3", "type" => "text", "text" => "new", "x" => 0, "y" => 0}
      edited!(u, v, id, stale, Jason.encode!(%{board | "nodes" => board["nodes"] ++ [card]}))
      assert nodes(CanvasCodec.project(stale)) == ["n1", "n2", "n3"]

      assert nodes(get!(u, v, "E/tail.canvas").content) == ["n3"]

      assert {:ok, _} = Notes.genesis_crdt_note(u, v, id, "E/moved.canvas")
      moved = Jason.decode!(get!(u, v, "E/moved.canvas").content)
      assert Enum.map(moved["nodes"], & &1["id"]) == ["n3"]
      assert moved["edges"] == []
      assert nodes(CanvasCodec.project(room_doc(u, id))) == ["n3"]
    end
  end

  test "a board the user emptied is still stored empty", %{user: u, vault: v} do
    ServiceConfig.put_override(:body_from_state, true)
    note = write(u, v, "emptied.canvas", @json)
    doc = room_doc(u, note.id)
    :ok = CrdtBridge.ingest_for(doc, ~s({"nodes":[],"edges":[]}), "emptied.canvas")

    :ok = CrdtCheckpoint.checkpoint(u.id, v.id, note.id, doc)

    {:ok, raw} = Repo.with_tenant(u.id, fn -> Engram.Fixtures.raw_note(note.id) end)
    {:ok, stored} = Crypto.decrypt_note_fields_stored(raw, u)
    assert nodes(stored.content) == []
  end

  defp drain(0), do: flunk("CanvasShape never finished")

  defp drain(n) do
    case CanvasShape.run_pass(batch: 1) do
      :done -> :ok
      {:more, _} -> drain(n - 1)
    end
  end

  test "a rotation that starts after the check refuses the heal", %{user: u, vault: v} do
    ServiceConfig.put_override(:canvas_shape_heal, true)
    bad = bad_shape!(u, v, "bad.canvas")
    before = CrdtBridge.body_of(room_doc(u, bad.id))

    locked? = Engram.RotationRace.lock_after_check(u)
    assert CanvasShape.run_pass(batch: 1) != :done
    assert locked?.()
    refute_received {:canvas_healed, "text_seeded", _}
    assert CrdtBridge.body_of(room_doc(u, bad.id)) == before
  end
end
