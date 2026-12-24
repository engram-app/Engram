defmodule Engram.Accounts.Export.EntryNames do
  @moduledoc """
  Safe, unique file names inside one export zip.

  Every path goes through `Engram.Notes.PathSanitizer.sanitize/1` (relative, no
  `..`, no characters a file system refuses). Names are compared as macOS and
  Windows compare them, ignoring case and Unicode form, so no file overwrites
  another when the zip is unpacked:

    * a second file at a taken name gets ` (2)`, ` (3)`, ... before its extension;
    * a folder named like a file already in the zip gets ` (folder)`.

  Holds one 32-byte digest per file and folder, never the names, in a private
  ETS table that dies with the calling process (or at `close/1`).
  """

  alias Engram.Notes.PathSanitizer

  @max_segment 255

  @opaque t :: :ets.table()

  @spec new() :: t()
  def new, do: :ets.new(__MODULE__, [:set, :private])

  @spec close(t()) :: true
  def close(names), do: :ets.delete(names)

  @doc "The name to store the file at `path` under. Never returns the same name twice."
  @spec place(t(), String.t()) :: String.t()
  def place(names, path) do
    {folders, [file]} = path |> segments() |> Enum.split(-1)
    parent = Enum.reduce(folders, "", &folder(names, &1, &2))
    file(names, parent, file, 1)
  end

  defp segments(path) do
    path
    |> String.replace_invalid("_")
    |> String.replace(~r/[[:cntrl:]]/u, "")
    |> PathSanitizer.sanitize()
    |> String.split("/", trim: true)
    |> case do
      [] -> ["Untitled"]
      segments -> segments
    end
  end

  defp folder(names, segment, parent) do
    full = join(parent, segment)

    if :ets.lookup(names, key(full)) == [{key(full), :file}] do
      folder(names, suffix(segment, "", " (folder)"), parent)
    else
      :ets.insert(names, {key(full), :folder})
      full
    end
  end

  defp file(names, parent, name, n) do
    full = join(parent, numbered(name, n))

    if :ets.insert_new(names, {key(full), :file}),
      do: full,
      else: file(names, parent, name, n + 1)
  end

  defp numbered(name, 1), do: name

  defp numbered(name, n) do
    ext = Path.extname(name)
    suffix(String.replace_suffix(name, ext, ""), ext, " (#{n})")
  end

  defp suffix(stem, ext, tag),
    do:
      PathSanitizer.truncate_segment(stem, max(@max_segment - byte_size(tag <> ext), 1)) <>
        tag <> ext

  defp join("", name), do: name
  defp join(parent, name), do: parent <> "/" <> name

  defp key(full), do: :crypto.hash(:sha256, full |> String.normalize(:nfc) |> String.downcase())
end
