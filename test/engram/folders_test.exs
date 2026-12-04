defmodule Engram.FoldersTest do
  use Engram.DataCase, async: false

  alias Engram.{Attachments, Folders, Notes}
  alias Engram.Folders.Rows

  setup do
    prev = Application.get_env(:engram, :storage)
    Application.put_env(:engram, :storage, Engram.MockStorage)
    on_exit(fn -> Application.put_env(:engram, :storage, prev) end)
    Mox.stub(Engram.MockStorage, :put, fn _key, _bin, _opts -> :ok end)
    Mox.stub(Engram.MockStorage, :delete, fn _key -> :ok end)
    Mox.stub(Engram.MockStorage, :delete_many, fn keys -> {:ok, length(keys)} end)

    user = insert(:user)
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  # Flips the last ciphertext byte of the user's wrapped DEK: the blob still
  # carries its version tag (so the provider is identified) but AES-GCM
  # authentication fails, so `get_dek/1` errors rather than returning :no_dek.
  defp corrupt_user_dek!(user) do
    blob = Engram.Repo.reload!(user).encrypted_dek
    last_index = byte_size(blob) - 1
    <<head::binary-size(^last_index), last>> = blob

    Engram.Repo.update_all(
      from(u in Engram.Accounts.User, where: u.id == ^user.id),
      [set: [encrypted_dek: <<head::binary, Bitwise.bxor(last, 0xFF)>>]],
      skip_tenant_check: true
    )

    Engram.Crypto.DekCache.invalidate(user.id)
  end

  # Flips a byte of the attachment's encrypted path so AES-GCM auth fails for
  # THAT ROW only — the user DEK still unwraps fine. This is the case
  # `decrypt_each/3` swallows: a partial rebind, or a row written under a
  # rotated-away dek_version.
  defp corrupt_attachment_metadata!(att_id) do
    row = Engram.Repo.get!(Engram.Attachments.Attachment, att_id, skip_tenant_check: true)
    ct = row.path_ciphertext
    last_index = byte_size(ct) - 1
    <<head::binary-size(^last_index), last>> = ct

    Engram.Repo.update_all(
      from(a in Engram.Attachments.Attachment, where: a.id == ^att_id),
      [set: [path_ciphertext: <<head::binary, Bitwise.bxor(last, 0xFF)>>]],
      skip_tenant_check: true
    )
  end

  # Moves only the folder ROW at `from` to `to` (same id, new name), with the
  # rows' own rename: the notes under it keep every column, as an O(1) folder
  # rename leaves them. (A raw `name_hmac`/`full_path_hmac` rewrite would
  # leave the encrypted name, the folder's path for every chain reader, as
  # it was: S6 step 3.)
  defp rename_folder_row_in_place!(user, vault, from, to) do
    :ok = Engram.Repo.with_tenant!(user.id, fn -> Rows.rename(user, vault.id, from, to) end)
  end

  defp att_paths(user, vault) do
    {:ok, metas} = Attachments.list_attachments(user, vault)
    metas |> Enum.map(& &1.path) |> Enum.sort()
  end

  defp put_att(user, vault, path) do
    {:ok, _} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("x")
      })
  end

  test "rename/4 moves both a note and an attachment under the folder", %{
    user: user,
    vault: vault
  } do
    {:ok, _note} =
      Notes.upsert_note(user, vault, %{"path" => "Docs/n.md", "content" => "hi"}, actor: "api")

    put_att(user, vault, "Docs/a.png")

    assert {:ok, %{notes: 1, attachments: 1}} = Folders.rename(user, vault, "Docs", "Archive")
    assert att_paths(user, vault) == ["Archive/a.png"]
  end

  # Notes and attachments each re-sanitize the target; a single-decode
  # sanitizer let them disagree and split one folder across two paths.
  describe "rename/4 with a double-encoded target" do
    setup %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/n.md", "content" => "hi"}, actor: "api")

      put_att(user, vault, "Docs/a.png")
      %{user: user}
    end

    test "%252e%252e is refused, nothing moves", %{user: user, vault: vault} do
      assert {:error, :invalid_path} = Folders.rename(user, vault, "Docs", "%252e%252e")
      assert att_paths(user, vault) == ["Docs/a.png"]
      assert {:ok, _} = Notes.get_note(user, vault, "Docs/n.md")
    end

    test "B/%252e%252e keeps notes and attachments together in B", %{user: user, vault: vault} do
      assert {:ok, %{notes: 1, attachments: 1}} =
               Folders.rename(user, vault, "Docs", "B/%252e%252e")

      assert att_paths(user, vault) == ["B/a.png"]
      assert {:ok, _} = Notes.get_note(user, vault, "B/n.md")
    end

    test "a%252Fb keeps notes and attachments together in a/b", %{user: user, vault: vault} do
      assert {:ok, %{notes: 1, attachments: 1}} = Folders.rename(user, vault, "Docs", "a%252Fb")
      assert att_paths(user, vault) == ["a/b/a.png"]
      assert {:ok, _} = Notes.get_note(user, vault, "a/b/n.md")
    end
  end

  test "batch_delete/3 soft-deletes the folder's attachments", %{user: user, vault: vault} do
    {:ok, marker} = Notes.create_folder_marker(user, vault, "Docs")
    put_att(user, vault, "Docs/a.png")

    assert {:ok, %{notes: _, attachments: 1}} = Folders.batch_delete(user, vault, [marker.id])
    assert att_paths(user, vault) == []
  end

  test "batch_move/4 moves the folder's attachments under the target", %{user: user, vault: vault} do
    {:ok, src} = Notes.create_folder_marker(user, vault, "Docs")
    {:ok, _dst} = Notes.create_folder_marker(user, vault, "Archive")
    put_att(user, vault, "Docs/a.png")

    assert {:ok, %{notes: _, attachments: 1}} =
             Folders.batch_move(user, vault, [src.id], {:path, "Archive"})

    assert att_paths(user, vault) == ["Archive/Docs/a.png"]
  end

  describe "single-scan partition across multiple folders (#9)" do
    test "batch_delete/3 soft-deletes attachments under 2+ folders in one scan", %{
      user: user,
      vault: vault
    } do
      {:ok, m1} = Notes.create_folder_marker(user, vault, "Docs")
      {:ok, m2} = Notes.create_folder_marker(user, vault, "Notes")
      put_att(user, vault, "Docs/a.png")
      put_att(user, vault, "Docs/sub/b.png")
      put_att(user, vault, "Notes/c.png")
      put_att(user, vault, "Keep/d.png")

      assert {:ok, %{attachments: 3}} = Folders.batch_delete(user, vault, [m1.id, m2.id])

      # Only the attachment outside both deleted folders survives.
      assert att_paths(user, vault) == ["Keep/d.png"]
    end

    test "batch_move/4 relocates attachments under 2+ folders in one scan", %{
      user: user,
      vault: vault
    } do
      {:ok, s1} = Notes.create_folder_marker(user, vault, "Docs")
      {:ok, s2} = Notes.create_folder_marker(user, vault, "Notes")
      {:ok, _dst} = Notes.create_folder_marker(user, vault, "Archive")
      put_att(user, vault, "Docs/a.png")
      put_att(user, vault, "Notes/sub/b.png")
      put_att(user, vault, "Keep/c.png")

      assert {:ok, %{attachments: 2}} =
               Folders.batch_move(user, vault, [s1.id, s2.id], {:path, "Archive"})

      assert att_paths(user, vault) == [
               "Archive/Docs/a.png",
               "Archive/Notes/sub/b.png",
               "Keep/c.png"
             ]
    end
  end

  describe "nested-folder batch-move resolves attachments by longest-prefix (Fix #2)" do
    # Scope: this proves the ATTACHMENT resolution (`rename_target`) is
    # deterministic — given a pair set where an attachment matches BOTH a parent
    # and a nested-child prefix, the most-specific (longest) prefix wins,
    # regardless of pair ORDER. Full parent+child consistency with the NOTES
    # leg's own sequential overlapping-selection cascade (which can rewrite the
    # pair set mid-move) is a separate pre-existing concern, out of scope here.

    test "an attachment under a nested child follows the most-specific mapping", %{
      user: user,
      vault: vault
    } do
      # Use distinct targets so the notes leg does NOT rewrite one pair into the
      # other (no shared destination prefix) — the attachment partition then
      # sees two genuinely overlapping source prefixes (Docs and Docs/Sub) and
      # must pick the deepest (Docs/Sub → Nested).
      {:ok, parent} = Notes.create_folder_marker(user, vault, "Docs")
      {:ok, child} = Notes.create_folder_marker(user, vault, "Docs/Sub")
      {:ok, _t1} = Notes.create_folder_marker(user, vault, "ParentDest")
      {:ok, _t2} = Notes.create_folder_marker(user, vault, "ChildDest")
      put_att(user, vault, "Docs/Sub/a.png")

      # Move child → ChildDest, parent → ParentDest, in ONE batch.
      assert {:ok, %{attachments: 1}} =
               Folders.batch_move(user, vault, [child.id, parent.id], {:path, "ChildDest"})

      # The child marker moved to ChildDest/Sub; the attachment under Docs/Sub
      # must follow the most-specific Docs/Sub mapping → ChildDest/Sub/a.png,
      # NOT ParentDest/... or a parent-derived path.
      assert att_paths(user, vault) == ["ChildDest/Sub/a.png"]
    end

    test "the resolver picks the longest matching prefix regardless of pair order" do
      # Directly exercise the resolution over a controlled overlapping pair set
      # in BOTH orders, proving determinism independent of the notes leg.
      path = "Docs/Sub/a.png"
      parent = {"Docs", "Archive/Docs"}
      child = {"Docs/Sub", "Archive/Sub"}

      assert Folders.resolve_attachment_target(path, [parent, child]) ==
               {:ok, "Archive/Sub/a.png"}

      assert Folders.resolve_attachment_target(path, [child, parent]) ==
               {:ok, "Archive/Sub/a.png"}

      assert Folders.resolve_attachment_target("Other/x.png", [parent, child]) == :no_match
    end
  end

  defp note_path(user, vault, id) do
    {:ok, note} = Notes.get_note_by_id(user, vault, id)
    note.path
  end

  describe "atomicity across the notes + attachments legs" do
    test "rename/4 rolls BOTH legs back when the attachment leg conflicts", %{
      user: user,
      vault: vault
    } do
      # Notes leg moves cleanly (Docs/n.md -> Archive/n.md), but the attachment
      # leg conflicts: Archive/a.png is already occupied. Pre-Bug-3 the notes
      # commit stuck while attachments didn't → permanent split state. The fix
      # makes the coordinator atomic: a conflict rolls the note move back too.
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/n.md", "content" => "hi"}, actor: "api")

      put_att(user, vault, "Docs/a.png")
      put_att(user, vault, "Archive/a.png")

      assert {:error, :conflict} = Folders.rename(user, vault, "Docs", "Archive")

      # The note must NOT have moved — both tables roll back together.
      assert note_path(user, vault, note.id) == "Docs/n.md"
      # Source attachment untouched too.
      assert "Docs/a.png" in att_paths(user, vault)
    end

    test "batch_move/4 rolls BOTH legs back when the attachment leg conflicts", %{
      user: user,
      vault: vault
    } do
      # Notes leg moves the marker cleanly, attachment leg conflicts on a
      # pre-occupied destination. Atomic coordinator must roll the note move back.
      {:ok, src} = Notes.create_folder_marker(user, vault, "Docs")
      {:ok, _dst} = Notes.create_folder_marker(user, vault, "Archive")

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/n.md", "content" => "hi"}, actor: "api")

      put_att(user, vault, "Docs/a.png")
      # Pre-occupy the attachment move destination (Archive/Docs/a.png).
      put_att(user, vault, "Archive/Docs/a.png")

      assert {:error, :conflict} =
               Folders.batch_move(user, vault, [src.id], {:path, "Archive"})

      # Note move rolled back.
      assert note_path(user, vault, note.id) == "Docs/n.md"
    end
  end

  # #2159: a 7,440-attachment folder delete ran as ONE transaction, held the
  # vault seq lock through it, and hit the 15 s checkout kill. A cascade is now
  # a run of short transactions (attachments, then notes, then markers), so a
  # failure keeps what committed and a retry finishes the rest.
  describe "chunked delete cascade (#2159)" do
    setup do
      prev = Application.get_env(:engram, :folder_delete_chunk)
      Application.put_env(:engram, :folder_delete_chunk, 1)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:engram, :folder_delete_chunk, prev),
          else: Application.delete_env(:engram, :folder_delete_chunk)
      end)

      :ok
    end

    defp att_id(user, vault, path) do
      {:ok, metas} = Attachments.list_attachments(user, vault)
      Enum.find(metas, &(&1.path == path)).id
    end

    # A DB error on the soft delete of one attachment row, mid-cascade.
    defp fail_deleting!(att_id) do
      Engram.Repo.query!("""
      CREATE FUNCTION test_fail_2159() RETURNS trigger AS $$
      BEGIN
        IF NEW.id = '#{att_id}'::uuid AND NEW.deleted_at IS NOT NULL THEN
          RAISE EXCEPTION 'injected failure';
        END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Engram.Repo.query!(
        "CREATE TRIGGER test_fail_2159 BEFORE UPDATE ON attachments " <>
          "FOR EACH ROW EXECUTE FUNCTION test_fail_2159()"
      )
    end

    defp stop_failing!, do: Engram.Repo.query!("DROP TRIGGER test_fail_2159 ON attachments")

    defp seed(user, vault) do
      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/n.md", "content" => "hi"}, actor: "api")

      for p <- ["Docs/a.png", "Docs/b.png", "Docs/c.png"], do: put_att(user, vault, p)
      note
    end

    test "delete/4: a failure keeps earlier chunks, the folder stays, a retry finishes", %{
      user: user,
      vault: vault
    } do
      note = seed(user, vault)
      fail_deleting!(att_id(user, vault, "Docs/b.png"))

      assert_raise Postgrex.Error, ~r/injected failure/, fn ->
        Folders.delete(user, vault, "Docs", recursive: true)
      end

      # Chunk 1 (a) committed; b failed; c and the note never ran.
      assert att_paths(user, vault) == ["Docs/b.png", "Docs/c.png"]
      assert note_path(user, vault, note.id) == "Docs/n.md"

      stop_failing!()

      assert {:ok, %{notes: 1, attachments: 2}} =
               Folders.delete(user, vault, "Docs", recursive: true)

      assert att_paths(user, vault) == []
      assert {:error, :not_found} = Notes.get_note(user, vault, "Docs/n.md")
    end

    test "batch_delete/3: the marker goes last, so a retry by id still finds it", %{
      user: user,
      vault: vault
    } do
      {:ok, marker} = Notes.create_folder_marker(user, vault, "Docs")
      seed(user, vault)
      fail_deleting!(att_id(user, vault, "Docs/b.png"))

      assert_raise Postgrex.Error, ~r/injected failure/, fn ->
        Folders.batch_delete(user, vault, [marker.id])
      end

      stop_failing!()

      assert {:ok, %{attachments: 2}} = Folders.batch_delete(user, vault, [marker.id])
      assert att_paths(user, vault) == []
    end

    test "each chunk is its own transaction; none holds the seq lock across chunks", %{
      user: user,
      vault: vault
    } do
      seed(user, vault)

      {{:ok, %{notes: 1, attachments: 3}}, queries} =
        Engram.QueryRecorder.record(fn ->
          Folders.delete(user, vault, "Docs", recursive: true)
        end)

      txns = Engram.QueryRecorder.transactions(queries)
      seq_bumps = fn txn -> Enum.count(txn, &(&1 =~ "change_seq = change_seq +")) end

      writes = fn txn, table ->
        Enum.any?(txn, &(&1 =~ ~r/^(UPDATE|DELETE FROM) "?#{table}\b/))
      end

      assert Enum.count(txns, &(seq_bumps.(&1) > 0)) >= 4,
             "3 attachment chunks + 1 note chunk, each with its own seq\n" <>
               Engram.QueryRecorder.format(queries)

      for txn <- txns do
        assert seq_bumps.(txn) <= 1, Engram.QueryRecorder.format(queries)
        refute writes.(txn, "notes") and writes.(txn, "attachments")
      end
    end

    test "a derived folder (notes only, no marker) deletes fully, every delete in the feed", %{
      user: user,
      vault: vault
    } do
      notes =
        for p <- ["Derived/a.md", "Derived/Sub/b.md"] do
          {:ok, n} =
            Notes.upsert_note(user, vault, %{"path" => p, "content" => "x"}, actor: "api")

          n
        end

      before = Engram.Vaults.current_seq(user.id, vault.id)

      assert {:ok, %{notes: 2}} = Folders.delete(user, vault, "Derived", recursive: true)

      for n <- notes do
        row = Engram.Fixtures.raw_note!(n.id)
        assert row.deleted_at
        assert row.seq > before
      end
    end
  end

  # #2159: MCP rename_folder on the same 7,440-attachment vault hit the 15 s
  # checkout kill 4 times: one repoint + tombstone + job per attachment, all
  # in one transaction, with the decrypt-scan inside it too.
  describe "folder rename batches the attachment leg (#2159)" do
    test "statement count in the rename transaction does not grow with attachments", %{
      user: user,
      vault: vault
    } do
      for i <- 1..30, do: put_att(user, vault, "Docs/f#{i}.png")
      put_att(user, vault, "One/f.png")

      # Warm the data_migrations caches (Keys) with a throwaway
      # rename: cold, they add 3 statements, and whether they are cold depends
      # on which test ran first (seed), not on the code under test.
      put_att(user, vault, "Warm/f.png")
      assert {:ok, %{attachments: 1}} = Folders.rename(user, vault, "Warm", "Warmed")

      # The rename transaction's statements for 1 attachment and for 30: equal.
      # (A fixed ceiling, `< 30`, sat one statement over the baseline and went
      # red on any unrelated fixed statement, #2485 review LOW-3.)
      largest = fn from, to, n ->
        {{:ok, %{attachments: ^n}}, queries} =
          Engram.QueryRecorder.record(fn -> Folders.rename(user, vault, from, to) end)

        txns = Engram.QueryRecorder.transactions(queries)
        {txns |> Enum.map(&length/1) |> Enum.max(), length(txns), queries}
      end

      {one, one_txns, _} = largest.("One", "Uno", 1)
      {thirty, thirty_txns, queries} = largest.("Docs", "Archive", 30)

      # The same statements in the rename transaction, and the same number of
      # transactions: neither a statement nor a transaction per attachment.
      assert {thirty, thirty_txns} == {one, one_txns},
             "30 attachments: #{thirty} statements in #{thirty_txns} transactions; " <>
               "1: #{one} in #{one_txns}\n" <> Engram.QueryRecorder.format(queries)

      assert att_paths(user, vault) ==
               Enum.sort(["Uno/f.png", "Warmed/f.png" | for(i <- 1..30, do: "Archive/f#{i}.png")])
    end

    # ~7,500 attachments scaled down: 75 rows in chunks of 10 is the same
    # shape (8 chunks) as 7,500 in chunks of 500 (15). The attachment leg is
    # a fixed handful of statements per chunk, so the transaction stays
    # O(chunks) however many attachments the folder holds.
    test "a large rename's transaction is O(chunks), not O(attachments)", %{
      user: user,
      vault: vault
    } do
      prev = Application.get_env(:engram, :attachments_bulk_chunk)
      Application.put_env(:engram, :attachments_bulk_chunk, 10)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:engram, :attachments_bulk_chunk, prev),
          else: Application.delete_env(:engram, :attachments_bulk_chunk)
      end)

      for i <- 1..75, do: put_att(user, vault, "Big/f#{i}.png")

      {{:ok, %{attachments: 75}}, queries} =
        Engram.QueryRecorder.record(fn -> Folders.rename(user, vault, "Big", "Moved") end)

      txn = queries |> Engram.QueryRecorder.transactions() |> Enum.max_by(&length/1)
      on_attachments = Enum.count(txn, &(&1 =~ ~r/^(UPDATE|INSERT INTO) "?attachments\b/))

      # 8 repoint UPDATEs + 8 tombstone INSERTs; per-item would be 150.
      assert on_attachments == 16, Engram.QueryRecorder.format(queries)
      assert length(txn) < 75, Engram.QueryRecorder.format(queries)
    end

    test "a source deleted after the scan is skipped and reported, not a failed rename", %{
      user: user,
      vault: vault
    } do
      put_att(user, vault, "Docs/a.png")
      put_att(user, vault, "Docs/b.png")
      {:ok, pairs} = Attachments.folder_rename_pairs(user, vault, "Docs", "Archive")

      # A syncing client deletes b between the scan and the rename transaction.
      :ok = Attachments.delete_attachment(user, vault, "Docs/b.png")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, 1} = Attachments.move_folder_pairs(user, vault, pairs)
        end)

      assert log =~ "attachments skipped, deleted or moved after the scan"
      assert log =~ "total_count=1"
      assert att_paths(user, vault) == ["Archive/a.png"]
    end

    # A delete committing between the source read and the UPDATE would make
    # the UPDATE match one row fewer and raise; the lock makes it wait.
    test "the source read locks the rows it will move", %{user: user, vault: vault} do
      put_att(user, vault, "Docs/a.png")

      {{:ok, %{attachments: 1}}, queries} =
        Engram.QueryRecorder.record(fn -> Folders.rename(user, vault, "Docs", "Archive") end)

      assert Enum.any?(queries, &(&1.sql =~ ~r/FROM "attachments".*FOR UPDATE/s)),
             Engram.QueryRecorder.format(queries)
    end

    test "a user's explicit batch_move still refuses a missing source", %{
      user: user,
      vault: vault
    } do
      put_att(user, vault, "Docs/a.png")

      assert {:error, {:not_found, "Docs/gone.png"}} =
               Attachments.batch_move(user, vault, ["Docs/a.png", "Docs/gone.png"], "Archive")

      assert att_paths(user, vault) == ["Docs/a.png"]
    end

    # #614: a repoint and its tombstone share ONE seq, so a cursor pull never
    # sees one without the other; distinct items keep distinct seqs.
    test "every moved attachment leaves an old-path tombstone at its own seq", %{
      user: user,
      vault: vault
    } do
      put_att(user, vault, "Docs/a.png")
      put_att(user, vault, "Docs/Sub/b.png")

      assert {:ok, %{attachments: 2}} = Folders.rename(user, vault, "Docs", "Archive")

      rows =
        Engram.Repo.all(
          from(a in Engram.Attachments.Attachment, where: a.vault_id == ^vault.id),
          skip_tenant_check: true
        )

      {live, tombs} = Enum.split_with(rows, &is_nil(&1.deleted_at))
      assert length(live) == 2 and length(tombs) == 2
      assert Enum.all?(tombs, &is_nil(&1.storage_key))
      assert rows |> Enum.frequencies_by(& &1.seq) |> Map.values() == [2, 2]
    end
  end

  describe "cascade broadcasts defer until the outer transaction commits (Fix #1)" do
    test "rename/4 emits NO note_changed events when the attachment leg rolls back", %{
      user: user,
      vault: vault
    } do
      # Same rollback scenario as the atomicity test: notes leg moves cleanly but
      # the attachment destination is occupied → outer transaction rolls back.
      # Pre-fix, the notes-leg per-note delete/upsert broadcasts fired as the
      # inner txn released (BEFORE the outer rollback) → phantom events.
      {:ok, _note} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/n.md", "content" => "hi"}, actor: "api")

      put_att(user, vault, "Docs/a.png")
      put_att(user, vault, "Archive/a.png")

      topic = "sync:#{user.id}:#{vault.id}"
      EngramWeb.Endpoint.subscribe(topic)

      assert {:error, :conflict} = Folders.rename(user, vault, "Docs", "Archive")

      refute_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "note_changed"}, 100
    end

    test "rename/4 DOES emit note_changed events when the cascade commits", %{
      user: user,
      vault: vault
    } do
      {:ok, _note} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/n.md", "content" => "hi"}, actor: "api")

      put_att(user, vault, "Docs/a.png")

      topic = "sync:#{user.id}:#{vault.id}"
      EngramWeb.Endpoint.subscribe(topic)

      assert {:ok, %{notes: 1, attachments: 1}} = Folders.rename(user, vault, "Docs", "Archive")

      # Deferred buffer flushed post-commit: the cascade's events arrive.
      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "note_changed"}, 200
    end

    test "standalone move_attachment broadcasts immediately (single-item path unchanged)", %{
      user: user,
      vault: vault
    } do
      put_att(user, vault, "a.png")

      topic = "sync:#{user.id}:#{vault.id}"
      EngramWeb.Endpoint.subscribe(topic)

      assert {:ok, _} = Attachments.move_attachment(user, vault, "a.png", "moved.png")

      # No deferral active → broadcast fires immediately, exactly as before.
      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "note_changed"}, 200
    end
  end

  # A rename must tell every device to re-read the explicit-folder list, or an
  # Obsidian device keeps the emptied old folder pinned as explicit forever.
  # `folder_changed` only goes out when `folder_ops` is on (off in prod), so
  # `folders.batch` carries it whatever the switch says.
  describe "rename/5 broadcasts folders.batch" do
    setup %{user: user, vault: vault} do
      topic = "sync:#{user.id}:#{vault.id}"
      EngramWeb.Endpoint.subscribe(topic)
      %{topic: topic}
    end

    defp explicit_with_note!(user, vault, folder) do
      {:ok, _} = Folders.create_markers(user, vault, [folder])

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "#{folder}/n.md", "content" => "hi"},
          actor: "api"
        )

      drain_broadcasts()
    end

    defp collect_events(acc \\ []) do
      receive do
        %Phoenix.Socket.Broadcast{event: e} -> collect_events([e | acc])
      after
        100 -> Enum.reverse(acc)
      end
    end

    defp drain_broadcasts do
      receive do
        %Phoenix.Socket.Broadcast{} -> drain_broadcasts()
      after
        50 -> :ok
      end
    end

    test "rename of an explicit folder broadcasts folders.batch rename with folder_ops off", %{
      user: user,
      vault: vault,
      topic: topic
    } do
      Engram.ServiceConfig.put_override(:folder_ops, false)
      explicit_with_note!(user, vault, "Docs")

      assert {:ok, _} = Folders.rename(user, vault, "Docs", "Archive")

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: ^topic,
                       event: "folders.batch",
                       payload: %{op: "rename", folder: "Archive", from: "Docs"} = payload
                     },
                     200

      assert payload.folders == ["Archive"]
      # Exactly one per rename.
      refute_receive %Phoenix.Socket.Broadcast{event: "folders.batch"}, 100
    end

    # With the switch on, `folder_changed` already carries the rename, and a
    # released plugin's `folders.batch` re-read runs outside its serial
    # folder-follow lane: it could pre-create the target and break the one-step
    # on-disk rename. So the wire's event goes out alone.
    test "with folder_ops on, rename emits folder_changed and no folders.batch", %{
      user: user,
      vault: vault,
      topic: topic
    } do
      Engram.ServiceConfig.put_override(:folder_ops, true)
      explicit_with_note!(user, vault, "Docs")

      assert {:ok, %{seq: seq}} = Folders.rename(user, vault, "Docs", "Archive")
      assert is_integer(seq)

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: ^topic,
                       event: "folder_changed",
                       payload: %{name: "Archive"}
                     },
                     200

      refute_receive %Phoenix.Socket.Broadcast{event: "folders.batch"}, 150
    end

    test "folders.batch comes after the rename's per-note events", %{user: user, vault: vault} do
      explicit_with_note!(user, vault, "Docs")

      assert {:ok, _} = Folders.rename(user, vault, "Docs", "Archive")

      events = collect_events()

      {before, ["folders.batch" | after_batch]} =
        Enum.split_while(events, &(&1 != "folders.batch"))

      assert "note_changed" in before
      refute "note_changed" in after_batch
    end

    # A caller's own tenant transaction (an MCP tool call is one) owns the
    # commit: the buffered events must wait for IT, not for `Folders.atomic`.
    test "inside an outer tenant transaction, no folders.batch when it rolls back", %{
      user: user,
      vault: vault
    } do
      explicit_with_note!(user, vault, "Docs")

      assert {:error, :rolled_back} =
               Engram.Repo.with_tenant(user.id, fn ->
                 {:ok, _} = Folders.rename(user, vault, "Docs", "Archive")
                 # Still inside the open transaction: nothing may have gone out.
                 refute_received %Phoenix.Socket.Broadcast{}
                 Engram.Repo.rollback(:rolled_back)
               end)

      refute_receive %Phoenix.Socket.Broadcast{}, 150
    end

    test "inside an outer tenant transaction, folders.batch goes out after it commits", %{
      user: user,
      vault: vault,
      topic: topic
    } do
      explicit_with_note!(user, vault, "Docs")

      assert {:ok, :done} =
               Engram.Repo.with_tenant(user.id, fn ->
                 {:ok, _} = Folders.rename(user, vault, "Docs", "Archive")
                 refute_received %Phoenix.Socket.Broadcast{event: "folders.batch"}
                 :done
               end)

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: ^topic,
                       event: "folders.batch",
                       payload: %{op: "rename", folder: "Archive"}
                     },
                     200
    end

    test "renaming a folder that only exists through its notes broadcasts too", %{
      user: user,
      vault: vault,
      topic: topic
    } do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/n.md", "content" => "hi"}, actor: "api")

      drain_broadcasts()

      assert {:ok, %{notes: 1}} = Folders.rename(user, vault, "Docs", "Archive")

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: ^topic,
                       event: "folders.batch",
                       payload: %{op: "rename", folder: "Archive"}
                     },
                     200
    end

    test "no folders.batch when the transaction rolls back", %{user: user, vault: vault} do
      explicit_with_note!(user, vault, "Docs")
      put_att(user, vault, "Docs/a.png")
      put_att(user, vault, "Archive/a.png")
      drain_broadcasts()

      # The notes leg (and the emit) ran inside the transaction; the attachment
      # conflict rolls it back, so the buffered emit must be discarded.
      assert {:error, :conflict} = Folders.rename(user, vault, "Docs", "Archive")

      refute_receive %Phoenix.Socket.Broadcast{event: "folders.batch"}, 150
    end

    test "no folders.batch when the rename is refused", %{user: user, vault: vault} do
      explicit_with_note!(user, vault, "Docs")

      assert {:error, :invalid_path} = Folders.rename(user, vault, "Docs", "Docs/Sub")

      refute_receive %Phoenix.Socket.Broadcast{event: "folders.batch"}, 150
    end
  end

  test "batch_delete/3 with empty ids returns zero counts", %{user: user, vault: vault} do
    assert {:ok, %{notes: 0, attachments: 0}} = Folders.batch_delete(user, vault, [])
  end

  test "batch_move/4 with empty ids returns zero counts", %{user: user, vault: vault} do
    assert {:ok, %{notes: 0, attachments: 0}} =
             Folders.batch_move(user, vault, [], {:path, "Archive"})
  end

  describe "delete/4" do
    test "deletes an empty folder marker (no recursive flag)", %{user: user, vault: vault} do
      {:ok, _} = Notes.create_folder_marker(user, vault, "Empty")

      assert {:ok, %{notes: 0, attachments: 0}} = Folders.delete(user, vault, "Empty")

      {:ok, folders} = Notes.list_folders_with_counts(user, vault)
      refute Enum.any?(folders, &(&1.folder == "Empty"))
    end

    test "refuses a non-empty folder without recursive and reports counts", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Docs/p.png",
          "content_base64" => Base.encode64("x")
        })

      assert {:error, {:not_empty, %{notes: 1, attachments: 1}}} =
               Folders.delete(user, vault, "Docs")

      assert {:ok, _} = Notes.get_note(user, vault, "Docs/a.md")
    end

    test "reports a fault instead of reading an unreadable vault as empty", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      # The emptiness guard is the only thing standing between a non-recursive
      # delete and a full folder, and it is built from two counters that both
      # need the DEK. Corrupt the wrapped DEK so it still IDENTIFIES as a v2
      # blob but fails to unwrap — the shape a KMS outage or a rotated-away
      # master key takes. "I couldn't tell" must not render as 0.
      corrupt_user_dek!(user)
      broken = Engram.Accounts.get_user!(user.id)

      assert {:error, reason} = Folders.delete(broken, vault, "Docs")
      refute match?({:not_empty, _}, reason)

      # Nothing was deleted: the note is readable again once the DEK is.
      # (`get_dek/1` unwraps the blob the DB holds, not the caller's struct,
      # so the DEK has to actually be repaired.)
      Engram.Repo.update_all(
        from(u in Engram.Accounts.User, where: u.id == ^user.id),
        [set: [encrypted_dek: user.encrypted_dek]],
        skip_tenant_check: true
      )

      Engram.Crypto.DekCache.invalidate(user.id)
      assert {:ok, _} = Notes.get_note(user, vault, "Docs/a.md")
    end

    # `Crypto.get_dek/1` reads `encrypted_dek` off the STRUCT, so a caller
    # holding a pre-provisioning copy got `:no_dek` -> count 0 -> "empty" —
    # while `Notes.delete_folder/3`'s own `ensure_user_dek/1` reloads under FOR
    # UPDATE, finds the real blob, and cascades happily. That combination
    # deletes a full folder and reports it as empty.
    test "a stale user struct cannot make a full folder look empty", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      stale = %{user | encrypted_dek: nil}

      assert {:error, {:not_empty, %{notes: 1}}} = Folders.delete(stale, vault, "Docs")
      assert {:ok, _} = Notes.get_note(user, vault, "Docs/a.md")
    end

    # The tolerant listing drops undecryptable rows, so a folder holding only
    # unreadable attachments counted as empty and was cascaded — leaving live
    # rows orphaned under a path the user was told had been deleted.
    test "an undecryptable attachment is not counted as an empty folder", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Docs/p.png",
          "content_base64" => Base.encode64("x")
        })

      corrupt_attachment_metadata!(att.id)

      assert {:error, {:unverifiable, %{undecryptable_attachments: 1}}} =
               Folders.delete(user, vault, "Docs")

      # Still on disk — the guard refused rather than cascading over it. The
      # strict listing erroring IS the proof: the row is present and unreadable.
      assert {:error, {:undecryptable_attachments, 1}} =
               Attachments.list_attachments_strict(user, vault)
    end

    # #1334 closed the create-in-the-gap race by scanning once and deleting by
    # id from that scan. This is the opposite race it traded for: under READ
    # COMMITTED each statement takes its own snapshot, so a concurrent same-user
    # transaction can move a note OUT of the folder after `scan_folders/3`
    # captured its id and before `delete_scanned/3` applies. The id is still in
    # the match set, so the note is deleted from a folder the user never asked
    # to touch.
    #
    # Driving scan and delete as separate calls with a move between them is the
    # race made deterministic — it is the exact interleaving, minus the
    # scheduling luck needed to hit it with real concurrency.
    test "a note moved out between scan and delete is NOT deleted", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/b.md", "content" => "y", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, matches} = Notes.scan_folders(user, vault, ["Docs"])
      assert Enum.count(matches, &(&1.kind == "note")) == 2

      # The concurrent transaction commits here.
      {:ok, _} = Notes.rename_note(user, vault, "Docs/a.md", "Archive/a.md")

      {:ok, %{deleted: _}} = Notes.delete_scanned(user, vault, matches)

      # The moved note lives in a folder that was never targeted.
      assert {:ok, _} = Notes.get_note(user, vault, "Archive/a.md")

      # ...and the delete still did its job for what genuinely remained.
      assert {:error, :not_found} = Notes.get_note(user, vault, "Docs/b.md")
    end

    # The count reaching the user has to come from the write, not the scan.
    # A concurrent folder RENAME re-keys folder_hmac on every descendant, so
    # the fence legitimately removes nothing — and reporting the scan's count
    # would tell the user "3 notes removed" when the answer is zero.
    test "reports notes actually deleted, not notes scanned", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, matches} = Notes.scan_folders(user, vault, ["Docs"])
      {:ok, _} = Notes.rename_note(user, vault, "Docs/a.md", "Archive/a.md")

      assert {:ok, %{deleted: 0, notes: 0}} = Notes.delete_scanned(user, vault, matches)
    end

    # R9: the fence is the note's folder ROW, not its folder hash. A rename
    # that moves only the folder row (in place, same id, new path hash) after
    # the scan must leave the notes alone: the folder the user named is gone.
    test "a folder row renamed in place between scan and delete deletes nothing", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, matches} = Notes.scan_folders(user, vault, ["Docs"])
      rename_folder_row_in_place!(user, vault, "Docs", "Moved")

      assert {:ok, %{notes: 0}} = Notes.delete_scanned(user, vault, matches)
      # By id: the note survived, still served at its stored path (its folder
      # row was renamed in place, a cascaded row, so S3 keeps the stored path).
      assert {:ok, %{path: "Docs/a.md"}} = Notes.get_note_by_id(user, vault, note.id)
    end

    test "a delete of the live folder still removes its notes", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, matches} = Notes.scan_folders(user, vault, ["Docs"])

      assert {:ok, %{notes: 1}} = Notes.delete_scanned(user, vault, matches)
      assert {:error, :not_found} = Notes.get_note(user, vault, "Docs/a.md")
    end

    # A drift note (no folder row reference) is placed by its own envelope, so
    # its fence is that envelope's nonce: unchanged since the scan, deleted.
    test "a drift note with no folder reference is still deleted", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      Engram.LegacyNullRefs.allow!()

      Engram.Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [
        Ecto.UUID.dump!(note.id)
      ])

      {:ok, matches} = Notes.scan_folders(user, vault, ["Docs"])
      assert Enum.any?(matches, &(&1.id == note.id))

      assert {:ok, %{notes: 1}} = Notes.delete_scanned(user, vault, matches)
      assert {:error, :not_found} = Notes.get_note(user, vault, "Docs/a.md")
    end

    # #2508 review F1: a folder delete takes no folder-write lock, so the
    # drain can heal a drift note (set its reference, envelope untouched)
    # between scan and delete. The note must still go: otherwise it outlives
    # the delete and the next drain recreates the folder from its envelope.
    test "a drift note healed between scan and delete is still deleted", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      %{rows: [[row]]} =
        Engram.Repo.query!("SELECT folder_ref_id FROM notes WHERE id = $1", [
          Ecto.UUID.dump!(note.id)
        ])

      Engram.LegacyNullRefs.allow!()

      Engram.Repo.query!("UPDATE notes SET folder_ref_id = NULL WHERE id = $1", [
        Ecto.UUID.dump!(note.id)
      ])

      {:ok, matches} = Notes.scan_folders(user, vault, ["Docs"])

      Engram.Repo.query!("UPDATE notes SET folder_ref_id = $2 WHERE id = $1", [
        Ecto.UUID.dump!(note.id),
        row
      ])

      assert {:ok, %{notes: 1}} = Notes.delete_scanned(user, vault, matches)
      assert {:error, :not_found} = Notes.get_note(user, vault, "Docs/a.md")
    end

    # #2508 review F2: the fence is the folder rows the scan walked, not the
    # note's own envelope. A note whose reference names another row of the
    # subtree than its envelope's folder is still inside the delete.
    test "a note whose reference names another scanned folder row is deleted", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, note} =
        Notes.upsert_note(user, vault, %{"path" => "A/B/x.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      # An empty folder: a row of the subtree that no note's envelope names.
      {:ok, _} = Notes.create_folder_marker(user, vault, "A/C")

      Engram.Repo.query!("UPDATE notes SET folder_ref_id = $2 WHERE id = $1", [
        Ecto.UUID.dump!(note.id),
        Ecto.UUID.dump!(Engram.FolderRows.tree(user)["A/C"].id)
      ])

      {:ok, matches} = Notes.scan_folders(user, vault, ["A"])

      assert {:ok, %{notes: 1}} = Notes.delete_scanned(user, vault, matches)
      assert {:error, :not_found} = Notes.get_note(user, vault, "A/B/x.md")
    end

    # The fence firing is the only in-prod evidence the race is real, and it
    # leaves a live note under a folder whose markers were just removed.
    test "logs a warning when the fence skips a row", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, matches} = Notes.scan_folders(user, vault, ["Docs"])
      {:ok, _} = Notes.rename_note(user, vault, "Docs/a.md", "Archive/a.md")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, _} = Notes.delete_scanned(user, vault, matches)
        end)

      assert log =~ "membership fence skipped rows"
    end

    # A clean delete must stay quiet — a warning on every folder delete would
    # train the operator to ignore the one that matters.
    test "logs nothing when the fence skips nothing", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, matches} = Notes.scan_folders(user, vault, ["Docs"])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, %{notes: 1}} = Notes.delete_scanned(user, vault, matches)
        end)

      refute log =~ "membership fence skipped rows"
    end

    # The fence must re-assert membership, not merely count rows: a same-folder
    # write between scan and delete changes seq/updated_at but not folder_hmac,
    # so it must NOT be mistaken for a move and skipped.
    test "a note edited in place between scan and delete is still deleted", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, matches} = Notes.scan_folders(user, vault, ["Docs"])

      {:ok, _} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Docs/a.md",
            "content" => "edited",
            "mtime" => 2.0
          },
          actor: "api"
        )

      {:ok, %{deleted: _}} = Notes.delete_scanned(user, vault, matches)

      assert {:error, :not_found} = Notes.get_note(user, vault, "Docs/a.md")
    end

    # The first attempt at the fix above applied the fail-closed check to the
    # WHOLE vault before filtering by folder, so one corrupt row anywhere made
    # every folder delete in the vault fail — including recursive. Worse than
    # the bug it replaced.
    test "one unreadable attachment elsewhere does not block other deletes", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Photos/old.png",
          "content_base64" => Base.encode64("x")
        })

      corrupt_attachment_metadata!(att.id)
      # Its folder reference is not stamped (written before the stamp), so
      # nothing says where the unreadable row is.
      Engram.Repo.query!("UPDATE attachments SET folder_ref_stamp = NULL WHERE id = $1", [
        Ecto.UUID.dump!(att.id)
      ])

      {:ok, _} = Notes.create_folder_marker(user, vault, "Drafts")

      # `Drafts` is genuinely empty and the corrupt row is under `Photos`.
      assert {:error, {:unverifiable, _}} = Folders.delete(user, vault, "Drafts")

      # ...and recursive must always have a way through.
      assert {:ok, %{notes: 0}} = Folders.delete(user, vault, "Drafts", recursive: true)
    end

    # #2413: a current (stamped) reference places the unreadable row under
    # `Photos`, so an unrelated folder's delete is not refused for it.
    test "an unreadable attachment with a current reference does not block others", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, att} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Photos/old.png",
          "content_base64" => Base.encode64("x")
        })

      corrupt_attachment_metadata!(att.id)
      {:ok, _} = Notes.create_folder_marker(user, vault, "Drafts")

      assert {:ok, %{notes: 0, attachments: 0}} = Folders.delete(user, vault, "Drafts")
    end

    test "recursive deletes notes + attachments under the folder", %{user: user, vault: vault} do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      {:ok, _} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Docs/Sub/b.md",
            "content" => "y",
            "mtime" => 1.0
          },
          actor: "api"
        )

      {:ok, _} =
        Attachments.upsert_attachment(user, vault, %{
          "path" => "Docs/p.png",
          "content_base64" => Base.encode64("x")
        })

      assert {:ok, %{notes: 2, attachments: 1}} =
               Folders.delete(user, vault, "Docs", recursive: true)

      assert {:error, :not_found} = Notes.get_note(user, vault, "Docs/a.md")
      assert {:error, :not_found} = Notes.get_note(user, vault, "Docs/Sub/b.md")
      {:ok, metas} = Attachments.list_attachments(user, vault)
      assert metas == []
    end

    test "deleting a non-existent folder is a no-op success", %{user: user, vault: vault} do
      assert {:ok, %{notes: 0, attachments: 0}} = Folders.delete(user, vault, "Ghost")
    end

    test "trailing slash normalizes to the same non-empty refusal as no-slash (Fix #3)", %{
      user: user,
      vault: vault
    } do
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "Docs/a.md", "content" => "x", "mtime" => 1.0},
          actor: "api"
        )

      assert {:error, {:not_empty, %{notes: 1, attachments: 0}}} =
               Folders.delete(user, vault, "Docs/")

      assert {:ok, _} = Notes.get_note(user, vault, "Docs/a.md")
    end

    test "refuses to delete the vault root (Fix #4)", %{user: user, vault: vault} do
      assert {:error, :root_delete_refused} = Folders.delete(user, vault, "")
    end
  end
end
