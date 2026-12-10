defmodule Engram.Notes.PathSanitizerTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Engram.Notes.PathSanitizer

  # ---------------------------------------------------------------------------
  # Illegal character stripping
  # ---------------------------------------------------------------------------

  describe "illegal char stripping" do
    # Uniform input -> output cases. Table-driven to keep each case visible
    # with a descriptive failure message, without 14 near-identical test bodies.
    @illegal_char_cases [
      {"strips question mark", "Notes/Why?.md", "Notes/Why.md"},
      {"strips asterisk", "Notes/Important*.md", "Notes/Important.md"},
      {"strips colon", "Notes/HH:MM.md", "Notes/HHMM.md"},
      {"strips angle brackets", "Notes/<tag>.md", "Notes/tag.md"},
      {"strips double quotes", ~s(Notes/"quoted".md), "Notes/quoted.md"},
      {"strips pipe", "Notes/A|B.md", "Notes/AB.md"},
      {"strips backslash", "Notes/A\\B.md", "Notes/AB.md"},
      {"strips multiple illegal chars", ~s(Notes/What: A "Great" Day*.md),
       "Notes/What A Great Day.md"},
      {"preserves forward slash", "A/B/C.md", "A/B/C.md"},
      {"collapses multiple spaces", "Notes/Too   Many  Spaces.md", "Notes/Too Many Spaces.md"},
      {"strips leading space per segment", "Notes/ Padded.md", "Notes/Padded.md"},
      {"strips trailing slash", "Notes/Subfolder/", "Notes/Subfolder"},
      {"no change for clean path", "Notes/Clean File.md", "Notes/Clean File.md"},
      {"single segment no folder", "Inbox.md", "Inbox.md"}
    ]

    test "sanitizes each illegal-char case to its expected output" do
      for {desc, input, expected} <- @illegal_char_cases do
        assert PathSanitizer.sanitize(input) == expected,
               "#{desc}: sanitize(#{inspect(input)}) expected #{inspect(expected)}, " <>
                 "got #{inspect(PathSanitizer.sanitize(input))}"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Path traversal prevention
  # ---------------------------------------------------------------------------

  describe "path traversal prevention" do
    test "strips parent directory traversal" do
      result = PathSanitizer.sanitize("../../../etc/passwd")
      refute String.contains?(result, "..")
      assert String.contains?(result, "etc")
      assert String.contains?(result, "passwd")
    end

    test "strips .. in middle" do
      result = PathSanitizer.sanitize("Notes/../../../etc/passwd")
      refute String.contains?(result, "..")
    end

    test "strips .. at end" do
      result = PathSanitizer.sanitize("Notes/Subfolder/..")
      refute String.contains?(result, "..")
      assert String.contains?(result, "Notes")
    end

    test "strips leading slash (absolute path)" do
      result = PathSanitizer.sanitize("/etc/passwd")
      refute String.starts_with?(result, "/")
      assert String.contains?(result, "etc")
      assert String.contains?(result, "passwd")
    end

    test "strips windows drive letter colon and backslash" do
      result = PathSanitizer.sanitize("C:\\Windows\\System32")
      refute String.contains?(result, "\\")
      refute String.contains?(result, ":")
      assert String.contains?(result, "Windows")
    end

    test "strips dot-dot with spaces" do
      result = PathSanitizer.sanitize("Notes/. ./. ./secret")
      refute String.contains?(result, ". .")
      assert String.contains?(result, "secret")
    end

    test "strips url-encoded traversal" do
      result = PathSanitizer.sanitize("Notes/..%2F..%2Fetc/passwd")
      refute String.contains?(result, "..")
    end

    test "common traversal payloads neutralized" do
      payloads = [
        "../../../etc/passwd",
        "Notes/../../../../etc/shadow",
        "/etc/passwd",
        "....//....//etc/passwd"
      ]

      for path <- payloads do
        result = PathSanitizer.sanitize(path)
        refute String.contains?(result, ".."), "traversal not stripped from: #{path}"
        refute String.starts_with?(result, "/"), "absolute path not stripped from: #{path}"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Edge cases
  # ---------------------------------------------------------------------------

  describe "edge cases" do
    test "empty string returns empty string" do
      assert PathSanitizer.sanitize("") == ""
    end

    test "collapses double slashes" do
      result = PathSanitizer.sanitize("Notes//File.md")
      refute String.contains?(result, "//")
      assert String.contains?(result, "Notes")
      assert String.contains?(result, "File.md")
    end

    test "removes single-dot segments" do
      result = PathSanitizer.sanitize("Notes/./File.md")
      refute String.contains?(result, "//")
    end

    test "preserves unicode" do
      assert PathSanitizer.sanitize("Notes/日本語.md") == "Notes/日本語.md"
    end

    test "preserves emoji" do
      assert PathSanitizer.sanitize("Notes/🧠 Brain Dump.md") == "Notes/🧠 Brain Dump.md"
    end

    test "preserves diacritics" do
      assert PathSanitizer.sanitize("Notes/café résumé.md") == "Notes/café résumé.md"
    end

    test "all-illegal-chars segment still produces non-empty result" do
      result = PathSanitizer.sanitize("Notes/***???.md")
      assert result != ""
      assert String.contains?(result, ".md")
    end

    test "truncates segment to 255 bytes" do
      long_name = String.duplicate("A", 300) <> ".md"
      result = PathSanitizer.sanitize("Notes/#{long_name}")
      segment = result |> String.split("/") |> List.last()
      assert byte_size(segment) <= 255
    end

    test "null byte stripped" do
      result = PathSanitizer.sanitize("Notes/file\x00.md")
      refute String.contains?(result, "\x00")
    end

    test "unicode with illegal chars" do
      result = PathSanitizer.sanitize("日記/メモ*?.md")
      assert String.contains?(result, "日記")
      refute String.contains?(result, "*")
      refute String.contains?(result, "?")
    end
  end

  # ---------------------------------------------------------------------------
  # Combined attacks
  # ---------------------------------------------------------------------------

  describe "combined attacks" do
    test "traversal with illegal chars" do
      result = PathSanitizer.sanitize("Notes/../*foo*/file.md")
      refute String.contains?(result, "..")
      refute String.contains?(result, "*")
      assert String.contains?(result, "file.md")
    end

    test "traversal with colon and backslash" do
      result = PathSanitizer.sanitize("../../C:\\Windows\\System32")
      refute String.contains?(result, "..")
      refute String.contains?(result, ":")
      refute String.contains?(result, "\\")
    end

    test "multiple traversal styles" do
      result = PathSanitizer.sanitize("/../../etc/passwd")
      refute String.starts_with?(result, "/")
      refute String.contains?(result, "..")
    end

    test "sql injection payload passes through" do
      result = PathSanitizer.sanitize("Notes/'; DROP TABLE notes; --.md")
      assert is_binary(result)
      assert byte_size(result) > 0
    end
  end

  # ---------------------------------------------------------------------------
  # Vault-path rule: mirrors the plugin's `isVaultPath` (Engram-obsidian
  # src/vault-path.ts). Newer Obsidian opens a .md OUTSIDE the vault with a
  # URL path (`file:///Users/a/n.md`); sanitize/1 used to turn that into
  # `file/Users/a/n.md`, which synced back into the vault and let the plugin
  # move the user's real outside file into it.
  # ---------------------------------------------------------------------------

  # The entry-point vectors (Engram.Test.NonVaultPaths) plus the rule's edges.
  @non_vault_paths Engram.Test.NonVaultPaths.rejected() ++
                     [
                       "FILE:///x.md",
                       "file:x.md",
                       "obsidian://open?path=x",
                       "app://local/x.md",
                       "capacitor://localhost/_capacitor_file_/x.md",
                       "content://com.android/x.md",
                       "https://example.com/x.md",
                       "\\abs\\x.md",
                       "C:/x.md",
                       "c:",
                       "a\\..\\b.md",
                       "a/..",
                       "",
                       # Encoded and padded forms sanitize/1 would decode or trim into the same
                       # outside path, so the rule sees them too.
                       "file%3A%2F%2F%2FUsers%2Fa%2Fn.md",
                       "file%253A%252FUsers%252Fa.md",
                       "%2Fabs%2Fx.md",
                       "a/%2e%2e/b.md",
                       " /abs/x.md",
                       "\0/abs/x.md"
                     ]

  @vault_paths Enum.map(Engram.Test.NonVaultPaths.allowed(), &elem(&1, 0)) ++
                 [
                   "n.md",
                   "todo:list.md",
                   "Notes/HH:MM.md",
                   # A colon then a space is a title, not a scheme (plugin 8f46b473).
                   "content: plan.md",
                   "Obsidian: tips.md",
                   "C: notes.md",
                   "a..b.md",
                   "notes/...md",
                   "Notes/日本語.md",
                   "Notes/🧠 Brain Dump.md",
                   "file/Users/a/n.md"
                 ]

  describe "vault_path?/1" do
    test "rejects outside-vault, absolute, drive and traversal paths" do
      for path <- @non_vault_paths do
        refute PathSanitizer.vault_path?(path), "expected #{inspect(path)} to be rejected"
      end
    end

    test "accepts vault-relative names, including ':' mid-name and scheme-word titles" do
      for path <- @vault_paths do
        assert PathSanitizer.vault_path?(path), "expected #{inspect(path)} to be allowed"
      end
    end

    test "non-binaries are not vault paths" do
      refute PathSanitizer.vault_path?(nil)
      refute PathSanitizer.vault_path?(42)
    end
  end

  describe "validate/1" do
    test "a non-vault path is {:error, :invalid_path}" do
      for path <- @non_vault_paths do
        assert PathSanitizer.validate(path) == {:error, :invalid_path}, inspect(path)
      end
    end

    test "a vault path returns exactly what sanitize/1 stores (':' still stripped)" do
      for path <- @vault_paths do
        assert PathSanitizer.validate(path) == {:ok, PathSanitizer.sanitize(path)}, inspect(path)
      end

      assert PathSanitizer.validate("notes/a:b.md") == {:ok, "notes/ab.md"}
      assert PathSanitizer.validate("App: ideas.md") == {:ok, "App ideas.md"}
    end

    test "a vault path that sanitizes to nothing is {:error, :invalid_path}" do
      for path <- ["***", "\"?\"", " "] do
        assert PathSanitizer.validate(path) == {:error, :invalid_path}, inspect(path)
      end
    end
  end

  describe "sanitize_target/1" do
    test "folder targets keep lenient cleaning (a folder cannot name an outside file)" do
      assert PathSanitizer.sanitize_target("file:/Users/a") == {:ok, "file/Users/a"}
      assert PathSanitizer.sanitize_target("App: ideas") == {:ok, "App ideas"}
    end

    test "root passes through as empty" do
      assert PathSanitizer.sanitize_target("") == {:ok, ""}
      assert PathSanitizer.sanitize_target("/") == {:ok, ""}
    end

    test "a non-empty target that cleans to nothing is an error" do
      for bad <- ["..", "%2e%2e", "./..", "\0"] do
        assert PathSanitizer.sanitize_target(bad) == {:error, :invalid_path}
      end
    end

    test "otherwise returns the sanitized path" do
      assert PathSanitizer.sanitize_target("../evil") == {:ok, "evil"}
      assert PathSanitizer.sanitize_target("a/../../b") == {:ok, "a/b"}
    end
  end

  # ---------------------------------------------------------------------------
  # Idempotence: callers re-sanitize (sanitize_target, then the per-item mover),
  # so one decode let `%252e%252e` pass the first pass as `%2e%2e` and turn into
  # `..` on the second, moving files to root or splitting notes vs attachments.
  # ---------------------------------------------------------------------------

  describe "idempotence" do
    test "double-encoded traversal is stripped on the first pass" do
      assert PathSanitizer.sanitize("%252e%252e") == ""
      assert PathSanitizer.sanitize("B/%252e%252e") == "B"
      assert PathSanitizer.sanitize("%25252e%25252e/x.md") == "x.md"
      assert PathSanitizer.sanitize_target("%252e%252e") == {:error, :invalid_path}
      assert PathSanitizer.sanitize_target("B/%252e%252e") == {:ok, "B"}
    end

    test "a double-encoded slash decodes to a separator on the first pass" do
      assert PathSanitizer.sanitize("a%252Fb") == "a/b"
    end

    test "a deeply nested encoding still terminates on a fixed point" do
      deep = Enum.reduce(1..64, "%2e%2e", fn _, acc -> String.replace(acc, "%", "%25") end)
      deep = deep <> "/x.md"
      out = PathSanitizer.sanitize(deep)
      assert PathSanitizer.sanitize(out) == out
      refute out =~ ".."
    end

    property "sanitize(sanitize(x)) == sanitize(x)" do
      piece =
        one_of([
          constant("%25"),
          constant("%2e"),
          constant("%2E"),
          constant("%2F"),
          constant("%2f"),
          constant("%"),
          constant(".."),
          constant("."),
          constant("/"),
          constant(" "),
          constant("  "),
          constant("\x00"),
          constant(":"),
          string(:alphanumeric, max_length: 3),
          string(:printable, max_length: 3)
        ])

      check all(parts <- list_of(piece, max_length: 12), max_runs: 500) do
        once = PathSanitizer.sanitize(Enum.join(parts))
        assert PathSanitizer.sanitize(once) == once
      end
    end
  end
end
