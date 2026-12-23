defmodule EngramWeb.FeedUnreadableBodyTest do
  # One note that does not open must not fail the catch-up page: the client
  # would ask for the same page again and the vault would never catch up.
  use EngramWeb.ChannelCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.{Attachments, Crypto, Fixtures, KeylessNotes, Notes, Repo, Sync, Vaults}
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

  defp damage!(id, column) do
    table = if column == "content_ct", do: "note_bodies", else: "notes"
    key = if column == "content_ct", do: "note_id", else: "id"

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
    Engram.MCP.Handlers.handle("get_notes", ctx.user, ctx.vault, %{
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

    for error <- [:throttled, :access_denied, :key_not_found, :timeout] do
      test "KMS answers #{error}", ctx do
        damage!(ctx.b.id, "content_ct")
        Mox.stub(Engram.AwsKmsMock, :decrypt, fn _, _ -> {:error, unquote(error)} end)

        # A blob only KMS unwraps.
        Repo.query!("UPDATE users SET encrypted_dek = decode('aa01ff', 'hex') WHERE id = $1", [
          Ecto.UUID.dump!(ctx.user.id)
        ])

        :ok = DekCache.invalidate(ctx.user.id)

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
      {:ok, _} =
        Attachments.upsert_attachment(ctx.user, ctx.vault, %{
          "path" => "F/x.png",
          "content_base64" => Base.encode64("x")
        })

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

  test "MCP get_notes answers the others", ctx do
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
