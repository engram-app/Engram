defmodule Engram.SearchNoteFilterTest do
  @moduledoc """
  The note-id reader (immutable chunk index, Engram#2263). A filtered search
  resolves its filters in Postgres (`:note_filter`, the resolver seam, stubbed
  here). With the collection's `n` index, Qdrant gets the tenant plus the note
  ids on `n`, or `is_empty(n)` for a point not yet backfilled; every hit is
  then checked against the resolved ids in Postgres, so such a point is
  findable and never wrong. Without the index ("switch off" below), Qdrant
  gets the tenant alone, oversampled, and the hits are post-filtered
  (`within:`). No payload condition is ever sent (R3a).
  """
  use Engram.DataCase, async: false

  import Engram.FieldCatalogHelpers, only: [write_indexed!: 4]
  import Engram.Fixtures, only: [insert_chunk!: 4, insert_note!: 3]
  import Mox

  alias Engram.Search
  alias Engram.ServiceConfig
  alias Engram.Vector.FilterId
  alias Engram.Vector.Qdrant

  setup :verify_on_exit!

  defmodule StubFilter do
    @moduledoc false
    # The resolver contract: `{:ok, {:ids, _} | {:exclude, _} | :too_wide}`,
    # and `within:` answers `{:ok, {:ids, subset}}`. Answers come from the
    # calling (test) process; every call is reported back to it.
    # Search hands over its whole opts; like the resolver, only filter keys count.
    @keys ~w(folder tags type fields created_after created_before updated_after updated_before)a
    def any?(opts), do: Enum.any?(opts, fn {k, v} -> k in @keys and v not in [nil, [], ""] end)

    # With `sample:`, `:too_wide` carries its `{matched, sampled}` sample:
    # `Process.get(:count)`, by default half matching (a 4x oversample). The
    # answer funs and the reported opts see the opts without `:sample`.
    def resolve(_user, vault, filter, opts) do
      {sample, opts} = Keyword.pop(opts, :sample)
      send(self(), {:resolve, vault, filter, opts})

      case Process.get(:resolve).(opts) do
        {:ok, :too_wide} when sample != nil -> {:ok, {:too_wide, Process.get(:count, {1, 2})}}
        out -> out
      end
    end
  end

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")
    ServiceConfig.put_override(:note_filter, StubFilter)

    # Switch on by default: the collection holds the `n` index (cached per node).
    Engram.Cache.clear_local(:note_id_filter)
    on_exit(fn -> Engram.Cache.clear_local(:note_id_filter) end)
    {:ok, schema} = Agent.start_link(fn -> %{"n" => %{"data_type" => "uuid"}} end)

    Bypass.stub(bypass, "GET", "/collections/engram_notes", fn conn ->
      info = %{"status" => "green", "payload_schema" => Agent.get(schema, & &1)}

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{result: info, status: "ok"}))
    end)

    {:ok, user} = insert(:user) |> Engram.Crypto.ensure_user_dek()
    vault = insert(:vault, user: user)
    %{bypass: bypass, user: user, vault: vault, schema: schema}
  end

  # Switch off: the collection has no `n` index.
  defp switch_off(schema), do: Agent.update(schema, &Map.delete(&1, "n"))

  # The one note-scope clause beside the tenant.
  defp scope_clause(filter, user, vault) do
    tenant = Jason.decode!(Jason.encode!(Qdrant.build_tenant_filter(tenant(user, vault)).must))
    [clause] = filter["must"] -- tenant
    clause
  end

  defp n_ids(blocks), do: Enum.flat_map(blocks, & &1["match"]["any"])

  defp answer(fun), do: Process.put(:resolve, fun)

  defp embed(times \\ 1),
    do: expect(Engram.MockEmbedder, :embed_texts, times, fn _, _ -> {:ok, [[0.1, 0.1, 0.1]]} end)

  # Captures each query body and answers `points`.
  defp expect_query(bypass, points) do
    test_pid = self()

    Bypass.expect(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:query, Jason.decode!(body)})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{result: %{points: points}}))
    end)
  end

  defp tenant_keys(must), do: must |> inspect() |> then(&{&1 =~ ~s("u"), &1 =~ ~s("v")})

  defp note_with_point(user, vault, path) do
    note = insert_note!(user, vault, %{path: path})
    point = Ecto.UUID.generate()
    insert_chunk!(user, note, point, text: "ferritin in #{path}")
    {note, point}
  end

  test "{:ids, ids}: n any or no n at the page size, then hits outside the ids are dropped",
       %{bypass: bypass, user: user, vault: vault} do
    ledger_done()
    {keep, kept_point} = note_with_point(user, vault, "Health/keep.md")
    # A point not yet backfilled (no `n`) passes `is_empty(n)`; its note does
    # not match, so Postgres drops it.
    {_drop, unbackfilled_point} = note_with_point(user, vault, "Other/drop.md")
    answer(fn [] -> {:ok, {:ids, [keep.id]}} end)
    embed()

    expect_query(bypass, [
      %{"id" => unbackfilled_point, "score" => 0.9},
      %{"id" => kept_point, "score" => 0.8}
    ])

    assert {:ok, [hit]} =
             Search.search(user, vault, "q", folder: "Health", mode: :vector, diversity: 0.0)

    assert hit.source_path == "Health/keep.md"

    assert_received {:resolve, ^vault, filter_opts, []}
    assert filter_opts[:folder] == "Health"
    refute_received {:resolve, _, _, _}
    assert_received {:query, %{"filter" => filter, "limit" => 5}}
    assert tenant_keys(filter["must"]) == {true, true}

    assert %{"should" => [block, %{"is_empty" => %{"key" => "n"}}]} =
             scope_clause(filter, user, vault)

    assert n_ids([block]) == [FilterId.uuid(keep.id)]
    refute inspect(filter) =~ ~s("f")
  end

  test "{:ids, []}: no note matches, so no embed and no Qdrant request",
       %{user: user, vault: vault} do
    answer(fn [] -> {:ok, {:ids, []}} end)
    assert {:ok, []} = Search.search(user, vault, "q", tags: ["none"], mode: :vector)
  end

  test "{:exclude, ids}: n outside the ids, then hits of an excluded note are dropped",
       %{bypass: bypass, user: user, vault: vault} do
    {_kept, kept_point} = note_with_point(user, vault, "a.md")
    {excluded, excluded_point} = note_with_point(user, vault, "b.md")
    answer(fn [] -> {:ok, {:exclude, [excluded.id]}} end)
    embed()

    expect_query(bypass, [
      %{"id" => excluded_point, "score" => 0.9},
      %{"id" => kept_point, "score" => 0.8}
    ])

    assert {:ok, [hit]} =
             Search.search(user, vault, "q", type: "note", mode: :vector, diversity: 0.0)

    assert hit.source_path == "a.md"

    assert_received {:query, %{"filter" => filter}}
    refute Map.has_key?(filter, "must_not")
    assert %{"must_not" => blocks} = scope_clause(filter, user, vault)
    assert n_ids(blocks) == [FilterId.uuid(excluded.id)]
  end

  test ":too_wide: u + v only at 4x the fetch, then the within: post-filter",
       %{bypass: bypass, user: user, vault: vault} do
    {keep, kept_point} = note_with_point(user, vault, "Health/keep.md")
    {drop, dropped_point} = note_with_point(user, vault, "Health/drop.md")

    answer(fn
      [] -> {:ok, :too_wide}
      [within: _] -> {:ok, {:ids, [keep.id]}}
    end)

    embed()

    expect_query(bypass, [
      %{"id" => dropped_point, "score" => 0.9},
      %{"id" => kept_point, "score" => 0.8}
    ])

    # diversity 0: the fetch is the page (5), so 4x is 20.
    assert {:ok, [hit]} =
             Search.search(user, vault, "q", folder: "Health", mode: :vector, diversity: 0.0)

    assert hit.source_path == "Health/keep.md"

    assert_received {:query, %{"filter" => filter, "limit" => limit}}
    assert limit == 5 * 4
    assert filter == Jason.decode!(Jason.encode!(Qdrant.build_tenant_filter(tenant(user, vault))))

    assert_received {:resolve, _, _, []}
    assert_received {:resolve, _, _, [within: within]}
    assert Enum.sort(within) == Enum.sort([keep.id, drop.id])
  end

  describe ":too_wide round cap (bounded per-search cost)" do
    setup %{bypass: bypass, user: user, vault: vault} do
      drop = insert_note!(user, vault, %{path: "Other/drop.md"})

      drop_points =
        for pos <- 0..15 do
          point = Ecto.UUID.generate()
          insert_chunk!(user, drop, point, text: "ferritin #{pos}", position: pos)
          %{"id" => point, "score" => 0.9 - pos / 100}
        end

      {keep, keep_point} = note_with_point(user, vault, "Health/keep.md")

      answer(fn
        [] -> {:ok, :too_wide}
        [within: ids] -> {:ok, {:ids, Enum.filter(ids, &(&1 == keep.id))}}
      end)

      test_pid = self()
      ref = make_ref()
      event = [:engram, :search, :post_filter]

      :telemetry.attach_many(
        {__MODULE__, ref},
        [event, [:engram, :search, :hits]],
        fn
          ^event, m, meta, _ -> send(test_pid, {:post_filter, m, meta})
          [:engram, :search, :hits], m, _, _ -> send(test_pid, {:hits, m.count})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      # Answers each query with its first `limit` points of `pool.(limit)`.
      respond = fn pool ->
        Bypass.expect(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          %{"limit" => limit} = Jason.decode!(body)
          send(test_pid, {:limit, limit})

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{result: %{points: Enum.take(pool.(limit), limit)}})
          )
        end)
      end

      keep_hit = %{"id" => keep_point, "score" => 0.1}
      %{drop_points: drop_points, keep_hit: keep_hit, respond: respond}
    end

    test "short at 4x widens ONCE to 16x and embeds once",
         %{user: user, vault: vault, drop_points: drops, keep_hit: keep_hit, respond: respond} do
      phase_ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :search, :phase]])
      on_exit(fn -> :telemetry.detach(phase_ref) end)
      embed(1)
      # The 4x page is all non-matching; the 16x page reaches the match.
      respond.(fn _limit -> Enum.take(drops, 4) ++ [keep_hit] ++ Enum.drop(drops, 4) end)

      assert {:ok, [hit]} =
               Search.search(user, vault, "q",
                 folder: "H",
                 mode: :vector,
                 diversity: 0.0,
                 limit: 1
               )

      assert hit.source_path == "Health/keep.md"
      assert_received {:limit, 4}
      assert_received {:limit, 16}
      refute_received {:limit, _}
      assert_received {:post_filter, %{count: 1}, %{rounds: 2, short: false}}
      # Postgres loads (and decrypts) only the one survivor, once, over both
      # rounds: the hit counters see one read of one hit.
      assert_received {:hits, 1}
      refute_received {:hits, _}

      # Each round times its read and its post-filter apart; the one
      # survivor is then read, decrypted, reranked and built once.
      assert phases(phase_ref) ==
               [:retrieve, :post_filter, :retrieve, :post_filter] ++
                 [:note_fetch, :decrypt, :rerank, :build]
    end

    test "still short at 16x: stops after two rounds and counts a short page",
         %{user: user, vault: vault, drop_points: drops, respond: respond} do
      embed(1)
      respond.(fn _limit -> drops end)

      assert {:ok, []} =
               Search.search(user, vault, "q",
                 folder: "H",
                 mode: :vector,
                 diversity: 0.0,
                 limit: 1
               )

      assert_received {:limit, 4}
      assert_received {:limit, 16}
      refute_received {:limit, _}
      assert_received {:post_filter, %{count: 1}, %{rounds: 2, short: true}}
    end

    test "a page under the Qdrant limit is the whole tenant: no widen",
         %{user: user, vault: vault, drop_points: drops, respond: respond} do
      embed(1)
      respond.(fn _limit -> Enum.take(drops, 3) end)

      assert {:ok, []} =
               Search.search(user, vault, "q",
                 folder: "H",
                 mode: :vector,
                 diversity: 0.0,
                 limit: 1
               )

      assert_received {:limit, 4}
      refute_received {:limit, _}
      assert_received {:post_filter, %{count: 1}, %{rounds: 1, short: false}}
    end
  end

  # The first round is sized by the matching fraction: 20% of the vault
  # matches, so a 5-hit page fetches 2 / 0.2 = 10x (50 points) and finds
  # all 5 in one round, where a fixed 4x (20 points) came back short.
  test ":too_wide sizes the oversample by the matching fraction: full top-k in one round",
       %{bypass: bypass, user: user, vault: vault} do
    drop = insert_note!(user, vault, %{path: "Other/drop.md"})
    keeps = for i <- 1..5, do: note_with_point(user, vault, "Health/keep#{i}.md")
    keep_ids = Enum.map(keeps, fn {note, _} -> note.id end)

    # Every 5th point matches: 4 drops, then a keep.
    pool =
      for {{_note, keep_point}, i} <- Enum.with_index(keeps), reduce: [] do
        acc ->
          drops =
            for d <- 0..3 do
              point = Ecto.UUID.generate()
              insert_chunk!(user, drop, point, text: "ferritin", position: i * 4 + d)
              point
            end

          acc ++ drops ++ [keep_point]
      end

    points =
      pool
      |> Enum.with_index()
      |> Enum.map(fn {id, i} -> %{"id" => id, "score" => 1 - i / 100} end)

    test_pid = self()

    Bypass.expect(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"limit" => limit} = Jason.decode!(body)
      send(test_pid, {:limit, limit})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{result: %{points: Enum.take(points, limit)}}))
    end)

    Process.put(:count, {2_000, 10_000})

    answer(fn
      [] -> {:ok, :too_wide}
      [within: ids] -> {:ok, {:ids, Enum.filter(ids, &(&1 in keep_ids))}}
    end)

    embed()

    assert {:ok, hits} =
             Search.search(user, vault, "q", folder: "Health", mode: :vector, diversity: 0.0)

    assert hits |> Enum.map(& &1.source_path) |> Enum.sort() ==
             Enum.map(1..5, &"Health/keep#{&1}.md")

    assert_received {:limit, 50}
    refute_received {:limit, _}
  end

  test ":too_wide oversample: a tiny or zero fraction is 16x, never more",
       %{bypass: bypass, user: user, vault: vault} do
    for count <- [{1, 2_048}, {0, 2_048}] do
      Process.put(:count, count)

      answer(fn
        [] -> {:ok, :too_wide}
        [within: _] -> {:ok, {:ids, []}}
      end)

      embed()
      expect_query(bypass, [])

      assert {:ok, []} =
               Search.search(user, vault, "q", folder: "Health", mode: :vector, diversity: 0.0)

      assert_received {:query, %{"limit" => 80}}
      refute_received {:query, _}
    end
  end

  test ":too_wide counts a point with no chunk row as a dropped hit, once",
       %{bypass: bypass, user: user, vault: vault} do
    {keep, point} = note_with_point(user, vault, "Health/keep.md")
    test_pid = self()
    ref = make_ref()
    event = [:engram, :search, :hit_dropped]

    :telemetry.attach(
      {__MODULE__, ref},
      event,
      fn ^event, m, meta, _ -> send(test_pid, {:dropped, m.count, meta.reason}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

    answer(fn
      [] -> {:ok, :too_wide}
      [within: _] -> {:ok, {:ids, [keep.id]}}
    end)

    embed()
    # A short page (2 < 20): no widen, so one round.
    expect_query(bypass, [
      %{"id" => Ecto.UUID.generate(), "score" => 0.9},
      %{"id" => point, "score" => 0.8}
    ])

    assert {:ok, [_hit]} =
             Search.search(user, vault, "q", folder: "Health", mode: :vector, diversity: 0.0)

    assert_received {:dropped, 1, :no_chunk_row}
    refute_received {:dropped, _, _}
  end

  test ":too_wide counts a rowless point once when the search widens to a second round",
       %{bypass: bypass, user: user, vault: vault} do
    {keep, keep_point} = note_with_point(user, vault, "Health/keep.md")
    drop = insert_note!(user, vault, %{path: "Other/drop.md"})

    drops =
      for pos <- 0..13 do
        point = Ecto.UUID.generate()
        insert_chunk!(user, drop, point, text: "ferritin #{pos}", position: pos)
        point
      end

    rowless = Ecto.UUID.generate()
    pool = Enum.with_index([rowless | drops] ++ [keep_point])
    points = Enum.map(pool, fn {id, i} -> %{"id" => id, "score" => 1 - i / 100} end)
    test_pid = self()
    ref = make_ref()
    event = [:engram, :search, :hit_dropped]

    :telemetry.attach(
      {__MODULE__, ref},
      event,
      fn ^event, m, meta, _ -> send(test_pid, {:dropped, m.count, meta.reason}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

    # Round 1 (4 points) holds the rowless point and no match; round 2 (16)
    # holds it again and the match.
    Bypass.expect(bypass, "POST", "/collections/engram_notes/points/query", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"limit" => limit} = Jason.decode!(body)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{result: %{points: Enum.take(points, limit)}}))
    end)

    answer(fn
      [] -> {:ok, :too_wide}
      [within: ids] -> {:ok, {:ids, Enum.filter(ids, &(&1 == keep.id))}}
    end)

    embed()

    assert {:ok, [hit]} =
             Search.search(user, vault, "q", folder: "H", mode: :vector, diversity: 0.0, limit: 1)

    assert hit.source_path == "Health/keep.md"
    assert_received {:dropped, 1, :no_chunk_row}
    refute_received {:dropped, _, _}
  end

  test ":too_wide with nothing kept by within: is an empty page",
       %{bypass: bypass, user: user, vault: vault} do
    {_note, point} = note_with_point(user, vault, "Health/a.md")

    answer(fn
      [] -> {:ok, :too_wide}
      [within: _] -> {:ok, {:ids, []}}
    end)

    embed()
    expect_query(bypass, [%{"id" => point, "score" => 0.9}])

    assert {:ok, []} = Search.search(user, vault, "q", folder: "Health", mode: :vector)
  end

  test "a resolver error is the search's error", %{user: user, vault: vault} do
    answer(fn [] -> {:error, {:unknown_field, "x"}} end)
    assert {:error, {:unknown_field, "x"}} = Search.search(user, vault, "q", folder: "H")
  end

  test "no filter: the resolver is not called", %{bypass: bypass, user: user, vault: vault} do
    answer(fn _ -> flunk("resolver called for an unfiltered search") end)
    embed()
    expect_query(bypass, [])

    assert {:ok, []} = Search.search(user, vault, "q", mode: :vector)
    assert_received {:query, %{"filter" => filter}}
    refute inspect(filter) =~ ~s("n")
  end

  # `folder` with a query is the folder and its whole subtree, through the
  # real resolver, with the `n` index or without it (post-filtered).
  describe "folder semantics with a query" do
    setup %{user: user, vault: vault} do
      top = write_indexed!(user, vault, "Health/a.md", "body\n")
      sub = write_indexed!(user, vault, "Health/Sub/b.md", "body\n")
      _beside = write_indexed!(user, vault, "Other/c.md", "body\n")
      look_alike = write_indexed!(user, vault, "Healthy/d.md", "body\n")
      %{top: top, sub: sub, look_alike: look_alike}
    end

    test "switch off: the subtree, post-filtered, no payload condition sent",
         %{bypass: bypass, user: user, vault: vault, schema: schema} do
      switch_off(schema)
      ServiceConfig.put_override(:note_filter, Engram.Search.NoteFilter)
      embed()
      expect_query(bypass, [])

      assert {:ok, []} = Search.search(user, vault, "q", folder: "Health", mode: :vector)
      assert_received {:query, %{"filter" => filter}}

      assert filter ==
               Jason.decode!(Jason.encode!(Qdrant.build_tenant_filter(tenant(user, vault))))
    end

    test "switch on: the folder and its whole subtree, via the real resolver",
         %{bypass: bypass, user: user, vault: vault, top: top, sub: sub, look_alike: look_alike} do
      ServiceConfig.put_override(:note_filter, Engram.Search.NoteFilter)
      embed()
      expect_query(bypass, [])

      assert {:ok, []} = Search.search(user, vault, "q", folder: "Health", mode: :vector)
      assert_received {:query, %{"filter" => filter}}

      # The folder and its subtree, by note id.
      %{"should" => blocks} = scope_clause(filter, user, vault)
      any = blocks |> Enum.filter(&Map.has_key?(&1, "match")) |> n_ids()
      assert Enum.sort(any) == Enum.sort(Enum.map([top.id, sub.id], &FilterId.uuid/1))
      refute FilterId.uuid(look_alike.id) in any
      assert tenant_keys(filter["must"]) == {true, true}
    end
  end

  # The one gate is the collection's `n` index: no per-user switch.
  describe "the reader is gated on the n index only" do
    test "no n index on the collection: u + v only at 16x, then the within: post-filter",
         %{bypass: bypass, user: user, vault: vault, schema: schema} do
      Agent.update(schema, &Map.delete(&1, "n"))
      {keep, kept_point} = note_with_point(user, vault, "Health/keep.md")

      answer(fn
        [] -> flunk("the scope resolve runs only with the n index")
        [within: _] -> {:ok, {:ids, [keep.id]}}
      end)

      embed()
      expect_query(bypass, [%{"id" => kept_point, "score" => 0.8}])

      assert {:ok, [hit]} =
               Search.search(user, vault, "q", folder: "Health", mode: :vector, diversity: 0.0)

      assert hit.source_path == "Health/keep.md"
      assert_received {:query, %{"filter" => filter, "limit" => limit}}
      assert limit == 5 * 16

      assert filter ==
               Jason.decode!(Jason.encode!(Qdrant.build_tenant_filter(tenant(user, vault))))
    end

    # Amendment 2: search never waits on the ledger. With the index, the note
    # scope is sent while `NotePayloadStamps` is still open.
    # Review LOW-5: until the backfill is done, points without `n` pass the
    # scope and are post-filtered, so the scope path oversamples as a
    # post-filtered search does (`oversample/1`'s widest, one round).
    test "an open note_payload_stamps ledger still sends the note scope, oversampled",
         %{bypass: bypass, user: user, vault: vault} do
      refute Engram.DataMigrations.NotePayloadStamps.done?()
      answer(fn [] -> {:ok, {:ids, [Ecto.UUID.generate()]}} end)
      embed()
      expect_query(bypass, [])

      assert {:ok, []} =
               Search.search(user, vault, "q", tags: ["x"], mode: :vector, diversity: 0.0)

      assert_received {:query, %{"filter" => filter, "limit" => limit}}
      assert limit == 5 * 16
      assert %{"should" => [_, %{"is_empty" => _}]} = scope_clause(filter, user, vault)
    end

    test "a done ledger sends the note scope at the page size",
         %{bypass: bypass, user: user, vault: vault} do
      ledger_done()
      answer(fn [] -> {:ok, {:ids, [Ecto.UUID.generate()]}} end)
      embed()
      expect_query(bypass, [])

      assert {:ok, []} =
               Search.search(user, vault, "q", tags: ["x"], mode: :vector, diversity: 0.0)

      assert_received {:query, %{"limit" => 5}}
    end

    test "an unfiltered search checks nothing", %{bypass: bypass, user: user, vault: vault} do
      Bypass.stub(bypass, "GET", "/collections/engram_notes", fn _ -> flunk("checked") end)
      embed()
      expect_query(bypass, [])

      assert {:ok, []} = Search.search(user, vault, "q", mode: :vector)
    end
  end

  test "cross-vault: the resolver gets every vault the search covers",
       %{bypass: bypass, user: user, vault: vault} do
    other = insert(:vault, user: user)
    answer(fn [] -> {:ok, {:ids, [Ecto.UUID.generate()]}} end)
    embed()
    expect_query(bypass, [])

    assert {:ok, []} =
             Search.search(user, nil, "q",
               folder: "Health",
               mode: :vector,
               vault_ids: [vault.id, other.id]
             )

    assert_received {:resolve, vaults, _, []}
    assert Enum.sort(Enum.map(vaults, & &1.id)) == Enum.sort([vault.id, other.id])
  end

  defp ledger_done do
    alias Engram.DataMigrations.NotePayloadStamps
    Engram.DataMigrations.mark_done(NotePayloadStamps.name(), NotePayloadStamps.version())
  end

  # A post-filtered hybrid round reads its candidates' notes ONCE: one chunk
  # read (point -> note) and one bounded `within:` resolve, before fusion and
  # outside the vector-store gate; `within_filter/4` reuses them. Counted per
  # round over one round (a short leg) and two (a full one widens once).
  describe ":too_wide hybrid: one note read per post-filter round" do
    setup %{bypass: bypass, user: user, vault: vault} do
      Engram.QdrantStub.stub_retrieve(bypass)
      drop = insert_note!(user, vault, %{path: "Other/drop.md"})

      drops =
        for pos <- 0..99 do
          point = Ecto.UUID.generate()
          insert_chunk!(user, drop, point, text: "ferritin #{pos}", position: pos)
          %{"id" => point, "score" => 0.9 - pos / 1000}
        end

      {keep, keep_point} = note_with_point(user, vault, "Health/keep.md")

      answer(fn
        [] -> {:ok, :too_wide}
        [within: ids] -> {:ok, {:ids, Enum.filter(ids, &(&1 == keep.id))}}
      end)

      test_pid = self()

      serve = fn pool ->
        Bypass.expect(bypass, "POST", "/collections/engram_notes/points/query/batch", fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          %{"searches" => [%{"limit" => limit} | _]} = Jason.decode!(body)
          send(test_pid, {:limit, limit})
          leg = Enum.take(pool.(limit), limit)

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(Engram.QdrantStub.batch(conn, %{"result" => leg}, leg))
          )
        end)
      end

      %{drops: drops, keep_hit: %{"id" => keep_point, "score" => 0.1}, serve: serve}
    end

    defp rounds_reads(user, vault) do
      {result, queries} =
        Engram.QueryRecorder.record(fn ->
          Search.search(user, vault, "q", folder: "Health", mode: :hybrid, diversity: 0.0)
        end)

      me = self()

      point_reads =
        for %{pid: ^me, sql: sql} <- queries,
            sql =~ ~r/^SELECT c0."qdrant_point_id", c0."note_id" FROM "chunks"/,
            do: sql

      resolves = Stream.repeatedly(fn -> receive_within() end) |> Enum.take_while(& &1)
      {result, length(point_reads), length(resolves)}
    end

    defp receive_within do
      receive do
        {:resolve, _, _, [within: _]} -> true
      after
        0 -> false
      end
    end

    test "one round: one chunk read, one within: resolve",
         %{user: user, vault: vault, drops: drops, keep_hit: keep_hit, serve: serve} do
      embed()
      # 4x the page (5) is 20; a 6-point leg is the whole tenant: no widen.
      serve.(fn _ -> Enum.take(drops, 5) ++ [keep_hit] end)

      assert {{:ok, [hit]}, 1, 1} = rounds_reads(user, vault)
      assert hit.source_path == "Health/keep.md"
      refute Map.has_key?(hit, :in_scope)
      assert_received {:limit, 20}
      refute_received {:limit, _}
    end

    test "two rounds: one chunk read and one within: resolve each",
         %{user: user, vault: vault, drops: drops, keep_hit: keep_hit, serve: serve} do
      embed()
      # Round 1 (20) is all drops and full: it widens once to 16x (80).
      serve.(fn _ -> drops ++ [keep_hit] end)

      assert {{:ok, []}, 2, 2} = rounds_reads(user, vault)
      assert_received {:limit, 20}
      assert_received {:limit, 80}
    end
  end

  defp tenant(user, vault), do: [user_id: to_string(user.id), vault_id: to_string(vault.id)]

  # The `[:engram, :search, :phase]` labels received so far, in order.
  defp phases(ref) do
    receive do
      {[:engram, :search, :phase], ^ref, _, %{phase: phase}} -> [phase | phases(ref)]
    after
      0 -> []
    end
  end
end
