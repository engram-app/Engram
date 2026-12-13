# Phase 3, on OLD (R4) after R5 dropped `chunks`: every R4 path that could
# still name the table. A raise fails the rpc.
#
#   COPIED=<ChunkRows.copied?/0>
#   RETIRE=<ok | error:...>  retire!/1 on a live note, in its tenant
#   COPY_ENABLED=<DataMigrations.ChunkPoints.enabled?/0>
#   RLS=<TenancyGuard.enforcement/0>
alias Engram.Indexing.ChunkRows
alias Engram.Repo

IO.puts("COPIED=#{ChunkRows.copied?()}")

retire =
  case Repo.query!(
         "SELECT id, user_id FROM notes WHERE deleted_at IS NULL AND kind = 'note' LIMIT 1",
         [],
         skip_tenant_check: true
       ).rows do
    [[id, user_id]] ->
      try do
        Repo.with_tenant!(Ecto.UUID.load!(user_id), fn ->
          ChunkRows.retire!([Ecto.UUID.load!(id)])
        end)

        "ok"
      rescue
        e -> "error:" <> Engram.Logger.Metadata.safe_reason(e)
      end

    [] ->
      "error:no live note"
  end

IO.puts("RETIRE=#{retire}")
IO.puts("COPY_ENABLED=#{Engram.DataMigrations.ChunkPoints.enabled?()}")
IO.puts("RLS=#{Engram.Repo.TenancyGuard.enforcement()}")
