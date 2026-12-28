defmodule Engram.JsonLibraryGuardTest do
  @moduledoc """
  JSON is encoded and decoded in Rust (`Engram.Native.json_decode/2`,
  `Engram.JsonStrings`), not by Jason, Elixir's `JSON` or OTP's `:json`.
  On a note body Rust is several times faster than Jason and keeps the escape
  lists off the process heap (`docs/context/native-nifs.md`).

  `@remaining` is what predates the rule, as references per file. It only
  shrinks: a new call fails, and so does a file with fewer calls than listed.

  A source scan, so it cannot see a library called through a dependency
  (`Phoenix.Controller.json/2`, Req's `:json`).
  """
  use ExUnit.Case, async: true

  @remaining %{
    "lib/engram/admin/client_locks.ex" => 1,
    "lib/engram/attachments/upload_links.ex" => 2,
    "lib/engram/aws/task_role.ex" => 2,
    "lib/engram/aws_kms/ex_aws.ex" => 1,
    "lib/engram/i18n.ex" => 1,
    "lib/engram/idempotency.ex" => 2,
    "lib/engram/json_strings.ex" => 1,
    "lib/engram/keyword_store/tantivy/token.ex" => 2,
    "lib/engram/legal/manifest.ex" => 1,
    "lib/engram/mcp/bulk_properties.ex" => 2,
    "lib/engram/mcp/citations.ex" => 1,
    "lib/engram/mcp/field_table.ex" => 1,
    "lib/engram/mcp/handlers.ex" => 3,
    "lib/engram/mcp/mentions.ex" => 1,
    "lib/engram/mcp/page.ex" => 1,
    "lib/engram/mcp/profile.ex" => 1,
    "lib/engram/mcp/resources.ex" => 2,
    "lib/engram/mcp/shown_properties.ex" => 1,
    "lib/engram/mcp/vault_index.ex" => 2,
    "lib/engram/notes/body_drift.ex" => 2,
    "lib/engram/notes/canvas_codec.ex" => 2,
    "lib/engram/notes/canvas_undo.ex" => 2,
    "lib/engram/notes/frontmatter.ex" => 3,
    "lib/engram/notes/frontmatter_edit.ex" => 3,
    "lib/engram/notes/key_aliases.ex" => 2,
    "lib/engram/notes/okf_fields.ex" => 1,
    "lib/engram/oauth/cimd/http_fetcher.ex" => 1,
    "lib/engram/parsers/markdown.ex" => 1,
    "lib/engram/secrets.ex" => 1,
    "lib/engram/service_config/flags.ex" => 2,
    "lib/engram/vault_tree.ex" => 1,
    "lib/engram/vector/qdrant.ex" => 3,
    "lib/engram_web/attachment_refusal_telemetry.ex" => 1,
    "lib/engram_web/controllers/attachments_controller.ex" => 1,
    "lib/engram_web/controllers/spa_controller.ex" => 1,
    "lib/engram_web/controllers/vault_tree_controller.ex" => 1,
    "lib/engram_web/controllers/webhook_controller.ex" => 3,
    "lib/engram_web/controllers/well_known_controller.ex" => 1,
    "lib/engram_web/csp.ex" => 1,
    "lib/engram_web/limit_response.ex" => 1,
    "lib/engram_web/plugs/halt.ex" => 1,
    "lib/engram_web/plugs/mcp_body_parser.ex" => 1,
    "lib/engram_web/plugs/mcp_error_envelope.ex" => 2,
    "lib/engram_web/plugs/require_session.ex" => 1,
    "lib/mix/tasks/engram.mcp.tools_json.ex" => 3
  }

  # The protocol, its values and the error structs: no encode or decode.
  @data_only [:Encoder, :Fragment, :OrderedObject, :DecodeError, :EncodeError]

  test "no new use of an Elixir JSON library in lib/" do
    found =
      for path <- Path.wildcard("lib/**/*.ex"),
          n = path |> File.read!() |> references(),
          n > 0,
          into: %{},
          do: {path, n}

    assert found == @remaining, """
    Use Engram.Native.json_decode/2 to decode and Engram.JsonStrings to encode.
    If you removed a call, lower its count in @remaining.

    added or grown: #{inspect(over(found, @remaining), limit: :infinity)}
    removed or shrunk: #{inspect(over(@remaining, found), limit: :infinity)}
    """
  end

  test "the scan sees every way in, and not the protocol or error structs" do
    for code <- [
          "Jason.decode(x)",
          "&Jason.encode!/1",
          "{Jason, :decode, []}",
          "alias Jason, as: J",
          "JSON.encode!(x)",
          "Elixir.Jason.encode!(x)",
          ":json.decode(x)",
          "Phoenix.json_library().encode!(x)",
          "{:json, :decode, []}",
          "apply(:json, :decode, [x])",
          "Jason.Decoder.parse(x, y)",
          "Jason.Formatter.pretty_print(x)",
          "Jason.Helpers.json_map(a: 1)"
        ],
        do: assert(references(code) == 1, code)

    for code <- ["@derive Jason.Encoder", "%Jason.DecodeError{}", ~s("Jason.decode"), "[:json]"],
        do: assert(references(code) == 0, code)
  end

  defp over(a, b), do: Map.filter(a, fn {path, n} -> n > Map.get(b, path, 0) end)

  defp references(source) do
    {_, n} =
      source
      |> Code.string_to_quoted!()
      |> Macro.prewalk(0, fn node, n -> {node, n + if(json_library?(node), do: 1, else: 0)} end)

    n
  end

  defp json_library?({:__aliases__, _, [name]}) when name in [:Jason, :JSON], do: true
  defp json_library?({:__aliases__, _, [:"Elixir", name]}) when name in [:Jason, :JSON], do: true
  defp json_library?({:__aliases__, _, [:Jason, part | _]}), do: part not in @data_only
  defp json_library?({:., _, [:json, _fun]}), do: true
  defp json_library?({:{}, _, [:json, fun, args]}) when is_atom(fun) and is_list(args), do: true
  defp json_library?({:apply, _, [:json | _]}), do: true
  defp json_library?({:., _, [_module, :json_library]}), do: true
  defp json_library?(_node), do: false
end
