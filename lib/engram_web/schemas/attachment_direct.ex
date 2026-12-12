defmodule EngramWeb.Schemas.AttachmentDirectStartRequest do
  @moduledoc "Files to upload client-sealed, straight to storage (up to 50)."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentDirectStartRequest",
    example: %{
      uploads: [
        %{
          client_upload_id: "6f1c2a52-8a43-4c1e-9f0e-6f9d7b1d2c3a",
          path: "assets/diagram.png",
          size_bytes: 48_213,
          mime_type: "image/png",
          mtime: 1_765_400_000.0,
          file_key: "q3J0ZXN0LWtleS1ub3QtcmVhbC0zMi1ieXRlcy0hIQ==",
          part_sha256: ["n4bQgYhMfWWaL+qgxVrQFaO/TxsrC4Is0V1sFbDwCgg="]
        }
      ]
    },
    type: :object,
    properties: %{
      uploads: %Schema{
        type: :array,
        maxItems: 50,
        items: %Schema{
          type: :object,
          properties: %{
            client_upload_id: %Schema{
              type: :string,
              format: :uuid,
              description: "A client UUIDv4, bound into every sealed segment; the session id."
            },
            path: %Schema{type: :string},
            size_bytes: %Schema{type: :integer, minimum: 0},
            mime_type: %Schema{type: :string, nullable: true},
            mtime: %Schema{type: :number, format: :float},
            file_key: %Schema{type: :string, format: :byte, description: "32 bytes, base64"},
            part_sha256: %Schema{
              type: :array,
              items: %Schema{type: :string, format: :byte},
              description:
                "SHA-256 (base64) of each sealed part to presign now, from part 1. At most " <>
                  "64 MiB of sealed parts per call; the rest come from `part-urls`."
            }
          },
          required: [:client_upload_id, :path, :size_bytes, :file_key]
        }
      }
    },
    required: [:uploads]
  })
end

defmodule EngramWeb.Schemas.AttachmentDirectPartUrl do
  @moduledoc "A presigned UploadPart URL: PUT exactly that part's sealed bytes."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentDirectPartUrl",
    type: :object,
    properties: %{n: %Schema{type: :integer}, url: %Schema{type: :string}},
    required: [:n, :url]
  })
end

defmodule EngramWeb.Schemas.AttachmentDirectSession do
  @moduledoc "An open client-sealed session and its presigned part URLs."
  alias EngramWeb.Schemas.AttachmentDirectPartUrl
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentDirectSession",
    type: :object,
    properties: %{
      upload_id: %Schema{type: :string, format: :uuid},
      part_size: %Schema{type: :integer},
      part_count: %Schema{type: :integer},
      expires_at: %Schema{type: :string, format: :"date-time"},
      urls: %Schema{type: :array, items: AttachmentDirectPartUrl}
    },
    required: [:upload_id, :part_size, :part_count, :expires_at, :urls]
  })
end

defmodule EngramWeb.Schemas.AttachmentDirectItem do
  @moduledoc """
  One file's answer in a direct batch. `status` is the HTTP status the same
  answer has as a whole response; a refusal carries that response's body
  (`error`, `reason`, ...). `via: "server"` sends the file through the
  server routes instead.
  """
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentDirectItem",
    type: :object,
    additionalProperties: true,
    properties: %{
      status: %Schema{type: :integer},
      upload_id: %Schema{type: :string, nullable: true},
      via: %Schema{type: :string, enum: ["server"]},
      error: %Schema{type: :string},
      assembled: %Schema{type: :boolean},
      retry_after: %Schema{type: :integer}
    }
  })
end

defmodule EngramWeb.Schemas.AttachmentDirectBatch do
  @moduledoc "Per-file answers, in request order."
  alias EngramWeb.Schemas.AttachmentDirectItem
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentDirectBatch",
    type: :object,
    properties: %{uploads: %Schema{type: :array, items: AttachmentDirectItem}},
    required: [:uploads]
  })
end

defmodule EngramWeb.Schemas.AttachmentDirectPartUrlsRequest do
  @moduledoc "More parts of an open session to presign."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentDirectPartUrlsRequest",
    example: %{parts: [%{n: 2, sha256: "n4bQgYhMfWWaL+qgxVrQFaO/TxsrC4Is0V1sFbDwCgg="}]},
    type: :object,
    properties: %{
      parts: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            n: %Schema{type: :integer, minimum: 1},
            sha256: %Schema{type: :string, format: :byte}
          },
          required: [:n, :sha256]
        }
      }
    },
    required: [:parts]
  })
end

defmodule EngramWeb.Schemas.AttachmentDirectCompleteRequest do
  @moduledoc "Sessions to complete (up to 50, 10,000 parts in total)."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentDirectCompleteRequest",
    example: %{
      uploads: [
        %{
          upload_id: "6f1c2a52-8a43-4c1e-9f0e-6f9d7b1d2c3a",
          plaintext_digest: "LCa0a2j/xo/5m0U8HTBBNBNCLXBkg7+g+YpeiGJm564="
        }
      ]
    },
    type: :object,
    properties: %{
      uploads: %Schema{
        type: :array,
        maxItems: 50,
        items: %Schema{
          type: :object,
          properties: %{
            upload_id: %Schema{type: :string, format: :uuid},
            plaintext_digest: %Schema{
              type: :string,
              format: :byte,
              description: "SHA-256 (base64) of the whole plaintext"
            }
          },
          required: [:upload_id, :plaintext_digest]
        }
      }
    },
    required: [:uploads]
  })
end

defmodule EngramWeb.Schemas.AttachmentDownloadTargetsRequest do
  @moduledoc "Up to 100 attachment paths or ids to download."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentDownloadTargetsRequest",
    example: %{paths: ["assets/diagram.png"]},
    type: :object,
    properties: %{
      paths: %Schema{type: :array, maxItems: 100, items: %Schema{type: :string}},
      ids: %Schema{type: :array, maxItems: 100, items: %Schema{type: :string, format: :uuid}}
    }
  })
end

defmodule EngramWeb.Schemas.AttachmentDownloadTargets do
  @moduledoc """
  Per item, in request order: a presigned GET pinned to the row's object
  version, with the file key and segment layout to open it; or `via:
  "server"`; or a refusal carrying `status` (404, 410 `blob_missing`, 503
  `verify_pending`).
  """
  alias EngramWeb.Schemas.AttachmentDirectItem
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentDownloadTargets",
    type: :object,
    properties: %{targets: %Schema{type: :array, items: AttachmentDirectItem}},
    required: [:targets]
  })
end
