defmodule Engram.Crypto.RowUpgradeRaceTest do
  # A legacy row (`dek_version` 1) upgraded between a writer's read and its
  # write: the writer must seal in the format the row has at the write.
  use Engram.DataCase, async: false

  alias Engram.{Attachments, Crypto, Fixtures, Folders, KeylessNotes, Notes, Repo, Vaults}
  alias Engram.Attachments.Attachment
  alias Engram.Crypto.AadRebind

  setup do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Vaults.register_vault(user, "V1", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp v1!(u, v) do
    note = Fixtures.insert_note!(u, v, %{path: "A/n.md", content: "body"})
    :ok = Fixtures.name_notes!(u, v)
    assert Fixtures.raw_note!(note.id).dek_version == 1
    note
  end

  defp keyless_v1!(u, v) do
    :ok = KeylessNotes.install_shape!()
    note = v1!(u, v)
    :ok = KeylessNotes.keyless!(note.id)
    note
  end

  defp edit!(u, v, path) do
    {:ok, _} =
      Notes.upsert_note(
        u,
        v,
        %{"path" => path, "content" => "edited", "mtime" => 2_000_000_000.0},
        actor: "test"
      )
  end

  # Runs `fun` once, right after this process's first vault seq statement.
  defp at_vault_lock(fun) do
    me = self()
    ref = "row-upgrade-#{System.unique_integer()}"

    :ok =
      :telemetry.attach(
        ref,
        [:engram, :repo, :query],
        fn _, _, %{query: query}, _ ->
          if self() == me and is_nil(Process.get(:raced)) and query =~ "change_seq" and
               not String.starts_with?(query, "SELECT EXISTS") do
            Process.put(:raced, :running)
            Process.put(:raced, fun.())
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(ref) end)
  end

  defp assert_upgraded_tombstone(u, note, path) do
    row = Fixtures.raw_note!(note.id)
    assert row.deleted_at
    assert row.dek_version == 2
    assert {:ok, %{path: ^path}} = Crypto.maybe_decrypt_note_fields(row, u)
  end

  test "folder delete: a note under a moved folder, edited after the scan", %{user: u, vault: v} do
    note = v1!(u, v)
    {:ok, _} = Folders.rename(u, v, "A", "B")
    {:ok, rows} = Notes.scan_folders(u, v, ["B"])
    edit!(u, v, "B/n.md")

    {:ok, %{notes: 1}} = Notes.delete_scanned(u, v, rows)

    assert_upgraded_tombstone(u, note, "B/n.md")
  end

  test "folder delete: a note with no stored path, edited after the scan", %{user: u, vault: v} do
    note = keyless_v1!(u, v)
    {:ok, rows} = Notes.scan_folders(u, v, ["A"])
    edit!(u, v, "A/n.md")

    {:ok, %{notes: 1}} = Notes.delete_scanned(u, v, rows)

    assert_upgraded_tombstone(u, note, "A/n.md")
  end

  test "note delete: edited while the delete takes the vault lock", %{user: u, vault: v} do
    note = keyless_v1!(u, v)
    at_vault_lock(fn -> edit!(u, v, "A/n.md") end)

    :ok = Notes.delete_note(u, v, "A/n.md")

    assert {:ok, _} = Process.get(:raced)
    assert_upgraded_tombstone(u, note, "A/n.md")
  end

  test "attachment move: replaced while the move takes the vault lock", %{user: u, vault: v} do
    upload = fn bytes ->
      Attachments.upsert_attachment(u, v, %{
        "path" => "A/x.png",
        "content_base64" => Base.encode64(bytes)
      })
    end

    {:ok, att} = upload.("x")
    :ok = legacy_attachment!(u, att.id, "A/x.png")
    at_vault_lock(fn -> upload.("new bytes") end)

    {:ok, _} = Attachments.move_attachment(u, v, "A/x.png", "B/x.png")

    assert {:ok, _} = Process.get(:raced)
    row = Repo.with_tenant!(u.id, fn -> Repo.get!(Attachment, att.id) end)
    assert row.dek_version == 2
    assert {:ok, %{path: "B/x.png"}} = Crypto.maybe_decrypt_attachment_fields(row, u)
    assert {:ok, [%{path: "B/x.png"}]} = Attachments.list_attachments(u, v)
  end

  test "a rebind of a row read before a delete keeps the path it wrote", %{user: u, vault: v} do
    note = keyless_v1!(u, v)
    read_before = Fixtures.raw_note!(note.id)
    :ok = Notes.delete_note(u, v, "A/n.md")
    {:ok, dek} = Crypto.get_dek(u)

    assert :ok =
             Repo.with_tenant!(u.id, fn -> AadRebind.rebind_note(read_before, dek) end)

    assert_upgraded_tombstone(u, note, "A/n.md")
  end

  test "a save at the old path of a moved legacy note frees it in its own format",
       %{user: u, vault: v} do
    # Only a stored path can still hold the old address (a self-host before
    # release P's drop): prod's live rows store none.
    :ok = Fixtures.keyed_paths!()
    note = v1!(u, v)
    {:ok, _} = Folders.rename(u, v, "A", "B")

    {:ok, saved} =
      Notes.upsert_note(u, v, %{"path" => "A/n.md", "content" => "new"}, actor: "test")

    assert saved.id != note.id
    row = Fixtures.raw_note!(note.id)
    assert row.dek_version == 1
    assert {:ok, %{path: "B/n.md", content: "body"}} = Crypto.maybe_decrypt_note_fields(row, u)
    assert {:ok, %{content: "body"}} = Notes.get_note(u, v, "B/n.md")
    assert {:ok, %{content: "new"}} = Notes.get_note(u, v, "A/n.md")
  end

  # The path sealed with no binding, the name and folder stamps re-anchored.
  defp legacy_attachment!(u, id, path) do
    {:ok, dek} = Crypto.get_dek(u)
    {ct, nonce} = Crypto.Envelope.encrypt(path, dek, <<>>)

    Repo.query!(
      "UPDATE attachments SET path_ciphertext = $2, dek_version = 1, " <>
        "name_stamp = $3::bytea || substring(name_stamp from octet_length(path_nonce) + 1), " <>
        "folder_ref_stamp = CASE WHEN folder_ref_stamp = path_nonce THEN $3::bytea " <>
        "ELSE folder_ref_stamp END, path_nonce = $3 WHERE id = $1",
      [Ecto.UUID.dump!(id), ct, nonce]
    )

    :ok
  end

  for {moved, path} <- [{false, "A/n.md"}, {true, "B/n.md"}] do
    test "batch delete of a note with no stored path, upgraded in between (moved: #{moved})",
         %{user: u, vault: v} do
      note = keyless_v1!(u, v)
      if unquote(moved), do: {:ok, _} = Folders.rename(u, v, "A", "B")
      at_vault_lock(fn -> edit!(u, v, unquote(path)) end)

      assert {:ok, _} = Notes.batch_delete_notes(u, v, [note.id])
      assert {:ok, _} = Process.get(:raced)

      row = Fixtures.raw_note!(note.id)
      assert row.deleted_at
      assert {:ok, %{path: unquote(path)}} = Crypto.maybe_decrypt_note_fields(row, u)
    end
  end

  for version <- [1, 2] do
    test "folder rename keeps an edit made after its read (format #{version})",
         %{user: u, vault: v} do
      note =
        if unquote(version) == 1 do
          note = Fixtures.insert_note!(u, v, %{path: "A/n.md", content: "body"})
          :ok = Fixtures.name_notes!(u, v)
          note
        else
          {:ok, note} =
            Notes.upsert_note(u, v, %{"path" => "A/n.md", "content" => "body"}, actor: "test")

          note
        end

      assert Fixtures.raw_note!(note.id).dek_version == unquote(version)
      at_vault_lock(fn -> edit!(u, v, "A/n.md") end)

      assert {:ok, 1} = Notes.rename_folder(u, v, "A", "B")
      assert {:ok, _} = Process.get(:raced)
      assert {:ok, %{content: "edited"}} = Notes.get_note(u, v, "B/n.md")
    end
  end
end

defmodule Engram.Crypto.RowUpgradeTwoConnectionsTest do
  # Two real connections: one upgrades the row and holds its transaction open
  # while the other deletes the note. Rows are COMMITTED and removed on exit.
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Crypto, Fixtures, Folders, Notes, Repo, Vaults}
  alias Engram.Crypto.{AadRebind, RowFormat}
  alias Engram.Notes.{CrdtUpdateLog, Note}

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)

  setup do
    jobs_before = db(fn -> Repo.one(from(j in Oban.Job, select: max(j.id))) || 0 end)

    {user, vault, note} =
      db(fn ->
        {:ok, user} = Fixtures.user_with_dek_fixture()
        {:ok, vault, _} = Vaults.register_vault(user, "Race", Ecto.UUID.generate())
        note = Fixtures.insert_note!(user, vault, %{path: "A/n.md", content: "body"})
        :ok = Fixtures.name_notes!(user, vault)
        # Under a folder moved with no note rewrite, a delete writes the path.
        {:ok, _} = Folders.rename(user, vault, "A", "B")
        {user, vault, note}
      end)

    on_exit(fn ->
      db(fn ->
        Repo.delete_all(from(v in Vaults.Vault, where: v.user_id == ^user.id),
          skip_tenant_check: true
        )

        Repo.delete!(user, skip_tenant_check: true)
        Repo.delete_all(from(j in Oban.Job, where: j.id > ^jobs_before))
      end)
    end)

    %{user: user, vault: vault, note: note}
  end

  test "a delete waits for the upgrade and seals in the new format", ctx do
    %{user: u, vault: v, note: note} = ctx
    test = self()

    upgrade =
      Task.async(fn ->
        db(fn ->
          {:ok, dek} = Crypto.get_dek(u)

          Repo.with_tenant!(u.id, fn ->
            :ok = AadRebind.rebind_note(Fixtures.raw_note!(note.id), dek)
            send(test, :upgraded)

            receive do
              :commit -> :ok
            end
          end)
        end)
      end)

    assert_receive :upgraded, 10_000
    delete = Task.async(fn -> db(fn -> Notes.delete_note(u, v, "B/n.md") end) end)
    await_blocked()
    send(upgrade.pid, :commit)
    Task.await(upgrade, 15_000)
    assert :ok = Task.await(delete, 15_000)

    row = db(fn -> Fixtures.raw_note!(note.id) end)
    assert row.deleted_at
    assert row.dek_version == 2
    assert {:ok, %{path: "B/n.md"}} = db(fn -> Crypto.maybe_decrypt_note_fields(row, u) end)
  end

  test "the format lock holds off the upgrade but not typing", ctx do
    %{user: u, vault: v, note: note} = ctx
    test = self()

    holder =
      Task.async(fn ->
        db(fn ->
          Repo.with_tenant!(u.id, fn ->
            %RowFormat{dek_version: 1} =
              RowFormat.lock_one(Note, %{id: note.id, dek_version: note.dek_version})

            send(test, :locked)

            receive do
              :commit -> :ok
            end
          end)
        end)
      end)

    assert_receive :locked, 10_000

    # What a keystroke writes: its foreign key locks the note `FOR KEY SHARE`.
    db(fn ->
      Repo.with_tenant!(u.id, fn ->
        Repo.query!("SET LOCAL lock_timeout = '2s'")

        Repo.insert!(%CrdtUpdateLog{
          note_id: note.id,
          user_id: u.id,
          vault_id: v.id,
          update_ciphertext: <<1, 2, 3>>,
          update_nonce: <<0::96>>,
          inserted_at: DateTime.utc_now()
        })
      end)
    end)

    {:ok, dek} = db(fn -> Crypto.get_dek(u) end)

    # The upgrade takes `FOR UPDATE`. A second format lock and a plain UPDATE
    # wait as well, which `FOR SHARE` and `FOR KEY SHARE` would each let pass.
    for write <- [
          fn -> AadRebind.rebind_note(Fixtures.raw_note!(note.id), dek) end,
          fn -> RowFormat.lock_one(Note, %{id: note.id, dek_version: note.dek_version}) end,
          fn ->
            Repo.query!("UPDATE notes SET dek_version = dek_version WHERE id = $1", [
              Ecto.UUID.dump!(note.id)
            ])
          end
        ] do
      assert_raise Postgrex.Error, ~r/lock_not_available/, fn ->
        db(fn ->
          Repo.with_tenant!(u.id, fn ->
            Repo.query!("SET LOCAL lock_timeout = '300ms'")
            write.()
          end)
        end)
      end
    end

    send(holder.pid, :commit)
    Task.await(holder, 15_000)
  end

  defp await_blocked(tries \\ 500) do
    %{rows: [[blocked]]} =
      db(fn ->
        Repo.query!(
          "SELECT count(*) FROM pg_stat_activity " <>
            "WHERE wait_event_type = 'Lock' AND datname = current_database()"
        )
      end)

    cond do
      blocked >= 1 -> :ok
      tries == 0 -> flunk("the delete never waited on the upgraded row")
      true -> Process.sleep(10) && await_blocked(tries - 1)
    end
  end
end
