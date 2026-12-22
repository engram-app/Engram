defmodule Engram.KeywordStore.Tantivy2xTest do
  @moduledoc """
  The kwsearch docs of notes cut at the 2x chunk sizes (chunker 6, `chunk_2x`)
  and of notes moving there from 1x. A bulk load covers a row it cannot tie
  to a chunk with the note's own text (`Engram.Indexing.keyword_docs/3`), and
  the next index pass that keeps such a row sends its doc again. For both:
  every word of the note is in some doc, no doc holds another section's text,
  and each doc is sent once.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Mox

  alias Engram.Crypto
  alias Engram.Indexing
  alias Engram.Indexing.ChunkRows
  alias Engram.KeywordStore.Tantivy
  alias Engram.KeywordStore.Tantivy.Bulk
  alias Engram.Notes
  alias Engram.Notes.ChunkPoint
  alias Engram.Parsers.Markdown
  alias Engram.Rebuild
  alias Engram.ServiceConfig
  alias Engram.Workers.EmbedNote

  setup :set_mox_global
  setup :verify_on_exit!

  @path "Plan.md"

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    ServiceConfig.put_override(:keyword_feed, true)
    Repo.query!("DELETE FROM rebuild_ledger")
    Engram.Cache.clear_local(:rebuild)
    on_exit(fn -> Engram.Cache.clear_local(:rebuild) end)

    # The vector store: holds what an upsert sends, and answers a point read
    # as the real one does. The rebuild pass copies the old vectors from it.
    {:ok, store} = Agent.start_link(fn -> %{} end)

    Bypass.stub(bypass, :any, :any, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 50_000_000)

      result =
        if String.ends_with?(conn.request_path, "/points"),
          do: points(conn.method, store, Jason.decode!(raw)),
          else: true

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{result: result, status: "ok", time: 0.001}))
    end)

    embed = fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end
    stub(Engram.MockEmbedder, :embed_texts, embed)
    stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts -> embed.(texts) end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    %{user: user, vault: insert(:vault, user: user), store: store}
  end

  defp points("PUT", store, %{"points" => points}) do
    Agent.update(store, &Enum.into(points, &1, fn p -> {p["id"], p["vector"]} end))
    %{operation_id: 1, status: "completed"}
  end

  defp points("POST", store, %{"ids" => ids} = body) do
    held = Agent.get(store, &Map.take(&1, ids))
    # Only the named vectors asked for; no caller here reads a payload.
    names = body["with_vector"] || []
    for {id, vector} <- held, do: %{id: id, vector: Map.take(vector, names)}
  end

  for shape <- [:split, :merged], flag <- [true, false] do
    test "a 2x note's unmatched rows are covered by their own section (#{shape}, chunk_2x now #{flag})",
         ctx do
      content = content(unquote(shape))
      chunk_2x!()
      note = put(ctx, content)
      index!(ctx, note)
      assert chunker(note) == 6
      broken = unmatch!(note)
      ServiceConfig.put_override(:chunk_2x, unquote(flag))

      docs = docs(ctx, note)
      # Cut at the note's own sizes: at 1x more rows than these match nothing.
      assert for(%{covered: true, id: id} <- docs, do: id) |> Enum.sort() == broken
      assert_own_words(ctx, note, docs, content)
    end
  end

  # An old note is one with a row whose checksum is missing: its kept rows may
  # hold covering text. Any other note's kept rows are right already, so the
  # move to 2x sends only the rows it cut anew.
  for shape <- [:split, :merged], old? <- [true, false] do
    @tag timeout: 300_000
    test "an edit takes a 1x note to 2x: each doc is sent once (#{shape}, old: #{old?})", ctx do
      content = content(unquote(shape))
      note = put(ctx, content)
      index!(ctx, note)
      assert chunker(note) == 5
      if unquote(old?), do: unmatch!(note)
      # What a bulk load put in kwsearch before the switch.
      assert_own_words(ctx, note, docs(ctx, note), content)
      held = terms(ctx, note)

      chunk_2x!()
      edited = content <> "\n\n## Last\n\n" <> words_of(990, 1..200)
      {now_held, sent} = edit!(ctx, note, edited, held)
      assert chunker(note) == 6

      now = docs(ctx, note)
      refute Enum.any?(now, & &1[:covered])
      assert_own_words(ctx, note, now, edited)
      ids = now |> Enum.map(& &1.id) |> Enum.sort()
      kept = Enum.filter(ids, &is_map_key(held, &1))
      assert kept != [], "HARNESS: the move kept no row"
      assert sent == if(unquote(old?), do: ids, else: ids -- kept)
      # kwsearch then holds each row's own text.
      assert now_held == terms(ctx, note)

      edited = edited <> " " <> words_of(991, 1..5)
      {held, sent} = edit!(ctx, note, edited, now_held)
      assert length(sent) in 1..3
      assert held == terms(ctx, note)

      # A budget halt drops the target to 5; the 2x note is not an old one.
      assert Rebuild.debit(2_000_000) == :halt
      edited = edited <> " " <> words_of(992, 1..5)
      {held, sent} = edit!(ctx, note, edited, held)
      assert chunker(note) == 6
      assert length(sent) in 1..3
      assert held == terms(ctx, note)
    end
  end

  # The rows keep their checksums, so only the bulk load's mark tells the pass
  # that a point it keeps holds covering text. A note without a stamp (a DEK
  # rotation, a forced rebuild) is read at the target sizes: its 1x pieces of
  # one section then match nothing, and the first gets the whole section.
  test "a covered 1x note with every checksum goes to 2x: no doc keeps covering text", ctx do
    kwsearch!()
    content = content(:split)
    note = put(ctx, content)
    index!(ctx, note)

    # Section 1 (words `qbx...`): whole at 2x, several pieces at 1x.
    pieces =
      for %{text: text} <- Markdown.parse(content, @path, chunker: 5), text =~ "qbx", do: text

    assert [piece, _ | _] = pieces

    chunk_2x!()

    Repo.update_all(
      from(n in Notes.Note, where: n.id == ^note.id),
      [set: [chunker_version: nil]],
      skip_tenant_check: true
    )

    held = load!(ctx, note)
    assert Enum.any?(rows(ctx, note), &(elem(&1, 3) == ChunkRows.covered_sum()))
    assert_own_words(ctx, note, docs(ctx, note), content)

    # The edit leaves the section with the text of its first piece, which that
    # piece's row still fits: the pass keeps the point.
    {from, size} = :binary.match(content, piece)
    rest = binary_part(content, from + size, byte_size(content) - from - size)
    [_cut, rest] = String.split(rest, "\n\n## ", parts: 2)
    edited = binary_part(content, 0, from + size) <> "\n\n## " <> rest

    {now_held, sent} = edit!(ctx, note, edited, held)
    now = docs(ctx, note)
    refute Enum.any?(now, & &1[:covered])
    assert_own_words(ctx, note, now, edited)
    kept = Enum.filter(now, &is_map_key(held, &1.id))
    assert Enum.any?(kept, &MapSet.equal?(doc_words(&1), words(piece))), "HARNESS: not kept"

    assert_sent_once(sent, now)
    assert now_held == terms(ctx, note)
  end

  # The pass writes every point anew, so every doc goes, old note or not.
  for old? <- [true, false] do
    test "the rebuild pass takes a 1x note to 2x: every doc is sent once (old: #{old?})", ctx do
      content = content(:split)
      note = put(ctx, content)
      index!(ctx, note)
      if unquote(old?), do: unmatch!(note)
      held = terms(ctx, note)

      chunk_2x!()
      old_points = Agent.get(ctx.store, &map_size/1)
      assert old_points == length(rows(ctx, note)), "HARNESS: the store misses old points"
      {held, sent} = fed(ctx, note, held, fn -> index!(ctx, note) end)
      assert chunker(note) == 6

      now = docs(ctx, note)
      refute Enum.any?(now, & &1[:covered])
      assert_own_words(ctx, note, now, content)
      assert_sent_once(sent, now)
      assert held == terms(ctx, note)

      assert {^held, []} = fed(ctx, note, held, fn -> index!(ctx, note) end)
    end
  end

  # The check above has to see both mistakes, in a real pass's own feed.
  for {mistake, off, sql} <- [
        {"twice", 1,
         "INSERT INTO keyword_feed (user_id, vault_id, note_id, point_id, stamp, op, terms) " <>
           "SELECT user_id, vault_id, note_id, point_id, stamp, op, terms FROM keyword_feed " <>
           "WHERE terms IS NOT NULL LIMIT 1"},
        {"not at all", -1,
         "DELETE FROM keyword_feed WHERE seq = " <>
           "(SELECT min(seq) FROM keyword_feed WHERE terms IS NOT NULL)"}
      ] do
    test "a doc sent #{mistake} fails the check", ctx do
      note = put(ctx, content(:split))
      index!(ctx, note)
      chunk_2x!()

      {_held, sent} =
        fed(ctx, note, %{}, fn ->
          index!(ctx, note)
          assert %{num_rows: 1} = Repo.query!(unquote(sql))
        end)

      docs = docs(ctx, note)
      assert length(sent) == length(docs) + unquote(off), "HARNESS: more than one mistake"
      assert_raise ExUnit.AssertionError, fn -> assert_sent_once(sent, docs) end
    end
  end

  # Sections of several sizes: some split in pieces that all carry the
  # section's offsets, some whole at 2x and split at 1x. A word names its
  # section, and holds no digit (the chunker reads those as data).
  defp content(:split) do
    Enum.map_join(1..12, "\n\n", fn s ->
      "## Part #{letters(s)}\n\n" <> words_of(s, 1..Enum.at([200, 450, 1_200], rem(s, 3)))
    end)
  end

  # More sections than a note may hold points: rows are merged groups.
  defp content(:merged) do
    Enum.map_join(1..300, "\n\n", fn s ->
      "## Part #{letters(s)}\n\n" <> words_of(s, 1..180)
    end)
  end

  defp words_of(section, range),
    do: Enum.map_join(range, " ", &"q#{letters(section)}x#{letters(&1)}")

  defp letters(n), do: for(<<d <- Integer.to_string(n)>>, into: "", do: <<d - ?0 + ?a>>)

  defp words(text), do: ~r/q[a-j]+x[a-j]+/ |> Regex.scan(text) |> List.flatten() |> MapSet.new()

  defp doc_words(doc), do: doc |> Map.get(:text, "") |> IO.iodata_to_binary() |> words()

  defp assert_own_words(ctx, note, docs, content) do
    spans =
      Map.new(rows(ctx, note), fn {_hmac, id, {_, from, to}, _sum} ->
        {to_string(id), {from, to}}
      end)

    assert docs |> Enum.map(& &1.id) |> Enum.sort() == spans |> Map.keys() |> Enum.sort()

    for %{id: id} = doc <- docs do
      {from, to} = spans[id]
      assert MapSet.subset?(doc_words(doc), words(binary_part(content, from, to - from)))
    end

    found = Enum.reduce(docs, MapSet.new(), &MapSet.union(doc_words(&1), &2))
    assert MapSet.difference(words(content), found) == MapSet.new()
  end

  # `sent`, from `fed/4`: every doc of the note, each exactly once.
  defp assert_sent_once(sent, docs),
    do: assert(sent == docs |> Enum.map(& &1.id) |> Enum.sort())

  defp chunk_2x! do
    ServiceConfig.put_override(:chunk_2x, true)
    :ok = Rebuild.set_budget(1_000_000)
    ServiceConfig.put_override(:index_rebuild, "on")
    assert elem(Rebuild.target_versions(), 0) == 6
  end

  defp put(ctx, content) do
    {:ok, note} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => @path, "content" => content},
        actor: "api"
      )

    note
  end

  # The real job, so the note carries its index stamps.
  defp index!(ctx, note),
    do: assert(:ok = perform_job(EmbedNote, %{note_id: note.id, user_id: ctx.user.id}))

  # The real bulk load: what kwsearch holds after it, terms by point.
  defp load!(ctx, note) do
    user = Repo.reload!(ctx.user, skip_tenant_check: true)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:ok, %{applied: 1}} = Bulk.push(user, [note.id])
    end)

    assert_received {:bulk, docs}
    docs
  end

  defp kwsearch! do
    kw = Bypass.open()
    test_pid = self()

    ServiceConfig.put_override(:kwsearch,
      url: "http://localhost:#{kw.port}",
      allow_http: true,
      token_keys: ["test-token-key-0123456789abcdef01234567"],
      timeout_ms: 5_000
    )

    Bypass.stub(kw, "POST", "/bulk", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 50_000_000)

      docs =
        for n <- Jason.decode!(raw)["notes"],
            d <- n["docs"],
            into: %{},
            do: {d["point"], Base.decode64!(d["terms_b64"])}

      send(test_pid, {:bulk, docs})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"applied": 1, "stale": 0, "tomb": 0, "malformed": 0}))
    end)
  end

  # Every other row as one nothing ties to a chunk: an unknown fingerprint and
  # no checksum. Returns their point ids.
  defp unmatch!(note) do
    odd =
      from(c in ChunkPoint, where: c.note_id == ^note.id and fragment("? % 2 = 1", c.position))

    ids = Repo.all(select(odd, [c], c.point_id), skip_tenant_check: true)
    assert length(ids) > 3, "HARNESS: too few rows"

    Repo.update_all(odd, [set: [context_hmac: "unknown", slice_sum: nil]],
      skip_tenant_check: true
    )

    ids |> Enum.map(&to_string/1) |> Enum.sort()
  end

  defp chunker(note), do: Engram.Fixtures.raw_note!(note.id).chunker_version

  defp rows(ctx, note), do: Indexing.stored_rows_by_note(ctx.user.id, [note.id])[note.id]

  # What a bulk load gives kwsearch now: the docs, and their terms by point.
  defp docs(ctx, note), do: ctx |> bulk(note) |> elem(0)

  defp terms(ctx, note) do
    {docs, key} = bulk(ctx, note)
    docs |> Tantivy.feed_terms(key) |> Map.new()
  end

  defp bulk(ctx, note) do
    user = Repo.reload!(ctx.user, skip_tenant_check: true)
    {:ok, note} = note.id |> Engram.Fixtures.raw_note!() |> Crypto.maybe_decrypt_note_fields(user)
    {:ok, docs, key} = Indexing.keyword_docs(note, user, rows(ctx, note))
    {Enum.map(docs, &%{&1 | id: to_string(&1.id)}), key}
  end

  defp edit!(ctx, note, content, held) do
    fed(ctx, note, held, fn ->
      _ = put(ctx, content)
      index!(ctx, note)
    end)
  end

  # `held` after the feed rows `fun` writes, and the point ids they carried
  # (one per row, so a doc sent twice is in the list twice).
  defp fed(ctx, note, held, fun) do
    Repo.query!("DELETE FROM keyword_feed")
    fun.()

    %{rows: rows} =
      Repo.query!(
        "SELECT point_id::text, terms FROM keyword_feed WHERE note_id = $1 AND terms IS NOT NULL",
        [Ecto.UUID.dump!(note.id)]
      )

    now = for {_hmac, id, _place, _sum} <- rows(ctx, note), do: to_string(id)

    {held |> Map.merge(Map.new(rows, &List.to_tuple/1)) |> Map.take(now),
     rows |> Enum.map(&hd/1) |> Enum.sort()}
  end
end
