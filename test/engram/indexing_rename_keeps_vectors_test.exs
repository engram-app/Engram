defmodule Engram.IndexingRenameKeepsVectorsTest do
  @moduledoc """
  #2655: a chunk's dense input is its title and heading breadcrumb plus its
  body. A title rename changes the breadcrumb of every chunk, and a heading
  rename that of every chunk under it, with no body changed. Neither may
  send Voyage a chunk whose body is unchanged: the chunk keeps its old
  point's dense vector (`Indexing.keep_dense/6`), and only its keyword
  vector and row follow the new inputs.

  Counted at the shared seams: every embed at `Engram.MockEmbedder`, every
  Qdrant request at an in-memory store behind Bypass, so a kept vector is
  checked against the one the old point held. The vector cache is emptied
  before each counted pass, so a miss there cannot hide behind it.
  """
  use Engram.DataCase, async: false

  import Ecto.Query
  import Engram.IndexingTestHelpers
  import Mox

  alias Engram.Crypto
  alias Engram.Indexing
  alias Engram.Notes
  alias Engram.Notes.{Chunk, ChunkPoint}

  setup :set_mox_global
  setup :verify_on_exit!

  # Over 512 B: the min512 merge leaves each section its own chunk.
  @pad String.duplicate("filler words here ", 30)

  setup do
    bypass = Bypass.open()
    Engram.ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

    {:ok, store} = Agent.start_link(fn -> %{} end)

    Bypass.stub(bypass, :any, :any, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
      body = if raw == "", do: %{}, else: Jason.decode!(raw)
      resp = handle(store, conn.method, conn.request_path, body)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(resp))
    end)

    parent = self()

    embed = fn texts ->
      send(parent, {:voyage, texts})
      {:ok, Enum.map(texts, &vector/1)}
    end

    stub(Engram.MockEmbedder, :embed_texts, embed)
    stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts -> embed.(texts) end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())

    %{user: user, vault: vault, store: store}
  end

  # The points Qdrant would hold: id -> dense vector (nil when sparse-only).
  defp handle(store, method, path, body) do
    Agent.get_and_update(store, fn s ->
      cond do
        method == "PUT" and String.ends_with?(path, "/points") ->
          s = Enum.into(body["points"], s, &{&1["id"], get_in(&1, ["vector", "dense"])})
          {%{"result" => %{"status" => "completed"}}, s}

        method == "POST" and String.ends_with?(path, "/points/delete") ->
          {%{"result" => %{"status" => "completed"}}, Map.drop(s, body["points"] || [])}

        method == "POST" and String.ends_with?(path, "/points") ->
          result =
            for id <- body["ids"],
                d = s[id],
                d != nil,
                do: %{"id" => id, "vector" => %{"dense" => d}}

          {%{"result" => result}, s}

        true ->
          {%{"result" => true}, s}
      end
    end)
  end

  # A distinct vector per text: a kept vector is told from a fresh one.
  defp vector(text) do
    h = :erlang.phash2(text, 1000) + 1
    [h / 1000, 0.5, 1 - h / 1000]
  end

  defp put(ctx, content) do
    {:ok, note} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "Notes/Iron.md", "content" => content},
        actor: "api"
      )

    note
  end

  defp fresh(note, ctx) do
    {:ok, note} =
      note.id
      |> Engram.Fixtures.raw_note!()
      |> Crypto.maybe_decrypt_note_fields(Repo.reload!(ctx.user, skip_tenant_check: true))

    note
  end

  defp index(note, ctx), do: Indexing.index_note(fresh(note, ctx), ctx.vault)

  # Indexes `content`, then returns the Voyage texts sent for it.
  defp index!(ctx, content) do
    clear_vector_cache()
    flush()
    note = put(ctx, content)
    assert {:ok, _count} = index(note, ctx)
    {note, flush()}
  end

  defp flush do
    receive do
      {:voyage, texts} -> texts ++ flush()
    after
      0 -> []
    end
  end

  defp rows(note) do
    Repo.all(from(c in Chunk, where: c.note_id == ^note.id, order_by: c.position),
      skip_tenant_check: true
    )
  end

  # Each dense row's vector, by position.
  defp dense(note, store) do
    pts = Agent.get(store, & &1)
    for r <- rows(note), r.dense_hmac, into: %{}, do: {r.position, pts[r.qdrant_point_id]}
  end

  defp note(title_line, beta_heading \\ "Beta") do
    """
    #{title_line}
    Intro #{@pad}

    ## Alpha

    Alpha #{@pad}

    ## #{beta_heading}

    Beta #{@pad}

    ### Under beta

    Deeper #{@pad}

    ## Gamma

    Gamma #{@pad}
    """
  end

  defp fm(title), do: "---\ntitle: #{title}\ntags: [iron]\n---"

  describe "a frontmatter title rename" do
    test "sends Voyage nothing and keeps every chunk's vector", ctx do
      {note, sent} = index!(ctx, note(fm("Iron panel")))
      assert length(sent) == 5, "fixture: five prose chunks (got #{length(sent)})"
      before = dense(note, ctx.store)
      old_ids = Enum.map(rows(note), & &1.qdrant_point_id)

      {renamed, sent} = index!(ctx, note(fm("Ferritin and iron results")))

      assert sent == [], "a title rename re-embedded: #{inspect(sent)}"
      assert dense(renamed, ctx.store) == before, "every chunk keeps its old vector"

      # The keyword side follows the new title: every chunk is a new point.
      new_ids = Enum.map(rows(renamed), & &1.qdrant_point_id)
      assert MapSet.disjoint?(MapSet.new(old_ids), MapSet.new(new_ids))
      assert Map.keys(Agent.get(ctx.store, & &1)) |> MapSet.new() == MapSet.new(new_ids)
    end

    test "writes each dense row's body key, on chunk_points too", ctx do
      {note, _sent} = index!(ctx, note(fm("Iron panel")))

      keyed = for r <- rows(note), r.dense_hmac, do: r.dense_hmac
      assert length(keyed) == 5
      assert Enum.all?(keyed, &(byte_size(&1) == 16))
      assert length(Enum.uniq(keyed)) == 5

      twins =
        Repo.all(from(p in ChunkPoint, where: p.note_id == ^note.id, select: p.dense_hmac),
          skip_tenant_check: true
        )

      assert Enum.sort(Enum.reject(twins, &is_nil/1)) == Enum.sort(keyed)
    end

    test "and back again still sends nothing", ctx do
      {_note, _} = index!(ctx, note(fm("Iron panel")))
      {_note, []} = index!(ctx, note(fm("Renamed")))
      {_note, sent} = index!(ctx, note(fm("Iron panel")))
      assert sent == []
    end
  end

  describe "sections with the same body" do
    # A weekly template: the same "### Notes" body under each day. Their
    # bodies match, their breadcrumbs (so their vectors) do not. A rename
    # must give each chunk back its OWN old vector, never a sibling's.
    defp week(title, names \\ ~w(Mon Tue Wed Thu Fri)) do
      days =
        for d <- names,
            do: "## #{d}\n\n#{d} plan #{@pad}\n\n### Notes\n\nSame notes #{@pad}\n"

      Enum.join([fm(title) | days], "\n")
    end

    test "a title rename keeps each chunk's own vector", ctx do
      {note, _} = index!(ctx, week("Week 1"))
      before = dense(note, ctx.store)
      assert map_size(before) == 10, "fixture: ten dense chunks"

      {renamed, sent} = index!(ctx, week("Week one"))

      assert sent == []
      assert dense(renamed, ctx.store) == before, "a vector moved to a sibling chunk"
    end

    test "a rename that also inserts a day never hands a chunk a sibling's vector", ctx do
      {note, _} = index!(ctx, week("Week 1", ~w(Mon Tue Thu Fri)))
      [_, mon, _, tue, _, thu, _, fri] = ordered(dense(note, ctx.store))
      assert length(Enum.uniq([mon, tue, thu, fri])) == 4

      {renamed, _sent} = index!(ctx, week("Week one"))
      [_, n_mon, _, n_tue, _, n_wed, _, n_thu, _, n_fri] = ordered(dense(renamed, ctx.store))

      assert n_mon == mon and n_tue == tue
      refute n_wed in [mon, tue, thu, fri], "Wed's notes took a sibling's vector"
      refute n_thu in [mon, tue, fri], "Thu's notes took a sibling's vector"
      refute n_fri in [mon, tue, thu], "Fri's notes took a sibling's vector"
    end

    test "a rename that also swaps two days keeps each its own vector", ctx do
      {note, _} = index!(ctx, week("Week 1"))
      [_, _, _, _, _, wed, _, thu, _, _] = ordered(dense(note, ctx.store))

      {renamed, _sent} = index!(ctx, week("Week one", ~w(Mon Tue Thu Wed Fri)))
      [_, _, _, _, _, n_thu, _, n_wed, _, _] = ordered(dense(renamed, ctx.store))

      assert n_thu == thu and n_wed == wed, "a swapped day took its sibling's vector"
    end

    defp ordered(by_position),
      do: by_position |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end

  describe "an H1 title rename" do
    test "re-embeds only the chunk holding the H1", ctx do
      {_note, _} = index!(ctx, note("# Iron panel"))
      {_note, sent} = index!(ctx, note("# Ferritin and iron results"))

      assert [text] = sent
      assert text =~ "Ferritin and iron results"
      assert text =~ "Intro"
    end
  end

  describe "a heading rename" do
    test "re-embeds only the chunk holding the heading", ctx do
      {note, _} = index!(ctx, note(fm("Iron panel")))
      before = dense(note, ctx.store)

      {renamed, sent} = index!(ctx, note(fm("Iron panel"), "Beta renamed"))

      assert [text] = sent, "only the renamed heading's own chunk: #{inspect(sent)}"
      assert text =~ "## Beta renamed\n\nBeta"

      # The section under it moved breadcrumb only: its vector is kept.
      after_ = dense(renamed, ctx.store)
      changed = for {pos, v} <- after_, before[pos] != v, do: pos
      assert length(changed) == 1
    end
  end

  describe "a note indexed before the body key existed" do
    setup ctx do
      {note, _} = index!(ctx, note(fm("Iron panel")))

      Repo.update_all(from(c in Chunk, where: c.note_id == ^note.id), [set: [dense_hmac: nil]],
        skip_tenant_check: true
      )

      %{note: note}
    end

    test "gets its keys from any pass, sending nothing", ctx do
      clear_vector_cache()
      assert {:ok, _} = index(ctx.note, ctx)
      assert flush() == []
      assert Enum.count(rows(ctx.note), & &1.dense_hmac) == 5

      {_note, sent} = index!(ctx, note(fm("Renamed")))
      assert sent == []
    end

    test "pays one re-embed for a rename before any pass", ctx do
      {_note, sent} = index!(ctx, note(fm("Renamed")))
      assert length(sent) == 5
      {_note, sent} = index!(ctx, note(fm("Renamed again")))
      assert sent == []
    end
  end

  describe "a kept vector whose point has none" do
    test "fails the attempt, forgets the key, and the retry embeds it", ctx do
      {note, _} = index!(ctx, note(fm("Iron panel")))
      Agent.update(ctx.store, fn s -> Map.new(s, fn {id, _} -> {id, nil} end) end)

      clear_vector_cache()
      renamed = put(ctx, note(fm("Renamed")))
      assert {:error, :kept_vector_missing} = index(renamed, ctx)
      assert flush() == []
      assert Enum.all?(rows(note), &is_nil(&1.dense_hmac))

      assert {:ok, _} = index(renamed, ctx)
      assert length(flush()) == 5
    end
  end
end
