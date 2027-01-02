defmodule Engram.KeywordIndex.StatsTest do
  use Engram.DataCase, async: true

  alias Engram.KeywordIndex.Stats
  alias Engram.Notes.ChunkPoint
  alias Engram.Repo

  setup do
    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)
    note = insert(:note, user: user, vault: vault)
    %{user: user, vault: vault, note: note}
  end

  test "returns the default when the vault has no indexed chunks",
       %{user: user, vault: vault} do
    assert Stats.avgdl(user.id, vault.id) == 100.0
  end

  test "averages token_count across the vault's chunks", %{user: u, vault: v, note: n} do
    for {pos, tc} <- [{0, 10}, {1, 20}, {2, 30}] do
      Repo.insert!(
        %ChunkPoint{
          position: pos,
          char_start: 0,
          char_end: 1,
          token_count: tc,
          point_id: Ecto.UUID.generate(),
          note_id: n.id,
          user_id: u.id
        },
        skip_tenant_check: true
      )
    end

    # As every chunk writer does.
    _ = Engram.Indexing.ChunkRows.recount!([n.id])
    assert Stats.avgdl(u.id, v.id) == 20.0
  end
end
