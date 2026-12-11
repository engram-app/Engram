defmodule Engram.Test.GoldenFixture do
  @moduledoc """
  Golden fixtures, read and decoded at run time.

  Never from a module attribute: the compiler pastes an attribute's value
  into every function that reads it, so a 3.8 MB golden set read by 6 tests
  compiled 6 literal copies while other tests ran, and spiked a CI
  partition (#2938). `Engram.Lint.CompileTimeFixtureLintTest` holds the line.
  Call these from `setup_all` or a test body.
  """

  @chunker "test/support/fixtures/chunker_golden.json.gz"
  @chunker_path_free "test/support/fixtures/chunker_golden_path_free.json.gz"

  @doc "`path` decoded as JSON (gunzipped first when it ends in `.gz`)."
  def read!(path, decode_opts \\ []) do
    bytes = File.read!(path)
    bytes = if String.ends_with?(path, ".gz"), do: :zlib.gunzip(bytes), else: bytes
    Jason.decode!(bytes, decode_opts)
  end

  @doc "The chunker golden set (809 notes), atom keys."
  def chunker, do: read!(@chunker, keys: :atoms)

  @doc "The chunker golden set for today's path-free chunker, atom keys."
  def chunker_path_free, do: read!(@chunker_path_free, keys: :atoms)

  @doc "The 809 golden notes' raw text."
  def chunker_inputs, do: Enum.map(chunker(), & &1.input)
end
