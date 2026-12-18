defmodule EngramWeb.Schemas.AttachmentStagedStartRequest do
  @moduledoc "One large file an agent uploads straight to storage as plaintext (staged)."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentStagedStartRequest",
    example: %{
      path: "exports/report.csv",
      size_bytes: 41_943_040,
      mtime: 1_765_400_000.0,
      client_upload_id: "6f1c2a52-8a43-4c1e-9f0e-6f9d7b1d2c3a",
      part_sha256: ["n4bQgYhMfWWaL+qgxVrQFaO/TxsrC4Is0V1sFbDwCgg="]
    },
    type: :object,
    required: [:path, :size_bytes],
    properties: %{
      path: %Schema{type: :string},
      size_bytes: %Schema{
        type: :integer,
        description: "Over the single-request limit (max_body_bytes) and at most 20 GiB"
      },
      mtime: %Schema{type: :number, format: :float},
      mime_type: %Schema{type: :string, nullable: true},
      client_upload_id: %Schema{
        type: :string,
        format: :uuid,
        description: "Optional UUIDv4: a retried start with the same id returns the same session"
      },
      part_sha256: %Schema{
        type: :array,
        maxItems: 32,
        items: %Schema{type: :string, format: :byte},
        description: "Base64 SHA-256 of each 8 MiB part to presign now, from part 1 (at most 32)"
      }
    }
  })
end

defmodule EngramWeb.Schemas.AttachmentStagedSession do
  @moduledoc "A staged session: plaintext part size and count, and presigned part URLs."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentStagedSession",
    type: :object,
    properties: %{
      upload_id: %Schema{type: :string, format: :uuid},
      part_size: %Schema{type: :integer},
      part_count: %Schema{type: :integer},
      expires_at: %Schema{type: :string, format: :"date-time"},
      urls: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{n: %Schema{type: :integer}, url: %Schema{type: :string}}
        },
        description:
          "UploadPart URLs: PUT exactly that part's bytes with the signed content-length and " <>
            "x-amz-checksum-sha256 headers, no authorization header. Live 10 minutes."
      }
    }
  })
end

defmodule EngramWeb.Schemas.AttachmentStagedPartUrlsRequest do
  @moduledoc "More parts of a staged session to presign."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentStagedPartUrlsRequest",
    example: %{parts: [%{n: 2, sha256: "n4bQgYhMfWWaL+qgxVrQFaO/TxsrC4Is0V1sFbDwCgg="}]},
    type: :object,
    required: [:parts],
    properties: %{
      parts: %Schema{
        type: :array,
        maxItems: 32,
        items: %Schema{
          type: :object,
          required: [:n, :sha256],
          properties: %{
            n: %Schema{type: :integer, minimum: 1},
            sha256: %Schema{type: :string, format: :byte}
          }
        }
      }
    }
  })
end

defmodule EngramWeb.Schemas.AttachmentStagedStatus do
  @moduledoc "Where a staged session is: open, sealing, committed, superseded or failed."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentStagedStatus",
    type: :object,
    properties: %{
      upload_id: %Schema{type: :string, format: :uuid},
      status: %Schema{
        type: :string,
        enum: ["open", "sealing", "committed", "superseded", "failed"]
      },
      retry_after: %Schema{type: :integer, description: "Seconds before polling again"},
      seal_error: %Schema{type: :string, nullable: true}
    }
  })
end
