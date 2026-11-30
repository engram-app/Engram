defmodule Engram.LocationSelectFieldsLintTest do
  @moduledoc """
  A partial `notes` select that reads the stored path but not every
  location column (`Engram.Notes.Location.fields/0`) makes a keyless note
  (release N) look unanchored: no derived path, a `location keyless stamp
  not anchored` error, the wrong extension (staging, 2026-11-29: the CRDT
  room's bind fields). Every such select goes through
  `Location.select_fields/2`.

  AST check over `lib/`. Each of these that names `:path_ciphertext` must
  name every `Location.fields/0` column, unless it is the argument of
  `select_fields/2`:

    * a literal list of atoms (a field list: `struct/2`, `map/2`,
      `select_note/2`, an `@*_fields` attribute), `[... | rest]` included;
    * a `++` join, taken as the union of its literal atoms (so
      `[...] ++ Location.fields()` fails too: use the helper);
    * a select map (`select:` / `select_merge:` or `select/3`,
      `select_merge/3`), by its keys;
    * a select tuple, by the fields it reads (`n.path_ciphertext`).

  `@allowed` lists the exceptions, each with its reason.
  """
  use ExUnit.Case, async: true

  alias Engram.Notes.Location

  @lib Path.expand("../../lib", __DIR__)
  # Column lists of the schemas themselves (what a table has, not a select).
  @schemas ~w(engram/notes/note.ex engram/attachments/attachment.ex engram/attachments/upload.ex)
  @trigger :path_ciphertext

  # Not a notes select missing the location columns, file by file: the
  # attachments' own selects (their location columns are
  # `Engram.Attachments.Location`'s), the helper's own base list, the
  # manifest's keyed-only read (names off, release M's statement) and its
  # Location row (its other columns come from the named read).
  # Exceptions, by file and the exact columns read (a line number would move
  # with every edit). Attachment selects read the attachments' own location
  # columns (`Engram.Attachments.Location`); the helper's base list is
  # joined with `fields/0`. The vault tree's note rows and the manifest's
  # names-off read DO return keyless rows; they are correct only because
  # those rows' paths come from a listing read of their own
  # (`Location.vault_moves/2`, `listing_moves/3`) gated on the `moved__` /
  # `named?/2` latch, which a keyless note sets. Gating those on
  # `folders_moved__` instead would leave keyless rows with no path and
  # fail both listings (EngramWeb.KeylessNoteListingTest, names off).
  @allowed MapSet.new([
             {"engram/attachments/location.ex",
              [:id, :path_ciphertext, :path_hmac, :dek_version]},
             {"engram/bookkeeping/canary.ex",
              [
                :id,
                :user_id,
                :dek_version,
                :path_ciphertext,
                :path_nonce,
                :vault_id,
                :ref,
                :folder_live?
              ]},
             {"engram/links.ex",
              [:id, :basename_hmac, :path_ciphertext, :path_nonce, :dek_version]},
             {"engram/links.ex",
              [:id, :vault_id, :basename_hmac, :path_ciphertext, :path_nonce, :dek_version]},
             {"engram/notes.ex",
              [:id, :dek_version, :path_ciphertext, :path_nonce, :created_at, :updated_at]},
             {"engram/notes/location.ex",
              [:id, :vault_id, :deleted_at, :dek_version, :path_ciphertext, :path_nonce]},
             {"engram_web/controllers/sync_controller.ex",
              [:id, :dek_version, :path_ciphertext, :path_nonce, :content_hash, :seq]}
           ])

  test "every notes select reading the stored path carries Location.fields/0" do
    offenders =
      for file <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          rel = Path.relative_to(file, @lib),
          rel not in @schemas,
          {line, keys} <- offenders(File.read!(file)),
          not MapSet.member?(@allowed, {rel, keys}),
          do: "#{rel}:#{line} #{inspect(keys)}"

    assert offenders == [],
           "selects without Location.fields/0 (use Location.select_fields/2):\n" <>
             Enum.join(offenders, "\n")
  end

  describe "the check catches each shape" do
    for {shape, source} <- [
          list: "@bind_fields [:id, :user_id, :path_ciphertext, :path_nonce]",
          cons: "@f [:id, :path_ciphertext | @rest]",
          join: "@f [:id, :path_ciphertext] ++ Location.fields()",
          map:
            "def q(n), do: from(n in Note, select: %{id: n.id, path_ciphertext: n.path_ciphertext})",
          select_map: "def q(q), do: select(q, [n], %{path_ciphertext: n.path_ciphertext})",
          tuple: "def q(n), do: from(n in Note, select: {n.id, n.path_ciphertext, n.path_nonce})"
        ] do
      test "#{shape}" do
        assert [_] = offenders("defmodule X do\n#{unquote(source)}\nend\n")
      end
    end

    test "and passes the helper and a full list" do
      full = inspect([:id, :path_ciphertext | Location.fields()])

      assert offenders("""
             defmodule X do
               @a Location.select_fields([:content_hash, :path_ciphertext])
               @b #{full}
             end
             """) == []
    end
  end

  @doc false
  def offenders(source) do
    {_, acc} =
      source
      |> Code.string_to_quoted!(columns: false)
      |> Macro.prewalk([], &walk/2)

    Enum.reverse(acc)
  end

  # The helper's argument: it adds the location columns itself.
  defp walk({{:., _, [_, :select_fields]}, _, _}, acc), do: {nil, acc}
  defp walk({:select_fields, _, _}, acc), do: {nil, acc}

  defp walk({:++, meta, _} = join, acc) do
    line(meta)
    {nil, check(join_atoms(join), acc)}
  end

  defp walk({key, value} = node, acc) when key in [:select, :select_merge] do
    {node, check(select_keys(value), acc)}
  end

  defp walk({fun, meta, args} = node, acc)
       when fun in [:select, :select_merge] and is_list(args) do
    line(meta)
    {node, check(select_keys(List.last(args)), acc)}
  end

  defp walk(list, acc) when is_list(list), do: {list, check(list_atoms(list), acc)}

  defp walk({_, meta, _} = node, acc) when is_list(meta) do
    line(meta)
    {node, acc}
  end

  defp walk(node, acc), do: {node, acc}

  defp line(meta), do: Process.put(:lint_line, meta[:line] || Process.get(:lint_line))

  defp join_atoms({:++, _, [l, r]}), do: join_atoms(l) ++ join_atoms(r)
  defp join_atoms(list) when is_list(list), do: list_atoms(list)
  defp join_atoms(_), do: []

  # A list's atoms, a `[... | rest]` tail's head included; [] when it holds
  # anything but atoms (not a field list).
  defp list_atoms(list) do
    heads =
      case List.last(list) do
        {:|, _, [head, _rest]} -> Enum.drop(list, -1) ++ [head]
        _ -> list
      end

    if heads != [] and Enum.all?(heads, &is_atom/1), do: heads, else: []
  end

  defp select_keys({:%{}, _, pairs}) when is_list(pairs),
    do: for({k, _} <- pairs, is_atom(k), do: k)

  defp select_keys({:{}, _, elems}), do: Enum.flat_map(elems, &read_field/1)
  defp select_keys({a, b}), do: read_field(a) ++ read_field(b)
  defp select_keys(_), do: []

  defp read_field({{:., _, [{_, _, ctx}, field]}, _, []}) when is_atom(ctx), do: [field]
  defp read_field(_), do: []

  # Line: the nearest enclosing node's (a list literal carries none).
  defp check(keys, acc) do
    if @trigger in keys and Location.fields() -- keys != [],
      do: [{Process.get(:lint_line), keys} | acc],
      else: acc
  end
end
