defmodule Engram.IndexingFlagRebuildTest do
  # Moved from the deleted ReindexKeyword test (#1477): re-enqueuing a rebuild
  # is a silent no-op unless the hashes AND the chunk reuse markers are cleared.
  use Engram.DataCase, async: false

  alias Engram.Indexing
  alias Engram.Notes.{Chunk, ChunkPoint}
  alias Engram.Repo

  test "flag_notes_for_rebuild/2 clears embed_hash and chunk context_hmac, keeps dense_indexed_hash" do
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)

    note =
      insert(:note,
        user: user,
        vault: vault,
        content_hash: "same",
        embed_hash: "same",
        dense_indexed_hash: "same"
      )

    chunk =
      Repo.insert!(
        %Chunk{
          note_id: note.id,
          user_id: user.id,
          vault_id: vault.id,
          position: 0,
          char_start: 0,
          char_end: 10,
          qdrant_point_id: Ecto.UUID.generate(),
          context_hmac: "reuse-me"
        },
        skip_tenant_check: true
      )

    assert 1 ==
             Repo.with_tenant!(user.id, fn -> Indexing.flag_notes_for_rebuild([note.id], Repo) end)

    assert is_nil(Repo.get!(Chunk, chunk.id, skip_tenant_check: true).context_hmac)

    reloaded = Engram.Fixtures.raw_note!(note.id)
    assert is_nil(reloaded.embed_hash)
    # The marker EmbedNote reads to run this rebuild unmetered.
    assert reloaded.dense_indexed_hash == "same"
  end

  # Step 1 of retiring `chunks`: every clear of `chunks.context_hmac` clears
  # the `chunk_points` twin in the same transaction, so the copy a later
  # release reads never keeps a marker whose point is gone.
  describe "chunk_points.context_hmac dual-write" do
    setup do
      {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
      vault = insert(:vault, user: user)
      note = insert(:note, user: user, vault: vault, content_hash: "same", embed_hash: "same")
      {chunk, point} = twin!(note, "reuse-me")
      %{user: user, vault: vault, note: note, chunk: chunk, point: point}
    end

    test "flag_notes_for_rebuild/2 clears the chunk_points twin", ctx do
      Repo.with_tenant!(ctx.user.id, fn ->
        Indexing.flag_notes_for_rebuild([ctx.note.id], Repo)
      end)

      assert is_nil(Repo.get!(Chunk, ctx.chunk.id, skip_tenant_check: true).context_hmac)

      assert is_nil(
               Repo.get!(ChunkPoint, ctx.point.point_id, skip_tenant_check: true).context_hmac
             )
    end

    test "forget_chunk_reuse_for_user/1 clears the chunk_points twin", ctx do
      assert :ok = Indexing.forget_chunk_reuse_for_user(ctx.user.id)

      assert is_nil(Repo.get!(Chunk, ctx.chunk.id, skip_tenant_check: true).context_hmac)

      assert is_nil(
               Repo.get!(ChunkPoint, ctx.point.point_id, skip_tenant_check: true).context_hmac
             )
    end

    test "a clear leaves another note's twin alone", ctx do
      other = insert(:note, user: ctx.user, vault: ctx.vault)
      {_chunk, point} = twin!(other, "keep-me")

      Repo.with_tenant!(ctx.user.id, fn ->
        Indexing.flag_notes_for_rebuild([ctx.note.id], Repo)
      end)

      assert Repo.get!(ChunkPoint, point.point_id, skip_tenant_check: true).context_hmac ==
               "keep-me"
    end
  end

  defp twin!(note, hmac) do
    point_id = Ecto.UUID.generate()

    chunk =
      Repo.insert!(
        %Chunk{
          note_id: note.id,
          user_id: note.user_id,
          vault_id: note.vault_id,
          position: 0,
          char_start: 0,
          char_end: 10,
          qdrant_point_id: point_id,
          context_hmac: hmac
        },
        skip_tenant_check: true
      )

    point =
      Repo.insert!(
        %ChunkPoint{
          point_id: point_id,
          note_id: note.id,
          user_id: note.user_id,
          position: 0,
          context_hmac: hmac
        },
        skip_tenant_check: true
      )

    {chunk, point}
  end
end
