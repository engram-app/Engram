defmodule EngramWeb.Schemas.User do
  @moduledoc "The authenticated user's profile."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "User",
    type: :object,
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      email: %Schema{type: :string, format: :email},
      role: %Schema{type: :string, example: "user"},
      display_name: %Schema{type: :string, nullable: true},
      locale: %Schema{
        type: :string,
        nullable: true,
        description: "UI language as a BCP 47 tag, as last reported by a client.",
        example: "pt-BR"
      },
      analytics_id: %Schema{
        type: :string,
        nullable: true,
        description:
          "Keyed pseudonymous identifier (HMAC of the user's email) for client-side " <>
            "analytics identify calls; null when the user opted out. See " <>
            "Engram.Analytics.client_id/1."
      },
      analytics_opt_out: %Schema{
        type: :boolean,
        description: "The user objected to analytics; the client must send nothing."
      }
    },
    required: [:id, :email, :analytics_id, :analytics_opt_out]
  })
end

defmodule EngramWeb.Schemas.UserResponse do
  @moduledoc false
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "UserResponse",
    type: :object,
    properties: %{user: EngramWeb.Schemas.User},
    required: [:user]
  })
end

defmodule EngramWeb.Schemas.UpdateProfileRequest do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "UpdateProfileRequest",
    type: :object,
    properties: %{
      display_name: %Schema{type: :string, nullable: true},
      locale: %Schema{
        type: :string,
        description: "BCP 47 language tag, stored in canonical casing",
        pattern: "^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$",
        maxLength: 35,
        example: "pt-BR"
      },
      analytics_opt_out: %Schema{
        type: :boolean,
        description:
          "true objects to product analytics and erases the user's PostHog person; false withdraws the objection"
      }
    },
    example: %{"display_name" => "Ada Lovelace", "locale" => "en"}
  })
end

defmodule EngramWeb.Schemas.DeleteAccountRequest do
  @moduledoc "Self-serve account deletion requires the account password."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "DeleteAccountRequest",
    type: :object,
    properties: %{password: %Schema{type: :string, format: :password}},
    required: [:password],
    example: %{"password" => "correct horse battery staple"}
  })
end

defmodule EngramWeb.Schemas.OkFlag do
  @moduledoc "Generic success acknowledgement."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "OkFlag",
    type: :object,
    properties: %{ok: %Schema{type: :boolean, example: true}},
    required: [:ok]
  })
end

defmodule EngramWeb.Schemas.StorageUsage do
  @moduledoc "Per-user attachment storage usage and caps (bytes)."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "StorageUsage",
    type: :object,
    properties: %{
      used_bytes: %Schema{type: :integer},
      file_count: %Schema{type: :integer},
      max_bytes: %Schema{type: :integer},
      max_attachment_bytes: %Schema{
        type: :integer,
        description: "Per-file cap for the user's plan."
      }
    },
    required: [:used_bytes, :file_count, :max_bytes, :max_attachment_bytes]
  })
end

defmodule EngramWeb.Schemas.AccountExport do
  @moduledoc "One account export and the archives it holds."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AccountExport",
    type: :object,
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      status: %Schema{type: :string, enum: ["pending", "running", "ready", "failed", "expired"]},
      requested_at: %Schema{type: :string, format: :"date-time"},
      expires_at: %Schema{type: :string, format: :"date-time", nullable: true},
      size_bytes: %Schema{type: :integer, nullable: true},
      error: %Schema{
        type: :string,
        nullable: true,
        enum: ["too_large"],
        description:
          "Why it failed, when there is more to say than that it did. `too_large`: a vault " <>
            "takes longer than one export may run, so a new request fails too."
      },
      archives: %Schema{
        type: :array,
        description: "One zip per vault; empty unless the export can be downloaded now.",
        items: %Schema{
          type: :object,
          properties: %{
            part: %Schema{type: :integer},
            vault_name: %Schema{type: :string, nullable: true},
            size_bytes: %Schema{type: :integer},
            warnings: %Schema{
              type: :integer,
              description: "Items left out or incomplete, listed in EXPORT-WARNINGS.txt."
            }
          },
          required: [:part, :vault_name, :size_bytes, :warnings]
        }
      }
    },
    required: [:id, :status, :requested_at, :expires_at, :size_bytes, :error, :archives]
  })
end

defmodule EngramWeb.Schemas.AccountExportsResponse do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AccountExportsResponse",
    type: :object,
    properties: %{
      enabled: %Schema{type: :boolean, description: "False: this server offers no exports."},
      exports: %Schema{type: :array, items: EngramWeb.Schemas.AccountExport},
      blocked: %Schema{
        type: :string,
        nullable: true,
        enum: ["already_running", "lifetime_exceeded", "rate_exceeded", "too_large"],
        description: "Why a new export cannot be requested now; null when it can."
      },
      retry_at: %Schema{type: :string, format: :"date-time", nullable: true}
    },
    required: [:enabled, :exports, :blocked, :retry_at]
  })
end

defmodule EngramWeb.Schemas.AccountExportDownload do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AccountExportDownload",
    type: :object,
    properties: %{url: %Schema{type: :string, nullable: true}},
    required: [:url]
  })
end
