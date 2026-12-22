defmodule Engram.Lint.CompileTimeFixtureLintTest do
  # A module attribute that reads a fixture file is evaluated when the test
  # file compiles, and the compiler pastes the decoded value into every
  # function that reads the attribute as a literal. ExUnit compiles test
  # files while other tests run, so a big fixture spikes a CI partition with
  # no test frame on the stack: chunker_test.exs pasted the 3.8 MB chunker
  # golden set into 6 tests, a compiler process at 421 MB in `:eval_bits`
  # (MEMWATCH, #2938). Read big fixtures at run time instead
  # (`Engram.Test.GoldenFixture`, in `setup_all` or a test body).
  #
  # On the parsed source, so a `mix format`-split pipeline counts: an
  # attribute whose value calls `File.read!`/`File.read`/`File.stream!` on a
  # string literal or on another attribute holding one (`@golden_path`), or
  # calls `GoldenFixture` at all.
  use ExUnit.Case, async: true

  # Bytes on disk, compressed or not: a .gz fixture decodes larger still.
  @max_bytes 64 * 1024

  @file_reads [:read!, :read, :stream!]

  test "no test reads a fixture over 64 KB into a module attribute" do
    this_file = Path.relative_to_cwd(__ENV__.file)

    offenders =
      for path <- Path.wildcard("test/**/*.{exs,ex}"),
          path != this_file,
          src = File.read!(path),
          # Parsing all 1,300 files timed out on a loaded CI runner. A read
          # needs one of these names, so about 110 files are left to parse.
          src =~ ~r/\bFile\b|GoldenFixture/,
          {attr, file} <- compile_time_reads(src),
          big?(file, Path.dirname(path)),
          do: "#{path}: @#{attr} reads #{file}"

    assert offenders == [],
           "read these at run time (Engram.Test.GoldenFixture):\n" <> Enum.join(offenders, "\n")
  end

  test "the lint sees a literal path, an attribute path, and skips run-time reads" do
    src = """
      @golden_path "test/support/fixtures/chunker_golden.json.gz"
      @golden @golden_path |> File.read!() |> :zlib.gunzip()
      @f "native/engram_core/fixtures/segment_v2.json" |> File.read!()
      @notes @golden_path |> File.read!() |> Enum.map(& &1["input"])
      defp golden, do: File.read!(@golden_path)
    """

    assert compile_time_reads(src) == [
             {"golden", "test/support/fixtures/chunker_golden.json.gz"},
             {"f", "native/engram_core/fixtures/segment_v2.json"},
             {"notes", "input"},
             {"notes", "test/support/fixtures/chunker_golden.json.gz"}
           ]

    assert big?("test/support/fixtures/chunker_golden.json.gz")
    refute big?("native/engram_core/fixtures/segment_v2.json")
  end

  # `mix format` splits a pipeline over 98 columns, so the natural way to
  # write the chunker read puts `File.read!` on its own line.
  test "the lint sees a formatted multi-line read and a GoldenFixture call" do
    src = """
    defmodule M do
      @golden "test/support/fixtures/chunker_golden.json.gz"
              |> File.read!()
              |> :zlib.gunzip()
              |> Jason.decode!(keys: :atoms)

      @chunks Engram.Test.GoldenFixture.chunker()
      @path_free GoldenFixture.read!("test/support/fixtures/chunker_golden_path_free.json.gz")

      def ok, do: GoldenFixture.chunker()
    end
    """

    reads = compile_time_reads(src)
    assert {"golden", "test/support/fixtures/chunker_golden.json.gz"} in reads
    assert Enum.any?(reads, &match?({"chunks", _}, &1))
    assert Enum.any?(reads, &match?({"path_free", _}, &1))
    assert Enum.all?(reads, fn {_, file} -> big?(file) end)
  end

  # {attribute, file} for each attribute evaluated from a file read, in
  # source order; a GoldenFixture call yields its "GoldenFixture.<fun>".
  defp compile_time_reads(src) do
    defs = src |> Code.string_to_quoted!() |> attribute_defs()
    paths = Map.new(defs, fn {name, value} -> {name, literals(value)} end)

    for {name, value} <- defs,
        file <- reads(value, paths),
        do: {Atom.to_string(name), file}
  end

  defp attribute_defs(ast) do
    {_, defs} =
      Macro.prewalk(ast, [], fn
        {:@, _, [{name, _, [value]}]} = node, acc when is_atom(name) ->
          {node, [{name, value} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(defs)
  end

  defp reads(value, paths) do
    {_, {file_read?, fixtures, attrs}} =
      Macro.prewalk(value, {false, [], []}, fn
        {{:., _, [{:__aliases__, _, [:File]}, fun]}, _, _} = node, {_, f, a}
        when fun in @file_reads ->
          {node, {true, f, a}}

        {{:., _, [{:__aliases__, _, mod}, fun]}, _, _} = node, {r, f, a} when is_atom(fun) ->
          if List.last(mod) == :GoldenFixture,
            do: {node, {r, ["GoldenFixture.#{fun}" | f], a}},
            else: {node, {r, f, a}}

        {:@, _, [{attr, _, ctx}]} = node, {r, f, a} when is_atom(attr) and is_atom(ctx) ->
          {node, {r, f, [attr | a]}}

        node, acc ->
          {node, acc}
      end)

    from_files =
      if file_read?,
        do: literals(value) ++ Enum.flat_map(Enum.reverse(attrs), &Map.get(paths, &1, [])),
        else: []

    from_files ++ Enum.reverse(fixtures)
  end

  # Every string literal in `ast`: `big?/2` keeps the ones that are files
  # (`& &1["input"]` is a string, not a file).
  defp literals(ast) do
    {_, acc} =
      Macro.prewalk(ast, [], fn
        s, acc when is_binary(s) -> {s, [s | acc]}
        node, acc -> {node, acc}
      end)

    Enum.reverse(acc)
  end

  defp big?(file, dir \\ ".")
  defp big?("GoldenFixture." <> _, _dir), do: true

  defp big?(file, dir) do
    Enum.any?([file, Path.expand(file, dir)], fn f ->
      match?({:ok, %{size: size}} when size > @max_bytes, File.stat(f))
    end)
  end
end
