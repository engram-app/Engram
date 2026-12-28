defmodule Engram.JsonLibraryGuardTest do
  @moduledoc """
  JSON is encoded and decoded in Rust through `Engram.Json`, not by Jason, Elixir's
  `JSON` or OTP's `:json`. On a note body Rust is several times faster than
  Jason and keeps the escape lists off the process heap
  (`docs/context/native-nifs.md`).

  `@allowed` is references per file: the module that falls back to Jason, and
  files read at compile time, when the NIF is not loaded yet.

  A source scan, so it cannot see a library called through a dependency.
  Those are set to `Engram.Json` in config (Phoenix's `:json_library`, Req's
  reply decoders) or take `Engram.Json.fragment/1` (Req's `json:`).
  """
  use ExUnit.Case, async: true

  @allowed %{
    "lib/engram/json.ex" => 11,
    "lib/engram/i18n.ex" => 1,
    "lib/engram/notes/key_aliases.ex" => 2,
    "lib/engram_web/csp.ex" => 1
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

    assert found == @allowed, """
    Use Engram.Json. If you removed a call, lower its count in @allowed.

    added or grown: #{inspect(over(found, @allowed), limit: :infinity)}
    removed or shrunk: #{inspect(over(@allowed, found), limit: :infinity)}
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
          "Engram.Native.json_decode(x)",
          "Native.json_encode(x)",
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
  # The NIF wrappers: `Engram.Json` alone calls them.
  defp json_library?({:., _, [{:__aliases__, _, [_ | _] = name}, fun]})
       when fun in [:json_decode, :json_decode_exact, :json_encode, :json_string],
       do: List.last(name) == :Native

  defp json_library?(_node), do: false
end
