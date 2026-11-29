# Phase 2, on NEW (M), before its writes: the real note_name data migration
# to done through the runner's entry point, as prod has it (note_name v1
# done). Each pass starts the BackfillNoteNames chain when none is in
# flight; the chain closes the ledger itself after one clean walk (hops 45 s
# apart). Then the read gate's cached ledger read is dropped, so
# Location.on?/0 reads the row again.
alias Engram.DataMigrations, as: DM
alias Engram.Workers.DataMigrationsRunner, as: Runner

nn = Engram.DataMigrations.NoteName

Enum.reduce_while(1..60, nil, fn i, _ ->
  r = Runner.run(nn)
  IO.puts("NOTE_NAME pass #{i}: #{inspect(r)}")
  if DM.completed_at(nn.name(), nn.version()), do: {:halt, nil}, else: (Process.sleep(5_000); {:cont, nil})
end)

Engram.Cache.evict_local(:note_name, :done)
IO.puts("NOTE_NAME_DONE=#{DM.completed_at(nn.name(), nn.version()) != nil}")
IO.puts("NAME_READS=#{Engram.Notes.Location.on?()}")
