defmodule Engram.Notes.PathSanitizer do
  @moduledoc """
  Sanitizes note paths for safe filesystem and database storage.

  Rules applied (in order), repeated until the path stops changing so that
  `sanitize(sanitize(x)) == sanitize(x)`:
  1. Strip null bytes
  2. URL-decode percent-encoded characters (catches %2F traversal tricks)
  3. Strip illegal filesystem chars: \\ : * ? < > " |
  4. Split on `/`, process each segment independently
  5. Drop traversal segments (`..`) and no-op segments (`.`, empty)
  6. Strip leading/trailing spaces per segment
  7. Collapse multiple spaces within a segment
  8. Truncate each segment to 255 bytes (filesystem limit)
  9. Rejoin remaining segments

  Idempotence matters because callers re-sanitize: `sanitize_target/1` checks a
  move target, then the per-item mover sanitizes each joined path again. With a
  single pass `%252e%252e` cleared the first check as `%2e%2e` and became `..`
  on the second. After `@max_decode_passes` passes that still change the path
  (a deeply nested encoding), every `%` is dropped so no further decode can
  happen; without `%` each changing pass only shortens the path, so it ends.
  """

  # Characters illegal on iOS, Android, and Windows filesystems
  @illegal_chars ~r/[\\:*?<>"|]/

  # Legit paths settle in one or two passes; this only bounds a hostile nesting.
  @max_decode_passes 8

  # The plugin's `isVaultPath` (Engram-obsidian `src/vault-path.ts`); keep the
  # two in step. A URL scheme then a slash (`file:/`, `obsidian://`), one of the
  # schemes Obsidian/Capacitor give files with anything but whitespace after
  # (`App: ideas.md` is a title), or a Windows drive (`C:`, `C:\`, `C:/`).
  @scheme_then_slash ~r/^[A-Za-z][A-Za-z0-9+.-]*:[\\\/]/
  @file_schemes ~r/^(?:file|obsidian|app|capacitor|content):(?!\s)/i
  @drive ~r/^[A-Za-z]:(?:[\\\/]|$)/

  @doc """
  True when `path` names a place INSIDE a vault: vault-relative, no URL scheme,
  no Windows drive, no leading `/` or `\\`, no `..` segment, not empty.

  Newer Obsidian opens a .md from outside the vault in place and gives it a URL
  path (`file:///Users/a/n.md`). `sanitize/1` alone strips the `:` and stores
  `file/Users/a/n.md`, a valid vault path that syncs back into every vault, so
  writes must refuse such a path rather than clean it. A `:` inside a name
  (`notes/a:b.md`) is still a vault path; `sanitize/1` strips it as before.

  Checked on the raw path and on every form `sanitize/1` would decode it
  through (null bytes, percent-encoding, leading whitespace), so an encoded
  `file%3A%2F...` cannot slip past.
  """
  @spec vault_path?(term()) :: boolean()
  def vault_path?(path) when is_binary(path),
    do: path |> decoded_forms() |> Enum.all?(&vault_form?/1)

  def vault_path?(_), do: false

  # The one source of truth for how big a stored path may be (notes, folders,
  # attachments). 4 KB is Linux's PATH_MAX, so no device can hold a longer
  # relative path anyway; 64 levels is far past any real vault and keeps the
  # per-ancestor work (folder derivation, `Materialization.ancestors/1`) small.
  @max_path_bytes 4_096
  @max_segments 64

  # Directory names a client must never be handed by sync: the vault's own
  # config, a git repo inside the vault, and Obsidian's trash. Compared after
  # `canonical_segment/1`, so case, Unicode compatibility forms and
  # filesystem-ignored characters cannot disguise them. "git~1" is the NTFS
  # 8.3 short name of ".git". "" is a segment of only dots or spaces (`...`,
  # two fullwidth full stops, U+FF0E), which Windows resolves as a dot-segment.
  @reserved_segments [".obsidian", ".git", ".trash", "git~1", ""]

  # Code points HFS+ ignores in names (as git's `is_hfs_dotgit` lists them),
  # plus the zero-width space: `.git` with U+200C inside IS `.git` on macOS.
  @ignorable ~r/[\x{200B}-\x{200F}\x{202A}-\x{202E}\x{206A}-\x{206F}\x{FEFF}]/u

  @doc """
  The write-side gate: `{:ok, sanitize(path)}` for a vault path, else
  `{:error, :invalid_path}` (also when it sanitizes to nothing). Every note
  create, write and rename goes through this, never `sanitize/1` alone.
  """
  @spec validate(term()) :: {:ok, String.t()} | {:error, :invalid_path}
  def validate(path) do
    with true <- vault_path?(path),
         clean when clean != "" <- sanitize(path) do
      {:ok, clean}
    else
      _ -> {:error, :invalid_path}
    end
  end

  @invalid_path_message "path must be relative to the vault root: no leading / or \\, " <>
                          "drive letter (C:), URL scheme (file:) or .. segment"

  @doc "The one human-readable refusal for a path `validate/1` rejects."
  @spec invalid_path_message() :: String.t()
  def invalid_path_message, do: @invalid_path_message

  defp decoded_forms(path), do: decoded_forms(path, [path], @max_decode_passes)

  defp decoded_forms(_path, acc, 0), do: acc

  defp decoded_forms(path, acc, passes_left) do
    next = path |> String.replace("\x00", "") |> URI.decode() |> String.trim_leading()
    if next == path, do: acc, else: decoded_forms(next, [next | acc], passes_left - 1)
  end

  defp vault_form?(""), do: false
  defp vault_form?(<<c, _::binary>>) when c in [?/, ?\\], do: false

  defp vault_form?(path) do
    not (Regex.match?(@scheme_then_slash, path) or Regex.match?(@file_schemes, path) or
           Regex.match?(@drive, path)) and ".." not in String.split(path, ["/", "\\"])
  end

  @doc """
  Sanitizes a note path. Returns the cleaned path string. Use `validate/1` on
  a write: this cleans, it never refuses.
  """
  @spec sanitize(String.t()) :: String.t()
  def sanitize(""), do: ""

  def sanitize(path), do: fixed_point(path, @max_decode_passes)

  defp fixed_point(path, passes_left) do
    case sanitize_pass(path) do
      ^path -> path
      next when passes_left > 0 -> fixed_point(next, passes_left - 1)
      next -> next |> String.replace("%", "") |> fixed_point(0)
    end
  end

  defp sanitize_pass(path) do
    path
    |> String.replace("\x00", "")
    |> URI.decode()
    |> String.replace(@illegal_chars, "")
    |> String.trim_leading("/")
    |> String.split("/")
    |> Enum.map(&clean_segment/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.join("/")
  end

  @doc """
  Sanitizes a rename/move TARGET folder. The vault root (`""` or `"/"`)
  passes through as `""`; a non-empty target that cleans to `""` (`..`,
  `%2e%2e`) is `{:error, :invalid_path}` rather than a silent move to root.

  Folder targets keep this lenient cleaning (`../a` moves into `a`): a folder
  cannot name a file outside the vault. Note paths use `validate/1`.
  """
  @spec sanitize_target(String.t()) :: {:ok, String.t()} | {:error, :invalid_path}
  def sanitize_target(path) do
    case {sanitize(path), String.trim(path)} do
      {"", root} when root in ["", "/"] -> {:ok, ""}
      {"", _} -> {:error, :invalid_path}
      {clean, _} -> with :ok <- check(clean), do: {:ok, clean}
    end
  end

  @doc """
  `path` as a URL path: each `/`-separated segment percent-encoded on its
  own (everything but RFC 3986 unreserved characters), the slashes kept. The
  one encoding for a vault path or storage key placed in a URL.
  """
  @spec url_encode(String.t()) :: String.t()
  def url_encode(path) when is_binary(path) do
    path
    |> String.split("/")
    |> Enum.map_join("/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))
  end

  @doc "Largest stored path, in bytes."
  # No `@spec`: the body is a constant, so pos_integer() is a dialyzer
  # `contract_supertype` (as `Engram.Jobs.retention_seconds/0`).
  def max_path_bytes, do: @max_path_bytes

  @doc "Most segments a stored path may have."
  # No `@spec`: the body is a constant, so pos_integer() is a dialyzer
  # `contract_supertype` (as `Engram.Jobs.retention_seconds/0`).
  def max_segments, do: @max_segments

  @doc """
  Whether a sanitized vault `path` sits strictly below `folder`, segment-wise:
  `a/b` holds `a/b/x`, never `a/bc/x` or `a/b` itself. `""` is the vault root,
  which holds every non-empty path.
  """
  @spec under?(String.t(), String.t()) :: boolean()
  def under?(path, ""), do: path != ""
  def under?(path, folder), do: String.starts_with?(path, folder <> "/")

  @doc """
  Whether a SANITIZED path may be written: at most `max_path_bytes/0` bytes and
  `max_segments/0` segments, and no segment that names a reserved directory
  (`.obsidian`, `.git`, `.trash`) or a dot-segment once case-folded,
  NFKC-normalized and stripped of filesystem-ignored characters.

  `sanitize/1` stays a pure rewrite (reads and deletes must still reach any
  stored path); every write path calls this on the sanitized result, so a
  client can never create a path another device would write into its vault
  config or a git directory.
  """
  @spec check(String.t()) :: :ok | {:error, :invalid_path}
  def check(path) when byte_size(path) > @max_path_bytes, do: {:error, :invalid_path}

  def check(path) when is_binary(path) do
    segments = :binary.split(path, "/", [:global])

    if length(segments) > @max_segments or Enum.any?(segments, &reserved_segment?/1),
      do: {:error, :invalid_path},
      else: :ok
  end

  # NFKC can turn a fullwidth solidus into a separator, so the canonical form
  # is split again and every part judged on its own.
  defp reserved_segment?(segment) do
    segment
    |> canonical_segment()
    |> String.split(["/", "\\"])
    |> Enum.any?(fn part -> part != "" and trim_windows(part) in @reserved_segments end)
  end

  defp canonical_segment(segment) do
    normalized =
      case :unicode.characters_to_nfkc_binary(segment) do
        bin when is_binary(bin) -> bin
        _invalid_utf8 -> segment
      end

    normalized |> String.replace(@ignorable, "") |> String.downcase()
  end

  @note_extensions ~w(.md .canvas)

  @doc "Extensions of the files that sync as notes: lowercase, leading dot."
  @spec note_extensions() :: [String.t()]
  def note_extensions, do: @note_extensions

  @doc """
  Whether a file at `path` is a note (markdown or canvas) on some device.
  Judged as `check/1` judges a segment (case, Unicode compatibility forms,
  characters HFS+ ignores), and behind trailing dots or spaces: some
  filesystem resolves each of those to the file `todo.md`.
  """
  @spec note_file?(String.t()) :: boolean()
  def note_file?(path) when is_binary(path) do
    path |> canonical_segment() |> trim_windows() |> String.ends_with?(@note_extensions)
  end

  @doc """
  Whether a move from `from` to `to` leaves the file what it is. A move that
  only changes the folder always does, whatever the name.

  A note keeps its own extension: as a canvas, markdown does not open, and
  `note_file?/1` also takes names that only some filesystem reads as a note
  ("a.md.", ".md"). Case counts: `CrdtBridge.markdown_path?/1` and the plugin
  do not take "b.MD" for markdown, so its live edits would leave every read.
  One stored under such a name may keep it or move to a real one. Any other
  file keeps an extension, and what follows the dot in "Archive v1.2" or
  "2. Areas" is not one: an extension has a letter and no space, unless it is
  the one the file had (".001").
  """
  @spec keeps_extension?(String.t(), String.t()) :: boolean()
  def keeps_extension?(from, to) do
    {from, to} = {sanitize(from), sanitize(to)}
    {old, new} = {Path.extname(from), Path.extname(to)}
    real = String.downcase(old)

    cond do
      Path.basename(from) == Path.basename(to) -> true
      real in @note_extensions -> new in [old, real]
      note_file?(from) -> new in @note_extensions
      true -> old == "" or String.downcase(new) == real or new =~ ~r/\A\.\S*\p{L}\S*\z/u
    end
  end

  # Windows drops trailing dots and spaces when it resolves a name.
  defp trim_windows(part), do: String.replace(part, ~r/[. ]+\z/, "")

  defp clean_segment(segment) do
    segment
    |> String.trim()
    |> String.replace("..", "")
    |> collapse_spaces()
    |> truncate_segment(255)
    |> reject_traversal()
  end

  defp collapse_spaces(s), do: Regex.replace(~r/ {2,}/, s, " ")

  @doc "Cuts one path segment to at most `max_bytes` bytes, on a codepoint boundary."
  @spec truncate_segment(String.t(), non_neg_integer()) :: String.t()
  def truncate_segment(s, max_bytes) do
    if byte_size(s) <= max_bytes do
      s
    else
      # Truncate at a safe UTF-8 codepoint boundary
      s
      |> String.codepoints()
      |> Enum.reduce_while({"", 0}, fn cp, {acc, total} ->
        new_total = total + byte_size(cp)

        if new_total <= max_bytes,
          do: {:cont, {acc <> cp, new_total}},
          else: {:halt, {acc, total}}
      end)
      |> elem(0)
    end
  end

  # Drop empty segments (from double slashes, trailing slash, etc.),
  # traversal segments (..), and no-op segments (.)
  defp reject_traversal(""), do: nil
  defp reject_traversal(".."), do: nil
  defp reject_traversal(". ."), do: nil
  defp reject_traversal("."), do: nil
  defp reject_traversal(s), do: s
end
