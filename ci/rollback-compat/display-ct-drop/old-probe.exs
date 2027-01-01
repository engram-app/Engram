# Phase 3, on OLD after NEW dropped chunk_points.display_ct: the struct select
# and the search read of a chunk row. A raise fails the rpc.
#
#   ROWS=<ChunkPoint structs read in their tenant>
#   HITS=<search hits read by point id>
alias Engram.Notes.ChunkPoint
alias Engram.Repo

# Cross-tenant, so on the maintenance pool where there is one (prod shape).
%{rows: [[point, user_id]]} =
  Repo.maintenance().query!("SELECT point_id, user_id FROM chunk_points LIMIT 1", [],
    skip_tenant_check: true
  )

point = Ecto.UUID.load!(point)
user = Repo.get!(Engram.Accounts.User, Ecto.UUID.load!(user_id), skip_tenant_check: true)

rows = Repo.with_tenant!(user.id, fn -> Repo.all(ChunkPoint) end)
IO.puts("ROWS=#{length(rows)}")

{:ok, hits} = Engram.Notes.search_hits_by_qdrant_points(user, [point])
IO.puts("HITS=#{map_size(hits)}")
