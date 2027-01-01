defmodule Engram.Workers.EmbedNoteTest do
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import Mox

  alias Engram.Accounts.User
  alias Engram.Crypto
  alias Engram.Crypto.DekCache
  alias Engram.Notes
  alias Engram.Notes.Note
  alias Engram.Parsers.Markdown
  alias Engram.Repo
  alias Engram.Test.NoteCommittedDispatch
  alias Engram.Workers.EmbedNote

  setup :verify_on_exit!

  # Letters only: a section of `word3 word3 ...` has no word-shaped token, so
  # the chunker classifies it data and it is never embedded.
  @words ~w(alpha bravo charlie delta echo foxtrot)

  setup do
    bypass = Bypass.open()
    Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
    on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)
    Engram.QdrantStub.stub_healthy(bypass)

    user = insert(:user)
    {:ok, user} = Crypto.ensure_user_dek(user)
    # Factory users resolve to the Free tier, which embeds like every tier.
    vault = insert(:vault, user: user)

    # Phase B.3 requires Phase B ciphertext on every note row, so go through
    # the public upsert path rather than the raw factory shortcut.
    note =
      Engram.Fixtures.insert_note!(user, vault, %{
        path: "Test/Hello.md",
        content: "# Hello\n\nWorld."
      })

    %{bypass: bypass, user: user, vault: vault, note: note}
  end

  defp stub_qdrant(bypass) do
    Bypass.expect(bypass, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)
  end

  # Same stub, minus the exit-time "was it called?" assertion.
  #
  # `Bypass.expect/2` VERIFIES on exit: if no request arrives, the test fails in
  # teardown with "No HTTP request arrived at Bypass" even though its body
  # passed. Every test in the poison-loop block makes `embed_texts` fail, so
  # whether Qdrant is reached at all depends on state an earlier test in the
  # same process may already have warmed — the call is incidental to what these
  # tests assert. That made the block fail intermittently on a teardown
  # assertion nobody wrote on purpose (CI run 33370717102, 1 failure in 4938).
  #
  # `Bypass.pass/1` is the documented escape hatch: it marks retained plugs OK
  # and sets `pass: true` on the instance, which nothing later resets, so
  # ordering against the request does not matter.
  defp stub_qdrant_optional(bypass) do
    stub_qdrant(bypass)
    Bypass.pass(bypass)
  end

  defp drain_embedded do
    receive do
      {:embedded, texts} -> texts ++ drain_embedded()
    after
      0 -> []
    end
  end

  # Over 512 B a section: the chunker's min512 merge leaves each one alone.
  @section_pad String.duplicate(" filler words here", 30)

  defp sectioned_content(first) do
    "# Plan\n\n## One\n\n#{first}#{@section_pad}\n\n" <>
      "## Two\n\nThe second section stays.#{@section_pad}\n\n" <>
      "## Three\n\nThe third section stays.#{@section_pad}\n"
  end

  defp sectioned_note(ctx, first) do
    Engram.Fixtures.insert_note!(ctx.user, ctx.vault, %{
      path: "Test/Plan.md",
      content: sectioned_content(first)
    })
  end

  defp edit_section(ctx, first) do
    {:ok, _} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{"path" => "Test/Plan.md", "content" => sectioned_content(first), "mtime" => 2_000.0},
        actor: "api"
      )
  end

  defp set_stamp(note, chunker, keyword) do
    from(n in Note, where: n.id == ^note.id)
    |> Repo.update_all([set: [chunker_version: chunker, keyword_version: keyword]],
      skip_tenant_check: true
    )
  end

  # Runs EmbedNote and returns the texts it sent the embedder.
  defp index_counting(bypass, note) do
    parent = self()

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      send(parent, {:embedded, texts})
      {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
    end)

    stub_qdrant_optional(bypass)
    assert :ok = perform_job(EmbedNote, %{note_id: note.id})
    drain_embedded()
  end

  describe "perform/1" do
    # R6 missed-18 / delta Q3: a legacy row with a NULL content_hash used to
    # stamp nothing, so the backup sweep re-selected it as never_embedded,
    # and counted it missed, on every run forever.
    test "a NULL-hash empty note is stamped once and not re-swept",
         %{bypass: bypass, user: user, vault: vault} do
      note = Engram.Fixtures.insert_note!(user, vault, %{path: "Empty.md", content: ""})

      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Repo.update_all(from(n in Note, where: n.id == ^note.id),
            set: [content_hash: nil, embed_hash: nil, dense_indexed_hash: nil]
          )
        end)

      Repo.delete_all(Oban.Job)
      stub_qdrant_optional(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})

      stamped = Engram.Fixtures.raw_note!(note.id)
      assert is_nil(stamped.content_hash)
      assert {:ok, stamped.embed_hash} == Notes.content_hash(user, "")

      assert :ok = perform_job(Engram.Workers.ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
    end

    test "indexes note and returns :ok", %{bypass: bypass, note: note} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
    end

    test "stamps embed_hash on success", %{bypass: bypass, note: note} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      updated = Engram.Fixtures.raw_note!(note.id)
      assert updated.embed_hash == updated.content_hash
    end

    test "skips embedding when both hashes match content_hash", %{note: note} do
      import Ecto.Query

      # `chunker_version` is part of the skip condition since #1620 — a note at
      # an older version is rebuilt, so this test has to pin the current one to
      # still be testing the hash-match skip.
      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all(
        [
          set: [
            embed_hash: note.content_hash,
            dense_indexed_hash: note.content_hash,
            chunker_version: Markdown.chunker_version(),
            # The embed model is part of it too: another model's vectors are
            # rebuilt.
            embed_model: Engram.Indexing.embed_model()
          ]
        ],
        skip_tenant_check: true
      )

      # No mock expectations — if it tried to embed, Mox would fail
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
    end

    # A version bump (chunker or embed model) on unchanged content is OUR
    # maintenance, not the user's usage: it never counts against their embed
    # cap, even when the cap is spent, and it keeps the note's dense vectors.
    test "a version rebuild of a note with dense vectors is unmetered", %{
      bypass: bypass,
      note: note
    } do
      Engram.UsageMeters.bucket_take(note.user_id, 6_000_000, 6_000_000)
      used = Engram.UsageMeters.lifetime_embed_tokens(note.user_id)

      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all(
        [
          set: [
            embed_hash: note.content_hash,
            dense_indexed_hash: note.content_hash,
            chunker_version: nil
          ]
        ],
        skip_tenant_check: true
      )

      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :embed, :maintenance]])

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      reloaded = Engram.Fixtures.raw_note!(note.id)
      assert reloaded.dense_indexed_hash == note.content_hash
      assert reloaded.chunker_version == Markdown.chunker_version()
      assert Engram.UsageMeters.lifetime_embed_tokens(note.user_id) == used
      assert_received {[:engram, :embed, :maintenance], ^ref, %{tokens: tokens}, _}
      assert tokens > 0
    end

    # The worker the sweep enqueues is EmbedNote's maintenance path under a
    # name the previous release lacks.
    test "RebuildStaleNote runs the same unmetered rebuild", %{bypass: bypass, note: note} do
      Engram.UsageMeters.bucket_take(note.user_id, 6_000_000, 6_000_000)
      used = Engram.UsageMeters.lifetime_embed_tokens(note.user_id)

      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all(
        [
          set: [
            embed_hash: note.content_hash,
            dense_indexed_hash: note.content_hash,
            chunker_version: nil
          ]
        ],
        skip_tenant_check: true
      )

      # A maintenance call: never retried once it may have been billed (H6).
      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts, [purpose: :maintenance] ->
        {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
      end)

      stub_qdrant(bypass)

      assert :ok =
               perform_job(Engram.Workers.RebuildStaleNote, %{
                 note_id: note.id,
                 user_id: note.user_id
               })

      reloaded = Engram.Fixtures.raw_note!(note.id)
      assert reloaded.chunker_version == Markdown.chunker_version()
      assert reloaded.dense_indexed_hash == note.content_hash
      assert Engram.UsageMeters.lifetime_embed_tokens(note.user_id) == used
    end

    # With EMBED_MODEL unset the embedder sends its own default; the stamp
    # (and the reuse fingerprint) must name it, or a change between defaults
    # on a self-host install would reuse old-model vectors.
    test "embed_model/0 falls back to the embedder's own default" do
      Application.put_env(:engram, :embedder, Engram.Embedders.Ollama)
      on_exit(fn -> Application.put_env(:engram, :embedder, Engram.MockEmbedder) end)

      assert Engram.Indexing.embed_model() == Engram.Embedders.Ollama.default_model()
    end

    test "an embed model change rebuilds the note and stamps the new model", %{
      bypass: bypass,
      note: note
    } do
      Application.put_env(:engram, :embed_model, "test-embed-model")
      on_exit(fn -> Application.delete_env(:engram, :embed_model) end)

      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all(
        [
          set: [
            embed_hash: note.content_hash,
            dense_indexed_hash: note.content_hash,
            chunker_version: Markdown.chunker_version(),
            embed_model: "some-retired-model"
          ]
        ],
        skip_tenant_check: true
      )

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      assert Engram.Fixtures.raw_note!(note.id).embed_model ==
               Engram.Indexing.embed_model()
    end

    # #1620 — chunker fixes never reached an already-indexed note. Both hashes
    # match, so the skip clause returned :ok and the note kept chunks built by
    # an older splitter forever. A NULL chunker_version is exactly that note:
    # indexed by a chunker that predates the stamp.
    test "re-indexes a note whose chunker_version is stale", %{bypass: bypass, note: note} do
      import Ecto.Query

      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all(
        [
          set: [
            embed_hash: note.content_hash,
            dense_indexed_hash: note.content_hash,
            chunker_version: nil
          ]
        ],
        skip_tenant_check: true
      )

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      assert Engram.Fixtures.raw_note!(note.id).chunker_version ==
               Markdown.chunker_version()
    end

    test "stamps the current chunker version on success", %{bypass: bypass, note: note} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      assert Engram.Fixtures.raw_note!(note.id).chunker_version ==
               Markdown.chunker_version()
    end

    test "stamps the current keyword version on success", %{bypass: bypass, note: note} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      assert Engram.Fixtures.raw_note!(note.id).keyword_version ==
               Engram.KeywordIndex.version()
    end

    # #2199: a reused point keeps the keyword vector it was built with. A
    # pass that reused points on a note whose keyword stamp is behind must
    # leave that stamp behind, so the keyword sweep re-encodes the points
    # with no embedder call, instead of stamping stale vectors current.
    test "a reused pass leaves a behind keyword stamp behind; the resparse then repairs it",
         ctx do
      {chunker, keyword} = Engram.Rebuild.target_versions()
      assert {3, 2} < {chunker, keyword}

      note = sectioned_note(ctx, "The first section is unchanged.")
      index_counting(ctx.bypass, note)
      set_stamp(note, 3, 2)

      edit_section(ctx, "The first section was edited.")
      sent = index_counting(ctx.bypass, note)
      assert sent != [] and length(sent) < 3, "the pass must reuse the unchanged sections"

      row = Engram.Fixtures.raw_note!(note.id)
      assert row.embed_hash == row.content_hash
      assert {row.chunker_version, row.keyword_version} == {chunker, 2}

      stub(Engram.MockEmbedder, :embed_texts, fn _ -> flunk("the resparse must not embed") end)

      assert :ok =
               perform_job(Engram.Workers.RefreshKeywordVectors, %{
                 note_id: note.id,
                 user_id: ctx.user.id
               })

      assert Engram.Fixtures.raw_note!(note.id).keyword_version == keyword
    end

    # R3a: the payload stamp is the identity hash, right for every writer, so
    # a NULL-clear landing mid-pass is simply re-stamped; the version stamps
    # the clear also cleared stay cleared.
    test "a NULL-clear landing mid-pass ends with the identity stamp", ctx do
      note = sectioned_note(ctx, "The first section is unchanged.")
      index_counting(ctx.bypass, note)
      edit_section(ctx, "The first section was edited.")

      stub(Engram.MockEmbedder, :embed_texts, fn texts ->
        from(n in Note, where: n.id == ^note.id)
        |> Repo.update_all([set: [keyword_version: nil, chunker_version: nil, payload_hash: nil]],
          skip_tenant_check: true
        )

        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all([set: [payload_hash: <<1>>]], skip_tenant_check: true)

      stub_qdrant_optional(ctx.bypass)
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      row = Engram.Fixtures.raw_note!(note.id)
      assert row.embed_hash == row.content_hash
      assert {row.chunker_version, row.keyword_version} == {nil, nil}
      assert row.payload_hash == Engram.Indexing.identity_hash(row)
    end

    test "a reused pass on a note at the target stamps the target", ctx do
      target = Engram.Rebuild.target_versions()
      note = sectioned_note(ctx, "The first section is unchanged.")
      index_counting(ctx.bypass, note)

      edit_section(ctx, "The first section was edited.")
      sent = index_counting(ctx.bypass, note)
      assert sent != [] and length(sent) < 3, "the pass must reuse the unchanged sections"

      row = Engram.Fixtures.raw_note!(note.id)
      assert {row.chunker_version, row.keyword_version} == target
    end

    test "backfills dense vectors for a Free note inside the cap", %{
      bypass: bypass,
      note: note
    } do
      import Ecto.Query

      # The shape every Free note was left in while Free was keyword-only:
      # content IS indexed (embed_hash stamped) but it has no dense vectors.
      # Semantic search is now every tier's, so this must embed.
      assert Engram.Billing.tier(Repo.get!(User, note.user_id)) == :free

      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all(
        [set: [embed_hash: note.content_hash, dense_indexed_hash: nil]],
        skip_tenant_check: true
      )

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      assert Engram.Fixtures.raw_note!(note.id).dense_indexed_hash ==
               note.content_hash
    end

    test "parks an over-budget note with no dense vectors instead of re-indexing it", %{
      note: note
    } do
      import Ecto.Query

      # Same row shape as above, but the lifetime embed budget is spent. The
      # sparse index is already there (the chunk row below), so this must
      # neither call Voyage nor rebuild: it parks the note so
      # ReconcileEmbeddings stops re-selecting it every tick.
      Engram.UsageMeters.bucket_take(note.user_id, 6_000_000, 6_000_000)

      Repo.insert!(
        %Engram.Notes.ChunkPoint{
          note_id: note.id,
          user_id: note.user_id,
          position: 0,
          char_start: 0,
          char_end: 10,
          point_id: Ecto.UUID.generate()
        },
        skip_tenant_check: true
      )

      # Pinned to the current chunker version on purpose: this test is about
      # the BUDGET, not #1620. Left NULL it would match the stale-chunker
      # clause and rebuild.
      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all(
        [
          set: [
            embed_hash: note.content_hash,
            dense_indexed_hash: nil,
            chunker_version: Markdown.chunker_version()
          ]
        ],
        skip_tenant_check: true
      )

      # No mock expectations and no Qdrant stub: any embed or index fails the test.
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      parked = Engram.Fixtures.raw_note!(note.id)
      assert DateTime.compare(parked.embed_retry_after, DateTime.utc_now()) == :gt
      assert is_nil(parked.dense_indexed_hash)
    end

    test "does not stamp chunker_version when content changed mid-embed", %{
      bypass: bypass,
      note: note
    } do
      import Ecto.Query

      # A stale-version rebuild that loses the optimistic lock must leave
      # `chunker_version` alone. Stamping it would assert "the current chunker
      # built these rows" about chunks that were just superseded by an edit,
      # and the note would then be skipped forever at a version it never
      # actually reached.
      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all(
        [
          set: [
            embed_hash: note.content_hash,
            dense_indexed_hash: note.content_hash,
            chunker_version: nil
          ]
        ],
        skip_tenant_check: true
      )

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        # Simulate a concurrent edit landing while the embedder is in flight.
        from(n in Note, where: n.id == ^note.id)
        |> Repo.update_all([set: [content_hash: "changed_mid_embed"]], skip_tenant_check: true)

        {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
      end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      updated = Engram.Fixtures.raw_note!(note.id)
      assert is_nil(updated.chunker_version)
    end

    test "rebuilds an over-budget note's keyword index when the chunker version is stale", %{
      bypass: bypass,
      note: note
    } do
      import Ecto.Query

      # An over-budget note carries the same bad chunks as everyone else's, and
      # re-chunking it sparse-only calls no embedder, so #1620 rebuilds it too.
      # The absence of a Mox expectation is the assertion that Voyage is NOT hit.
      Engram.UsageMeters.bucket_take(note.user_id, 6_000_000, 6_000_000)

      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all(
        [set: [embed_hash: note.content_hash, dense_indexed_hash: nil, chunker_version: nil]],
        skip_tenant_check: true
      )

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      updated = Engram.Fixtures.raw_note!(note.id)
      assert updated.chunker_version == Markdown.chunker_version()
      # Still sparse-only: the rebuild must not invent dense vectors.
      assert is_nil(updated.dense_indexed_hash)
    end

    test "optimistic lock: does not stamp embed_hash if content changed mid-embed", %{
      bypass: bypass,
      note: note
    } do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        # Simulate concurrent edit: change content_hash while embedding
        import Ecto.Query

        from(n in Note, where: n.id == ^note.id)
        |> Repo.update_all([set: [content_hash: "changed_during_embed"]],
          skip_tenant_check: true
        )

        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      updated = Engram.Fixtures.raw_note!(note.id)
      # embed_hash should NOT have been set (content_hash changed)
      assert is_nil(updated.embed_hash)
    end

    test "discards job when note doesn't exist" do
      assert {:discard, _} =
               perform_job(EmbedNote, %{note_id: "00000000-0000-0000-0000-000000999999"})
    end

    # Voyage rate-limit (429) must not burn an Oban attempt. Five 429s in a
    # row would otherwise discard the job (see handoff
    # 2026-05-24-embed-rate-limit-defenses.md: 1167 discards from free-tier
    # 3-RPM bucket).
    test "snoozes job when Voyage returns 429 rate-limit error", %{bypass: bypass, note: note} do
      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts ->
        {:error, {429, %{"detail" => "rate limit exceeded"}}}
      end)

      assert {:snooze, 60} = perform_job(EmbedNote, %{note_id: note.id})
    end

    # Integration regression: pins the `{:error, {429, _}}` contract
    # end-to-end through the real Voyage adapter → Indexing → worker.
    # If a future change wraps the error tuple anywhere in the pipeline
    # (e.g. `{:error, %{stage: :embed, reason: {429, _}}}`), the snooze
    # arm in run_embed silently regresses to the discard cascade — the
    # very incident this whole PR exists to prevent.
    test "integration: real Voyage HTTP 429 → snooze (no MockEmbedder)",
         %{bypass: bypass, note: note} do
      voyage_bypass = Bypass.open()

      prev_embedder = Application.get_env(:engram, :embedder)
      prev_voyage_url = Application.get_env(:engram, :voyage_url)
      prev_voyage_key = Application.get_env(:engram, :voyage_api_key)

      Application.put_env(:engram, :embedder, Engram.Embedders.Voyage)
      Application.put_env(:engram, :voyage_url, "http://localhost:#{voyage_bypass.port}")
      Application.put_env(:engram, :voyage_api_key, "test-key")

      on_exit(fn ->
        Application.put_env(:engram, :embedder, prev_embedder)

        if prev_voyage_url,
          do: Application.put_env(:engram, :voyage_url, prev_voyage_url),
          else: Application.delete_env(:engram, :voyage_url)

        if prev_voyage_key,
          do: Application.put_env(:engram, :voyage_api_key, prev_voyage_key),
          else: Application.delete_env(:engram, :voyage_api_key)
      end)

      stub_qdrant_optional(bypass)

      # `expect` (not `expect_once`) because Req's default
      # `retry: :transient, max_retries: 3` retries 429 up to three times
      # before giving up. Bypass returning 500 on a missing route after the
      # first call would short-circuit the snooze path.
      Bypass.expect(voyage_bypass, "POST", "/v1/embeddings", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(429, ~s({"detail":"rate limit exceeded"}))
      end)

      assert {:snooze, 60} =
               perform_job(EmbedNote, %{note_id: note.id},
                 attempt: 1,
                 max_attempts: 5
               )
    end

    # H7: with `truncation: false`, an over-length input is a 400 that no retry
    # can fix. Never re-sent: the note is indexed keyword-only (zero Voyage
    # spend) on the FIRST attempt and parked until its content changes, not
    # on a 6h poison loop, and the park shows in embed-status.
    test "integration: a context-window 400 indexes keyword-only and parks until edited",
         %{bypass: bypass, note: note} do
      voyage_bypass = Bypass.open()
      prev_embedder = Application.get_env(:engram, :embedder)
      Application.put_env(:engram, :embedder, Engram.Embedders.Voyage)
      Engram.ServiceConfig.put_override(:voyage_url, "http://localhost:#{voyage_bypass.port}")
      Engram.ServiceConfig.put_override(:voyage_api_key, "test-key")
      on_exit(fn -> Application.put_env(:engram, :embedder, prev_embedder) end)

      stub_qdrant_optional(bypass)
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Bypass.expect(voyage_bypass, "POST", "/v1/embeddings", fn conn ->
        Agent.update(counter, &(&1 + 1))

        Plug.Conn.send_resp(
          conn,
          400,
          ~s({"detail":"The input at index 0 does not fit into the model's context window of 32000 tokens."})
        )
      end)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id}, attempt: 1, max_attempts: 5)
      assert Agent.get(counter, & &1) == 1

      parked = Engram.Fixtures.raw_note!(note.id)
      # Keyword-indexed: the content is stamped indexed, with no dense leg.
      assert parked.embed_hash == parked.content_hash
      assert parked.dense_indexed_hash == nil
      assert parked.embed_retry_after == EmbedNote.parked_until_edited()
      assert parked.embed_budget_parked == nil
    end

    test "returns {:error, _} for non-429 embed failures (preserves retry behavior)",
         %{bypass: bypass, note: note} do
      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts ->
        {:error, {500, %{"detail" => "internal error"}}}
      end)

      assert {:error, {500, _}} = perform_job(EmbedNote, %{note_id: note.id})
    end

    test "logs the per-attempt failure with note_id + bounded error_kind (not silent until discard)",
         %{bypass: bypass, note: note} do
      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts ->
        {:error, {500, %{"detail" => "secret-internal-detail"}}}
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {500, _}} = perform_job(EmbedNote, %{note_id: note.id})
        end)

      assert log =~ "embed_attempt_failed"
      assert log =~ "note_id=#{note.id}"
      # The HTTP status is the triage signal (401 vs 429 vs 500 vs 503).
      assert log =~ "status=500"
      # The raw upstream body never lands in the log.
      refute log =~ "secret-internal-detail"
    end

    test "discards job when note is soft-deleted", %{user: user} do
      note = insert(:note, user: user, deleted_at: DateTime.utc_now())
      assert {:discard, _} = perform_job(EmbedNote, %{note_id: note.id})
    end

    # #2277: prod counted discards that no log line explained.
    test "a discard logs its note and reason", %{user: user} do
      Logger.put_module_level(EmbedNote, :info)
      on_exit(fn -> Logger.delete_module_level(EmbedNote) end)
      note = insert(:note, user: user, deleted_at: DateTime.utc_now())

      log =
        ExUnit.CaptureLog.capture_log([metadata: [:note_id, :reason, :loki_ship]], fn ->
          assert {:discard, _} =
                   perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})
        end)

      assert log =~ "embed job discarded"
      assert log =~ "note_id=#{note.id}"
      assert log =~ "reason="
      assert log =~ "loki_ship=true"
    end

    # T3.7 — RotationGate
    test "snoozes for 60 seconds when user's DEK rotation is in progress", %{
      note: note,
      user: user
    } do
      # Set lock directly — do NOT use RotationLock.acquire/2 (advisory lock
      # does not survive across a Sandbox checkout in non-async tests).
      Repo.update_all(
        from(u in User, where: u.id == ^user.id),
        [set: [dek_rotation_locked_at: DateTime.utc_now()]],
        skip_tenant_check: true
      )

      # No mock expectations — if it reached the embedder, Mox would fail
      assert {:snooze, 60} = perform_job(EmbedNote, %{note_id: note.id})
    end

    # Note: the {:discard, :user_deleted} arm is triggered when RotationGate.check/1
    # returns {:error, :user_not_found}. Because notes carry a FK to users, it is
    # not possible to have a valid note_id for a hard-deleted user within the DB
    # constraints. The user_not_found path is covered by rotation_gate_test.exs
    # (check/1 with id 0). The worker arm exists as a safety net for any future
    # scenario where notes outlive users (e.g., deferred FK, cascade delay).

    test "decrypts content before indexing for encrypted vault", %{bypass: bypass} do
      DekCache.invalidate_all()

      user = insert(:user)
      {:ok, user} = Crypto.ensure_user_dek(user)
      vault = insert(:vault, user: user)

      # upsert_note encrypts content on the way in
      {:ok, note} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "secure/secret.md",
            "content" => "# Secret\n\nClassified content.",
            "mtime" => 1_000.0
          },
          actor: "api"
        )

      # Embedder should receive non-empty texts (plaintext chunks, not "")
      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        # texts come from Markdown.parse on the decrypted content — must be non-empty
        assert texts != []
        assert Enum.all?(texts, fn t -> is_binary(t) and t != "" end)
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      test_pid = self()

      Bypass.expect(bypass, fn conn ->
        if String.contains?(conn.request_path, "/points") and conn.method == "PUT" do
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test_pid, {:upsert_body, Jason.decode!(body)})
          Plug.Conn.send_resp(conn, 200, ~s({"result": true}))
        else
          Plug.Conn.send_resp(conn, 200, ~s({"result": true}))
        end
      end)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      # The worker indexed the decrypted note: the payload is its identity
      # (`u`, `v`, `n`, R3a), no text or title at all, plain or sealed.
      assert_received {:upsert_body, body}
      points = body["points"]
      assert points != []

      Enum.each(points, fn p ->
        payload = p["payload"]
        assert Map.keys(payload) |> Enum.sort() == ~w(n u v)
        # Every upserted point names its note row (R2, Engram#2263).
        assert payload["n"] == String.replace(note.id, "-", "")
        refute Enum.any?(~w(text text_nonce title title_nonce), &Map.has_key?(payload, &1))
        refute Jason.encode!(payload) =~ "Classified"
      end)

      # embed_hash should be stamped, confirming the job ran to completion
      updated = Engram.Fixtures.raw_note!(note.id)
      assert updated.embed_hash == updated.content_hash
    end
  end

  describe "new_debounced — settle debounce" do
    setup do
      prev_settle = Application.get_env(:engram, :embed_settle_seconds)
      prev_max = Application.get_env(:engram, :embed_settle_max_wait_seconds)
      Application.put_env(:engram, :embed_settle_seconds, 30)
      Application.put_env(:engram, :embed_settle_max_wait_seconds, 300)

      on_exit(fn ->
        restore = fn key, val ->
          if is_nil(val),
            do: Application.delete_env(:engram, key),
            else: Application.put_env(:engram, key, val)
        end

        restore.(:embed_settle_seconds, prev_settle)
        restore.(:embed_settle_max_wait_seconds, prev_max)
      end)

      :ok
    end

    defp embed_job(note_id) do
      from(j in Oban.Job, where: fragment("? ->> 'note_id' = ?", j.args, ^to_string(note_id)))
      |> Repo.one!()
    end

    test "schedules ~settle seconds out by default", %{note: note} do
      {:ok, _} = Oban.insert(EmbedNote.new_debounced(note.id, note.user_id))

      job = embed_job(note.id)
      diff = DateTime.diff(job.scheduled_at, DateTime.utc_now(), :second)
      assert diff in 25..35
    end

    test "a rapid re-insert keeps a single job and pushes the timer out", %{note: note} do
      {:ok, _} = EmbedNote.insert_debounced(note.id, note.user_id)
      {:ok, _} = EmbedNote.insert_debounced(note.id, note.user_id)

      jobs =
        from(j in Oban.Job, where: fragment("? ->> 'note_id' = ?", j.args, ^to_string(note.id)))
        |> Repo.all()

      assert length(jobs) == 1
      diff = DateTime.diff(hd(jobs).scheduled_at, DateTime.utc_now(), :second)
      assert diff in 25..35
    end

    test "clamps scheduled_at to the max-wait ceiling for a continuously-edited note",
         %{note: note} do
      {:ok, _} = EmbedNote.insert_debounced(note.id, note.user_id)

      # Backdate the burst start to 290s ago — 10s short of the 300s ceiling.
      # The next edit must clamp to the ceiling (~now+10s), NOT the full 30s settle.
      burst_start = DateTime.add(DateTime.utc_now(), -290, :second)

      from(j in Oban.Job, where: fragment("? ->> 'note_id' = ?", j.args, ^to_string(note.id)))
      |> Repo.update_all(set: [inserted_at: burst_start])

      {:ok, returned} = EmbedNote.insert_debounced(note.id, note.user_id)

      job = embed_job(note.id)
      diff = DateTime.diff(job.scheduled_at, DateTime.utc_now(), :second)
      assert diff <= 15
      assert returned.scheduled_at == job.scheduled_at
    end

    # A big note edited all day re-indexed every 5 minutes (prod 2026-11-05:
    # 500-760 chunk notes, 95-209 passes a day), and every pass re-chunks the
    # whole note. Its ceiling scales with its size, to a fixed cap.
    defp set_chunks(note, count) do
      {1, _} =
        Repo.update_all(
          from(s in Engram.Notes.NoteIndexState, where: s.note_id == ^note.id),
          [set: [chunk_count: count]],
          skip_tenant_check: true
        )
    end

    defp backdate_burst(note, seconds) do
      from(j in Oban.Job, where: fragment("? ->> 'note_id' = ?", j.args, ^to_string(note.id)))
      |> Repo.update_all(set: [inserted_at: DateTime.add(DateTime.utc_now(), -seconds, :second)])
    end

    test "a big note's ceiling scales with its size: past 300s it still settles",
         %{note: note} do
      set_chunks(note, 600)
      {:ok, _} = EmbedNote.insert_debounced(note.id, note.user_id)
      backdate_burst(note, 400)

      {:ok, _} = EmbedNote.insert_debounced(note.id, note.user_id)

      diff = DateTime.diff(embed_job(note.id).scheduled_at, DateTime.utc_now(), :second)
      assert diff in 25..35
    end

    test "the scaled ceiling has a fixed cap", %{note: note} do
      set_chunks(note, 1_000_000)
      {:ok, _} = EmbedNote.insert_debounced(note.id, note.user_id)
      backdate_burst(note, EmbedNote.max_wait_cap_seconds() - 10)

      {:ok, _} = EmbedNote.insert_debounced(note.id, note.user_id)

      diff = DateTime.diff(embed_job(note.id).scheduled_at, DateTime.utc_now(), :second)
      assert diff <= 15
    end

    test "max_wait_seconds: the base for a small note, 3 s a chunk, capped" do
      assert EmbedNote.max_wait_seconds(nil) == 300
      assert EmbedNote.max_wait_seconds(10) == 300
      assert EmbedNote.max_wait_seconds(300) == 900
      assert EmbedNote.max_wait_seconds(600) == 1_800
      assert EmbedNote.max_wait_seconds(100_000) == EmbedNote.max_wait_cap_seconds()
      assert EmbedNote.max_wait_cap_seconds() == 1_800
      # The dedup window spans the longest ceiling, or a long burst forks a job.
      assert EmbedNote.settle_window_seconds() == 1_800 + 30
      # A note's own grace is its own ceiling: a small note is not given a big one's.
      assert EmbedNote.settle_window_seconds(nil) == 300 + 30
      assert EmbedNote.settle_window_seconds(300) == 900 + 30
      assert EmbedNote.settle_window_seconds(100_000) == 1_800 + 30
    end

    test "a re-insert inside the ceiling keeps the full settle window", %{note: note} do
      {:ok, _} = EmbedNote.insert_debounced(note.id, note.user_id)
      burst_start = DateTime.add(DateTime.utc_now(), -60, :second)

      from(j in Oban.Job, where: fragment("? ->> 'note_id' = ?", j.args, ^to_string(note.id)))
      |> Repo.update_all(set: [inserted_at: burst_start])

      {:ok, _} = EmbedNote.insert_debounced(note.id, note.user_id)

      diff = DateTime.diff(embed_job(note.id).scheduled_at, DateTime.utc_now(), :second)
      assert diff in 25..35
    end
  end

  describe "perform/1 — poison-loop guard" do
    test "stamps embed_retry_after on the final failed attempt", %{bypass: bypass, note: note} do
      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts -> {:error, {500, %{"detail" => "boom"}}} end)

      assert {:error, {500, _}} =
               perform_job(EmbedNote, %{note_id: note.id}, attempt: 5, max_attempts: 5)

      updated = Engram.Fixtures.raw_note!(note.id)
      assert updated.embed_retry_after != nil
      assert DateTime.compare(updated.embed_retry_after, DateTime.utc_now()) == :gt
    end

    # R6: the retry is a job scheduled for the cooldown's end, in the park's
    # transaction, so no sweep has to find the note when the cooldown lapses.
    test "a parked note is retried at its cooldown's end by a scheduled job",
         %{bypass: bypass, note: note} do
      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts -> {:error, {500, %{"detail" => "boom"}}} end)

      assert {:error, {500, _}} =
               perform_job(EmbedNote, %{note_id: note.id}, attempt: 5, max_attempts: 5)

      parked = Engram.Fixtures.raw_note!(note.id)
      assert [retry] = all_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
      assert retry.priority == EmbedNote.backfill_priority()
      assert abs(DateTime.diff(retry.scheduled_at, parked.embed_retry_after)) <= 1
    end

    test "a transient transport failure gets a SHORT cooldown, not the 6h poison",
         %{bypass: bypass, note: note} do
      # "Qdrant/Ollama not reachable" recovers on its own — a 6h park stranded
      # notes through the 2026-07-19 Qdrant outage. Transport errors get a short
      # cooldown so the note re-embeds on the next reconcile.
      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts ->
        {:error, %Req.TransportError{reason: :econnrefused}}
      end)

      assert {:error, %Req.TransportError{}} =
               perform_job(EmbedNote, %{note_id: note.id}, attempt: 5, max_attempts: 5)

      updated = Engram.Fixtures.raw_note!(note.id)
      cooldown = DateTime.diff(updated.embed_retry_after, DateTime.utc_now())

      assert 60 <= cooldown and cooldown <= 900,
             "transient cooldown was #{cooldown}s, expected ~300s (not the 6h poison)"
    end

    test "a persistent content (4xx) failure keeps the long 6h poison cooldown",
         %{bypass: bypass, note: note} do
      # A 4xx (bad request / unembeddable content) won't fix itself on retry —
      # keep the long cooldown so ReconcileEmbeddings stops re-enqueuing it.
      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts -> {:error, {400, %{"detail" => "unembeddable"}}} end)

      assert {:error, {400, _}} =
               perform_job(EmbedNote, %{note_id: note.id}, attempt: 5, max_attempts: 5)

      updated = Engram.Fixtures.raw_note!(note.id)
      cooldown = DateTime.diff(updated.embed_retry_after, DateTime.utc_now())
      assert cooldown > 20_000, "persistent cooldown was #{cooldown}s, expected ~21600s (6h)"
    end

    test "parks a nil-content_hash note on the final attempt (id-only match)",
         %{bypass: bypass, note: note} do
      # A nil content_hash must still park — otherwise the optimistic
      # `content_hash = NULL` guard never matches and the loop persists.
      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all([set: [content_hash: nil]], skip_tenant_check: true)

      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts -> {:error, {500, %{"detail" => "boom"}}} end)

      assert {:error, {500, _}} =
               perform_job(EmbedNote, %{note_id: note.id}, attempt: 5, max_attempts: 5)

      updated = Engram.Fixtures.raw_note!(note.id)
      assert updated.embed_retry_after != nil
    end

    test "does NOT stamp embed_retry_after on a non-final attempt", %{bypass: bypass, note: note} do
      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts -> {:error, {500, %{"detail" => "boom"}}} end)

      assert {:error, {500, _}} =
               perform_job(EmbedNote, %{note_id: note.id}, attempt: 1, max_attempts: 5)

      updated = Engram.Fixtures.raw_note!(note.id)
      assert is_nil(updated.embed_retry_after)
    end

    test "emits [:engram, :embed, :poison] telemetry on the final failed attempt",
         %{bypass: bypass, note: note} do
      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts -> {:error, {503, %{"detail" => "boom"}}} end)

      test_pid = self()
      handler_id = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler_id,
        [:engram, :embed, :poison],
        fn _e, measurements, metadata, _ ->
          send(test_pid, {:poison, measurements, metadata})
        end,
        nil
      )

      try do
        assert {:error, {503, _}} =
                 perform_job(EmbedNote, %{note_id: note.id}, attempt: 5, max_attempts: 5)
      after
        :telemetry.detach(handler_id)
      end

      assert_received {:poison, %{count: 1}, %{status: 503, note_id: note_id}}
      assert note_id == note.id
    end

    test "clears embed_retry_after on a successful embed", %{bypass: bypass, note: note} do
      # Simulate a previously-poisoned note still carrying a cooldown stamp.
      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all(
        [set: [embed_retry_after: DateTime.add(DateTime.utc_now(), 3600, :second)]],
        skip_tenant_check: true
      )

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      stub_qdrant_optional(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      updated = Engram.Fixtures.raw_note!(note.id)
      assert is_nil(updated.embed_retry_after)
    end
  end

  describe "job scheduling" do
    test "Notes.upsert_note enqueues EmbedNote job", %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Test/Scheduled.md",
            "content" => "# Scheduled",
            "mtime" => 1_000.0
          },
          actor: "api"
        )

      # Oban is in :manual mode globally: jobs stay in 'scheduled' state for
      # assertion. The write queues one NoteCommitted (R6 outbox), which
      # enqueues the embed.
      _ = NoteCommittedDispatch.run()
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})
    end

    test "upsert with unchanged content does not enqueue embed job", %{user: user, vault: vault} do
      {:ok, note} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Test/NoChange.md",
            "content" => "# Same content",
            "mtime" => 1_000.0
          },
          actor: "api"
        )

      # First upsert triggers embed
      _ = NoteCommittedDispatch.run()
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})

      # Re-upsert with same content — should not enqueue another
      {:ok, _} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Test/NoChange.md",
            "content" => "# Same content",
            "mtime" => 2_000.0
          },
          actor: "api"
        )

      # Still only one job
      assert NoteCommittedDispatch.run() == 0
      jobs = all_enqueued(worker: EmbedNote)
      assert length(jobs) == 1
    end

    test "delete_note does not enqueue an additional embed job", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      # Stub all Qdrant requests — the background delete_note_index Task may hit Qdrant
      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/delete", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result": {"status": "ok"}}))
      end)

      {:ok, note} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Test/Gone.md",
            "content" => "# Gone",
            "mtime" => 1_000.0
          },
          actor: "api"
        )

      _ = NoteCommittedDispatch.run()
      Notes.delete_note(user, vault, note.path)
      # Allow the background Task to complete before checking job count
      Process.sleep(100)

      # Only the upsert job, nothing from delete
      jobs = all_enqueued(worker: EmbedNote)
      assert length(jobs) == 1
    end
  end

  # The pricing v2 §A phone-verification gate was removed along with
  # REQUIRE_PHONE_FOR_EMBED: it never ran outside its own tests (prod pinned
  # the flag to "false" for its whole life). An unverified phone must NOT
  # affect embedding — this is the regression guard for that.
  describe "perform/1 — phone verification" do
    test "embeds normally for a user with no verified phone",
         %{bypass: bypass, note: note, user: user} do
      assert is_nil(user.phone_verified_at)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
    end
  end

  describe "perform/1 — embed budget runs out after a dense index" do
    test "a sparse-only re-index clears dense_indexed_hash, so a raised budget can backfill it",
         %{bypass: bypass, user: user, note: note} do
      # Index once WITH dense vectors.
      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end)

      stub_qdrant(bypass)
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
      assert %Note{dense_indexed_hash: dense} = Engram.Fixtures.raw_note!(note.id)
      refute is_nil(dense)

      # Exhaust the budget, then edit. The re-index rebuilds the note's points
      # sparse-only, so the dense vectors this column names no longer exist.
      left = Engram.UsageMeters.bucket_available(user.id, 6_000_000)
      {:ok, _} = Engram.UsageMeters.bucket_take(user.id, left, 6_000_000)

      {:ok, note} =
        Notes.upsert_note(
          user,
          Repo.get!(Engram.Vaults.Vault, note.vault_id, skip_tenant_check: true),
          %{
            "path" => note.path,
            "content" => "# Hello\n\nDifferent words entirely.",
            "mtime" => 2_000.0
          },
          actor: "api"
        )

      # No second MockEmbedder expectation: the edit must not reach Voyage.
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      # Leaving the old hash would make ReconcileEmbeddings' dense backfill
      # (which selects on `is_nil(dense_indexed_hash)`) skip this note forever.
      assert %Note{dense_indexed_hash: nil} = Engram.Fixtures.raw_note!(note.id)
    end
  end

  # Self-heal for the removed search-coverage cap (`indexed_notes_cap`, gone
  # 2026-10-17). A note the cap skipped was stamped "indexed" with no chunk
  # rows and no dense hash. Nothing may need an operator to fix those: the
  # normal ReconcileEmbeddings tick must pick them up and EmbedNote must index
  # them.
  describe "perform/1 — notes the removed index cap skipped" do
    # The exact row shape the old over-cap pass left behind.
    defp stamp_as_cap_skipped(note) do
      {:ok, _} =
        Repo.with_tenant(note.user_id, fn ->
          Repo.update_all(from(n in Note, where: n.id == ^note.id),
            set: [
              embed_hash: note.content_hash,
              dense_indexed_hash: nil,
              embed_model: nil,
              chunker_version: Markdown.chunker_version(),
              keyword_version: Engram.KeywordIndex.version()
            ]
          )
        end)

      refute Repo.exists?(from(c in Engram.Notes.ChunkPoint, where: c.note_id == ^note.id),
               skip_tenant_check: true
             )
    end

    test "a cap-skipped Free note is indexed by the normal reconcile path",
         %{bypass: bypass, note: note} do
      stamp_as_cap_skipped(note)

      assert :ok = perform_job(Engram.Workers.ReconcileEmbeddings, %{})
      assert_enqueued(worker: EmbedNote, args: %{"note_id" => note.id})

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      assert Repo.exists?(from(c in Engram.Notes.ChunkPoint, where: c.note_id == ^note.id),
               skip_tenant_check: true
             )

      indexed = Engram.Fixtures.raw_note!(note.id)
      assert indexed.dense_indexed_hash == indexed.content_hash
    end

    test "with the embed budget spent it still gets a keyword index, not a park",
         %{bypass: bypass, user: user, note: note} do
      prev = Application.get_env(:engram, :limits_enforced)
      Application.put_env(:engram, :limits_enforced, true)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:engram, :limits_enforced),
          else: Application.put_env(:engram, :limits_enforced, prev)
      end)

      stamp_as_cap_skipped(note)
      Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)
      stub_qdrant(bypass)

      # No MockEmbedder expectation: a Voyage call fails the test. Parking here
      # (the budget-spent path for a sparse-indexed note) would leave this note
      # with no index at all, since it never had one.
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      assert Repo.exists?(from(c in Engram.Notes.ChunkPoint, where: c.note_id == ^note.id),
               skip_tenant_check: true
             )
    end

    test "the budget-spent backfill does not fire the abuse warning per note",
         %{bypass: bypass, user: user, note: note} do
      prev = Application.get_env(:engram, :limits_enforced)
      Application.put_env(:engram, :limits_enforced, true)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:engram, :limits_enforced),
          else: Application.put_env(:engram, :limits_enforced, prev)
      end)

      stamp_as_cap_skipped(note)
      Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)
      stub_qdrant(bypass)

      handler = "budget-exhausted-#{System.unique_integer()}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:engram, :abuse, :embed_budget_exhausted],
        fn _, _, _, _ -> send(test_pid, :budget_exhausted) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      # A spent budget is already known before the pass; a former over-cap
      # vault backfills thousands of these, one abuse event each would drown
      # the real signal.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = perform_job(EmbedNote, %{note_id: note.id})
        end)

      refute_received :budget_exhausted
      refute log =~ "embed-token bucket empty"
    end
  end

  describe "perform/1: Free refilling embed-token bucket" do
    setup do
      # Users without a Subscription default to :free tier (Billing.tier/1).
      # Free's embed_token_bucket = 6M per LimitKeys catalog.
      prev = Application.get_env(:engram, :limits_enforced)
      Application.put_env(:engram, :limits_enforced, true)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:engram, :limits_enforced),
          else: Application.put_env(:engram, :limits_enforced, prev)
      end)

      :ok
    end

    test "an exhausted budget still builds the keyword index, without calling Voyage",
         %{bypass: bypass, user: user, note: note} do
      # Cancelling here (the old behaviour) cost an over-budget user their
      # BM25 index too, so the note stopped being searchable at all.
      Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)
      stub_qdrant(bypass)

      # No Mock expect declared: a Voyage call fails the test.
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      assert Engram.UsageMeters.lifetime_embed_tokens(user.id) == 6_000_000

      assert Repo.exists?(from(c in Engram.Notes.ChunkPoint, where: c.note_id == ^note.id),
               skip_tenant_check: true
             )

      indexed = Engram.Fixtures.raw_note!(note.id)
      assert indexed.embed_hash == indexed.content_hash
      assert is_nil(indexed.dense_indexed_hash)
      # Parked, so ReconcileEmbeddings' dense backfill does not re-run it every tick.
      assert DateTime.compare(indexed.embed_retry_after, DateTime.utc_now()) == :gt
    end

    # The cap degrades silently to sparse-only, so nothing else tells product
    # analytics the user hit it.
    test "an exhausted budget reports a silent limit_hit once",
         %{bypass: bypass, user: user, vault: vault, note: note} do
      ph = Bypass.open()

      for k <- [:posthog_key, :posthog_host] do
        prev = Application.get_env(:engram, k)
        on_exit(fn -> Application.put_env(:engram, k, prev) end)
      end

      Application.put_env(:engram, :posthog_key, "phc_test_token")
      Application.put_env(:engram, :posthog_host, "http://localhost:#{ph.port}")
      EngramWeb.RateLimiter.reset_buckets!()
      parent = self()

      Bypass.stub(ph, "POST", "/capture/", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:captured, Jason.decode!(body)})
        Plug.Conn.resp(conn, 200, "1")
      end)

      Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)
      stub_qdrant(bypass)

      other =
        Engram.Fixtures.insert_note!(user, vault, %{
          path: "Test/Two.md",
          content: "# Two\n\nMore."
        })

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
      assert :ok = perform_job(EmbedNote, %{note_id: other.id})

      assert_receive {:captured, body}, 1_000
      assert body["event"] == "limit_hit"
      assert body["properties"]["limit_key"] == "embed_token_bucket"
      assert body["properties"]["silent"] == true
      refute_receive {:captured, %{"event" => "limit_hit"}}, 300
    end

    test "the empty-bucket warning fires once per user per day, not per note",
         %{bypass: bypass, user: user, vault: vault, note: note} do
      EngramWeb.RateLimiter.reset_buckets!()
      Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)
      stub_qdrant(bypass)

      handler = "budget-exhausted-#{System.unique_integer()}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:engram, :abuse, :embed_budget_exhausted],
        fn _, _, _, _ -> send(test_pid, :budget_exhausted) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      others =
        for i <- 1..3 do
          Engram.Fixtures.insert_note!(user, vault, %{path: "Test/N#{i}.md", content: "# N#{i}"})
        end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for n <- [note | others], do: assert(:ok = perform_job(EmbedNote, %{note_id: n.id}))
        end)

      assert_received :budget_exhausted
      refute_received :budget_exhausted
      assert length(String.split(log, "embed-token bucket empty")) == 2
    end

    test "proceeds and increments the counter on success",
         %{bypass: bypass, user: user, note: note} do
      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      assert Engram.UsageMeters.lifetime_embed_tokens(user.id) > 0
    end

    # #1618: since chunk reuse (#1595) a pass embeds only the changed chunks,
    # but the meter kept billing the whole note on every edit.
    test "charges only the chunks a pass actually embeds",
         %{bypass: bypass, user: user, vault: vault} do
      stub_qdrant(bypass)
      test_pid = self()

      stub(Engram.MockEmbedder, :embed_texts, fn texts ->
        send(test_pid, {:embedded, texts})
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      body =
        Enum.map_join(
          1..6,
          "\n\n",
          &"## Section #{&1}\n\n#{String.duplicate("#{Enum.at(@words, &1 - 1)} ", 200)}"
        )

      note =
        Engram.Fixtures.insert_note!(user, vault, %{
          path: "Test/Long.md",
          content: "# Long\n\n" <> body
        })

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
      first = Engram.UsageMeters.lifetime_embed_tokens(user.id)
      _ = drain_embedded()

      {:ok, _} =
        Notes.upsert_note(
          user,
          vault,
          %{
            "path" => "Test/Long.md",
            "content" =>
              "# Long\n\n" <> String.replace(body, "charlie ", "edited ", global: false),
            "mtime" => 2_000.0
          },
          actor: "api"
        )

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      sent = drain_embedded()
      assert sent != [], "the edited section must be re-embedded"
      delta = Engram.UsageMeters.lifetime_embed_tokens(user.id) - first
      assert delta == Engram.UsageMeters.estimate_tokens(Enum.join(sent))
      assert delta < div(first, 2)
    end

    test "a pass that reuses every chunk charges nothing",
         %{bypass: bypass, user: user, note: note} do
      stub_qdrant(bypass)

      # Exactly one embed call: the second pass must reach Voyage with nothing.
      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
      first = Engram.UsageMeters.lifetime_embed_tokens(user.id)

      Repo.update_all(from(n in Note, where: n.id == ^note.id), [set: [embed_hash: nil]],
        skip_tenant_check: true
      )

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      assert Engram.UsageMeters.lifetime_embed_tokens(user.id) == first
    end

    test "a failed embed gives its reservation back", %{bypass: bypass, user: user, note: note} do
      stub_qdrant_optional(bypass)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn _texts -> {:error, :unavailable} end)

      assert {:error, _} = perform_job(EmbedNote, %{note_id: note.id})
      assert Engram.UsageMeters.lifetime_embed_tokens(user.id) == 0
    end

    # A crash between reserving and the embed returning must give the
    # reservation back too, or every retry of a crashing job eats more of a
    # Free user's lifetime budget.
    test "an embedder that raises gives its reservation back",
         %{bypass: bypass, user: user, note: note} do
      stub_qdrant_optional(bypass)
      Engram.MockEmbedder |> expect(:embed_texts, fn _texts -> raise "boom" end)

      assert_raise RuntimeError, fn -> perform_job(EmbedNote, %{note_id: note.id}) end
      assert Engram.UsageMeters.lifetime_embed_tokens(user.id) == 0
    end

    test "an embedder that exits gives its reservation back",
         %{bypass: bypass, user: user, note: note} do
      stub_qdrant_optional(bypass)
      Engram.MockEmbedder |> expect(:embed_texts, fn _texts -> exit(:timeout) end)

      # Oban.Testing surfaces an exit from the job as Oban.CrashError.
      assert_raise Oban.CrashError, fn -> perform_job(EmbedNote, %{note_id: note.id}) end
      assert Engram.UsageMeters.lifetime_embed_tokens(user.id) == 0
    end

    test "a refilled bucket re-embeds a keyword-only note densely",
         %{bypass: bypass, user: user, note: note} do
      Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)
      stub_qdrant(bypass)

      # Empty bucket: keyword-only, parked, and no Voyage (no Mox expectation).
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
      parked = Engram.Fixtures.raw_note!(note.id)
      assert is_nil(parked.dense_indexed_hash)
      assert parked.embed_budget_parked == true

      # A month passes: ~500k tokens refill and the park expires, so the
      # ReconcileEmbeddings dense backfill hands the note back to EmbedNote.
      month_ago = DateTime.add(DateTime.utc_now(), -30, :day)

      Repo.update_all(from(m in Engram.UsageMeters.Meter, where: m.user_id == ^user.id),
        set: [embed_bucket_at: month_ago]
      )

      Repo.update_all(
        from(n in Note, where: n.id == ^note.id),
        [set: [embed_retry_after: month_ago]],
        skip_tenant_check: true
      )

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      dense = Engram.Fixtures.raw_note!(note.id)
      assert dense.dense_indexed_hash == dense.content_hash
      assert dense.embed_budget_parked == nil
    end

    test "a paid user is never limited by a drained bucket",
         %{bypass: bypass, user: user, note: note} do
      Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)
      insert(:subscription, user: user, tier: "pro", status: "active")

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
      indexed = Engram.Fixtures.raw_note!(note.id)
      assert indexed.dense_indexed_hash == indexed.content_hash
    end

    test "self-host (limits not enforced) has no bucket",
         %{bypass: bypass, user: user, note: note} do
      Application.put_env(:engram, :limits_enforced, false)
      Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
      indexed = Engram.Fixtures.raw_note!(note.id)
      assert indexed.dense_indexed_hash == indexed.content_hash
    end

    test "an override with no bucket (-1) embeds even with the bucket drained",
         %{bypass: bypass, user: user, note: note} do
      Engram.UsageMeters.bucket_take(user.id, 6_000_000, 6_000_000)

      insert(:user_limit_override,
        user: user,
        key: "embed_token_bucket",
        value: %{"v" => -1}
      )

      Engram.MockEmbedder
      |> expect(:embed_texts, fn texts ->
        {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
      end)

      stub_qdrant(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
    end
  end

  # The default daily embed ceiling (`embed_tokens_per_day`).
  @ceiling 20_000_000

  defp spend_today(user_id, tokens \\ @ceiling),
    do: {:ok, _} = Engram.UsageMeters.day_take(user_id, tokens, @ceiling)

  # Events emitted by THIS process only: other async suites index notes too.
  defp attach_events(events) do
    handler = "embed-ceiling-#{System.unique_integer()}"
    test_pid = self()

    :telemetry.attach_many(
      handler,
      events,
      fn event, _, _, _ -> if self() == test_pid, do: send(test_pid, {:event, event}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp embeds_densely(bypass, note) do
    Engram.MockEmbedder
    |> expect(:embed_texts, fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end)

    stub_qdrant(bypass)
    assert :ok = perform_job(EmbedNote, %{note_id: note.id})
    indexed = Engram.Fixtures.raw_note!(note.id)
    assert indexed.dense_indexed_hash == indexed.content_hash
  end

  # What a windowed sweep does to a paid user's park: hands it back.
  defp hand_back(note) do
    Repo.update_all(
      from(n in Note, where: n.id == ^note.id),
      [set: [embed_budget_parked: nil, embed_retry_after: nil]],
      skip_tenant_check: true
    )
  end

  defp assert_parked_until_tomorrow(note, user_id) do
    parked = Engram.Fixtures.raw_note!(note.id)
    assert is_nil(parked.dense_indexed_hash)
    # The Free queue's park: the sweep's due index skips it.
    assert parked.embed_budget_parked == true
    assert parked.embed_retry_after == EmbedNote.parked_until_edited()

    assert_enqueued(
      worker: Engram.Workers.WakeBudgetParked,
      args: %{"user_id" => user_id},
      scheduled_at: {Engram.EmbedCeiling.resume_at(user_id), delta: 1}
    )
  end

  describe "perform/1: daily embed ceiling (Engram.EmbedCeiling)" do
    setup %{user: user} = ctx do
      EngramWeb.RateLimiter.reset_buckets!()
      unless ctx[:free], do: insert(:subscription, user: user, tier: "pro", status: "active")
      :ok
    end

    # Fails without the ceiling: a paid user had no limit, so the pass called
    # Voyage (no Mox expectation here, so that call fails the test).
    test "a paid user over the ceiling indexes keyword-only and parks until the next UTC day",
         %{bypass: bypass, user: user, note: note} do
      spend_today(user.id)
      stub_qdrant(bypass)
      attach_events([[:engram, :embed, :ceiling_parked], [:engram, :abuse, :embed_ceiling_hit]])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = perform_job(EmbedNote, %{note_id: note.id})
        end)

      indexed = Engram.Fixtures.raw_note!(note.id)
      assert indexed.embed_hash == indexed.content_hash

      assert Repo.exists?(from(c in Engram.Notes.ChunkPoint, where: c.note_id == ^note.id),
               skip_tenant_check: true
             )

      assert_parked_until_tomorrow(note, user.id)
      assert Engram.UsageMeters.day_used(user.id) == @ceiling

      assert_received {:event, [:engram, :embed, :ceiling_parked]}
      assert_received {:event, [:engram, :abuse, :embed_ceiling_hit]}
      assert log =~ "daily embed ceiling reached"
    end

    # Fails if the reservation refused correctly but never counted (and would
    # double count if `add_embed_tokens` still ran beside it).
    test "a paid pass under the ceiling counts its tokens against today, once",
         %{bypass: bypass, user: user, note: note} do
      embeds_densely(bypass, note)

      used = Engram.UsageMeters.day_used(user.id)
      assert used > 0
      assert Engram.UsageMeters.lifetime_embed_tokens(user.id) == used
    end

    test "the ceiling log fires once per user-day; every park is counted",
         %{bypass: bypass, user: user, vault: vault, note: note} do
      spend_today(user.id)
      stub_qdrant(bypass)
      attach_events([[:engram, :embed, :ceiling_parked], [:engram, :abuse, :embed_ceiling_hit]])

      other = Engram.Fixtures.insert_note!(user, vault, %{path: "Test/Other.md", content: "# O"})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for n <- [note, other], do: assert(:ok = perform_job(EmbedNote, %{note_id: n.id}))
        end)

      assert_received {:event, [:engram, :embed, :ceiling_parked]}
      assert_received {:event, [:engram, :embed, :ceiling_parked]}
      assert_received {:event, [:engram, :abuse, :embed_ceiling_hit]}
      refute_received {:event, [:engram, :abuse, :embed_ceiling_hit]}
      assert length(String.split(log, "daily embed ceiling reached")) == 2
    end

    # Red with the ceiling arm of `budget_blocks?/2` deleted: the handed-back
    # note runs a whole pass (a committed `[:engram, :indexing, :chunks]`).
    test "a parked note handed back while the day is spent parks again without a pass",
         %{bypass: bypass, user: user, note: note} do
      spend_today(user.id)
      stub_qdrant(bypass)
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
      hand_back(note)

      attach_events([[:engram, :indexing, :chunks]])
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      refute_received {:event, [:engram, :indexing, :chunks]}
      assert_parked_until_tomorrow(note, user.id)
    end

    # Red when only an exactly-spent day blocks: less than one chunk left
    # could embed nothing, so the pass would run, be refused and re-park.
    test "less than one chunk of tokens left counts as spent: no pass",
         %{bypass: bypass, user: user, note: note} do
      spend_today(user.id)
      stub_qdrant(bypass)
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
      hand_back(note)
      :ok = Engram.UsageMeters.release_embed_tokens(user.id, Engram.EmbedCeiling.floor() - 1)

      attach_events([[:engram, :indexing, :chunks]])
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      refute_received {:event, [:engram, :indexing, :chunks]}
      assert Engram.Fixtures.raw_note!(note.id).embed_budget_parked == true
    end

    test "the next UTC day re-embeds the parked note densely",
         %{bypass: bypass, user: user, note: note} do
      spend_today(user.id)
      stub_qdrant(bypass)
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})

      # The day turns: today's counter belongs to yesterday.
      Repo.update_all(from(m in Engram.UsageMeters.Meter, where: m.user_id == ^user.id),
        set: [embed_day: Date.add(Date.utc_today(), -1)]
      )

      embeds_densely(bypass, note)
    end

    test "the kill switch off restores the uncapped behaviour",
         %{bypass: bypass, user: user, note: note} do
      Engram.ServiceConfig.put_override(:embed_daily_ceiling, false)
      spend_today(user.id)
      embeds_densely(bypass, note)
    end

    # Unlimited is one rule: every staging account carries this override.
    test "a -1 embed bucket override is never capped and never counted",
         %{bypass: bypass, user: user, note: note} do
      insert(:user_limit_override, user: user, key: "embed_token_bucket", value: %{"v" => -1})
      embeds_densely(bypass, note)
      assert Engram.UsageMeters.day_used(user.id) == 0
      assert Engram.UsageMeters.lifetime_embed_tokens(user.id) > 0
    end

    test "a -1 embed bucket override embeds even with today's ceiling spent",
         %{bypass: bypass, user: user, note: note} do
      insert(:user_limit_override, user: user, key: "embed_token_bucket", value: %{"v" => -1})
      spend_today(user.id)
      embeds_densely(bypass, note)
    end

    test "a -1 embed_tokens_per_day override is never capped",
         %{bypass: bypass, user: user, note: note} do
      insert(:user_limit_override, user: user, key: "embed_tokens_per_day", value: %{"v" => -1})
      spend_today(user.id)
      embeds_densely(bypass, note)
    end

    test "self-host (limits not enforced) is never capped",
         %{bypass: bypass, user: user, note: note} do
      prev = Application.get_env(:engram, :limits_enforced)
      Application.put_env(:engram, :limits_enforced, false)
      on_exit(fn -> Application.put_env(:engram, :limits_enforced, prev) end)

      spend_today(user.id)
      embeds_densely(bypass, note)
    end

    test "a ceiling raised mid-day lets the spent user embed again",
         %{bypass: bypass, user: user, note: note} do
      spend_today(user.id)

      insert(:user_limit_override,
        user: user,
        key: "embed_tokens_per_day",
        value: %{"v" => 2 * @ceiling}
      )

      embeds_densely(bypass, note)
    end

    @tag :free
    test "a Free user is bounded by the bucket, not the ceiling",
         %{bypass: bypass, user: user, note: note} do
      spend_today(user.id)
      embeds_densely(bypass, note)
    end
  end

  describe "perform/1 — a note with nothing to index" do
    # Review of #1835: blob stripping made an image-only note parse to zero
    # chunks. A zero-chunk pass left `dense_indexed_hash` nil and cleared the
    # backoff, and ReconcileEmbeddings re-selects `is_nil(dense_indexed_hash)`
    # for paid users every tick: a multi-MB decrypt and parse every 15 min.
    test "an image-only note is stamped dense-complete", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      image = Base.encode64(:crypto.strong_rand_bytes(30_000))

      note =
        Engram.Fixtures.insert_note!(user, vault, %{
          path: "Only/Image.md",
          content: "![](data:image/png;base64," <> image <> ")"
        })

      # A never-indexed note has no points to purge, so Qdrant may go untouched.
      stub_qdrant_optional(bypass)

      assert :ok = perform_job(EmbedNote, %{note_id: note.id, user_id: user.id})

      updated = Engram.Fixtures.raw_note!(note.id)
      assert updated.embed_hash == updated.content_hash
      assert updated.dense_indexed_hash == updated.content_hash
    end

    # #1509 (a): a note that parses to zero chunks is stored as done (its
    # dense hash stamped), not inferred from a missing chunk row, so no sweep
    # re-queues it and later deletes in its vault do not re-open it.
    test "#1509: a zero-chunk note is not re-queued by reconcile or by deletes", %{
      bypass: bypass,
      user: user,
      vault: vault
    } do
      empty =
        Engram.Fixtures.insert_note!(user, vault, %{
          path: "Empty/Front.md",
          content: "---\ntags: [x]\n---\n"
        })

      gone = for i <- 1..3, do: "Gone/#{i}.md"
      for path <- gone, do: Engram.Fixtures.insert_note!(user, vault, %{path: path, content: "x"})

      stub_qdrant_optional(bypass)
      assert :ok = perform_job(EmbedNote, %{note_id: empty.id, user_id: user.id})
      assert Engram.Fixtures.raw_note!(empty.id).dense_indexed_hash == empty.content_hash

      Repo.delete_all(Oban.Job)

      # #1509 (b): N deletes for one user queue no per-delete cap backfill
      # (the cap and its O(notes x cap) sweep were removed with #2004).
      for path <- gone, do: assert(:deleted = Notes.delete_note_reporting(user, vault, path))
      refute_enqueued(worker: Engram.Workers.IndexCapMaintenance)

      assert :ok = perform_job(Engram.Workers.ReconcileEmbeddings, %{})
      refute_enqueued(worker: EmbedNote, args: %{"note_id" => empty.id})
      assert Engram.Fixtures.raw_note!(empty.id).dense_indexed_hash == empty.content_hash
    end
  end

  describe "perform/1 — crash-loop guard (prod worker OOM, 2026-10-03)" do
    # A note whose embed kills the node never returns, so the poison cooldown
    # above never fires, and the same note OOM-killed the worker for six hours.
    # EmbedNote stamps the note before embedding and clears the stamp when the
    # attempt returns. A stamp left by a node that is gone is one death,
    # charged to that note alone. The first death re-runs the note alone in
    # the `embed_isolated` queue; a death there quarantines it.
    alias Engram.Workers.EmbedNote.CrashGuard

    defp stamp!(note, attrs) do
      defaults = [
        embed_started_at: DateTime.utc_now(),
        embed_started_by: "engram@10.0.0.9/deadbeef",
        embed_started_hash: note.content_hash,
        embed_crashes: nil
      ]

      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all([set: Keyword.merge(defaults, attrs)], skip_tenant_check: true)
    end

    defp reload(note), do: Engram.Fixtures.raw_note!(note.id)
    defp args(note), do: %{note_id: note.id, user_id: note.user_id}

    defp ok_embedder,
      do:
        expect(Engram.MockEmbedder, :embed_texts, fn texts ->
          {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
        end)

    test "a success leaves no stamp and no crash count", %{bypass: bypass, note: note} do
      stamp!(note, embed_started_at: nil, embed_started_by: nil, embed_crashes: 1)
      stub_qdrant(bypass)
      ok_embedder()

      assert :ok = perform_job(EmbedNote, args(note), queue: :embed_isolated)

      updated = reload(note)
      assert is_nil(updated.embed_started_at)
      assert updated.embed_crashes in [nil, 0]
    end

    test "a graceful failure clears the stamp", %{bypass: bypass, note: note} do
      stub_qdrant_optional(bypass)
      expect(Engram.MockEmbedder, :embed_texts, fn _ -> {:error, {500, "boom"}} end)

      assert {:error, _} = perform_job(EmbedNote, args(note))
      assert is_nil(reload(note).embed_started_at)
    end

    test "a stamp from a node that is gone moves the note to the isolated queue", %{note: note} do
      stamp!(note, [])

      # No embedder expectation: embedding here fails the test.
      assert {:cancel, :isolated_after_node_death} = perform_job(EmbedNote, args(note))

      updated = reload(note)
      assert updated.embed_crashes == 1
      assert is_nil(updated.embed_started_at)
      assert_enqueued(worker: EmbedNote, queue: :embed_isolated, args: %{note_id: note.id})
    end

    test "a second death, in isolation, quarantines the note and cancels its other jobs",
         %{note: note} do
      stamp!(note, embed_crashes: 1)
      {:ok, other} = Oban.insert(EmbedNote.new(args(note), unique: false))

      assert {:cancel, :repeated_node_death} =
               perform_job(EmbedNote, args(note), queue: :embed_isolated)

      updated = reload(note)
      assert updated.embed_crashes == 2
      cooldown = DateTime.diff(updated.embed_retry_after, DateTime.utc_now())
      assert cooldown > 20_000, "quarantine was #{cooldown}s, expected >= 6h"
      assert Repo.reload!(other).state == "cancelled"
    end

    test "a quarantined note is not embedded until its cooldown passes", %{note: note} do
      stamp!(note,
        embed_started_at: nil,
        embed_started_by: nil,
        embed_crashes: 2
      )

      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all([set: [embed_retry_after: DateTime.add(DateTime.utc_now(), 3600)]],
        skip_tenant_check: true
      )

      assert {:cancel, :quarantined} = perform_job(EmbedNote, args(note), queue: :embed_isolated)
    end

    test "each later quarantine doubles the cooldown" do
      assert CrashGuard.cooldown_seconds(2) == 21_600
      assert CrashGuard.cooldown_seconds(3) == 43_200
      assert CrashGuard.cooldown_seconds(30) == 7 * 86_400
    end

    test "editing the note forgives its crashes", %{bypass: bypass, note: note} do
      stamp!(note, embed_started_hash: "an-older-content-hash", embed_crashes: 1)
      stub_qdrant(bypass)
      ok_embedder()

      assert :ok = perform_job(EmbedNote, args(note))
      assert reload(note).embed_crashes in [nil, 0]
    end

    test "a fresh stamp from this node is a run in progress, not a death", %{note: note} do
      stamp!(note, embed_started_by: CrashGuard.runner_id())

      assert {:snooze, _} = perform_job(EmbedNote, args(note))
      assert reload(note).embed_crashes in [nil, 0]
    end

    test "a stamp older than any attempt can live is a death even from this node", %{note: note} do
      stamp!(note,
        embed_started_by: CrashGuard.runner_id(),
        embed_started_at: DateTime.add(DateTime.utc_now(), -20 * 60)
      )

      assert {:cancel, :isolated_after_node_death} = perform_job(EmbedNote, args(note))
    end

    # #2449: an `:ok` that never reached the success transaction left the
    # stamp, so every later job for the note snoozed until it aged out (15 min).
    test "a pass superseded by a newer edit clears its stamp", %{bypass: bypass, note: note} do
      stub_qdrant(bypass)

      expect(Engram.MockEmbedder, :embed_texts, fn texts ->
        from(n in Note, where: n.id == ^note.id)
        |> Repo.update_all([set: [content_hash: "changed_during_embed"]],
          skip_tenant_check: true
        )

        {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
      end)

      assert :ok = perform_job(EmbedNote, args(note))

      updated = reload(note)
      assert is_nil(updated.embed_started_at)
      assert CrashGuard.check(updated, %Oban.Job{queue: "embed"}) == :run
    end

    test "a node killed mid-embed leaves its stamp for the dead-man", %{
      bypass: bypass,
      note: note
    } do
      stub_qdrant_optional(bypass)
      parent = self()

      {:ok, pid} =
        Task.start(fn ->
          stub(Engram.MockEmbedder, :embed_texts, fn _texts ->
            send(parent, :embedding)
            Process.sleep(:infinity)
          end)

          perform_job(EmbedNote, args(note))
        end)

      assert_receive :embedding, 5_000
      Process.exit(pid, :kill)

      updated = reload(note)
      assert updated.embed_started_at
      assert updated.embed_started_by == CrashGuard.runner_id()
    end

    # Only a killed node leaves the stamp. A raise, exit or throw returns
    # control here, so it releases it, but it is no success: the count stays.
    for kind <- [:raise, :exit, :throw] do
      test "an embedder that #{kind}s releases the stamp and keeps the crash count", %{
        bypass: bypass,
        note: note
      } do
        stamp!(note, embed_started_at: nil, embed_started_by: nil, embed_crashes: 1)
        stub_qdrant_optional(bypass)

        expect(Engram.MockEmbedder, :embed_texts, fn _texts ->
          case unquote(kind) do
            :raise -> raise "boom"
            :exit -> exit(:timeout)
            :throw -> throw(:boom)
          end
        end)

        crashed =
          try do
            perform_job(EmbedNote, args(note), queue: :embed_isolated)
          catch
            _kind, _reason -> :crashed
          end

        assert crashed == :crashed

        updated = reload(note)
        assert is_nil(updated.embed_started_at)
        assert updated.embed_crashes == 1
      end
    end

    # A failing release (DB down) must not replace the attempt's own result or
    # exception, so it logs and returns instead of raising.
    test "a release that fails logs and returns :error instead of raising" do
      broken = %Note{id: Ecto.UUID.generate(), user_id: "not-a-uuid"}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert CrashGuard.release(broken, DateTime.utc_now()) == :error
        end)

      assert log =~ "embed_crash_stamp_release_failed"
    end

    test "a snooze on a stamp minutes old logs the note; a fresh one does not", %{note: note} do
      stamp!(note, embed_started_by: CrashGuard.runner_id())

      refute ExUnit.CaptureLog.capture_log(fn ->
               assert {:snooze, 60} = perform_job(EmbedNote, args(note))
             end) =~ "embed_crash_guard_repeat_snooze"

      stamp!(note,
        embed_started_by: CrashGuard.runner_id(),
        embed_started_at: DateTime.add(DateTime.utc_now(), -3 * 60)
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:snooze, 60} = perform_job(EmbedNote, args(note))
        end)

      assert log =~ "embed_crash_guard_repeat_snooze"
    end

    # #2800: an account hard delete that commits while an embed job holds
    # the note it loaded. The stamp's UPDATE then matches no row; it used
    # to report success, and the job carried on to a path lookup whose
    # folders were gone ("location keyless chain broken" on every delete).
    test "stamping a note whose account was deleted reports it gone", %{note: note, user: user} do
      delete_account!(user)

      assert CrashGuard.stamp(note) == {:error, :note_deleted}
    end

    # #2800, the later window: the delete commits while Voyage embeds, so
    # PurgeUserVectors may already have run when this pass upserts. The pass
    # must discard and remove the points it wrote, or they stay behind for a
    # user who no longer exists until the daily OrphanSweep.
    test "an account deleted while the note embeds leaves none of its points", %{
      bypass: bypass,
      note: note,
      user: user
    } do
      parent = self()

      Bypass.expect(bypass, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:qdrant, conn.method, conn.request_path, body})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result": true}))
      end)

      Bypass.pass(bypass)

      expect(Engram.MockEmbedder, :embed_texts, fn texts ->
        delete_account!(user)
        {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:discard, :note_deleted} = perform_job(EmbedNote, args(note))
        end)

      refute log =~ "[error]"

      requests = qdrant_requests()

      {before_upsert, [{_, upsert} | after_upsert]} =
        Enum.split_while(requests, fn {method, _body} -> method != :upsert end)

      _ = before_upsert
      upserted = for %{"id" => id} <- upsert["points"], do: id
      assert upserted != []

      deleted_after = for {:delete, %{"points" => ids}} <- after_upsert, id <- ids, do: id
      assert upserted -- deleted_after == []
    end

    defp delete_account!(user) do
      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Repo.delete_all(from(v in Engram.Vaults.Vault, where: v.user_id == ^user.id))
          Repo.delete_all(from(u in User, where: u.id == ^user.id), skip_tenant_check: true)
        end)

      :ok
    end

    # Point upserts and deletes, in the order Qdrant received them.
    defp qdrant_requests do
      receive do
        {:qdrant, method, path, body} ->
          kind =
            cond do
              method == "PUT" and String.ends_with?(path, "/points") -> :upsert
              method == "POST" and String.ends_with?(path, "/points/delete") -> :delete
              true -> nil
            end

          if kind,
            do: [{kind, Jason.decode!(body)} | qdrant_requests()],
            else: qdrant_requests()
      after
        0 -> []
      end
    end

    test "a live-stamp snooze emits telemetry", %{note: note} do
      stamp!(note, embed_started_by: CrashGuard.runner_id())
      parent = self()
      id = {:crash_guard_snooze, make_ref()}

      :telemetry.attach(
        id,
        [:engram, :embed, :crash_guard_snooze],
        fn _e, m, meta, _ ->
          send(parent, {:snoozed, m, meta})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      assert {:snooze, 60} = perform_job(EmbedNote, args(note))
      assert_receive {:snoozed, %{count: 1}, %{reason: :live_stamp}}
    end
  end

  # Model per plan (`Engram.EmbedModels`): the owner's plan picks the doc model
  # Voyage is sent, and the stamp names the same one.
  describe "model per plan" do
    setup do
      prev =
        Map.new(
          [:billing_enabled, :embed_model],
          &{&1, Application.get_env(:engram, &1)}
        )

      Application.put_env(:engram, :billing_enabled, true)
      Application.put_env(:engram, :embed_model, "voyage-4-large")

      on_exit(fn ->
        for {k, v} <- prev,
            do:
              if(v == nil,
                do: Application.delete_env(:engram, k),
                else: Application.put_env(:engram, k, v)
              )
      end)
    end

    for {tier, model} <- [{nil, "voyage-4-lite"}, {"pro", "voyage-4-large"}] do
      test "a #{tier || "free"} owner's note embeds and stamps #{model}", %{
        bypass: bypass,
        user: user,
        note: note
      } do
        if unquote(tier),
          do: insert(:subscription, user: user, tier: unquote(tier), status: "active")

        me = self()

        Engram.MockEmbedder
        |> expect(:embed_texts, fn texts, opts ->
          send(me, {:model, opts[:model]})
          {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
        end)

        stub_qdrant(bypass)

        assert :ok = perform_job(EmbedNote, %{note_id: note.id})
        assert_received {:model, unquote(model)}
        assert Engram.Fixtures.raw_note!(note.id).embed_model == unquote(model)
      end
    end

    # Index once at `from_tier` (nil = Free), then flip the plan and force a
    # version rebuild of the unchanged note. Returns the chunk point ids
    # before and after, and how many texts the rebuild sent Voyage.
    defp replan_and_rebuild(ctx, from_tier, to_tier, rebuild? \\ true)

    defp replan_and_rebuild(
           %{bypass: bypass, user: user, note: note},
           from_tier,
           to_tier,
           rebuild?
         ) do
      if from_tier, do: insert(:subscription, user: user, tier: from_tier, status: "active")
      sent = :counters.new(1, [])

      Engram.MockEmbedder
      |> stub(:embed_texts, fn texts, _opts ->
        :counters.add(sent, 1, length(texts))
        {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
      end)

      stub_qdrant_optional(bypass)
      assert :ok = perform_job(EmbedNote, %{note_id: note.id})
      assert :counters.get(sent, 1) > 0
      before = point_ids(note)

      Repo.delete_all(from(s in Engram.Billing.Subscription, where: s.user_id == ^user.id),
        skip_tenant_check: true
      )

      if to_tier, do: insert(:subscription, user: user, tier: to_tier, status: "active")

      from(n in Note, where: n.id == ^note.id)
      |> Repo.update_all([set: [chunker_version: nil]], skip_tenant_check: true)

      :counters.put(sent, 1, 0)
      if rebuild?, do: assert(:ok = perform_job(EmbedNote, %{note_id: note.id}))
      {before, point_ids(note), :counters.get(sent, 1)}
    end

    defp point_ids(note) do
      from(c in Engram.Notes.ChunkPoint, where: c.note_id == ^note.id, select: c.point_id)
      |> Repo.all(skip_tenant_check: true)
      |> Enum.sort()
    end

    test "a downgraded note keeps its large vectors: the rebuild sends Voyage nothing", ctx do
      {before, after_ids, sent} = replan_and_rebuild(ctx, "pro", nil)

      assert sent == 0
      assert after_ids == before
      refute EmbedNote.version_stale?(Engram.Fixtures.raw_note!(ctx.note.id))
    end

    # `notes.embed_model` names the CHEAPEST model the note's vectors hold:
    # kept large vectors stamp large, so a later upgrade re-embeds nothing.
    test "a downgraded note that kept every large vector stays stamped large", ctx do
      {_before, _after, 0} = replan_and_rebuild(ctx, "pro", nil)
      note = Engram.Fixtures.raw_note!(ctx.note.id)
      assert note.embed_model == "voyage-4-large"
      refute EmbedNote.version_stale?(note, true)
    end

    test "a Free note whose vectors are lite stays stamped lite", ctx do
      {_before, _after, _sent} = replan_and_rebuild(ctx, nil, nil)
      assert Engram.Fixtures.raw_note!(ctx.note.id).embed_model == "voyage-4-lite"
    end

    test "a downgraded note's dry-run estimate costs 0 tokens", %{user: user, note: note} = ctx do
      _ = replan_and_rebuild(ctx, "pro", nil, false)
      user = Engram.Accounts.get_user_with_subscription!(user.id)

      {:ok, dec} =
        Crypto.maybe_decrypt_note_fields(Engram.Fixtures.raw_note!(note.id), user)

      assert {:ok, %{est_tokens: 0, reused_points: reused}} =
               Engram.Indexing.rebuild_estimate(dec, user)

      assert reused > 0
    end

    test "an upgraded note does not reuse its lite vectors", ctx do
      {before, after_ids, sent} = replan_and_rebuild(ctx, nil, "pro")

      assert sent > 0
      assert MapSet.disjoint?(MapSet.new(before), MapSet.new(after_ids))
    end
  end

  test "a rotation that starts after the check refuses the embed", ctx do
    %{note: note, user: user, bypass: bypass} = ctx
    parent = self()

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      send(parent, :paid)
      {:ok, Enum.map(texts, fn _ -> List.duplicate(0.1, 3) end)}
    end)

    stub_qdrant_optional(bypass)
    locked? = Engram.RotationRace.lock_after_check(user)

    assert {:snooze, 60} = perform_job(EmbedNote, %{note_id: note.id})
    assert locked?.()
    refute_received :paid

    row = Engram.Fixtures.raw_note!(note.id)
    assert row.embed_hash == nil
    assert row.embed_started_at == nil
  end
end
