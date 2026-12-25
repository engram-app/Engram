defmodule EngramWeb.McpImagesTest do
  @moduledoc "`read_notes` on one image path returns the picture (`Engram.MCP.Images`)."
  use EngramWeb.ConnCase, async: true

  alias Engram.Attachments
  alias Engram.MCP.Images

  @png <<0x89, "PNG\r\n", 0x1A, "\n", 1, 2, 3>>

  setup do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Main", Ecto.UUID.generate())
    {:ok, key, _} = Engram.Accounts.create_api_key(user, "k")
    lift_api_rps_cap!(user)
    Engram.ServiceConfig.put_override(:mcp_images, true)
    %{user: user, vault: vault, key: key}
  end

  defp store(ctx, path, content),
    do:
      {:ok, _} =
        Attachments.upsert_attachment(ctx.user, ctx.vault, %{path: path, content: content})

  defp read(ctx, args, key \\ nil) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{key || ctx.key}")
    |> call_tool("read_notes", Map.put_new(args, "vault_id", ctx.vault.id))
    |> json_response(200)
    |> Map.fetch!("result")
  end

  defp images(result), do: Enum.filter(result["content"], &(&1["type"] == "image"))

  defp description,
    do: Enum.find(Engram.MCP.Tools.wire_list(), &(&1["name"] == "read_notes"))["description"]

  test "one image path returns the picture after its download address", ctx do
    store(ctx, "Shots/A.PNG", @png)

    assert %{"content" => [%{"type" => "text", "text" => text}, image]} =
             read(ctx, %{"paths" => ["Shots/A.PNG"]})

    assert text =~ "Shots/A.PNG"
    assert image == %{"type" => "image", "data" => Base.encode64(@png), "mimeType" => "image/png"}
  end

  test "the type is the one the bytes have", ctx do
    store(ctx, "a.jpg", @png)
    assert [%{"mimeType" => "image/png"}] = images(read(ctx, %{"paths" => ["a.jpg"]}))

    store(ctx, "b.png", "<svg onload=alert(1)>")
    result = read(ctx, %{"paths" => ["b.png"]})
    assert images(result) == []
    assert List.last(result["content"])["text"] =~ "not a picture"
  end

  test "a file over the limit keeps its address and says why", ctx do
    store(ctx, "ok.png", @png <> String.duplicate("x", Images.max_bytes() - byte_size(@png)))
    assert [_] = images(read(ctx, %{"paths" => ["ok.png"]}))

    store(ctx, "big.png", @png <> String.duplicate("x", Images.max_bytes()))
    result = read(ctx, %{"paths" => ["big.png"]})
    assert images(result) == []
    assert hd(result["content"])["text"] =~ "/api/attachments/big.png"
    assert List.last(result["content"])["text"] =~ "too large"
  end

  test "no picture for several paths, json, other files, or with the flag off", ctx do
    store(ctx, "a.png", @png)
    store(ctx, "b.pdf", "%PDF-1.7")
    assert [_] = images(read(ctx, %{"paths" => ["a.png"]}))

    assert images(read(ctx, %{"paths" => ["a.png", "a.png"]})) == []
    assert images(read(ctx, %{"paths" => ["a.png"], "format" => "json"})) == []
    assert images(read(ctx, %{"paths" => ["b.pdf"]})) == []
    assert images(read(ctx, %{"paths" => ["missing.png"]})) == []

    assert description() =~ "shows the picture"

    Engram.ServiceConfig.put_override(:mcp_images, false)
    assert images(read(ctx, %{"paths" => ["a.png"]})) == []
    refute description() =~ "picture"
  end

  test "a key limited to another vault gets no picture", ctx do
    store(ctx, "a.png", @png)
    {:ok, other, _} = Engram.Vaults.register_vault(ctx.user, "Other", Ecto.UUID.generate())
    {:ok, limited, row} = Engram.Accounts.create_api_key(ctx.user, "limited")

    Engram.Repo.insert_all("api_key_vaults", [
      %{api_key_id: Ecto.UUID.dump!(row.id), vault_id: Ecto.UUID.dump!(other.id)}
    ])

    assert [_] = images(read(ctx, %{"paths" => ["a.png"]}))
    result = read(ctx, %{"paths" => ["a.png"]}, limited)
    assert result["isError"]
    assert images(result) == []
  end
end
