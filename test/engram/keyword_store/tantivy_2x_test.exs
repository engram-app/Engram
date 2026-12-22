defmodule Engram.KeywordStore.Tantivy2xTest do
  @moduledoc """
  The kwsearch docs of notes cut at the 2x chunk sizes (chunker 6, `chunk_2x`)
  and of notes moving there from 1x. A bulk load covers a row it cannot tie
  to a chunk with the note's own text (`Engram.Indexing.keyword_docs/3`), and
  the next index pass sends a kept row again. For both, whatever the sizes:
  every word of the note is in some doc, no doc holds another section's text,
  and the re-send happens once per old note.
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query
  import Mox

  alias Engram.Crypto
  alias Engram.Indexing
  alias Engram.KeywordStore.Tantivy
  alias Engram.Notes
  alias Engram.Notes.ChunkPoint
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

    Bypass.stub(bypass, :any, :any, fn conn ->
      {:ok, _body, conn} = Plug.Conn.read_body(conn, length: 50_000_000)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true, "status": "ok"}))
    end)

    embed = fn texts -> {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)} end
    stub(Engram.MockEmbedder, :embed_texts, embed)
    stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts -> embed.(texts) end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    %{user: user, vault: insert(:vault, user: user), content: content()}
  end

  for flag <- [true, false] do
    test "a 2x note's unmatched rows are covered by their own section (chunk_2x now #{flag})",
         %{content: content} = ctx do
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

  test "an edit takes a 1x note to 2x: kept rows are sent again, once",
       %{content: content} = ctx do
    note = put(ctx, content)
    index!(ctx, note)
    assert chunker(note) == 5
    _ = unmatch!(note)
    # What a bulk load put in kwsearch before the switch.
    assert_own_words(ctx, note, docs(ctx, note), content)
    held = terms(ctx, note)

    chunk_2x!()
    edited = content <> "\n\n## Last\n\n" <> words_of(90, 1..200)
    {held, sent} = edit!(ctx, note, edited, held)
    assert chunker(note) == 6

    now = docs(ctx, note)
    refute Enum.any?(now, & &1[:covered])
    assert_own_words(ctx, note, now, edited)
    # Every row of the note once, and kwsearch then holds each row's own text.
    assert sent == length(now)
    assert held == terms(ctx, note)

    edited = edited <> " " <> words_of(91, 1..5)
    {held, sent} = edit!(ctx, note, edited, held)
    assert sent in 1..3
    assert held == terms(ctx, note)

    # A budget halt drops the target to 5; the 2x note is not an old one.
    assert Rebuild.debit(2_000_000) == :halt
    edited = edited <> " " <> words_of(92, 1..5)
    {held, sent} = edit!(ctx, note, edited, held)
    assert chunker(note) == 6
    assert sent in 1..3
    assert held == terms(ctx, note)
  end

  test "the rebuild pass takes a 1x note to 2x: every row is sent, once",
       %{content: content} = ctx do
    note = put(ctx, content)
    index!(ctx, note)
    _ = unmatch!(note)
    held = terms(ctx, note)

    chunk_2x!()
    {held, sent} = fed(ctx, note, held, fn -> index!(ctx, note) end)
    assert chunker(note) == 6

    now = docs(ctx, note)
    refute Enum.any?(now, & &1[:covered])
    assert_own_words(ctx, note, now, content)
    assert sent == length(now)
    assert held == terms(ctx, note)

    assert {^held, 0} = fed(ctx, note, held, fn -> index!(ctx, note) end)
  end

  # Sections of several sizes: some split in pieces that all carry the
  # section's offsets, some whole at 2x and split at 1x. A word names its
  # section, and holds no digit (the chunker reads those as data).
  defp content do
    Enum.map_join(1..12, "\n\n", fn s ->
      "## Part #{letters(s)}\n\n" <> words_of(s, 1..Enum.at([200, 450, 1_200], rem(s, 3)))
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

  # `held` after the feed rows `fun` writes, and how many docs they carried.
  defp fed(ctx, note, held, fun) do
    Repo.query!("DELETE FROM keyword_feed")
    fun.()

    %{rows: rows} =
      Repo.query!(
        "SELECT point_id::text, terms FROM keyword_feed WHERE note_id = $1 AND terms IS NOT NULL",
        [Ecto.UUID.dump!(note.id)]
      )

    now = for {_hmac, id, _place, _sum} <- rows(ctx, note), do: to_string(id)
    {held |> Map.merge(Map.new(rows, &List.to_tuple/1)) |> Map.take(now), length(rows)}
  end
end
