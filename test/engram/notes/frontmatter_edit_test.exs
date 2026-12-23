defmodule Engram.Notes.FrontmatterEditTest do
  use ExUnit.Case, async: true

  alias Engram.Notes.FrontmatterEdit

  @body "# Title\n\nBody with --- and #inline\n"
  @note "---\nstatus: draft\ntags:\n  - work\n---\n" <> @body

  defp edit(text, ops) do
    FrontmatterEdit.apply(text, Map.merge(%{set: %{}, unset: [], add: %{}, remove: %{}}, ops))
  end

  defp edit!(text, ops) do
    {:ok, out} = edit(text, ops)
    assert String.ends_with?(out, @body)
    {FrontmatterEdit.properties(out), out}
  end

  test "set replaces, adds new keys after the old ones, and leaves the body alone" do
    {props, out} = edit!(@note, %{set: %{"status" => "done", "due" => "2026-12-31", "n" => 3}})
    assert props == %{"status" => "done", "tags" => ["work"], "due" => "2026-12-31", "n" => 3}
    assert out =~ ~r/\A---\nstatus: .*tags:.*due:.*'n': 3\n---\n/s
  end

  test "a note without frontmatter gets a block, and unsetting the last key removes it" do
    {props, out} = edit!(@body, %{set: %{"status" => "new"}})
    assert props == %{"status" => "new"}
    assert {:ok, @body} = edit(out, %{unset: ["status"]})
  end

  test "add and remove work on lists, fold tag case and strip #" do
    {props, out} = edit!(@note, %{add: %{"tags" => ["#Home", "WORK"], "aliases" => ["T"]}})
    assert props["tags"] == ["work", "Home"]
    assert props["aliases"] == ["T"]
    {props, _} = edit!(out, %{remove: %{"tags" => ["home"]}})
    assert props["tags"] == ["work"]
  end

  test "every edit is idempotent" do
    ops = %{set: %{"status" => "done"}, add: %{"tags" => ["x"]}, unset: ["gone"]}
    {:ok, once} = edit(@note, ops)
    assert {:ok, ^once} = edit(once, ops)
  end

  test "values that look like other types stay the type that was sent" do
    set = %{"a" => "true", "b" => "12", "c" => nil, "d" => ["x", "y: z"], "e" => "it's: \"q\""}
    {props, _} = edit!(@body, %{set: set})
    assert props == set
  end

  test "refusals name the problem" do
    assert {:error, "nothing to change" <> _} = edit(@note, %{})
    assert {:error, "status is not a list" <> _} = edit(@note, %{add: %{"status" => ["x"]}})

    assert {:error, "tags is named more than once" <> _} =
             edit(@note, %{set: %{"tags" => []}, add: %{"tags" => ["x"]}})

    assert {:error, "a tag must" <> _} = edit(@note, %{add: %{"tags" => ["2026"]}})
    assert {:error, "add and remove take" <> _} = edit(@note, %{add: %{"tags" => "x"}})
  end

  test "a block that is not valid YAML is refused, not rewritten" do
    assert {:error, msg} = edit("---\na: [1\nb: }\n---\n" <> @body, %{set: %{"x" => 1}})
    assert msg =~ "not valid YAML"
  end
end
