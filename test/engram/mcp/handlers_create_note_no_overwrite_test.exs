defmodule Engram.MCP.HandlersCreateNoteNoOverwriteTest do
  # create_note advertises destructiveHint: false, so clients may run it without
  # a confirmation prompt. It used to upsert, silently replacing a user's note
  # that happened to share the derived `folder/title.md` path.
  use Engram.DataCase, async: true

  alias Engram.MCP.Handlers
  alias Engram.Notes

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  test "refuses a note whose folder would pass the plan's folder limit",
       %{user: user, vault: vault} do
    {:ok, _} = Notes.create_folder_marker(user, vault, "Has")
    insert(:user_limit_override, user: user, key: "folders_cap", value: %{"v" => 0})
    Engram.Billing.OverrideCache.evict(user.id)

    make = fn folder ->
      args = %{"title" => "T", "content" => "x", "suggested_folder" => folder}
      inspect(Handlers.handle("create_note", user, vault, args))
    end

    assert make.("New") =~ "folders_cap_exceeded"
    refute make.("Has") =~ "folders_cap_exceeded"
  end

  test "refuses a path that already holds a note, leaving it untouched",
       %{user: user, vault: vault} do
    {:ok, _} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "Projects/Meeting Notes.md",
          "content" => "# Meeting Notes\n\nwritten by the user",
          "mtime" => 1.0
        },
        actor: "api"
      )

    assert {:error, {:path_conflict, msg}} =
             Handlers.handle("create_note", user, vault, %{
               "title" => "Meeting Notes",
               "content" => "model text",
               "suggested_folder" => "Projects"
             })

    assert msg =~ "already exists"
    assert msg =~ "Projects/Meeting Notes.md"

    {:ok, note} = Notes.get_note(user, vault, "Projects/Meeting Notes.md")
    assert note.content =~ "written by the user"
    refute note.content =~ "model text"
  end

  test "matches the stored path after sanitization", %{user: user, vault: vault} do
    {:ok, stored} =
      Notes.upsert_note(
        user,
        vault,
        %{
          "path" => "Projects/What?.md",
          "content" => "# What?\n\noriginal",
          "mtime" => 1.0
        },
        actor: "api"
      )

    assert {:error, _} =
             Handlers.handle("create_note", user, vault, %{
               "title" => "What?",
               "content" => "model text",
               "suggested_folder" => "Projects"
             })

    {:ok, note} = Notes.get_note(user, vault, stored.path)
    assert note.content =~ "original"
  end

  test "still creates a note at a free path", %{user: user, vault: vault} do
    assert {:ok, _, %{"path" => "Projects/New.md"}} =
             Handlers.handle("create_note", user, vault, %{
               "title" => "New",
               "content" => "fresh",
               "suggested_folder" => "Projects"
             })
  end

  # User feedback 2026-10-24 (ChatGPT): create_note put `# Title` above the
  # `---` fence, so Obsidian no longer read the block as properties.
  describe "frontmatter" do
    # Scalar values only: the store re-emits YAML lists in block style, which
    # is the store's normalisation, not what this test is about.
    test "content that starts with frontmatter is stored as given, no heading on top",
         %{user: user, vault: vault} do
      content = "---\nstatus: draft\n---\nBody text\n"

      assert {:ok, _, %{"path" => path}} =
               Handlers.handle("create_note", user, vault, %{
                 "title" => "Props",
                 "content" => content,
                 "suggested_folder" => "Projects"
               })

      {:ok, note} = Notes.get_note(user, vault, path)
      assert note.content == content
    end

    test "frontmatter behind leading blank lines or spaces ends up at byte 0, no heading",
         %{user: user, vault: vault} do
      for {prefix, n} <- Enum.with_index(["\n", "\n\n", "  \n", "\r\n", "   "]) do
        assert {:ok, _, %{"path" => path}} =
                 Handlers.handle("create_note", user, vault, %{
                   "title" => "Lead#{n}",
                   "content" => prefix <> "---\nstatus: draft\n---\nBody text\n",
                   "suggested_folder" => "Projects"
                 })

        {:ok, note} = Notes.get_note(user, vault, path)
        assert note.content == "---\nstatus: draft\n---\nBody text\n"
      end
    end

    # A file saved with a BOM keeps it ahead of the blank lines; trim_leading
    # does not treat U+FEFF as whitespace, so the heading went back on top.
    test "frontmatter behind a BOM and blank lines also ends up at byte 0, no heading",
         %{user: user, vault: vault} do
      for {prefix, n} <- Enum.with_index(["﻿\n", "﻿\r\n\r\n", "﻿  \n"]) do
        assert {:ok, _, %{"path" => path}} =
                 Handlers.handle("create_note", user, vault, %{
                   "title" => "BomLead#{n}",
                   "content" => prefix <> "---\nstatus: draft\n---\nBody text\n",
                   "suggested_folder" => "Projects"
                 })

        {:ok, note} = Notes.get_note(user, vault, path)
        assert note.content == "---\nstatus: draft\n---\nBody text\n"
      end
    end

    test "append_to_note creating a missing note keeps its frontmatter on top",
         %{user: user, vault: vault} do
      text = "---\nstatus: new\n---\nfirst line"

      assert {:ok, _, _} =
               Handlers.handle("append_to_note", user, vault, %{
                 "path" => "Inbox/Fresh.md",
                 "text" => text
               })

      {:ok, note} = Notes.get_note(user, vault, "Inbox/Fresh.md")
      assert note.content == text
    end

    test "content without frontmatter or H1 still gets the title heading",
         %{user: user, vault: vault} do
      assert {:ok, _, %{"path" => path}} =
               Handlers.handle("create_note", user, vault, %{
                 "title" => "Plain",
                 "content" => "just text",
                 "suggested_folder" => "Projects"
               })

      {:ok, note} = Notes.get_note(user, vault, path)
      assert note.content == "# Plain\n\njust text"
    end
  end

  test "says why no folder was suggested when the daily search limit is used up",
       %{user: user, vault: vault} do
    insert(:user_limit_override, user: user, key: "ai_searches_per_day", value: %{"v" => 0})
    Engram.Billing.OverrideCache.evict(user.id)

    args = %{"title" => "Unplaced", "content" => "x"}

    assert {:ok, text, %{"path" => "Unplaced.md"}} =
             Handlers.handle("create_note", user, vault, args)

    assert text =~
             "Note created: Unplaced.md (no folder was suggested because today's AI search " <>
               "limit is used up, so it is at the vault root)"

    # The same answer when the folder was looked up before the transaction.
    args = Handlers.before_txn("create_note", user, vault, %{"title" => "Too", "content" => "x"})
    assert {:ok, text, %{"path" => "Too.md"}} = Handlers.handle("create_note", user, vault, args)
    assert text =~ "no folder was suggested"

    # A named folder needs no search, so there is nothing to explain.
    named = %{"title" => "Named", "content" => "x", "suggested_folder" => "Dir"}
    assert {:ok, text, _} = Handlers.handle("create_note", user, vault, named)
    refute text =~ "no folder was suggested"
  end
end
