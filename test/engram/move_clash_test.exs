defmodule Engram.MoveClashTest do
  use ExUnit.Case, async: true

  alias Engram.MoveClash

  test "an item landing on the exact path another leaves" do
    steps = [{"a/b/x.md", "a/x.md", 1}, {"a/b/b/x.md", "a/b/x.md", 2}]
    assert MoveClash.find([{"a/x.md", 1}, {"a/b/x.md", 2}], steps) == 2
  end

  test "an item landing on a case variant of the path another leaves" do
    steps = [{"a/b/Ä.md", "a/Ä.md", 1}, {"a/b/b/ä.md", "a/b/ä.md", 2}]
    assert MoveClash.find([{"a/Ä.md", 1}, {"a/b/ä.md", 2}], steps) == 2
  end

  test "a change of case only does not leave the file" do
    steps = [{"Foo/A.md", "foo/A.md", 1}, {"Foo/a.md", "foo/a.md", 2}]
    assert MoveClash.find([{"foo/A.md", 1}, {"foo/a.md", 2}], steps) == nil
  end

  test "but it does leave its exact path" do
    steps = [{"A.md", "a.md", 1}, {"x/A.md", "A.md", 2}]
    assert MoveClash.find([{"a.md", 1}, {"A.md", 2}], steps) == 2
  end

  test "an item may come back to a path it left itself, or stay put" do
    steps = [{"a.md", "b/a.md", 1}, {"b/a.md", "a.md", 1}, {"c.md", "c.md", 2}]
    assert MoveClash.find([{"a.md", 1}, {"c.md", 2}], steps) == nil
  end
end
