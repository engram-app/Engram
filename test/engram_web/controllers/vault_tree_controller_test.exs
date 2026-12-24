defmodule EngramWeb.VaultTreeControllerTest do
  use EngramWeb.ConnCase, async: true

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Engram.Attachments.Attachment

  setup %{conn: conn} do
    user = insert(:user)
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    authed = put_req_header(conn, "authorization", "Bearer #{api_key}")
    %{conn: authed, user: user, vault: vault}
  end

  describe "GET /vault/tree" do
    test "returns an empty tree for a new user", %{conn: conn} do
      # insert(:user) provisions no DEK, so this exercises the
      # {:error, :no_dek} branch of show/2 (the hardcoded empty_tree/1
      # literal), NOT render_tree/5. See the DEK-provisioned companion test
      # below for coverage of render_tree/5 on an empty vault.
      body = conn |> get("/api/vault/tree") |> json_response(200)

      assert body["notes"] == []
      assert body["folders"] == []
      assert body["attachments"] == []
      assert body["change_seq"] == 0
    end

    test "returns an empty tree for a DEK-provisioned user with no notes" do
      # insert_user/1 runs Crypto.ensure_user_dek/1, so this request takes
      # the {:ok, dek} branch and actually runs render_tree/5's queries +
      # folders_payload/2 against zero rows, instead of short-circuiting to
      # the hardcoded empty_tree/1 literal like the test above.
      user = insert_user()
      insert(:subscription, user: user, tier: "pro", status: "active")
      insert(:vault, user: user, is_default: true)
      {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "dek-test-key")
      lift_api_rps_cap!(user)
      conn = build_conn() |> put_req_header("authorization", "Bearer #{api_key}")

      body = conn |> get("/api/vault/tree") |> json_response(200)

      assert body["notes"] == []
      assert body["folders"] == []
      assert body["attachments"] == []
      assert body["change_seq"] == 0
    end

    test "returns every note with id, path and both timestamps", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/A.md", content: "# Alpha", mtime: 1_000.0})
      post(conn, "/api/notes", %{path: "Test/B.md", content: "# Beta", mtime: 1_000.0})

      body = conn |> get("/api/vault/tree") |> json_response(200)

      assert length(body["notes"]) == 2
      note = Enum.find(body["notes"], &(&1["path"] == "Test/A.md"))
      assert note["id"]
      assert note["created_at"]
      assert note["updated_at"]
    end

    test "returns every attachment with id, path, mime_type, size_bytes, mtime and updated_at", %{
      conn: conn
    } do
      post(conn, "/api/attachments", %{
        path: "img.png",
        content_base64: Base.encode64("hi"),
        mtime: 1_709_234_567.0
      })

      body = conn |> get("/api/vault/tree") |> json_response(200)

      assert [att] = body["attachments"]
      assert att["path"] == "img.png"
      assert att["mime_type"] == "image/png"
      assert att["size_bytes"] == 2
      # loader.ts sorts attachments by mtime under "modified-*" sort — must be
      # the real value, not a placeholder, or seeded and fetched rows diverge.
      assert att["mtime"] == 1_709_234_567.0
      # use-engram-tree.ts's attachmentsFingerprint reads updated_at to decide
      # whether to rebuild the tree — a seeded placeholder here collapses that
      # signal, same reasoning as mtime above.
      assert att["updated_at"]
    end

    test "returns folders derived from note paths, with note counts", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/A.md", content: "# Alpha", mtime: 1_000.0})

      body = conn |> get("/api/vault/tree") |> json_response(200)
      folder = Enum.find(body["folders"], &(&1["name"] == "Test"))

      assert %{"name" => "Test", "count" => 1} = folder
    end

    test "omits folder marker rows from notes", %{conn: conn, user: user, vault: vault} do
      # Marker rows (kind="folder") have path_ciphertext=nil; if the notes
      # query doesn't filter by kind == "note", PathCrypto.decrypt!/4 raises
      # on the nil ciphertext and the whole tree 500s. Ported from
      # SyncController's "omits folder marker rows" test.
      {:ok, _marker} = Engram.Notes.create_folder_marker(user, vault, "EmptyFolder")
      post(conn, "/api/notes", %{path: "Real.md", content: "# real", mtime: 1_000.0})

      body = conn |> get("/api/vault/tree") |> json_response(200)

      assert Enum.map(body["notes"], & &1["path"]) == ["Real.md"]
    end

    test "omits the fields the tree never reads", %{conn: conn} do
      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1_000.0})

      body = conn |> get("/api/vault/tree") |> json_response(200)
      note = hd(body["notes"])

      # These are the ~128 bytes/note that disqualified reusing the manifest.
      refute Map.has_key?(note, "content_hash")
      refute Map.has_key?(note, "crdt_head")
      refute Map.has_key?(note, "tags")
    end

    test "never leaks another user's notes", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Mine.md", content: "# Mine", mtime: 1_000.0})

      other = insert(:user)
      insert(:subscription, user: other, tier: "pro", status: "active")
      _other_vault = insert(:vault, user: other, is_default: true)
      {:ok, other_key, _} = Engram.Accounts.create_api_key(other, "other-key")
      lift_api_rps_cap!(other)

      other_conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{other_key}")

      # Must assert the write actually landed — otherwise a 401/403/422 here
      # (auth reordering, a new required header, a subscription-gate change)
      # silently creates zero rows, and `refute "Theirs.md" in paths` below
      # passes vacuously against an empty set instead of proving isolation.
      assert %{"note" => _} =
               json_response(
                 post(other_conn, "/api/notes", %{
                   path: "Theirs.md",
                   content: "# T",
                   mtime: 1_000.0
                 }),
                 200
               )

      body = conn |> get("/api/vault/tree") |> json_response(200)
      paths = Enum.map(body["notes"], & &1["path"])

      assert "Mine.md" in paths
      refute "Theirs.md" in paths
    end

    test "never leaks a note from another vault of the SAME user", %{conn: conn, user: user} do
      # user_id alone (no vault_id filter) would already pass every other
      # test here, since the isolation tests above use separate users with
      # separate vaults. This proves the `n.vault_id == ^vault.id` clause in
      # VaultTreeController.render_tree/5 actually does something.
      post(conn, "/api/notes", %{path: "InDefaultVault.md", content: "# d", mtime: 1_000.0})

      {:ok, other_vault, _} = Engram.Vaults.register_vault(user, "Other", Ecto.UUID.generate())

      other_vault_conn = put_req_header(conn, "x-vault-id", to_string(other_vault.id))

      assert %{"note" => _} =
               json_response(
                 post(other_vault_conn, "/api/notes", %{
                   path: "InOtherVault.md",
                   content: "# o",
                   mtime: 1_000.0
                 }),
                 200
               )

      body = conn |> get("/api/vault/tree") |> json_response(200)
      paths = Enum.map(body["notes"], & &1["path"])

      assert "InDefaultVault.md" in paths
      refute "InOtherVault.md" in paths
    end

    test "skips an undecryptable attachment instead of 500ing the whole tree", %{
      conn: conn,
      user: user
    } do
      post(conn, "/api/attachments", %{
        path: "good.png",
        content_base64: Base.encode64("X"),
        mtime: 1_000.0
      })

      %{"attachment" => %{"id" => bad_id}} =
        json_response(
          post(conn, "/api/attachments", %{
            path: "bad.png",
            content_base64: Base.encode64("Y"),
            mtime: 1_000.0
          }),
          200
        )

      # Corrupt the bad row's path ciphertext so AEAD verification fails —
      # same technique as Attachments' own "skips an undecryptable row"
      # test (test/engram/attachments_test.exs).
      Engram.Repo.with_tenant(user.id, fn ->
        from(a in Attachment, where: a.id == ^bad_id)
        |> Engram.Repo.update_all(set: [path_ciphertext: :crypto.strong_rand_bytes(48)])
      end)

      log =
        capture_log(fn ->
          body = conn |> get("/api/vault/tree") |> json_response(200)
          paths = Enum.map(body["attachments"], & &1["path"])

          assert "good.png" in paths
          refute "bad.png" in paths
          assert length(body["attachments"]) == 1
        end)

      assert log =~ "Skipping undecryptable attachment"
    end

    test "skips an attachment whose path ciphertext is bound to ANOTHER row's id", %{
      conn: conn,
      user: user
    } do
      # A valid ciphertext moved onto a different row must still fail: the
      # AAD binds it to the id it was written under. Random bytes (above)
      # fail AEAD for any AAD, so only this proves the batch decrypt passes
      # each row's own id, not a shared or empty AAD.
      %{"attachment" => %{"id" => good_id}} =
        json_response(
          post(conn, "/api/attachments", %{
            path: "good.png",
            content_base64: Base.encode64("X"),
            mtime: 1_000.0
          }),
          200
        )

      %{"attachment" => %{"id" => bad_id}} =
        json_response(
          post(conn, "/api/attachments", %{
            path: "bad.png",
            content_base64: Base.encode64("Y"),
            mtime: 1_000.0
          }),
          200
        )

      Engram.Repo.with_tenant(user.id, fn ->
        good = Engram.Repo.one!(from(a in Attachment, where: a.id == ^good_id))

        from(a in Attachment, where: a.id == ^bad_id)
        |> Engram.Repo.update_all(
          set: [path_ciphertext: good.path_ciphertext, path_nonce: good.path_nonce]
        )
      end)

      log =
        capture_log(fn ->
          body = conn |> get("/api/vault/tree") |> json_response(200)
          assert Enum.map(body["attachments"], & &1["path"]) == ["good.png"]
        end)

      assert log =~ "Skipping undecryptable attachment"
    end

    test "decrypts legacy (empty-AAD) and bound attachment rows in one tree", %{
      conn: conn,
      user: user
    } do
      for name <- ["b.png", "a.png", "c.png"] do
        post(conn, "/api/attachments", %{
          path: name,
          content_base64: Base.encode64(name),
          mtime: 1_000.0
        })
      end

      %{"attachment" => %{"id" => legacy_id}} =
        json_response(
          post(conn, "/api/attachments", %{
            path: "tmp.png",
            content_base64: Base.encode64("L"),
            mtime: 1_000.0
          }),
          200
        )

      # Rewrite one row as a pre-T3.6 legacy row: version 1, path sealed
      # with an EMPTY AAD. The batch must pick the AAD per row's version.
      user = Engram.Repo.reload!(user, skip_tenant_check: true)
      {:ok, dek} = Engram.Crypto.get_dek(user)
      {ct, nonce} = Engram.Crypto.Envelope.encrypt("legacy.png", dek, <<>>)

      Engram.Repo.with_tenant(user.id, fn ->
        from(a in Attachment, where: a.id == ^legacy_id)
        |> Engram.Repo.update_all(set: [path_ciphertext: ct, path_nonce: nonce, dek_version: 1])
      end)

      body = conn |> get("/api/vault/tree") |> json_response(200)

      assert Enum.map(body["attachments"], & &1["path"]) ==
               ["a.png", "b.png", "c.png", "legacy.png"]
    end

    test "a non-:no_dek DEK failure 500s instead of raising an unhandled CaseClauseError", %{
      conn: conn,
      user: user
    } do
      # Same corruption technique used by
      # test/engram/mcp/handlers_test.exs's "unexpected crypto error"
      # case — a garbage encrypted_dek blob makes Crypto.get_dek/1 return
      # {:error, :unrecognised_blob}, the third case show/2 must now handle
      # explicitly instead of falling through to a CaseClauseError.
      corrupt = Ecto.Changeset.change(user, encrypted_dek: :crypto.strong_rand_bytes(32))
      {:ok, _corrupt_user} = Engram.Repo.update(corrupt, skip_tenant_check: true)

      log =
        capture_log(fn ->
          assert_error_sent(500, fn -> get(conn, "/api/vault/tree") end)
        end)

      assert log =~ "vault tree: DEK unavailable"
    end
  end

  describe "GET /vault/tree conditional requests" do
    defp tree(conn, etag \\ nil) do
      conn = if etag, do: put_req_header(conn, "if-none-match", etag), else: conn
      get(conn, "/api/vault/tree")
    end

    defp etag!(resp) do
      assert [etag] = get_resp_header(resp, "etag")
      etag
    end

    test "answers a matching If-None-Match with an empty 304", %{conn: conn} do
      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1_000.0})

      first = tree(conn)
      assert first.status == 200
      etag = etag!(first)

      # Per-user, per-vault body: never storable by a shared cache.
      assert [cc] = get_resp_header(first, "cache-control")
      assert cc =~ "private"
      assert cc =~ "no-cache"

      second = tree(conn, etag)
      assert second.status == 304
      assert second.resp_body == ""
      assert etag!(second) == etag
    end

    test "an unchanged tree does not wait for a build slot", %{conn: conn, vault: vault} do
      etag = conn |> tree() |> etag!()
      me = self()

      holder =
        Task.async(fn ->
          Engram.Notes.TreeGate.run(vault.id, fn ->
            send(me, :held)
            receive do: (:go -> :ok)
          end)
        end)

      assert_receive :held
      {us, resp} = :timer.tc(fn -> tree(conn, etag) end)
      send(holder.pid, :go)
      Task.await(holder)
      assert resp.status == 304
      # The wait for a slot is 10 s.
      assert us < 5_000_000
    end

    test "matches a weak or listed If-None-Match the way browsers send it", %{conn: conn} do
      etag = conn |> tree() |> etag!()

      assert tree(conn, "W/" <> etag).status == 304
      assert tree(conn, ~s("nope", ) <> etag).status == 304
      assert tree(conn, ~s("nope")).status == 200
    end

    test "a note write changes the ETag", %{conn: conn} do
      before = conn |> tree() |> etag!()
      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1_000.0})

      resp = tree(conn, before)
      assert resp.status == 200
      assert etag!(resp) != before
      assert [%{"path" => "A.md"}] = json_response(resp, 200)["notes"]
    end

    test "an attachment write changes the ETag", %{conn: conn} do
      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1_000.0})
      before = conn |> tree() |> etag!()

      post(conn, "/api/attachments", %{
        path: "img.png",
        content_base64: Base.encode64("hi"),
        mtime: 1_000.0
      })

      resp = tree(conn, before)
      assert resp.status == 200
      assert etag!(resp) != before
      assert [%{"path" => "img.png"}] = json_response(resp, 200)["attachments"]
    end

    test "a folder marker write changes the ETag", %{conn: conn, user: user, vault: vault} do
      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1_000.0})
      before = conn |> tree() |> etag!()

      user = Engram.Repo.reload!(user, skip_tenant_check: true)
      {:ok, _} = Engram.Notes.create_folder_marker(user, vault, "Empty")

      resp = tree(conn, before)
      assert resp.status == 200
      assert etag!(resp) != before
      assert Enum.any?(json_response(resp, 200)["folders"], &(&1["name"] == "Empty"))
    end

    # S6 step 4: an explicit folder row with no marker behind it (what the
    # marker write stop leaves) is listed with the row's id.
    test "lists an explicit folder row that has no marker, with its id", ctx do
      %{conn: conn, user: user, vault: vault} = ctx
      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1_000.0})
      user = Engram.Repo.reload!(user, skip_tenant_check: true)

      {:ok, %{folders: [%{id: marker}]}} =
        Engram.Notes.create_folder_markers(user, vault, ["Empty"])

      Engram.Repo.query!("UPDATE notes SET deleted_at = now() WHERE id = $1", [
        Ecto.UUID.dump!(marker)
      ])

      row_id = Engram.FolderRows.tree(user)["Empty"].id
      body = conn |> get("/api/vault/tree") |> json_response(200)

      assert %{"id" => ^row_id} = Enum.find(body["folders"], &(&1["name"] == "Empty"))
    end

    test "an ETag from another vault of the same user is not honored", %{conn: conn, user: user} do
      # Both vaults are fresh (change_seq 0): a tag built from the seq alone
      # would collide here and hand vault B a 304 for vault A's tree.
      {:ok, other_vault, _} = Engram.Vaults.register_vault(user, "Other", Ecto.UUID.generate())
      other_conn = put_req_header(conn, "x-vault-id", to_string(other_vault.id))

      etag = conn |> tree() |> etag!()
      resp = tree(other_conn, etag)

      assert resp.status == 200
      assert etag!(resp) != etag
    end

    test "a DEK fault still 500s when the client's ETag matches", %{conn: conn, user: user} do
      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1_000.0})
      etag = conn |> tree() |> etag!()

      user = Engram.Repo.reload!(user, skip_tenant_check: true)
      corrupt = Ecto.Changeset.change(user, encrypted_dek: :crypto.strong_rand_bytes(32))
      {:ok, _} = Engram.Repo.update(corrupt, skip_tenant_check: true)
      Engram.Crypto.DekCache.invalidate(user.id)

      log = capture_log(fn -> assert_error_sent(500, fn -> tree(conn, etag) end) end)
      assert log =~ "vault tree: DEK unavailable"
    end

    test "an ETag from another user's vault is not honored", %{conn: conn} do
      other = insert(:user)
      insert(:subscription, user: other, tier: "pro", status: "active")
      _ = insert(:vault, user: other, is_default: true)
      {:ok, other_key, _} = Engram.Accounts.create_api_key(other, "other-key")
      lift_api_rps_cap!(other)
      other_conn = put_req_header(build_conn(), "authorization", "Bearer #{other_key}")

      etag = conn |> tree() |> etag!()
      resp = tree(other_conn, etag)

      assert resp.status == 200
      assert etag!(resp) != etag
    end
  end
end

defmodule EngramWeb.VaultTreeTenantBlocksTest do
  # async: false: counts with_tenant blocks over a request, and the
  # request-lookup caches it depends on are node-global; an async test's setup
  # clears them (see Engram.DataCase.clear_request_caches/0).
  use EngramWeb.ConnCase, async: false

  alias Engram.TenantQueryCounter

  # A real vault (register_vault encrypts its name): an undecryptable factory
  # vault list is never cached, so the warm state would not be prod's.
  setup %{conn: conn} do
    user = insert(:user)
    insert(:subscription, user: user, tier: "pro", status: "active")
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, _vault, _} = Engram.Vaults.register_vault(user, "Blocks", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user}
  end

  # Warm request caches (cleared, then one identical request): Auth's
  # subscription preload and VaultPlug's vault resolve are cache hits. What
  # remains is the controller's one combined seq/notes/folders/attachments
  # block (#1211 collapsed 5 into 1).
  test "with warm request caches, a populated tree opens exactly 1 with_tenant block",
       %{conn: conn} do
    post(conn, "/api/notes", %{path: "Test/A.md", content: "# A", mtime: 1_000.0})

    post(conn, "/api/attachments", %{
      path: "img.png",
      content_base64: Base.encode64("hi"),
      mtime: 1_000.0
    })

    fun = fn -> conn |> get("/api/vault/tree") |> json_response(200) end
    Engram.DataCase.clear_request_caches()
    fun.()
    enters = TenantQueryCounter.count_tenant_enters(fun)

    assert length(enters) == 1, "expected 1 with_tenant block, got #{length(enters)}"
  end

  # The attachments' chains come from the same read, inside the same snapshot,
  # whether or not a folder moved without a cascade.
  test "an attachment in a folder adds no tenant block and no walk", %{conn: conn, user: user} do
    post(conn, "/api/notes", %{path: "Test/A.md", content: "# A", mtime: 1_000.0})

    post(conn, "/api/attachments", %{
      path: "Test/Pics/img.png",
      content_base64: Base.encode64("hi"),
      mtime: 1_000.0
    })

    fun = fn -> conn |> get("/api/vault/tree") |> json_response(200) end
    assert_one_block_no_walk!(fun, "Test/Pics/img.png")

    Engram.FolderRows.move_uncascaded!(user, Engram.FolderRows.tree(user)["Test"].id, "Moved")
    Engram.Cache.clear_local(:vault_scan)
    assert_one_block_no_walk!(fun, "Moved/Pics/img.png")
  end

  defp assert_one_block_no_walk!(fun, path) do
    Engram.DataCase.clear_request_caches()
    fun.()
    assert length(TenantQueryCounter.count_tenant_enters(fun)) == 1

    me = self()
    {body, queries} = Engram.QueryRecorder.record(fun)
    refute Enum.any?(queries, &(&1.pid == me and &1.sql =~ "folder_up"))
    assert [%{"path" => ^path}] = body["attachments"]
  end

  # The explicit folders and the notes' chains come out of the one read of the
  # vault's folder rows. A recursive walk (`Rows.chain_rows/3`, the
  # "folder_up" CTE) per use held the connection past its 15 s limit on a
  # vault of thousands of folders.
  test "reads the folder rows once, with no recursive walk", %{conn: conn} do
    # An empty explicit folder, a nested one with a note, and a root note.
    assert conn |> post("/api/folders", %{folder: "Empty/Deep"}) |> json_response(201)
    post(conn, "/api/notes", %{path: "Area/Sub/A.md", content: "# A", mtime: 1_000.0})
    post(conn, "/api/notes", %{path: "Root.md", content: "# R", mtime: 1_000.0})

    test = self()
    id = "tree-reads-#{System.unique_integer()}"

    :telemetry.attach(
      id,
      [:engram, :repo, :query],
      fn _, _, meta, _ -> if self() == test, do: send(test, {:sql, meta.source, meta.query}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    body = conn |> get("/api/vault/tree") |> json_response(200)
    :telemetry.detach(id)

    sql = drain_sql([])
    refute Enum.any?(sql, fn {_, q} -> q =~ "folder_up" end)
    assert Enum.count(sql, fn {_, q} -> q =~ ~s(FROM "folders") end) == 1

    assert Enum.map(body["notes"], & &1["path"]) == ["Area/Sub/A.md", "Root.md"]
    deep = Enum.find(body["folders"], &(&1["name"] == "Empty/Deep"))
    assert deep["count"] == 0 and is_binary(deep["id"])
    # The root row is read (a root note's chain) and never shown as a folder.
    assert body["folders"] |> Enum.map(& &1["name"]) |> Enum.sort() == [
             "",
             "Area/Sub",
             "Empty/Deep"
           ]
  end

  defp drain_sql(acc) do
    receive do
      {:sql, source, q} -> drain_sql([{source, q} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
