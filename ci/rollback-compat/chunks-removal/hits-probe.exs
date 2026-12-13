# Phase 2 on NEW (R4, the control) and phase 3 on OLD (twice: with the
# grants as booted, then with SELECT on chunks revoked): search's Postgres
# half over the chunk notes' points. The point ids are derived from (path,
# position) as new-index.exs derives them, positions 0 to 127, so finding
# them reads no chunk table; an id R4 never wrote matches no row. The hits
# come from the node's own Notes.search_hits_by_qdrant_points/2 and
# note_ids_by_qdrant_points/2 (on OLD through ChunkRows.source/0). A raise
# fails the rpc.
#
#   POINTS_READ=<ChunkRows.points?/0 on OLD | removed on R4>
#   HITS <path> hits=<n> term=<n> note_ids=<n> stale=<n>
#   HIT <path> <point id> <sha256 of the hit text>
#   CHUNKS_SELECT=app=<ok|denied|error:..> maintenance=<ok|denied|error:..>
# CHUNKS_SELECT is a plain `SELECT count(*) FROM chunks` on each login's
# pool, after the hit reads: denied shows the revoke binds both logins.
alias Engram.{Notes, Repo}
alias Engram.Accounts.User
alias Engram.Vaults.Vault

term = "quillvortex2824"
paths = ["r4-alpha.md", "r4-beta.md", "r4-decoy.md"]

point_id = fn path, pos ->
  <<b::binary-16, _::binary>> = :crypto.hash(:sha256, "rbc chunks-removal #{path} #{pos}")
  {:ok, id} = Ecto.UUID.load(b)
  id
end

rows = Engram.Indexing.ChunkRows
_ = Code.ensure_loaded(rows)

IO.puts(
  "POINTS_READ=#{if function_exported?(rows, :points?, 0), do: apply(rows, :points?, []), else: "removed"}"
)

[vault] = Repo.cross_tenant(fn -> Repo.maintenance().all(Vault) end)
user = Repo.cross_tenant(fn -> Repo.maintenance().get!(User, vault.user_id) end)
sha = &Base.encode16(:crypto.hash(:sha256, &1), case: :lower)

for path <- paths do
  {:ok, note} = Notes.get_note(user, vault, path)
  ids = for pos <- 0..127, do: point_id.(path, pos)
  {:ok, hits} = Notes.search_hits_by_qdrant_points(user, ids)
  served = for {id, %{text: text}} when is_binary(text) <- hits, do: {id, text}
  mapped = Notes.note_ids_by_qdrant_points(user, ids)

  IO.puts(
    "HITS #{path} hits=#{map_size(hits)} " <>
      "term=#{Enum.count(served, fn {_, t} -> String.contains?(t, term) end)} " <>
      "note_ids=#{Enum.count(mapped, fn {_, n} -> to_string(n) == to_string(note.id) end)} " <>
      "stale=#{Enum.count(hits, fn {_, h} -> Map.get(h, :stale) == true end)}"
  )

  for {id, text} <- served, do: IO.puts("HIT #{path} #{id} #{sha.(text)}")
end

select = fn repo ->
  case repo.query("SELECT count(*) FROM chunks") do
    {:ok, _} -> "ok"
    {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} -> "denied"
    {:error, e} -> "error:#{inspect(e.__struct__)}"
  end
end

IO.puts("CHUNKS_SELECT=app=#{select.(Repo)} maintenance=#{select.(Repo.maintenance())}")
