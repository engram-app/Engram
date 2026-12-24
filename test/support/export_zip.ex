defmodule Engram.Test.ExportZip do
  @moduledoc "Reads back what an account export stored, as the user's unzip would."

  alias Engram.Accounts.Export.Store

  @doc "`%{name => bytes}` of the archive `entry` names. Fails on a duplicate name."
  def files(entry) do
    # `:zip` skips nothing silently here: every member comes back or it errors.
    {:ok, files} = :zip.unzip(bytes(entry), [:memory])
    names = Enum.map(files, &elem(&1, 0))
    true = names == Enum.uniq(names)
    Map.new(files, fn {name, bytes} -> {List.to_string(name), bytes} end)
  end

  @doc "The archive's bytes, through the reader the download uses."
  def bytes(entry) do
    entry
    |> Store.stream()
    |> Enum.map(fn {:ok, chunk} -> chunk end)
    |> IO.iodata_to_binary()
  end

  @doc "Empties the in-memory store, so a test sees only what it wrote."
  def reset_storage do
    Engram.Storage.InMemory.ensure_table()

    for table <- [:engram_test_storage_in_memory, :engram_test_storage_in_memory_multipart],
        :ets.whereis(table) != :undefined,
        do: :ets.delete_all_objects(table)

    :ok
  end

  @doc "Every stored key that belongs to an export (test inspection)."
  def stored_keys do
    for {key, _} <- :ets.tab2list(:engram_test_storage_in_memory), key =~ "exports/", do: key
  end

  @doc "Every open multipart upload (test inspection)."
  def open_uploads do
    for {{:multipart, key, id}, _} <- :ets.tab2list(:engram_test_storage_in_memory_multipart),
        do: {key, id}
  end
end
