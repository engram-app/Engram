defmodule Engram.IndexingChunkReuseTest do
  @moduledoc """
  #1592 — a re-index must only embed the chunks whose text actually changed.

  Reuse is keyed on `context_text` ("folder > title > heading\\n\\ntext"),
  which is the exact string handed to the embedder. Keying on the bare chunk
  text would preserve vectors built under a stale title or folder.
  """
  use Engram.DataCase, async: false

  import Ecto.Query
  import Engram.IndexingTestHelpers
  import Mox

  alias Engram.Indexing
  alias Engram.Notes
  alias Engram.Notes.ChunkPoint
  alias Engram.Vector.FilterId

  setup :verify_on_exit!

  @path "Health/Iron Panel.md"

  # Over 512 B: the chunker's min512 merge (v5) leaves each section alone,
  # so every section is still its own chunk.
  @pad String.duplicate("filler words here ", 30)

  defp content(ferritin_body, tags) do
    """
    ---
    tags: #{tags}
    ---
    # Iron Panel

    Intro paragraph. #{@pad}

    ## Ferritin

    #{ferritin_body}

    #{@pad}

    ## Transferrin

    Transferrin saturation is normal. #{@pad}
    """
  end

  setup do
    bypass = Bypass.open()
    Engram.ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    Engram.KeywordStoreRecorder.install()

    user = insert(:user)
    vault = insert(:vault, user: user)

    {:ok, recorder} = Agent.start_link(fn -> [] end)

    Bypass.expect(bypass, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 10_000_000)

      Agent.update(recorder, fn acc ->
        [%{method: conn.method, path: conn.request_path, body: decode(body)} | acc]
      end)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    %{bypass: bypass, user: user, vault: vault, recorder: recorder}
  end

  defp decode(""), do: %{}

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, map} -> map
      _ -> %{}
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:engram, key)
  defp restore_env(key, value), do: Application.put_env(:engram, key, value)

  defp requests(recorder), do: recorder |> Agent.get(& &1) |> Enum.reverse()

  defp reset(recorder), do: Agent.update(recorder, fn _ -> [] end)

  defp upserts(recorder) do
    recorder
    |> requests()
    |> Enum.filter(&(&1.method == "PUT" and String.ends_with?(&1.path, "/points")))
    |> Enum.flat_map(&Map.get(&1.body, "points", []))
  end

  defp set_payloads(recorder) do
    recorder
    |> requests()
    |> Enum.filter(&String.ends_with?(&1.path, "/points/payload"))
  end

  defp deletes(recorder) do
    recorder
    |> requests()
    |> Enum.filter(&String.ends_with?(&1.path, "/points/delete"))
  end

  defp deleted_ids(recorder) do
    recorder |> deletes() |> Enum.flat_map(&Map.get(&1.body, "points", []))
  end

  # The stored row, decrypted: what EmbedNote hands to `index_note/2`.
  defp fresh(note, user) do
    {:ok, note} =
      note
      |> Engram.Fixtures.raw_note!()
      |> Engram.Crypto.maybe_decrypt_note_fields(Repo.reload!(user, skip_tenant_check: true))

    note
  end

  defp chunk_rows(note) do
    Repo.all(from(c in ChunkPoint, where: c.note_id == ^note.id, order_by: c.position),
      skip_tenant_check: true
    )
  end

  defp put_note(user, vault, body, tags \\ "[health]") do
    {:ok, note} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => @path,
          "content" => content(body, tags),
          "mtime" => 1_000.0
        },
        actor: "api"
      )

    note
  end

  defp put_raw(user, vault, path, content) do
    {:ok, note} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => path,
          "content" => content,
          "mtime" => 1_000.0
        },
        actor: "api"
      )

    note
  end

  # Embeds every text handed over, recording them so a test can assert on
  # exactly which chunks were sent to the embedder.
  defp stub_embedder(test_pid) do
    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      send(test_pid, {:embedded, texts})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)
  end

  defp embedded_texts do
    receive do
      {:embedded, texts} -> texts ++ embedded_texts()
    after
      0 -> []
    end
  end

  describe "re-index with no content change" do
    test "embeds nothing and keeps every point id", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())

      assert {:ok, count} = Indexing.index_note(note, ctx.vault)
      assert count > 2, "fixture must produce several chunks (got #{count})"
      first_ids = note |> chunk_rows() |> Enum.map(& &1.point_id)
      _ = embedded_texts()
      reset(ctx.recorder)

      assert {:ok, ^count} = Indexing.index_note(note, ctx.vault)

      assert embedded_texts() == [], "an unchanged note must not reach the embedder"
      assert upserts(ctx.recorder) == [], "an unchanged note must not re-upsert vectors"
      assert deleted_ids(ctx.recorder) == []
      assert note |> chunk_rows() |> Enum.map(& &1.point_id) == first_ids
    end
  end

  describe "re-index after editing one section" do
    test "embeds only the chunks whose context_text changed", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())

      assert {:ok, count} = Indexing.index_note(note, ctx.vault)
      _ = embedded_texts()
      reset(ctx.recorder)

      edited = put_note(ctx.user, ctx.vault, "Ferritin levels recovered to 90 ng/mL.")
      assert {:ok, ^count} = Indexing.index_note(edited, ctx.vault)

      sent = embedded_texts()
      assert sent != [], "the edited section must be re-embedded"
      assert length(sent) < count, "unchanged sections must not be re-embedded"
      assert Enum.all?(sent, &(&1 =~ "Ferritin levels recovered"))
      assert length(upserts(ctx.recorder)) == length(sent)
    end

    test "reused points keep their ids and the replaced point is deleted", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())

      assert {:ok, _} = Indexing.index_note(note, ctx.vault)
      before = note |> chunk_rows() |> Map.new(&{&1.position, &1.point_id})
      _ = embedded_texts()
      reset(ctx.recorder)

      edited = put_note(ctx.user, ctx.vault, "Ferritin levels recovered to 90 ng/mL.")
      assert {:ok, _} = Indexing.index_note(edited, ctx.vault)
      now = edited |> chunk_rows() |> Map.new(&{&1.position, &1.point_id})

      replaced = for {pos, id} <- before, Map.get(now, pos) != id, do: id
      assert length(replaced) == 1, "exactly one section changed"

      kept = for {pos, id} <- now, Map.get(before, pos) == id, do: id
      assert length(kept) == map_size(now) - 1, "every unchanged chunk must keep its point"
      assert deleted_ids(ctx.recorder) == replaced, "the replaced point must be deleted"
      # The stale keyword data goes through the seam with it.
      assert_received {:keyword_store, :delete_points, [_user, ^replaced]}
    end
  end

  # R3a: a point's payload is its identity (`u`, `v`, `n`), the same for every
  # point of a note and never rewritten. Tags, dates and every other filter
  # field live in Postgres only (`note_attrs`, the note row).
  describe "the immutable chunk payload" do
    test "an upserted point's payload has exactly u, v and n", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())

      assert {:ok, _} = Indexing.index_note(note, ctx.vault)

      assert [_ | _] = points = upserts(ctx.recorder)

      for p <- points do
        assert p["payload"] == %{
                 "u" => FilterId.uuid(ctx.user.id),
                 "v" => FilterId.uuid(ctx.vault.id),
                 "n" => FilterId.uuid(note.id)
               }
      end
    end

    test "a backfilled note's prose edit upserts one point, deletes the stale one, writes no payload",
         ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())
      assert {:ok, _} = Indexing.index_note(note, ctx.vault)
      assert payload_version(note) == Engram.Indexing.PayloadV6.version()
      assert Repo.reload!(note, skip_tenant_check: true).payload_hash != nil
      reset(ctx.recorder)

      ref = attach_payload_writes()
      # A prose edit, plus a tag change and an mtime in another hour: on main
      # each moved the payload hash and rewrote every reused point.
      edited = put_note(ctx.user, ctx.vault, "Ferritin levels are high.", "[health, labs]")
      edited = %{edited | mtime: 90_000.0, mtime_at: Engram.FileTime.to_at!(90_000.0)}
      assert {:ok, _} = Indexing.index_note(edited, ctx.vault)

      refute_received {^ref, :payload_write, _}
      assert set_payloads(ctx.recorder) == []
      assert length(upserts(ctx.recorder)) == 2, "the Ferritin chunk and the frontmatter chunk"
      assert deleted_ids(ctx.recorder) != []
    end

    test "a frontmatter tag edit upserts only the frontmatter chunk and updates note_attrs",
         ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.", "[health]")
      stub_embedder(self())
      assert {:ok, _} = Indexing.index_note(note, ctx.vault)
      reset(ctx.recorder)

      ref = attach_payload_writes()
      retagged = put_note(ctx.user, ctx.vault, "Ferritin levels are low.", "[health, labs]")
      assert {:ok, _} = Indexing.index_note(retagged, ctx.vault)

      refute_received {^ref, :payload_write, _}
      assert set_payloads(ctx.recorder) == []
      assert [_] = upserts(ctx.recorder)
      assert length(retagged.tags_hmac || []) == 2, "fixture must carry both tags"
    end

    test "a note-level change with no chunk change writes no point", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())
      assert {:ok, _} = Indexing.index_note(note, ctx.vault)
      reset(ctx.recorder)

      moved = %{fresh(note, ctx.user) | mtime: 9_000.0, mtime_at: Engram.FileTime.to_at!(9_000.0)}
      assert {:ok, _} = Indexing.index_note(moved, ctx.vault)

      assert upserts(ctx.recorder) == []
      assert set_payloads(ctx.recorder) == []
      # The stale-point belt (by filter, keeping every live id) still runs.
      assert deleted_ids(ctx.recorder) == []
    end
  end

  defp payload_version(note) do
    Repo.one!(
      from(s in Engram.Notes.NoteIndexState,
        where: s.note_id == ^note.id,
        select: s.payload_version
      ),
      skip_tenant_check: true
    )
  end

  defp attach_payload_writes do
    ref = make_ref()
    test_pid = self()
    id = "payload-write-#{inspect(ref)}"

    :telemetry.attach(
      id,
      [:engram, :qdrant, :payload_write],
      fn _e, m, meta, _ -> send(test_pid, {ref, :payload_write, {m, meta}}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    ref
  end

  # OKF v0.2 `generated.at` is read since #2066, but `fm_timestamp` is a
  # write-time column, so a note saved before then holds nil until edited.
  # Its next index (the v5 rebuild pass reaches every note) re-derives it:
  # row stamped, nothing re-embedded, no point rewritten.
  describe "a v0.2 note saved before generated.at was read" do
    test "its next index heals fm_timestamp in the row and rewrites no point", ctx do
      {:ok, note} =
        Notes.upsert_note(
          ctx.user,
          ctx.vault,
          %{
            "path" => @path,
            "content" =>
              "---\ngenerated:\n  at: 2026-08-21T10:00:00+02:00\n---\n# T\n\nBody text.\n",
            "mtime" => 1_000.0
          },
          actor: "api"
        )

      stub_embedder(self())
      assert {:ok, _} = Indexing.index_note(fresh(note, ctx.user), ctx.vault)

      # What a pre-#2066 write left behind: no timestamp in the row, and a
      # payload stamped without one.
      {1, _} =
        Repo.update_all(
          from(n in Engram.Notes.Note, where: n.id == ^note.id),
          [set: [fm_timestamp: nil, payload_hash: nil]],
          skip_tenant_check: true
        )

      _ = embedded_texts()
      reset(ctx.recorder)

      assert {:ok, _} = Indexing.index_note(fresh(note, ctx.user), ctx.vault)

      assert embedded_texts() == []
      assert upserts(ctx.recorder) == []
      # Dates live in Postgres only (R3a): the row heals, no point is rewritten.
      assert set_payloads(ctx.recorder) == []

      assert Repo.reload!(note, skip_tenant_check: true).fm_timestamp == ~U[2026-08-21 08:00:00Z]
    end

    test "a note without a generated key is not re-parsed or changed", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())
      assert {:ok, _} = Indexing.index_note(note, ctx.vault)
      reset(ctx.recorder)

      assert {:ok, _} = Indexing.index_note(fresh(note, ctx.user), ctx.vault)
      assert set_payloads(ctx.recorder) == []
      assert Repo.reload!(note, skip_tenant_check: true).fm_timestamp == nil
    end
  end

  describe "after the rename pre-delete" do
    test "nothing is reused, because those points are already gone", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())

      assert {:ok, count} = Indexing.index_note(note, ctx.vault)
      _ = embedded_texts()

      # What `EmbedNote` does on a rename: wipe the points filed under the OLD
      # path_hmac, then re-index. A same-folder rename of a note with a heading
      # leaves every context_text identical, so without invalidation the
      # re-index would reuse ids that no longer exist in Qdrant.
      {:ok, filter_key} = Engram.Crypto.dek_filter_key(Repo.reload!(ctx.user))
      old_hmac = Base.encode64(Engram.Crypto.hmac_field(filter_key, @path))
      assert :ok = Indexing.delete_points_by_path_hmac(note, old_hmac)
      note_id = note.id
      assert_received {:keyword_store, :delete_note, [_user, _vault, ^note_id, [], :rebuild]}
      # Rebuilt means sent: no vector cache to answer from.
      clear_vector_cache()

      reset(ctx.recorder)
      assert {:ok, ^count} = Indexing.index_note(note, ctx.vault)

      # Every chunk but the frontmatter one, which is sparse-only.
      assert length(embedded_texts()) == count - 1, "every chunk must be rebuilt"
      assert length(upserts(ctx.recorder)) == count
      # The rebuild's write-first delete of the note's other points hits the seam.
      assert_received {:keyword_store, :delete_note,
                       [_user, _vault, ^note_id, [_ | _], :replaced]}

      # The main write goes through the store, scoped to the note.
      assert_received {:keyword_store, :index, [%{note_id: ^note_id}, [_ | _]]}
      assert set_payloads(ctx.recorder) == []
    end
  end

  describe "rows with no hmac" do
    test "a nil context_hmac forces a full re-embed", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())

      assert {:ok, count} = Indexing.index_note(note, ctx.vault)
      _ = embedded_texts()

      # The shape of every row written before this column existed.
      Repo.update_all(
        from(c in ChunkPoint, where: c.note_id == ^note.id),
        [set: [context_hmac: nil]],
        skip_tenant_check: true
      )

      # Not reused means sent: no vector cache to answer from.
      clear_vector_cache()
      reset(ctx.recorder)
      assert {:ok, ^count} = Indexing.index_note(note, ctx.vault)

      # Every chunk but the frontmatter one, which is sparse-only.
      assert length(embedded_texts()) == count - 1
    end
  end

  # #1621: dense vectors were built from `context_text` (with the folder)
  # until chunker v3 switched them to `embed_text`. A point fingerprinted
  # under the old format holds the old input's vector, so it is not reused.
  describe "rows fingerprinted before embed_text" do
    test "re-embed every chunk", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())
      assert {:ok, count} = Indexing.index_note(note, ctx.vault)
      _ = embedded_texts()

      {:ok, key} =
        ctx.user |> Repo.reload!(skip_tenant_check: true) |> Engram.Crypto.dek_content_hash_key()

      model =
        Application.get_env(:engram, :doc_embed_model) ||
          Application.get_env(:engram, :embed_model)

      chunks = Engram.Parsers.Markdown.parse(note.content, note.path)

      old =
        Engram.Native.hmac_hex_many(key, "dense:#{model}\n", Enum.map(chunks, & &1.context_text))

      for {chunk, hmac} <- Enum.zip(chunks, old) do
        Repo.update_all(
          from(c in ChunkPoint, where: c.note_id == ^note.id and c.position == ^chunk.position),
          [set: [context_hmac: hmac]],
          skip_tenant_check: true
        )
      end

      # Not reused means sent: no vector cache to answer from.
      clear_vector_cache()
      reset(ctx.recorder)
      assert {:ok, ^count} = Indexing.index_note(note, ctx.vault)
      # Every chunk but the frontmatter one, which is sparse-only.
      assert length(embedded_texts()) == count - 1
    end
  end

  # The two prefixes are capped separately, so past 512 bytes of
  # "folder > title" a title change can leave context_text equal while
  # embed_text moves. Reuse must still see the change.
  describe "a long folder path" do
    test "a title change re-embeds even when context_text is capped equal", ctx do
      folder = Enum.map_join(1..8, "/", &String.duplicate("dir#{&1}", 20))
      path = folder <> "/n.md"
      note = put_raw(ctx.user, ctx.vault, path, "---\ntitle: Alpha\n---\nbody text here")
      stub_embedder(self())
      assert {:ok, _} = Indexing.index_note(note, ctx.vault)
      _ = embedded_texts()

      renamed = put_raw(ctx.user, ctx.vault, path, "---\ntitle: Beta\n---\nbody text here")
      reset(ctx.recorder)
      assert {:ok, _} = Indexing.index_note(renamed, ctx.vault)
      assert "Beta\n\nbody text here" in embedded_texts()
    end
  end

  describe "duplicate chunks" do
    test "two identical sections get two distinct points", ctx do
      body = "# Iron Panel\n\n## A\n\nsame text here\n\n## B\n\nsame text here\n"

      {:ok, note} =
        Notes.upsert_note(
          ctx.user,
          ctx.vault,
          %{
            "path" => "Health/Dupes.md",
            "content" => body,
            "mtime" => 1_000.0
          },
          actor: "api"
        )

      stub_embedder(self())

      assert {:ok, count} = Indexing.index_note(note, ctx.vault)
      ids = note |> chunk_rows() |> Enum.map(& &1.point_id)
      assert length(Enum.uniq(ids)) == count, "identical chunks must not share a point"

      _ = embedded_texts()
      reset(ctx.recorder)

      assert {:ok, ^count} = Indexing.index_note(note, ctx.vault)
      assert embedded_texts() == []

      assert note |> chunk_rows() |> Enum.map(& &1.point_id) |> Enum.sort() ==
               Enum.sort(ids)
    end
  end

  describe "a note that loses a section" do
    test "the removed chunk's point is deleted and the survivors are reused", ctx do
      full = "# Panel\n\n## Ferritin\n\nlow #{@pad}\n\n## Transferrin\n\nnormal #{@pad}\n"
      trimmed = "# Panel\n\n## Ferritin\n\nlow #{@pad}\n"

      note = put_raw(ctx.user, ctx.vault, "Health/Shrink.md", full)
      stub_embedder(self())

      assert {:ok, before_count} = Indexing.index_note(note, ctx.vault)
      before_ids = note |> chunk_rows() |> Enum.map(& &1.point_id)
      _ = embedded_texts()
      reset(ctx.recorder)

      shrunk = put_raw(ctx.user, ctx.vault, "Health/Shrink.md", trimmed)
      assert {:ok, after_count} = Indexing.index_note(shrunk, ctx.vault)
      assert after_count < before_count

      after_ids = shrunk |> chunk_rows() |> Enum.map(& &1.point_id)

      assert embedded_texts() == [], "the surviving sections are untouched text"
      assert Enum.all?(after_ids, &(&1 in before_ids))

      # Every point the note no longer owns must be gone from Qdrant. Missing
      # this is the "deleted content stays searchable" failure the diff risks.
      assert Enum.sort(deleted_ids(ctx.recorder)) == Enum.sort(before_ids -- after_ids)
    end
  end

  describe "reused rows" do
    test "carry the previous token_count instead of re-tokenizing", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())

      assert {:ok, _} = Indexing.index_note(note, ctx.vault)
      before = note |> chunk_rows() |> Map.new(&{&1.point_id, &1.token_count})
      _ = embedded_texts()

      edited = put_note(ctx.user, ctx.vault, "Ferritin levels recovered to 90 ng/mL.")
      assert {:ok, _} = Indexing.index_note(edited, ctx.vault)

      reused = edited |> chunk_rows() |> Enum.filter(&Map.has_key?(before, &1.point_id))
      assert reused != []

      # A nil here would poison KeywordIndex.Stats.avgdl for the whole vault.
      assert Enum.all?(reused, &(&1.token_count == before[&1.point_id])),
             "a reused row must keep the token_count of the row it replaces"

      assert Enum.all?(reused, &(&1.token_count != nil))
    end
  end

  # #1606: reuse matched on the text alone and ignored what the point holds. A
  # sparse-only point has no dense vector, so reusing it on a dense pass
  # stamped the note densely indexed with nothing behind the stamp.
  describe "a dense/sparse switch" do
    test "a dense pass embeds every chunk of a sparse-only index", ctx do
      user = insert(:user)
      vault = insert(:vault, user: user)
      note = put_raw(user, vault, @path, content("Ferritin levels are low.", "[health]"))
      stub_embedder(self())

      assert {:ok, count, 0, false} =
               Indexing.index_note_with_usage(note, vault, nil, dense: false)

      assert embedded_texts() == [], "a sparse-only pass must not reach the embedder"
      reset(ctx.recorder)

      assert {:ok, ^count} = Indexing.index_note(note, vault)

      # The frontmatter chunk is sparse-only on any pass, so its point is
      # already the right shape and is kept.
      assert length(embedded_texts()) == count - 1
      assert length(upserts(ctx.recorder)) == count - 1
    end

    # DOC_EMBED_MODEL is optional: unset, the embedder falls back to
    # EMBED_MODEL. Fingerprinting only the former meant changing EMBED_MODEL
    # left every hmac identical, so the collection silently mixed two models'
    # embedding spaces.
    test "changing EMBED_MODEL invalidates reuse when DOC_EMBED_MODEL is unset", ctx do
      prior = Application.get_env(:engram, :embed_model)
      on_exit(fn -> restore_env(:embed_model, prior) end)

      Application.put_env(:engram, :embed_model, "voyage-4-large")
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())

      assert {:ok, count} = Indexing.index_note(note, ctx.vault)
      _ = embedded_texts()
      reset(ctx.recorder)

      Application.put_env(:engram, :embed_model, "voyage-4-lite")
      assert {:ok, ^count} = Indexing.index_note(note, ctx.vault)

      # The sparse-only frontmatter point holds no model's vector and is kept.
      assert length(embedded_texts()) == count - 1,
             "a model change must re-embed every chunk, not reuse the old model's vectors"
    end

    test "a sparse-only pass rebuilds every point without a dense vector", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())

      assert {:ok, count} = Indexing.index_note(note, ctx.vault)
      _ = embedded_texts()
      reset(ctx.recorder)

      assert {:ok, ^count, 0, false} =
               Indexing.index_note_with_usage(note, ctx.vault, nil, dense: false)

      # The frontmatter point was sparse-only already and is kept.
      points = upserts(ctx.recorder)
      assert length(points) == count - 1
      refute Enum.any?(points, &Map.has_key?(&1["vector"], "dense"))
    end
  end

  describe "a short embedder response" do
    test "fails the attempt and leaves the previous index untouched", ctx do
      note = put_note(ctx.user, ctx.vault, "Ferritin levels are low.")
      stub_embedder(self())

      assert {:ok, _} = Indexing.index_note(note, ctx.vault)
      before = note |> chunk_rows() |> Enum.map(&{&1.position, &1.point_id})
      _ = embedded_texts()
      reset(ctx.recorder)

      # Voyage's adapter maps whatever `data` came back without counting it.
      # Enum.zip used to absorb the shortfall and index only the leading
      # chunks, then the caller stamped embed_hash and never revisited.
      stub(Engram.MockEmbedder, :embed_texts, fn texts ->
        {:ok, texts |> Enum.drop(1) |> Enum.map(fn _ -> [0.1, 0.2, 0.3] end)}
      end)

      edited = put_note(ctx.user, ctx.vault, "Ferritin levels recovered to 90 ng/mL.")

      assert {:error, {:embed_count_mismatch, _got, _want}} =
               Indexing.index_note(edited, ctx.vault)

      assert edited |> chunk_rows() |> Enum.map(&{&1.position, &1.point_id}) == before,
             "a failed embed must not disturb the rows already there"

      assert deleted_ids(ctx.recorder) == [], "nor delete any of their points"
      assert upserts(ctx.recorder) == []
    end
  end

  # #3036: stored text can differ from the CRDT rebuild in frontmatter
  # formatting alone (keys written twice, `tags: [a, b]` vs a dash list).
  # When the read switches to the canonical text, content_hash moves and the
  # note gets an indexing pass. That pass must send nothing to the embedder.
  describe "a frontmatter format-only change" do
    @dup_flow """
    ---
    tags: [health, iron]
    reviewed: true
    tags: [health, iron]
    reviewed: true
    ---
    """

    @canonical """
    ---
    tags:
      - health
      - iron
    reviewed: true
    ---
    """

    @body """
    # Iron Panel

    Intro paragraph. #{@pad}

    ## Ferritin

    Ferritin levels are low. #{@pad}
    """

    # The same note as stored before the switch, then as rebuilt after it.
    defp index_both(ctx, path, before, after_text) do
      note = put_raw(ctx.user, ctx.vault, path, before)
      stub_embedder(self())
      assert {:ok, _} = Indexing.index_note(%{note | content: before}, ctx.vault)
      first = embedded_texts()
      reset(ctx.recorder)

      assert {:ok, _} = Indexing.index_note(%{note | content: after_text}, ctx.vault)
      {first, embedded_texts()}
    end

    test "a note with a body sends no chunk to the embedder", ctx do
      {first, again} =
        index_both(ctx, "Health/Format.md", @dup_flow <> @body, @canonical <> @body)

      assert first != [], "fixture must embed its body on the first pass"
      assert again == [], "a format-only change must not re-embed a chunk"
    end

    test "a properties-only note with duplicated keys sends nothing either", ctx do
      props = "topic: Ferritin and transferrin saturation\n"

      {first, again} =
        index_both(
          ctx,
          "Health/Props.md",
          "---\ntags: [labs]\n" <> props <> props <> "---\n",
          "---\ntags:\n  - labs\n" <> props <> "---\n"
        )

      # Its one dense input is the property values: a block with a key
      # written twice must read them like the deduped block does.
      assert [input] = first
      assert input =~ "Ferritin and transferrin"
      assert again == [], "a format-only change must not re-embed the properties chunk"
    end
  end
end
