defmodule Engram.DataMigrations.FolderTableTest do
  # The FolderTable data migration: folder rows and `folder_ref_id` for
  # notes, attachments and markers written before the trigger existed.
  use Engram.DataCase, async: false

  setup {Engram.Fixtures, :mid_upgrade_shape}

  import Engram.RlsCase

  alias Engram.Attachments
  alias Engram.Crypto
  alias Engram.DataMigrations.FolderTable
  alias Engram.Notes
  alias Engram.Repo

  setup do
    user = insert(:user)
    {:ok, user} = Crypto.ensure_user_dek(user)
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  defp dump(id), do: Ecto.UUID.dump!(id)

  defp note!(user, vault, path) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => "# T\n\nbody"}, actor: "api")

    note
  end

  defp attachment!(user, vault, path) do
    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{path: path, content: <<137, 80, 78, 71, 1, 2>>})

    att
  end

  # What the migration finds: rows written before the trigger and the folder
  # rows existed. Wipes both, as a pre-release database would look.
  defp unresolve! do
    Engram.LegacyNullRefs.allow!()
    Repo.query!("UPDATE notes SET folder_ref_id = NULL")
    Repo.query!("UPDATE attachments SET folder_ref_id = NULL, folder_ref_stamp = NULL")
    Repo.query!("DELETE FROM folders")
  end

  defp ref(table, id), do: Engram.FolderRows.ref(table, id)
  defp folder_tree(user), do: Engram.FolderRows.tree(user)

  defp run_to_done(opts \\ []) do
    assert {:more, _} = FolderTable.run_pass(opts)
    assert :done = FolderTable.run_pass(opts)
  end

  defp seed!(user, vault) do
    {:ok, marker} = Notes.create_folder_marker(user, vault, "Empty/Deep")

    notes = %{
      root: note!(user, vault, "Root.md"),
      a1: note!(user, vault, "A/N1.md"),
      ab2: note!(user, vault, "A/B/N2.md"),
      ab3: note!(user, vault, "A/B/N3.md"),
      c4: note!(user, vault, "C/N4.md")
    }

    atts = %{
      a: attachment!(user, vault, "A/img.png"),
      deep: attachment!(user, vault, "A/B/C/deep.png"),
      root: attachment!(user, vault, "root.png")
    }

    unresolve!()
    %{marker: marker, notes: notes, atts: atts}
  end

  describe "attachment walk reads only unstamped rows (#2413)" do
    # Job Load Audit 2026-11-03, item 1: a pass decrypted EVERY attachment path
    # nightly. Now it reads only the rows whose reference is not stamped with
    # their current path. Red before: the stamp did not exist.
    test "a stamped row is not read; an unstamped one is pointed and stamped", %{
      user: u,
      vault: v
    } do
      stamped = attachment!(u, v, "A/stamped.png")
      upgraded = attachment!(u, v, "A/upgraded.png")
      tree = folder_tree(u)

      # Stamped and current: its path is unreadable, so a pass that read it
      # would count it blocked and stay open.
      Repo.query!("UPDATE attachments SET path_ciphertext = '\\x00'::bytea WHERE id = $1", [
        dump(stamped.id)
      ])

      # Written before the stamp existed (the version 2 upgrade): right
      # reference, no stamp.
      Repo.query!("UPDATE attachments SET folder_ref_stamp = NULL WHERE id = $1", [
        dump(upgraded.id)
      ])

      run_to_done()

      assert ref("attachments", upgraded.id) == tree["A"].id

      %{rows: [[true]]} =
        Repo.query!("SELECT folder_ref_stamp = path_nonce FROM attachments WHERE id = $1", [
          dump(upgraded.id)
        ])
    end

    test "no daily re-verify: the drain owns drift once the ledger closes" do
      refute function_exported?(FolderTable, :reverify?, 0)
      assert FolderTable.version() == 3
    end
  end

  describe "kill switch" do
    test "with folder_table_backfill off the runner runs no pass and writes nothing", %{
      user: u,
      vault: v
    } do
      %{notes: notes} = seed!(u, v)
      Engram.ServiceConfig.put_override(:folder_table_backfill, false)

      refute FolderTable.enabled?()
      assert Engram.Workers.DataMigrationsRunner.run(FolderTable) == :skipped
      assert ref("notes", notes.a1.id) == nil
      refute FolderTable.done?()

      Engram.ServiceConfig.put_override(:folder_table_backfill, true)
      assert FolderTable.enabled?()
    end

    test "on by default" do
      assert FolderTable.enabled?()
    end
  end

  describe "backfill" do
    test "creates the ancestor chains and points notes, attachments and markers", %{
      user: u,
      vault: v
    } do
      %{marker: marker, notes: n, atts: a} = seed!(u, v)

      run_to_done()

      tree = folder_tree(u)

      assert tree |> Map.keys() |> Enum.sort() ==
               ~w(A A/B A/B/C C Empty Empty/Deep)

      # Only the marker's folder is explicit, and it keeps the marker's UUID.
      assert for({p, %{explicit: true}} <- tree, do: p) == ["Empty/Deep"]
      assert tree["Empty/Deep"].id == marker.id

      assert ref("notes", n.a1.id) == tree["A"].id
      assert ref("notes", n.ab2.id) == tree["A/B"].id
      assert ref("notes", n.ab3.id) == tree["A/B"].id
      assert ref("notes", n.c4.id) == tree["C"].id
      assert ref("notes", n.root.id) == nil
      assert ref("notes", marker.id) == nil

      assert ref("attachments", a.a.id) == tree["A"].id
      assert ref("attachments", a.deep.id) == tree["A/B/C"].id
      assert ref("attachments", a.root.id) == nil
    end

    test "touches no seq, updated_at, body or index-state row", %{user: u, vault: v} do
      seed!(u, v)

      snapshot = fn ->
        %{rows: rows} =
          Repo.query!("""
          SELECT n.id, n.seq, n.updated_at, n.path_id, b.xmin::text, s.xmin::text
          FROM notes n
          LEFT JOIN note_bodies b ON b.note_id = n.id
          LEFT JOIN note_index_state s ON s.note_id = n.id ORDER BY n.id
          """)

        %{rows: att} = Repo.query!("SELECT id, seq, updated_at FROM attachments ORDER BY id")
        {rows, att}
      end

      before = snapshot.()
      run_to_done()
      assert snapshot.() == before
    end

    test "is idempotent: a rerun writes nothing", %{user: u, vault: v} do
      seed!(u, v)
      run_to_done()

      xmins = fn ->
        for t <- ~w(notes attachments folders) do
          %{rows: rows} = Repo.query!("SELECT id, xmin::text FROM #{t} ORDER BY id")
          rows
        end
      end

      before = xmins.()
      assert :done = FolderTable.run_pass()
      assert xmins.() == before
      assert FolderTable.name() == "folder_table"
    end

    test "pages over a small batch", %{user: u, vault: v} do
      for i <- 1..5, do: note!(u, v, "Big/N#{i}.md")
      for i <- 1..5, do: attachment!(u, v, "Big/p#{i}.png")
      unresolve!()

      run_to_done(batch: 2)

      %{rows: [[0]]} =
        Repo.query!("SELECT count(*)::int FROM notes WHERE folder_ref_id IS NULL")

      %{rows: [[0]]} =
        Repo.query!("SELECT count(*)::int FROM attachments WHERE folder_ref_id IS NULL")
    end

    test "creates folders and markers `batch` to a transaction", %{user: u, vault: v} do
      for i <- 1..5, do: note!(u, v, "F#{i}/N.md")
      for i <- 1..5, do: {:ok, _} = Notes.create_folder_marker(u, v, "M#{i}")
      unresolve!()

      {_, queries} =
        Engram.QueryRecorder.record(fn -> FolderTable.run_pass(batch: 2, user_ids: [u.id]) end)

      inserts =
        queries
        |> Engram.QueryRecorder.transactions()
        |> Enum.map(fn tx -> Enum.count(tx, &(&1 =~ ~r/INSERT INTO folders/i)) end)

      assert Enum.sum(inserts) == 10
      assert Enum.max(inserts) <= 2
    end

    test "one user raising does not stop the others, and the pass is not done", %{
      user: u,
      vault: v
    } do
      bad = insert(:user)
      {:ok, bad} = Crypto.ensure_user_dek(bad)
      bad_note = note!(bad, insert(:vault, user: bad), "X/N.md")

      # A folder insert that raises for this user only (the sandbox rolls the DDL back).
      Repo.query!("""
      CREATE FUNCTION folder_boom() RETURNS trigger LANGUAGE plpgsql AS
      $$ BEGIN
           IF NEW.user_id = '#{bad.id}' THEN RAISE EXCEPTION 'boom'; END IF;
           RETURN NEW;
         END $$
      """)

      Repo.query!(
        "CREATE TRIGGER folder_boom BEFORE INSERT ON folders FOR EACH ROW EXECUTE FUNCTION folder_boom()"
      )

      mine = note!(u, v, "A/N.md")
      unresolve!()

      # The bad user is first: before the fix its raise aborted the pass.
      assert {:more, stats} = FolderTable.run_pass(user_ids: [bad.id, u.id])
      assert stats[:blocked] >= 1
      assert ref("notes", mine.id)
      assert ref("notes", bad_note.id) == nil
    end

    test "a rotation in progress defers the user and writes no folders", %{user: u, vault: v} do
      note = note!(u, v, "A/B/N.md")
      unresolve!()
      Repo.query!("UPDATE users SET dek_rotation_locked_at = now() WHERE id = $1", [dump(u.id)])

      assert {:more, stats} = FolderTable.run_pass(user_ids: [u.id])
      assert stats[:blocked] == 1
      assert %{rows: [[0]]} = Repo.query!("SELECT count(*)::int FROM folders")
      assert ref("notes", note.id) == nil

      # Unlocked, the next pass does the work.
      Repo.query!("UPDATE users SET dek_rotation_locked_at = NULL WHERE id = $1", [dump(u.id)])
      run_to_done(user_ids: [u.id])
      assert ref("notes", note.id)
    end

    test "touches nothing of another tenant", %{user: u, vault: v} do
      other = insert(:user)
      {:ok, other} = Crypto.ensure_user_dek(other)
      ov = insert(:vault, user: other)
      on = note!(other, ov, "A/X.md")
      oa = attachment!(other, ov, "A/y.png")
      mine = note!(u, v, "A/N.md")
      unresolve!()

      run_to_done(user_ids: [u.id])

      assert ref("notes", mine.id)
      assert ref("notes", on.id) == nil
      assert ref("attachments", oa.id) == nil

      assert %{rows: [[1]]} =
               Repo.query!("SELECT count(*)::int FROM folders WHERE user_id = $1", [dump(u.id)])

      assert %{rows: [[0]]} =
               Repo.query!("SELECT count(*)::int FROM folders WHERE user_id = $1", [
                 dump(other.id)
               ])

      # The other tenant's own pass resolves it into ITS folders only.
      run_to_done(user_ids: [other.id])
      assert ref("notes", on.id) != ref("notes", mine.id)
    end

    test "heals drift: a stale ref, a new folder the old release made, a moved attachment", %{
      user: u,
      vault: v
    } do
      Engram.LegacyNullRefs.allow!()
      n = note!(u, v, "A/N.md")
      att = attachment!(u, v, "A/img.png")
      unresolve!()
      run_to_done()
      tree = folder_tree(u)

      # The previous release writes a note into a folder that has no row yet
      # (the trigger leaves NULL), and an attachment loses its reference.
      # (`insert_note!` with no reference is that writer.)
      fresh =
        Engram.Fixtures.insert_note!(u, v, %{
          path: "Fresh/Sub/Z.md",
          content: "# T",
          folder_ref_id: nil
        })

      assert ref("notes", fresh.id) == nil

      Repo.query!(
        "UPDATE attachments SET folder_ref_id = NULL, folder_ref_stamp = NULL WHERE id = $1",
        [dump(att.id)]
      )

      Repo.query!("UPDATE folders SET deleted_at = now() WHERE id = $1", [dump(tree["A"].id)])

      run_to_done()

      tree = folder_tree(u)
      assert ref("notes", fresh.id) == tree["Fresh/Sub"].id
      assert ref("attachments", att.id) == tree["A"].id
      assert ref("notes", n.id) == tree["A"].id
    end
  end

  describe "the trigger and the backfill agree" do
    test "a note the backfill resolved is the one the trigger resolves", %{user: u, vault: v} do
      note!(u, v, "A/N.md")
      unresolve!()
      run_to_done()
      later = note!(u, v, "A/Later.md")

      assert ref("notes", later.id) == folder_tree(u)["A"].id
    end
  end

  describe "RLS" do
    test "runs under the enforced app role", %{user: u, vault: v} do
      %{notes: n} = seed!(u, v)

      assert as_prod_role_committing(fn -> FolderTable.run_pass() end) |> elem(0) == :more
      assert as_prod_role_committing(fn -> FolderTable.run_pass() end) == :done
      assert ref("notes", n.a1.id) == folder_tree(u)["A"].id
    end

    test "control: with no tenant the app role finds no folder rows to read", %{user: u, vault: v} do
      seed!(u, v)
      run_to_done()

      assert {:returned, %{rows: [[0]]}} =
               as_prod_role(fn -> Repo.query!("SELECT count(*)::int FROM folders") end)
    end
  end
end
