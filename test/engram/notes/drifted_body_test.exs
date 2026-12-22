defmodule Engram.Notes.DriftedBodyTest do
  @moduledoc """
  A save replaces the stored body with the CRDT copy's text. What only the
  stored body held before that save must be in version history first
  (`Engram.Notes.DriftedBody`). Prod's settings: history recording, the
  derived read and the canvas heal are all off.
  """
  use Engram.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Engram.{Crypto, Notes, Repo, ServiceConfig}

  alias Engram.Notes.{
    CanvasCodec,
    CrdtBridge,
    CrdtCheckpoint,
    CrdtCheckpointTimer,
    CrdtRegistry,
    CrdtUpdateLog,
    DriftedBody,
    Revision,
    Revisions
  }

  alias Engram.Workers.FinalizeRevision
  alias Yex.Sync.SharedDoc

  @text "---\nkept: 1\n---\nhello\n"
  @drifted "---\nkept: 1\nlost: SECRET\n---\nhello\n"
  @card ~s({"id":"old","type":"text","text":"hello"})
  @board ~s({"nodes":[#{@card}],"edges":[]})
  @event [:engram, :notes, :drifted_body]

  setup do
    prev = Application.fetch_env(:engram, :history_recording)
    Application.put_env(:engram, :history_recording, false)

    on_exit(fn ->
      Application.delete_env(:engram, :drifted_body_copy_fun)

      case prev do
        {:ok, v} -> Application.put_env(:engram, :history_recording, v)
        :error -> Application.delete_env(:engram, :history_recording)
      end
    end)

    ServiceConfig.put_override(:body_from_state, false)
    ServiceConfig.put_override(:canvas_shape_heal, false)
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Drift", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp raw(user, id) do
    {:ok, raw} = Repo.with_tenant(user.id, fn -> Engram.Fixtures.raw_note(id) end)
    raw
  end

  defp stored(user, id) do
    {:ok, note} = Crypto.decrypt_note_fields_stored(raw(user, id), user)
    note.content || ""
  end

  defp doc(user, id) do
    {:ok, state} = Crypto.decrypt_crdt_state(raw(user, id), user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    doc
  end

  # The stored body alone, with its hash, as an old release left it.
  defp drift!(user, id, text) do
    {:ok, enc} = Crypto.encrypt_note_fields(%{content: text}, user, id)
    {:ok, key} = Crypto.dek_content_hash_key(user)

    Engram.Fixtures.write_note_body!(id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )

    {1, _} =
      Repo.update_all(
        from(n in Notes.Note, where: n.id == ^id),
        [set: [content_hash: Crypto.hmac_content_hash(key, text)]],
        skip_tenant_check: true
      )

    :ok
  end

  defp make(user, vault, path, shown, body) do
    {:ok, n} = Notes.upsert_note(user, vault, %{"path" => path, "content" => shown}, actor: "api")
    CrdtRegistry.terminate_room(n.id)
    if body, do: drift!(user, n.id, body)
    n.id
  end

  defp revisions(user, id) do
    {:ok, revs} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(from(r in Revision, where: r.note_id == ^id, order_by: r.inserted_at))
      end)

    revs
  end

  defp copies(user, id) do
    for rev <- revisions(user, id), do: elem(Revisions.decrypt_pending(rev, user), 1)
  end

  defp save(user, vault, id, edit) do
    doc = doc(user, id)
    edit.(doc)
    CrdtCheckpoint.checkpoint(user.id, vault.id, id, doc)
  end

  defp type(doc), do: Yex.Text.insert(Yex.Doc.get_text(doc, "content"), 0, "typed ")

  defp add_card(doc),
    do: Yex.Map.set(Yex.Doc.get_map(doc, "nodes"), "new", %{"id" => "new", "type" => "text"})

  defp blank_with(id), do: ~s({"nodes":[{"id":"#{id}","type":"text"}],"edges":[]})

  defp rmw(user, vault, path, edit),
    do: Notes.rmw_note(user, vault, path, edit, actor: "mcp")

  describe "one copy, before the save that would drop it:" do
    test "a property only in the stored body, on an editor save", %{user: u, vault: v} do
      id = make(u, v, "a.md", @text, @drifted)
      save(u, v, id, &type/1)

      refute stored(u, id) =~ "SECRET"
      assert copies(u, id) == [@drifted]
      assert [%Revision{origin: "drift", closed_at: %DateTime{}}] = revisions(u, id)

      # The two copies agree now: no later save copies again.
      save(u, v, id, &type/1)
      assert copies(u, id) == [@drifted]
    end

    test "a card added on a device that shows an empty board", %{user: u, vault: v} do
      for {name, shown} <- [
            blank: ~s({"nodes":[],"edges":[]}),
            keys: ~s({"metadata":{"v":1},"nodes":[],"edges":[]})
          ] do
        id = make(u, v, "#{name}.canvas", shown, @board)
        save(u, v, id, &add_card/1)

        assert stored(u, id) =~ ~s("new")
        assert copies(u, id) == [@board], "#{name}"
      end
    end

    test "a board beside top-level keys in the old text", %{user: u, vault: v} do
      id = make(u, v, "old.canvas", ~s({"nodes":[],"edges":[]}), nil)
      {:ok, %{state: state}} = CrdtBridge.merge_plaintext(nil, ~s({"metadata":{"v":1}}))
      {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, u, id)
      Engram.Fixtures.write_note_body!(id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
      drift!(u, id, @board)

      save(u, v, id, &add_card/1)
      assert copies(u, id) == [@board]
    end

    test "an MCP edit, whatever text it read", %{user: u, vault: v} do
      id = make(u, v, "m.md", @text, @drifted)
      assert {{:ok, _}, _} = rmw(u, v, "m.md", fn _read -> "replaced\n" end)

      refute stored(u, id) =~ "SECRET"
      assert copies(u, id) == [@drifted]
    end

    # The edit reads state plus tail. Pending edits must not hide the drift.
    test "an MCP edit over pending device edits", %{user: u, vault: v} do
      for {name, body, expected} <- [{"p.md", @drifted, [@drifted]}, {"q.md", nil, []}] do
        id = make(u, v, name, @text, body)
        doc = doc(u, id)
        {:ok, before} = Yex.encode_state_vector(doc)
        type(doc)
        {:ok, update} = Yex.encode_state_as_update(doc, before)
        {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(update, u, id)

        {:ok, _} =
          Repo.with_tenant(u.id, fn ->
            Repo.insert!(%CrdtUpdateLog{
              note_id: id,
              user_id: u.id,
              vault_id: v.id,
              update_ciphertext: ct,
              update_nonce: nonce,
              inserted_at: DateTime.utc_now()
            })
          end)

        assert {{:ok, _}, _} = rmw(u, v, name, fn read -> read <> "more\n" end)
        assert stored(u, id) =~ "typed"
        assert copies(u, id) == expected, name
      end
    end

    test "a full write and an id-keyed move with new text", %{user: u, vault: v} do
      id = make(u, v, "w.md", @text, @drifted)
      {:ok, _} = Notes.upsert_note(u, v, %{"path" => "w.md", "content" => "new\n"}, actor: "api")
      assert copies(u, id) == [@drifted]

      # A plugin's rename: the old path is deleted, the id comes back at another.
      id = make(u, v, "x.md", @text, @drifted)
      :ok = Notes.delete_note(u, v, "x.md")
      moved = %{"id" => id, "path" => "y.md", "content" => "new\n"}
      {:ok, _} = Notes.upsert_note(u, v, moved, actor: "api")
      assert copies(u, id) == [@drifted]
    end

    # Prod's shape: no stored path, so `.canvas` is known only when derived.
    test "a note with no stored path, text and canvas", %{user: u, vault: v} do
      :ok = Engram.KeylessNotes.install_shape!()
      blank = ~s({"nodes":[],"edges":[]})
      keys = ~s({"metadata":{"v":1},"nodes":[],"edges":[]})

      for {name, shown, body, edit} <- [
            {"a.md", @text, @drifted, &type/1},
            {"b.canvas", blank, @board, &add_card/1},
            {"k.canvas", keys, @board, &add_card/1}
          ],
          writer <- [:device, :mcp] do
        path = "#{writer}/#{name}"
        id = make(u, v, path, shown, body)
        :ok = Engram.KeylessNotes.keyless!(id)
        assert %{path_ciphertext: nil, path_hmac: nil} = raw(u, id)

        if writer == :device,
          do: save(u, v, id, edit),
          else:
            assert(
              {{:ok, _}, _} =
                rmw(u, v, path, fn _ -> if(shown == @text, do: "n\n", else: blank_with("new")) end)
            )

        assert copies(u, id) == [body], path
      end

      clean = make(u, v, "clean.canvas", @board, nil)
      :ok = Engram.KeylessNotes.keyless!(clean)
      save(u, v, clean, &add_card/1)
      assert revisions(u, clean) == []
    end

    test "a move by id of a note with no stored path", %{user: u, vault: v} do
      :ok = Engram.KeylessNotes.install_shape!()
      blank = ~s({"nodes":[],"edges":[]})

      for {ext, shown, body, new} <- [
            {"md", @text, @drifted, "new\n"},
            {"canvas", blank, @board, blank_with("new")}
          ] do
        id = make(u, v, "from.#{ext}", shown, body)
        :ok = Engram.KeylessNotes.keyless!(id)
        :ok = Notes.delete_note(u, v, "from.#{ext}")
        moved = %{"id" => id, "path" => "to.#{ext}", "content" => new}
        {:ok, _} = Notes.upsert_note(u, v, moved, actor: "api")
        assert copies(u, id) == [body], ext
      end
    end

    test "a note whose path cannot be derived is not taken for clean", %{user: u, vault: v} do
      id = make(u, v, "n.md", @text, @drifted)
      {:ok, state} = Crypto.decrypt_crdt_state(raw(u, id), u)
      {:ok, key} = Crypto.dek_content_hash_key(u)
      assert {:keep, _, _} = DriftedBody.check(%{raw(u, id) | path: nil}, state, u, key)
    end

    # `ReencodeEnvelopes` gives the body a new nonce and moves nothing the
    # save's fence compares, so the save still replaces it.
    test "a body re-encoded after the save read its row", %{user: u, vault: v} do
      id = make(u, v, "r.md", @text, @drifted)
      read = raw(u, id)
      {:ok, state} = Crypto.decrypt_crdt_state(read, u)
      {:ok, key} = Crypto.dek_content_hash_key(u)
      drift!(u, id, @drifted)
      now = raw(u, id)
      assert now.content_nonce != read.content_nonce
      assert {now.seq, now.crdt_state_nonce} == {read.seq, read.crdt_state_nonce}

      read = %{read | path: "r.md"}
      assert {:keep, kept, _} = DriftedBody.check(read, state, u, key)
      assert kept.content_nonce == now.content_nonce

      # A save that committed in between moved the fence: nothing to keep.
      assert DriftedBody.check(%{read | seq: read.seq - 1}, state, u, key) == :clean
    end

    test "a stored body nobody can decrypt is kept and blocks nothing", %{user: u, vault: v} do
      id = make(u, v, "u.md", @text, @drifted)
      junk = :crypto.strong_rand_bytes(64)
      Engram.Fixtures.write_note_body!(id, content_ciphertext: junk)
      save(u, v, id, &type/1)

      assert stored(u, id) =~ "typed"
      assert [%Revision{pending_ciphertext: ^junk}] = revisions(u, id)
    end
  end

  describe "no copy:" do
    test "a property the user deleted", %{user: u, vault: v} do
      id = make(u, v, "d.md", @drifted, nil)

      save(u, v, id, fn doc ->
        {:ok, _} =
          CrdtBridge.merge_plaintext_into_doc(doc, @text, CrdtBridge.merge_opts("d.md", id))
      end)

      assert stored(u, id) == @text
      assert {{:ok, _}, _} = rmw(u, v, "d.md", fn _ -> "hello\n" end)
      assert revisions(u, id) == []
    end

    test "an empty stored body, line endings, a moved note", %{user: u, vault: v} do
      empty = make(u, v, "e.canvas", @board, "")
      save(u, v, empty, &add_card/1)
      assert stored(u, empty) =~ "old"

      crlf = make(u, v, "c.md", @text, String.replace(@text, "\n", "\r\n"))
      save(u, v, crlf, &type/1)
      assert stored(u, crlf) =~ "typed"

      for id <- [empty, crlf], do: assert(revisions(u, id) == [])
    end

    # On, a read shows the CRDT copy's text; a rename must not write that back.
    test "a rename and a folder rename leave the stored body alone", %{user: u, vault: v} do
      for on? <- [false, true] do
        ServiceConfig.put_override(:body_from_state, on?)
        dir = "F#{on?}"
        id = make(u, v, "#{dir}/a.md", @text, @drifted)
        {:ok, _} = Notes.rename_folder(u, v, dir, "G#{dir}")
        assert stored(u, id) == @drifted, "folder #{dir}"
        {:ok, _} = Notes.rename_note(u, v, "G#{dir}/a.md", "G#{dir}/b.md")

        assert stored(u, id) == @drifted, "note #{dir}"
        assert revisions(u, id) == []
        # The next save still finds it.
        save(u, v, id, &type/1)
        assert copies(u, id) == [@drifted], dir
      end
    end

    test "with the kill switch off", %{user: u, vault: v} do
      ServiceConfig.put_override(:drifted_body_copy, false)
      id = make(u, v, "k.md", @text, @drifted)
      save(u, v, id, &type/1)
      assert revisions(u, id) == []

      # Off covers the row nobody could judge, too.
      assert DriftedBody.unjudged(raw(u, id)) == :clean
      ServiceConfig.put_override(:drifted_body_copy, true)
      assert {:keep, _, _} = DriftedBody.unjudged(raw(u, id))
    end
  end

  describe "a copy that fails" do
    setup do
      pid = self()
      handler = {__MODULE__, make_ref()}
      forward = fn _event, _counts, meta, _config -> send(pid, {:drifted, meta}) end
      :ok = :telemetry.attach(handler, @event, forward, nil)
      on_exit(fn -> :telemetry.detach(handler) end)
      Application.put_env(:engram, :drifted_body_copy_fun, fn _note, _hash -> :failed end)
    end

    test "blocks the checkpoint, which keeps its tail and works later", %{user: u, vault: v} do
      id = make(u, v, "f.md", @text, @drifted)

      {:ok, _} =
        Repo.with_tenant(u.id, fn ->
          Repo.insert!(%CrdtUpdateLog{
            note_id: id,
            user_id: u.id,
            vault_id: v.id,
            update_ciphertext: "x",
            update_nonce: "x",
            inserted_at: DateTime.utc_now()
          })
        end)

      log = capture_log(fn -> save(u, v, id, &type/1) end)
      assert log =~ "crdt checkpoint aborted"
      refute log =~ "SECRET"
      assert stored(u, id) == @drifted
      assert_received {:drifted, %{result: "failed", kind: :text}}

      tail = from(l in CrdtUpdateLog, where: l.note_id == ^id)
      assert Repo.aggregate(tail, :count, skip_tenant_check: true) == 1

      Application.delete_env(:engram, :drifted_body_copy_fun)
      save(u, v, id, &type/1)
      assert copies(u, id) == [@drifted]
      assert_received {:drifted, %{result: "kept"}}
    end

    test "is retried by the room's timer, a few times and no more", %{user: u, vault: v} do
      cfg = Application.get_env(:engram, CrdtCheckpointTimer)
      # Only the tick below and its own retries may run.
      quiet = [eager_ms: 20, settle_ms: 60_000, ceiling_ms: 60_000]

      Application.put_env(:engram, CrdtCheckpointTimer, quiet)

      on_exit(fn ->
        if cfg,
          do: Application.put_env(:engram, CrdtCheckpointTimer, cfg),
          else: Application.delete_env(:engram, CrdtCheckpointTimer)
      end)

      id = make(u, v, "t.md", @text, @drifted)
      {:ok, room} = CrdtRegistry.ensure_started(u.id, v.id, id)
      on_exit(fn -> CrdtRegistry.terminate_room(id) end)
      timer = timer(room)

      capture_log(fn ->
        send(timer, :tick)
        for _ <- 1..4, do: assert_receive({:drifted, %{result: "failed"}}, 2_000)
        refute_receive {:drifted, _}, 300
      end)

      # A blip: the first try fails, the retry lands with no new edit.
      tries = :counters.new(1, [])

      Application.put_env(:engram, :drifted_body_copy_fun, fn note, hash ->
        :counters.add(tries, 1, 1)
        if :counters.get(tries, 1) == 1, do: :failed, else: Revisions.keep_drifted(note, hash)
      end)

      capture_log(fn ->
        SharedDoc.update_doc(room, &type/1)
        send(timer, :tick)
        assert eventually(fn -> stored(u, id) =~ "typed" end)
      end)

      assert copies(u, id) == [@drifted]
    end

    test "blocks a REST, an MCP and a move write", %{user: u, vault: v} do
      id = make(u, v, "g.md", @text, @drifted)
      attrs = %{"path" => "g.md", "content" => "new\n"}
      not_kept = {:error, :drifted_body_not_kept}

      assert Notes.upsert_note(u, v, attrs, actor: "api") == not_kept
      assert {^not_kept, _} = rmw(u, v, "g.md", fn _ -> "new\n" end)

      assert stored(u, id) == @drifted

      :ok = Notes.delete_note(u, v, "g.md")
      moved = Map.merge(attrs, %{"id" => id, "path" => "h.md"})
      assert Notes.upsert_note(u, v, moved, actor: "api") == not_kept
      assert stored(u, id) == @drifted
    end
  end

  test "a room asks once: at bind when clean, else at its first checkpoint",
       %{user: u, vault: v} do
    pid = self()
    handler = {__MODULE__, make_ref()}

    count = fn _event, _counts, meta, _config ->
      if meta.nif == :crdt_text, do: send(pid, :derived)
    end

    :ok = :telemetry.attach(handler, [:engram, :nif, :call, :stop], count, nil)
    on_exit(fn -> :telemetry.detach(handler) end)

    for {name, body, checks} <- [{"clean", nil, 0}, {"drifted", @drifted, 1}] do
      id = make(u, v, "#{name}.md", @text, body)
      {:ok, room} = CrdtRegistry.ensure_started(u.id, v.id, id)
      on_exit(fn -> CrdtRegistry.terminate_room(id) end)
      assert flush(0) >= 0

      for i <- 1..3 do
        SharedDoc.update_doc(room, &Yex.Text.insert(Yex.Doc.get_text(&1, "content"), 0, "#{i} "))
        send(timer(room), :tick)
        assert eventually(fn -> stored(u, id) =~ "#{i} " end)
      end

      # The room hears of a checkpoint after it is stored.
      assert flush(0) == checks, name
      assert length(revisions(u, id)) == checks
    end
  end

  # A `.txt` room's checkpoint stores no text, so it says nothing about the
  # body the note is judged by once it is a `.md`.
  test "a room asks again when its note becomes another kind of file", %{user: u, vault: v} do
    id = make(u, v, "s.txt", @text, @drifted)
    {:ok, room} = CrdtRegistry.ensure_started(u.id, v.id, id)
    on_exit(fn -> CrdtRegistry.terminate_room(id) end)
    before = raw(u, id).crdt_state_nonce
    SharedDoc.update_doc(room, &type/1)
    send(timer(room), :tick)
    assert eventually(fn -> raw(u, id).crdt_state_nonce != before end)
    assert stored(u, id) == @drifted

    {:ok, _} = Notes.rename_note(u, v, "s.txt", "s.md")
    SharedDoc.update_doc(room, &type/1)
    send(timer(room), :tick)
    assert eventually(fn -> stored(u, id) =~ "typed typed" end)
    assert copies(u, id) == [@drifted]
  end

  defp timer(room) do
    parent = self()
    SharedDoc.update_doc(room, fn _ -> send(parent, {:timer, Process.get(:crdt_timer_pid)}) end)
    assert_receive {:timer, pid} when is_pid(pid)
    pid
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp flush(n) do
    receive do
      :derived -> flush(n + 1)
    after
      0 -> n
    end
  end

  test "the copy survives its move to storage", %{user: u, vault: v} do
    id = make(u, v, "s.md", @text, @drifted)
    save(u, v, id, &type/1)
    [rev] = revisions(u, id)
    assert :ok = FinalizeRevision.finalize_one(rev.id, u)

    [rev] = revisions(u, id)
    assert %Revision{pending_ciphertext: nil, origin: "drift"} = rev
    {:ok, blob} = Engram.Storage.adapter().get(rev.storage_key)
    {:ok, dek} = Crypto.get_dek(u)
    aad = Crypto.aad_for_row(:note_revisions, :content, rev.id)
    assert {:ok, @drifted} = Crypto.Envelope.decrypt(blob, rev.blob_nonce, dek, aad)

    # Still counted as kept: the same body is not copied again.
    drift!(u, id, @drifted)
    save(u, v, id, &type/1)
    assert length(revisions(u, id)) == 1
  end

  # The database refuses the row: the savepoint keeps the save's transaction
  # usable, and the refusal reaches the caller.
  test "an insert the database refuses blocks the save, not the note", %{user: u, vault: v} do
    id = make(u, v, "i.md", @text, @drifted)

    Repo.query!(
      "ALTER TABLE note_revisions ADD CONSTRAINT no_drift CHECK (origin <> 'drift') NOT VALID"
    )

    log =
      capture_log(fn ->
        save(u, v, id, &type/1)
        write = fn _ -> "new\n" end
        assert {{:error, :drifted_body_not_kept}, _} = rmw(u, v, "i.md", write)
      end)

    assert log =~ "history keep_drifted failed"
    refute log =~ "SECRET"
    assert stored(u, id) == @drifted
    assert revisions(u, id) == []

    Repo.query!("ALTER TABLE note_revisions DROP CONSTRAINT no_drift")
    save(u, v, id, &type/1)
    assert copies(u, id) == [@drifted]
  end

  test "a note at its maximum of copies saves without another", %{user: u, vault: v} do
    id = make(u, v, "full.md", @text, @drifted)
    max = Revisions.max_drift_copies()

    {:ok, _} =
      Repo.with_tenant(u.id, fn ->
        for i <- 1..(max - 1), do: :kept = Revisions.keep_drifted(raw(u, id), "other-#{i}")
      end)

    # The last free place is used, then the same body needs none.
    save(u, v, id, &type/1)
    assert length(revisions(u, id)) == max
    drift!(u, id, @drifted)
    refute capture_log(fn -> save(u, v, id, &type/1) end) =~ "copies full"

    drift!(u, id, @drifted <> "SECRET 2\n")
    log = capture_log(fn -> save(u, v, id, &type/1) end)
    assert [line] = for(l <- String.split(log, "\n"), l =~ "history drift copies full", do: l)
    refute line =~ id
    refute log =~ "SECRET"
    refute stored(u, id) =~ "SECRET 2"
    assert length(revisions(u, id)) == max

    # Another note of the user is not affected.
    other = make(u, v, "free.md", @text, @drifted)
    save(u, v, other, &type/1)
    assert copies(u, other) == [@drifted]
  end

  test "a version that already holds the body becomes the copy", %{user: u, vault: v} do
    id = make(u, v, "h.md", @text, @drifted)
    save(u, v, id, &type/1)
    [rev] = revisions(u, id)
    {:ok, key} = Crypto.dek_content_hash_key(u)
    assert rev.content_hash == Crypto.hmac_content_hash(key, @drifted)
    as_edit = from(r in Revision, where: r.id == ^rev.id)
    {1, _} = Repo.update_all(as_edit, [set: [origin: "edit"]], skip_tenant_check: true)

    drift!(u, id, @drifted)
    save(u, v, id, &type/1)
    assert [%Revision{origin: "drift"}] = revisions(u, id)
    assert copies(u, id) == [@drifted]
  end

  test "a canvas doc that holds the board makes no copy", %{user: u, vault: v} do
    id = make(u, v, "ok.canvas", @board, nil)
    save(u, v, id, &add_card/1)
    assert %{"old" => _, "new" => _} = Map.new(nodes(stored(u, id)), &{&1, true})
    assert revisions(u, id) == []
    assert CanvasCodec.project(doc(u, id)) == stored(u, id)
  end

  defp nodes(json), do: json |> Jason.decode!() |> Map.fetch!("nodes") |> Enum.map(& &1["id"])
end
