# Phase 2 on NEW (control) and phase 3 on OLD: search's Postgres half over
# the chunk notes' points. The point ids come from chunk_points (the twin,
# which 0.106.0 never reads); the hits come from the node's own
# Notes.search_hits_by_qdrant_points/2 and note_ids_by_qdrant_points/2, which
# on 0.106.0 take `chunks` as the existence check. A raise fails the rpc.
#
#   HITS <path> points=<n> hits=<n> term=<n> note_ids=<n> chunks=<n>
#   HIT <path> <point id> <sha256 of the hit text>
import Ecto.Query

alias Engram.{Notes, Repo}
alias Engram.Accounts.User
alias Engram.Notes.{Chunk, ChunkPoint}
alias Engram.Vaults.Vault

term = "zephyrquartz107"
paths = ["chunks-alpha.md", "chunks-beta.md", "chunks-gone.md"]

[vault] = Repo.cross_tenant(fn -> Repo.maintenance().all(Vault) end)
user = Repo.cross_tenant(fn -> Repo.maintenance().get!(User, vault.user_id) end)
sha = &Base.encode16(:crypto.hash(:sha256, &1), case: :lower)

for path <- paths do
  {:ok, note} = Notes.get_note(user, vault, path)

  {:ok, {ids, chunks}} =
    Repo.with_tenant(user.id, fn ->
      {Repo.all(from(p in ChunkPoint, where: p.note_id == ^note.id, select: p.point_id),
         skip_tenant_check: true
       ),
       Repo.one(from(c in Chunk, where: c.note_id == ^note.id, select: count()),
         skip_tenant_check: true
       )}
    end)

  ids = Enum.map(ids, &to_string/1)
  {:ok, hits} = Notes.search_hits_by_qdrant_points(user, ids)
  served = for {id, %{text: text}} when is_binary(text) <- hits, do: {id, text}
  mapped = Notes.note_ids_by_qdrant_points(user, ids)

  IO.puts(
    "HITS #{path} points=#{length(ids)} hits=#{map_size(hits)} " <>
      "term=#{Enum.count(served, fn {_, t} -> String.contains?(t, term) end)} " <>
      "note_ids=#{Enum.count(mapped, fn {_, n} -> to_string(n) == to_string(note.id) end)} chunks=#{chunks}"
  )

  for {id, text} <- served, do: IO.puts("HIT #{path} #{id} #{sha.(text)}")
end
