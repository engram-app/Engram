defmodule EngramWeb.NotesControllerTest do
  use EngramWeb.ConnCase, async: true

  import Ecto.Query, only: [from: 2]

  setup :authed_api_conn

  # The Obsidian plugin's push. It reports its version, so it may replace a
  # note without base_hash; a bare API-key caller may not (#2480).
  defp as_plugin(conn), do: put_req_header(conn, "x-plugin-version", "9.9.9")

  # ---------------------------------------------------------------------------
  # POST /notes
  # ---------------------------------------------------------------------------

  describe "POST /notes" do
    test "a row with case B drifted CRDT nonces answers a stable 409, not a 500", %{
      conn: conn
    } do
      # No write can pass its fence on such a row. A 500 `internal` is what the
      # plugin re-queues forever; a 409 conflict body is what it stops on.
      conn = as_plugin(conn)
      body = %{path: "Test/Drift.md", content: "# drift", mtime: 1.0}
      %{"note" => %{"id" => id}} = conn |> post("/api/notes", body) |> json_response(200)

      # Case B: the body keeps its state, `notes` holds a different nonce.
      Engram.Repo.update_all(
        from(n in Engram.Notes.Note, where: n.id == ^id),
        [set: [crdt_state_nonce: :crypto.strong_rand_bytes(12)]],
        skip_tenant_check: true
      )

      resp = post(conn, "/api/notes", %{body | content: "# drift, edited"})
      assert json_response(resp, 409) == %{"conflict" => true, "reason" => "crdt_state_drift"}
    end

    test "creates a note and returns metadata", %{conn: conn} do
      conn =
        post(conn, "/api/notes", %{
          path: "Test/Hello World.md",
          content: "---\ntags: [health, omega]\n---\n# Hello World\n\nBody.",
          mtime: 1_709_234_567.0
        })

      assert %{"note" => note} = json_response(conn, 200)
      assert note["path"] == "Test/Hello World.md"
      assert note["title"] == "Hello World"
      assert note["folder"] == "Test"
      assert note["tags"] == ["health", "omega"]
      assert note["version"] == 1
    end

    test "accepts ctime and returns it", %{conn: conn} do
      conn =
        post(conn, "/api/notes", %{path: "Test/C.md", content: "# c", mtime: 2.0, ctime: 1.5})

      assert %{"note" => note} = json_response(conn, 200)
      assert note["ctime"] == 1.5
    end

    test "POST /notes/ctime fills ctime in bulk without bumping version", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/B.md", content: "# b", mtime: 2.0})

      conn2 =
        post(conn, "/api/notes/ctime", %{
          entries: [%{path: "Test/B.md", ctime: 3.5}, %{path: "Nope.md", ctime: 1.0}]
        })

      assert %{"updated" => 1} = json_response(conn2, 200)

      conn3 =
        conn
        |> as_plugin()
        |> post("/api/notes", %{path: "Test/B.md", content: "# b2", mtime: 4.0})

      assert %{"note" => %{"ctime" => 3.5, "version" => 2}} = json_response(conn3, 200)
    end

    test "POST /notes/ctime rejects bad entries and oversize batches", %{conn: conn} do
      bad = post(conn, "/api/notes/ctime", %{entries: [%{path: "a.md", ctime: 0}]})
      assert json_response(bad, 400)

      big = for i <- 1..501, do: %{path: "n#{i}.md", ctime: 1.0}
      assert conn |> post("/api/notes/ctime", %{entries: big}) |> json_response(400)

      huge = post(conn, "/api/notes/ctime", %{entries: [%{path: "a.md", ctime: 1.0e19}]})
      assert json_response(huge, 400)
    end

    # The Rust body decoder refuses it, as every decoder refuses `1e400`.
    # `FileTime` still guards the paths that do not parse a body.
    test "400, not 500, for an integer mtime past the largest double", %{conn: conn} do
      body = ~s({"path": "huge.md", "content": "x", "mtime": 1#{String.duplicate("0", 400)}})

      assert_error_sent(400, fn ->
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/api/notes", body)
      end)
    end

    test "422 for an out-of-range mtime or ctime", %{conn: conn} do
      for field <- [:mtime, :ctime], value <- [1.0e19, "1.0e19"] do
        conn = post(conn, "/api/notes", %{:path => "big.md", :content => "x", field => value})
        assert json_response(conn, 422)
      end
    end

    test "upserts an existing note and increments version", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/File.md", content: "# v1", mtime: 1_000.0})

      conn2 =
        conn
        |> as_plugin()
        |> post("/api/notes", %{path: "Test/File.md", content: "# v2", mtime: 2_000.0})

      assert %{"note" => note} = json_response(conn2, 200)
      assert note["version"] == 2
    end

    test "sanitizes illegal chars in path", %{conn: conn} do
      conn =
        post(conn, "/api/notes", %{
          path: "Test/Why do I resist?.md",
          content: "# Why",
          mtime: 1_000.0
        })

      assert %{"note" => note} = json_response(conn, 200)
      assert note["path"] == "Test/Why do I resist.md"
    end

    test "returns 422 when path is missing", %{conn: conn} do
      conn = post(conn, "/api/notes", %{content: "# Hello", mtime: 1_000.0})
      assert json_response(conn, 422)
    end

    test "returns 401 without auth", %{conn: conn} do
      conn =
        conn
        |> delete_req_header("authorization")
        |> post("/api/notes", %{path: "Test/A.md", content: "x", mtime: 1_000.0})

      assert json_response(conn, 401)
    end

    test "adopts a client-supplied uuidv7 id on create", %{conn: conn} do
      client_minted = UUIDv7.generate()

      conn =
        post(conn, "/api/notes", %{
          id: client_minted,
          path: "Test/ClientId.md",
          content: "# Client minted",
          mtime: 1_000.0
        })

      assert %{"note" => note} = json_response(conn, 200)
      assert note["id"] == client_minted
    end

    test "falls back to server-minted id when none supplied", %{conn: conn} do
      conn =
        post(conn, "/api/notes", %{
          path: "Test/ServerId.md",
          content: "# Server minted",
          mtime: 1_000.0
        })

      assert %{"note" => note} = json_response(conn, 200)
      assert {:ok, _} = Ecto.UUID.cast(note["id"])
    end

    test "rejects a client-supplied id colliding with another user's note, and leaves it untouched",
         %{conn: conn} do
      other_user = insert(:user)
      other_vault = insert(:vault, user: other_user, is_default: true)

      {:ok, other_note} =
        Engram.Notes.upsert_note(
          other_user,
          other_vault,
          %{
            path: "Test/Other.md",
            content: "# Other user's note",
            mtime: 1_000.0
          },
          actor: "api"
        )

      # Attacker (the authed conn's user) tries to adopt another tenant's note
      # PK at a brand-new path in their own vault. The PK unique index makes
      # the `ON CONFLICT DO NOTHING` insert a no-op; the tenant-scoped re-fetch
      # by path then finds nothing, so this must 422 rather than silently
      # falling back to a server-minted id or, worse, exposing/overwriting A's row.
      conn =
        post(conn, "/api/notes", %{
          id: other_note.id,
          path: "Test/Collide.md",
          content: "# Hijack attempt",
          mtime: 2_000.0
        })

      assert json_response(conn, 422)

      {:ok, unchanged} = Engram.Notes.get_note_by_id(other_user, other_vault, other_note.id)
      assert unchanged.path == "Test/Other.md"
      assert unchanged.content == "# Other user's note"
      assert unchanged.version == 1
    end

    test "rejects a client id colliding with the user's OWN live note (409), leaving it intact",
         %{conn: conn} do
      # End-to-end wire contract for the 2026-07-06 corruption guard: a push to
      # a NEW path that reuses a note_id already LIVE at another path in the same
      # vault must 409 — never move/merge the live note onto the new path (which
      # destroyed the original and bled its content across notes pre-fix).
      id = UUIDv7.generate()

      post(conn, "/api/notes", %{
        id: id,
        path: "Test/A.md",
        content: "# A original",
        mtime: 1_000.0
      })

      conn2 =
        post(conn, "/api/notes", %{
          id: id,
          path: "Test/B.md",
          content: "# B different",
          mtime: 2_000.0
        })

      assert json_response(conn2, 409)

      # A survives intact at its original path — not moved, not merged.
      a = conn |> get("/api/notes/Test/A.md") |> json_response(200)
      assert a["content"] =~ "A original"
      refute a["content"] =~ "B different"

      # B was never created — the live note was not relocated there.
      assert conn |> get("/api/notes/Test/B.md") |> json_response(404)
    end
  end

  # ---------------------------------------------------------------------------
  # Version conflict (409)
  # ---------------------------------------------------------------------------

  # An unchanged push (stored hash == pushed hash) skips the field decrypt and
  # the link parse for the user's own sync clients. Proven by shape: the reply
  # carries no decrypted field (title, content) and no links, and
  # "force: true is never lean" shows `upsert_note` returns the undecrypted row.
  describe "POST /notes unchanged push (lean reply)" do
    defp plugin_push(conn, params), do: conn |> as_plugin() |> post("/api/notes", params)

    test "plugin re-push of identical content: ids and hashes only, no decrypt, no link parse",
         %{conn: conn} do
      params = %{path: "Lean/Same.md", content: "# Same\n\n[[Other]] body", mtime: 1.0}
      assert %{"note" => first} = conn |> plugin_push(params) |> json_response(200)

      assert %{"note" => note} = conn |> plugin_push(params) |> json_response(200)

      assert Map.take(note, ["id", "path", "folder", "version", "content_hash"]) ==
               Map.take(first, ["id", "path", "folder", "version", "content_hash"])

      assert note["version"] == 1
      refute Map.has_key?(note, "content")
      refute Map.has_key?(note, "links")
      refute Map.has_key?(note, "title")
      refute Map.has_key?(note, "tags")
    end

    test "an API-key caller (no plugin header) still gets the full note", %{conn: conn} do
      params = %{path: "Lean/Full.md", content: "# Full\n\n[[Other]]", mtime: 1.0}
      post(conn, "/api/notes", params)

      assert %{"note" => note} = conn |> post("/api/notes", params) |> json_response(200)
      assert note["title"] == "Full"
      assert note["content"] == params.content
      assert is_list(note["links"])
    end

    test "a changed push decrypts and renders in full", %{conn: conn} do
      conn
      |> plugin_push(%{path: "Lean/Chg.md", content: "# Chg", mtime: 1.0})
      |> json_response(200)

      assert %{"note" => %{"version" => 2, "title" => "Chg 2", "content" => "# Chg 2"}} =
               conn
               |> plugin_push(%{path: "Lean/Chg.md", content: "# Chg 2", mtime: 2.0})
               |> json_response(200)
    end

    test "a first push (new note) renders in full", %{conn: conn} do
      assert %{"note" => %{"title" => "New", "version" => 1, "tags" => []}} =
               conn
               |> plugin_push(%{path: "Lean/New.md", content: "# New", mtime: 1.0})
               |> json_response(200)
    end

    # Root cause of the 2026-11-19 flood: the stored hash is over the LF doc,
    # the pushed hash was over the raw body, so a non-LF body never matched
    # and every identical re-push bumped version, seq and the checkpoint.
    for {name, body} <- [
          crlf: "# Eol\r\nline\r\n",
          lone_cr: "# Eol\rline\r",
          mixed: "# Eol\r\nline\nthree\r",
          frontmatter_crlf: "---\r\ntags: [b, a]\r\ntitle: T\r\n---\r\nbody\r\n",
          trailing_ws: "# Eol  \nline \n\n",
          bom: "\uFEFF# Eol\nline\n"
        ] do
      test "re-pushing the same #{name} body never bumps the version", %{conn: conn} do
        params = %{path: "Lean/Eol.md", content: unquote(body), mtime: 1.0}

        assert %{"note" => %{"version" => v}} = conn |> plugin_push(params) |> json_response(200)
        assert %{"note" => %{"version" => ^v}} = conn |> plugin_push(params) |> json_response(200)
        assert %{"note" => %{"version" => ^v}} = conn |> plugin_push(params) |> json_response(200)
      end
    end

    test "a CRLF re-push of the LF note already stored is unchanged", %{conn: conn} do
      conn
      |> plugin_push(%{path: "Lean/Eol2.md", content: "# E\nline", mtime: 1.0})
      |> json_response(200)

      assert %{"note" => %{"version" => 1}} =
               conn
               |> plugin_push(%{path: "Lean/Eol2.md", content: "# E\r\nline", mtime: 2.0})
               |> json_response(200)
    end

    test "a trashed note is not an unchanged push: it is a fresh create", %{conn: conn} do
      conn
      |> plugin_push(%{path: "Lean/Gone.md", content: "# Gone", mtime: 1.0})
      |> json_response(200)

      assert conn |> delete("/api/notes/Lean/Gone.md") |> json_response(200)

      resp = plugin_push(conn, %{path: "Lean/Gone.md", content: "# Gone", mtime: 1.0})
      # Delete-wins: the same body re-pushed seconds after a delete is refused.
      assert json_response(resp, 409) == %{"conflict" => true, "reason" => "recently_deleted"}
    end

    test "force: true is never lean", %{user: user, vault: vault} do
      attrs = %{"path" => "Lean/Force.md", "content" => "# Force", "mtime" => 1.0}
      {:ok, _} = Engram.Notes.upsert_note(user, vault, attrs, actor: "sync")

      assert {:ok, {:unchanged, raw}} =
               Engram.Notes.upsert_note(user, vault, attrs,
                 actor: "sync",
                 lean_unchanged: true
               )

      assert raw.path == "Lean/Force.md" and is_nil(raw.content) and is_nil(raw.title)

      assert {:ok, %Engram.Notes.Note{title: "Force"}} =
               Engram.Notes.upsert_note(user, vault, attrs,
                 actor: "sync",
                 lean_unchanged: true,
                 force: true
               )
    end

    test "another tenant's identical push is lean for them only (zero-rows control)",
         %{conn: conn, user: user, vault: vault} do
      attrs = %{"path" => "Lean/Tenant.md", "content" => "# Tenant", "mtime" => 1.0}
      {:ok, mine} = Engram.Notes.upsert_note(user, vault, attrs, actor: "sync")

      other = insert(:user)
      other_vault = insert(:vault, user: other, is_default: true)

      # Control: the other tenant has no note at this path, so the same body is
      # a CREATE for them (full note, own id), not an unchanged push of mine.
      assert {:ok, %Engram.Notes.Note{} = theirs} =
               Engram.Notes.upsert_note(other, other_vault, attrs,
                 actor: "sync",
                 lean_unchanged: true
               )

      assert theirs.id != mine.id
      assert theirs.version == 1

      # And the first tenant's conn still resolves only its own row.
      assert %{"note" => %{"id" => id}} =
               conn
               |> plugin_push(attrs)
               |> json_response(200)

      assert id == mine.id
    end
  end

  describe "POST /notes version conflict" do
    test "succeeds when client version matches server version", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/Match.md", content: "# v1", mtime: 1_000.0})

      conn2 =
        conn
        |> as_plugin()
        |> post("/api/notes", %{
          path: "Test/Match.md",
          content: "# v2",
          mtime: 2_000.0,
          version: 1
        })

      assert %{"note" => note} = json_response(conn2, 200)
      assert note["version"] == 2
    end

    test "ignores version check on new note creation", %{conn: conn} do
      conn =
        post(conn, "/api/notes", %{
          path: "Test/New.md",
          content: "# New",
          mtime: 1_000.0,
          version: 1
        })

      assert %{"note" => note} = json_response(conn, 200)
      assert note["version"] == 1
    end

    test "allows upsert without version param (backwards compatible)", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/NoVer.md", content: "# v1", mtime: 1_000.0})

      conn2 =
        conn
        |> as_plugin()
        |> post("/api/notes", %{path: "Test/NoVer.md", content: "# v2", mtime: 2_000.0})

      assert %{"note" => note} = json_response(conn2, 200)
      assert note["version"] == 2
    end
  end

  # ---------------------------------------------------------------------------
  # POST /notes/append
  # ---------------------------------------------------------------------------

  describe "POST /notes/append" do
    test "appends text to an existing note", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/Append.md", content: "# Hello", mtime: 1_000.0})

      conn2 = post(conn, "/api/notes/append", %{path: "Test/Append.md", text: "\nWorld!"})
      assert %{"note" => note} = json_response(conn2, 200)
      assert note["content"] =~ "# Hello"
      assert note["content"] =~ "World!"
    end

    # upsert_note refuses past max_note_bytes; append must answer that as a
    # 413 like upsert does, not crash formatting it as a changeset.
    test "an append past the note-size cap answers 413", %{conn: conn} do
      big = String.duplicate("x", Engram.Notes.max_note_bytes() - 10)
      post(conn, "/api/notes", %{path: "Test/Big.md", content: big, mtime: 1_000.0})

      conn2 =
        post(conn, "/api/notes/append", %{path: "Test/Big.md", text: String.duplicate("y", 100)})

      assert json_response(conn2, 413)["error"] =~ "10MB"
    end

    # Regression for #1159 (data loss). `notes.content` is the REST/search
    # FACADE, materialized from the CRDT doc at checkpoint. Since #1141 the
    # server no longer authors content, so between a doc write and its
    # checkpoint the column can lag the doc.
    #
    # Append used to read that column, concatenate, and hand the result to
    # `upsert_note` as the note's full new content. upsert_note honours its
    # "server merges, never clobbers" contract faithfully, which is exactly the
    # problem: told the new full text is only the appended fragment, it computes
    # a diff that DELETES the original body.
    #
    # Seen in CI as e2e test_37 (#1136): device B received "\n\nAppended line 1."
    # which is precisely `"" <> "\n" <> "\nAppended line 1."`.
    #
    # The stale window is simulated by blanking ONLY the facade column and
    # leaving crdt_state intact. That is a reachable real state, not a contrivance.
    test "append does not destroy the body when the facade column is stale", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      path = "Test/StaleFacade.md"

      created =
        conn
        |> post("/api/notes", %{
          path: path,
          content: "# Append Test\nOriginal content.",
          mtime: 1_000.0
        })
        |> json_response(200)

      note_id = created["note"]["id"]
      {:ok, note} = Engram.Notes.get_note_by_id(user, vault, note_id)
      refute is_nil(note.crdt_state_ciphertext), "precondition: note must carry CRDT state"

      blank_facade_content!(user, note_id)

      conn2 = post(conn, "/api/notes/append", %{path: path, text: "\nAppended line 1."})
      assert %{"note" => appended} = json_response(conn2, 200)

      assert appended["content"] =~ "Original content.",
             "append dropped the body: #{inspect(appended["content"])}"

      assert appended["content"] =~ "Appended line 1."
    end

    # Belt and braces on the same defect: whatever the response says, the row
    # that ends up committed must not be shorter than what we started with.
    test "a stale-facade append leaves the stored note intact", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      path = "Test/StaleFacadeTwo.md"

      created =
        conn
        |> post("/api/notes", %{path: path, content: "# Keep\nBody text here.", mtime: 1_000.0})
        |> json_response(200)

      note_id = created["note"]["id"]
      blank_facade_content!(user, note_id)

      post(conn, "/api/notes/append", %{path: path, text: "\nmore"})

      {:ok, after_note} = Engram.Notes.get_note_by_id(user, vault, note_id)

      assert after_note.content =~ "Body text here.",
             "stored note lost its body: #{inspect(after_note.content)}"
    end

    test "creates new note when note doesn't exist", %{conn: conn} do
      conn = post(conn, "/api/notes/append", %{path: "Nope/Missing.md", text: "stuff"})
      resp = json_response(conn, 200)
      assert resp["created"] == true
      assert resp["path"] == "Nope/Missing.md"
      assert resp["note"]["content"] =~ "stuff"
    end

    test "returns 409 (not 500) when append re-creates at a just-deleted path with identical content",
         %{conn: conn} do
      # append-create derives content = "# <basename>\n\n<text>". Seed a tombstone
      # with that exact content so the delete-wins guard (identical content_hash,
      # same path, within window) fires on the append-create branch — which must
      # return a clean 409, not crash format_errors/1 on the :recently_deleted atom.
      post(conn, "/api/notes", %{
        path: "AppendZombie.md",
        content: "# AppendZombie\n\nseed",
        mtime: 1_000.0
      })

      assert conn |> delete("/api/notes/AppendZombie.md") |> json_response(200)

      conn = post(conn, "/api/notes/append", %{path: "AppendZombie.md", text: "seed"})

      assert json_response(conn, 409) == %{"conflict" => true, "reason" => "recently_deleted"}
    end

    test "returns 401 without auth", %{conn: conn} do
      conn =
        conn
        |> delete_req_header("authorization")
        |> post("/api/notes/append", %{path: "a.md", text: "x"})

      assert json_response(conn, 401)
    end
  end

  # ---------------------------------------------------------------------------
  # GET /notes/:path
  # ---------------------------------------------------------------------------

  describe "GET /notes/:path" do
    test "returns note by path", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/Readable.md", content: "# Readable", mtime: 1_000.0})

      conn = get(conn, "/api/notes/Test/Readable.md")
      assert body = json_response(conn, 200)
      assert body["path"] == "Test/Readable.md"
    end

    test "GET /api/notes/:path includes numeric id", %{conn: conn, user: user, vault: vault} do
      {:ok, note} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "id-check.md",
            "content" => "# A",
            "mtime" => 1_000.0
          },
          actor: "api"
        )

      conn = get(conn, "/api/notes/id-check.md")
      body = json_response(conn, 200)
      assert body["id"] == note.id
      assert is_binary(body["id"])
    end

    test "returns 404 for missing note", %{conn: conn} do
      conn = get(conn, "/api/notes/Nope/Missing.md")
      assert json_response(conn, 404)
    end

    test "includes parse_status ok + nil reason for a clean note", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      {:ok, _note} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Clean.md",
            "content" => "---\ntags: [a]\n---\nx\n",
            "mtime" => 1.0
          },
          actor: "api"
        )

      conn = get(conn, "/api/notes/Clean.md")
      body = json_response(conn, 200)
      assert body["parse_status"] == "ok"
      assert body["parse_reason"] == nil
    end

    test "includes parse_status degraded + reason detail for a note with bad frontmatter", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      {:ok, _note} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Degraded.md",
            "content" => "---\ndate:YYYY-MM-DD\n---\nx\n",
            "mtime" => 1.0
          },
          actor: "api"
        )

      conn = get(conn, "/api/notes/Degraded.md")
      body = json_response(conn, 200)
      assert body["parse_status"] == "degraded"
      assert body["parse_reason"]["code"] == "frontmatter_invalid_yaml"
      # redacted marker, never the raw frontmatter source (plaintext column).
      assert body["parse_reason"]["detail"]["snippet"] == "<frontmatter>"
    end

    test "returns 404 for deleted note", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/Gone.md", content: "# Gone", mtime: 1_000.0})
      delete(conn, "/api/notes/Test/Gone.md")

      conn = get(conn, "/api/notes/Test/Gone.md")
      assert json_response(conn, 404)
    end

    test "user cannot read another user's note", %{conn: conn} do
      other_user = insert(:user)
      # Insert directly via factory to avoid with_tenant role-switch leaking into sandbox
      insert(:note, user: other_user, path: "Test/Private.md", folder: "Test")

      conn = get(conn, "/api/notes/Test/Private.md")
      assert json_response(conn, 404)
    end
  end

  # ---------------------------------------------------------------------------
  # DELETE /notes/:path
  # ---------------------------------------------------------------------------

  describe "GET /api/notes/by-id/:id" do
    test "returns the note for the owner", %{conn: conn, user: user, vault: vault} do
      {:ok, note} =
        Engram.Notes.upsert_note(user, vault, %{path: "a.md", content: "# A"}, actor: "api")

      conn = get(conn, ~p"/api/notes/by-id/#{note.id}")
      body = json_response(conn, 200)
      assert body["id"] == note.id
      assert body["path"] == "a.md"
    end

    test "returns 404 for non-existent id", %{conn: conn} do
      conn = get(conn, ~p"/api/notes/by-id/#{Ecto.UUID.generate()}")
      assert json_response(conn, 404) == %{"error" => "not found"}
    end

    test "returns 400 for non-uuid id", %{conn: conn} do
      conn = get(conn, ~p"/api/notes/by-id/abc")
      assert json_response(conn, 400) == %{"error" => "invalid id"}
    end
  end

  describe "DELETE /api/notes/by-id/:id" do
    test "deletes the note", %{conn: conn, user: user, vault: vault} do
      {:ok, note} =
        Engram.Notes.upsert_note(user, vault, %{path: "a.md", content: "# A"}, actor: "api")

      conn = delete(conn, ~p"/api/notes/by-id/#{note.id}")
      assert json_response(conn, 200) == %{"deleted" => true}
      assert {:error, :not_found} = Engram.Notes.get_note_by_id(user, vault, note.id)
    end

    test "returns 404 for non-existent id", %{conn: conn} do
      conn = delete(conn, ~p"/api/notes/by-id/#{Ecto.UUID.generate()}")
      assert json_response(conn, 404) == %{"error" => "not found"}
    end

    test "returns 400 for non-uuid id", %{conn: conn} do
      conn = delete(conn, ~p"/api/notes/by-id/abc")
      assert json_response(conn, 400) == %{"error" => "invalid id"}
    end
  end

  describe "DELETE /notes/:path" do
    test "soft-deletes a note", %{conn: conn} do
      post(conn, "/api/notes", %{path: "Test/Bye.md", content: "# Bye", mtime: 1_000.0})

      conn = delete(conn, "/api/notes/Test/Bye.md")
      assert %{"deleted" => true} = json_response(conn, 200)
    end

    test "is idempotent for nonexistent note", %{conn: conn} do
      conn = delete(conn, "/api/notes/Fake/Note.md")
      assert %{"deleted" => true} = json_response(conn, 200)
    end

    test "stamps the X-Device-Id header into the delete broadcast", %{
      conn: conn,
      user: user,
      vault: vault
    } do
      post(conn, "/api/notes", %{path: "Test/Stamped.md", content: "# S", mtime: 1_000.0})
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")
      device_id = Ecto.UUID.generate()

      conn
      |> put_req_header("x-device-id", device_id)
      |> delete("/api/notes/Test/Stamped.md")
      |> json_response(200)

      assert_receive %Phoenix.Socket.Broadcast{
        event: "note_changed",
        payload: %{"event_type" => "delete", "path" => "Test/Stamped.md"} = payload
      }

      assert payload["device_id"] == device_id
    end

    test "ignores an oversized X-Device-Id header", %{conn: conn, user: user, vault: vault} do
      post(conn, "/api/notes", %{path: "Test/BigId.md", content: "# S", mtime: 1_000.0})
      EngramWeb.Endpoint.subscribe("sync:#{user.id}:#{vault.id}")

      conn
      |> put_req_header("x-device-id", String.duplicate("a", 65))
      |> delete("/api/notes/Test/BigId.md")
      |> json_response(200)

      assert_receive %Phoenix.Socket.Broadcast{
        event: "note_changed",
        payload: %{"event_type" => "delete", "path" => "Test/BigId.md"} = payload
      }

      refute Map.has_key?(payload, "device_id")
    end
  end

  # ---------------------------------------------------------------------------
  # Serializer nil-content boundary (same class as the broadcast_change fix,
  # e2e test_34): a meta-projected struct whose content was never loaded must
  # OMIT the content key, never fabricate "" beside a real content_hash.
  # nil cannot reach note_json through today's callers (all of
  # them full-load + decrypt), so this pins the boundary directly: a future
  # projection leak fails as a missing key (the plugin fetches on absence)
  # instead of a silent 0-byte file seeded as converged forever.
  describe "serializer nil-content guard" do
    test "put_content omits the key for nil and keeps genuinely empty content" do
      refute Map.has_key?(EngramWeb.NotesController.put_content(%{}, nil), :content)
      assert EngramWeb.NotesController.put_content(%{}, "") == %{content: ""}
      assert EngramWeb.NotesController.put_content(%{}, "# X") == %{content: "# X"}
    end

    test "genuinely empty note keeps content == \"\" on GET", %{
      conn: conn
    } do
      post(conn, "/api/notes", %{path: "Test/Empty.md", content: "", mtime: 1_000.0})

      body = conn |> get("/api/notes/Test/Empty.md") |> json_response(200)
      assert body["content"] == ""
    end
  end

  # GET /notes/changes — retired timestamp feed
  # ---------------------------------------------------------------------------

  describe "GET /notes/changes (retired)" do
    test "returns 410 Gone regardless of params", %{conn: conn} do
      resp =
        conn
        |> get("/api/notes/changes?since=2000-01-01T00:00:00Z")
        |> json_response(410)

      assert %{"error" => "gone", "message" => message} = resp
      assert message =~ "sync socket"

      # 410 must not depend on params
      assert %{"error" => "gone"} =
               conn |> get("/api/notes/changes") |> json_response(410)
    end
  end

  # Pricing v2 §G — server-side notes_cap enforcement
  describe "POST /notes — notes_cap enforcement (pricing v2 §G)" do
    test "returns 402 when user is at notes_cap", %{conn: conn, user: user} do
      # Lower the cap so the test doesn't need to insert 10k notes
      insert(:user_limit_override, user: user, key: "notes_cap", value: %{"v" => 2})

      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1.0})
      post(conn, "/api/notes", %{path: "B.md", content: "# B", mtime: 2.0})

      conn3 = post(conn, "/api/notes", %{path: "C.md", content: "# C", mtime: 3.0})

      body = json_response(conn3, 402)
      assert body["error"] == "limit_exceeded"
      assert body["reason"] == "notes_cap_exceeded"
      assert body["limit_key"] == "notes_cap"
      assert body["limit"] == 2
      assert body["current"] == 2
    end

    test "a note whose folder would pass folders_cap is 402, on both routes", ctx do
      insert(:user_limit_override, user: ctx.user, key: "folders_cap", value: %{"v" => 0})
      new = post(ctx.conn, "/api/notes", %{path: "F/A.md", content: "a", mtime: 1.0})
      append = post(ctx.conn, "/api/notes/append", %{path: "F/B.md", text: "x"})

      for conn <- [new, append] do
        body = json_response(conn, 402)
        assert %{"reason" => "folders_cap_exceeded", "limit_key" => "folders_cap"} = body
        assert %{"limit" => 0, "current" => 0} = body
      end
    end

    # Append-as-create past the cap used to reach the changeset clause and 500.
    test "append-as-create past the cap returns 402, not 500", %{conn: conn, user: user} do
      insert(:user_limit_override, user: user, key: "notes_cap", value: %{"v" => 1})
      post(conn, "/api/notes", %{path: "A.md", content: "# A", mtime: 1.0})

      body = conn |> post("/api/notes/append", %{path: "New.md", text: "x"}) |> json_response(402)
      assert body["reason"] == "notes_cap_exceeded"
      assert body["limit"] == 1
    end

    test "permits updates to existing notes after cap is hit", %{conn: conn, user: user} do
      insert(:user_limit_override, user: user, key: "notes_cap", value: %{"v" => 1})

      v1 = conn |> post("/api/notes", %{path: "A.md", content: "# A v1", mtime: 1.0})
      base = json_response(v1, 200)["note"]["content_hash"]

      # Updating A is fine — only NEW notes are gated
      conn2 =
        post(conn, "/api/notes", %{path: "A.md", content: "# A v2", mtime: 2.0, base_hash: base})

      assert %{"note" => _} = json_response(conn2, 200)
    end
  end

  # A base_hash says "I am editing the version I read". With no live note at the
  # path (a folder rename moved it), that edit has nothing to apply to: it must
  # be refused, not turned into a create that resurrects the old folder (E7).
  describe "POST /notes with base_hash at a path renamed away" do
    test "409 stale_base, no new row, the moved note unchanged",
         %{conn: conn, user: user, vault: vault} do
      seeded = post(conn, "/api/notes", %{path: "A/sub/n.md", content: "# n v1", mtime: 1.0})
      %{"id" => id, "content_hash" => base} = json_response(seeded, 200)["note"]

      assert {:ok, 1} = Engram.Notes.rename_folder(user, vault, "A", "B")

      stale =
        post(conn, "/api/notes", %{
          path: "A/sub/n.md",
          content: "# n v2",
          mtime: 2.0,
          base_hash: base
        })

      assert json_response(stale, 409) == %{"conflict" => true, "reason" => "stale_base"}
      assert json_response(get(conn, "/api/notes/A/sub/n.md"), 404)

      moved = json_response(get(conn, "/api/notes/B/sub/n.md"), 200)
      assert moved["id"] == id
      assert moved["content"] == "# n v1"
      assert moved["content_hash"] == base

      live =
        from(n in Engram.Notes.Note,
          where: n.vault_id == ^vault.id and n.kind == "note" and is_nil(n.deleted_at)
        )

      assert {:ok, 1} =
               Engram.Repo.with_tenant(user.id, fn -> Engram.Repo.aggregate(live, :count) end)
    end

    test "control: no base_hash at a never-used path still creates", %{conn: conn} do
      created = post(conn, "/api/notes", %{path: "Fresh/new.md", content: "# new", mtime: 1.0})

      assert %{"note" => %{"path" => "Fresh/new.md", "version" => 1}} =
               json_response(created, 200)
    end
  end

  # #3482: two notes made from one template have the same content_hash, so when
  # one is renamed onto the other's old path the base matches the wrong note.
  describe "POST /notes with id and base_hash when another note took the path" do
    setup %{conn: conn} do
      mine = seed(conn, "Mine.md")
      other = seed(conn, "Other.md")
      assert mine["content_hash"] == other["content_hash"]
      rename(conn, "Mine.md", "Moved.md")
      rename(conn, "Other.md", "Mine.md")
      %{mine: mine, other: other}
    end

    test "409 with the note that is there, neither note changed", ctx do
      body = save(ctx.conn, ctx.mine, %{id: ctx.mine["id"]}) |> json_response(409)

      assert %{"conflict" => true, "server_note" => server} = body
      assert server["id"] == ctx.other["id"]
      assert server["path"] == "Mine.md"
      assert server["content"] == "# T"
      assert server["content_hash"] == ctx.other["content_hash"]
      assert_unchanged(ctx)
    end

    test "409 for the plugin too, and for an id in upper case", ctx do
      id = String.upcase(ctx.mine["id"])
      assert ctx.conn |> as_plugin() |> save(ctx.mine, %{id: id}) |> json_response(409)
      assert_unchanged(ctx)
    end

    test "409 when the sent text is what the other note already holds", ctx do
      attrs = %{id: ctx.mine["id"], content: "# T"}
      body = save(ctx.conn, ctx.mine, attrs) |> json_response(409)
      assert body["server_note"]["id"] == ctx.other["id"]
    end

    test "409 when the named note was deleted, and it stays deleted", ctx do
      assert ctx.conn |> delete("/api/notes/Moved.md") |> json_response(200)
      body = save(ctx.conn, ctx.mine, %{id: ctx.mine["id"]}) |> json_response(409)

      assert body["server_note"]["id"] == ctx.other["id"]
      assert ctx.conn |> get("/api/notes/Moved.md") |> json_response(404)
      assert read(ctx.conn, "Mine.md")["content"] == "# T"
    end

    test "the id of the note at the path saves", ctx do
      saved = save(ctx.conn, ctx.other, %{id: ctx.other["id"]}) |> json_response(200)
      assert saved["note"]["id"] == ctx.other["id"]
      assert read(ctx.conn, "Mine.md")["content"] == "# T edited"
    end

    test "no id, or one that names no note here, saves as before", ctx do
      # The plugin mints an id when it lost its own, and adopts the reply's.
      for {id, n} <- Enum.with_index([nil, "", "not-a-uuid", UUIDv7.generate()]) do
        base = read(ctx.conn, "Mine.md")
        saved = save(ctx.conn, base, %{id: id, content: "# T #{n}"}) |> json_response(200)
        assert saved["note"]["id"] == ctx.other["id"]
        assert read(ctx.conn, "Mine.md")["content"] == "# T #{n}"
      end
    end

    # A copied vault folder keeps the ids of the vault it was copied from.
    test "an id of a note in the user's other vault is ignored", %{user: user} = ctx do
      insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
      {:ok, vault2, _} = Engram.Vaults.register_vault(user, "Second", Ecto.UUID.generate())

      {:ok, elsewhere} =
        Engram.Notes.upsert_note(user, vault2, %{"path" => "Mine.md", "content" => "# T"},
          actor: "api"
        )

      saved = save(ctx.conn, ctx.other, %{id: elsewhere.id}) |> json_response(200)
      assert saved["note"]["id"] == ctx.other["id"]
    end

    test "an id without base_hash is ignored, as before", ctx do
      body = %{path: "Mine.md", content: "# T edited", mtime: 2.0, id: ctx.mine["id"]}
      saved = ctx.conn |> as_plugin() |> post("/api/notes", body) |> json_response(200)
      assert saved["note"]["id"] == ctx.other["id"]
    end

    test "a free path answers as before: the live note the id names", ctx do
      attrs = %{id: ctx.mine["id"], path: "Free.md"}
      body = save(ctx.conn, ctx.mine, attrs) |> json_response(409)
      assert body["server_note"]["id"] == ctx.mine["id"]
      assert ctx.conn |> get("/api/notes/Free.md") |> json_response(404)
    end

    defp seed(conn, path) do
      body = %{path: path, content: "# T", mtime: 1.0}
      conn |> post("/api/notes", body) |> json_response(200) |> Map.fetch!("note")
    end

    defp rename(conn, from, to) do
      body = %{old_path: from, new_path: to}
      assert conn |> post("/api/notes/rename", body) |> json_response(200)
    end

    # A save to `Mine.md` that read `note`.
    defp save(conn, note, attrs) do
      body = %{path: "Mine.md", content: "# T edited", mtime: 2.0}

      post(
        conn,
        "/api/notes",
        body |> Map.put(:base_hash, note["content_hash"]) |> Map.merge(attrs)
      )
    end

    defp read(conn, path), do: conn |> get("/api/notes/#{path}") |> json_response(200)

    defp assert_unchanged(%{conn: conn, mine: mine, other: other}) do
      assert %{"id" => mine_id, "content" => "# T"} = read(conn, "Moved.md")
      assert %{"id" => other_id, "content" => "# T"} = read(conn, "Mine.md")
      assert {mine_id, other_id} == {mine["id"], other["id"]}
    end
  end

  # ---------------------------------------------------------------------------
  # POST /notes/rename
  # ---------------------------------------------------------------------------

  describe "POST /notes/rename" do
    test "returns 409 when target path exists", %{conn: conn} do
      post(conn, "/api/notes", %{path: "a.md", content: "# A", mtime: 1_000.0})
      post(conn, "/api/notes", %{path: "b.md", content: "# B", mtime: 1_000.0})

      conn2 = post(conn, "/api/notes/rename", %{old_path: "a.md", new_path: "b.md"})
      assert json_response(conn2, 409) == %{"error" => "conflict"}

      # Original still readable
      conn3 = get(conn, "/api/notes/a.md")
      assert %{"path" => "a.md"} = json_response(conn3, 200)
    end

    test "returns 404 when source path does not exist", %{conn: conn} do
      conn2 = post(conn, "/api/notes/rename", %{old_path: "missing.md", new_path: "new.md"})
      assert json_response(conn2, 404) == %{"error" => "not found"}
    end
  end

  # Free-tier launch §4.5 — standardized 402 shape via LimitResponse.halt/5
  describe "POST /api/notes — Free tier notes_cap exceeded" do
    setup %{conn: conn} do
      user =
        insert(:user, free_tier_accepted_at: DateTime.utc_now(), suspended_at: nil)

      _vault = insert(:vault, user: user, is_default: true)
      {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "ft-test-key")
      lift_api_rps_cap!(user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      # Fast-set the maintained meter to the Free-tier default cap (2_000)
      # instead of inserting 2k real notes. Limit enforcement reads
      # UsageMeters.notes_count/1, so this is the only state the resolver
      # cares about for the 402 branch.
      :ok = Engram.UsageMeters.inc_notes_count(user.id, 2_000)

      authed = put_req_header(conn, "authorization", "Bearer #{api_key}")
      %{conn: authed, user: user}
    end

    test "returns standardized 402 shape", %{conn: conn} do
      payload = %{"path" => "new.md", "content" => "x", "mtime" => 1_000.0}
      conn = post(conn, ~p"/api/notes", payload)
      body = json_response(conn, 402)
      assert body["error"] == "limit_exceeded"
      assert body["reason"] == "notes_cap_exceeded"
      assert body["tier"] == "free"
      assert body["limit_key"] == "notes_cap"
      assert body["limit"] == 2_000
      assert body["current"] == 2_000
      assert body["upgrade_url"] =~ "/#settings/billing"
    end
  end

  # Free-tier launch §5.2 — ex-Pro user reverted to Free with notes > cap.
  # The resolver MUST gate writes that create new notes only. Reads, updates,
  # and deletes stay open so over-limit users can prune below the cap without
  # being held hostage. This pins behavior against accidental future
  # tightening of the resolver to apply 402 across all verbs.
  describe "ex-Pro user reverted to Free with notes > limit (§5.2)" do
    setup %{conn: conn} do
      user =
        insert(:user, free_tier_accepted_at: DateTime.utc_now(), suspended_at: nil)

      vault = insert(:vault, user: user, is_default: true)
      {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "ex-pro-test-key")
      lift_api_rps_cap!(user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)

      # Simulate a user well over the Free-tier 2_000-note cap (e.g. they
      # were Pro, hit 12k notes, then subscription.canceled flipped them
      # back to Free). The resolver reads UsageMeters.notes_count/1, so
      # fast-setting the meter is enough — we don't need to materialize
      # 12k Note rows.
      :ok = Engram.UsageMeters.inc_notes_count(user.id, 12_000)

      authed = put_req_header(conn, "authorization", "Bearer #{api_key}")
      %{conn: authed, user: user, vault: vault}
    end

    test "GET /api/notes/*path still reads an existing note (read allowed)",
         %{conn: conn, user: user, vault: vault} do
      _note = Engram.Fixtures.insert_note!(user, vault, %{path: "Existing.md"})

      conn = get(conn, ~p"/api/notes/Existing.md")
      body = json_response(conn, 200)
      assert body["path"] == "Existing.md"
    end

    test "POST /api/notes for a NEW path → 402 with notes_cap_exceeded",
         %{conn: conn} do
      conn =
        post(conn, ~p"/api/notes", %{"path" => "brand-new.md", "content" => "x", "mtime" => 1.0})

      body = json_response(conn, 402)
      assert body["reason"] == "notes_cap_exceeded"
      assert body["tier"] == "free"
    end

    test "POST /api/notes for an EXISTING path → 200 (update allowed)",
         %{conn: conn, user: user, vault: vault} do
      _note = Engram.Fixtures.insert_note!(user, vault, %{path: "Editable.md"})
      {:ok, current} = Engram.Notes.get_note(user, vault, "Editable.md")

      conn =
        post(conn, ~p"/api/notes", %{
          "path" => "Editable.md",
          "content" => "# edited",
          "mtime" => 2_000.0,
          "base_hash" => current.content_hash
        })

      assert %{"note" => _} = json_response(conn, 200)
    end

    test "DELETE /api/notes/*path → 200 (delete allowed for pruning below cap)",
         %{conn: conn, user: user, vault: vault} do
      _note = Engram.Fixtures.insert_note!(user, vault, %{path: "Prunable.md"})

      conn = delete(conn, ~p"/api/notes/Prunable.md")
      assert %{"deleted" => true} = json_response(conn, 200)
    end
  end

  # Models the reachable "facade lags the doc" state from #1159: the CRDT state
  # stays intact while `notes.content` materializes as empty. Encrypting "" via
  # the same helper the write path uses keeps the AAD binding valid, so this is
  # a genuine row shape rather than a corrupted one (a NULL ciphertext would
  # decrypt to nil and exercise a different branch).
  defp blank_facade_content!(user, note_id) do
    {:ok, enc} = Engram.Crypto.encrypt_note_fields(%{content: "", title: "stale"}, user, note_id)

    Engram.Fixtures.write_note_body!(note_id,
      content_ciphertext: enc.content_ciphertext,
      content_nonce: enc.content_nonce
    )

    # Content is read from `note_bodies`; app writers keep it in step.
    :ok
  end
end
