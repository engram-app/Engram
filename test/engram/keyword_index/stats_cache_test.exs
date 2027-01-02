defmodule Engram.KeywordIndex.StatsCacheTest do
  @moduledoc """
  avgdl is cached per vault: every EmbedNote job previously ran
  `SELECT avg(token_count)` over the vault's whole chunk set, making initial
  indexing of a large vault O(N^2) in DB row visits. BM25 length-norm is a
  soft signal (the #605 re-normalize worker handles drift), so a stale value
  inside the TTL is harmless.
  """
  use Engram.DataCase, async: true

  alias Engram.KeywordIndex.Stats
  alias Engram.Notes.ChunkPoint

  setup do
    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp insert_chunk!(user, _vault, note, position, token_count) do
    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.insert!(%ChunkPoint{
          note_id: note.id,
          user_id: user.id,
          position: position,
          char_start: 0,
          char_end: 10,
          token_count: token_count,
          point_id: Ecto.UUID.generate()
        })

        # As every chunk writer does.
        _ = Engram.Indexing.ChunkRows.recount!([note.id])
      end)
  end

  test "second read is served from cache, not recomputed", %{user: user, vault: vault} do
    {:ok, note} =
      Engram.Notes.upsert_note(user, vault, %{"path" => "a.md", "content" => "# A"}, actor: "api")

    insert_chunk!(user, vault, note, 0, 100)
    insert_chunk!(user, vault, note, 1, 200)

    assert Stats.avgdl(user.id, vault.id) == 150.0

    # Change the underlying data; a cached read must NOT see it yet.
    insert_chunk!(user, vault, note, 2, 700)
    assert Stats.avgdl(user.id, vault.id) == 150.0
  end

  test "evict/1 forces a recompute", %{user: user, vault: vault} do
    {:ok, note} =
      Engram.Notes.upsert_note(user, vault, %{"path" => "b.md", "content" => "# B"}, actor: "api")

    insert_chunk!(user, vault, note, 0, 100)
    assert Stats.avgdl(user.id, vault.id) == 100.0

    insert_chunk!(user, vault, note, 1, 300)
    :ok = Engram.Cache.evict_local(:avgdl, vault.id)
    assert Stats.avgdl(user.id, vault.id) == 200.0
  end

  test "empty vault default is returned and cached", %{user: user, vault: vault} do
    assert Stats.avgdl(user.id, vault.id) == 100.0
  end
end
