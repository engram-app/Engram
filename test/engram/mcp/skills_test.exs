defmodule Engram.MCP.SkillsTest do
  @moduledoc "The skill files, shared by the ChatGPT plugin and `Engram.MCP.Skills`."
  use ExUnit.Case, async: true

  alias Engram.MCP.Skills
  alias Engram.MCP.Tools

  @dir "openai-plugin/skills"

  defp files do
    for name <- File.ls!(@dir), do: {name, File.read!(Path.join([@dir, name, "SKILL.md"]))}
  end

  test "every skill in the plugin is served, with the digest and size of its file" do
    for {name, text} <- files() do
      uri = "skill://#{name}/SKILL.md"
      entry = Enum.find(Skills.list(), &(&1["uri"] == uri))
      digest = Base.encode16(:crypto.hash(:sha256, text), case: :lower)

      assert entry["resources"] ==
               [%{"uri" => uri, "digest" => "sha256:" <> digest, "size" => byte_size(text)}]
    end

    assert length(Skills.list()) == length(files())
  end

  # A client drops a skill whose listed frontmatter differs from the file's.
  test "the listed frontmatter is what a YAML parser reads from the file" do
    for {name, text} <- files() do
      [_, head, body] = String.split(text, "---\n", parts: 3)
      yaml = YamlElixir.read_from_string!(head)
      entry = Enum.find(Skills.list(), &(&1["frontmatter"]["name"] == name))

      assert entry["frontmatter"] == yaml
      assert Map.keys(yaml) == ["description", "name"]
      assert String.length(yaml["description"]) <= 1024
      assert String.trim(body) != ""
    end
  end

  test "a skill names only tools and arguments that exist" do
    tools = Tools.wire_list()

    arguments =
      Enum.flat_map(tools, fn tool -> Map.keys(tool["inputSchema"]["properties"] || %{}) end)

    # Values and reply fields the text also puts in code style.
    other = ~w(keyword content_hash next_cursor)
    known = Enum.map(tools, & &1["name"]) ++ arguments ++ other

    for {name, text} <- files(), [_, word] <- Regex.scan(~r/`([^`]+)`/, text) do
      assert word in known, "#{name} names `#{word}`"
    end
  end

  test "the skills keep the user's text and name the right vault" do
    text = Map.new(files())
    assert text["save"] =~ ~r/replace a section, read the note with `read_notes`/
    assert text["recall"] =~ ~r/more than one vault.*`vault_id`/s
    refute text["get-started"] =~ "roughly how much"
  end

  # An entry lists every file of its skill, and `Skills` lists one.
  test "a skill is one file" do
    for {name, _} <- files(), do: assert(File.ls!(Path.join(@dir, name)) == ["SKILL.md"])
  end

  test "the plugin's onboarding skill exists" do
    plugin = "openai-plugin/plugin.json" |> File.read!() |> Jason.decode!()
    path = plugin["extensions"]["com.openai"]["onboardingSkill"]
    assert File.exists?(Path.join("openai-plugin", path))
  end
end
