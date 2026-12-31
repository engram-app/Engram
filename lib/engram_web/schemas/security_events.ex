defmodule EngramWeb.Schemas.SecurityEventsResponse do
  @moduledoc false
  alias EngramWeb.Schemas.Paging
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "SecurityEventsResponse",
    type: :object,
    properties: %{
      events: %Schema{
        type: :array,
        description: "Newest first.",
        items: %Schema{
          type: :object,
          properties: %{
            id: %Schema{type: :string, format: :uuid},
            kind: %Schema{
              type: :string,
              description:
                "What happened: #{Enum.map_join(Engram.SecurityEvents.kinds(), ", ", &"`#{&1}`")}. " <>
                  "More may be added."
            },
            name: %Schema{
              type: :string,
              nullable: true,
              description: "The app, device or API key; null when it had no name."
            },
            connection: %Schema{
              type: :string,
              enum: ["app", "device"],
              nullable: true,
              description: "What a `connection_revoked` was; null for every other kind."
            },
            inserted_at: %Schema{type: :string, format: :"date-time"}
          },
          required: [:id, :kind, :name, :connection, :inserted_at]
        }
      },
      next_cursor: Paging.next_cursor()
    },
    required: [:events, :next_cursor]
  })
end
