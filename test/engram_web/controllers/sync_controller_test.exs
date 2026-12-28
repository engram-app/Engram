defmodule EngramWeb.SyncControllerTest do
  use EngramWeb.ConnCase, async: true

  import ExUnit.CaptureLog

  setup %{conn: conn} do
    user = insert(:user)
    # Free-tier launch §4.5 — attachment uploads now gate on attachments_enabled,
    # which is paid-only. Tests that POST to /api/attachments need an active
    # Pro subscription to clear the controller gate.
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    authed = put_req_header(conn, "authorization", "Bearer #{api_key}")
    %{conn: authed, user: user, vault: vault}
  end

  describe "GET /sync/quiescence" do
    # The e2e harness waits on this instead of fixed sleeps: the vault is
    # settled server-side once no CRDT update awaits its checkpoint. A sleep
    # can pass while the work is still pending; this cannot.
    test "an untouched vault is settled at seq 0", %{conn: conn} do
      body = conn |> get("/api/sync/quiescence") |> json_response(200)

      assert body == %{
               "change_seq" => 0,
               "feed_seq" => 0,
               "feed_seq_moved" => 0,
               "pending_crdt_updates" => 0,
               "pending_checkpoints" => 0,
               "deferred_checkpoints" => 0,
               "checkpoints_capped" => false
             }
    end

    test "counts this vault's unfolded CRDT updates and pending checkpoints only", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      post(conn, "/api/notes", %{path: "Q/a.md", content: "# A", mtime: 1_000.0})

      [%{"id" => note_id}] =
        conn |> get("/api/sync/manifest") |> json_response(200) |> Map.get("notes")

      other = insert(:vault, user: user)

      {:ok, _} =
        Engram.Repo.with_tenant(user.id, fn ->
          for vault_id <- [vault.id, vault.id, other.id] do
            Engram.Repo.insert!(%Engram.Notes.CrdtUpdateLog{
              note_id: note_id,
              user_id: user.id,
              vault_id: vault_id,
              update_ciphertext: <<1>>,
              update_nonce: <<2>>,
              inserted_at: DateTime.utc_now()
            })
          end
        end)

      for vault_id <- [vault.id, other.id],
          do: checkpoint_job(user, vault_id, note_id, "available")

      body = conn |> get("/api/sync/quiescence") |> json_response(200)

      assert body["pending_crdt_updates"] == 2
      assert body["pending_checkpoints"] == 1
      assert body["change_seq"] > 0
    end

    # The vault seq also counts folder rows, which the op-log feed never
    # serves. A client cursor reaching `change_seq` is then impossible until
    # some later note bump, so the harness waits on `feed_seq`, the highest seq
    # the feed can hand out (e2e test_concurrent_heal_of_damaged_crlf_note sat
    # one seq short for 60 s after its note's folder was created).
    test "feed_seq is the head of the op-log feed, not of folder rows", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Q/a.md", content: "# A", mtime: 1_000.0})
      after_note = conn |> get("/api/sync/quiescence") |> json_response(200)
      post(conn, "/api/folders", %{folder: "Z"})
      body = conn |> get("/api/sync/quiescence") |> json_response(200)

      assert is_integer(after_note["feed_seq"])
      assert after_note["feed_seq"] > 0
      assert body["change_seq"] > after_note["change_seq"]
      assert body["feed_seq"] == after_note["feed_seq"]
    end

    defp insert_checkpoint_jobs(user, vault, note_ids) do
      now = DateTime.utc_now()

      Engram.Repo.insert_all(
        "oban_jobs",
        for note_id <- note_ids do
          %{
            state: "available",
            queue: "default",
            worker: inspect(Engram.Workers.CheckpointNote),
            args: %{"user_id" => user.id, "vault_id" => vault.id, "note_id" => note_id},
            meta: %{},
            errors: [],
            tags: [],
            attempt: 0,
            max_attempts: 1,
            priority: 0,
            inserted_at: now,
            scheduled_at: now
          }
        end
      )
    end

    test "reads at most the cap and says so", %{conn: conn, user: user, vault: vault} do
      insert_checkpoint_jobs(user, vault, for(_ <- 1..1_001, do: Ecto.UUID.generate()))

      body = conn |> get("/api/sync/quiescence") |> json_response(200)
      assert body["pending_checkpoints"] == 1_000
      assert body["checkpoints_capped"] == true
    end

    # The false-quiet case: the capped subset is entirely deferred to live
    # rooms while the one unread job is owed. Capped must never read as 0.
    test "a capped read whose subset is all live rooms is not quiet", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      ids = for _ <- 1..1_001, do: Ecto.UUID.generate()
      insert_checkpoint_jobs(user, vault, ids)

      # A pid holds one global name, so each stand-in room is its own process.
      rooms =
        for id <- Enum.take(ids, 1_000) do
          pid = spawn(fn -> Process.sleep(:infinity) end)
          :yes = :global.register_name({:crdt_doc, id}, pid)
          pid
        end

      on_exit(fn -> Enum.each(rooms, &Process.exit(&1, :kill)) end)

      body = conn |> get("/api/sync/quiescence") |> json_response(200)
      assert body["checkpoints_capped"] == true
      assert body["pending_checkpoints"] >= 1
      assert body["deferred_checkpoints"] == 1_000
    end

    # A checkpoint for a note with a live room snoozes until the room closes
    # (CheckpointNote), and a note open in an editor keeps its room for the
    # whole session. Counting it held the e2e barrier pending past its 60 s
    # deadline (test_101, four branches on 2026-10-20) with nothing owed.
    test "does not count a checkpoint deferred to a live room", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      for path <- ["Q/cold.md", "Q/open.md"] do
        post(conn, "/api/notes", %{path: path, content: "# x", mtime: 1_000.0})
      end

      ids =
        conn
        |> get("/api/sync/manifest")
        |> json_response(200)
        |> Map.get("notes")
        |> Map.new(&{&1["path"], &1["id"]})

      for note_id <- Map.values(ids), do: checkpoint_job(user, vault.id, note_id, "available")

      # Stand-in for the live room: CrdtRegistry.lookup/1 resolves the :global
      # name, and a real room would need the sandbox handed to it.
      room = spawn(fn -> Process.sleep(:infinity) end)
      :yes = :global.register_name({:crdt_doc, ids["Q/open.md"]}, room)
      on_exit(fn -> Process.exit(room, :kill) end)

      body = conn |> get("/api/sync/quiescence") |> json_response(200)

      assert body["pending_checkpoints"] == 1
      assert body["deferred_checkpoints"] == 1
    end

    # CheckpointNote snoozes (back to `scheduled`) for 60 s while the note's room
    # is live or a key rotation runs. Behind a live room that is deferred: the
    # room materializes the note itself, and a room exit re-times the job.
    test "a checkpoint snoozed behind a live room is deferred", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      note_id = Ecto.UUID.generate()
      checkpoint_job(user, vault.id, note_id, "scheduled")
      room = spawn(fn -> Process.sleep(:infinity) end)
      :yes = :global.register_name({:crdt_doc, note_id}, room)
      on_exit(fn -> Process.exit(room, :kill) end)

      body = conn |> get("/api/sync/quiescence") |> json_response(200)

      assert body["pending_checkpoints"] == 0
      assert body["deferred_checkpoints"] == 1
    end

    # Review of #2085: the job is unique per note across `:incomplete` states,
    # so a snoozed job absorbs the enqueue a later room exit makes. Once that
    # room is gone the job still owes a notes.content write, so it is pending.
    test "a snoozed checkpoint with no live room and no rotation is owed", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      note_id = Ecto.UUID.generate()
      checkpoint_job(user, vault.id, note_id, "scheduled")
      assert Engram.Notes.CrdtRegistry.lookup(note_id) == nil

      body = conn |> get("/api/sync/quiescence") |> json_response(200)

      assert body["pending_checkpoints"] == 1
      assert body["deferred_checkpoints"] == 0
    end

    test "room-free incomplete checkpoints are pending; other vaults are not", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      other = insert(:vault, user: user)

      for state <- ~w(available retryable scheduled) do
        checkpoint_job(user, vault.id, Ecto.UUID.generate(), state)
        checkpoint_job(user, other.id, Ecto.UUID.generate(), state)
      end

      body = conn |> get("/api/sync/quiescence") |> json_response(200)

      assert body["pending_checkpoints"] == 3
      assert body["deferred_checkpoints"] == 0
    end
  end

  defp checkpoint_job(user, vault_id, note_id, state) do
    {:ok, job} =
      %{"user_id" => user.id, "vault_id" => vault_id, "note_id" => note_id}
      |> Engram.Workers.CheckpointNote.new()
      |> Oban.insert()

    job |> Ecto.Changeset.change(state: state) |> Engram.Repo.update!()
  end

  describe "GET /sync/manifest" do
    test "returns empty manifest for new user", %{conn: conn} do
      conn = get(conn, "/api/sync/manifest")
      body = json_response(conn, 200)

      assert body["notes"] == []
      assert body["attachments"] == []
      assert body["total_notes"] == 0
      assert body["total_attachments"] == 0
      # zero-write vault → change_seq bootstrap floor is 0
      assert body["change_seq"] == 0
    end

    test "gzips a large manifest when the client accepts it", %{conn: conn} do
      # Rows carry a ~150-byte name, ~300 bytes each: 40 rows is about three
      # times the threshold (the byte_size assert below keeps that honest).
      # Each row is a full note write, so the count is kept low: 300 of them
      # ran past the 60 s test timeout on a loaded runner (#2935).
      name = String.duplicate("a-reasonably-long-note-name-", 5)

      for i <- 1..40 do
        post(conn, "/api/notes", %{
          path: "Compress/#{name}#{i}.md",
          content: "# #{i}",
          mtime: 1_000.0
        })
      end

      plain = get(conn, "/api/sync/manifest")
      assert get_resp_header(plain, "content-encoding") == []
      assert byte_size(plain.resp_body) > EngramWeb.Plugs.GzipLarge.min_bytes()

      zipped = conn |> put_req_header("accept-encoding", "gzip") |> get("/api/sync/manifest")
      assert get_resp_header(zipped, "content-encoding") == ["gzip"]
      assert :zlib.gunzip(zipped.resp_body) == plain.resp_body
    end

    test "includes notes with path and content_hash", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/A.md", content: "# Alpha", mtime: 1_000.0})
      post(conn, "/api/notes", %{path: "Test/B.md", content: "# Beta", mtime: 1_000.0})

      conn2 = get(conn, "/api/sync/manifest")
      body = json_response(conn2, 200)

      assert body["total_notes"] == 2
      assert length(body["notes"]) == 2

      note = Enum.find(body["notes"], &(&1["path"] == "Test/A.md"))
      assert is_binary(note["content_hash"])
    end

    test "includes each note's CORRECT stable id (client id reconciliation hook)",
         %{conn: conn, user: user, vault: vault} do
      # The plugin uses this to learn the authoritative note_id for every
      # existing note on an id-keying upgrade, instead of minting divergent
      # ids (the 2026-07-06 corruption trigger). The id must be the note's
      # ACTUAL id — a wrong-but-valid UUID would re-create the divergence.
      post(conn, "/api/notes", %{path: "Test/A.md", content: "# Alpha", mtime: 1_000.0})
      # The POST provisioned the DEK in the DB, but the in-struct context user
      # is stale — load it so get_note's path_hmac derivation resolves.
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      {:ok, real} = Engram.Notes.get_note(user, vault, "Test/A.md")

      body = conn |> get("/api/sync/manifest") |> json_response(200)
      note = Enum.find(body["notes"], &(&1["path"] == "Test/A.md"))

      assert note["id"] == real.id
    end

    test "includes each attachment's stable id", %{conn: conn} do
      post(conn, "/api/attachments", %{
        path: "photos/img.png",
        content_base64: Base.encode64("binary data"),
        mtime: 1_000.0
      })

      body = conn |> get("/api/sync/manifest") |> json_response(200)
      att = hd(body["attachments"])

      assert {:ok, _} = Ecto.UUID.cast(att["id"]),
             "manifest attachment must carry a valid UUID id, got: #{inspect(att["id"])}"
    end

    # A path has a per-segment cap (255 bytes) but no total cap, so no index
    # may carry its ciphertext: a btree entry over ~2.7 KB refuses the write.
    # A ~3 KB path must write, and come back in the manifest.
    test "a ~3 KB path writes and stays in the manifest (note and attachment)", %{conn: conn} do
      dir = Enum.map_join(1..12, "/", &(String.duplicate("d", 240) <> "#{&1}"))
      note_path = dir <> "/N.md"
      att_path = dir <> "/a.png"
      assert byte_size(note_path) > 2_900

      assert %{status: s1} =
               post(conn, "/api/notes", %{path: note_path, content: "# Long", mtime: 1_000.0})

      assert s1 in 200..201

      assert %{status: s2} =
               post(conn, "/api/attachments", %{
                 path: att_path,
                 content_base64: Base.encode64("binary data"),
                 mtime: 1_000.0
               })

      assert s2 in 200..201

      body = conn |> get("/api/sync/manifest") |> json_response(200)
      assert Enum.any?(body["notes"], &(&1["path"] == note_path))
      assert Enum.any?(body["attachments"], &(&1["path"] == att_path))
    end

    # A note with no body row (before or during the R8 split) gets the head
    # stored on notes (`NoteBody.head_off_notes_scan/0`), not a null.
    test "a note with no body row carries its notes-side crdt_head", %{conn: conn} do
      post(conn, "/api/notes", %{path: "NoBody.md", content: "# x", mtime: 1_000.0})

      [%{"id" => id}] =
        conn |> get("/api/sync/manifest") |> json_response(200) |> Map.get("notes")

      head = String.duplicate("h", 43)
      raw = Ecto.UUID.dump!(id)

      Engram.Repo.query!("UPDATE notes SET crdt_head = $2 WHERE id = $1", [raw, head])
      Engram.Repo.query!("DELETE FROM note_bodies WHERE note_id = $1", [raw])

      assert [%{"id" => ^id, "crdt_head" => ^head}] =
               conn |> get("/api/sync/manifest") |> json_response(200) |> Map.get("notes")
    end

    test "includes attachments with path and content_hash", %{conn: conn} do
      post(conn, "/api/attachments", %{
        path: "photos/img.png",
        content_base64: Base.encode64("binary data"),
        mtime: 1_000.0
      })

      conn2 = get(conn, "/api/sync/manifest")
      body = json_response(conn2, 200)

      assert body["total_attachments"] == 1
      att = hd(body["attachments"])
      assert att["path"] == "photos/img.png"
      assert is_binary(att["content_hash"])
    end

    test "emits decrypt-batch telemetry for manifest paths", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Tel/A.md", content: "# A", mtime: 1_000.0})
      post(conn, "/api/notes", %{path: "Tel/B.md", content: "# B", mtime: 1_000.0})

      ref =
        :telemetry_test.attach_event_handlers(self(), [[:engram, :crypto, :decrypt_batch]])

      conn2 = get(conn, "/api/sync/manifest")
      assert json_response(conn2, 200)["total_notes"] == 2

      assert_receive {[:engram, :crypto, :decrypt_batch], ^ref, measurements,
                      %{kind: :manifest_notes}}

      assert measurements.count == 2
      assert is_integer(measurements.duration_us)
    end

    test "excludes deleted notes and attachments", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/Del.md", content: "# Del", mtime: 1_000.0})
      delete(conn, "/api/notes/Test/Del.md")

      post(conn, "/api/attachments", %{
        path: "photos/del.png",
        content_base64: Base.encode64("data"),
        mtime: 1_000.0
      })

      delete(conn, "/api/attachments/photos/del.png")

      conn2 = get(conn, "/api/sync/manifest")
      body = json_response(conn2, 200)

      assert body["total_notes"] == 0
      assert body["total_attachments"] == 0
    end

    test "returns 401 without auth", %{conn: conn} do
      conn =
        conn
        |> delete_req_header("authorization")
        |> get("/api/sync/manifest")

      assert json_response(conn, 401)
    end

    test "omits folder marker rows", %{conn: conn, user: user, vault: vault} do
      # Folder markers have path_ciphertext=nil; if the manifest query doesn't
      # filter by kind='note', `decrypt_path!` raises and the endpoint 500s.
      {:ok, _marker} = Engram.Notes.create_folder_marker(user, vault, "EmptyFolder")

      post(conn, "/api/notes", %{path: "Real.md", content: "# real", mtime: 1_000.0})

      conn2 = get(conn, "/api/sync/manifest")
      body = json_response(conn2, 200)

      assert body["total_notes"] == 1
      paths = Enum.map(body["notes"], & &1["path"])
      assert paths == ["Real.md"]
    end
  end

  describe "GET /sync/manifest — seq-diff validator (Phase E1, #1065)" do
    test "note rows carry seq + crdt_head; attachment rows carry seq", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/A.md", content: "# Alpha", mtime: 1_000.0})

      body = conn |> get("/api/sync/manifest") |> json_response(200)
      [note] = body["notes"]

      assert is_integer(note["seq"]) and note["seq"] > 0
      assert Map.has_key?(note, "crdt_head")
    end

    test "since_seq equal to the watermark short-circuits to unchanged", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/A.md", content: "# Alpha", mtime: 1_000.0})
      %{"change_seq" => seq} = conn |> get("/api/sync/manifest") |> json_response(200)

      body = conn |> get("/api/sync/manifest?since_seq=#{seq}") |> json_response(200)

      assert body["unchanged"] == true
      assert body["change_seq"] == seq
      refute Map.has_key?(body, "notes")
    end

    test "stale since_seq returns the full manifest", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/A.md", content: "# Alpha", mtime: 1_000.0})

      body = conn |> get("/api/sync/manifest?since_seq=0") |> json_response(200)

      assert is_list(body["notes"])
      refute body["unchanged"]
    end

    test "garbage since_seq is ignored (full manifest, no 500)", %{conn: conn} do
      body = conn |> get("/api/sync/manifest?since_seq=abc") |> json_response(200)

      assert is_list(body["notes"])
    end

    test "zero-write vault with since_seq=0 short-circuits (floor is the watermark)", %{
      conn: conn
    } do
      body = conn |> get("/api/sync/manifest?since_seq=0") |> json_response(200)

      assert body["unchanged"] == true
      assert body["change_seq"] == 0
    end
  end

  describe "GET /sync/manifest — DEK failures" do
    # `{:error, :no_dek}` means a brand-new user with zero writes, and an
    # empty manifest is the honest answer. Any OTHER crypto error is not
    # "you have no notes" — and the manifest is the one endpoint where
    # saying that is actively destructive: the plugin diffs the manifest
    # against the local vault, so an empty one reads as "everything was
    # deleted remotely". Fail loudly instead. See PR #1316 review follow-up.
    test "unexpected crypto error raises rather than rendering an empty manifest", %{
      conn: conn,
      user: user
    } do
      # Same corruption technique as vault_tree_controller_test — a garbage
      # encrypted_dek blob makes Crypto.get_dek/1 return
      # {:error, :unrecognised_blob}.
      corrupt = Ecto.Changeset.change(user, encrypted_dek: :crypto.strong_rand_bytes(32))
      {:ok, _corrupt_user} = Engram.Repo.update(corrupt, skip_tenant_check: true)

      log =
        capture_log(fn ->
          assert_error_sent(500, fn -> get(conn, "/api/sync/manifest") end)
        end)

      assert log =~ "sync manifest: DEK unavailable"
    end

    # A DEK load stalled behind another loader (a slow KMS call) is transient:
    # the plugin should retry, so it is a 503, not the 500 above.
    test "a stalled DEK load is a retryable 503", %{conn: conn, user: user} do
      {:ok, _} = Engram.Crypto.ensure_user_dek(user)
      _token = Engram.StalledDekLoad.stall!(user.id)

      capture_log(fn ->
        {503, headers, _body} =
          assert_error_sent(503, fn -> get(conn, "/api/sync/manifest") end)

        assert {"retry-after", "30"} in headers
      end)
    end

    test "a throttled KMS is a retryable 503", %{conn: conn, user: user} do
      {:ok, _} = Engram.Crypto.ensure_user_dek(user)
      Engram.FailingKmsLoad.fail!(user.id, :throttled)

      capture_log(fn ->
        assert_error_sent(503, fn -> get(conn, "/api/sync/manifest") end)
      end)
    end
  end
end

defmodule EngramWeb.SyncControllerTenantBlocksTest do
  # async: false: these count with_tenant blocks over a request, and the
  # request-lookup caches they depend on are node-global; an async test's
  # setup clears them (see Engram.DataCase.clear_request_caches/0).
  use EngramWeb.ConnCase, async: false

  alias Engram.TenantQueryCounter

  # A real vault (register_vault encrypts its name): the factory's random name
  # bytes do not decrypt, and an undecryptable vault list is never cached, so
  # the warm state would not be the one prod runs in.
  setup %{conn: conn} do
    user = insert(:user)
    insert(:subscription, user: user, tier: "pro", status: "active")
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Blocks", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    authed = put_req_header(conn, "authorization", "Bearer #{api_key}")
    %{conn: authed, user: user, vault: vault}
  end

  # Caches cleared, then warmed by one identical request (a long-lived prod
  # node's steady state), then the measured request.
  defp warm_then_count(fun) do
    Engram.DataCase.clear_request_caches()
    fun.()
    TenantQueryCounter.count_tenant_enters(fun)
  end

  defp assert_blocks(enters, n) do
    assert length(enters) == n, "expected #{n} with_tenant blocks, got #{length(enters)}"
  end

  describe "GET /sync/manifest with_tenant round trips (#1211)" do
    # Warm request caches, the steady state of a long-lived node: Auth's
    # subscription preload (#1758) and VaultPlug's vault resolve are cache hits
    # and open no block. What remains is the controller's own work.
    test "with warm request caches, a changed manifest opens exactly 1 with_tenant block",
         %{conn: conn} do
      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1_000.0})

      post(conn, "/api/attachments", %{
        path: "img.png",
        content_base64: Base.encode64("hi"),
        mtime: 1_000.0
      })

      # The seq read and the notes/attachments fetch share one block (was 4
      # before #1211 collapsed the notes and attachments blocks, 2 before
      # Task 10b folded the seq read in).
      warm_then_count(fn -> conn |> get("/api/sync/manifest") |> json_response(200) end)
      |> assert_blocks(1)
    end

    test "with warm request caches, an unchanged manifest opens exactly 1 with_tenant block",
         %{conn: conn} do
      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1_000.0})

      current =
        conn |> get("/api/sync/manifest") |> json_response(200) |> Map.fetch!("change_seq")

      # The seq read only: the short-circuit skips notes/attachments.
      warm_then_count(fn ->
        conn |> get("/api/sync/manifest?since_seq=#{current}") |> json_response(200)
      end)
      |> assert_blocks(1)
    end
  end
end
