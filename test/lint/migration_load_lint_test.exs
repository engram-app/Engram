defmodule Engram.Lint.MigrationLoadLintTest do
  # Tests load a migration's module through `Engram.MigrationFile.load!/1`
  # only. Two ways around it fail `mix test --warnings-as-errors` at random,
  # after every test passed ("Test suite aborted after successful execution
  # due to warnings"):
  #
  #   - `Code.require_file/1` on a migration the migrator already compiled in
  #     this VM warns "redefining module".
  #   - Guarding it with `Code.ensure_loaded?(Engram.Repo.Migrations.X)` and
  #     then calling `X.fun()` on the module literal: Elixir 1.20 checks that
  #     remote call when the test file compiles, and ExUnit compiles test
  #     files while other tests run, so whether the migration is loaded yet
  #     depends on timing ("X.fun/0 is undefined (module X is not available or
  #     is yet to be defined)", arm64-exunit, link_keys_index_test.exs:53).
  #
  # `load!/1` returns the module as a run-time value and compiles the file
  # only when it is not loaded.
  use ExUnit.Case, async: true

  @pattern ~r/Code\.(require_file|compile_file|eval_file)\(\s*"priv\/repo\/migrations\//

  test "no test compiles a migration file except through Engram.MigrationFile" do
    offenders =
      for path <- Path.wildcard("test/**/*.{exs,ex}"),
          path != Path.relative_to_cwd(__ENV__.file),
          path != "test/support/migration_file.ex",
          Regex.match?(@pattern, File.read!(path)),
          do: path

    assert offenders == [],
           "load these with Engram.MigrationFile.load!/1:\n" <> Enum.join(offenders, "\n")
  end

  test "the lint sees a one-line and a formatted multi-line require" do
    assert Regex.match?(@pattern, ~s|Code.require_file("priv/repo/migrations/1_x.exs")|)

    assert Regex.match?(@pattern, """
           Code.require_file(
             "priv/repo/migrations/20261204120000_rebuild_link_keys_stale_indexes_expand.exs"
           )
           """)

    refute Regex.match?(@pattern, ~s|Code.require_file("lib/engram/keyword_index/x.ex")|)
  end

  # The require lint above does not catch the #3093 shape itself: a remote
  # call on a migration module literal (or a variable bound to one) that the
  # file did not load in its module body. A `setup_all` load! is too late:
  # the call is type-checked when the file compiles.
  test "no test calls a migration module it did not load in its module body" do
    mods = migration_modules()

    offenders =
      for path <- Path.wildcard("test/**/*.{exs,ex}"),
          path != Path.relative_to_cwd(__ENV__.file),
          calls = unloaded_calls(File.read!(path), mods),
          calls != [],
          do: "#{path}: #{Enum.join(calls, ", ")}"

    assert offenders == [],
           "load the migration with a module-body Engram.MigrationFile.load!/1 and call it " <>
             "through an alias, or call the module load!/1 returns:\n" <>
             Enum.join(offenders, "\n")
  end

  test "the call lint sees a literal, an alias and a bound variable" do
    mods = %{"1_x.exs" => "Engram.Repo.Migrations.LintFixtureX"}

    bound = """
    defmodule T do
      test "t" do
        migration = Engram.Repo.Migrations.LintFixtureX
        unless Code.ensure_loaded?(migration), do: Code.require_file("x")
        migration.restored()
      end
    end
    """

    literal = """
    defmodule T do
      setup_all do
        Engram.MigrationFile.load!("1_x.exs")
      end

      test "t", do: Engram.Repo.Migrations.LintFixtureX.restored()
    end
    """

    aliased = """
    defmodule T do
      alias Engram.Repo.Migrations.LintFixtureX, as: M
      test "t", do: M.run()
    end
    """

    body_loaded = """
    defmodule T do
      Engram.MigrationFile.load!("1_x.exs")
      alias Engram.Repo.Migrations.LintFixtureX, as: M
      test "t", do: M.run()
    end
    """

    runtime = """
    defmodule T do
      test "t" do
        mod = Engram.MigrationFile.load!("1_x.exs")
        mod.restored()
        :code.purge(Engram.Repo.Migrations.LintFixtureX)
      end
    end
    """

    assert unloaded_calls(bound, mods) == ["Engram.Repo.Migrations.LintFixtureX"]
    assert unloaded_calls(literal, mods) == ["Engram.Repo.Migrations.LintFixtureX"]
    assert unloaded_calls(aliased, mods) == ["Engram.Repo.Migrations.LintFixtureX"]
    assert unloaded_calls(body_loaded, mods) == []
    assert unloaded_calls(runtime, mods) == []
  end

  # %{"<file>.exs" => module} for every migration file (its first defmodule).
  defp migration_modules do
    for path <- Path.wildcard("priv/repo/migrations/*.exs"),
        [_, name] <- [Regex.run(~r/^\s*defmodule\s+([\w.]+)/m, File.read!(path))],
        into: %{},
        do: {Path.basename(path), name}
  end

  # Migration modules `source` calls remotely, through a literal, an alias or
  # a variable bound to a literal, that its module body does not load!.
  defp unloaded_calls(source, file_mods) do
    known = MapSet.new(Map.values(file_mods))
    ast = Code.string_to_quoted!(source)
    loaded = ast |> body_loads() |> Enum.map(&file_mods[&1]) |> MapSet.new()

    {_, {_, _, calls}} = Macro.prewalk(ast, {%{}, %{}, []}, &collect(&1, &2, known))

    calls |> Enum.reverse() |> Enum.uniq() |> Enum.reject(&(&1 in loaded))
  end

  defp body_loads(ast) do
    {_, files} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [_, [do: body]]} = node, acc ->
          {node, acc ++ Enum.flat_map(block(body), &load_file/1)}

        node, acc ->
          {node, acc}
      end)

    files
  end

  defp block({:__block__, _, exprs}), do: exprs
  defp block(expr), do: [expr]

  defp load_file({{:., _, [{:__aliases__, _, [:Engram, :MigrationFile]}, :load!]}, _, [file]})
       when is_binary(file),
       do: [file]

  defp load_file(_), do: []

  defp collect({:alias, _, [{:__aliases__, _, parts} | opts]} = node, {aliases, vars, calls}, _) do
    as =
      case opts do
        [[as: {:__aliases__, _, [as]}]] -> as
        _ -> List.last(parts)
      end

    {node, {Map.put(aliases, as, expand(parts, aliases)), vars, calls}}
  end

  defp collect(
         {:=, _, [{var, _, ctx}, {:__aliases__, _, parts}]} = node,
         {aliases, vars, calls},
         _
       )
       when is_atom(var) and is_atom(ctx) do
    {node, {aliases, Map.put(vars, var, expand(parts, aliases)), calls}}
  end

  defp collect({{:., _, [target, fun]}, _, args} = node, {aliases, vars, calls}, known)
       when is_atom(fun) and is_list(args) do
    mod =
      case target do
        {:__aliases__, _, parts} -> expand(parts, aliases)
        {var, _, ctx} when is_atom(var) and is_atom(ctx) -> vars[var]
        _ -> nil
      end

    calls = if mod in known, do: [mod | calls], else: calls
    {node, {aliases, vars, calls}}
  end

  defp collect(node, acc, _), do: {node, acc}

  defp expand([head | rest] = parts, aliases) when is_atom(head) do
    case aliases do
      %{^head => mod} -> Enum.join([mod | Enum.map(rest, &Atom.to_string/1)], ".")
      _ -> Enum.map_join(parts, ".", &Atom.to_string/1)
    end
  end

  defp expand(_, _), do: nil
end
