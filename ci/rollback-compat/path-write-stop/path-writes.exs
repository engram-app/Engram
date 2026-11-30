# Phase 2, on NEW (N): release N's keyless write gate and its three inputs
# (Engram.Notes.PathWrites). STOP false means N still writes paths and the
# pair proves nothing.
alias Engram.Notes.PathWrites

IO.puts("PATH_WRITE_STOP=#{PathWrites.stop?()}")
IO.puts("FLAG=#{inspect(Engram.ServiceConfig.get(:path_write_stop, true))}")
IO.puts("FLOORS=#{PathWrites.floors?()}")
IO.puts("DB_READY=#{PathWrites.db_ready?()}")
IO.puts("FLAGS_SOURCE=#{inspect(Application.get_env(:engram, :service_flags))}")
