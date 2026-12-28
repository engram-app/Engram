defmodule EngramWeb.Schemas.Vault do
  @moduledoc "A vault. `deleted_at`/`purge_at` are non-null only for soft-deleted vaults."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "Vault",
    type: :object,
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      name: %Schema{type: :string},
      slug: %Schema{type: :string, nullable: true},
      is_default: %Schema{type: :boolean},
      index_name: %Schema{
        type: :string,
        nullable: true,
        description:
          "File name of the vault's index notes; `_index.md` until one is chosen. " <>
            "Null where index notes are not available."
      },
      created_at: %Schema{type: :string, format: :"date-time", nullable: true},
      encrypted: %Schema{
        type: :boolean,
        description: "Always true — vaults are encrypted at rest."
      },
      note_count: %Schema{type: :integer},
      attachment_count: %Schema{type: :integer},
      populated: %Schema{
        type: :boolean,
        description:
          "True once the vault holds a note other than the seeded welcome note " <>
            "(the moment the `vault_populated` event fires)."
      },
      deleted_at: %Schema{type: :string, format: :"date-time", nullable: true},
      purge_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description:
          "When a soft-deleted vault is hard-purged and stops being restorable: deleted_at + " <>
            "#{Engram.Trash.days()} days (30 for one deleted before the window was shortened)."
      }
    },
    required: [:id, :name]
  })
end

defmodule EngramWeb.Schemas.VaultResponse do
  @moduledoc false
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "VaultResponse",
    type: :object,
    properties: %{vault: EngramWeb.Schemas.Vault},
    required: [:vault]
  })
end

defmodule EngramWeb.Schemas.VaultsResponse do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "VaultsResponse",
    type: :object,
    properties: %{
      vaults: %Schema{type: :array, items: EngramWeb.Schemas.Vault},
      access_levels: %Schema{
        type: :boolean,
        description:
          "True when this server supports per-vault access levels and `mcp:read` on OAuth " <>
            "grants and API keys. Absent on servers that predate them."
      },
      paged_vault_tree: %Schema{
        type: :boolean,
        description:
          "True when the web app reads the vault tree in pages. Absent on servers that predate it."
      },
      suggested_vault_name: %Schema{
        type: :string,
        nullable: true,
        description:
          "Present only when a `user_code` query param is supplied (device-link flow). " <>
            "May be null for a perfectly valid code — check `user_code_valid`, not this."
      },
      suggested_device_name: %Schema{
        type: :string,
        nullable: true,
        description:
          "Present only when a `user_code` query param is supplied. The name the plugin " <>
            "suggested for its device (hostname or platform), for a default connection label. " <>
            "Null when the code is invalid or the plugin sent none."
      },
      requested_from_this_network: %Schema{
        type: :boolean,
        nullable: true,
        description:
          "Present only when a `user_code` query param is supplied. Whether the device " <>
            "that started this link did so from the same IP address as this request. Null " <>
            "when the code is invalid or predates the field. Never the address itself."
      },
      requested_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description:
          "Present only when a `user_code` query param is supplied. When the device " <>
            "started this link. Null when the code is invalid."
      },
      user_code_valid: %Schema{
        type: :boolean,
        description:
          "Present only when a `user_code` query param is supplied. True when the code is " <>
            "real, still pending, unexpired, and claimable by the calling user. This is the " <>
            "validity signal; a null `suggested_vault_name` is not."
      }
    },
    required: [:vaults]
  })
end

defmodule EngramWeb.Schemas.UpdateVaultRequest do
  @moduledoc "Partial update — only supplied fields change."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "UpdateVaultRequest",
    type: :object,
    properties: %{
      name: %Schema{type: :string},
      is_default: %Schema{type: :boolean},
      index_name: %Schema{
        type: :string,
        nullable: true,
        description:
          "File name of the vault's index notes, at most 60 characters. `.md` is added. " <>
            "Null or blank goes back to `_index.md`. Notes already there keep their name."
      }
    },
    example: %{
      "name" => "Research (renamed)",
      "is_default" => true
    }
  })
end

defmodule EngramWeb.Schemas.RegisterVaultRequest do
  @moduledoc "Idempotent register-or-fetch by client_id (plugin first-sync)."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "RegisterVaultRequest",
    type: :object,
    properties: %{
      name: %Schema{type: :string},
      client_id: %Schema{type: :string, description: "Client-generated stable vault id."}
    },
    required: [:name, :client_id],
    example: %{
      "name" => "My Vault",
      "client_id" => "obsidian-9f1b2c3d4e5f"
    }
  })
end

defmodule EngramWeb.Schemas.RegisterVaultResponse do
  @moduledoc "A Vault plus a `status` discriminating a fresh create (201) from an existing match (200)."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "RegisterVaultResponse",
    type: :object,
    allOf: [
      EngramWeb.Schemas.Vault,
      %Schema{
        type: :object,
        properties: %{status: %Schema{type: :string, enum: ["created", "existing"]}}
      }
    ]
  })
end

defmodule EngramWeb.Schemas.VaultDeleted do
  @moduledoc "Soft-delete acknowledgement."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "VaultDeleted",
    type: :object,
    properties: %{
      deleted: %Schema{type: :boolean, example: true},
      id: %Schema{type: :string, format: :uuid}
    },
    required: [:deleted, :id]
  })
end

defmodule EngramWeb.Schemas.VaultPurged do
  @moduledoc "Hard-purge acknowledgement."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "VaultPurged",
    type: :object,
    properties: %{
      purged: %Schema{type: :boolean, example: true},
      id: %Schema{type: :string, format: :uuid}
    },
    required: [:purged, :id]
  })
end
