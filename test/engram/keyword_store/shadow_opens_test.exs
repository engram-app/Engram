defmodule Engram.KeywordStore.ShadowOpensTest do
  @moduledoc """
  The shadow compare's quality signals: the top-k agreement measures of one
  compare (`Shadow.quality/2`), and the implied relevance of the next open
  (`Shadow.Opens`): a note the same user opens soon after an ok compare is
  ranked in each leg, once per compare, in memory only, and no telemetry it
  emits carries a note id, a user id or query text.
  """
  use ExUnit.Case, async: false

  alias Engram.KeywordStore.Shadow
  alias Engram.KeywordStore.Shadow.Opens

  @open_event [:engram, :search, :keyword_shadow_open]

  setup do
    ref = :telemetry_test.attach_event_handlers(self(), [@open_event])
    on_exit(fn -> :telemetry.detach(ref) end)
    %{ref: ref, user: "u-" <> Ecto.UUID.generate()}
  end

  defp ids(n), do: for(_ <- 1..n, do: Ecto.UUID.generate())

  describe "quality/2: agreement of the two ranked top 10s" do
    test "top-1, top-3, top-5 overlap and the symmetric Jaccard" do
      [a, b, c, d, e, f] = ~w(a b c d e f)

      q = Shadow.quality([a, b, c, d, e], [a, c, f, b, d])
      assert q.top1 == :same
      # sparse top 3 {a, c, f}, tantivy top 3 {a, b, c}: 2 of 3.
      assert q.overlap_top3_pct == 67
      # sparse top 5 {a, c, f, b, d}, tantivy top 5 {a..e}: 4 of 5.
      assert q.overlap_top5_pct == 80
      # {a..e} vs {a, b, c, d, f}: 4 shared of 6.
      assert q.jaccard_pct == 67
      assert q.overlap == 0.8
      assert q.overlap_pct == 80
    end

    test "a different first hit, and the empty edges" do
      assert Shadow.quality(~w(a b), ~w(b a)).top1 == :different

      both_empty = Shadow.quality([], [])
      assert both_empty.top1 == :same
      assert both_empty.overlap_pct == 100
      assert both_empty.overlap_top3_pct == 100
      assert both_empty.jaccard_pct == 100

      one_empty = Shadow.quality(~w(a), [])
      assert one_empty.top1 == :different
      assert one_empty.overlap_pct == 0
      assert one_empty.jaccard_pct == 0
    end

    test "top-k overlap is symmetric when one leg returns fewer than k" do
      # kwsearch top 3 {a, b, c}, sparse found only {a}: 1 shared of 3, not
      # 100 because the shorter list happens to be sparse's.
      assert Shadow.quality(~w(a b c), ~w(a)).overlap_top3_pct == 33
      assert Shadow.quality(~w(a), ~w(a b c)).overlap_top3_pct == 33
      assert Shadow.quality(~w(a b c d e), ~w(a b)).overlap_top5_pct == 40
      assert Shadow.quality(~w(a b), ~w(a b c d e)).overlap_top5_pct == 40
      # Two equal short lists still agree fully.
      assert Shadow.quality(~w(a b), ~w(a b)).overlap_top3_pct == 100
    end

    test "identical lists are 100 everywhere" do
      l = ~w(a b c d e f g h i j)
      q = Shadow.quality(l, l)

      assert {q.overlap_pct, q.overlap_top3_pct, q.overlap_top5_pct, q.jaccard_pct} ==
               {100, 100, 100, 100}
    end
  end

  describe "note_ranks/2: chunk hits folded to ranked notes" do
    test "keeps first-seen order, drops repeat notes and unmapped points" do
      hits = Enum.map(~w(p1 p2 p3 p4 p5), &%{qdrant_id: &1})
      notes = %{"p1" => "n1", "p2" => "n1", "p3" => "n2", "p5" => "n3"}
      assert Shadow.note_ranks(hits, notes) == ["n1", "n2", "n3"]
    end
  end

  describe "Opens: the next open after an ok compare" do
    test "ranks the opened note in each leg, 11 when a leg did not have it",
         %{ref: ref, user: user} do
      [n1, n2, n3] = ids(3)
      :ok = Opens.record(user, [n1, n2], [n3, n2])

      :ok = Opens.opened(user, n2)
      assert_received {@open_event, ^ref, %{tantivy_rank: 2, sparse_rank: 2}, %{found_by: :both}}

      :ok = Opens.opened(user, n1)

      assert_received {@open_event, ^ref, %{tantivy_rank: 1, sparse_rank: 11},
                       %{found_by: :tantivy}}

      :ok = Opens.opened(user, n3)

      assert_received {@open_event, ^ref, %{tantivy_rank: 11, sparse_rank: 1},
                       %{found_by: :sparse}}
    end

    test "counts each (compare, note) once", %{ref: ref, user: user} do
      [n1] = ids(1)
      :ok = Opens.record(user, [n1], [])
      :ok = Opens.opened(user, n1)
      :ok = Opens.opened(user, n1)
      assert_received {@open_event, ^ref, _, _}
      refute_received {@open_event, ^ref, _, _}

      # A later compare that also had it counts it again.
      :ok = Opens.record(user, [], [n1])
      :ok = Opens.opened(user, n1)
      assert_received {@open_event, ^ref, %{sparse_rank: 1}, %{found_by: :sparse}}
    end

    test "a note in no recent compare, another user, or a bad id emits nothing",
         %{ref: ref, user: user} do
      [n1, n2] = ids(2)
      :ok = Opens.record(user, [n1], [n1])
      :ok = Opens.opened(user, n2)
      :ok = Opens.opened("someone-else", n1)
      :ok = Opens.opened(user, "not-a-uuid")
      :ok = Opens.opened(user, nil)
      refute_received {@open_event, ^ref, _, _}
    end

    test "a compare past its TTL is ignored and then swept", %{ref: ref, user: user} do
      [n1] = ids(1)
      past = System.monotonic_time(:millisecond) - Opens.ttl_ms() - 1
      :ok = Opens.record(user, [n1], [n1], at: past)

      :ok = Opens.opened(user, n1)
      refute_received {@open_event, ^ref, _, _}

      assert Opens.size(user) == 1
      :ok = Opens.sweep(System.monotonic_time(:millisecond))
      assert Opens.size(user) == 0
    end

    test "keeps the 3 most recent compares per user", %{ref: ref, user: user} do
      [old | rest] = ids(4)
      :ok = Opens.record(user, [old], [])
      for n <- rest, do: :ok = Opens.record(user, [n], [])

      assert Opens.size(user) == 3
      :ok = Opens.opened(user, old)
      refute_received {@open_event, ^ref, _, _}
      :ok = Opens.opened(user, List.last(rest))
      assert_received {@open_event, ^ref, _, _}
    end

    test "a new user is dropped while the table is at its global cap", %{ref: ref, user: user} do
      Application.put_env(:engram, :kw_shadow_open_max_users, 0)
      on_exit(fn -> Application.delete_env(:engram, :kw_shadow_open_max_users) end)

      [n1] = ids(1)
      :ok = Opens.record(user, [n1], [n1])
      :ok = Opens.opened(user, n1)
      refute_received {@open_event, ^ref, _, _}
    end

    # The tables die with their owner: a crash or restart between the
    # lookup of the user's compares and the counted-once insert must not
    # raise into the note read that called `opened/2`.
    test "a table vanishing mid-read never raises into the read", %{user: user} do
      [n1] = ids(1)
      :ok = Opens.record(user, [n1], [n1])
      true = :ets.delete(:kw_shadow_open_seen)

      # A fresh owner for the other tests: the app supervisor restarts it;
      # with no supervisor (a bare run), start one unlinked.
      on_exit(fn ->
        :ok = GenServer.stop(Opens)

        restarted? =
          Enum.any?(1..50, fn _ ->
            Process.sleep(10)
            Process.whereis(Opens) != nil
          end)

        unless restarted?, do: {:ok, _} = GenServer.start(Opens, [], name: Opens)
      end)

      assert Opens.opened(user, n1) == :ok
      true = :ets.delete(:kw_shadow_open_compares)
      assert Opens.record(user, [n1], [n1]) == :ok
      assert Opens.opened(user, n1) == :ok
    end

    test "telemetry carries no note id, user id or query text", %{ref: ref, user: user} do
      [n1] = ids(1)
      :ok = Opens.record(user, [n1], [])
      :ok = Opens.opened(user, n1)
      assert_received {@open_event, ^ref, measurements, metadata}

      assert Map.keys(metadata) == [:found_by]
      assert Enum.all?(Map.values(metadata), &is_atom/1)
      assert Enum.all?(Map.values(measurements), &is_integer/1)
      refute inspect({measurements, metadata}) =~ n1
      refute inspect({measurements, metadata}) =~ user
    end
  end
end
