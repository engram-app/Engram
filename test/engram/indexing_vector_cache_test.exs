defmodule Engram.IndexingVectorCacheTest do
  @moduledoc """
  The vector cache in the embed path (chunker v5 Task 12.2): Voyage is paid
  once per text, across notes (F2), across a 429 and a retry on another node
  (H5), and across a crash between the embed and the commit (H9). Hits are
  never charged, and a note past one pass's embed budget finishes over
  several passes instead of going keyword-only.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.IndexingTestHelpers
  import Mox

  alias Engram.Indexing
  alias Engram.Indexing.RetainedVectors
  alias Engram.Notes
  alias Engram.UsageMeters

  setup :verify_on_exit!

  setup do
    bypass = Bypass.open()
    Engram.ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

    Bypass.stub(bypass, :any, :any, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true}))
    end)

    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    vault = insert(:vault, user: user)
    %{user: user, vault: vault}
  end

  # Sections over 512 B so min512 coalescing leaves each one its own chunk.
  defp body(n, tag \\ "") do
    for i <- 1..n, into: "" do
      "## Section #{i}\n\n#{tag}Paragraph #{i}. #{String.duplicate("words that fill it ", 45)}\n\n"
    end
  end

  defp put_note(user, vault, path, content) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content, "mtime" => 1.0},
        actor: "api"
      )

    {:ok, note} =
      note
      |> Engram.Fixtures.raw_note!()
      |> Engram.Crypto.maybe_decrypt_note_fields(Repo.reload!(user, skip_tenant_check: true))

    note
  end

  # Records every call's text count and bytes. `fail` decides per call
  # (1-based): `false` embeds, `true` is a 429, anything else is returned.
  defp stub_embedder(fail \\ fn _call -> false end) do
    test = self()
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      call = Agent.get_and_update(calls, &{&1 + 1, &1 + 1})

      case fail.(call) do
        false ->
          new = Enum.filter(texts, &(&1 =~ "NEWTAG"))
          bytes = &(&1 |> Enum.map(fn t -> byte_size(t) end) |> Enum.sum())
          send(test, {:embedded, length(texts), bytes.(texts), length(new), bytes.(new)})
          {:ok, Enum.map(texts, fn _ -> [0.5, 0.25, -0.125] end)}

        true ->
          {:error, {429, "rate limited"}}

        error ->
          error
      end
    end)
  end

  defp embedded, do: calls() |> Enum.map(&elem(&1, 0)) |> Enum.sum()

  # `{texts, bytes}` per successful embed call since the last drain.
  defp calls do
    receive do
      {:embedded, n, bytes, new_n, new_bytes} -> [{n, bytes, new_n, new_bytes} | calls()]
    after
      0 -> []
    end
  end

  defp tokens(calls),
    do: calls |> Enum.map(&elem(&1, 1)) |> Enum.sum() |> UsageMeters.estimate_tokens()

  # Tokens of the user's changed texts (marked NEWTAG) in these calls.
  defp new_tokens(calls),
    do: calls |> Enum.map(&elem(&1, 3)) |> Enum.sum() |> UsageMeters.estimate_tokens()

  defp embedded_texts(calls), do: calls |> Enum.map(&elem(&1, 0)) |> Enum.sum()

  defp new_texts(calls), do: calls |> Enum.map(&elem(&1, 2)) |> Enum.sum()

  defp big_body(n) do
    for i <- 1..n, into: "" do
      "## Long #{i}\n\nParagraph #{i}. #{String.duplicate("words that fill it ", 95)}\n\n"
    end
  end

  # Sections whose text no earlier version of the note had: the user's change.
  defp new_sections(n) do
    for i <- 1..n, into: "" do
      "## New #{i}\n\nNEWTAG fresh paragraph #{i}. #{String.duplicate("brand new words here ", 42)}\n\n"
    end
  end

  defp meter_opts(user) do
    test = self()

    [
      reserve_tokens: fn t ->
        send(test, {:reserved, t})
        # Unmetered, still recorded (the lifetime reservation is gone, #2101).
        _ = UsageMeters.add_embed_tokens(user.id, t)
        true
      end,
      release_tokens: fn t ->
        send(test, {:released, t})
        UsageMeters.release_embed_tokens(user.id, t)
      end
    ]
  end

  defp drained(tag) do
    receive do
      {^tag, t} -> t + drained(tag)
    after
      0 -> 0
    end
  end

  defp small_pass_budget do
    Application.put_env(:engram, :max_pass_embed_bytes, 3_000)
    on_exit(fn -> Application.delete_env(:engram, :max_pass_embed_bytes) end)
  end

  # Every chunk's fingerprint stays KNOWN (moved into `member_hmacs`) but no
  # row can be reused (no `context_hmac`), and the cache is empty: the next
  # pass re-embeds them all and `changed_tokens/2` counts none of them.
  # (`member_fps` holds 8-byte prefixes of the fingerprint, 16 hex chars.)
  defp known_but_unreusable(note) do
    Repo.query!(
      "UPDATE chunk_points SET member_fps = coalesce(member_fps, ''::bytea) || decode(left(context_hmac, 16), 'hex'), context_hmac = NULL WHERE note_id = $1",
      [Ecto.UUID.dump!(note.id)]
    )

    clear_vector_cache()
  end

  defp cache_rows,
    do: Repo.query!("SELECT count(*) FROM embedding_cache").rows |> hd() |> hd()

  test "F2: identical prose in another folder embeds nothing and is charged nothing", ctx do
    stub_embedder()
    content = body(3)

    a = put_note(ctx.user, ctx.vault, "Work/Plan.md", content)
    assert {:ok, _} = Indexing.index_note(a, ctx.vault)
    first = embedded()
    assert first > 0
    assert cache_rows() == first

    b = put_note(ctx.user, ctx.vault, "Home/Plan.md", content)
    test = self()

    reserve = fn tokens ->
      send(test, {:reserved, tokens})
      true
    end

    assert {:ok, _count, 0, true} =
             Indexing.index_note_with_usage(b, ctx.vault, nil, reserve_tokens: reserve)

    assert embedded() == 0
    refute_received {:reserved, _}
  end

  test "H5: a 429 on request 2 and a retry on another node pay each text once", ctx do
    stub_embedder(&(&1 == 2))
    note = put_note(ctx.user, ctx.vault, "Big.md", body(300))

    assert {:error, {429, _}} = Indexing.index_note(note, ctx.vault)
    paid_first = embedded()
    assert paid_first > 0, "request 1 should have been cached"

    # Another node: nothing retained in memory.
    RetainedVectors.forget({note.id, nil})
    assert {:ok, count} = Indexing.index_note(note, ctx.vault)

    assert paid_first + embedded() == count
    assert cache_rows() == count
  end

  test "H9: a crash after the embed and before the commit makes the retry free", ctx do
    stub_embedder()
    note = put_note(ctx.user, ctx.vault, "Crash.md", body(4))

    assert_raise RuntimeError, fn ->
      Indexing.index_note_with_usage(note, ctx.vault, nil,
        in_commit: fn _, _, _ -> raise "killed before commit" end
      )
    end

    paid = embedded()
    assert paid > 0

    RetainedVectors.forget({note.id, nil})
    assert {:ok, ^paid} = Indexing.index_note(note, ctx.vault)
    assert embedded() == 0
  end

  # #2532: the digests of every text (O(note) CPU) and the lookup ran inside
  # the planning transaction, which held a pooled connection past the 15 s
  # checkout limit on a 10 MB note in prod. The digests run right before the
  # lookup, so a lookup in a transaction of its own (nothing else in it)
  # means no transaction is open while they run.
  test "the cache lookup, and the digests before it, run outside the planning transaction",
       ctx do
    stub_embedder()
    # Past one lookup batch (1,000 keys) and uncapped (one point a chunk),
    # so the lookup takes 2 batches.
    note = put_note(ctx.user, ctx.vault, "Txn.md", body(1_100))

    {{:ok, _}, queries} =
      without_limits(fn ->
        Engram.QueryRecorder.record(fn -> Indexing.index_note(note, ctx.vault) end)
      end)

    lookups =
      queries
      |> Engram.QueryRecorder.transactions()
      |> Enum.filter(fn txn -> Enum.any?(txn, &(&1 =~ "FROM embedding_cache WHERE")) end)

    assert lookups != [], Engram.QueryRecorder.format(queries)

    for txn <- lookups,
        sql <- txn,
        do:
          assert(
            sql =~ ~r/embedding_cache|set_config/,
            "the cache lookup shares a transaction with #{inspect(sql)}"
          )

    # And one batch query per transaction: the hold is bounded, not O(note).
    assert length(lookups) == 2, Engram.QueryRecorder.format(queries)

    for txn <- lookups,
        do: assert(Enum.count(txn, &(&1 =~ "FROM embedding_cache WHERE")) == 1)
  end

  test "a note past one pass's embed budget finishes densely over several passes", ctx do
    stub_embedder()
    Application.put_env(:engram, :max_pass_embed_bytes, 3_000)
    on_exit(fn -> Application.delete_env(:engram, :max_pass_embed_bytes) end)
    note = put_note(ctx.user, ctx.vault, "Long.md", body(8))

    passes = index_passes(fn -> Indexing.index_note(note, ctx.vault) end)

    assert {:ok, count} = List.last(passes)
    assert length(passes) > 1
    assert embedded() == count
  end

  test "meter: a mid-note 429 keeps the paid batch charged; the retry charges the rest; total = sent, once",
       ctx do
    stub_embedder(&(&1 == 2))
    note = put_note(ctx.user, ctx.vault, "Meter.md", body(300))
    opts = meter_opts(ctx.user)
    # Uncapped, one point a chunk: a merged group is charged its members'
    # bytes, not what it sends, and this test is about what is sent.
    index = fn ->
      without_limits(fn -> Indexing.index_note_with_usage(note, ctx.vault, nil, opts) end)
    end

    assert {:error, {429, _}} = index.()
    first = calls()
    assert [_one_batch] = first
    reserved = drained(:reserved)
    released = drained(:released)
    assert reserved - released == tokens(first), "the cached batch must stay charged"
    assert UsageMeters.lifetime_embed_tokens(ctx.user.id) == tokens(first)

    RetainedVectors.forget({note.id, nil})
    assert {:ok, count, _bytes, true} = index.()
    retry = calls()
    assert drained(:reserved) == tokens(retry)
    assert drained(:released) == 0

    assert UsageMeters.lifetime_embed_tokens(ctx.user.id) == tokens(first) + tokens(retry)
    assert (first ++ retry) |> Enum.map(&elem(&1, 0)) |> Enum.sum() == count
  end

  test "a changed chunk that is a cache hit is never charged", ctx do
    stub_embedder()
    s3 = "## Fresh\n\nBrand new prose. #{String.duplicate("never seen before here ", 40)}\n\n"

    a = put_note(ctx.user, ctx.vault, "Work/Plan.md", body(2))
    assert {:ok, _} = Indexing.index_note(a, ctx.vault)
    # Its two chunks stay KNOWN but must re-embed and miss the cache: our
    # maintenance, not the user's change.
    known_but_unreusable(a)
    # The one changed chunk is already cached, through another note.
    c = put_note(ctx.user, ctx.vault, "Home/Plan.md", s3)
    assert {:ok, _} = Indexing.index_note(c, ctx.vault)
    _ = calls()

    a = put_note(ctx.user, ctx.vault, "Work/Plan.md", body(2) <> s3)

    assert {:ok, _, _, true} =
             Indexing.index_note_with_usage(a, ctx.vault, nil, meter_opts(ctx.user))

    assert [{2, _, _, _}] = calls(), "only the two maintenance misses go to Voyage"
    refute_received {:reserved, _}
  end

  test "EmbedNote: the keyword-only fallback snoozes on :embed_continues, burning no attempt",
       ctx do
    small_pass_budget()
    stub_embedder()
    note = put_note(ctx.user, ctx.vault, "TooLong.md", body(8))

    # Fully indexed, then every chunk known-but-pointless and uncached, so a
    # refused reservation (charge 0) still runs dense and runs past the budget.
    passes =
      Stream.repeatedly(fn -> Indexing.index_note(note, ctx.vault) end)
      |> Enum.find(&match?({:ok, _}, &1))

    assert {:ok, _} = passes
    known_but_unreusable(note)
    stub_embedder(&(&1 == 1 && {:error, {:permanent, :input_too_long}}))

    assert {:snooze, 1} =
             perform_job(Engram.Workers.EmbedNote, %{note_id: note.id, user_id: ctx.user.id})
  end

  describe "the user pays for changed text actually sent, once" do
    # No per-note merging (cap far above these notes), so every sent text is
    # one chunk and its changed bytes are exactly its bytes: the oracle below
    # can then read the charge straight off what the embedder received.
    setup ctx do
      insert(:user_limit_override,
        user: ctx.user,
        key: "note_points_cap",
        value: %{"v" => 10_000}
      )

      :ok
    end

    test "a mid-note 429 after a maintenance-only batch, then the retry", ctx do
      stub_embedder()
      # Long sections, so the unchanged text overflows request 1's 118 KB.
      a = put_note(ctx.user, ctx.vault, "Work/Big.md", big_body(64))
      assert {:ok, _} = Indexing.index_note(a, ctx.vault)
      known_but_unreusable(a)
      _ = calls()

      stub_embedder(&(&1 == 2))
      a = put_note(ctx.user, ctx.vault, "Work/Big.md", big_body(64) <> new_sections(40))
      opts = meter_opts(ctx.user)

      assert {:error, {429, _}} = Indexing.index_note_with_usage(a, ctx.vault, nil, opts)
      first = calls()
      assert [{_, _, 0, 0}] = first, "request 1 should carry maintenance only"
      assert UsageMeters.lifetime_embed_tokens(ctx.user.id) == 0

      RetainedVectors.forget({a.id, nil})
      assert {:ok, count, _, true} = Indexing.index_note_with_usage(a, ctx.vault, nil, opts)
      retry = calls()

      # Every chunk reached Voyage exactly once across the two passes (request 1
      # is all hits on the retry), and the change rode the later requests.
      assert embedded_texts(first ++ retry) == count
      assert new_texts(retry) > 0

      assert UsageMeters.lifetime_embed_tokens(ctx.user.id) ==
               new_tokens(first) + new_tokens(retry)
    end

    test "a pass byte budget split across passes charges each changed text when sent", ctx do
      small_pass_budget()
      stub_embedder()
      a = put_note(ctx.user, ctx.vault, "Work/Split.md", body(4))
      assert {:ok, _} = until_done(fn -> Indexing.index_note(a, ctx.vault) end)
      known_but_unreusable(a)
      _ = calls()

      a = put_note(ctx.user, ctx.vault, "Work/Split.md", body(4) <> new_sections(2))
      opts = meter_opts(ctx.user)

      passes =
        index_passes(fn -> {Indexing.index_note_with_usage(a, ctx.vault, nil, opts), calls()} end)

      assert {{:ok, _, _, true}, _} = List.last(passes)
      per_pass = Enum.map(passes, &elem(&1, 1))

      assert length(per_pass) > 1
      assert [first | _] = per_pass
      assert new_texts(first) == 0, "pass 1 sends maintenance only, deferring the change"
      assert per_pass |> Enum.map(&new_texts/1) |> Enum.sum() == 2

      assert UsageMeters.lifetime_embed_tokens(ctx.user.id) ==
               per_pass |> Enum.map(&new_tokens/1) |> Enum.sum()
    end

    test "a maintenance-only pass never charges the user", ctx do
      stub_embedder()
      a = put_note(ctx.user, ctx.vault, "Work/Same.md", body(3))
      assert {:ok, _} = Indexing.index_note(a, ctx.vault)
      known_but_unreusable(a)
      _ = calls()

      assert {:ok, _, _, true} =
               Indexing.index_note_with_usage(a, ctx.vault, nil, meter_opts(ctx.user))

      assert embedded() > 0
      refute_received {:reserved, _}
      assert UsageMeters.lifetime_embed_tokens(ctx.user.id) == 0
    end
  end

  # Per plan, a Free pass looks each text up under its own model (lite) and
  # under voyage-4-large: two digests a text, one normalization.
  describe "a pass with a higher-tier reuse model" do
    setup do
      prev = Map.new([:billing_enabled, :embed_model], &{&1, Application.get_env(:engram, &1)})

      on_exit(fn ->
        for {k, v} <- prev do
          if v == nil,
            do: Application.delete_env(:engram, k),
            else: Application.put_env(:engram, k, v)
        end
      end)

      Application.put_env(:engram, :billing_enabled, true)
      Application.put_env(:engram, :embed_model, "voyage-4-large")
      test = self()

      stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts ->
        send(test, {:embedded, length(texts), 0, 0, 0})
        {:ok, Enum.map(texts, fn _ -> [0.5, 0.25, -0.125] end)}
      end)

      :ok
    end

    test "reads each text once for both models: one digest call, each text's bytes once", ctx do
      assert Engram.EmbedModels.reuse_models(ctx.user, "voyage-4-lite") == ["voyage-4-large"]
      note = put_note(ctx.user, ctx.vault, "Plan.md", body(4))
      ref = Engram.NativeScheduled.attach_nif_events()

      assert {:ok, _, _, true} =
               Indexing.index_note_with_usage(note, ctx.vault, ctx.user,
                 doc_model: "voyage-4-lite"
               )

      assert embedded() == 4

      digested =
        Stream.repeatedly(fn ->
          receive do
            {[:engram, :nif, :call, :stop], ^ref, m, %{nif: :cache_digests}} -> m.input_bytes
            {[:engram, :nif, :call, :stop], ^ref, _, _} -> 0
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(& &1)
        |> Enum.reject(&(&1 == 0))

      # Four dense texts of over 512 B each, read once in one call (not
      # once per model).
      assert [bytes] = digested
      assert bytes > 4 * 512 and bytes < 2 * 4 * 1_100
    end
  end
end
