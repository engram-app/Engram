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
end
