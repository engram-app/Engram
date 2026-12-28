defmodule EngramWeb.McpVaultIndexTest do
  @moduledoc "A folder's `_index.md` rides on vault lists, folder lists and saves (`Engram.MCP.VaultIndex`)."
  use EngramWeb.ConnCase, async: false

  alias Engram.MCP.Tools
  alias Engram.MCP.VaultIndex
  alias Engram.Notes

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Main", Ecto.UUID.generate())
    {:ok, key, _} = Engram.Accounts.create_api_key(user, "k")
    lift_api_rps_cap!(user)
    Engram.ServiceConfig.put_override(:mcp_vault_index, true)
    %{user: user, vault: vault, key: key}
  end

  defp note(ctx, path, content) do
    {:ok, _} =
      Notes.upsert_note(
        ctx.user,
        ctx.vault,
        %{"path" => path, "content" => content, "mtime" => 1.0},
        actor: "api"
      )
  end

  defp call(ctx, tool, args) do
    args = if tool == "list_vaults", do: args, else: Map.put_new(args, "vault_id", ctx.vault.id)

    result =
      build_conn()
      |> put_req_header("authorization", "Bearer #{ctx.key}")
      |> call_tool(tool, args)
      |> json_response(200)
      |> Map.fetch!("result")

    refute result["isError"]
    {Enum.map_join(result["content"], "\n", & &1["text"]), result["structuredContent"]}
  end

  defp refused(ctx, tool, args) do
    result =
      build_conn()
      |> put_req_header("authorization", "Bearer #{ctx.key}")
      |> call_tool(tool, Map.put(args, "vault_id", ctx.vault.id))
      |> json_response(200)
      |> Map.fetch!("result")

    assert result["isError"], inspect(args)
    Enum.map_join(result["content"], "\n", & &1["text"])
  end

  describe "list_vaults" do
    test "shows the first paragraph of the top index", ctx do
      note(
        ctx,
        "_index.md",
        "---\ntags: [x]\n---\n# Main\n\nWork notes.\nNot health.\n\n## Rules\nsecret"
      )

      assert {text, %{"vaults" => [vault]}} = call(ctx, "list_vaults", %{})
      assert vault["purpose"] == "Work notes. Not health."
      assert text =~ "Work notes. Not health."
      refute text =~ "secret"
    end

    test "vaults share the room: a short purpose stays whole, a long one ends at a sentence",
         ctx do
      {:ok, second, _} = Engram.Vaults.register_vault(ctx.user, "Two", Ecto.UUID.generate())
      note(ctx, "_index.md", "Short one.")
      note(%{ctx | vault: second}, "_index.md", String.duplicate("Ten chars. ", 900))
      assert {_, %{"vaults" => vaults}} = call(ctx, "list_vaults", %{})
      purposes = Map.new(vaults, &{&1["name"], &1["purpose"]})
      assert purposes["Main"] == "Short one."
      assert String.length(purposes["Two"]) in 5_900..6_000
      assert String.ends_with?(purposes["Two"], "Ten chars. ...")
    end

    test "a purpose in any script comes back whole", ctx do
      # Each holds the byte 0x85, a line break to a regex that reads bytes.
      for {text, i} <-
            Enum.with_index(["Notatki są tutaj.", "Все хорошо.", "Årsrapporter.", "工作内容"]) do
        {:ok, vault, _} = Engram.Vaults.register_vault(ctx.user, "V#{i}", Ecto.UUID.generate())
        note(%{ctx | vault: vault}, "_index.md", text)
        assert {_, %{"vaults" => vaults}} = call(ctx, "list_vaults", %{})
        assert Enum.find(vaults, &(&1["name"] == "V#{i}"))["purpose"] == text
      end
    end

    test "a line that starts with a tag is not a heading", ctx do
      note(ctx, "_index.md", "# Main\n\n#clients go here")

      assert {_, %{"vaults" => [%{"purpose" => "#clients go here"}]}} =
               call(ctx, "list_vaults", %{})
    end

    test "a key limited to one vault never sees the other's purpose", ctx do
      {:ok, hidden, _} = Engram.Vaults.register_vault(ctx.user, "Hidden", Ecto.UUID.generate())
      note(ctx, "_index.md", "MINE")
      note(%{ctx | vault: hidden}, "_index.md", "HIDDEN")
      {:ok, key, api_key} = Engram.Accounts.create_api_key(ctx.user, "one vault")

      Engram.Repo.insert_all("api_key_vaults", [
        %{api_key_id: Ecto.UUID.dump!(api_key.id), vault_id: Ecto.UUID.dump!(ctx.vault.id)}
      ])

      {text, _} = call(%{ctx | key: key}, "list_vaults", %{})
      assert text =~ "MINE"
      refute text =~ "HIDDEN"
    end

    test "a purpose under the limit is never cut", ctx do
      note(ctx, "_index.md", String.duplicate("é", 900))
      assert {_, %{"vaults" => [%{"purpose" => purpose}]}} = call(ctx, "list_vaults", %{})
      assert purpose == String.duplicate("é", 900)
    end

    test "says nothing without an index, or with an empty one", ctx do
      assert {_, %{"vaults" => [vault]}} = call(ctx, "list_vaults", %{})
      refute Map.has_key?(vault, "purpose")
      note(ctx, "_index.md", "---\ntags: [x]\n---\n\n")
      assert {_, %{"vaults" => [vault]}} = call(ctx, "list_vaults", %{})
      refute Map.has_key?(vault, "purpose")
    end
  end

  describe "list_folder" do
    test "starts with the closest index, then those above it", ctx do
      note(ctx, "_index.md", "TOP rules")
      note(ctx, "Clients/_Index.md", "CLIENT rules")
      note(ctx, "Clients/Acme/A.md", "a")
      note(ctx, "Other/_index.md", "OTHER rules")
      assert {text, %{"index" => index}} = call(ctx, "list_folder", %{"folder" => "Clients/Acme"})
      assert index =~ ~r/Clients\/_Index\.md.*CLIENT rules.*TOP rules/s
      refute index =~ "OTHER"
      assert String.starts_with?(text, index)
      assert text =~ "Clients/Acme/A.md"
    end

    test "an empty index counts as missing", ctx do
      note(ctx, "_index.md", "TOP rules")
      note(ctx, "A/_index.md", "\n  \n")
      note(ctx, "A/n.md", "n")
      assert {_, %{"index" => index}} = call(ctx, "list_folder", %{"folder" => "A"})
      refute index =~ "A/_index.md"
      assert index =~ "TOP rules"
    end

    test "a long index is cut at a line end and says so", ctx do
      note(ctx, "_index.md", Enum.map_join(1..2_000, "\n", &"line #{&1}"))
      assert {_, %{"index" => index}} = call(ctx, "list_folder", %{})
      assert byte_size(index) < 4_400
      assert index =~ ~r/\nline \d+\nCut here\. Read the rest with read_notes\./
    end

    test "a heading over one long paragraph keeps the paragraph", ctx do
      note(ctx, "_index.md", "# Rules\n\nName notes ą " <> String.duplicate("ąb ", 2_000))
      assert {_, %{"index" => index}} = call(ctx, "list_folder", %{})
      assert index =~ "Name notes ą"
      assert String.valid?(index)
      assert byte_size(index) in 3_900..4_400
    end

    test "all indexes together stay under the reply limit", ctx do
      for path <- ~w(_index.md A/_index.md A/B/_index.md A/B/C/_index.md),
          do: note(ctx, path, String.duplicate("word word\n", 600))

      assert {_, %{"index" => index}} = call(ctx, "list_folder", %{"folder" => "A/B/C"})
      assert byte_size(index) <= 8_600
      assert index =~ "(A/B/C/_index.md)"
      assert index =~ "(A/B/_index.md)"
      refute index =~ "(_index.md)"
    end

    test "only the first page carries it", ctx do
      note(ctx, "_index.md", "TOP rules")
      for n <- 1..3, do: note(ctx, "n#{n}.md", "x")

      assert {_, %{"next_cursor" => cursor, "index" => _}} =
               call(ctx, "list_folder", %{"limit" => 1})

      assert is_binary(cursor)
      {text, page} = call(ctx, "list_folder", %{"limit" => 1, "cursor" => cursor})
      refute Map.has_key?(page, "index")
      refute text =~ "TOP rules"
    end
  end

  describe "setup_index" do
    defp indexed(ctx, path, content),
      do: Engram.FieldCatalogHelpers.write_indexed!(ctx.user, ctx.vault, path, content)

    defp overview(ctx, args \\ %{}), do: call(ctx, "setup_index", args)

    test "counts tags and properties of the folder alone, folders below included", ctx do
      indexed(ctx, "Labs/a.md", "---\ntags: [labs]\nprovider: Reyes\nglucose: 90\n---\nx")
      indexed(ctx, "Labs/2026/b.md", "---\ntags: [labs, cbc]\nprovider: Reyes\n---\nx")
      indexed(ctx, "Other/c.md", "---\ntags: [work]\nstatus: draft\n---\nx")
      {text, reply} = overview(ctx, %{"folder" => "Labs"})
      facts = reply["overview"]
      assert text =~ facts
      assert facts =~ "**Notes here and below:** 2"
      assert facts =~ "**Tags**, of 2 notes: labs 2, cbc 1"
      assert facts =~ "| provider | string | 2 |  | Reyes (2) |"
      assert facts =~ ~r/\| glucose \| number \| 1 \| 90/
      assert facts =~ "- Labs/2026 (1)"
      assert facts =~ "- Labs/2026/b.md"
      refute facts =~ "status"
      refute facts =~ "Other"
    end

    test "ends with the steps: a draft the user sees before anything is saved", ctx do
      note(ctx, "A/n.md", "x")
      {text, reply} = overview(ctx, %{"folder" => "A"})
      assert reply["folder"] == "A"
      assert reply["next"] =~ "NOTHING IS SAVED YET"
      assert reply["next"] =~ "Show the user the whole draft"
      assert reply["next"] =~ "save it with write_note at A/_index.md."
      assert String.ends_with?(text, reply["next"])
      assert {:error, :not_found} = Notes.get_note(ctx.user, ctx.vault, "A/_index.md")

      assert {_, %{"next" => next}} = overview(ctx)
      assert next =~ "with write_note at _index.md."
    end

    test "an index.md is offered to the user, not taken for the index", ctx do
      note(ctx, "A/Index.md", "A web page")
      {_, %{"index" => index, "next" => next}} = overview(ctx, %{"folder" => "A"})
      assert index =~ "A has NO index of its own"
      refute index =~ "A web page"
      assert next =~ "0. A/Index.md is there"
      assert next =~ "with move_item, from A/Index.md to A/_index.md."
      {_, %{"next" => next}} = overview(ctx)
      refute next =~ "is there"
      assert next =~ "in the language of the notes"
    end

    test "a blank index is filled, not moved onto or duplicated", ctx do
      note(ctx, "A/_Index.md", "---\ntags: [x]\n---\n")
      note(ctx, "A/Index.md", "old links")
      {_, %{"index" => index, "next" => next}} = overview(ctx, %{"folder" => "A"})
      refute next =~ "move_item"
      refute next =~ "A/_index.md"
      refute index =~ "A/_index.md"
      assert next =~ "put its text in A/_Index.md"
      assert next =~ "write_note at A/_Index.md, with the base_hash"
    end

    test "the steps fit an empty folder, a read-only client and a request to sort notes", ctx do
      {_, %{"next" => next}} = overview(ctx)
      assert next =~ "With no notes yet, ask the user"
      assert next =~ "If you have no write_note, give the user the text"
      assert next =~ "asked to sort or move notes"
      note(ctx, "_index.md", "TOP rules")
      {_, %{"next" => next}} = overview(ctx)
      assert next =~ "If you have no edit_note, give the user the new text"
      assert next =~ "asked to sort or move notes"
    end

    test "with an index of its own the steps change that note, whatever its spelling", ctx do
      note(ctx, "A/_Index.md", "A rules")
      {_, %{"next" => next}} = overview(ctx, %{"folder" => "A"})
      assert next =~ "NOTHING IS CHANGED YET"
      assert next =~ "with edit_note on A/_Index.md."
      refute next =~ "write_note"
    end

    test "without an index says so and why it matters, and drafts nothing", ctx do
      note(ctx, "A/n.md", "x")
      {_, %{"index" => index}} = overview(ctx)
      assert index =~ "This vault has NO index of its own"
      assert index =~ "a note at _index.md"
      {_, %{"index" => index}} = overview(ctx, %{"folder" => "A"})
      assert index =~ "A has NO index of its own"
      assert index =~ "A/_index.md"
      # Only when asked to set one up.
      {text, page} = call(ctx, "list_folder", %{"folder" => "A"})
      refute Map.has_key?(page, "index")
      refute text =~ "NO index"
    end

    test "with an index shows it, and marks every folder that has one", ctx do
      note(ctx, "_index.md", "TOP rules")
      note(ctx, "A/B/C/_INDEX.md", "DEEP rules")
      note(ctx, "A/B/D/n.md", "x")
      {_, reply} = overview(ctx)
      assert reply["index"] =~ "TOP rules"
      refute reply["index"] =~ "NO index"
      assert reply["overview"] =~ ~r/own index:\*\*\n- A\/B\/C$/m
      # Three levels down without one: counted, not listed.
      assert reply["overview"] =~ "- A/B (2)"
      refute reply["overview"] =~ "- A/B/D ("

      {_, %{"index" => index}} = overview(ctx, %{"folder" => "A/B"})
      assert index =~ "the one below, from further up, applies"
      assert index =~ "TOP rules"
    end

    test "folders alike are cut to a few and a count", ctx do
      for n <- 10..29, do: note(ctx, "Clients/C#{n}/n.md", "x")
      note(ctx, "Clients/C25/_index.md", "rules")
      {_, %{"overview" => facts}} = overview(ctx)
      assert facts =~ "- Clients/C10 (1)"
      assert facts =~ "- 15 more in Clients (16)"
      refute facts =~ "- Clients/C20 ("
      # A folder with its own index is named wherever it is.
      assert facts =~ ~r/^- Clients\/C25$/m
    end

    test "a folder that is not there is an error", ctx do
      conn = put_req_header(build_conn(), "authorization", "Bearer #{ctx.key}")
      args = %{"vault_id" => ctx.vault.id, "folder" => "Nope"}

      result =
        conn |> call_tool("setup_index", args) |> json_response(200) |> Map.fetch!("result")

      assert result["isError"]
    end

    test "user text cannot break the table", ctx do
      indexed(ctx, "a.md", "---\nk: \"a | b\"\nesc: 'c\\|d'\n---\nx")
      {_, %{"overview" => facts}} = overview(ctx)
      assert facts =~ "a \\| b (1)"
      assert facts =~ ~S[c\\\|d (1)]
    end

    test "listed and callable with the flag on only", ctx do
      names = fn -> Enum.map(Tools.wire_list(), & &1["name"]) end
      assert "setup_index" in names.()
      Engram.ServiceConfig.put_override(:mcp_vault_index, false)
      refute "setup_index" in names.()
      assert refused(ctx, "setup_index", %{}) =~ "not available"
    end
  end

  describe "a vault's own index name" do
    @spanish [
      "Reunión con el equipo de diseño",
      "Cómo renovar el pasaporte",
      "Revisión semanal",
      "Lista de la compra",
      "Ideas para el jardín"
    ]

    defp spanish(ctx), do: for(t <- @spanish, do: note(ctx, "Notas/#{t}.md", "# #{t}\n\nx"))

    defp named(ctx) do
      {:ok, vault} = Engram.Vaults.get_vault(ctx.user, ctx.vault.id)
      vault.index_name
    end

    test "is suggested in the language of the notes, and set by the first index saved", ctx do
      spanish(ctx)
      {_, %{"next" => next, "index" => index}} = call(ctx, "setup_index", %{"folder" => "Notas"})
      assert next =~ "save it with write_note at Notas/_índice.md."
      assert next =~ "every index of this vault will be named _índice.md"
      assert index =~ "Notas/_índice.md"
      assert named(ctx) == nil

      {text, _} =
        call(ctx, "write_note", %{"path" => "Notas/_Índice.md", "content" => "REGLAS"})

      assert text =~ "Every index of this vault is now named _índice.md"
      assert named(ctx) == "_índice.md"

      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "Notas/n.md", "content" => "x"})

      assert index =~ "REGLAS"
      {_, %{"next" => next}} = call(ctx, "setup_index", %{})
      assert next =~ "with write_note at _índice.md."
      refute next =~ "every index of this vault"
    end

    test "is never changed by a save once there is an index or a name", ctx do
      note(ctx, "_index.md", "RULES")
      spanish(ctx)
      {_, %{"next" => next}} = call(ctx, "setup_index", %{"folder" => "Notas"})
      assert next =~ "with write_note at Notas/_index.md."
      call(ctx, "write_note", %{"path" => "Notas/_índice.md", "content" => "x"})
      assert named(ctx) == nil

      {:ok, _} = Engram.Vaults.update_vault(ctx.user, ctx.vault.id, %{index_name: "_reglas"})
      call(ctx, "write_note", %{"path" => "Otras/_índice.md", "content" => "x"})
      assert named(ctx) == "_reglas.md"
    end

    test "is set by the rename setup_index asks for", ctx do
      spanish(ctx)
      note(ctx, "Notas/index.md", "REGLAS")
      {_, %{"next" => next}} = call(ctx, "setup_index", %{"folder" => "Notas"})
      assert next =~ "from Notas/index.md to Notas/_índice.md."

      {text, _} =
        call(ctx, "move_item", %{"paths" => ["Notas/index.md"], "to" => "Notas/_índice.md"})

      assert text =~ "now named _índice.md"
      assert named(ctx) == "_índice.md"
      {_, %{"index" => index}} = call(ctx, "setup_index", %{"folder" => "Notas"})
      assert index =~ "REGLAS"
      refute index =~ "NO index"
    end

    test "a note already there is not taken for an index, nor written over", ctx do
      spanish(ctx)
      note(ctx, "Notas/_índice.md", "- [[x]]")
      call(ctx, "append_to_note", %{"path" => "Notas/_índice.md", "text" => "- [[y]]"})
      assert named(ctx) == nil

      {_, %{"next" => next, "index" => index}} =
        call(ctx, "setup_index", %{"folder" => "Notas"})

      assert index =~ "Notas/_índice.md is there"
      assert next =~ "note name to _índice.md"
      assert next =~ "Never replace its text"
      refute next =~ "write_note"
    end

    test "moving a note that already had the name names nothing", ctx do
      spanish(ctx)
      note(ctx, "Notas/_índice.md", "- [[x]]")
      call(ctx, "move_item", %{"paths" => ["Notas/_índice.md"], "to" => "Archivo/"})
      assert {:ok, _} = Notes.get_note(ctx.user, ctx.vault, "Archivo/_índice.md")
      assert named(ctx) == nil
    end

    test "the steps name the note that is there, and a blank one needs the setting", ctx do
      spanish(ctx)
      note(ctx, "Notas/_Índice.md", "- [[x]]")
      {_, %{"next" => next}} = call(ctx, "setup_index", %{"folder" => "Notas"})
      assert next =~ "Read Notas/_Índice.md"

      note(ctx, "Otras/_índice.md", "---\ntags: [x]\n---\n")
      {_, %{"next" => next}} = call(ctx, "setup_index", %{"folder" => "Otras"})
      assert next =~ "with the base_hash of the empty note"
      assert next =~ "set the index note name to _índice.md"
      refute next =~ "every index of this vault will be named"
    end

    test "is set by a name suggested for this vault only; another word is told the name", ctx do
      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "A/_inhalt.md", "content" => "x"})

      assert index =~ "from A/_inhalt.md to A/_index.md."
      assert named(ctx) == nil
      spanish(ctx)

      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "B/Índice.md", "content" => "x"})

      assert index =~ "from B/Índice.md to B/_índice.md."
    end

    test "one the user set meanwhile is kept, the default too", ctx do
      for {given, stored} <- [{"_reglas", "_reglas.md"}, {" ", "_index.md"}] do
        {:ok, _} = Engram.Vaults.update_vault(ctx.user, ctx.vault.id, %{index_name: given})

        assert {:ok, %{index_name: ^stored}} =
                 Engram.Vaults.name_index(ctx.user, ctx.vault.id, "_índice.md")

        assert named(ctx) == stored
      end

      spanish(ctx)
      call(ctx, "write_note", %{"path" => "Notas/_índice.md", "content" => "x"})
      assert named(ctx) == "_index.md"
    end

    test "is the one every reply reads, in both forms of an accent", ctx do
      {:ok, _} = Engram.Vaults.update_vault(ctx.user, ctx.vault.id, %{index_name: "_índice"})
      note(ctx, String.normalize("A/_índice.md", :nfd), "REGLAS de A")
      note(ctx, "B/_índice.md", "REGLAS de B")
      note(ctx, "C/_index.md", "OLD rules")
      {:ok, vault} = Engram.Vaults.get_vault(ctx.user, ctx.vault.id)
      assert Enum.sort(VaultIndex.folders(ctx.user, vault)) == ["A", "B"]

      for {folder, rules} <- [{"A", "REGLAS de A"}, {"B", "REGLAS de B"}] do
        {_, %{"index" => index}} = call(ctx, "list_folder", %{"folder" => folder})
        assert index =~ rules
      end

      # An index under the name from before is offered, not lost.
      {_, %{"next" => next}} = call(ctx, "setup_index", %{"folder" => "C"})
      assert next =~ "from C/_index.md to C/_índice.md."

      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "D/Index.md", "content" => "x"})

      assert index =~ "from D/Index.md to D/_índice.md."
      assert index =~ "named _índice.md"
    end
  end

  describe "saves" do
    setup ctx do
      note(ctx, "_index.md", "TOP rules")
      note(ctx, "Clients/_index.md", "CLIENT rules")
      :ok
    end

    test "a new note gets the closest index alone", ctx do
      for {tool, args} <- [
            {"write_note", %{"path" => "Clients/Acme/New.md", "content" => "x"}},
            {"create_note",
             %{"title" => "T", "content" => "x", "suggested_folder" => "Clients/Acme"}},
            {"append_to_note", %{"path" => "Clients/Acme/App.md", "text" => "x"}}
          ] do
        {text, %{"index" => index}} = call(ctx, tool, args)
        assert index =~ "CLIENT rules", tool
        assert index =~ "Check the note fits it", tool
        refute index =~ "TOP rules", tool
        assert text =~ index, tool
      end
    end

    test "an append to a note that exists asks where the text belongs", ctx do
      note(ctx, "Clients/Acme.md", "a")

      {_, %{"index" => index}} =
        call(ctx, "append_to_note", %{"path" => "Clients/Acme.md", "text" => "b"})

      assert index =~ "CLIENT rules"
      assert index =~ "remove it here"
    end

    test "replacing a note, or saving an index, says nothing", ctx do
      {_, %{"content_hash" => hash}} =
        call(ctx, "write_note", %{"path" => "Clients/B.md", "content" => "x"})

      for args <- [
            %{"path" => "Clients/B.md", "content" => "y", "base_hash" => hash},
            %{"path" => "Clients/New/_index.md", "content" => "rules"}
          ] do
        {_, saved} = call(ctx, "write_note", args)
        refute Map.has_key?(saved, "index")
      end
    end

    test "a new note named Index.md is told the name an index needs", ctx do
      for {tool, args} <- [
            {"write_note", %{"path" => "Plays/Index.md", "content" => "- [[a]]"}},
            {"append_to_note", %{"path" => "Runs/index.md", "text" => "- [[a]]"}}
          ] do
        {text, %{"path" => path, "index" => index}} = call(ctx, tool, args)
        assert text =~ index
        assert index =~ "from #{path} to #{Path.dirname(path)}/_index.md."
        # It is an index itself: the one from further up does not apply to it.
        refute index =~ "TOP rules"
      end

      # At the top of a vault without one.
      {:ok, bare, _} = Engram.Vaults.register_vault(ctx.user, "Bare", Ecto.UUID.generate())

      {_, %{"index" => index}} =
        call(%{ctx | vault: bare}, "write_note", %{"path" => "Index.md", "content" => "x"})

      assert index =~ "from Index.md to _index.md."
    end

    test "Index.md says nothing of its name beside a real index, or once it is there", ctx do
      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "Clients/Index.md", "content" => "x"})

      refute index =~ "move_item"
      assert index =~ "CLIENT rules"

      note(ctx, "Plays/Index.md", "mine")

      {_, structured} =
        call(ctx, "append_to_note", %{"path" => "Plays/Index.md", "text" => "more"})

      refute structured["index"] =~ "move_item"
    end

    test "Index.md in a new folder still names the folders beside it", ctx do
      Engram.Repo.with_tenant!(ctx.user.id, fn ->
        Engram.Repo.update_all(Engram.Folders.Folder,
          set: [inserted_at: ~U[2026-01-01 00:00:00.000000Z]]
        )
      end)

      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "Client/Index.md", "content" => "x"})

      assert index =~ "Folders already in the vault: Clients."
      assert index =~ "from Client/Index.md to Client/_index.md."
    end

    test "Index.md beside an empty _index.md is not told to move onto it", ctx do
      note(ctx, "Plays/_index.md", "---\ntags: [x]\n---\n")

      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "Plays/Index.md", "content" => "x"})

      refute index =~ "move_item"
      assert index =~ "put its text in Plays/_index.md"
    end

    test "a save that makes a folder names the ones already beside it", ctx do
      note(ctx, "Clients/Birch/a.md", "a")

      Engram.Repo.with_tenant!(ctx.user.id, fn ->
        Engram.Repo.update_all(Engram.Folders.Folder,
          set: [inserted_at: ~U[2026-01-01 00:00:00.000000Z]]
        )
      end)

      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "Clients/birch co/2026/n.md", "content" => "x"})

      assert index =~ "This made a new folder. Folders already in Clients: Birch."

      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "Clients/Birch/b.md", "content" => "x"})

      refute index =~ "new folder"
    end

    test "a new folder at the top names the top folders", ctx do
      Engram.Repo.with_tenant!(ctx.user.id, fn ->
        Engram.Repo.update_all(Engram.Folders.Folder,
          set: [inserted_at: ~U[2026-01-01 00:00:00.000000Z]]
        )
      end)

      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "New/n.md", "content" => "x"})

      assert index =~ "Folders already in the vault: Clients."
    end

    test "stays at 2 KB", ctx do
      note(ctx, "Big/_index.md", String.duplicate("word word\n", 2_000))

      {_, %{"index" => index}} =
        call(ctx, "write_note", %{"path" => "Big/a.md", "content" => "x"})

      assert byte_size(index) <= 2_400
    end
  end

  describe "properties of the notes found" do
    test "list_folder shows the ones asked for, in any case, and says which have none", ctx do
      note(ctx, "a.md", "---\nStatus: draft\ndue: 2026-01-02\ntags: [x, y]\nmood: good\n---\nx")
      note(ctx, "b.md", "x")
      args = %{"properties" => ["status", "tags", "due"]}
      {text, %{"notes" => notes}} = call(ctx, "list_folder", args)
      shown = Map.new(notes, &{&1["path"], &1["properties"]})
      assert %{"Status" => "draft", "tags" => ["x", "y"], "due" => "2026-01-02"} = shown["a.md"]
      refute Map.has_key?(shown["a.md"], "mood")
      assert shown["b.md"] == %{}
      assert text =~ "- a.md: Status: draft"
      assert text =~ "- b.md: none of these"
    end

    test "search_notes shows them and finds the notes missing one", ctx do
      write = &Engram.FieldCatalogHelpers.write_indexed!(ctx.user, ctx.vault, &1, &2)
      write.("a.md", "---\nstatus: draft\nmood: good\n---\nx")
      write.("b.md", "---\nmood: bad\n---\nx")

      args = %{
        "fields" => [%{"key" => "status", "op" => "missing"}],
        "properties" => ["mood"]
      }

      assert {_, %{"results" => [%{"source_path" => "b.md", "properties" => %{"mood" => "bad"}}]}} =
               call(ctx, "search_notes", args)
    end

    test "across vaults each result shows its own note's", ctx do
      {:ok, other, _} = Engram.Vaults.register_vault(ctx.user, "Other", Ecto.UUID.generate())
      note(ctx, "a.md", "---\nmood: here\n---\nx")
      note(%{ctx | vault: other}, "a.md", "---\nmood: there\n---\nx")
      conn = put_req_header(build_conn(), "authorization", "Bearer #{ctx.key}")

      result =
        conn
        |> call_tool("search_notes", %{"properties" => ["mood"]})
        |> json_response(200)
        |> get_in(["result", "structuredContent", "results"])

      assert Map.new(result, &{&1["vault_id"], &1["properties"]["mood"]}) ==
               %{to_string(ctx.vault.id) => "here", to_string(other.id) => "there"}
    end

    test "a long list says how many notes were not read", ctx do
      for n <- 1..63, do: note(ctx, "n#{n}.md", "---\nmood: good\n---\nx")
      {text, %{"notes" => notes}} = call(ctx, "list_folder", %{"properties" => ["mood"]})
      assert Enum.count(notes, & &1["properties"]) == 60
      assert text =~ "Left out for 3 more notes."
    end

    test "names past the tenth are named as not looked up", ctx do
      note(ctx, "b.md", "---\np12: only\n---\nx")
      names = for n <- 1..12, do: "p#{n}"
      {text, _} = call(ctx, "list_folder", %{"properties" => names})
      assert text =~ "Not looked up: p11, p12. Ask for at most 10 at a time."
    end

    test "a name finds the property under the names a filter takes for it", ctx do
      note(ctx, "a.md", "---\ndate: 2026-01-02\nmodified: 2026-01-03\nresource: web\n---\nx")
      args = %{"properties" => ~w(created updated source)}
      {_, %{"notes" => [note]}} = call(ctx, "list_folder", args)
      assert %{"date" => _, "modified" => _, "resource" => "web"} = note["properties"]
    end

    test "frontmatter that cannot be read is not called empty", ctx do
      note(ctx, "a.md", "---\nstatus: draft\nbad: [1, 2\n---\nx")
      {text, %{"notes" => [note]}} = call(ctx, "list_folder", %{"properties" => ["status"]})
      assert text =~ "- a.md: its frontmatter cannot be read"
      refute Map.has_key?(note, "properties")
    end

    test "a property whose value cannot be read is not called absent", ctx do
      note(ctx, "a.md", "---\ndate: {{date}}\nmood: {1: a}\nok: 1\n---\nx")
      args = %{"properties" => ~w(date mood)}
      {text, %{"notes" => [note]}} = call(ctx, "list_folder", args)
      refute text =~ "none of these"
      assert note["properties"] == %{"date" => "{{date}}", "mood" => "{1: a}"}
    end

    test "a note too long to show leaves room for the ones after it", ctx do
      long = Enum.map_join(1..10, "\n", &"p#{&1}: #{String.duplicate("😀", 200)}")
      names = for n <- 1..10, do: "p#{n}"
      for path <- ~w(a b), do: note(ctx, "#{path}.md", "---\n#{long}\n---\nx")
      note(ctx, "c.md", "---\np1: short\n---\nx")
      {text, _} = call(ctx, "list_folder", %{"properties" => names})
      assert text =~ "- c.md: p1: short"
      assert text =~ "Left out for 1 more notes."
    end

    test "the read limit is shared by the vaults of one reply", ctx do
      body = Base.encode64(:crypto.strong_rand_bytes(525_000))

      for n <- 1..4 do
        {:ok, vault, _} =
          Engram.Vaults.register_vault(ctx.user, "V#{n}", Ecto.UUID.generate())

        for path <- ~w(a b),
            do: note(%{ctx | vault: vault}, "#{path}.md", "---\nk: v\n---\n#{body}")

        vault
      end

      vaults = Engram.Vaults.list_vaults(ctx.user)

      rows =
        for vault <- vaults,
            path <- ~w(a.md b.md),
            do: %{"source_path" => path, "vault_id" => to_string(vault.id)}

      {:ok, _, %{"results" => shown}} =
        Engram.MCP.ShownProperties.add(
          {:ok, "found", %{"results" => rows}},
          "search_notes",
          ctx.user,
          {:cross_vault, vaults},
          %{"properties" => ["k"]}
        )

      # 700 kB each and 2 MB for the reply: three notes, not one or two per vault.
      assert Enum.count(shown, & &1["properties"]) == 3
    end

    test "names that are not a list of text are refused", ctx do
      for bad <- [%{"a" => 1}, 5, true, "date, modified", [["date"]]],
          tool <- ~w(list_folder search_notes),
          do: assert(refused(ctx, tool, %{"properties" => bad}) =~ "properties")
    end

    test "with the flag off the argument is unknown", ctx do
      Engram.ServiceConfig.put_override(:mcp_vault_index, false)

      for tool <- ~w(list_folder search_notes),
          do:
            assert(
              refused(ctx, tool, %{"properties" => ["mood"]}) =~ ~s(Unknown argument "properties")
            )
    end
  end

  describe "new properties and values" do
    defp with_status(ctx) do
      for {status, n} <- Enum.with_index(~w(approved approved draft draft)) do
        content = "---\nstatus: #{status}\nissue: abc-#{n}\ntags: [tax]\n---\nx"
        Engram.FieldCatalogHelpers.write_indexed!(ctx.user, ctx.vault, "S/n#{n}.md", content)
      end
    end

    defp save(ctx, frontmatter, path \\ "S/new.md") do
      {text, reply} =
        call(ctx, "write_note", %{"path" => path, "content" => "---\n#{frontmatter}\n---\nx"})

      if reply["new_properties"], do: assert(text =~ reply["new_properties"])
      reply["new_properties"]
    end

    test "a new value of a fixed set is named, with those in use", ctx do
      with_status(ctx)
      new = save(ctx, "status: approved-design")
      assert new =~ "- `status: approved-design`. In use: "
      assert new =~ "approved, draft" or new =~ "draft, approved"
    end

    test "values and names in use, in any case, say nothing", ctx do
      with_status(ctx)
      assert save(ctx, "Status: Approved\ntags: [tax]") == nil
    end

    test "a new value of free text says nothing", ctx do
      with_status(ctx)
      assert save(ctx, "issue: abc-99") == nil
    end

    test "another spelling of a value or a name is matched to the one in use", ctx do
      with_status(ctx)
      new = save(ctx, "tags: [taxes]\nissues: abc-1")
      assert new =~ "- `tags: taxes`, like `tax` in use"
      assert new =~ "- property `issues`, like `issue` in use"
    end

    test "a new property is named where the folder's notes have properties", ctx do
      with_status(ctx)
      new = save(ctx, "mood: good")
      assert new =~ "- property `mood`\n"
      assert new =~ ~r/Properties in this folder: .*status/
      assert save(ctx, "weather: good", "Empty/n.md") == nil
    end

    test "a property of another vault or a deleted note is not in use", ctx do
      {:ok, other, _} = Engram.Vaults.register_vault(ctx.user, "Other", Ecto.UUID.generate())
      with_status(%{ctx | vault: other})
      assert save(ctx, "status: approved-design") == nil

      with_status(ctx)
      for n <- 0..3, do: Engram.Notes.delete_note(ctx.user, ctx.vault, "S/n#{n}.md")
      assert save(ctx, "status: approved-design") == nil
    end

    test "update_frontmatter reports what the call set, not the rest", ctx do
      with_status(ctx)
      note(ctx, "S/u.md", "---\nmood: good\n---\nx")

      {_, reply} =
        call(ctx, "update_frontmatter", %{"path" => "S/u.md", "set" => %{"status" => "aproved"}})

      assert reply["new_properties"] =~ "`status: aproved`"
      refute reply["new_properties"] =~ "mood"
    end

    test "with the flag off nothing is said", ctx do
      with_status(ctx)
      Engram.ServiceConfig.put_override(:mcp_vault_index, false)
      assert save(ctx, "status: approved-design") == nil
    end
  end

  test "a failed index read keeps the reply" do
    reply = {:ok, "Note saved: a.md", %{"path" => "a.md"}}
    vault = %{id: Ecto.UUID.generate()}
    # Not a user: every read fails.
    assert VaultIndex.add(reply, "write_note", %{}, vault, %{}) == reply
  end

  test "an exit while reading keeps the reply", ctx do
    reply = {:ok, "- V", %{"vaults" => [%{"id" => "x", "name" => "V"}]}}
    vaults = Stream.map([1], fn _ -> exit(:timeout) end)
    assert VaultIndex.add(reply, "list_vaults", ctx.user, vaults, %{}) == reply
  end

  test "a failed new-property check keeps the index", ctx do
    note(ctx, "_index.md", "TOP rules")
    Engram.Repo.query!("ALTER TABLE note_attrs RENAME TO note_attrs_gone")
    reply = {:ok, "Note created: a.md", %{"path" => "a.md"}}
    args = %{"content" => "---\nstatus: x\n---\nx"}

    assert {:ok, text, saved} =
             VaultIndex.add(reply, "create_note", ctx.user, ctx.vault, args)

    assert text =~ "TOP rules"
    refute Map.has_key?(saved, "new_properties")
  end

  test "with the flag off nothing changes", ctx do
    note(ctx, "_index.md", "TOP rules")
    on = Tools.wire_list()
    Engram.ServiceConfig.put_override(:mcp_vault_index, false)
    off = Tools.wire_list()
    assert {text, page} = call(ctx, "list_folder", %{})
    refute Map.has_key?(page, "index")
    refute text =~ "TOP rules"

    assert {text, saved} = call(ctx, "write_note", %{"path" => "a.md", "content" => "x"})
    refute Map.has_key?(saved, "index")
    refute text =~ "TOP rules"
    assert {text, %{"vaults" => [vault]}} = call(ctx, "list_vaults", %{})
    refute Map.has_key?(vault, "purpose")
    refute text =~ "TOP rules"

    for %{"outputSchema" => schema} <- off do
      json = Jason.encode!(schema)
      refute json =~ ~s("index":)
      refute json =~ ~s("purpose":)
    end

    size = fn tools ->
      Enum.sum_by(
        tools,
        &(String.length(&1["description"]) + String.length(Jason.encode!(&1["inputSchema"])))
      )
    end

    assert on != off
    # The model-facing text has no room left (`Engram.MCP.ToolsBudgetTest`).
    assert size.(on) <= size.(off)
    refute inspect(off, limit: :infinity, printable_limit: :infinity) =~ "after its index"
  end
end
