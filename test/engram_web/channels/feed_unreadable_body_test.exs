defmodule EngramWeb.FeedUnreadableBodyTest do
  # One note that does not open must not fail the catch-up page: the client
  # would ask for the same page again and the vault would never catch up.
  use EngramWeb.ChannelCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox

  alias Engram.{
    Attachments,
    Crypto,
    Fixtures,
    KeylessNotes,
    Notes,
    QueryRecorder,
    Repo,
    Sync,
    Vaults
  }

  alias Engram.Crypto.{DekCache, HMAC}
  alias Engram.Notes.Unreadable

  setup do
    EngramWeb.RateLimiter.reset_buckets!()
    on_exit(fn -> EngramWeb.RateLimiter.clear_buckets!() end)

    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "Feed", Ecto.UUID.generate())

    [a, b, c] =
      for name <- ["a", "b", "c"] do
        {:ok, note} =
          Notes.upsert_note(user, vault, %{"path" => "F/#{name}.md", "content" => "body #{name}"},
            actor: "api"
          )

        note
      end

    %{user: user, vault: vault, a: a, b: b, c: c}
  end

  defp damage!(id, "content_ct"), do: damage!(id, "content_ct", "note_bodies", "note_id")
  defp damage!(id, column), do: damage!(id, column, "notes")

  defp damage!(id, column, table, key \\ "id") do
    %{num_rows: 1} =
      Repo.query!(
        "UPDATE #{table} SET #{column} = decode(repeat('ab', 40), 'hex') WHERE #{key} = $1",
        [Ecto.UUID.dump!(id)]
      )
  end

  defp lock_for_rotation!(user) do
    Repo.query!("UPDATE users SET dek_rotation_locked_at = now() WHERE id = $1", [
      Ecto.UUID.dump!(user.id)
    ])
  end

  defp feed(ctx), do: Notes.list_changes_by_seq(ctx.user, ctx.vault, 0)

  defp get_notes(ctx) do
    Engram.MCP.Handlers.handle("read_notes", ctx.user, ctx.vault, %{
      "paths" => ["F/a.md", "F/b.md", "F/c.md"]
    })
  end

  defp join_vault(user, vault) do
    {:ok, _, joined} =
      subscribe_and_join(
        user_socket(user),
        EngramWeb.CrdtChannel,
        "crdt:#{user.id}:#{vault.id}",
        %{"crdt_proto" => 2}
      )

    Sandbox.allow(Repo, self(), joined.channel_pid)
    joined
  end

  defp catch_up(user, vault) do
    ref = push(join_vault(user, vault), "crdt_catchup_since", %{})
    assert_reply ref, :ok, reply, 5_000
    reply
  end

  defp by_id(%{changes: changes}), do: Map.new(changes, &{&1.id, &1})

  for {column, label} <- [{"content_ct", "body"}, {"title_ciphertext", "title"}] do
    test "a damaged #{label}: the page is served, that note without content", ctx do
      damage!(ctx.b.id, unquote(column))

      log =
        capture_log(fn ->
          reply = catch_up(ctx.user, ctx.vault)
          rows = by_id(reply)

          assert rows[ctx.a.id].content == "body a"
          assert rows[ctx.c.id].content == "body c"

          bad = rows[ctx.b.id]
          assert bad.unreadable
          refute bad.deleted
          assert bad.path == "F/b.md"
          # No key at all: a client must not read "" or null as its new text.
          refute Map.has_key?(bad, :content)
          refute reply.has_more
        end)

      assert log =~ "note unreadable"
    end
  end

  test "the log names the note by hash and a metric counts it", ctx do
    damage!(ctx.b.id, "content_ct")
    ref = :telemetry_test.attach_event_handlers(self(), [[:engram, :notes, :unreadable]])

    log = capture_log([metadata: :all], fn -> feed(ctx) end)

    assert_received {[:engram, :notes, :unreadable], ^ref, %{count: 1}, _}
    refute_received {[:engram, :notes, :unreadable], ^ref, _, _}
    assert log =~ HMAC.hash_id(ctx.b.id)
    refute log =~ ctx.b.id
  end

  describe "a key that is not proven fails the page, so no cursor passes a note that is fine" do
    test "a rotation is running", ctx do
      damage!(ctx.b.id, "content_ct")
      lock_for_rotation!(ctx.user)

      assert_raise RuntimeError, ~r/rotation_in_progress/, fn -> feed(ctx) end
      assert_raise RuntimeError, ~r/rotation_in_progress/, fn -> get_notes(ctx) end
    end

    test "a node still caches the key from before a rotation", ctx do
      :ok = DekCache.put(ctx.user.id, :crypto.strong_rand_bytes(32))

      assert_raise RuntimeError, ~r/key_not_proven/, fn -> feed(ctx) end
    end

    test "KMS is throttled: the retryable key error", ctx do
      damage!(ctx.b.id, "content_ct")
      Mox.stub(Engram.AwsKmsMock, :decrypt, fn _, _ -> {:error, :throttled} end)

      only_kms_unwraps!(ctx.user)

      assert_raise Crypto.DekUnavailableError, ~r/kms_throttled/, fn -> feed(ctx) end
    end

    for error <- [:access_denied, :key_not_found, :timeout] do
      test "KMS answers #{error}", ctx do
        damage!(ctx.b.id, "content_ct")
        Mox.stub(Engram.AwsKmsMock, :decrypt, fn _, _ -> {:error, unquote(error)} end)

        only_kms_unwraps!(ctx.user)

        assert_raise RuntimeError, ~r/note decryption failed.*kms_/, fn -> feed(ctx) end
      end
    end

    test "the key is gone from the user", ctx do
      damage!(ctx.b.id, "content_ct")

      assert_raise RuntimeError, ~r/no_dek/, fn ->
        feed(%{ctx | user: %{ctx.user | encrypted_dek: nil}})
      end
    end

    test "a wrong key on a page of attachments alone", ctx do
      att!(ctx, "F/x.png")

      {:ok, %{changes: notes}} = feed(ctx)
      head = notes |> Enum.map(& &1.seq) |> Enum.max()
      page = fn -> Sync.merged_changes_page(ctx.user, ctx.vault, head, nil, 500, :all).page end
      assert [%{type: :attachment}] = page.()

      :ok = DekCache.put(ctx.user.id, :crypto.strong_rand_bytes(32))
      assert_raise RuntimeError, ~r/key_not_proven/, page
    end

    test "the note opens when it is looked at again", ctx do
      damage!(ctx.b.id, "content_ct")
      row = Fixtures.raw_note!(ctx.b.id)
      whole = Fixtures.raw_note!(ctx.a.id)

      assert_raise RuntimeError, ~r/changed_meanwhile/, fn ->
        Unreadable.confirm!([%{whole | unreadable: true}, row], [whole, row], ctx.user)
      end
    end
  end

  test "the user row is held before a note is looked at again", ctx do
    damage!(ctx.b.id, "content_ct")

    assert_looked_at_under_user_lock!(~s(FROM "notes"), fn -> feed(ctx) end)
  end

  # Both attachment feeds leave out a file that does not open.
  for kind <- [:seq, :moved] do
    describe "the #{kind} attachment feed" do
      setup ctx do
        %{x: att!(ctx, "F/x.png"), y: att!(ctx, "F/y.png")}
        |> put_attachment_feed(ctx, unquote(kind))
      end

      test "serves both files, and only the good one when one is damaged", ctx do
        assert ctx.att_feed.() == Enum.sort([ctx.x.id, ctx.y.id])

        damage!(ctx.x.id, "path_ciphertext", "attachments")

        log = capture_log(fn -> assert ctx.att_feed.() == [ctx.y.id] end)
        assert log =~ "Skipping undecryptable attachment"
      end

      test "fails when KMS is throttled once and answers the next call", ctx do
        {:ok, dek} = Crypto.get_dek(ctx.user)
        calls = :counters.new(1, [])

        Mox.stub(Engram.AwsKmsMock, :decrypt, fn _, _ ->
          :counters.add(calls, 1, 1)
          if :counters.get(calls, 1) == 1, do: {:error, :throttled}, else: {:ok, dek}
        end)

        only_kms_unwraps!(ctx.user)

        assert_raise Crypto.DekUnavailableError, ~r/kms_throttled/, ctx.att_feed
        # The next request gets the key, and with it both files.
        assert ctx.att_feed.() == Enum.sort([ctx.x.id, ctx.y.id])
      end

      test "fails when a rotation ends after the first file was tried", ctx do
        old_key_for_one_read!(ctx.user)

        assert_raise RuntimeError, ~r/changed_meanwhile/, ctx.att_feed
        assert ctx.att_feed.() == Enum.sort([ctx.x.id, ctx.y.id])
      end

      test "fails under a wrong key", ctx do
        :ok = DekCache.put(ctx.user.id, :crypto.strong_rand_bytes(32))

        assert_raise RuntimeError, ~r/key_not_proven/, ctx.att_feed
      end

      test "fails while a rotation runs", ctx do
        damage!(ctx.x.id, "path_ciphertext", "attachments")
        lock_for_rotation!(ctx.user)

        assert_raise RuntimeError, ~r/rotation_in_progress/, ctx.att_feed
      end

      test "holds the user row before a file is looked at again", ctx do
        damage!(ctx.x.id, "path_ciphertext", "attachments")

        assert_looked_at_under_user_lock!(~s(FROM "attachments"), ctx.att_feed)
      end
    end
  end

  defp att!(ctx, path) do
    {:ok, att} =
      Attachments.upsert_attachment(ctx.user, ctx.vault, %{
        "path" => path,
        "content_base64" => Base.encode64(path)
      })

    att
  end

  # `att_feed`: the ids the feed serves past the cursor, sorted.
  defp put_attachment_feed(atts, ctx, :seq) do
    Map.put(atts, :att_feed, fn ->
      ids(Attachments.list_changes_by_seq(ctx.user, ctx.vault, 0))
    end)
  end

  defp put_attachment_feed(atts, ctx, :moved) do
    %{user: user, vault: vault} = ctx
    cursor = Repo.with_tenant!(user.id, fn -> Vaults.raw_current_seq(vault.id) end)

    {:ok, {:ok, 3}} =
      Repo.with_tenant(user.id, fn -> Notes.rename_folder_uncascaded(user, vault, "F", "G") end)

    Map.put(atts, :att_feed, fn ->
      result = Attachments.list_moved_changes(user, vault, cursor)
      {:ok, %{changes: changes}} = result
      # Never at the old path alone.
      assert Enum.all?(changes, &(&1.deleted or String.starts_with?(&1.path, "G/")))
      ids(result)
    end)
  end

  defp ids({:ok, %{changes: changes}}),
    do: changes |> Enum.map(& &1.id) |> Enum.uniq() |> Enum.sort()

  defp only_kms_unwraps!(user) do
    Repo.query!("UPDATE users SET encrypted_dek = decode('aa01ff', 'hex') WHERE id = $1", [
      Ecto.UUID.dump!(user.id)
    ])

    :ok = DekCache.invalidate(user.id)
  end

  # This node still caches the old key; the rotation's eviction lands right
  # after this process read it once.
  defp old_key_for_one_read!(user) do
    :ok = DekCache.put(user.id, :crypto.strong_rand_bytes(32))
    id = "old-key-#{System.unique_integer([:positive])}"
    me = self()

    :telemetry.attach(
      id,
      [:engram, :crypto, :dek_cache],
      fn _, _, %{outcome: outcome}, _ ->
        if self() == me and outcome == :hit do
          :telemetry.detach(id)
          DekCache.invalidate(user.id)
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # A rotation takes the user row `FOR UPDATE` first, so none starts between
  # the check and the second read only if both run in one transaction that
  # holds the row.
  defp assert_looked_at_under_user_lock!(table, fun) do
    {_, queries} = QueryRecorder.record(fun)

    assert Enum.any?(QueryRecorder.transactions(queries), fn sqls ->
             sqls
             |> Enum.drop_while(&(not (&1 =~ ~r/FROM "users".*FOR SHARE/s)))
             |> Enum.any?(&(&1 =~ table))
           end)
  end

  test "the cursor moves past it, and a later write delivers it again", ctx do
    damage!(ctx.b.id, "content_ct")
    {:ok, %{changes: first}} = Notes.list_changes_by_seq(ctx.user, ctx.vault, 0)
    head = first |> Enum.map(& &1.seq) |> Enum.max()

    {:ok, dek} = Crypto.get_dek(ctx.user)
    aad = Crypto.aad_for_row(:notes, :content, ctx.b.id)
    {ct, nonce} = Crypto.Envelope.encrypt("repaired", dek, aad)
    Fixtures.write_note_body!(ctx.b.id, content_ciphertext: ct, content_nonce: nonce)
    Repo.query!("UPDATE notes SET seq = $2 WHERE id = $1", [Ecto.UUID.dump!(ctx.b.id), head + 1])

    {:ok, %{changes: again}} = Notes.list_changes_by_seq(ctx.user, ctx.vault, head)
    assert [%{content: "repaired"} = row] = again
    refute Map.has_key?(row, :unreadable)
  end

  test "a damaged tail does not fail the page", ctx do
    Fixtures.opaque_tail_row!(ctx.user.id, ctx.vault.id, ctx.b.id)

    assert map_size(by_id(catch_up(ctx.user, ctx.vault))) == 3
  end

  test "a deleted note with a damaged body still arrives as deleted", ctx do
    :ok = Notes.delete_note(ctx.user, ctx.vault, "F/b.md")
    damage!(ctx.b.id, "content_ct")

    row = by_id(catch_up(ctx.user, ctx.vault))[ctx.b.id]
    assert row.deleted
    assert row.path == "F/b.md"
    refute Map.has_key?(row, :unreadable)
  end

  test "a damaged path: the page is served, the note at the path its name gives", ctx do
    damage!(ctx.b.id, "path_ciphertext")

    rows = by_id(catch_up(ctx.user, ctx.vault))
    assert rows[ctx.a.id].content == "body a"
    assert rows[ctx.b.id].unreadable
    refute Map.has_key?(rows[ctx.b.id], :content)
    assert rows[ctx.b.id].path in ["F/b.md", nil]
  end

  test "a damaged name on a note with no stored path: the page is served", ctx do
    :ok = KeylessNotes.install_shape!()
    :ok = KeylessNotes.keyless!(ctx.b.id)
    damage!(ctx.b.id, "name_ciphertext")

    rows = by_id(catch_up(ctx.user, ctx.vault))
    assert rows[ctx.a.id].content == "body a"
    assert is_nil(rows[ctx.b.id].path)
  end

  test "a page where nothing opens is refused, not skipped", ctx do
    for i <- 1..10 do
      {:ok, _} =
        Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "G/#{i}.md", "content" => "x"},
          actor: "api"
        )
    end

    Repo.query!("UPDATE note_bodies SET content_ct = decode(repeat('ab', 40), 'hex')")

    assert_raise RuntimeError, ~r/nothing_opens/, fn ->
      Notes.list_changes_by_seq(ctx.user, ctx.vault, 0)
    end
  end

  test "MCP read_notes answers the others", ctx do
    damage!(ctx.b.id, "content_ct")

    {:ok, _, %{"notes" => notes}} = get_notes(ctx)

    assert [%{"content" => "body a"}, bad, %{"content" => "body c"}] = notes
    assert bad["found"]
    assert bad["error"] =~ "could not open"
    refute Map.has_key?(bad, "content")
  end

  test "pushing the file again repairs the note and delivers it", ctx do
    damage!(ctx.b.id, "content_ct")
    {:ok, %{changes: first}} = Notes.list_changes_by_seq(ctx.user, ctx.vault, 0)
    head = first |> Enum.map(& &1.seq) |> Enum.max()

    {:ok, _} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => "F/b.md", "content" => "again"},
        actor: "api"
      )

    {:ok, %{changes: changes}} = Notes.list_changes_by_seq(ctx.user, ctx.vault, head)
    assert [%{content: "again"} = row] = changes
    refute Map.has_key?(row, :unreadable)
  end
end
