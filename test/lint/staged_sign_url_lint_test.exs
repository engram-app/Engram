defmodule Engram.StagedSignUrlLintTest do
  @moduledoc """
  The staging bucket holds plaintext (spec 2026-12-18 section 9): the only
  URLs the server may presign on it are an UploadPart PUT (`method: :put`
  with a `partNumber` query) and, in `DownloadCopies` alone, the GET of a
  download copy (spec 2026-12-24), which forces a download. Never a GET of an
  uploaded part or a whole-object PUT. AST check over `lib/`: every `sign_url`
  call whose arguments mention the staging bucket (`staging_opts` /
  `staging_bucket`) must be one of the two.
  """
  use ExUnit.Case, async: true

  @lib Path.expand("../../lib", __DIR__)

  @copies "engram/attachments/download_copies.ex"

  test "staging bucket URLs are UploadPart PUTs, or a download copy's GET" do
    calls =
      for file <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          {line, args} <- sign_url_calls(File.read!(file)),
          String.contains?(args, "staging"),
          do: {Path.relative_to(file, @lib), line, args}

    assert calls != [], "no staging sign_url call found: the lint matches nothing"

    offenders =
      for {rel, line, args} <- calls,
          not (String.contains?(args, "method: :put") and String.contains?(args, "partNumber")),
          not (rel == @copies and String.contains?(args, "copy.object_key") and
                 String.contains?(args, "method: :get")),
          do: "#{rel}:#{line}"

    assert Enum.count(calls, fn {rel, _, _} -> rel == @copies end) == 1

    assert offenders == [],
           "a staging bucket URL must be `method: :put` with `partNumber`, or a copy's GET:\n" <>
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
