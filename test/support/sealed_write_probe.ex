defmodule Engram.SealedWriteProbe do
  @moduledoc """
  Watches every query of the suite for a write of a sealed or keyed column made
  by a job, a data migration, a channel or a request without the rotation's
  write gate (`Engram.Crypto.RotationGate.gated/1`), and fails the suite.

  Such a write can commit behind a key rotation's sweep, and the row is then
  unreadable for good (#3198). A read of the source cannot tell: the write is
  often several calls below the job. This sees the statement itself.

  A write that is safe without the gate is listed in `@safe`, by the module
  that starts it, with what protects it. Direct calls from a test are ignored.

  It does not see: a write from a room process or a Task (no job or request on
  its stack), one through the maintenance repo, and one in a plain
  `Repo.transaction` under `gated/1`, whose lock only a tenant transaction takes.
  """

  # Quoted (Ecto) or not (raw SQL).
  @sealed ~r/\b[a-z_]*(?:_ciphertext|_ct|_nonce|_hmac|slice_sum|name_key|wrapped_file_key)\b|\b(?:INTO|UPDATE) "?(?:note_attrs|name_terms|frontmatter_keys)\b/
  @write ~r/\b(?:INSERT INTO|UPDATE) "?([a-z_]+)/

  # {entry module, table} => what keeps the write from landing behind a sweep.
  @safe %{
    {"Engram.Workers.BackfillNoteNames", "notes"} => "compares the nonce it read",
    {"Engram.Workers.BackfillNoteNames", "attachments"} => "compares the nonce it read",
    {"Engram.Workers.BackfillNoteNames", "folders"} => "compares the nonce it read",
    {"Engram.Workers.BackfillLinkKeys", "note_links"} => "compares the ciphertext it read",
    {"Engram.Workers.BackfillLinkKeys", "attachments"} => "compares the ciphertext it read",
    {"Engram.Workers.BackfillNameTerms", "name_terms"} => "compares the name hash it read",
    {"Engram.Workers.ReencodeEnvelopes", "notes"} => "compares the ciphertext it read",
    {"Engram.Workers.ReencodeEnvelopes", "crdt_update_log"} => "compares the ciphertext it read",
    {"Engram.Workers.ReencodeEnvelopes", "vault_index_states"} =>
      "compares the ciphertext it read",
    {"Engram.Workers.ReencodeEnvelopes", "vault_index_update_log"} =>
      "compares the ciphertext it read",
    {"Engram.Workers.OrphanSweep", "chunk_points"} =>
      "only clears fingerprints to NULL, which no key has to open",
    {"Engram.Workers.TrashPurgeNote", "notes"} => "only clears columns (HardDelete @strip)",
    {"Engram.Workers.TrashPurgeOwner", "notes"} => "only clears columns (HardDelete @strip)",
    {"Engram.Workers.ReencodeEnvelopes", "note_bodies"} =>
      "in one transaction with the nonce compare on notes",
    {"Engram.DataMigrations.NotePathBlank", "notes"} => "only clears columns",
    {"Engram.DataMigrations.NoteSizes", "note_bodies"} =>
      "sets content_ct to itself, under a row lock",
    {"Engram.DataMigrations.FolderTable", "folders"} =>
      "gated/3: row lock on the user until commit, and dek_version compared",
    {"Engram.DataMigrations.RootRefs", "folders"} =>
      "FolderTable.gated/3: row lock on the user until commit, and dek_version compared"
  }

  # What tests build their rows with; no code in lib/ calls it.
  @test_writers ["Engram.FactoryRepo", "Engram.Fixtures"]

  # Steps of a gated job that tests call by themselves. In the job, a frame of
  # the job is outside them, so the write is still seen if the job's gate goes.
  @steps [
    {"Engram.Workers.FinalizeRevision", "finalize_one"},
    {"Engram.Workers.BackfillCrdtState", "write_seed"},
    {"Engram.DataMigrations.NoteMeta", "write"}
  ]

  def attach do
    # The default depth (8) ends inside Ecto.
    :erlang.system_flag(:backtrace_depth, 200)
    :ets.new(__MODULE__, [:set, :public, :named_table])
    :ok = :telemetry.attach(__MODULE__, [:engram, :repo, :query], &__MODULE__.check/4, nil)

    ExUnit.after_suite(fn _ ->
      case found() do
        [] ->
          :ok

        found ->
          IO.puts(:stderr, "\nSealed columns written without RotationGate.gated/1 or run/1:")
          Enum.each(found, &IO.puts(:stderr, "  " <> &1))
          IO.puts(:stderr, "Gate the write, or list it in #{inspect(__MODULE__)}.")
          System.at_exit(fn _ -> exit({:shutdown, 1}) end)
      end
    end)
  end

  def found, do: __MODULE__ |> :ets.tab2list() |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  @doc false
  def check(_event, _measurements, %{query: query}, _config) do
    if not Process.get(:engram_write_gate, false) and sealed_write?(query), do: note(query)
  end

  @doc "Does the statement set a sealed or keyed column? One only in its WHERE does not count."
  def sealed_write?(query), do: sealed_writes(query) != []

  # `{table, column}` of each write in the statement that sets a sealed column.
  # A write runs from its keyword (a CTE may read sealed columns first) to its
  # WHERE.
  defp sealed_writes(query) do
    if query =~ ~r/^\s*(INSERT|UPDATE|WITH)\b/ do
      for write <- Regex.split(~r/(?=\b(?:INSERT INTO|UPDATE) "?[a-z])/, query),
          [_, table] <- [Regex.run(@write, write)],
          [column | _] <- [Regex.run(@sealed, hd(String.split(write, ~r/\s(WHERE|RETURNING)\s/)))],
          do: {table, column}
    else
      []
    end
  end

  defp note(query) do
    {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)
    ours = for {m, f, _, _} <- stack, name = inspect(m), name =~ ~r/^Engram/, do: {name, f}
    [{table, column} | _] = sealed_writes(query)

    with {entry, from} <- ours |> Enum.reverse() |> Enum.find(&entry?/1),
         # `-write/5-fun-1-`, a block of `write`, counts as `write`.
         from = Regex.replace(~r"^-([^/]+)/.*", to_string(from), "\\1"),
         false <- {entry, from} in @steps,
         false <- Map.has_key?(@safe, {entry, table}),
         {writer, fun} =
           Enum.find(ours, fn {name, _} -> name not in ["Engram.Repo", inspect(__MODULE__)] end),
         # A test's own write from a hook inside the job (a staged race).
         false <- String.ends_with?(writer, "Test") or writer in @test_writers do
      :ets.insert(
        __MODULE__,
        {"#{entry}.#{from} writes #{table} (#{column}) in #{writer}.#{fun}"}
      )
    end
  end

  defp entry?({name, fun}) do
    not String.ends_with?(name, "Test") and
      (name =~ ~r/^Engram\.(Workers|DataMigrations)\./ or
         (name =~ ~r/^EngramWeb\./ and fun in [:handle_in, :handle_info, :join, :call, :action]))
  end
end
