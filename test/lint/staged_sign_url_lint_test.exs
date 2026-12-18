defmodule Engram.StagedSignUrlLintTest do
  @moduledoc """
  The staging bucket holds plaintext (spec 2026-12-18 section 9): the only
  URL the server may presign on it is an UploadPart PUT (`method: :put`
  with a `partNumber` query), never a GET or a whole-object PUT. AST check
  over `lib/`: every `sign_url` call whose arguments mention the staging
  bucket (`staging_opts` / `staging_bucket`) must carry both.
  """
  use ExUnit.Case, async: true

  @lib Path.expand("../../lib", __DIR__)

  test "staging bucket URLs are UploadPart PUTs only" do
    calls =
      for file <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          {line, args} <- sign_url_calls(File.read!(file)),
          String.contains?(args, "staging"),
          do: {Path.relative_to(file, @lib), line, args}

    assert calls != [], "no staging sign_url call found: the lint matches nothing"

    offenders =
      for {rel, line, args} <- calls,
          not (String.contains?(args, "method: :put") and String.contains?(args, "partNumber")),
          do: "#{rel}:#{line}"

    assert offenders == [],
           "a staging bucket URL must be `method: :put` with `partNumber`:\n" <>
             Enum.join(offenders, "\n")
  end

  defp sign_url_calls(source) do
    {_ast, acc} =
      source
      |> Code.string_to_quoted!(columns: false)
      |> Macro.prewalk([], fn
        {{:., meta, [_mod, :sign_url]}, _, args} = node, acc ->
          {node, [{meta[:line], Macro.to_string(args)} | acc]}

        node, acc ->
          {node, acc}
      end)

    acc
  end
end
