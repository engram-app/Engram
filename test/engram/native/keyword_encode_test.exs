defmodule Engram.Native.KeywordEncodeTest do
  # async: false — the leak test reads a process-wide counter.
  use ExUnit.Case, async: false

  alias Engram.KeywordIndex.Tokenizer

  @key :crypto.strong_rand_bytes(32)

  # Captured from the Elixir tokenizer this NIF replaced (490 cases: edge
  # cases in every Snowball language, plus real prose in the common ones),
  # the day of the swap. The NIF reproduced every one. It deliberately does
  # NOT match on rare/new codepoints, which the Elixir side classified with
  # OTP's PCRE 8.45 (2021) Unicode tables.
  @golden "test/support/fixtures/keyword_tokens_golden.json"
          |> File.read!()
          |> Jason.decode!()

  test "reproduces the Elixir tokenizer on the golden set" do
    for %{"text" => text, "lang" => lang, "tokens" => tokens, "raw_len" => raw} <- @golden do
      assert Engram.Native.tokens_with_len(text, lang) == {tokens, raw},
             "#{inspect(text)} (#{inspect(lang)})"
    end
  end

  test "tokens_with_len runs dirty and emits its call event" do
    ref = Engram.NativeScheduled.attach_nif_events()
    assert {["a", "b"], 2} = Engram.Native.tokens_with_len("a b", "en")

    assert_receive {_, ^ref, %{input_bytes: 3, native_peak_bytes: p},
                    %{nif: :tokens_with_len, dirty: true}}

    assert p > 0
  end

  test "every stemmer language is covered by the golden set" do
    covered = @golden |> Enum.map(& &1["lang"]) |> MapSet.new()
    assert MapSet.subset?(MapSet.new(Engram.Native.stem_languages()), covered)
  end

  test "a stem language the NIF does not know falls back to raw tokens" do
    assert Tokenizer.tokens("running dogs", :xx) == ["running", "dogs"]
  end

  # A b outside [0, 1] or a cap below 1 gives a zero or negative norm, so
  # inf, NaN or negative weights: refused before the NIF runs.
  test "encode_documents refuses out-of-range b and cap" do
    for opts <- [[b: 1.5], [b: -0.1], [b: nil], [cap: 0.5], [cap: 0], [cap: "3"]] do
      assert_raise ArgumentError, fn ->
        Engram.Native.encode_documents(["hello world"], @key, 3.0, nil, opts)
      end
    end

    for opts <- [[b: 0], [b: 1], [cap: 1], [cap: 3], [cap: nil]] do
      assert [{_, _, 2}] = Engram.Native.encode_documents(["hello world"], @key, 3.0, nil, opts)
    end
  end

  describe "memory standard" do
    # Peak per byte is input-shape dependent (measured up to ~30x for one huge
    # CJK word), so callers bound the INPUT: chunks are at most 2 KB, a call
    # takes at most 256 of them, and queries are capped at 4096 characters.
    test "native peak stays bounded for a 2 MB token and for 2,000 chunks" do
      for texts <- [
            [String.duplicate("a", 2_000_000)],
            for(i <- 1..2_000, do: "chunk #{i} " <> String.duplicate("word#{i} ", 100))
          ] do
        {_, peak} = Engram.Native.encode_documents_nif(texts, @key, 300.0, "en", {0.75, nil, 1})
        assert peak <= 4 * :erlang.iolist_size(texts) + 65_536
      end
    end

    test "repeated calls leak nothing" do
      texts = for i <- 1..20, do: "note #{i} running fast and far"

      Engram.NativeLeak.assert_no_leak(fn ->
        Engram.Native.encode_documents_nif(texts, @key, 300.0, "en", {0.75, nil, 1})
      end)
    end

    test "every call emits [:engram, :nif, :call, :stop]" do
      ref = Engram.NativeScheduled.attach_nif_events()
      Engram.Native.encode_documents(["hello world"], @key, 3.0, nil)

      assert_receive {[:engram, :nif, :call, :stop], ^ref,
                      %{duration: d, native_peak_bytes: p, input_bytes: 11},
                      %{nif: :keyword_encode}}

      assert d > 0 and p > 0
    end

    test "memory_snapshot sets RSS against what the BEAM accounts for" do
      {snap, %{source: source}} = Engram.Native.memory_snapshot()
      assert snap.rss > 0 and source in [:cgroup, :rss]
      assert snap.unaccounted == snap.charged - snap.erlang_total
      assert is_integer(snap.nif_live)
      assert snap.allocated > 0
    end

    test "memory_snapshot prefers cgroup usage over RSS" do
      r = [rss: fn -> 500 end, total: fn -> 200 end, allocated: fn -> 250 end]
      {snap, meta} = Engram.Native.memory_snapshot([cgroup: fn -> 440 end] ++ r)
      assert meta == %{source: :cgroup} and snap.unaccounted == 240 and snap.rss == 500
      assert snap.allocated == 250
    end

    test "memory_snapshot falls back to RSS, then to nil" do
      r = [total: fn -> 200 end, allocated: fn -> 0 end]

      {snap, meta} =
        Engram.Native.memory_snapshot([cgroup: fn -> nil end, rss: fn -> 500 end] ++ r)

      assert meta == %{source: :rss} and snap.unaccounted == 300

      {snap, meta} =
        Engram.Native.memory_snapshot([cgroup: fn -> nil end, rss: fn -> nil end] ++ r)

      assert meta == %{source: :none} and snap.unaccounted == nil
    end

    # memory.current holds page cache and kernel memory (socket buffers),
    # which grow with files read and connections held, not native heap.
    test "cgroup memory is anon + shmem, not page cache or kernel memory" do
      v2 = "anon 1000\nfile 9000\nkernel 7000\nsock 5000\nshmem 300\nshmem_thp 0\n"
      assert Engram.Native.cgroup_user_bytes(v2, :v2) == 1300

      v1 = "cache 9000\nrss 10\nshmem 1\ntotal_cache 9000\ntotal_rss 1000\ntotal_shmem 300\n"
      assert Engram.Native.cgroup_user_bytes(v1, :v1) == 1300

      assert Engram.Native.cgroup_user_bytes("file 9000\n", :v2) == nil
    end

    # On a v2 host the ROOT memory.stat is the whole machine: read our own.
    test "cgroup path comes from /proc/self/cgroup" do
      assert Engram.Native.cgroup_stat_paths("0::/system.slice/engram.service\n") ==
               [{"/sys/fs/cgroup/system.slice/engram.service/memory.stat", :v2}]

      assert Engram.Native.cgroup_stat_paths("0::/\n") ==
               [{"/sys/fs/cgroup/memory.stat", :v2}]

      assert Engram.Native.cgroup_stat_paths("5:cpu,cpuacct:/docker/ab\n4:memory:/docker/ab\n") ==
               [
                 {"/sys/fs/cgroup/memory/docker/ab/memory.stat", :v1},
                 {"/sys/fs/cgroup/memory/memory.stat", :v1}
               ]
    end

    # Carriers an instance abandons to the pool leave its mbcs count and are
    # reported only under mbcs_pool, as a 2-tuple.
    test "allocated counts mbcs, sbcs and pooled carriers" do
      sizes = [
        {:eheap_alloc,
         [
           {:instance, 0,
            [
              {:mbcs, [{:blocks, []}, {:carriers_size, 100, 0, 0}]},
              {:mbcs_pool, [{:blocks, []}, {:carriers_size, 40}]},
              {:sbcs, [{:blocks, []}, {:carriers_size, 7, 0, 0}]}
            ]}
         ]},
        {:disabled_alloc, false}
      ]

      assert Engram.Native.allocator_carrier_bytes(sizes) == 147
    end
  end
end
