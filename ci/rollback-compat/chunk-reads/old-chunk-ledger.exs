# Phase 1, on OLD (0.106.0): the prod shape closes chunk_points_backfill as
# prod has it (the flag is on in prod and the backfill finished), so 0.107.0
# reads chunk_points there. selfhost keeps it open (flag off, as shipped), so
# 0.107.0 reads chunks. `mode` is bound by the workflow.
alias Engram.DataMigrations, as: DM

cp = Engram.DataMigrations.ChunkPoints
if mode == "prod", do: :ok = DM.mark_done(cp.name(), cp.version())
IO.puts("CHUNK_POINTS_DONE=#{DM.done?(cp.name(), cp.version())}")
