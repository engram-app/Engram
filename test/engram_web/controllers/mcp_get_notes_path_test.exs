defmodule EngramWeb.McpGetNotesPathTest do
  @moduledoc """
  The MCP `read_notes` response path end to end (controller -> handler ->
  batch read -> render -> JSON): the exact bytes a client gets, and what one
  call costs the request process.

  The `:bench` cases print peak process heap and time per call at three
  sizes (BENCH=1, never in the default run).
  """
  use EngramWeb.ConnCase, async: true

  alias Engram.ProcessPeak

  setup %{conn: conn} do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Path Vault", Ecto.UUID.generate())
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)
    %{conn: put_req_header(conn, "authorization", "Bearer #{api_key}"), user: user, vault: vault}
  end

  # Markdown the way notes look: headings, lists, quotes, code with
  # backslashes, wikilinks, tabs, non-ASCII. Lines of ~60 bytes, so a JSON
  # string carries one `\n` escape per line.
  defp markdown(i, bytes) do
    block =
      "## Section #{i}\n\nA paragraph about \"quoted\" things, café, naïve, 日本語 and 🙂.\n" <>
        "- item with [[Link #{i}]] and #tag\n- path C:\\Users\\todd\\notes\t(tab)\n\n" <>
        "```elixir\ndef f(x), do: \"\#{x}\\n\"\n```\n\n> a quote line\n\n"

    "---\ntags: [bench, n#{i}]\n---\n# Note #{i}\n\n" <>
      String.duplicate(block, max(div(bytes, byte_size(block)), 1))
  end

  defp put_notes(user, vault, count, bytes, folder \\ "Bench") do
    for i <- 1..count do
      path = "#{folder}/Note #{i}.md"

      {:ok, _} =
        Engram.Notes.upsert_note(
          user,
          vault,
          %{"path" => path, "content" => markdown(i, bytes), "mtime" => 1_000.0},
          actor: "api"
        )

      path
    end
  end

  defp get_notes(conn, args) do
    post(conn, "/api/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 7,
      "method" => "tools/call",
      "params" => %{"name" => "read_notes", "arguments" => args}
    })
  end

  # Every shape a read_notes reply takes, with strings on both sides of
  # `Engram.JsonStrings.min_bytes/0` and every byte class JSON escapes.
  @golden "test/support/fixtures/mcp_get_notes_golden.json"

  defp golden_notes do
    long =
      String.duplicate("Line with \"quotes\", back\\slash, tab\t, café 🙂 \u2028 \u007F.\n", 60)

    [
      {"Golden/Front.md", "---\ntitle: Front Title\ntags: [a, b]\n---\nBody text.\n" <> long},
      {"Golden/H1.md", "# Heading One\n\nshort body with \u0001 and \u001F control bytes"},
      {"Golden/Plain.md", "no heading, [[Golden/H1]] link and #tag\n" <> long},
      {"Golden/Empty.md", ""}
    ]
  end

  defp golden_calls(paths) do
    [
      %{"paths" => paths ++ ["Golden/Missing.md"]},
      %{"paths" => paths, "include_links" => true},
      %{"paths" => ["Golden/Front.md"], "outline" => true},
      %{"paths" => ["Golden/Plain.md"], "include_links" => true}
    ]
  end

  # The reply bytes with what varies per run made fixed: the content hashes
  # (keyed per user) and the server version.
  defp normalize(body, hashes) do
    vsn = to_string(Application.spec(:engram, :vsn))

    hashes
    |> Enum.reduce(body, fn {path, hash}, acc -> String.replace(acc, hash, "HASH(#{path})") end)
    |> String.replace(~s("version":"#{vsn}"), ~s("version":"VSN"))
  end

  test "read_notes replies are byte for byte the golden bytes", %{conn: conn} = ctx do
    vault = ctx.vault

    hashes =
      for {path, content} <- golden_notes() do
        {:ok, note} =
          Engram.Notes.upsert_note(
            ctx.user,
            vault,
            %{"path" => path, "content" => content, "mtime" => 1_000.0},
            actor: "api"
          )

        {path, note.content_hash}
      end

    vault_id = to_string(vault.id)

    bodies =
      for args <- golden_calls(Enum.map(golden_notes(), &elem(&1, 0))) do
        conn = get_notes(conn, Map.merge(args, %{"vault_id" => vault_id, "format" => "both"}))
        assert conn.status == 200
        normalize(conn.resp_body, hashes)
      end

    got = Enum.join(bodies, "\n")

    if System.get_env("GOLDEN_WRITE") == "1", do: File.write!(@golden, got)

    assert got == File.read!(@golden)
  end

  # Jason's escape of a note body builds a slice and two list cells per
  # escaped byte on the request process's heap. The body is escaped in
  # Rust instead (`Engram.JsonStrings`), ONCE: the text block and
  # structuredContent share that escape (`Engram.JsonStrings.Text`), and
  # nothing else of that size is escaped.
  test "each note body is escaped by the json_string NIF once for the whole reply", ctx do
    vault = ctx.vault
    paths = put_notes(ctx.user, vault, 2, 20_000)
    ref = make_ref()
    test_pid = self()

    :telemetry.attach(
      "json-string-#{inspect(ref)}",
      [:engram, :nif, :call, :stop],
      # The handler is global and this module is async: count only this
      # test's request (its process or a task it started), not a json_string
      # call of a test running alongside.
      fn _, m, %{nif: nif}, _ ->
        mine = self() == test_pid or test_pid in Process.get(:"$callers", [])
        if nif == :json_string and mine, do: send(test_pid, {ref, m.input_bytes})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("json-string-#{inspect(ref)}") end)

    args = %{"paths" => paths, "vault_id" => to_string(vault.id), "format" => "both"}
    conn = get_notes(ctx.conn, args)
    assert conn.status == 200

    reply = Jason.decode!(conn.resp_body)["result"]
    [%{"text" => text}] = reply["content"]
    contents = Enum.map(reply["structuredContent"]["notes"], & &1["content"])

    next = fn ->
      receive do
        {^ref, n} -> n
      after
        0 -> nil
      end
    end

    sizes = Stream.repeatedly(next) |> Enum.take_while(& &1) |> Enum.sort()

    assert sizes == Enum.sort(Enum.map(contents, &byte_size/1))
    assert Enum.all?(contents, &String.contains?(text, &1))
  end

  # The MCP reply is rendered with each body escaped once and shared by the
  # text block and structuredContent (`Handlers.get_notes_wire/3`). Its JSON
  # must be the bytes of the plain render (`handle/4`, a joined binary and
  # plain strings) for every shape a call takes, including a note over 1 MB,
  # a note cut into parts, the appended deprecation/legal lines and
  # an empty note.
  test "the wire render encodes to the plain render's bytes, call by call", ctx do
    alias Engram.JsonStrings
    alias Engram.JsonStrings.Text
    alias Engram.MCP.Handlers

    vault = ctx.vault
    small = put_notes(ctx.user, vault, 3, 3_000, "Small")
    big = put_notes(ctx.user, vault, 2, 2_500_000, "Big")

    {:ok, _} =
      Engram.Notes.upsert_note(
        ctx.user,
        vault,
        %{"path" => "Small/Empty.md", "content" => "", "mtime" => 1_000.0},
        actor: "api"
      )

    # A cursor is signed with the time, so each call's own one is made fixed.
    encode = fn text, structured ->
      %{"content" => [%{"type" => "text", "text" => text}], "structuredContent" => structured}
      |> JsonStrings.prepare()
      |> Jason.encode!()
      |> String.replace(structured["next_cursor"] || "no cursor", "CURSOR")
    end

    calls = [
      %{"paths" => small ++ ["Small/Empty.md", "Small/Missing.md"]},
      %{"paths" => small, "include_links" => true},
      %{"paths" => big ++ small},
      %{"paths" => big, "include_links" => true},
      %{"paths" => [hd(small)], "section" => "Section 1"},
      %{"paths" => [hd(big)], "section" => "Section 1", "include_links" => true},
      %{"paths" => small ++ big, "outline" => true}
    ]

    for args <- calls, args = Map.put(args, "format", "both") do
      {:ok, plain, plain_s} = Handlers.handle("read_notes", ctx.user, vault, args)

      {:ok, %Text{} = wire, wire_s} =
        Handlers.get_notes_wire(ctx.user, vault, args)

      assert wire.bytes == byte_size(plain)
      assert encode.(wire, wire_s) == encode.(plain, plain_s), "args: #{inspect(args)}"

      suffix = "\n\n(get_note is deprecated; use read_notes.) café"

      assert encode.(Text.append(wire, suffix), wire_s) ==
               encode.(Text.append(plain, suffix), plain_s)
    end
  end

  @tag :bench
  @tag timeout: 600_000
  test "bench: peak request-process heap and time per read_notes call", ctx do
    for {label, count, bytes} <- [
          {"5 x 40 KB", 5, 40_000},
          {"20 x 50 KB", 20, 50_000},
          {"20 x 200 KB", 20, 200_000}
        ] do
      vault = ctx.vault
      paths = put_notes(ctx.user, vault, count, bytes, label)
      args = %{"paths" => paths, "vault_id" => to_string(vault.id)}

      runs =
        for _ <- 1..7 do
          ProcessPeak.run(
            fn ->
              conn = get_notes(ctx.conn, args)
              200 = conn.status
              byte_size(conn.resp_body)
            end,
            allow: [Engram.Repo]
          )
        end

      # The first run warms caches (DEK, plans); report the rest.
      runs = tl(runs)
      peak = runs |> Enum.map(& &1.peak_bytes) |> Enum.sort() |> Enum.at(div(length(runs), 2))
      us = runs |> Enum.map(& &1.us) |> Enum.sort() |> Enum.at(div(length(runs), 2))

      IO.puts(
        "read_notes #{label}: body #{div(hd(runs).result, 1024)} KB, " <>
          "peak heap #{Float.round(peak / 1_048_576, 1)} MB, median #{Float.round(us / 1000, 1)} ms"
      )
    end
  end
end
