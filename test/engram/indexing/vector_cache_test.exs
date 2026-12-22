defmodule Engram.Indexing.VectorCacheTest do
  use Engram.DataCase, async: false

  alias Engram.Crypto
  alias Engram.Crypto.UserDekRotation
  alias Engram.Indexing.VectorCache
  alias Engram.Repo

  @opts [model: "voyage-4-large", dims: 1024, dtype: "float", input_type: "document"]
  @ck :crypto.strong_rand_bytes(32)

  # A vector every value of which f16 holds exactly, packed as the embed path
  # hands it over (f32 LE).
  defp vector(seed, dims \\ 1024) do
    for i <- 1..dims, into: <<>>, do: <<rem(i * seed, 2048) / 2048 - 0.5::float-32-little>>
  end

  defp user_and_dek do
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    {:ok, dek} = Crypto.get_dek(user)
    {user, dek}
  end

  defp put(user, dek, text, vec, ck \\ @ck) do
    digest = VectorCache.digest(text, @opts)
    key = VectorCache.key_for_digest(ck, digest)
    :ok = VectorCache.put_many(user.id, nil, dek, [{key, digest, vec}])
    key
  end

  defp rows(user_id) do
    Repo.query!("SELECT key, vector_ciphertext FROM embedding_cache WHERE user_id = $1", [
      Ecto.UUID.dump!(user_id)
    ]).rows
  end

  describe "key/3 (H11)" do
    test "model, dims, dtype and input type each change the key" do
      base = VectorCache.key(@ck, "some text", @opts)

      for {k, v} <- [model: "voyage-4-lite", dims: 512, dtype: "int8", input_type: "query"] do
        refute VectorCache.key(@ck, "some text", Keyword.put(@opts, k, v)) == base, "#{k}"
      end
    end

    test "NFD and NFC of the same text, and a zero-width space, give the same key" do
      nfc = "café password"
      nfd = "café password"
      assert VectorCache.key(@ck, nfc, @opts) == VectorCache.key(@ck, nfd, @opts)

      assert VectorCache.key(@ck, "pass​word", @opts) ==
               VectorCache.key(@ck, "password", @opts)
    end

    test "iodata and binary of the same text give the same key" do
      assert VectorCache.key(@ck, ["ab", ["c"]], @opts) == VectorCache.key(@ck, "abc", @opts)
    end

    test "is keyed: another subkey gives another key for the same text" do
      refute VectorCache.key(@ck, "t", @opts) ==
               VectorCache.key(:crypto.strong_rand_bytes(32), "t", @opts)
    end
  end

  describe "put_many/4 and get_many/3 (H13)" do
    test "an f16 vector round-trips exactly, and the stored column is not the vector" do
      {user, dek} = user_and_dek()
      vec = vector(7)
      key = put(user, dek, "hello", vec)

      assert %{^key => ^vec} = VectorCache.get_many(user.id, dek, [key])

      [[^key, ct]] = rows(user.id)
      f16 = VectorCache.f32_to_f16(vec)
      assert :binary.match(ct, f16) == :nomatch
      assert :binary.match(ct, binary_part(f16, 0, 64)) == :nomatch
    end

    test "a second user with the same text gets another key and no hit" do
      {a, dek_a} = user_and_dek()
      {b, dek_b} = user_and_dek()
      {:ok, ck_a} = Crypto.dek_content_hash_key(a)
      {:ok, ck_b} = Crypto.dek_content_hash_key(b)

      key_a = put(a, dek_a, "shared prose", vector(3), ck_a)
      key_b = VectorCache.key(ck_b, "shared prose", @opts)

      refute key_a == key_b
      assert VectorCache.get_many(b.id, dek_b, [key_b]) == %{}
      # Even handed A's key, B's lookup is scoped to B's rows.
      assert VectorCache.get_many(b.id, dek_b, [key_a]) == %{}
    end

    test "a row under another DEK is a miss, and the next put overwrites it" do
      {user, dek} = user_and_dek()
      key = put(user, :crypto.strong_rand_bytes(32), "x", vector(5))

      assert VectorCache.get_many(user.id, dek, [key]) == %{}

      key = put(user, dek, "x", vector(5))
      assert %{^key => _} = VectorCache.get_many(user.id, dek, [key])
    end

    test "a 10 MiB note's worth of vectors (6,000) reads back in bounded batches" do
      {user, dek} = user_and_dek()
      vec = vector(11)

      entries =
        for i <- 1..6_000 do
          digest = VectorCache.digest("chunk #{i}", @opts)
          {VectorCache.key_for_digest(@ck, digest), digest, vec}
        end

      :ok = VectorCache.put_many(user.id, nil, dek, entries)
      keys = Enum.map(entries, &elem(&1, 0))

      {queries, hits} = count_queries(fn -> VectorCache.get_many(user.id, dek, keys) end)
      assert map_size(hits) == 6_000
      assert Enum.all?(entries, fn {key, _, _} -> hits[key] == vec end)

      # One query per batch of keys, so a lookup's cost per query is fixed
      # whatever the note size (#2364: one query for every key hit the DB
      # timeout on a 10 MB note).
      assert queries == ceil(6_000 / VectorCache.rows_per_query())
      assert queries > 1
    end

    # #2532: a connection is held per batch, never for the whole lookup, so
    # the hold time is fixed whatever the note size.
    test "each batch of a lookup is its own tenant transaction" do
      {user, dek} = user_and_dek()
      vec = vector(3)

      entries =
        for i <- 1..2_500 do
          digest = VectorCache.digest("row #{i}", @opts)
          {VectorCache.key_for_digest(@ck, digest), digest, vec}
        end

      :ok = VectorCache.put_many(user.id, nil, dek, entries)
      keys = Enum.map(entries, &elem(&1, 0))

      {hits, queries} =
        Engram.QueryRecorder.record(fn -> VectorCache.get_many(user.id, dek, keys) end)

      assert map_size(hits) == 2_500

      lookups =
        for txn <- Engram.QueryRecorder.transactions(queries),
            n = Enum.count(txn, &(&1 =~ "FROM embedding_cache WHERE")),
            n > 0,
            do: n

      assert lookups == List.duplicate(1, ceil(2_500 / VectorCache.rows_per_query())),
             Engram.QueryRecorder.format(queries)
    end

    test "emits hit and miss counts" do
      {user, dek} = user_and_dek()
      key = put(user, dek, "a", vector(2))
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :vector_cache, :lookup]])

      VectorCache.get_many(user.id, dek, [key, :crypto.strong_rand_bytes(32)])

      assert_receive {[:engram, :vector_cache, :lookup], ^ref, %{hits: 1, misses: 1}, _}
    end
  end

  describe "retention" do
    test "rows of a deleted user and of a hard-deleted note go with them" do
      {user, dek} = user_and_dek()
      vault = insert(:vault, user: user)
      note = insert(:note, user: user, vault: vault)
      digest = VectorCache.digest("n", @opts)
      key = VectorCache.key_for_digest(@ck, digest)
      :ok = VectorCache.put_many(user.id, note.id, dek, [{key, digest, vector(1)}])
      put(user, dek, "kept until the user goes", vector(1))
      assert length(rows(user.id)) == 2

      Repo.query!("DELETE FROM notes WHERE id = $1", [Ecto.UUID.dump!(note.id)])
      assert [[other, _]] = rows(user.id)
      refute other == key

      Repo.query!("DELETE FROM vaults WHERE user_id = $1", [Ecto.UUID.dump!(user.id)])
      Repo.query!("DELETE FROM users WHERE id = $1", [Ecto.UUID.dump!(user.id)])
      assert rows(user.id) == []
    end

    # 24 h (was 72): every retry path lands well inside it. Red before: the
    # 25 h row survived.
    test "prune deletes rows inserted more than 24 h ago and keeps younger ones" do
      {user, dek} = user_and_dek()
      stale = put(user, dek, "stale", vector(1))
      edge = put(user, dek, "edge", vector(1))
      fresh = put(user, dek, "fresh", vector(1))
      age(stale, 25)
      age(edge, 23)

      assert VectorCache.prune(Repo) == 1
      assert rows(user.id) |> Enum.map(&hd/1) |> Enum.sort() == Enum.sort([edge, fresh])
    end

    test "prune works in batches until nothing old is left" do
      {user, dek} = user_and_dek()

      entries =
        for i <- 1..10_050 do
          digest = VectorCache.digest("old #{i}", @opts)
          {VectorCache.key_for_digest(@ck, digest), digest, vector(1, 4)}
        end

      :ok = VectorCache.put_many(user.id, nil, dek, entries)
      Repo.query!("UPDATE embedding_cache SET inserted_at = now() - interval '30 hours'")
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :repo, :query]])

      assert VectorCache.prune(Repo) == 10_050
      assert rows(user.id) == []

      deletes =
        for {[:engram, :repo, :query], ^ref, _, %{query: "DELETE FROM embedding_cache" <> _}} <-
              collect(ref),
            do: :delete

      assert length(deletes) == 2, "expected two batched DELETEs, got #{length(deletes)}"
    end
  end

  describe "writes refused (never raised)" do
    test "while the user's DEK rotation holds its lock" do
      {user, dek} = user_and_dek()

      Repo.query!("UPDATE users SET dek_rotation_locked_at = now() WHERE id = $1", [
        Ecto.UUID.dump!(user.id)
      ])

      put(user, dek, "mid-rotation", vector(1))

      assert rows(user.id) == []
    end

    test "after the DEK version moved past the one the pass read" do
      {user, dek} = user_and_dek()
      version = user.dek_version || 1
      digest = VectorCache.digest("stale dek", @opts)
      key = VectorCache.key_for_digest(@ck, digest)

      :ok = VectorCache.put_many(user.id, nil, dek, [{key, digest, vector(1)}], version + 1)
      assert rows(user.id) == []

      :ok = VectorCache.put_many(user.id, nil, dek, [{key, digest, vector(1)}], version)
      assert [[^key, _]] = rows(user.id)
    end

    test "when the note was deleted mid-embed: the batch is skipped, the call returns :ok" do
      {user, dek} = user_and_dek()
      gone = Ecto.UUID.generate()
      digest = VectorCache.digest("orphan", @opts)
      ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :vector_cache, :skipped]])

      assert :ok =
               VectorCache.put_many(user.id, gone, dek, [
                 {VectorCache.key_for_digest(@ck, digest), digest, vector(1)}
               ])

      assert rows(user.id) == []

      assert_receive {[:engram, :vector_cache, :skipped], ^ref, %{rows: 1},
                      %{reason: :note_deleted}}

      # The connection is still usable: the savepoint rolled back only that insert.
      put(user, dek, "after", vector(1))
      assert [_] = rows(user.id)
    end
  end

  describe "DEK rotation" do
    setup do
      bypass = Bypass.open()
      Application.put_env(:engram, :qdrant_url, "http://localhost:#{bypass.port}")
      on_exit(fn -> Application.delete_env(:engram, :qdrant_url) end)

      Bypass.stub(bypass, "POST", "/collections/engram_notes/points/scroll", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result":{"points":[],"next_page_offset":null}}))
      end)

      :ok
    end

    test "re-keys every row under the new DEK: the same text still hits, no Voyage call" do
      Mox.stub(Engram.MockEmbedder, :embed_texts, fn _ -> flunk("rotation called Voyage") end)
      {:ok, user} = Engram.Fixtures.user_with_dek_fixture(dek_version: 1)
      {:ok, dek} = Crypto.get_dek(user)
      {:ok, ck} = Crypto.dek_content_hash_key(user)
      vec = vector(9)
      old_key = put(user, dek, "rotate me", vec, ck)

      assert :ok = UserDekRotation.rotate_user(user.id)

      user = Repo.reload!(user, skip_tenant_check: true)
      {:ok, new_dek} = Crypto.get_dek(user)
      {:ok, new_ck} = Crypto.dek_content_hash_key(user)
      refute new_dek == dek
      new_key = VectorCache.key(new_ck, "rotate me", @opts)

      assert %{^new_key => ^vec} = VectorCache.get_many(user.id, new_dek, [new_key])
      assert [[^new_key, _]] = rows(user.id)
      refute new_key == old_key
    end

    test "rotate/3 is resumable: a second run keeps the re-keyed rows" do
      {user, dek} = user_and_dek()
      new_dek = :crypto.strong_rand_bytes(32)
      new_ck = Crypto.dek_content_hash_key_from_bytes(new_dek)
      put(user, dek, "twice", vector(4))

      :ok = VectorCache.rotate(user.id, dek, new_dek, %{after: nil, save: fn _key -> :ok end})
      :ok = VectorCache.rotate(user.id, dek, new_dek, %{after: nil, save: fn _key -> :ok end})

      key = VectorCache.key(new_ck, "twice", @opts)
      assert %{^key => _} = VectorCache.get_many(user.id, new_dek, [key])
      assert length(rows(user.id)) == 1
    end

    test "a note deleted mid-rotation: the row is re-keyed without its note, rotate/3 returns :ok" do
      {user, dek} = user_and_dek()
      vault = insert(:vault, user: user)
      note = insert(:note, user: user, vault: vault)
      digest = VectorCache.digest("doomed", @opts)

      :ok =
        VectorCache.put_many(user.id, note.id, dek, [
          {VectorCache.key_for_digest(@ck, digest), digest, vector(1)}
        ])

      new_dek = :crypto.strong_rand_bytes(32)

      # Delete the note right after the rotation's scan read the row: its
      # re-keyed insert then names a note that is gone (FK violation).
      handler = "rotate-delete-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:engram, :repo, :query],
        fn _, _, %{query: q}, _ ->
          if String.starts_with?(q, "SELECT") and q =~ ~s(FROM "embedding_cache") and
               not Process.get(:deleted_note, false) do
            Process.put(:deleted_note, true)
            Repo.query!("DELETE FROM notes WHERE id = $1", [Ecto.UUID.dump!(note.id)])
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert :ok =
               VectorCache.rotate(user.id, dek, new_dek, %{after: nil, save: fn _key -> :ok end})

      :telemetry.detach(handler)
      assert Process.get(:deleted_note)

      key = VectorCache.key(Crypto.dek_content_hash_key_from_bytes(new_dek), "doomed", @opts)
      assert %{^key => _} = VectorCache.get_many(user.id, new_dek, [key])
    end
  end

  defp count_queries(fun) do
    ref = make_ref()
    parent = self()

    :telemetry.attach(
      inspect(ref),
      [:engram, :repo, :query],
      fn _, _, %{query: q}, _ -> if q =~ "embedding_cache", do: send(parent, {ref, :q}) end,
      nil
    )

    result = fun.()
    :telemetry.detach(inspect(ref))
    {drain(ref, 0), result}
  end

  defp drain(ref, n) do
    receive do
      {^ref, :q} -> drain(ref, n + 1)
    after
      0 -> n
    end
  end

  defp age(key, hours) do
    Repo.query!(
      "UPDATE embedding_cache SET inserted_at = now() - make_interval(hours => $2) WHERE key = $1",
      [key, hours]
    )
  end

  defp collect(ref) do
    receive do
      {event, ^ref, m, meta} -> [{event, ref, m, meta} | collect(ref)]
    after
      0 -> []
    end
  end
end
