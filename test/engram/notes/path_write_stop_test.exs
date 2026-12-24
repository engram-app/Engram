defmodule Engram.Notes.PathWriteStopTest do
  # Release N stops writing `notes.path_*`: every live note write that sets a
  # path leaves the row keyless (no stored path, the name stamp anchored on
  # the name's own nonce), found and shown by its folder row and name
  # (release M's readers, N's rollback target). Tombstones keep their path.
  use Engram.DataCase, async: false

  # Tagged: rows written keyed, or the gate closed. After the drop (prod) no
  # live write stores a path whatever the gate says.
  setup {Engram.Fixtures, :shape_by_tag}

  alias Engram.{Crypto, Fixtures, KeylessNotes, Notes, ServiceConfig, Vaults}
  alias Engram.Crypto.NameKeys
  alias Engram.Notes.PathWrites

  setup do
    :ok = KeylessNotes.install_shape!()
    :ok = Fixtures.name_live_index!()
    :ok = ServiceConfig.put_override(:path_write_gate, true)
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Vaults.register_vault(user, "N", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp put(user, vault, path, content \\ "# T\n\nbody") do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    note
  end

  defp keyless!(id) do
    n = Fixtures.raw_note!(id)

    assert {n.path_ciphertext, n.path_nonce, n.path_hmac, n.link_keys_stamp} ==
             {nil, nil, nil, nil}

    assert n.name_stamp == NameKeys.stamp(n.name_nonce)
    assert is_binary(n.folder_ref_id)
    n
  end

  defp keyed!(user, id, path) do
    {:ok, fk} = Crypto.dek_filter_key(user)
    n = Fixtures.raw_note!(id)
    assert n.path_hmac == Crypto.hmac_field(fk, path)
    assert is_binary(n.path_ciphertext)
    n
  end

  defp shown!(user, vault, path, id) do
    assert {:ok, %{id: ^id, path: ^path}} = Notes.get_note(user, vault, path)
  end

  defp tombstone_at!(user, vault, path) do
    {:ok, fk} = Crypto.dek_filter_key(user)
    hmac = Crypto.hmac_field(fk, path)

    assert Repo.exists?(
             from(n in Engram.Notes.Note,
               where:
                 n.vault_id == ^vault.id and n.path_hmac == ^hmac and not is_nil(n.deleted_at)
             ),
             skip_tenant_check: true
           )
  end

  test "a create writes a keyless row, found and shown at its path", %{user: u, vault: v} do
    note = put(u, v, "A/B/x.md")
    keyless!(note.id)
    shown!(u, v, "A/B/x.md", note.id)
  end

  test "a root create names the root folder row", %{user: u, vault: v} do
    note = put(u, v, "r.md")
    assert keyless!(note.id).folder_ref_id == v.id
    shown!(u, v, "r.md", note.id)
  end

  test "a content update of a keyless row writes no path or name column", %{user: u, vault: v} do
    note = put(u, v, "A/x.md")
    before = keyless!(note.id)
    put(u, v, "A/x.md", "# T\n\nedited")
    after_ = keyless!(note.id)
    assert after_.name_nonce == before.name_nonce
    assert {:ok, %{content: "# T\n\nedited"}} = Notes.get_note(u, v, "A/x.md")
  end

  @tag :mid_upgrade_shape
  test "a content update of a keyed row keeps it keyed", %{user: u, vault: v} do
    ServiceConfig.put_override(:path_write_gate, false)
    note = put(u, v, "A/k.md")
    keyed!(u, note.id, "A/k.md")
    ServiceConfig.put_override(:path_write_gate, true)
    put(u, v, "A/k.md", "# T\n\nedited")
    keyed!(u, note.id, "A/k.md")
    shown!(u, v, "A/k.md", note.id)
  end

  @tag :mid_upgrade_shape
  test "a rename writes the live row keyless and a keyed tombstone", %{user: u, vault: v} do
    ServiceConfig.put_override(:path_write_gate, false)
    note = put(u, v, "A/old.md")
    ServiceConfig.put_override(:path_write_gate, true)

    assert {:ok, _} = Notes.rename_note(u, v, "A/old.md", "B/new.md")
    keyless!(note.id)
    shown!(u, v, "B/new.md", note.id)
    tombstone_at!(u, v, "A/old.md")
    assert {:error, :not_found} = Notes.get_note(u, v, "A/old.md")
  end

  test "a keyless row renames again", %{user: u, vault: v} do
    note = put(u, v, "A/one.md")
    assert {:ok, _} = Notes.rename_note(u, v, "A/one.md", "A/two.md")
    keyless!(note.id)
    shown!(u, v, "A/two.md", note.id)
    tombstone_at!(u, v, "A/one.md")
  end

  test "a CRDT create writes a keyless row", %{user: u, vault: v} do
    id = Ecto.UUID.generate()
    assert {:ok, _} = Notes.genesis_crdt_note(u, v, id, "C/g.md")
    keyless!(id)
    shown!(u, v, "C/g.md", id)
  end

  test "a restore writes the restored row keyless", %{user: u, vault: v} do
    ServiceConfig.put_override(:path_write_gate, false)
    note = put(u, v, "D/r.md")
    op = Ecto.UUID.generate()
    assert {:ok, %{notes: 1}} = Engram.Folders.delete(u, v, "D", recursive: true, op_id: op)
    ServiceConfig.put_override(:path_write_gate, true)

    {:ok, plan} = Notes.plan_restore(u, v, op, DateTime.add(DateTime.utc_now(), -1, :day))
    assert {:ok, %{restored: [%{id: id}]}} = Notes.restore_notes(u, v, op, plan.notes)
    assert id == note.id
    keyless!(note.id)
    shown!(u, v, "D/r.md", note.id)
  end

  test "a cascaded folder rename writes keyless rows and keyed tombstones", %{user: u, vault: v} do
    note = put(u, v, "F/a.md")
    assert {:ok, _} = Notes.rename_folder(u, v, "F", "H")
    keyless!(note.id)
    shown!(u, v, "H/a.md", note.id)
    tombstone_at!(u, v, "F/a.md")
  end

  test "a second create at a keyless note's path updates it, never a duplicate",
       %{user: u, vault: v} do
    note = put(u, v, "E/d.md")
    again = put(u, v, "E/d.md", "# T\n\nsecond")
    assert again.id == note.id

    assert [_] =
             Repo.all(
               from(n in Engram.Notes.Note,
                 where: n.vault_id == ^v.id and n.kind == "note" and is_nil(n.deleted_at)
               ),
               skip_tenant_check: true
             )
  end

  @tag :mid_upgrade_shape
  test "the gate closed writes the path again", %{user: u, vault: v} do
    ServiceConfig.put_override(:path_write_gate, false)
    note = put(u, v, "G/p.md")
    keyed!(u, note.id, "G/p.md")

    assert Fixtures.raw_note!(note.id).name_stamp ==
             NameKeys.stamp(Fixtures.raw_note!(note.id).path_nonce)
  end

  # Release Q1: the seed is told apart by its root name key
  # (`WelcomeNote.real_note/1`), so it is written keyless like every note.
  test "the welcome seed stores no path, and is still not a real note", %{user: u, vault: v} do
    assert :ok = Vaults.WelcomeNote.seed(u, v)
    assert {:ok, %{id: id}} = Notes.get_note(u, v, Vaults.WelcomeNote.path())
    assert keyless!(id).folder_ref_id == v.id

    assert %{notes: 1, populated: false} = Vaults.content_counts(u, v.id)
    put(u, v, "real.md")
    Engram.Cache.clear_local(:note_counts)
    assert %{notes: 2, populated: true} = Vaults.content_counts(u, v.id)
  end

  @tag :mid_upgrade_shape
  test "a seed written keyed by an earlier release is still not a real note",
       %{user: u, vault: v} do
    ServiceConfig.put_override(:path_write_gate, false)
    assert :ok = Vaults.WelcomeNote.seed(u, v)
    ServiceConfig.put_override(:path_write_gate, true)
    {:ok, %{id: id}} = Notes.get_note(u, v, Vaults.WelcomeNote.path())
    keyed!(u, id, Vaults.WelcomeNote.path())

    assert %{notes: 1, populated: false} = Vaults.content_counts(u, v.id)
  end

  # The seed's slot is case-sensitive (`notes_name_live`): a root case
  # variant is a different file on Linux and Android, so it is a real note.
  test "a root case variant of the seed's name is a real note", %{user: u, vault: v} do
    assert :ok = Vaults.WelcomeNote.seed(u, v)
    put(u, v, String.downcase(Vaults.WelcomeNote.path()))
    Engram.Cache.clear_local(:note_counts)
    assert %{notes: 2, populated: true} = Vaults.content_counts(u, v.id)
  end

  test "a same-named note in a folder is a real note", %{user: u, vault: v} do
    assert :ok = Vaults.WelcomeNote.seed(u, v)
    put(u, v, "Sub/" <> Vaults.WelcomeNote.path())
    Engram.Cache.clear_local(:note_counts)
    assert %{notes: 2, populated: true} = Vaults.content_counts(u, v.id)
  end

  # Contract 1: the link-bound fix assumes `path_hmac` NULL implies
  # `path_length` NULL, and M's tests model N's rows with
  # `KeylessNotes.keyless!/1`: N's writer must leave exactly that shape.
  @tag :mid_upgrade_shape
  test "a keyless write is KeylessNotes.keyless!'s shape, column for column",
       %{user: u, vault: v} do
    written = put(u, v, "S/a.md")
    ServiceConfig.put_override(:path_write_gate, false)
    modelled = put(u, v, "S/b.md")
    :ok = KeylessNotes.keyless!(modelled.id)
    assert nulls(written.id) == nulls(modelled.id)
  end

  defp nulls(id) do
    %{rows: [[row]]} =
      Repo.query!("SELECT to_jsonb(n) FROM notes n WHERE id = $1", [Ecto.UUID.dump!(id)])

    Map.new(row, fn {col, val} -> {col, is_nil(val)} end)
  end

  # Contract 2: the stamp is re-anchored in the statement that strips the
  # path (a rename of a keyed row), and a keyless row whose stamp is not
  # anchored is logged at error and counted.
  @tag :mid_upgrade_shape
  test "stripping the path re-anchors the stamp in the same write", %{user: u, vault: v} do
    ServiceConfig.put_override(:path_write_gate, false)
    note = put(u, v, "R/a.md")
    ServiceConfig.put_override(:path_write_gate, true)
    assert {:ok, _} = Notes.rename_note(u, v, "R/a.md", "R/b.md")
    keyless!(note.id)
  end

  test "a keyless row with an unanchored stamp is logged at error and counted",
       %{user: u, vault: v} do
    note = put(u, v, "U/a.md")
    Repo.query!("UPDATE notes SET name_stamp = '\\x00' WHERE id = $1", [Ecto.UUID.dump!(note.id)])

    ref =
      :telemetry_test.attach_event_handlers(self(), [[:engram, :location, :keyless_unanchored]])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Engram.Notes.Location.paths(u, [Fixtures.raw_note!(note.id)])
      end)

    assert log =~ "location keyless stamp not anchored"
    assert_received {[:engram, :location, :keyless_unanchored], ^ref, %{count: 1}, _}
  end

  # Contract 6: the fallback line names why each row is not derivable.
  @tag :mid_upgrade_shape
  test "the location fallback line carries a reason", %{user: u, vault: v} do
    ServiceConfig.put_override(:path_write_gate, false)
    note = put(u, v, "W/a.md")
    Engram.LegacyNullRefs.allow!()
    Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [Ecto.UUID.dump!(note.id)])

    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: :warning) end)

    log =
      ExUnit.CaptureLog.capture_log([level: :info, metadata: [:reason]], fn ->
        Engram.Notes.Location.paths(u, [Fixtures.raw_note!(note.id)])
      end)

    assert log =~ "reason=no_folder_ref:1"
  end

  # M's keyless tombstone writer (`keyless_cols/2`) must store the path.
  test "deleting a note N wrote keyless tombstones it keyed", %{user: u, vault: v} do
    note = put(u, v, "X/a.md")
    assert :deleted = Notes.delete_note_reporting(u, v, "X/a.md")
    tombstone_at!(u, v, "X/a.md")
    assert Fixtures.raw_note!(note.id).deleted_at
  end

  # Review of c0f403261, MEDIUM-2: deletes of rows N wrote, gate open.
  test "a batch delete of a note N wrote tombstones it keyed", %{user: u, vault: v} do
    note = put(u, v, "BD/a.md")
    keyless!(note.id)
    assert {:ok, %{deleted: 1}} = Notes.batch_delete_notes(u, v, [note.id])
    tombstone_at!(u, v, "BD/a.md")
  end

  test "a folder delete of notes N wrote tombstones them keyed", %{user: u, vault: v} do
    a = put(u, v, "FD/a.md")
    b = put(u, v, "FD/sub/b.md")
    Enum.each([a, b], &keyless!(&1.id))
    assert {:ok, _} = Notes.delete_folder(u, v, "FD")
    tombstone_at!(u, v, "FD/a.md")
    tombstone_at!(u, v, "FD/sub/b.md")
  end

  test "a delete by id of a note N wrote tombstones it keyed", %{user: u, vault: v} do
    note = put(u, v, "BI/a.md")
    keyless!(note.id)
    assert _ = Notes.delete_note_by_id(u, v, note.id)
    tombstone_at!(u, v, "BI/a.md")
  end

  # Review LOW-1: the first keyless create in a vault losing a race to a
  # create at the same path adopts the winner, as M does, rather than
  # answering a conflict (its lookup was planned before any keyless row).
  @tag :mid_upgrade_shape
  test "a first keyless create that loses a race answers as M does", %{user: u, vault: v} do
    ServiceConfig.put_override(:path_write_gate, false)
    m = race(u, v, "Race/keyed.md")
    ServiceConfig.put_override(:path_write_gate, true)
    n = race(u, v, "Race/keyless.md")

    # M adopts the winner (`{:raced, existing}`), then answers the loser's
    # write against it; N must answer the same, never a path conflict.
    assert elem(n, 0) == elem(m, 0) and elem(n, 1) == elem(m, 1), inspect({m, n})

    assert [_, _] =
             Repo.all(
               from(x in Engram.Notes.Note,
                 where: x.vault_id == ^v.id and x.kind == "note" and is_nil(x.deleted_at)
               ),
               skip_tenant_check: true
             )
  end

  defp race(u, v, path) do
    Process.delete(:keyless_race_ran)

    Engram.CheckpointInterleave.put_hook(fn
      :before_bare_insert ->
        if Process.put(:keyless_race_ran, true) != true do
          {:ok, _} =
            Notes.upsert_note(u, v, %{"path" => path, "content" => "theirs"}, actor: "api")
        end

      _ ->
        :ok
    end)

    Notes.upsert_note(u, v, %{"path" => path, "content" => "mine"}, actor: "api")
  end

  # Once release P's drop has run, `path_write_stop` is ignored (infra 1990
  # turned it off in prod, so every writer stores paths until then). After
  # the drop no live-note writer may store `path_ciphertext`, `path_nonce`
  # or `path_hmac`, the switch off included.
  describe "after the drop, every live-note writer, path_write_stop off" do
    setup do
      :ok = ServiceConfig.put_override(:path_write_stop, false)
      :ok = Fixtures.path_contract!()
      # Neither the switch nor the write gate matters once the drop has run.
      :ok = ServiceConfig.put_override(:path_write_gate, false)
    end

    defp pathless!(id) do
      n = Fixtures.raw_note!(id)
      assert {n.path_ciphertext, n.path_nonce, n.path_hmac} == {nil, nil, nil}
    end

    test "create", %{user: u, vault: v} do
      pathless!(put(u, v, "W1/a.md").id)
    end

    test "upsert by path", %{user: u, vault: v} do
      note = put(u, v, "W2/a.md")
      assert put(u, v, "W2/a.md", "# T\n\nedited").id == note.id
      pathless!(note.id)
    end

    test "rename", %{user: u, vault: v} do
      note = put(u, v, "W3/a.md")
      assert {:ok, _} = Notes.rename_note(u, v, "W3/a.md", "W3/b.md")
      pathless!(note.id)
    end

    # REST refuses an id naming a LIVE note elsewhere (`:id_collision`); the
    # id-keyed move (`move_note`) is a deleted note brought back at a new path.
    test "move (a deleted note brought back by id at a new path)", %{user: u, vault: v} do
      note = put(u, v, "W4/a.md")
      :ok = Notes.delete_note(u, v, "W4/a.md")

      assert {:ok, _} =
               Notes.upsert_note(u, v, %{"id" => note.id, "path" => "W4b/a.md", "content" => "x"},
                 actor: "api"
               )

      pathless!(note.id)
      shown!(u, v, "W4b/a.md", note.id)
    end

    test "CRDT create and relocate", %{user: u, vault: v} do
      id = Ecto.UUID.generate()
      assert {:ok, _} = Notes.genesis_crdt_note(u, v, id, "W5/g.md")
      pathless!(id)
      assert {:ok, _} = Notes.genesis_crdt_note(u, v, id, "W5b/g.md")
      pathless!(id)
      shown!(u, v, "W5b/g.md", id)
    end

    test "batch move", %{user: u, vault: v} do
      a = put(u, v, "W6/a.md")
      b = put(u, v, "W6/b.md")
      assert {:ok, %{moved: 2}} = Notes.batch_move_notes(u, v, [a.id, b.id], {:path, "W6b"})
      Enum.each([a, b], &pathless!(&1.id))
      shown!(u, v, "W6b/a.md", a.id)
    end

    test "folder rename cascade", %{user: u, vault: v} do
      note = put(u, v, "W7/sub/a.md")
      assert {:ok, _} = Notes.rename_folder(u, v, "W7", "W7b")
      pathless!(note.id)
      shown!(u, v, "W7b/sub/a.md", note.id)
    end
  end

  describe "the gate" do
    test "is off while the name guard or the relaxed shape is missing" do
      ServiceConfig.put_override(:path_write_gate, :read)
      assert PathWrites.db_ready?()
      Repo.query!("DROP INDEX notes_name_live")
      refute PathWrites.db_ready?()
    end

    test "is off while the v4 shape CHECK is still in place" do
      Repo.query!(
        "ALTER TABLE notes ADD CONSTRAINT notes_kind_shape_v4_check CHECK (true) NOT VALID"
      )

      refute PathWrites.db_ready?()
    end

    @tag :mid_upgrade_shape
    test "the gate closed keeps writing paths" do
      assert PathWrites.stop?()
      ServiceConfig.put_override(:path_write_gate, false)
      refute PathWrites.stop?()
    end

    # Before release P's drop, the kill switch still rules (prod has it off).
    @tag :mid_upgrade_shape
    test "path_write_stop off keeps writing paths until the drop", %{user: u, vault: v} do
      assert {:ok, :path_write_stop} = Engram.ServiceConfig.Overrides.flag_key("path_write_stop")
      assert :path_write_stop in Engram.ServiceConfig.Overrides.flags_only()
      ServiceConfig.put_override(:path_write_stop, false)
      refute PathWrites.stop?()
      note = put(u, v, "PS/a.md")
      keyed!(u, note.id, "PS/a.md")

      :ok = Fixtures.path_contract!()
      assert PathWrites.stop?()
    end
  end
end
