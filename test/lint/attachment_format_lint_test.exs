defmodule Engram.AttachmentFormatLintTest do
  @moduledoc """
  Every attachment format decision goes through `Engram.Attachments.Format`
  (spec 2026-12-16 section 8), so an implicit v2 assumption or an ungated v3
  inflate cannot be added again. AST check over `lib/`; it fails when a
  module other than its owners:

    * compares or matches `encryption_version` against a literal (a
      `%{encryption_version: 2}` pattern, `x.encryption_version == 2`,
      `in [..]`, a guard on a variable bound from it, or a `case` on it with
      literal clauses). Owners: `Format`, and `Attachment` (its changeset).
      Building a row with a literal (`encryption_version: 1` in a map that is
      written) is a pattern too, so writers go through `Format.row_attrs/4`.
    * calls the v2 stride helpers (`SegmentedCipher.segment_range/3`,
      `SegmentedCipher.slices/4`, `Native.segment_range/3`,
      `Native.segment_slices/4`). Owners: `Format` and `SegmentedCipher`.
    * calls `segment_open_v3` (the v3 opener). Owners: `Format`, `Verify`,
      and `Native` (its definition).

  `@allowed` is keyed by file and rule, each with its reason.
  """
  use ExUnit.Case, async: true

  @lib Path.expand("../../lib", __DIR__)

  @format "engram/attachments/format.ex"

  @owners %{
    version: [@format, "engram/attachments/attachment.ex"],
    stride: [@format, "engram/attachments/segmented_cipher.ex"],
    v3_open: [@format, "engram/attachments/verify.ex", "engram/native.ex"]
  }

  # Upload SESSIONS, not rows: the chunked and v2 direct routes size the
  # parts of a v2 session they are writing. They move onto
  # `Format.v2_stride_range/3` in the DIRECT change; each entry then goes
  # stale and the stale-entry test makes its removal part of that change.
  @allowed %{
    {"engram/attachments/uploads.ex", :stride} =>
      "v2 chunked-upload session part sizes (the route only writes v2)",
    {"engram/attachments/direct.ex", :stride} =>
      "v2 direct-upload session part sizes and sealed totals",
    # Spec section 8 row `direct.ex:1011`: the DIRECT stream of this PR moves
    # the download target onto `Format`; this entry then goes stale and the
    # test below makes its removal part of that change.
    {"engram/attachments/direct.ex", :version} =>
      "download target format check, moving onto Format in the DIRECT change"
  }

  @stride_calls [
    {:SegmentedCipher, :segment_range},
    {:SegmentedCipher, :slices},
    {:Native, :segment_range},
    {:Native, :segment_slices}
  ]

  test "no format decision outside Format" do
    offenders =
      for file <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          rel = Path.relative_to(file, @lib),
          {rule, line, what} <- offenders(File.read!(file)),
          rel not in Map.fetch!(@owners, rule),
          not Map.has_key?(@allowed, {rel, rule}),
          do: "#{rel}:#{line} #{rule}: #{what}"

    assert offenders == [],
           "route it through Engram.Attachments.Format (or allowlist with a reason):\n" <>
             Enum.join(offenders, "\n")
  end

  test "every allowlist entry still matches a call" do
    stale =
      for {{rel, rule}, _reason} <- @allowed,
          rule not in Enum.map(offenders(File.read!(Path.join(@lib, rel))), &elem(&1, 0)),
          do: "#{rel} #{rule}"

    assert stale == [], "allowlist entries with no banned call:\n" <> Enum.join(stale, "\n")
  end

  # The lint itself: each banned shape is caught, and the routed forms pass.
  test "the checks catch each banned shape" do
    caught = fn src -> src |> offenders() |> Enum.map(&elem(&1, 0)) end

    assert caught.("def f(%A{encryption_version: 2}), do: 1") == [:version]
    assert caught.("def f(a), do: a.encryption_version == 2") == [:version]
    assert caught.("def f(a), do: 2 != a.encryption_version") == [:version]
    assert caught.("def f(a), do: a.encryption_version in [2, 3]") == [:version]
    assert caught.("def f(%A{encryption_version: v}) when v != 2, do: 1") == [:version]

    assert caught.("def f(a), do: (case a.encryption_version do\n 2 -> 1\n _ -> 0\n end)") ==
             [:version]

    assert caught.("def f(s), do: SegmentedCipher.segment_range(s, 1, 0)") == [:stride]
    assert caught.("def f(s), do: Engram.Native.segment_slices(s, 1, 0, 1)") == [:stride]
    assert caught.("def f(s), do: Native.segment_open_v3(s, 1, 2, 3, 4, 5, 6)") == [:v3_open]

    assert caught.("def f(a), do: Format.segmented?(a)") == []
    assert caught.("def f(a), do: Format.version!(a) + a.encryption_version") == []
  end

  # `{rule, line, description}` for every banned shape in `source`.
  defp offenders(source) do
    {_ast, acc} =
      source
      |> Code.string_to_quoted!(columns: false)
      |> Macro.prewalk([], fn node, acc -> {node, check(node) ++ acc} end)

    Enum.reverse(acc)
  end

  defp check({:encryption_version, lit} = node) when is_integer(lit),
    do: [{:version, line(node), "encryption_version: #{lit}"}]

  defp check({op, meta, [lhs, rhs]})
       when op in [:==, :!=, :===, :!==, :<, :>, :<=, :>=, :in] do
    if (version_access?(lhs) and literal?(rhs)) or (version_access?(rhs) and literal?(lhs)),
      do: [{:version, meta[:line], "encryption_version #{op} literal"}],
      else: []
  end

  defp check({:case, meta, [subject, [do: clauses]]}) when is_list(clauses) do
    if version_access?(subject) and
         Enum.any?(clauses, fn {:->, _, [[pat], _]} -> literal?(pat) end),
       do: [{:version, meta[:line], "case on encryption_version"}],
       else: []
  end

  # `def f(%{encryption_version: v}) when v != 2`.
  defp check({kind, meta, [{:when, _, [head, guard]} | _]}) when kind in [:def, :defp] do
    vars = bound_version_vars(head)

    {_g, hits} =
      Macro.prewalk(guard, [], fn
        {op, _, [l, r]} = n, acc when op in [:==, :!=, :===, :!==, :in] ->
          hit = (var_in?(l, vars) and literal?(r)) or (var_in?(r, vars) and literal?(l))

          {n,
           if(hit, do: [{:version, meta[:line], "guard on encryption_version"} | acc], else: acc)}

        n, acc ->
          {n, acc}
      end)

    hits
  end

  defp check({{:., meta, [{:__aliases__, _, aliases}, fun]}, _, _args}) do
    mod = List.last(aliases)

    cond do
      {mod, fun} in @stride_calls -> [{:stride, meta[:line], "#{mod}.#{fun}"}]
      fun == :segment_open_v3 -> [{:v3_open, meta[:line], "#{mod}.#{fun}"}]
      true -> []
    end
  end

  defp check(_node), do: []

  defp line({:encryption_version, _}), do: nil

  defp version_access?({{:., _, [_, :encryption_version]}, _, []}), do: true
  defp version_access?(_), do: false

  defp literal?(n) when is_integer(n), do: true
  defp literal?(l) when is_list(l), do: l != [] and Enum.all?(l, &is_integer/1)
  defp literal?({:.., _, [a, b]}), do: is_integer(a) and is_integer(b)
  defp literal?(_), do: false

  defp bound_version_vars(head) do
    {_h, vars} =
      Macro.prewalk(head, [], fn
        {:encryption_version, {name, _, ctx}} = n, acc when is_atom(name) and is_atom(ctx) ->
          {n, [name | acc]}

        n, acc ->
          {n, acc}
      end)

    vars
  end

  defp var_in?({name, _, ctx}, vars) when is_atom(name) and is_atom(ctx), do: name in vars
  defp var_in?(_, _), do: false
end
