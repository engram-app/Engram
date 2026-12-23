defmodule Engram.MCP.ToolMeta do
  @moduledoc """
  What a tool descriptor tells the app around the model, not the model itself.
  Today: OpenAI's per-tool sign-in policy
  (https://developers.openai.com/plugins/llms-full.txt, "Triggering
  authentication UI" and "Tool descriptor parameters"). Other clients ignore
  the keys.
  """

  alias Engram.OAuth

  @doc """
  The descriptor keys for tool `name`, with `own` (the tool's own `_meta`)
  kept. `writes?` is `Tools.writes_vault?/1`, what the scope gate asks, so the
  declared scope is the enforced one. `_meta` repeats `securitySchemes` for
  clients that read only `_meta`.
  """
  @spec descriptor(String.t(), boolean(), map()) :: map()
  def descriptor(_name, writes?, own \\ %{}) do
    scope = OAuth.scope_for(if writes?, do: :write, else: :read)
    schemes = [%{"type" => "oauth2", "scopes" => [scope]}]

    %{
      "securitySchemes" => schemes,
      "_meta" => Map.put(own, "securitySchemes", schemes)
    }
  end
end
