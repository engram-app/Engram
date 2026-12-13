defmodule Engram.Test.NonVaultPaths do
  @moduledoc """
  The note paths every write entry point must refuse, and vault names it must
  still accept, in one place. Mirrors the plugin's `isVaultPath` cases
  (Engram-obsidian `tests/vault-path.test.ts`).

  Newer Obsidian (1.14+) opens a .md from outside the vault in place with a URL
  path (`file:///Users/a/n.md`, `file:/Users/a/n.md` once normalized). The
  server used to clean it into `file/Users/a/n.md`, which synced back into the
  vault and let the plugin move the user's real outside file into it.
  """

  @doc "Paths outside the vault: a URL scheme, absolute, a drive, or `..`."
  def rejected,
    do: ["file:/Users/a/n.md", "file:///x", "/abs/x.md", "C:\\x.md", "../x.md", "a/../b.md"]

  @doc "`{input, stored}`: vault paths, stored as `PathSanitizer.sanitize/1` cleans them."
  def allowed,
    do: [
      {"plain/n.md", "plain/n.md"},
      {"notes/a:b.md", "notes/ab.md"},
      {"App: ideas.md", "App ideas.md"},
      {"File: taxes.md", "File taxes.md"}
    ]
end
