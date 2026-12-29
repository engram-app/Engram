defmodule EngramWeb.Schemas.TrashResponse do
  @moduledoc false
  alias EngramWeb.Schemas.Paging
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "TrashResponse",
    type: :object,
    properties: %{
      items: %Schema{
        type: :array,
        description: "Newest deletion first.",
        items: %Schema{
          type: :object,
          properties: %{
            id: %Schema{type: :string, format: :uuid},
            kind: %Schema{type: :string, enum: ["note", "attachment"]},
            path: %Schema{
              type: :string,
              nullable: true,
              description: "Where a restore puts it back; null when it cannot be read."
            },
            readable: %Schema{
              type: :boolean,
              description:
                "False when the item is damaged: it has no name and cannot be restored."
            },
            deleted_at: %Schema{type: :string, format: :"date-time"},
            expires_at: %Schema{
              type: :string,
              format: :"date-time",
              description: "When the item stops being restorable."
            }
          },
          required: [:id, :kind, :path, :readable, :deleted_at, :expires_at]
        }
      },
      retention_days: %Schema{
        type: :integer,
        description:
          "Days a deleted item stays restorable on this plan. Each item's `expires_at` is " <>
            "exact: an attachment deleted without an undo id lasts one day."
      },
      emptying: %Schema{
        type: :boolean,
        description: "True while an \"empty trash\" of this vault is still running."
      },
      empty_failed: %Schema{
        type: :boolean,
        description:
          "True when the last \"empty trash\" of this vault gave up. What it left may be " <>
            "missing from `items` for an hour or two: files whose erase was cut off."
      },
      next_cursor: Paging.next_cursor()
    },
    required: [:items, :retention_days, :emptying, :empty_failed, :next_cursor]
  })
end

defmodule EngramWeb.Schemas.TrashRestoreResponse do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "TrashRestoreResponse",
    type: :object,
    properties: %{
      path: %Schema{type: :string, description: "Where the item is back."}
    },
    required: [:path]
  })
end

defmodule EngramWeb.Schemas.TrashEmptyResponse do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "TrashEmptyResponse",
    type: :object,
    properties: %{
      before: %Schema{
        type: :string,
        format: :"date-time",
        description: "Items deleted before this moment are being erased; later ones stay."
      }
    },
    required: [:before]
  })
end
