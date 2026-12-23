defmodule Engram.Notes.NonVaultPathWritesTest do
  @moduledoc """
  Every note write refuses a path outside the vault (`PathSanitizer.validate/1`)
  instead of cleaning it into a vault path. Before, `file:/Users/a/n.md` (the
  path Obsidian 1.14+ gives a file opened from outside the vault) was stored as
  `file/Users/a/n.md`, synced into every vault, and the plugin then moved the
  user's real outside file into the vault. REST, channel and web entry points:
  `EngramWeb.NotesNonVaultPathTest` and `EngramWeb.CrdtChannelTest`.
  """
  use Engram.DataCase, async: true

  alias Engram.MCP.Handlers
  alias Engram.Notes
  alias Engram.Test.NonVaultPaths

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Paths", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  # Every live note path; a registered vault may already hold its welcome note.
  defp paths(user, vault) do
    {:ok, notes} = Notes.list_tree_notes(user, vault)
    notes |> Enum.map(& &1.path) |> Enum.sort()
  end

  describe "Notes.upsert_note/4" do
    test "refuses each non-vault path and writes nothing", %{user: user, vault: vault} do
      before = paths(user, vault)

      for path <- NonVaultPaths.rejected() do
        assert {:error, :invalid_path} =
                 Notes.upsert_note(user, vault, %{"path" => path, "content" => "x"}, actor: "api"),
               inspect(path)
      end

      assert paths(user, vault) == before
    end

    test "stores vault paths as before, ':' mid-name and scheme-word titles included",
         %{user: user, vault: vault} do
      for {input, stored} <- NonVaultPaths.allowed() do
        assert {:ok, note} =
                 Notes.upsert_note(user, vault, %{"path" => input, "content" => "x"},
                   actor: "api"
                 )

        assert note.path == stored
      end
    end
  end

  describe "Notes.genesis_crdt_note/5 (the channel's create and rename)" do
    test "refuses each non-vault path", %{user: user, vault: vault} do
      before = paths(user, vault)

      for path <- NonVaultPaths.rejected() do
        assert {:error, :invalid_path} =
                 Notes.genesis_crdt_note(user, vault, UUIDv7.generate(), path),
               inspect(path)
      end

      assert paths(user, vault) == before
    end
  end

  describe "Notes.rename_note/5" do
    test "refuses a non-vault target and leaves the note where it was",
         %{user: user, vault: vault} do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "keep.md", "content" => "x"}, actor: "api")

      before = paths(user, vault)

      for path <- NonVaultPaths.rejected() do
        assert {:error, :invalid_path} = Notes.rename_note(user, vault, "keep.md", path),
               inspect(path)
      end

      assert "keep.md" in before
      assert paths(user, vault) == before
    end

    test "a ':' title is still a valid rename target", %{user: user, vault: vault} do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "r.md", "content" => "x"}, actor: "api")

      assert {:ok, note} = Notes.rename_note(user, vault, "r.md", "App: ideas.md")
      assert note.path == "App ideas.md"
    end
  end

  describe "MCP tools" do
    test "write_note, rename_note and append_to_note refuse with invalid_path",
         %{user: user, vault: vault} do
      {:ok, _} =
        Notes.upsert_note(user, vault, %{"path" => "m.md", "content" => "x"}, actor: "api")

      before = paths(user, vault)

      # A leading `/` is the vault root on MCP (see the test below); with it
      # stripped, what is left must still be refused.
      mcp_rejected =
        Enum.reject(NonVaultPaths.rejected(), &String.starts_with?(&1, "/")) ++
          ["/file:/x.md", "//../x.md", "\\abs\\x.md"]

      for path <- mcp_rejected do
        assert {:error, {:invalid_path, _}} =
                 Handlers.handle("write_note", user, vault, %{"path" => path, "content" => "x"}),
               "write_note #{inspect(path)}"

        assert {:error, {:invalid_path, _}} =
                 Handlers.handle("append_to_note", user, vault, %{"path" => path, "text" => "x"}),
               "append_to_note #{inspect(path)}"

        assert {:error, {:invalid_path, _}} =
                 Handlers.handle("rename_note", user, vault, %{
                   "old_path" => "m.md",
                   "new_path" => path
                 }),
               "rename_note #{inspect(path)}"
      end

      assert paths(user, vault) == before
    end

    # A title is prose, never a file path: the server builds the path from it,
    # so `file:x` cannot name a file outside the vault. It is stored as before
    # (`filex.md`, `:` stripped), not refused.
    test "create_note stores a scheme-like title in the vault", %{user: user, vault: vault} do
      # "/" names the vault root (no auto-placement search).
      for title <- ["file:x", "App:Store review"] do
        assert {:ok, _text, _payload} =
                 Handlers.handle("create_note", user, vault, %{
                   "title" => title,
                   "suggested_folder" => "/",
                   "content" => "x"
                 }),
               inspect(title)
      end

      assert {:ok, _} = Notes.get_note(user, vault, "filex.md")
      assert {:ok, _} = Notes.get_note(user, vault, "AppStore review.md")
    end

    # Agents root paths with `/`, and every MCP read already takes that form
    # (`read_notes` sanitizes it). An MCP path is never an Obsidian file path,
    # so the leading `/` means the vault root on writes too, as it did before.
    test "a leading / is the vault root on MCP writes", %{user: user, vault: vault} do
      assert {:ok, _text, %{"path" => "Inbox/w.md"}} =
               Handlers.handle("write_note", user, vault, %{
                 "path" => "/Inbox/w.md",
                 "content" => "one"
               })

      assert {:ok, _text, %{"path" => "Inbox/w.md"}} =
               Handlers.handle("append_to_note", user, vault, %{
                 "path" => "/Inbox/w.md",
                 "text" => "two"
               })

      assert {:ok, _text, _} =
               Handlers.handle("edit_note", user, vault, %{
                 "mode" => "replace_text",
                 "path" => "/Inbox/w.md",
                 "find" => "two",
                 "replace" => "three"
               })

      assert {:ok, _text, %{"new_path" => "Moved/w.md"}} =
               Handlers.handle("rename_note", user, vault, %{
                 "old_path" => "Inbox/w.md",
                 "new_path" => "/Moved/w.md"
               })

      assert {:ok, note} = Notes.get_note(user, vault, "Moved/w.md")
      assert note.content =~ "three"
    end

    test "write_note keeps ':' names", %{user: user, vault: vault} do
      assert {:ok, _text, %{"path" => "notes/ab.md"}} =
               Handlers.handle("write_note", user, vault, %{
                 "path" => "notes/a:b.md",
                 "content" => "x"
               })
    end
  end
end
