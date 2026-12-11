# Phase 1, on OLD (R4, the rollback target of R5): the chunk ledgers as SaaS
# has them. The copy ledger (chunk_points_backfill) is done and the
# write-stop latch (chunks_write_stopped, set on prod 2026-12-08) is set, so
# R4's ChunkRows.copied?/0 is true and it touches `chunks` nowhere.
alias Engram.DataMigrations, as: DM
alias Engram.Indexing.ChunkRows

:ok = DM.mark_done("chunk_points_backfill", 1)
:ok = DM.mark_done("chunks_write_stopped", 1)
:ok = ChunkRows.forget_copied()

IO.puts("COPIED=#{ChunkRows.copied?()}")
