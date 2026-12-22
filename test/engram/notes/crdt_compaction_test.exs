defmodule Engram.Notes.CrdtCompactionTest do
  @moduledoc """
  `CrdtCompaction`: a bloated note's doc rebuilt as a new lineage
  generation, and a device of the old lineage bringing its unsynced edits
  over exactly once (the #958 regression: the old checkpoint flatten let an
  old-lineage doc merge into a rebuilt one, which doubled the text).

  async: false: the crash tests arm the global interleave hook.
  """
  use Engram.DataCase, async: false

  alias Engram.{Crypto, Links, Notes, Repo, Vaults}
  alias Engram.Links.{Parser, Rewriter}

  alias Engram.Notes.{
    CrdtBridge,
    CrdtCheckpoint,
    CrdtCompaction,
    CrdtDeliver,
    CrdtGeneration,
    CrdtLineageArchive,
    CrdtPersistence,
    CrdtRegistry,
    CrdtTransport,
    CrdtUpdateLog,
    Note
  }

  @path "bloated.md"
  @body Enum.map_join(1..12, "", &"Line #{&1} of a note that people edit a lot.\n")
  # `generation_floor: 0` pins the generation to `crdt_generation + 1` so
  # these read as 0 -> 1; production floors it with the clock
  # (`CrdtGeneration.next/2`, the restore tests below).
  @opts [min_state_bytes: 1, min_ratio: 1.5, generation_floor: 0]

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "Compaction", Ecto.UUID.generate())

    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => @path, "content" => @body}, actor: "api")

    on_exit(fn -> Application.delete_env(:engram, :checkpoint_interleave_hook) end)
    %{user: user, vault: vault, note: note}
  end

  # The client-id accretion this exists for: every write under a fresh
  # random client id, each adding and removing one character, so the text is
  # unchanged and the state grows by an id, a struct section and a delete set
  # per write. Written straight onto the row, as the writers left it. The
  # writes touch the body only, never the properties.
  defp bloat!(user, note, rounds \\ 300) do
    bloated =
      Enum.reduce(1..rounds, stored_state(user, note.id), fn _, acc ->
        {:ok, doc} = CrdtBridge.doc_from_state(acc)
        body = Yex.Doc.get_text(doc, "content")
        :ok = Yex.Text.insert(body, 0, "x")
        :ok = Yex.Text.delete(body, 0, 1)
        {:ok, next} = Yex.encode_state_as_update(doc)
        next
      end)

    put_state!(user, note.id, bloated)
    bloated
  end

  defp put_state!(user, note_id, state) do
    {:ok, {ct, nonce}} = Crypto.encrypt_crdt_state(state, user, note_id)
    Engram.Fixtures.write_note_body!(note_id, crdt_state_ciphertext: ct, crdt_state_nonce: nonce)
  end

  defp raw(note_id), do: Engram.Fixtures.raw_note!(note_id)

  defp stored_state(user, note_id) do
    {:ok, state} = Crypto.decrypt_crdt_state(raw(note_id), user)
    state
  end

  defp stored_text(user, note_id) do
    {:ok, doc} = CrdtBridge.doc_from_state(stored_state(user, note_id))
    CrdtBridge.project(doc, @path)
  end

  defp served_text(user, vault) do
    {:ok, note} = Notes.get_note(user, vault, @path)
    note.content
  end

  # A device that synced `state` and then edited offline: its whole doc.
  defp device_doc(state, edit) do
    {:ok, doc} = CrdtBridge.doc_from_state(state)
    {:ok, _} = CrdtBridge.merge_plaintext_into_doc(doc, edit, CrdtBridge.merge_opts(@path))
    {:ok, update} = Yex.encode_state_as_update(doc)
    update
  end

  defp occurrences(text, part), do: length(String.split(text, part)) - 1

  @linker "Linker.md"
  @linker_body "See [[Old]] here.\n" <> @body

  # A bloated note linking to [[Old]], and the rename target Old -> Fresh.
  defp linked!(user, vault) do
    {:ok, renamed} =
      Notes.upsert_note(user, vault, %{"path" => "Fresh.md", "content" => "# t"}, actor: "api")

    {:ok, source} =
      Notes.upsert_note(user, vault, %{"path" => @linker, "content" => @linker_body},
        actor: "api"
      )

    :ok = Links.replace_links(user, vault, source.id, Parser.extract(@linker_body))
    bloat!(user, source)
    {:ok, target} = Rewriter.build_target(user, vault, :note, renamed.id, "Old.md")
    %{source: source, target: target}
  end

  defp linked_compacted!(user, vault) do
    %{source: source} = linked = linked!(user, vault)
    assert {:ok, %{generation: 1}} = CrdtCompaction.compact(user, source.id, @opts)
    linked
  end

  defp authoritative_text(user, note_id) do
    {:ok, text} = Notes.authoritative_content(user, raw(note_id))
    text
  end

  defp archives(note_id) do
    Repo.all(from(a in CrdtLineageArchive, where: a.note_id == ^note_id),
      skip_tenant_check: true
    )
  end

  defp fence_events do
    me = self()
    handler = "compaction-fence-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:engram, :crdt, :generation_fence],
        fn _, _, meta, _ -> send(me, {:fence, meta.at}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp tail_rows(note_id) do
    Repo.aggregate(from(l in CrdtUpdateLog, where: l.note_id == ^note_id), :count,
      skip_tenant_check: true
    )
  end

  # A database restored from a backup taken before the compaction: the row's
  # state and generation, and the archive table, as they were.
  defp restore!(user, note, state) do
    put_state!(user, note.id, state)

    Repo.update_all(from(n in Note, where: n.id == ^note.id), [set: [crdt_generation: 0]],
      skip_tenant_check: true
    )

    Repo.delete_all(from(a in CrdtLineageArchive, where: a.note_id == ^note.id),
      skip_tenant_check: true
    )
  end

  # Property values whose saved YAML used to read back as something else, or
  # as nothing (#3140).
  @misread_props %{
    "every" => "  a\n  b\n",
    "first" => "  a\nb\n",
    "colon" => ":,x"
  }

  defp props_note!(user, vault, props) do
    block = Enum.map_join(props, "", fn {k, v} -> "#{k}: #{Jason.encode!(v)}\n" end)
    attrs = %{"path" => @path, "content" => "---\n" <> block <> "---\n" <> @body}
    {:ok, note} = Notes.upsert_note(user, vault, attrs, actor: "api")
    note
  end

  defp stored_props(user, note_id) do
    {:ok, doc} = CrdtBridge.doc_from_state(stored_state(user, note_id))
    {_order, values} = CrdtBridge.frontmatter_of(doc)
    Map.new(values, fn {k, json} -> {k, Jason.decode!(json)} end)
  end

  describe "property text that starts with spaces or a colon (#3140)" do
    for key <- Map.keys(@misread_props) do
      test "a rebuild from the saved text keeps it: #{key}", %{user: user, vault: vault} do
        props = Map.take(@misread_props, [unquote(key)])
        note = props_note!(user, vault, props)
        bloat!(user, note)
        assert stored_props(user, note.id) == props

        assert {:ok, %{generation: 1}} = CrdtCompaction.compact(user, note.id, @opts)
        assert stored_props(user, note.id) == props
      end

      test "a save of the whole text keeps it: #{key}", %{user: user, vault: vault} do
        props = Map.take(@misread_props, [unquote(key)])
        note = props_note!(user, vault, props)
        attrs = %{"path" => @path, "content" => served_text(user, vault) <> "more\n"}

        assert {:ok, _} = Notes.upsert_note(user, vault, attrs, actor: "api")
        assert stored_props(user, note.id) == props
      end
    end
  end

  describe "compact/3" do
    test "(a) a bloated doc compacts to under 1.5x its text, text identical", %{
      user: user,
      note: note
    } do
      bloated = bloat!(user, note)
      assert byte_size(bloated) > 5 * byte_size(@body)

      assert {:ok, %{generation: 1, state_bytes_before: before, state_bytes_after: after_bytes}} =
               CrdtCompaction.compact(user, note.id, @opts)

      assert before == byte_size(bloated)
      assert after_bytes < 1.5 * byte_size(@body)

      row = raw(note.id)
      assert row.crdt_generation == 1
      assert stored_text(user, note.id) == @body
      assert byte_size(stored_state(user, note.id)) == after_bytes

      {:ok, doc} = CrdtBridge.doc_from_state(stored_state(user, note.id))
      assert CrdtBridge.client_count(doc) == 1
      assert CrdtBridge.server_clock(doc, {note.id, 1}) > 0
      assert CrdtBridge.server_clock(doc, note.id) == 0

      assert [%CrdtLineageArchive{generation: 0}] = archives(note.id)
    end

    test "is idempotent: a second run skips while the archive lives", %{user: user, note: note} do
      _ = bloat!(user, note)
      assert {:ok, %{generation: 1}} = CrdtCompaction.compact(user, note.id, @opts)
      assert {:skip, :recently_compacted} = CrdtCompaction.compact(user, note.id, @opts)
      assert raw(note.id).crdt_generation == 1
    end

    test "skips a note that is not over threshold", %{user: user, note: note} do
      assert {:skip, _} = CrdtCompaction.compact(user, note.id)
      assert raw(note.id).crdt_generation == 0
      assert archives(note.id) == []
    end

    test "(e) a crash before the state write leaves the old row, no archive", %{
      user: user,
      note: note
    } do
      bloated = bloat!(user, note)
      arm_crash(:compaction_before_state_write)

      assert {:error, :raised} = CrdtCompaction.compact(user, note.id, @opts)
      assert_old(user, note, bloated)
    end

    test "(e) a crash after the state write leaves the old row, no archive", %{
      user: user,
      note: note
    } do
      bloated = bloat!(user, note)
      arm_crash(:compaction_after_state_write)

      assert {:error, :raised} = CrdtCompaction.compact(user, note.id, @opts)
      assert_old(user, note, bloated)

      # And the next run completes it.
      Application.delete_env(:engram, :checkpoint_interleave_hook)
      assert {:ok, %{generation: 1}} = CrdtCompaction.compact(user, note.id, @opts)
      assert stored_text(user, note.id) == @body
    end
  end

  defp arm_crash(at) do
    Application.put_env(:engram, :checkpoint_interleave_hook, fn
      ^at -> raise "crash at #{at}"
      _ -> :ok
    end)
  end

  defp assert_old(user, note, bloated) do
    row = raw(note.id)
    assert row.crdt_generation == 0
    assert stored_state(user, note.id) == bloated
    assert archives(note.id) == []
  end

  describe "rebase/6 (the #958 regression)" do
    test "(b) an offline edit lands exactly once", %{user: user, vault: vault, note: note} do
      bloated = bloat!(user, note)
      offline = device_doc(bloated, "OFFLINE EDIT\n" <> @body)
      assert {:ok, %{generation: 1}} = CrdtCompaction.compact(user, note.id, @opts)

      # What the fence prevents: the device's doc merged straight into the
      # rebuilt lineage doubles the whole text (#958).
      {:ok, doubled} = CrdtBridge.doc_from_state(stored_state(user, note.id))
      :ok = Yex.apply_update(doubled, offline)
      assert occurrences(CrdtBridge.project(doubled, @path), "Line 7 of") == 2

      # The fence: the old-lineage bytes are refused, nothing applied.
      assert {:error, {:lineage_stale, 1}} =
               CrdtTransport.apply_update(user, vault, note.id, offline, :test)

      assert stored_text(user, note.id) == @body

      # The rebase: the edit once, the text once.
      assert {:ok, %{generation: 1, outcome: :rebased}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, offline)

      text = served_text(user, vault)
      assert occurrences(text, "OFFLINE EDIT") == 1
      assert occurrences(text, "Line 7 of") == 1
      assert text == "OFFLINE EDIT\n" <> @body

      # A retry (a lost reply) carries nothing over twice.
      assert {:ok, %{outcome: :unchanged}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, offline)

      assert served_text(user, vault) == "OFFLINE EDIT\n" <> @body
    end

    # The rebase reads the note by id, then writes it by that path. A rename
    # in between, with another note created at the old path, must not carry
    # this note's offline edit into that other note.
    test "a rebase never writes another note that took the path", %{
      user: user,
      vault: vault,
      note: note
    } do
      bloated = bloat!(user, note)
      offline = device_doc(bloated, "OFFLINE EDIT\n" <> @body)
      assert {:ok, %{generation: 1}} = CrdtCompaction.compact(user, note.id, @opts)

      other = "# Other\n\nA different note.\n"

      Application.put_env(:engram, :checkpoint_interleave_hook, fn
        :rebase_before_write ->
          if Process.put(:raced, true) == nil do
            {:ok, _} = Notes.rename_note(user, vault, @path, "moved.md")

            {:ok, _} =
              Notes.upsert_note(user, vault, %{"path" => @path, "content" => other}, actor: "api")
          end

        _ ->
          :ok
      end)

      assert {:error, _} = CrdtCompaction.rebase(user, vault, note.id, 0, offline)
      assert served_text(user, vault) == other

      # The device's retry reads the note where it is now and lands there once.
      assert {:ok, %{outcome: :rebased}} = CrdtCompaction.rebase(user, vault, note.id, 0, offline)
      assert served_text(user, vault) == other
      {:ok, moved} = Notes.get_note(user, vault, "moved.md")
      assert occurrences(moved.content, "OFFLINE EDIT") == 1
    end

    test "a device with nothing unsynced is unchanged", %{user: user, vault: vault, note: note} do
      bloated = bloat!(user, note)
      assert {:ok, _} = CrdtCompaction.compact(user, note.id, @opts)

      assert {:ok, %{outcome: :unchanged}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, bloated)

      assert served_text(user, vault) == @body
    end

    test "(d) two devices and an MCP write across a compaction", %{
      user: user,
      vault: vault,
      note: note
    } do
      bloated = bloat!(user, note)
      device_a = device_doc(bloated, "A-TOP\n" <> @body)
      device_b = device_doc(bloated, @body <> "B-BOTTOM\n")

      assert {:ok, %{generation: 1}} = CrdtCompaction.compact(user, note.id, @opts)

      # An MCP append on the new lineage, before either device is back.
      assert {{:ok, _}, _} =
               Notes.rmw_note(user, vault, @path, &(&1 <> "MCP-LINE\n"), actor: "mcp")

      assert {:ok, %{outcome: :rebased}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, device_a)

      assert {:ok, %{outcome: :rebased}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, device_b)

      text = served_text(user, vault)

      for part <- ["A-TOP", "B-BOTTOM", "MCP-LINE", "Line 1 of", "Line 12 of"],
          do: assert(occurrences(text, part) == 1, "#{part} in #{inspect(text)}")

      assert String.starts_with?(text, "A-TOP\n")

      # Both retried: nothing doubles.
      assert {:ok, %{outcome: :unchanged}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, device_a)

      assert {:ok, %{outcome: :unchanged}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, device_b)

      assert served_text(user, vault) == text
      assert raw(note.id).crdt_generation == 1
    end

    test "no archive left: lineage_expired, nothing written", %{
      user: user,
      vault: vault,
      note: note
    } do
      bloated = bloat!(user, note)
      assert {:ok, _} = CrdtCompaction.compact(user, note.id, @opts)
      assert 1 = CrdtCompaction.purge_expired(DateTime.add(DateTime.utc_now(), 91, :day))

      assert {:error, {:lineage_expired, 1}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, device_doc(bloated, "X\n" <> @body))

      assert served_text(user, vault) == @body
    end

    test "a new-lineage doc sent as generation 0 is never merged into the archive", %{
      user: user,
      vault: vault,
      note: note
    } do
      _ = bloat!(user, note)
      assert {:ok, _} = CrdtCompaction.compact(user, note.id, @opts)

      # A device that lost its generation record but kept its adopted doc.
      adopted = device_doc(stored_state(user, note.id), "NEW-LINEAGE\n" <> @body)

      assert {:error, {:lineage_current, 1}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, adopted)

      assert served_text(user, vault) == @body
    end

    test "a device on the current generation: lineage_current", %{
      user: user,
      vault: vault,
      note: note
    } do
      assert {:error, {:lineage_current, 0}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, stored_state(user, note.id))
    end
  end

  describe "a database restore (the generation goes down)" do
    test "a compaction after the restore never reissues a generation", %{
      user: user,
      vault: vault,
      note: note
    } do
      bloated = bloat!(user, note)
      opts = Keyword.delete(@opts, :generation_floor)

      assert {:ok, %{generation: first}} =
               CrdtCompaction.compact(user, note.id, [generation_floor: 1_000] ++ opts)

      # A device adopted `first`, then went offline and edited.
      lost = device_doc(stored_state(user, note.id), "LOST\n" <> @body)

      restore!(user, note, bloated)
      assert raw(note.id).crdt_generation == 0

      # Compacted again later: a NEW lineage, so a new number. `+ 1` alone
      # would hand out `first` again, and the device's doc would pass the fence
      # and union into a lineage it never was (#958).
      assert {:ok, %{generation: second}} =
               CrdtCompaction.compact(user, note.id, [generation_floor: 2_000] ++ opts)

      assert second > first
      assert {:error, {:lineage_stale, ^second}} = CrdtGeneration.check(first, second)

      # The restore lost `first`'s archive: the device keeps its text as a
      # conflict copy and adopts; nothing of its lineage is merged.
      assert {:error, {:lineage_expired, ^second}} =
               CrdtCompaction.rebase(user, vault, note.id, first, lost)

      assert served_text(user, vault) == @body
      assert occurrences(stored_text(user, note.id), "Line 1 ") == 1
    end

    test "the default floor is the clock, not the old generation + 1", %{user: user, note: note} do
      _ = bloat!(user, note)
      before = System.os_time(:millisecond)
      opts = Keyword.delete(@opts, :generation_floor)
      assert {:ok, %{generation: gen}} = CrdtCompaction.compact(user, note.id, opts)
      assert gen >= before
      assert raw(note.id).crdt_generation == gen
    end

    test "a doc of the current sparse generation is current, not merged", %{
      user: user,
      vault: vault,
      note: note
    } do
      _ = bloat!(user, note)
      opts = Keyword.delete(@opts, :generation_floor)

      assert {:ok, %{generation: gen}} =
               CrdtCompaction.compact(user, note.id, [generation_floor: 5_000_000] ++ opts)

      adopted = device_doc(stored_state(user, note.id), "NEW-LINEAGE\n" <> @body)

      assert {:error, {:lineage_current, ^gen}} =
               CrdtCompaction.rebase(user, vault, note.id, 0, adopted)

      assert served_text(user, vault) == @body
    end
  end

  describe "writers after a compaction" do
    test "a room's tail append of the old lineage is refused, nothing durable", %{
      user: user,
      vault: vault,
      note: note
    } do
      bloated = bloat!(user, note)
      assert {:ok, %{generation: 1}} = CrdtCompaction.compact(user, note.id, @opts)
      fence_events()

      {:ok, old_doc} = CrdtBridge.doc_from_state(bloated)
      update = device_doc(bloated, "STALE\n" <> @body)
      state = %{user_id: user.id, vault_id: vault.id, note_id: note.id, user: user}
      failures = CrdtPersistence.append_failures()

      # A room bound at generation 0 that outlived the compaction.
      :ok = CrdtGeneration.put_room_generation(0)
      _ = CrdtPersistence.update_v1(state, update, note.id, old_doc)

      assert_received {:fence, :tail_append}
      assert CrdtPersistence.append_failures() == failures + 1
      assert tail_rows(note.id) == 0
      assert served_text(user, vault) == @body

      # The same append from a room of the current generation lands.
      {:ok, new_doc} = CrdtBridge.doc_from_state(stored_state(user, note.id))
      current = device_doc(stored_state(user, note.id), "FRESH\n" <> @body)
      :ok = CrdtGeneration.put_room_generation(1)
      _ = CrdtPersistence.update_v1(state, current, note.id, new_doc)
      refute_received {:fence, :tail_append}
      assert tail_rows(note.id) == 1
    end

    # The link rewriter writes Yjs bytes (a delta of the doc it loaded), not
    # plaintext: its roomless append must be of the row's generation, and a
    # refused append must never be reported as a rewrite.
    test "a roomless link rewrite of a compacted note lands", %{user: user, vault: vault} do
      %{source: source, target: target} = linked_compacted!(user, vault)

      assert {:ok, :rewritten} = Rewriter.rewrite_source_note(user, vault, source.id, target)

      text = authoritative_text(user, source.id)
      assert occurrences(text, "[[Fresh]]") == 1
      assert occurrences(text, "[[Old]]") == 0
      assert occurrences(text, "Line 7 of") == 1
    end

    test "a link rewrite that loaded the old lineage retries on the new one", %{
      user: user,
      vault: vault
    } do
      %{source: source, target: target} = linked!(user, vault)

      # The rewrite authors its delta on the generation-0 doc, then a
      # compaction commits before it persists.
      compact = fn ->
        if raw(source.id).crdt_generation == 0,
          do: {:ok, _} = CrdtCompaction.compact(user, source.id, @opts)
      end

      assert {:ok, :rewritten} =
               Rewriter.rewrite_source_note(user, vault, source.id, target,
                 before_persist: compact
               )

      assert raw(source.id).crdt_generation == 1
      text = authoritative_text(user, source.id)
      assert occurrences(text, "[[Fresh]]") == 1
      assert occurrences(text, "[[Old]]") == 0
      assert occurrences(text, "Line 7 of") == 1
    end

    test "a link rewrite never applies an old-lineage delta to a new room", %{
      user: user,
      vault: vault
    } do
      %{source: source, target: target} = linked!(user, vault)
      on_exit(fn -> CrdtRegistry.terminate_room(source.id) end)

      # Authored on the generation-0 doc; then a compaction commits and a
      # client opens a room of generation 1 before the rewrite persists.
      compact_and_open = fn ->
        if raw(source.id).crdt_generation == 0 do
          {:ok, _} = CrdtCompaction.compact(user, source.id, @opts)
          {:ok, room} = CrdtRegistry.ensure_started(user.id, vault.id, source.id)
          Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), room)
        end
      end

      assert {:ok, :rewritten} =
               Rewriter.rewrite_source_note(user, vault, source.id, target,
                 before_persist: compact_and_open
               )

      room = CrdtRegistry.lookup(source.id)
      text = CrdtBridge.project(Yex.Sync.SharedDoc.get_doc(room), @linker)
      assert occurrences(text, "[[Fresh]]") == 1
      assert occurrences(text, "[[Old]]") == 0
      assert occurrences(text, "Line 7 of") == 1
    end

    # A room of the old lineage that outlives the compaction's commit (it is
    # killed only after it, `CrdtRegistry.terminate_rooms/1`) takes the
    # delta, since its generation is the one the rewrite loaded, then its
    # append is fenced off and it dies. The room's reply comes before that
    # append, so the reply alone is no proof the rewrite is durable.
    test "a link rewrite taken by a room whose append is refused is not reported", %{
      user: user,
      vault: vault
    } do
      %{source: source, target: target} = linked!(user, vault)
      on_exit(fn -> CrdtRegistry.terminate_room(source.id) end)

      {:ok, room} = CrdtRegistry.ensure_started(user.id, vault.id, source.id)
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), room)

      # The compaction's commit, as the room sees it: the row is a newer
      # lineage than the one the room bound and the rewrite loaded.
      bump = fn ->
        if raw(source.id).crdt_generation == 0 do
          Repo.update_all(
            from(n in Note, where: n.id == ^source.id),
            [set: [crdt_generation: 1]],
            skip_tenant_check: true
          )
        end
      end

      result = Rewriter.rewrite_source_note(user, vault, source.id, target, before_persist: bump)

      text = authoritative_text(user, source.id)
      assert {:ok, :rewritten} = result
      assert occurrences(text, "[[Fresh]]") == 1
      assert occurrences(text, "[[Old]]") == 0
      assert occurrences(text, "Line 7 of") == 1
    end

    test "a REST save lands on the new lineage once", %{user: user, vault: vault, note: note} do
      _ = bloat!(user, note)
      assert {:ok, _} = CrdtCompaction.compact(user, note.id, @opts)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => @path, "content" => @body <> "REST\n"},
          actor: "api"
        )

      assert stored_text(user, note.id) == @body <> "REST\n"
      assert raw(note.id).crdt_generation == 1
    end

    test "a checkpoint of an old-lineage doc is refused", %{user: user, vault: vault, note: note} do
      bloated = bloat!(user, note)
      assert {:ok, _} = CrdtCompaction.compact(user, note.id, @opts)
      after_state = stored_state(user, note.id)

      {:ok, old_doc} = CrdtBridge.doc_from_state(device_doc(bloated, "STALE\n" <> @body))

      me = self()
      handler = "compaction-fence-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:engram, :crdt, :generation_fence],
          fn _, _, meta, _ ->
            send(me, {:fence, meta.at})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert :skipped = CrdtCheckpoint.checkpoint_pruning(user.id, vault.id, note.id, old_doc, [])
      assert_received {:fence, :checkpoint}

      assert :skipped =
               CrdtCheckpoint.checkpoint_pruning(user.id, vault.id, note.id, old_doc,
                 generation: 0
               )

      assert_received {:fence, :checkpoint}

      assert stored_state(user, note.id) == after_state
      assert served_text(user, vault) == @body
    end
  end

  describe "compact/3 with an unsynced tail" do
    test "skips while another device's edit is in the tail, nothing written", %{
      user: user,
      vault: vault,
      note: note
    } do
      bloated = bloat!(user, note)
      Engram.Fixtures.opaque_tail_row!(user.id, vault.id, note.id)

      assert {:skip, :tail_pending} = CrdtCompaction.compact(user, note.id, @opts)
      assert_old(user, note, bloated)
      assert tail_rows(note.id) == 1
    end

    # The #1318 corruption shape: a tail row of this note stamped with another
    # vault. It can be neither folded nor pruned, so a rebuild from the stored
    # state alone could drop an edit it holds. Skip, never compact past it.
    test "a tail row of another vault still skips, nothing written", %{user: user, note: note} do
      bloated = bloat!(user, note)
      Engram.Fixtures.opaque_tail_row!(user.id, Ecto.UUID.generate(), note.id)

      assert {:skip, :tail_pending} = CrdtCompaction.compact(user, note.id, @opts)
      assert_old(user, note, bloated)
      assert tail_rows(note.id) == 1
    end
  end

  describe "fan-out of a compacted note" do
    test "a checkpoint fans out the note's generation, which a current device takes", %{
      user: user,
      vault: vault,
      note: note
    } do
      _ = bloat!(user, note)
      assert {:ok, %{generation: 1}} = CrdtCompaction.compact(user, note.id, @opts)
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      edit = device_doc(stored_state(user, note.id), "EDIT\n" <> @body)
      {:ok, doc} = CrdtBridge.doc_from_state(edit)

      assert {:written, _, _} =
               CrdtCheckpoint.checkpoint_pruning(user.id, vault.id, note.id, doc, generation: 1)

      note_id = note.id

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "note_yjs_update_gen",
                       payload: %{"note_id" => ^note_id, "gen" => 1, "b64" => b64}
                     },
                     1_000

      refute_received %Phoenix.Socket.Broadcast{event: "note_yjs_update"}

      # A device of generation 1 neither refuses these bytes nor rebases them.
      assert :ok = CrdtGeneration.check(1, raw(note.id).crdt_generation)

      assert {:error, {:lineage_current, 1}} =
               CrdtCompaction.rebase(user, vault, note.id, 1, Base.decode64!(b64))

      {:ok, fanned} = CrdtBridge.doc_from_state(Base.decode64!(b64))
      assert CrdtBridge.project(fanned, @path) == "EDIT\n" <> @body
    end

    # A state with no generation must never go out as generation 0: a plugin
    # that predates generations would apply a compacted note's bytes to its
    # old-lineage doc and double its copy.
    test "a fan-out state without its generation is refused, nothing sent", %{
      user: user,
      vault: vault,
      note: note
    } do
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      no_gen = List.to_tuple([stored_state(user, note.id), nil, 1])

      assert_raise FunctionClauseError, fn ->
        CrdtDeliver.fanout_state(user.id, vault.id, note.id, no_gen)
      end

      refute_receive %Phoenix.Socket.Broadcast{event: "note_yjs_update"}, 100
      refute_received %Phoenix.Socket.Broadcast{event: "note_yjs_update_gen"}
    end
  end
end
