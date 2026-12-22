defmodule Engram.SearchTest do
  use Engram.DataCase, async: false

  import Engram.QdrantFilterView

  import Bitwise, only: [bxor: 2]
  import Engram.Fixtures, only: [insert_chunk!: 3, insert_chunk!: 4, insert_note!: 3]
  import Mox

  alias Engram.QdrantStub
  alias Engram.Search

  setup :verify_on_exit!

  setup do
    bypass = Bypass.open()
    Engram.QdrantStub.stub_retrieve(bypass)
    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)
    # Search reads the collection info for its `n` index (`Qdrant.n_filterable?/1`).
    Engram.QdrantStub.stub_healthy(bypass)

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    vault = insert(:vault, user: user)
    %{bypass: bypass, user: user, vault: vault}
  end

  describe "search/4" do
    test "returns results from Qdrant", %{bypass: bypass, user: user, vault: vault} do
      # Qdrant's own scores: the S1 name leg would also rank this note (its
      # filename is the query) and RRF-fuse it, doubling the score.
      Engram.ServiceConfig.put_override(:name_terms_search, false)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn ["iron panel"], _opts ->
        {:ok, [List.duplicate(0.1, 3)]}
      end)

      # Search keys each hit on its chunk row; the note row gives the path.
      note = insert_note!(user, vault, %{path: "Health/Iron Panel.md", tags: ["health"]})
      point_id = insert_chunk!(user, note, Ecto.UUID.generate())

      {:ok, enc} =
        Engram.Crypto.encrypt_qdrant_payload(
          %{text: "Ferritin levels.", title: "Iron Panel", heading_path: "Iron Panel"},
          user,
          "engram_notes",
          point_id
        )

      qdrant_result = %{
        "result" => [
          %{
            "id" => point_id,
            "score" => 0.95,
            "payload" => %{
              "text" => enc.text,
              "title" => enc.title,
              "heading_path" => enc.heading_path,
              "text_nonce" => enc.text_nonce,
              "title_nonce" => enc.title_nonce,
              "heading_path_nonce" => enc.heading_path_nonce,
              "aad_version" => enc.aad_version,
              "source_path" => "Health/Iron Panel.md",
              "tags" => ["health"],
              "user_id" => to_string(user.id),
              "vault_id" => to_string(vault.id)
            }
          }
        ]
      }

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(QdrantStub.batch(conn, qdrant_result)))
        end
      )

      assert {:ok, results} = Search.search(user, vault, "iron panel")
      assert length(results) == 1
      assert hd(results).score == QdrantStub.rrf(0)
      assert hd(results).source_path == "Health/Iron Panel.md"
      assert hd(results).text == "Ferritin levels."
    end

    # The 2x pass's rollback: the flag is off while the vault still holds 4 KB
    # chunks. The hit's own stamp says how long an ordinary chunk is.
    test "with chunk_2x off, a 4 KB hit is whole in a note at 6 and a window in one at 5",
         %{bypass: bypass, user: user, vault: vault} do
      stub(Engram.MockEmbedder, :embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)
      refute Engram.ServiceConfig.get(:chunk_2x, false)
      text = String.duplicate("a", 4_096)

      points =
        for version <- [6, 5] do
          note = insert_note!(user, vault, %{path: "V#{version}.md"})

          Repo.with_tenant!(user.id, fn ->
            Repo.update_all(from(n in Engram.Notes.Note, where: n.id == ^note.id),
              set: [chunker_version: version]
            )
          end)

          id = insert_chunk!(user, note, Ecto.UUID.generate())
          fields = %{text: text, title: "V", heading_path: "H"}
          {:ok, enc} = Engram.Crypto.encrypt_qdrant_payload(fields, user, "engram_notes", id)

          payload =
            Map.merge(enc, %{user_id: to_string(user.id), vault_id: to_string(vault.id)})

          %{"id" => id, "score" => 0.9, "payload" => payload}
        end

      Bypass.expect(bypass, "POST", "/collections/engram_notes/points/query/batch", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(QdrantStub.batch(conn, %{"result" => points}))
        )
      end)

      for group? <- [false, true] do
        assert {:ok, hits} = Search.search(user, vault, "q", group_by_note: group?)

        assert Map.new(hits, &{&1.source_path, String.length(&1.text)}) ==
                 %{"V6.md" => 4_096, "V5.md" => 1_500}
      end
    end

    test "#727: invalid UTF-8 in a stored chunk is scrubbed so the result is JSON-safe",
         %{bypass: bypass, user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts, _opts -> {:ok, [List.duplicate(0.1, 3)]} end)

      # A multibyte char (`–` = <<0xE2,0x80,0x93>>) truncated to its lead byte —
      # the prod corruption that crashed Jason.encode with a 500. Encryption is
      # byte-preserving, so the invalid byte survives decrypt.
      bad_text = "PRs #71" <> <<0xE2>> <> "#85 ferritin"
      # The title is the note row's; the text comes from the payload fallback.
      note = insert_note!(user, vault, %{path: "Health/Iron.md", title: "Iron" <> <<0xE2>>})
      point_id = insert_chunk!(user, note, Ecto.UUID.generate())

      {:ok, enc} =
        Engram.Crypto.encrypt_qdrant_payload(
          %{text: bad_text, title: "Iron" <> <<0xE2>>, heading_path: "Iron Panel"},
          user,
          "engram_notes",
          point_id
        )

      qdrant_result = %{
        "result" => [
          %{
            "id" => point_id,
            "score" => 0.9,
            "payload" => %{
              "text" => enc.text,
              "title" => enc.title,
              "heading_path" => enc.heading_path,
              "text_nonce" => enc.text_nonce,
              "title_nonce" => enc.title_nonce,
              "heading_path_nonce" => enc.heading_path_nonce,
              "aad_version" => enc.aad_version,
              "source_path" => "Health/Iron.md",
              "tags" => ["health"],
              "user_id" => to_string(user.id),
              "vault_id" => to_string(vault.id)
            }
          }
        ]
      }

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(QdrantStub.batch(conn, qdrant_result)))
        end
      )

      assert {:ok, [result]} = Search.search(user, vault, "iron panel")
      assert String.valid?(result.text)
      assert String.valid?(result.title)
      # The whole result must encode — this is what 500'd before the fix.
      assert {:ok, _json} = Jason.encode(result)
      assert result.text =~ "PRs #71"
    end

    test "#590: rehydrates source_path/tags from PG when payload omits them",
         %{bypass: bypass, user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts, _opts -> {:ok, [List.duplicate(0.1, 3)]} end)

      # A real note carries the canonical path/tags; the Qdrant payload no
      # longer does (#590). The chunk row maps the point id back to the note.
      {:ok, note} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Health/iron.md",
            "content" => "---\ntags: [labs]\n---\n# Iron\n\nFerritin levels.",
            "mtime" => 1_000.0
          },
          actor: "api"
        )

      point_id = insert_chunk!(user, note, Ecto.UUID.generate())

      {:ok, enc} =
        Engram.Crypto.encrypt_qdrant_payload(
          %{text: "Ferritin levels.", title: "Iron", heading_path: "Iron"},
          user,
          "engram_notes",
          point_id
        )

      qdrant_result = %{
        "result" => [
          %{
            "id" => point_id,
            "score" => 0.9,
            "payload" => %{
              "text" => enc.text,
              "title" => enc.title,
              "heading_path" => enc.heading_path,
              "text_nonce" => enc.text_nonce,
              "title_nonce" => enc.title_nonce,
              "heading_path_nonce" => enc.heading_path_nonce,
              "aad_version" => enc.aad_version,
              "user_id" => to_string(user.id),
              "vault_id" => to_string(vault.id)
              # NB: no "source_path", no "tags" — that's the #590 fix.
            }
          }
        ]
      }

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(QdrantStub.batch(conn, qdrant_result)))
        end
      )

      assert {:ok, [result]} = Search.search(user, vault, "iron")
      assert result.source_path == "Health/iron.md"
      assert result.tags == ["labs"]
    end

    # A rename only repaths the points' HMACs (`Indexing.repath_points/2`), so
    # a title derived from the filename stayed frozen in the payload and search
    # showed the OLD name. The title now comes from the note row, like the path.
    test "title comes from the note row, not the (possibly stale) payload",
         %{bypass: bypass, user: user, vault: vault} do
      note = insert_note_with_chunk(user, vault, "Health/new-name.md", "Ferritin levels.")

      {:ok, enc} =
        Engram.Crypto.encrypt_qdrant_payload(
          %{text: "Ferritin levels.", title: "old-name", heading_path: ""},
          user,
          "engram_notes",
          note.point_id
        )

      expect_one_point(bypass, note.point_id, user, vault, %{
        "text" => enc.text,
        "title" => enc.title,
        "heading_path" => enc.heading_path,
        "text_nonce" => enc.text_nonce,
        "title_nonce" => enc.title_nonce,
        "heading_path_nonce" => enc.heading_path_nonce,
        "aad_version" => enc.aad_version
      })

      assert {:ok, [result]} = Search.search(user, vault, "iron")
      assert result.title == "new-name"
    end

    # Expand step for dropping the per-point title: a point written without one
    # must still decrypt and answer, not vanish as :decrypt_failed.
    test "a point with no title in its payload still answers",
         %{bypass: bypass, user: user, vault: vault} do
      note = insert_note_with_chunk(user, vault, "Health/iron.md", "# Iron\n\nFerritin.")

      {:ok, enc} =
        Engram.Crypto.encrypt_qdrant_payload(
          %{text: "Ferritin.", title: nil, heading_path: "Iron"},
          user,
          "engram_notes",
          note.point_id
        )

      expect_one_point(bypass, note.point_id, user, vault, %{
        "text" => enc.text,
        "heading_path" => enc.heading_path,
        "text_nonce" => enc.text_nonce,
        "heading_path_nonce" => enc.heading_path_nonce,
        "aad_version" => enc.aad_version
      })

      assert {:ok, [result]} = Search.search(user, vault, "iron")
      assert result.title == "Iron"
      assert result.text == "Ferritin."
    end

    # #1608: rehydration joined notes with no deleted_at filter, and a hit it
    # could not fill in was kept anyway, so a deleted note's surviving points
    # kept answering searches.
    test "#1608: drops a hit whose note is soft-deleted",
         %{bypass: bypass, user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts, _opts -> {:ok, [List.duplicate(0.1, 3)]} end)

      {:ok, note} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Health/gone.md",
            "content" => "# Gone\n\nFerritin levels.",
            "mtime" => 1_000.0
          },
          actor: "api"
        )

      point_id = insert_chunk!(user, note, Ecto.UUID.generate())

      Engram.Repo.update_all(
        from(n in Engram.Notes.Note, where: n.id == ^note.id),
        [set: [deleted_at: DateTime.utc_now()]],
        skip_tenant_check: true
      )

      {:ok, enc} =
        Engram.Crypto.encrypt_qdrant_payload(
          %{text: "Ferritin levels.", title: "Gone", heading_path: "Gone"},
          user,
          "engram_notes",
          point_id
        )

      qdrant_result = %{
        "result" => [
          %{
            "id" => point_id,
            "score" => 0.9,
            "payload" => %{
              "text" => enc.text,
              "title" => enc.title,
              "heading_path" => enc.heading_path,
              "text_nonce" => enc.text_nonce,
              "title_nonce" => enc.title_nonce,
              "heading_path_nonce" => enc.heading_path_nonce,
              "aad_version" => enc.aad_version,
              "user_id" => to_string(user.id),
              "vault_id" => to_string(vault.id)
            }
          }
        ]
      }

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(QdrantStub.batch(conn, qdrant_result)))
        end
      )

      assert {:ok, []} = Search.search(user, vault, "ferritin")
    end

    # Dropping deleted hits AFTER the MMR pass shrinks the page: the deleted
    # one occupied a slot in the top-K and nothing backfilled it from the pool.
    test "#1608: a deleted hit does not shrink the page below the limit",
         %{bypass: bypass, user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts, _opts -> {:ok, [List.duplicate(0.1, 3)]} end)

      [live_a, deleted, live_c] =
        for name <- ~w(alpha beta gamma) do
          {:ok, note} =
            Engram.Notes.upsert_note(
              user,
              vault,
              %{
                "path" => "Health/#{name}.md",
                "content" => "# #{name}\n\nFerritin levels.",
                "mtime" => 1_000.0
              },
              actor: "api"
            )

          %{note: note, point_id: insert_chunk!(user, note, Ecto.UUID.generate())}
        end

      Engram.Repo.update_all(
        from(n in Engram.Notes.Note, where: n.id == ^deleted.note.id),
        [set: [deleted_at: DateTime.utc_now()]],
        skip_tenant_check: true
      )

      results =
        [live_a, deleted, live_c]
        |> Enum.zip([0.95, 0.9, 0.85])
        |> Enum.map(fn {%{point_id: point_id}, score} ->
          {:ok, enc} =
            Engram.Crypto.encrypt_qdrant_payload(
              %{text: "Ferritin levels.", title: "t", heading_path: "t"},
              user,
              "engram_notes",
              point_id
            )

          %{
            "id" => point_id,
            "score" => score,
            "payload" => %{
              "text" => enc.text,
              "title" => enc.title,
              "heading_path" => enc.heading_path,
              "text_nonce" => enc.text_nonce,
              "title_nonce" => enc.title_nonce,
              "heading_path_nonce" => enc.heading_path_nonce,
              "aad_version" => enc.aad_version,
              "user_id" => to_string(user.id),
              "vault_id" => to_string(vault.id)
            }
          }
        end)

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(QdrantStub.batch(conn, %{"result" => results}))
          )
        end
      )

      assert {:ok, hits} = Search.search(user, vault, "ferritin", limit: 2)

      assert length(hits) == 2, "the live third candidate must backfill the deleted one's slot"
      refute Enum.any?(hits, &(&1.source_path == "Health/beta.md"))
    end

    test "includes vault_id filter in Qdrant request", %{bypass: bypass, user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)
        conditions = legacy_view(decoded["filter"]["must"])
        keys = Enum.map(conditions, & &1["key"])
        assert "vault_id" in keys

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result": []}))
      end)

      assert {:ok, []} = Search.search(user, vault, "query", mode: :vector)
    end

    # R3a: folder, tags, type and dates resolve in Postgres; Qdrant is sent
    # the tenant (and note ids), never a payload condition.
    test "folder, tags, type and dates send no payload condition",
         %{bypass: bypass, user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        filter = inspect(Jason.decode!(body)["filter"])

        for key <- ~w(folder_hmac tags_hmac type_hmac fm_timestamp fm_created p f g y up cr fa),
            do: refute(filter =~ ~s("#{key}"), key)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result": []}))
      end)

      assert {:ok, []} =
               Search.search(user, vault, "query",
                 folder: "Health",
                 tags: ["health"],
                 type: "Playbook",
                 updated_after: ~U[2026-01-01 00:00:00Z],
                 mode: :vector
               )
    end

    # An empty tag list (MCP `"tags": []`, REST `tags[]=` which Plug decodes
    # as `[""]`) is no tag filter, on every layout. Under v5 with legacy off
    # it used to send the legacy `tags_hmac` key, which v3 has no index for.
    test "empty tags (MCP [] and REST [\"\"]) add no tag condition, legacy off",
         %{bypass: bypass, user: user, vault: vault} do
      Engram.ServiceConfig.put_override(:legacy_filter_fields, false)
      Engram.MockEmbedder |> expect(:embed_texts, 2, fn _, _ -> {:ok, [[0.1, 0.1, 0.1]]} end)
      test_pid = self()

      Bypass.expect(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:must, Jason.decode!(body)["filter"]["must"]})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result": []}))
      end)

      mcp = Keyword.put(Engram.MCP.Handlers.build_search_opts(%{"tags" => []}), :mode, :vector)

      for opts <- [mcp, [tags: [""], mode: :vector]] do
        assert {:ok, []} = Search.search(user, vault, "query", opts)
        assert_receive {:must, must}
        keys = must |> inspect()
        refute keys =~ "tags_hmac"
        refute keys =~ ~s("g")
      end
    end

    test "user without DEK returns empty result for filtered search instead of crashing",
         %{bypass: bypass} do
      # Brand-new user — no notes upserted, no DEK provisioned. Mirrors the
      # multi-tenant edge case fixed for list_folders in B.2.2.
      user_no_dek = insert(:user)
      vault = insert(:vault, user: user_no_dek)

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/query", fn _ ->
        flunk("Qdrant must not be queried when caller has no DEK and supplied folder/tags/type")
      end)

      assert {:ok, []} = Search.search(user_no_dek, vault, "query", folder: "Health")
      assert {:ok, []} = Search.search(user_no_dek, vault, "query", tags: ["x"])
      assert {:ok, []} = Search.search(user_no_dek, vault, "query", type: "Playbook")
      # R3a: dates resolve in Postgres too, and a user with no DEK has no notes.
      assert {:ok, []} =
               Search.search(user_no_dek, vault, "query", updated_after: ~U[2026-01-01 00:00:00Z])
    end

    test "user without DEK gets no match with the n index present too", %{bypass: bypass} do
      user_no_dek = insert(:user)
      vault = insert(:vault, user: user_no_dek)
      Engram.Cache.clear_local(:note_id_filter)
      on_exit(fn -> Engram.Cache.clear_local(:note_id_filter) end)

      Bypass.stub(bypass, "GET", "/collections/engram_notes", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{result: %{"payload_schema" => %{"n" => %{}}}, status: "ok"})
        )
      end)

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/query", fn _ ->
        flunk("Qdrant must not be queried when caller has no DEK")
      end)

      assert {:ok, []} = Search.search(user_no_dek, vault, "query", tags: ["x"])
    end

    test "returns error when embedder fails", %{user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:error, :unavailable} end)

      # Dense-only: the hybrid default degrades to keyword instead (below).
      assert {:error, _} = Search.search(user, vault, "iron panel", mode: :vector)
    end

    test "a failed search logs one bounded line and emits a counter event",
         %{user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:error, :unavailable} end)

      ref = make_ref()
      test_pid = self()
      handler = "search-failed-#{inspect(ref)}"

      :telemetry.attach(
        handler,
        [:engram, :search, :failed],
        fn _event, measurements, meta, _ -> send(test_pid, {ref, measurements, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :unavailable} =
                   Search.search(user, vault, "secret iron panel",
                     mode: :vector,
                     surface: "mcp"
                   )
        end)

      assert log =~ "search failed"
      # The query embed (Voyage) failed, not the dense store (Qdrant).
      assert log =~ "store=embed"
      assert log =~ "reason=unavailable"
      assert log =~ "error_class=atom"
      assert log =~ "surface=mcp"
      refute log =~ "secret iron panel"
      assert length(Regex.scan(~r/search failed/, log)) == 1

      assert_received {^ref, %{count: 1}, %{store: :embed, reason: "unavailable"}}
    end

    # A busy refusal is load shedding that `Engram.Search.Gate` already logs
    # and counts: logging it again as a failure doubles the warn lines
    # exactly when the box is overloaded.
    test "a busy refusal is not logged as a failed search", %{user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ ->
        raise "Finch was unable to provide a connection within the timeout"
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :search_busy} = Search.search(user, vault, "iron", mode: :vector)
        end)

      assert log =~ "pool busy"
      refute log =~ "search failed"
    end

    test "a keyword_degraded error is not double-logged (Tantivy already reports it)",
         %{user: user, vault: vault} do
      Engram.KeywordStoreRecorder.install(fail: :keyword_degraded)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :keyword_degraded} =
                   Search.search(user, vault, "iron panel", mode: :keyword)
        end)

      refute log =~ "search failed"
    end

    test "hybrid degrades (does not raise) when the transport reason is a TUPLE",
         %{bypass: bypass, user: user, vault: vault} do
      # Mint/Req surface TLS failures as tuples, e.g.
      # {:tls_alert, {:handshake_failure, ~c"..."}}. The degrade branch labels
      # the reason for telemetry + logging, and interpolating a tuple raises
      # Protocol.UndefinedError — which would 500 the request from inside the
      # handler whose whole job is to keep the search alive. Atom reasons never
      # exercised this.
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ ->
        {:error, %Req.TransportError{reason: {:tls_alert, {:handshake_failure, ~c"bad"}}}}
      end)

      # The degrade path falls through to the keyword (sparse) leg.
      Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{"result" => %{"points" => []}}))
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          # Before the fix this raised Protocol.UndefinedError inside the very
          # branch whose job is to keep the search alive.
          assert {:ok, []} = Search.search(user, vault, "iron panel", mode: :hybrid)
        end)

      # …and that it labelled the tuple reason instead of interpolating it.
      assert log =~ "degraded to keyword-only"
      assert log =~ "reason=transport_other"
    end

    test "fetches 4x candidates when reranker is configured", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      # Configure Jina reranker via behaviour
      jina_bypass = Bypass.open()
      Application.put_env(:engram, :reranker, Engram.Rerankers.Jina)
      Application.put_env(:engram, :jina_url, "http://localhost:#{jina_bypass.port}")

      # Grant reranker_enabled — pricing-v2 §G now gates rerank per-plan.
      insert(:user_limit_override,
        user: user,
        key: "reranker_enabled",
        value: %{"v" => true}
      )

      on_exit(fn ->
        Application.put_env(:engram, :reranker, Engram.Rerankers.None)
        Application.delete_env(:engram, :jina_url)
      end)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      results =
        for i <- 0..3 do
          note = insert_note!(user, vault, %{path: "test/note#{i}.md", title: "Note #{i}"})
          qid = insert_chunk!(user, note, Ecto.UUID.generate(), text: "Result #{i}")
          %{"id" => qid, "score" => 0.9 - i * 0.1}
        end

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          decoded = Jason.decode!(body)
          # With limit=2, should request 4x = 8, but min 20
          assert Enum.map(decoded["searches"], & &1["limit"]) == [20, 20]

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(QdrantStub.batch(conn, %{"result" => results}))
          )
        end
      )

      Bypass.expect_once(jina_bypass, "POST", "/rerank", fn conn ->
        resp = %{
          "results" => [
            %{"index" => 3, "relevance_score" => 0.99},
            %{"index" => 0, "relevance_score" => 0.80},
            %{"index" => 1, "relevance_score" => 0.50},
            %{"index" => 2, "relevance_score" => 0.30}
          ]
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(resp))
      end)

      # diversity: 0.0 disables MMR so the Qdrant stub doesn't need to supply
      # dense vectors — this test is specifically about reranker 4x over-fetch,
      # not MMR candidate selection.
      assert {:ok, results} = Search.search(user, vault, "test query", limit: 2, diversity: 0.0)
      assert length(results) == 2
      # Result 3 should be first (highest reranker score)
      assert hd(results).source_path == "test/note3.md"
    end

    test "skips rerank for Free user even when reranker is globally configured (§G)",
         %{bypass: bypass, user: user, vault: vault} do
      # Globally configure a Jina reranker — but DO NOT grant the user the
      # reranker_enabled feature flag. Pricing-v2 §G demands per-plan gating
      # on the server, not just client-side opt-in.
      jina_bypass = Bypass.open()
      Application.put_env(:engram, :reranker, Engram.Rerankers.Jina)
      Application.put_env(:engram, :jina_url, "http://localhost:#{jina_bypass.port}")

      on_exit(fn ->
        Application.put_env(:engram, :reranker, Engram.Rerankers.None)
        Application.delete_env(:engram, :jina_url)
      end)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      note = insert_note!(user, vault, %{path: "test/free.md", title: "Plain"})

      result = %{
        "id" => insert_chunk!(user, note, Ecto.UUID.generate(), text: "Plain"),
        "score" => 0.5
      }

      # Free user → reranker_enabled=false → fetch_limit should equal the
      # requested limit (2), NOT 4× / @min_candidates. Verifies that Qdrant
      # isn't being asked for the rerank-sized candidate set.
      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          decoded = Jason.decode!(body)
          assert Enum.map(decoded["searches"], & &1["limit"]) == [2, 2]

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(QdrantStub.batch(conn, %{"result" => [result]}))
          )
        end
      )

      # Jina MUST NOT be called for a Free user — Bypass.expect_once would
      # fail if the bypass receives a request; here we use Bypass.stub with
      # no expectation, and the test inherently fails Mox/Bypass if Jina is
      # hit (jina_bypass has no expect set up).
      # diversity: 0.0 isolates the §G reranker-skip gate from MMR (which with
      # the new 0.3 default would over-fetch candidates and require vectors in
      # the stub). This test's subject is "free user skips rerank", not MMR.
      assert {:ok, [result]} = Search.search(user, vault, "test query", limit: 2, diversity: 0.0)
      assert result.source_path == "test/free.md"
    end

    test "uses query embed model when configured", %{bypass: bypass, user: user, vault: vault} do
      Application.put_env(:engram, :query_embed_model, "voyage-4-lite")
      on_exit(fn -> Application.delete_env(:engram, :query_embed_model) end)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn ["test query"], opts ->
        assert opts[:model] == "voyage-4-lite"
        assert opts[:purpose] == :query
        {:ok, [List.duplicate(0.1, 3)]}
      end)

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"result":[{"points":[]},{"points":[]}]}))
        end
      )

      assert {:ok, []} = Search.search(user, vault, "test query")
    end

    test "uses default embed when query model not configured", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      Application.delete_env(:engram, :query_embed_model)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn ["test query"], opts ->
        assert opts[:purpose] == :query
        {:ok, [List.duplicate(0.1, 3)]}
      end)

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"result":[{"points":[]},{"points":[]}]}))
        end
      )

      assert {:ok, []} = Search.search(user, vault, "test query")
    end

    test "returns empty list when Qdrant returns no results", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"result":[{"points":[]},{"points":[]}]}))
        end
      )

      assert {:ok, []} = Search.search(user, vault, "nothing")
    end

    test "cross-vault search returns error when feature disabled (free plan)", %{
      user: user,
      vault: vault
    } do
      # Free plan user has no plan_id; @default_limits has cross_vault_search: false
      assert user.plan_id == nil

      assert {:error, :feature_not_available} =
               Search.search(user, vault, "query", cross_vault: true)
    end

    test "allow_cross_vault bypasses the billing gate for a free-plan user (MCP path)", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      # The MCP server makes cross-vault the default on every tier, so it passes
      # allow_cross_vault: true — a free user must get PAST the gate the web path
      # still enforces (see the test above).
      assert user.plan_id == nil

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"result":[{"points":[]},{"points":[]}]}))
        end
      )

      result = Search.search(user, vault, "query", cross_vault: true, allow_cross_vault: true)
      refute result == {:error, :feature_not_available}
    end

    test "cross-vault search proceeds past billing gate when feature enabled (pro plan)", %{
      bypass: bypass,
      vault: vault
    } do
      plan = insert(:plan, limits: %{"cross_vault_search" => true})

      pro_user = insert(:user, plan_id: plan.id)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result": []}))
      end)

      result = Search.search(pro_user, vault, "query", cross_vault: true)
      refute result == {:error, :feature_not_available}
    end

    test "default (non-cross-vault) search skips billing gate for free plan user", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      # Free plan user — no cross_vault opt — should never hit the billing check
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"result":[{"points":[]},{"points":[]}]}))
        end
      )

      result = Search.search(user, vault, "query")
      refute result == {:error, :feature_not_available}
    end

    test "vault_ids: [] fails closed instead of falling through to unfiltered cross-vault",
         %{user: user} do
      # No embedder or Bypass expectation is set up: if this fell through to an
      # unfiltered cross-vault search, either the Mox or the Bypass "no stub"
      # failure would flag it — the error return alone already proves no
      # Qdrant query was built or issued.
      assert {:error, :no_accessible_vaults} =
               Search.search(user, nil, "query", cross_vault: true, vault_ids: [])
    end

    # The REST shape the `vault: nil`-only guard missed: SearchController always
    # passes the concrete vault VaultPlug resolved, and `cross_vault` is nilled
    # into `vault: nil` only LATER, inside do_search_instrumented/4. Same
    # no-stub argument as above — a return here proves no Qdrant query was built.
    test "a concrete vault plus cross_vault: true plus vault_ids: [] still fails closed",
         %{user: user, vault: vault} do
      assert {:error, :no_accessible_vaults} =
               Search.search(user, vault, "query", cross_vault: true, vault_ids: [])

      # `?cross_vault=true` arrives off request params as a STRING, which every
      # other reader treats as truthy; the guard must agree.
      assert {:error, :no_accessible_vaults} =
               Search.search(user, vault, "query", cross_vault: "true", vault_ids: [])
    end

    test "folder marker rows do not appear in search results", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      # Defense-in-depth: markers carry no content and no embedding (Task 10
      # filters them at the EmbedNote enqueue boundary), so they can never
      # legitimately reach Qdrant. This test pins the contract — create a
      # marker AND a real note in the same folder, search, assert that only
      # the real note's source_path can come back. Qdrant is mocked to return
      # exactly what the embedding pipeline would have indexed (one row for
      # the real note, none for the marker).
      {:ok, _marker} = Engram.Notes.create_folder_marker(user, vault, "Findable")

      {:ok, note} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Findable/Real.md",
            "content" => "Findable target body",
            "mtime" => 1.0
          },
          actor: "api"
        )

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      qid = insert_chunk!(user, note, Ecto.UUID.generate(), text: "Findable target body")
      qdrant_result = %{"result" => [%{"id" => qid, "score" => 0.9}]}

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(QdrantStub.batch(conn, qdrant_result)))
        end
      )

      assert {:ok, results} = Search.search(user, vault, "Findable")
      assert length(results) == 1

      Enum.each(results, fn r ->
        # Markers have no path — if one ever leaked into results, source_path
        # would be nil/empty. Pin that this never happens.
        assert r.source_path not in [nil, ""]
        refute r.source_path == "Findable"
      end)
    end
  end

  describe "search/4 diversity (MMR)" do
    # Build a Qdrant point whose dense vector is preserved (Task 5) so MMR can
    # measure inter-candidate similarity: one note `<name>.md` whose chunk row
    # holds the encrypted text, so the real decrypt path runs end-to-end.
    defp diverse_point(user, vault, name, score, vector, body) do
      note = insert_note!(user, vault, %{path: "#{name}.md", title: name})
      chunk_point(user, note, 0, score, vector, body)
    end

    defp chunk_point(user, note, pos, score, vector, body) do
      qid = insert_chunk!(user, note, Ecto.UUID.generate(), position: pos, text: body)
      %{"id" => qid, "score" => score, "vector" => %{"dense" => vector}}
    end

    test "diversity: 1.0 opt pulls in a non-top-relevance candidate", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      # Two near-duplicate high-score chunks (vector [1,0]) and two orthogonal
      # lower-score chunks (vector [0,1]). With diversity 1.0 + limit 2 MMR must
      # pick one [1,0] then jump to a [0,1] (max marginal diversity).
      points = [
        diverse_point(user, vault, "a", 0.90, [1.0, 0.0], "near dup one"),
        diverse_point(user, vault, "b", 0.89, [1.0, 0.0], "near dup two"),
        diverse_point(user, vault, "c", 0.50, [0.0, 1.0], "diverse one"),
        diverse_point(user, vault, "d", 0.40, [0.0, 1.0], "diverse two")
      ]

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          decoded = Jason.decode!(body)
          # diversity > 0 must request vectors from Qdrant.
          # The legs carry ids and scores only; vectors come with the retrieve.
          assert length(decoded["searches"]) == 2
          refute Enum.any?(decoded["searches"], &Map.has_key?(&1, "with_vector"))

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(QdrantStub.batch(conn, %{"result" => points}))
          )
        end
      )

      assert {:ok, results} = Search.search(user, vault, "q", limit: 2, diversity: 1.0)
      assert QdrantStub.last_retrieve(bypass)["with_vector"] == ["dense"]
      assert length(results) == 2
      paths = Enum.map(results, & &1.source_path)
      assert "c.md" in paths or "d.md" in paths
    end

    test "diversity is clamped to [0,1] (>1 behaves like 1.0)", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      points = [
        diverse_point(user, vault, "a", 0.90, [1.0, 0.0], "near dup one"),
        diverse_point(user, vault, "b", 0.89, [1.0, 0.0], "near dup two"),
        diverse_point(user, vault, "c", 0.50, [0.0, 1.0], "diverse one"),
        diverse_point(user, vault, "d", 0.40, [0.0, 1.0], "diverse two")
      ]

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(QdrantStub.batch(conn, %{"result" => points}))
          )
        end
      )

      assert {:ok, results} = Search.search(user, vault, "q", limit: 2, diversity: 7.5)
      paths = Enum.map(results, & &1.source_path)
      assert "c.md" in paths or "d.md" in paths
    end

    test "diversity 0 (explicit) requests no vectors", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          decoded = Jason.decode!(body)
          # diversity 0, no reranker → MMR skipped → with_vector must be absent/false.
          assert length(decoded["searches"]) == 2
          refute Enum.any?(decoded["searches"], & &1["with_vector"])

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"result":[{"points":[]},{"points":[]}]}))
        end
      )

      assert {:ok, []} = Search.search(user, vault, "q", limit: 2, diversity: 0.0)
    end

    test "default search (no diversity opt) requests with_vector: [\"dense\"] — MMR on by default",
         %{bypass: bypass, user: user, vault: vault} do
      # profile.diversity is now 30 (= 0.3) for all tiers, so a plain
      # Search.search/3 with no diversity opt activates MMR and must request
      # dense vectors from Qdrant so MMR can measure inter-candidate similarity.
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      points = [diverse_point(user, vault, "m", 0.9, [1.0, 0.0], "mmr")]

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          decoded = Jason.decode!(body)

          assert length(decoded["searches"]) == 2
          refute Enum.any?(decoded["searches"], &Map.has_key?(&1, "with_vector"))

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(QdrantStub.batch(conn, %{"result" => points}))
          )
        end
      )

      assert {:ok, [_]} = Search.search(user, vault, "q")

      assert QdrantStub.last_retrieve(bypass)["with_vector"] == ["dense"],
             "the MMR candidates' retrieve must ask for the dense vector (MMR on by default)"
    end
  end

  describe "search/4 group_by_note" do
    test "note-level MMR pulls a topically-distinct note over near-duplicate-topic notes",
         %{bypass: bypass, user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      # Discriminator between chunk-MMR and note-MMR at diversity 1.0:
      #   noteA.md has the top-scoring chunk ([1,0]) AND a second chunk pointing
      #   the orthogonal direction ([0,1]). A chunk-level MMR at limit 2 picks
      #   noteA's [1,0] chunk first, then maximizes diversity and grabs noteA's
      #   OWN [0,1] chunk — two chunks, ONE distinct note — never reaching orth.
      #   Note-MMR collapses first: noteA is one rep (best chunk, [1,0]), orth is
      #   a separate rep ([0,1]); MMR then pulls orth in. So grouping is what
      #   surfaces orth.md and yields two DISTINCT notes.
      note_a = insert_note!(user, vault, %{path: "noteA.md"})

      points = [
        chunk_point(user, note_a, 0, 0.90, [1.0, 0.0], "noteA primary"),
        chunk_point(user, note_a, 1, 0.80, [0.0, 1.0], "noteA aside"),
        diverse_point(user, vault, "orth", 0.60, [0.0, 1.0], "orthogonal")
      ]

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(QdrantStub.batch(conn, %{"result" => points}))
          )
        end
      )

      assert {:ok, reps} =
               Search.search(user, vault, "q", limit: 2, diversity: 1.0, group_by_note: true)

      paths = Enum.map(reps, & &1.source_path)
      assert length(reps) == 2
      # Exactly two DISTINCT notes (proves note-level collapse, not chunk return).
      assert length(Enum.uniq(paths)) == 2
      assert "noteA.md" in paths
      assert "orth.md" in paths
      # Rehydrate-survival lock: diversity > 0 ⇒ reps carry a non-nil vector
      # (must survive rehydrate_display_fields into collapse_to_notes).
      assert Enum.all?(reps, &(not is_nil(&1.vector)))
    end

    test "diversity 0 grouped returns top-N notes by score and requests no vectors",
         %{bypass: bypass, user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          decoded = Jason.decode!(body)
          # diversity 0 grouped → MMR skipped → no vectors fetched.
          assert length(decoded["searches"]) == 2
          refute Enum.any?(decoded["searches"], & &1["with_vector"])

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"result":[{"points":[]},{"points":[]}]}))
        end
      )

      assert {:ok, []} =
               Search.search(user, vault, "q", limit: 5, diversity: 0.0, group_by_note: true)
    end

    test "grouped over-fetch is sized to note_limit, not pre-inflated",
         %{bypass: bypass, user: user, vault: vault} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          decoded = Jason.decode!(body)
          # note_limit=5 → pool=max(5*4=20, candidate_pool=20)=20, NOT 80.
          assert Enum.map(decoded["searches"], & &1["limit"]) == [20, 20]

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"result":[{"points":[]},{"points":[]}]}))
        end
      )

      assert {:ok, []} =
               Search.search(user, vault, "q", limit: 5, diversity: 0.3, group_by_note: true)
    end
  end

  describe "search/4 with encrypted vaults" do
    setup do
      Engram.Crypto.DekCache.invalidate_all()
      user = insert(:user)
      {:ok, user} = Engram.Crypto.ensure_user_dek(user)
      enc_vault = insert(:vault, user: user)

      {:ok, user: user, enc_vault: enc_vault}
    end

    test "decrypts encrypted-vault candidates before returning results", %{
      bypass: bypass,
      user: user,
      enc_vault: vault
    } do
      # No text in the chunk row: the payload fallback decrypts the text.
      note = insert_note!(user, vault, %{path: "a.md", title: "Alpha"})
      qid = insert_chunk!(user, note, Ecto.UUID.generate())

      {:ok, enc} =
        Engram.Crypto.encrypt_qdrant_payload(
          %{text: "alpha body", title: "Alpha", heading_path: "root"},
          user,
          "engram_notes",
          qid
        )

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      qdrant_result = %{
        "result" => [
          %{
            "id" => qid,
            "score" => 0.95,
            "payload" => %{
              "text" => enc.text,
              "title" => enc.title,
              "heading_path" => enc.heading_path,
              "text_nonce" => enc.text_nonce,
              "title_nonce" => enc.title_nonce,
              "heading_path_nonce" => enc.heading_path_nonce,
              "aad_version" => enc.aad_version,
              "source_path" => "a.md",
              "tags" => [],
              "user_id" => to_string(user.id),
              "vault_id" => to_string(vault.id)
            }
          }
        ]
      }

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(QdrantStub.batch(conn, qdrant_result)))
        end
      )

      assert {:ok, [result]} = Search.search(user, vault, "query")
      assert result.text == "alpha body"
      assert result.title == "Alpha"
      assert result.heading_path == "root"
      refute Map.has_key?(result, :text_nonce)
    end

    test "returns {:error, :decrypt_failed} when ALL encrypted candidates fail decrypt", %{
      bypass: bypass,
      user: user,
      enc_vault: vault
    } do
      note = insert_note!(user, vault, %{path: "b.md", title: "Beta"})
      qid = insert_chunk!(user, note, Ecto.UUID.generate())

      {:ok, enc} =
        Engram.Crypto.encrypt_qdrant_payload(
          %{text: "beta body", title: "Beta", heading_path: "root"},
          user,
          "engram_notes",
          qid
        )

      # Tamper: flip one bit of the decoded ciphertext.
      <<first, rest::binary>> = Base.decode64!(enc.text)
      tampered_text = Base.encode64(<<bxor(first, 1), rest::binary>>)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _, _ -> {:ok, [List.duplicate(0.1, 3)]} end)

      qdrant_result = %{
        "result" => [
          %{
            "id" => qid,
            "score" => 0.9,
            "payload" => %{
              "text" => tampered_text,
              "title" => enc.title,
              "heading_path" => enc.heading_path,
              "text_nonce" => enc.text_nonce,
              "title_nonce" => enc.title_nonce,
              "heading_path_nonce" => enc.heading_path_nonce,
              "aad_version" => enc.aad_version,
              "source_path" => "b.md",
              "tags" => [],
              "user_id" => to_string(user.id),
              "vault_id" => to_string(vault.id)
            }
          }
        ]
      }

      Bypass.expect_once(
        bypass,
        "POST",
        "/collections/engram_notes/points/query/batch",
        fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, Jason.encode!(QdrantStub.batch(conn, qdrant_result)))
        end
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :decrypt_failed} = Search.search(user, vault, "query")
        end)

      assert log =~ "decrypt"
    end
  end

  describe "input validation at the context boundary" do
    test "returns {:error, :invalid_mode} instead of raising on unknown mode", %{
      user: user,
      vault: vault
    } do
      # Used to raise FunctionClauseError deep in run_legs/5.
      assert {:error, :invalid_mode} = Search.search(user, vault, "q", mode: :bogus)
    end

    test "clamp_limit/1 bounds the caller-supplied limit" do
      # The controller clamps to 50, but MCP/console callers hit the context
      # directly — the context must bound its own fetch fan-out.
      assert Search.clamp_limit(10_000) == 100
      assert Search.clamp_limit(0) == 1
      assert Search.clamp_limit(-5) == 1
      assert Search.clamp_limit(7) == 7
    end
  end

  defp insert_note_with_chunk(user, vault, path, content) do
    Engram.MockEmbedder
    |> expect(:embed_texts, fn _texts, _opts -> {:ok, [List.duplicate(0.1, 3)]} end)

    {:ok, note} =
      Engram.Notes.upsert_note(
        user,
        vault,
        %{
          "path" => path,
          "content" => content,
          "mtime" => 1_000.0
        },
        actor: "api"
      )

    %{id: note.id, point_id: insert_chunk!(user, note, Ecto.UUID.generate())}
  end

  defp expect_one_point(bypass, point_id, user, vault, payload) do
    body = %{
      "result" => [
        %{
          "id" => point_id,
          "score" => 0.9,
          "payload" =>
            Map.merge(payload, %{
              "user_id" => to_string(user.id),
              "vault_id" => to_string(vault.id)
            })
        }
      ]
    }

    Bypass.expect_once(bypass, "POST", "/collections/engram_notes/points/query/batch", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(QdrantStub.batch(conn, body)))
    end)
  end
end
