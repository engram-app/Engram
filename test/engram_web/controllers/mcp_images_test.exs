defmodule EngramWeb.McpImagesTest do
  @moduledoc "`read_notes` on one image path returns the picture (`Engram.MCP.Images`)."
  use EngramWeb.ConnCase, async: false

  alias Engram.Attachments
  alias Engram.MCP.Images
  alias Engram.Test.HookedStorage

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

  test "`both` carries the picture and structuredContent", ctx do
    store(ctx, "a.png", @png)
    result = read(ctx, %{"paths" => ["a.png"], "format" => "both"})
    assert [_] = images(result)
    assert %{"notes" => [%{"attachment" => %{"url" => _}}]} = result["structuredContent"]
  end

  test "a path that needs cleaning still shows its picture", ctx do
    store(ctx, "Shots/A.png", @png)

    for asked <- ["Shots/A.png ", "Shots/A%2Epng"] do
      result = read(ctx, %{"paths" => [asked]})
      assert [_] = images(result)
      assert hd(result["content"])["text"] =~ "/api/attachments/Shots/A.png"
    end
  end

  for {name, answer} <- [
        raises: quote(do: raise("storage down")),
        exits: quote(do: exit(:storage_down)),
        hangs: quote(do: Process.sleep(:infinity)),
        "finds no file": quote(do: {:error, :not_found})
      ] do
    test "the address survives a picture read that #{name}", ctx do
      store(ctx, "a.png", @png)
      HookedStorage.install()
      Application.put_env(:engram, :mcp_image_read_ms, 1_000)
      on_exit(fn -> Application.delete_env(:engram, :mcp_image_read_ms) end)

      test = self()

      for {fun, arity} <- Engram.Storage.behaviour_info(:callbacks),
          fun in [:get, :get_range, :get_range_version] do
        HookedStorage.hook({fun, arity}, fn _args ->
          send(test, :storage_read)
          unquote(answer)
        end)
      end

      result = read(ctx, %{"paths" => ["a.png"]})
      assert_received :storage_read
      refute result["isError"]
      assert images(result) == []
      assert hd(result["content"])["text"] =~ "/api/attachments/a.png"
      assert List.last(result["content"])["text"] =~ "could not be read"
    end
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
