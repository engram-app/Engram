defmodule Engram.LocationSelectFieldsLintTest do
  @moduledoc """
  A partial `notes` select that names a path or name column but not every
  location column (`Engram.Notes.Location.fields/0`) makes a keyless note
  (release N) look unanchored: no derived path, a `location keyless stamp
  not anchored` error, the wrong extension (staging, 2026-11-29: the CRDT
  room's bind fields). Every such field list goes through
  `Location.select_fields/1`.

  AST check over `lib/`: a literal list of atoms naming `:path_ciphertext`
  (a field list: `struct/2`, `map/2`, `select_note/2`, an `@*_fields`
  attribute) must hold every `Location.fields/0` column, unless it is the
  argument of `select_fields/1`. Writers' column lists hold them all. Attachments (their own location columns) and the
  `Note` schema's column lists are out of scope.
  """
  use ExUnit.Case, async: true

  alias Engram.Notes.Location

  @lib Path.expand("../../lib", __DIR__)
  @skip ~w(attachments notes/note.ex attachments.ex)
  # Lists that are not notes field lists missing the location columns: an
  # attachment list outside the attachments modules (their own location
  # columns, `Engram.Attachments.Location`) and the helper's own base list,
  # which it joins with `fields/0`.
  @allowed [
    {"engram/links.ex",
     [:id, :vault_id, :basename_hmac, :path_ciphertext, :path_nonce, :dek_version]},
    {"engram/notes/location.ex",
     [
       :id,
       :kind,
       :user_id,
       :vault_id,
       :deleted_at,
       :dek_version,
       :path_ciphertext,
       :path_nonce,
       :folder_ciphertext,
       :folder_nonce
     ]}
  ]
  # A field list reading a note's stored path (folders and vaults store a
  # `name_ciphertext` of their own, so the name alone is no trigger).
  @triggers [:path_ciphertext]

  test "every notes field list naming the stored path carries Location.fields/0" do
    offenders =
      for file <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          rel = Path.relative_to(file, @lib),
          not Enum.any?(@skip, &String.contains?(rel, &1)),
          {line, keys} <- offenders(File.read!(file)),
          {rel, keys} not in @allowed,
          do: "#{rel}:#{line} #{inspect(keys)}"

    assert offenders == [],
           "field lists without Location.fields/0 (use Location.select_fields/1):\n" <>
             Enum.join(offenders, "\n")
  end

  test "the check catches a bind list without the location columns" do
    source = """
    defmodule X do
      @bind_fields [:id, :user_id, :vault_id, :path_ciphertext, :path_nonce]
      def ok, do: Location.select_fields([:content_hash, :path_ciphertext])
    end
    """

    assert [{2, _}] = offenders(source)
  end

  @doc false
  def offenders(source) do
    {_, acc} =
      source
      |> Code.string_to_quoted!(columns: false)
      |> Macro.prewalk([], fn
        # The helper's argument: it adds the location columns itself.
        {{:., _, [_, :select_fields]}, _, _}, acc ->
          {nil, acc}

        {:select_fields, _, _}, acc ->
          {nil, acc}

        list, acc when is_list(list) ->
          {list, check(atoms(list), acc)}

        {_, meta, _} = node, acc when is_list(meta) ->
          Process.put(:lint_line, meta[:line] || Process.get(:lint_line))
          {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(acc)
  end

  defp atoms(list), do: if(Enum.all?(list, &is_atom/1), do: list, else: [])

  # Line: the nearest enclosing node's (a list literal carries none).
  defp check(keys, acc) do
    if Enum.any?(@triggers, &(&1 in keys)) and Location.fields() -- keys != [],
      do: [{Process.get(:lint_line), keys} | acc],
      else: acc
  end
end
