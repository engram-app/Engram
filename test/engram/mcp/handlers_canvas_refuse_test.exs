defmodule Engram.MCP.HandlersCanvasRefuseTest do
  # A .canvas body CanvasCodec.parse rejects used to be stored with empty
  # structural maps while the tool answered "Note saved" (#2295, G2/G3).
  use Engram.DataCase, async: true

  alias Engram.MCP.Handlers
  alias Engram.Notes

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Test", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  describe "write_note" do
    test "refuses a node without an id, naming the rule", %{user: user, vault: vault} do
      body = ~s({"nodes":[{"type":"text","text":"x"}],"edges":[]})

      assert {:error, {:invalid_canvas, msg}} =
               Handlers.handle("write_note", user, vault, %{
                 "path" => "b.canvas",
                 "content" => body
               })

      assert msg =~ "id"
      assert {:error, _} = Notes.get_note(user, vault, "b.canvas")
    end

    test "refuses non-JSON", %{user: user, vault: vault} do
      assert {:error, {:invalid_canvas, msg}} =
               Handlers.handle("write_note", user, vault, %{
                 "path" => "b.canvas",
                 "content" => "# not json"
               })

      assert msg =~ "JSON"
    end

    test "accepts a valid canvas", %{user: user, vault: vault} do
      body = ~s({"nodes":[{"id":"a","type":"text","text":"x"}],"edges":[]})

      assert {:ok, _, _} =
               Handlers.handle("write_note", user, vault, %{
                 "path" => "ok.canvas",
                 "content" => body
               })
    end
  end

  describe "upsert_note (shared by REST)" do
    test "refuses an invalid canvas", %{user: user, vault: vault} do
      assert {:error, {:invalid_canvas, _rule}} =
               Notes.upsert_note(
                 user,
                 vault,
                 %{"path" => "r.canvas", "content" => ~s({"nodes":[{}]}), "mtime" => 1.0},
                 actor: "api"
               )
    end

    test "still accepts an empty canvas body (plugin structural canvas)", %{
      user: user,
      vault: vault
    } do
      assert {:ok, _} =
               Notes.upsert_note(
                 user,
                 vault,
                 %{"path" => "e.canvas", "content" => "", "mtime" => 1.0},
                 actor: "api"
               )
    end
  end

  test "append_to_note on a missing .canvas adds no heading", %{user: user, vault: vault} do
    body = ~s({"nodes":[],"edges":[]})

    Handlers.handle("append_to_note", user, vault, %{"path" => "n.canvas", "text" => body})

    {:ok, note} = Notes.get_note(user, vault, "n.canvas")
    refute note.content =~ "# "
    assert {:ok, _} = Jason.decode(note.content)
  end

  test "create_note with a .canvas title errors", %{user: user, vault: vault} do
    assert {:error, {:invalid_arguments, msg}} =
             Handlers.handle("create_note", user, vault, %{
               "title" => "x.canvas",
               "content" => "{}"
             })

    assert msg =~ "write_note"
  end
end
