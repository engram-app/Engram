# Phase 1, on OLD (a rollback target of R4): the chunk ledgers as SaaS has
# them. The copy ledger (chunk_points_backfill) is done, and the write-stop
# latch (chunks_write_stopped, set on prod by 0.108.0 on 2026-12-08) is set,
# so OLD's readers (ChunkRows.source/0, table/0) are on chunk_points. Both
# are what an operator or the first write stop would write. `mode` is bound
# by the workflow (prod only: hooks.sh refuses selfhost).
alias Engram.DataMigrations, as: DM
alias Engram.Indexing.ChunkRows

cp = Engram.DataMigrations.ChunkPoints
:ok = DM.mark_done(cp.name(), cp.version())
:ok = DM.mark_done("chunks_write_stopped", 1)
_ = ChunkRows.forget_points()

IO.puts("CHUNK_POINTS_DONE=#{DM.done?(cp.name(), cp.version())}")
IO.puts("LATCH=#{DM.done?("chunks_write_stopped", 1)}")
IO.puts("POINTS_READ=#{ChunkRows.points?()}")
