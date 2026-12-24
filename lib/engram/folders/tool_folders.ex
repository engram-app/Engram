defmodule Engram.Folders.ToolFolders do
  @moduledoc """
  Folder names only developer tools use (dependency trees, caches). An empty
  folder in one is never something a person made for their notes, and one
  project holds thousands: a single import left 56k of them (2026-12-23).

  Refuses explicit folder creates only (`Engram.Folders.create_markers/4`).
  Notes and files under such a name still sync, and undo still restores. The
  ones stored before go with `Engram.Workers.ToolFolderCleanup`.

  The Obsidian plugin applies the same names before it uploads, plus ones that
  need a file as proof (`target` beside `Cargo.toml`), in
  `src/machine-folders.ts`. The server sees a name with no files around it, so
  it holds only the unambiguous ones. This list is for older plugins and other
  clients: a name missing here costs folder rows, never a note.
  """

  @names MapSet.new(~w(
    node_modules bower_components jspm_packages __pycache__ __pypackages__
    .venv .tox .nox .mypy_cache .pytest_cache .ruff_cache .ipynb_checkpoints
    .gradle .cargo .terraform .next .nuxt .svelte-kit .turbo .parcel-cache
    .angular .dart_tool .nyc_output .pnpm-store .cache
  ))

  @doc "Whether `path` is, or is in, a folder only a tool makes. Case counts, as in
  the plugin: a tool never writes `Node_Modules`, a person might."
  @spec in_tool_folder?(String.t()) :: boolean()
  def in_tool_folder?(path), do: root(path) != nil

  @doc """
  The topmost tool folder on `path` and its name:
  `{"app/node_modules", "node_modules"}` for `app/node_modules/x`, else nil.
  """
  @spec root(String.t()) :: {String.t(), String.t()} | nil
  def root(path) do
    segments = String.split(path, "/")

    case Enum.find_index(segments, &MapSet.member?(@names, &1)) do
      nil ->
        nil

      i ->
        {segments |> Enum.take(i + 1) |> Enum.join("/"), Enum.at(segments, i)}
    end
  end
end
