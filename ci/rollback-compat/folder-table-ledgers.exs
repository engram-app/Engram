# Phase 1, on OLD (release J or K, before any seed): close FolderTable, the
# ledger explicit listings wait on (Rows.explicit_reads?/0), so the writers
# take the marker stop path as in prod and write no markers (J and K cannot
# delete one: they retired FolderMarkerDelete). `mode` is bound by the workflow.
#
# Then close NoteName, as prod has it: names on (Location.on?/0) is what lets
# a folder with notes under it move (Folders.WriteStop.on?/0). Left to the
# @reboot runner it races the seed: NEW renamed "Legacy" (two notes) about
# one second after its boot, before its runner reached note_name, and since
# 0.110.0 (#2816) a move that cannot be served is refused, not cascaded:
# REST 503 `folder_unavailable` (rollback-compat run 48513961757).
alias Engram.DataMigrations, as: DM
alias Engram.Workers.DataMigrationsRunner, as: Runner

# Done in prod; its heal needs the vector store this stack lacks.
nps = Engram.DataMigrations.NotePayloadStamps
:ok = DM.mark_done(nps.name(), nps.version())

# Runner passes of `mod` until its ledger is done (30 tries, 2 s apart).
close = fn mod, label ->
  Enum.reduce_while(1..30, nil, fn i, _ ->
    r = Runner.run(mod)
    IO.puts("LEDGERS pass #{i}: #{label}=#{inspect(r)}")

    if DM.done?(mod.name(), mod.version()),
      do: {:halt, nil},
      else:
        (
          Process.sleep(2_000)
          {:cont, nil}
        )
  end)

  DM.done?(mod.name(), mod.version())
end

ft = Engram.DataMigrations.FolderTable
nn = Engram.DataMigrations.NoteName
ft_done = close.(ft, "folder_table")
nn_done = close.(nn, "note_name")

Engram.Cache.evict_local(:explicit_folders, :done)
# Location.on?/0 caches "not done" for a minute; drop it before reading.
location = Engram.Notes.Location
Code.ensure_loaded(location)
if function_exported?(location, :forget_done, 1), do: apply(location, :forget_done, [nn.name()])

IO.puts("LEDGERS_DONE=#{ft_done}")
IO.puts("NOTE_NAME_DONE=#{nn_done}")
IO.puts("EXPLICIT_READS=#{Engram.Folders.Rows.explicit_reads?()}")
# The module is gone from the releases that never write a marker.
stop = Engram.Folders.MarkerStop
IO.puts("MARKER_STOP=#{not Code.ensure_loaded?(stop) or stop.on?()}")
IO.puts("NAMES_ON=#{location.on?()}")
