defmodule Engram.MCP.Skills do
  @moduledoc """
  Engram's skills (how to save, how to recall, first steps) over the MCP skills
  extension `io.modelcontextprotocol/skills`: `skills/list`, `skills/get` and
  `resources/read` of `skill://` URIs. Claude loads them from the server.

  The files are the ones the ChatGPT plugin ships (`openai-plugin/skills/`), read
  at compile time, so both apps get the same text. They hold no user data and are
  the same for every caller. A client drops a skill whose bytes do not match the
  digest listed here, so the digest is always computed from what is served.

  Behind the `mcp_skills` flag, default off. Spec (beta):
  https://skills.extensions.modelcontextprotocol.io/specification/beta/skills
  """

  @extension "io.modelcontextprotocol/skills"
  @scheme "skill://"
  @names ~w(get-started save recall)
  @dir "openai-plugin/skills"

  @skills (for name <- @names do
             file = Path.join([@dir, name, "SKILL.md"])
             @external_resource file
             text = File.read!(file)
             uri = @scheme <> name <> "/SKILL.md"
             [_, head, _body] = String.split(text, "---\n", parts: 3)

             # One plain `key: value` per line; `skills_test.exs` holds the
             # files to that by comparing with a real YAML parser.
             frontmatter =
               for line <- String.split(head, "\n", trim: true), into: %{} do
                 [key, value] = String.split(line, ": ", parts: 2)
                 {key, value}
               end

             digest = :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)

             %{
               text: text,
               entry: %{
                 "uri" => uri,
                 "frontmatter" => frontmatter,
                 "resources" => [
                   %{"uri" => uri, "digest" => "sha256:" <> digest, "size" => byte_size(text)}
                 ]
               }
             }
           end)

  @spec enabled?() :: boolean()
  def enabled?, do: Engram.ServiceConfig.get(:mcp_skills, false) == true

  @doc "Adds the extension to the `server/discover` capabilities while the flag is on."
  def declare(capabilities) do
    if enabled?(),
      do: Map.put(capabilities, "extensions", %{@extension => %{}}),
      else: capabilities
  end

  @doc "The `skills/list` entries."
  def list, do: Enum.map(@skills, & &1.entry)

  @doc "Whether `uri` names a skill file. The scheme is case-insensitive (RFC 3986)."
  @spec uri?(String.t()) :: boolean()
  def uri?(<<scheme::binary-size(8), _::binary>>), do: String.downcase(scheme) == @scheme
  def uri?(_uri), do: false

  @doc "The `skills/get` entry of the skill at `uri`."
  def get(uri), do: with({:ok, skill} <- find(uri), do: {:ok, skill.entry})

  @doc "The `resources/read` result of the skill file at `uri`."
  def contents(uri) do
    with {:ok, skill} <- find(uri) do
      item = %{"uri" => uri, "mimeType" => "text/markdown", "text" => skill.text}
      {:ok, %{"contents" => [item]}}
    end
  end

  # Off means not served at all, also to a client that remembers a URI.
  defp find(uri) do
    skill = enabled?() && Enum.find(@skills, &(&1.entry["uri"] == uri))
    if skill, do: {:ok, skill}, else: :error
  end
end
