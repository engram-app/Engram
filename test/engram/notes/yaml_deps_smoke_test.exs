defmodule Engram.Notes.YamlDepsSmokeTest do
  use ExUnit.Case, async: true

  alias Engram.Notes.Frontmatter

  test "yaml_elixir parses and the canonical emit round-trips the map" do
    {:ok, parsed} = YamlElixir.read_from_string("title: Hello\ntags:\n  - a\n  - b\n")
    assert parsed == %{"title" => "Hello", "tags" => ["a", "b"]}

    values = Map.new(parsed, fn {k, v} -> {k, Jason.encode!(v)} end)
    emitted = Frontmatter.emit(["title", "tags"], values)
    {:ok, reparsed} = YamlElixir.read_from_string(emitted)
    assert reparsed == parsed
  end
end
