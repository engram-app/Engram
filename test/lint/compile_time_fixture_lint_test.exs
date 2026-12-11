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
  # Textual: an attribute whose value calls `File.read!` on a string literal
  # on that line, or on another attribute holding one (`@golden_path`).
  use ExUnit.Case, async: true

  # Bytes on disk, compressed or not: a .gz fixture decodes larger still.
  @max_bytes 64 * 1024

  @read ~r/^\s*@(\w+)\s+(.*File\.read!.*)$/m
  @path_attr ~r/^\s*@(\w+)\s+"([^"]+)"\s*$/m

  test "no test reads a fixture over 64 KB into a module attribute" do
    offenders =
      for path <- Path.wildcard("test/**/*.{exs,ex}"),
          path != __ENV__.file |> Path.relative_to_cwd(),
          {attr, file} <- compile_time_reads(File.read!(path)),
          big?(file),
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

  # {attribute, file} for each attribute evaluated from File.read!.
  defp compile_time_reads(src) do
    paths = Map.new(Regex.scan(@path_attr, src, capture: :all_but_first), &List.to_tuple/1)

    for [attr, expr] <- Regex.scan(@read, src, capture: :all_but_first),
        file <- file_of(expr, paths),
        do: {attr, file}
  end

  # Every string literal and path attribute on the line: `big?/1` keeps the
  # ones that are files (`& &1["input"]` is a string, not a file).
  defp file_of(expr, paths) do
    literals = for [s] <- Regex.scan(~r/"([^"]+)"/, expr, capture: :all_but_first), do: s
    attrs = for [a] <- Regex.scan(~r/@(\w+)/, expr, capture: :all_but_first), p = paths[a], do: p
    literals ++ attrs
  end

  defp big?(file) do
    case File.stat(file) do
      {:ok, %{size: size}} -> size > @max_bytes
      _ -> false
    end
  end
end
