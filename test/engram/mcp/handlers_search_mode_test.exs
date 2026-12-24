defmodule Engram.MCP.HandlersSearchModeTest do
  use ExUnit.Case, async: true

  alias Engram.MCP.Handlers
  alias Engram.MCP.Tools

  test "search_notes tool advertises the mode enum" do
    tool = Enum.find(Tools.list(), &(&1.name == "search_notes"))
    assert tool.inputSchema["properties"]["mode"]["enum"] == ["hybrid", "keyword", "vector"]
    assert tool.inputSchema["properties"]["mode"]["default"] == "hybrid"
  end

  test "search_notes vault_id is an OPTIONAL narrower (searches all vaults by default)" do
    tool = Enum.find(Tools.list(), &(&1.name == "search_notes"))
    vault_id = tool.inputSchema["properties"]["vault_id"]

    assert vault_id["type"] == "string"
    # Not required (unlike navigation/write tools, which need it when multi-vault).
    refute "vault_id" in (tool.inputSchema["required"] || [])
    assert vault_id["description"] =~ "every vault"
  end

  # A kwsearch outage with the sparse store no longer written: the same
  # retryable copy as the REST 503, not the generic "Search unavailable."
  test "render_search/2: keyword search down reads as temporarily unavailable" do
    assert Handlers.render_search({:error, :keyword_degraded}, %{}) ==
             {:error,
              "Keyword search is temporarily unavailable. Try again shortly, or use hybrid or vector mode."}
  end

  describe "render_search/2 vault attribution (cross-vault mode)" do
    test "labels each result with its vault when a names map is given" do
      results =
        {:ok,
         [
           %{score: 0.91, vault_id: "v1", source_path: "Health/A.md", text: "aaa", title: "A"},
           %{score: 0.82, vault_id: "v2", source_path: "Work/B.md", text: "bbb"}
         ]}

      {:ok, text, structured} =
        Handlers.render_search(results, %{"v1" => "Health", "v2" => "Work"})

      assert text =~ "**Vault:** Health (v1)"
      assert text =~ "**Vault:** Work (v2)"

      # structuredContent carries the same attribution the markdown labels.
      assert [%{"vault" => "Health", "vault_id" => "v1"}, %{"vault" => "Work"}] =
               structured["results"]
    end

    # Claude Code moves a reply over 50,000 characters to a file.
    test "20 long hits all stay, cut around their match, under 50,000 characters" do
      long =
        String.duplicate("filler words\n", 230) <>
          "the zebra protocol " <> String.duplicate("more\n", 60)

      hits =
        for i <- 1..20,
            do: %{score: 0.9, source_path: "N#{i}.md", text: long, title: "N", tags: []}

      {:ok, _text, structured} = Handlers.render_search({:ok, hits}, %{}, "zebra")

      assert length(structured["results"]) == 20
      assert Enum.all?(structured["results"], &(&1["text"] =~ "zebra protocol"))
      assert String.length(Jason.encode!(structured)) < 50_000

      {:ok, _text, few} = Handlers.render_search({:ok, Enum.take(hits, 5)}, %{}, "zebra")
      assert Enum.all?(few["results"], &(&1["text"] == long))
    end

    test "single-vault mode (empty names) emits no vault label" do
      results = {:ok, [%{score: 0.9, vault_id: "v1", source_path: "A.md", text: "x", title: "A"}]}

      {:ok, text, structured} = Handlers.render_search(results, %{})

      refute text =~ "**Vault:**"
      assert text =~ "**Title:** A"

      # No names map means single-vault mode: the payload omits the keys too,
      # rather than emitting a null vault a client would have to special-case.
      refute Map.has_key?(hd(structured["results"]), "vault")
    end

    test "an empty result still carries the results key" do
      assert {:ok, "No results found.", %{"results" => []}} =
               Handlers.render_search({:ok, []}, %{"v1" => "Health"})
    end

    test "a busy search is a retryable rate_limited error, not an outage" do
      assert {:error, {:rate_limited, message}} =
               Handlers.render_search({:error, :search_busy}, %{})

      assert message =~ "retry"
    end

    test "an outage is an error, not a success carrying an excuse" do
      # Was `{:ok, "Search unavailable."}`, which no client could tell apart
      # from a genuine zero-hit search, and which no retry loop would retry.
      assert {:error, "Search unavailable."} = Handlers.render_search({:error, :boom}, %{})
    end
  end

  test "mode arg maps to the Search opt (unknown falls back to hybrid)" do
    assert Handlers.search_mode(%{"mode" => "keyword"}) == :keyword
    assert Handlers.search_mode(%{"mode" => "vector"}) == :vector
    assert Handlers.search_mode(%{"mode" => "nonsense"}) == :hybrid
    assert Handlers.search_mode(%{}) == :hybrid
  end

  describe "build_search_opts/1" do
    test "threads diversity into opts when given a float" do
      opts = Handlers.build_search_opts(%{"diversity" => 0.7})
      assert Keyword.get(opts, :diversity) == 0.7
    end

    test "threads diversity into opts when given 0.0 (boundary)" do
      opts = Handlers.build_search_opts(%{"diversity" => 0.0})
      assert Keyword.get(opts, :diversity) == 0.0
    end

    test "threads diversity into opts when given 1.0 (boundary)" do
      opts = Handlers.build_search_opts(%{"diversity" => 1.0})
      assert Keyword.get(opts, :diversity) == 1.0
    end

    test "omits diversity key when absent" do
      opts = Handlers.build_search_opts(%{})
      refute Keyword.has_key?(opts, :diversity)
    end

    test "omits diversity key when value is a string (non-number)" do
      opts = Handlers.build_search_opts(%{"diversity" => "high"})
      refute Keyword.has_key?(opts, :diversity)
    end

    test "includes default limit and mode" do
      opts = Handlers.build_search_opts(%{})
      assert Keyword.get(opts, :limit) == 5
      assert Keyword.get(opts, :mode) == :hybrid
    end

    test "threads tags into opts when provided" do
      opts = Handlers.build_search_opts(%{"tags" => ["elixir", "phoenix"]})
      assert Keyword.get(opts, :tags) == ["elixir", "phoenix"]
    end

    test "search_notes tool advertises diversity property" do
      tool = Enum.find(Tools.list(), &(&1.name == "search_notes"))
      diversity = tool.inputSchema["properties"]["diversity"]
      assert diversity["type"] == "number"
      assert diversity["minimum"] == 0
      assert diversity["maximum"] == 1
      refute "diversity" in (tool.inputSchema["required"] || [])
    end

    test "build_search_opts plumbs folder, type and date bounds" do
      opts =
        Handlers.build_search_opts(%{
          "query" => "x",
          "folder" => "projects",
          "type" => "Playbook",
          "updated_after" => "2026-01-01T00:00:00Z",
          "created_before" => "bogus"
        })

      assert opts[:folder] == "projects"
      assert opts[:type] == "Playbook"
      assert opts[:updated_after] == ~U[2026-01-01 00:00:00Z]
      refute Keyword.has_key?(opts, :created_before)
    end

    test "search_notes tool advertises folder, type and date-range properties" do
      tool = Enum.find(Tools.list(), &(&1.name == "search_notes"))
      props = tool.inputSchema["properties"]

      assert props["folder"]["type"] == "string"
      assert props["type"]["type"] == "string"

      for key <- ~w(created_after created_before updated_after updated_before) do
        assert props[key]["type"] == "string"
      end
    end
  end
end
