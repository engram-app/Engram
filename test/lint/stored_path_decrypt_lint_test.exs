defmodule Engram.StoredPathDecryptLintTest do
  @moduledoc """
  A folder moved without a cascade leaves its notes' and attachments' STORED
  path old (S5, Engram#2523): where a row IS comes from its folder chain
  (`Engram.Notes.Location`, `Engram.Attachments.Location`). Decrypting a
  stored path and using it as the truth shows the old folder after a move
  (backlinks, link targets, 409 bodies, announcements).

  AST check over `lib/`. These calls decrypt a stored path and are banned
  outside the files that own it (`@owners`) and the functions in `@allowed`:

    * `decrypt_column(..., :path, ...)` (links.ex's batch decrypt);
    * `Envelope.decrypt_many(..., aad_prefix(_, :path), ...)`;
    * `PathCrypto.decrypt_many!/3`;
    * `maybe_decrypt_attachment_fields` and `decrypt_attachment_fields_under`
      (a call or a capture).

  `@allowed` is keyed by file and function, and every entry says why the
  stored path is right there (a fallback under a derived path, a writer
  comparing stored paths, a row that is never moved).
  """
  use ExUnit.Case, async: true

  @lib Path.expand("../../lib", __DIR__)

  # Own the stored path: the derivation, the crypto and the column helpers.
  @owners ~w(
    engram/notes/location.ex
    engram/attachments/location.ex
    engram/crypto.ex
    engram/crypto/path_crypto.ex
    engram/crypto/envelope.ex
  )

  @attachment_decrypts [:maybe_decrypt_attachment_fields, :decrypt_attachment_fields_under]

  @allowed %{
    {"engram/accounts/export/contents.ex", :stored_path} =>
      "the stored fallback under `AttachmentLocation.shown_paths/2`",
    {"engram/attachments.ex", :get_attachment_meta} =>
      "served at the path it was asked at: the lookup found the row there",
    {"engram/attachments.ex", :move_settled} =>
      "a writer: the no-op answer when old and new paths are the stored one",
    {"engram/attachments.ex", :announce_verdict} =>
      "the decrypted row's path is replaced by `Location.shown_paths/2` before the broadcast",
    {"engram/attachments.ex", :decrypt_metadata} =>
      "every caller overlays `Location.put_paths/3` / `shown_paths/2`",
    {"engram/attachments.ex", :decrypt_batch} => "every caller overlays `Location.put_paths/3`",
    {"engram/attachments.ex", :decrypt_each} => "every caller overlays `Location.put_paths/3`",
    {"engram/attachments/direct.ex", :decrypt_rows} =>
      "the decrypted row's path is replaced by `Location.shown_paths/2` before it is returned",
    {"engram/attachments/uploads.ex", :committed} =>
      "the row an upload just committed, at the path it was written to",
    {"engram/notes/unreadable.ex", :open} =>
      "only whether the row opens is used, its path is dropped",
    {"engram/links.ex", :decrypt_and_group} =>
      "the stored fallback under `shown`, which the callers derive (Location)",
    {"engram/links.ex", :live_attachment_names} =>
      "the stored fallback under `AttLocation.shown_paths/2`",
    {"engram/links/rewriter.ex", :current_paths} =>
      "the stored fallback, merged under `AttLocation.shown_paths/2`",
    {"engram/links/rewriter.ex", :tombstone_old_paths} =>
      "a rename tombstone's path IS the old path, by definition",
    {"engram_web/controllers/sync_controller.ex", :render_listed} =>
      "the manifest overlays `AttachmentLocation.listing/3` on each path"
  }

  test "no stored path is decrypted outside its owners and the allowlist" do
    offenders =
      for file <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          rel = Path.relative_to(file, @lib),
          rel not in @owners,
          {fun, line} <- offenders(File.read!(file)),
          not Map.has_key?(@allowed, {rel, fun}),
          do: "#{rel}:#{line} #{fun}"

    assert offenders == [],
           "decrypts a stored path (derive it with Location, or allowlist with a reason):\n" <>
             Enum.join(offenders, "\n")
  end

  test "every allowlist entry still matches a call" do
    stale =
      for {{rel, fun}, _reason} <- @allowed,
          fun not in Enum.map(offenders(File.read!(Path.join(@lib, rel))), &elem(&1, 0)),
          do: "#{rel} #{fun}"

    assert stale == [], "allowlist entries with no banned call:\n" <> Enum.join(stale, "\n")
  end

  describe "the check catches each shape" do
    for {shape, source} <- [
          decrypt_column: "def f(r, d), do: decrypt_column(r, d, :notes, :path, &g/1)",
          piped: "def f(r, d), do: r |> decrypt_column(d, :notes, :path, &g/1)",
          many: "def f(d, x), do: Envelope.decrypt_many(d, Crypto.aad_prefix(:notes, :path), x)",
          path_crypto: "def f(d, x), do: PathCrypto.decrypt_many!(:notes, x, d)",
          call: "def f(a, u), do: Crypto.maybe_decrypt_attachment_fields(a, u)",
          under: "def f(a, d), do: Crypto.decrypt_attachment_fields_under(a, d)",
          capture: "def f(), do: &Crypto.maybe_decrypt_attachment_fields/2"
        ] do
      test "#{shape}" do
        assert [{:f, _}] = offenders("defmodule X do\n#{unquote(source)}\nend\n")
      end
    end

    test "and passes other columns" do
      assert offenders("""
             defmodule X do
               def f(r, d), do: decrypt_column(r, d, :notes, :title, &g/1)
               def g(d, x), do: Envelope.decrypt_many(d, Crypto.aad_prefix(:notes, :name), x)
             end
             """) == []
    end
  end

  @doc false
  def offenders(source) do
    {_, {_fun, acc}} =
      source
      |> Code.string_to_quoted!(columns: false)
      |> Macro.prewalk({nil, []}, &walk/2)

    acc |> Enum.reverse() |> Enum.uniq()
  end

  # The enclosing def's name rides the accumulator (prewalk visits it first).
  defp walk({kind, _, [{:when, _, [{name, _, _} | _]} | _]} = node, {_, acc})
       when kind in [:def, :defp] and is_atom(name),
       do: {node, {name, acc}}

  defp walk({kind, _, [{name, _, _} | _]} = node, {_, acc})
       when kind in [:def, :defp] and is_atom(name),
       do: {node, {name, acc}}

  defp walk({_, meta, _} = node, {fun, acc}) do
    if banned?(node), do: {node, {fun, [{fun, meta[:line]} | acc]}}, else: {node, {fun, acc}}
  end

  defp walk(node, state), do: {node, state}

  defp banned?({:decrypt_column, _, args}) when is_list(args), do: :path in args

  defp banned?({{:., _, [_, :decrypt_many]}, _, args}) when is_list(args),
    do: Enum.any?(args, &path_prefix?/1)

  defp banned?({{:., _, [{:__aliases__, _, mods}, :decrypt_many!]}, _, _}),
    do: List.last(mods) == :PathCrypto

  defp banned?({{:., _, [_, name]}, _, _}) when name in @attachment_decrypts, do: true
  defp banned?({name, _, _}) when name in @attachment_decrypts, do: true
  defp banned?(_), do: false

  defp path_prefix?({{:., _, [_, :aad_prefix]}, _, [_, :path]}), do: true
  defp path_prefix?(_), do: false
end
