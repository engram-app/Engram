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

      for path <- NonVaultPaths.rejected() do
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

    test "create_note refuses a title that makes a URL path", %{user: user, vault: vault} do
      before = paths(user, vault)

      # "/" names the vault root (no auto-placement search); the note path is
      # then `file:x.md`, a URL.
      assert {:error, {:invalid_path, _}} =
               Handlers.handle("create_note", user, vault, %{
                 "title" => "file:x",
                 "suggested_folder" => "/",
                 "content" => "x"
               })

      assert paths(user, vault) == before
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
