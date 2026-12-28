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
                  "64 MiB of sealed parts per call; the rest come from `part-urls`. Format 2 only."
            },
            format: %Schema{
              type: :integer,
              enum: [2, 3],
              description:
                "The attachment format the client seals: 2 (default) or 3 (compressed " <>
                  "segments; only when the socket advertises it in `attachment_formats`)."
            },
            sealed_lens: %Schema{
              type: :array,
              maxItems: 10_000,
              items: %Schema{type: :integer, minimum: 0},
              description:
                "Format 3: each segment's sealed length, in order (one per 8 MiB of " <>
                  "plaintext). The server packs them into parts and answers the plan."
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
  @moduledoc """
  An open client-sealed session and its presigned part URLs. A format 3
  session carries `format: 3` and no `part_size` (its parts follow the plan
  start returned).
  """
  alias EngramWeb.Schemas.AttachmentDirectPartUrl
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AttachmentDirectSession",
    type: :object,
    properties: %{
      upload_id: %Schema{type: :string, format: :uuid},
      format: %Schema{type: :integer, enum: [3], description: "Present for format 3 only"},
      part_size: %Schema{type: :integer, description: "Format 2 only"},
      part_count: %Schema{type: :integer},
      expires_at: %Schema{type: :string, format: :"date-time"},
      urls: %Schema{type: :array, items: AttachmentDirectPartUrl}
    },
    required: [:upload_id, :part_count, :expires_at, :urls]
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
      retry_after: %Schema{type: :integer},
      server_attachment: EngramWeb.Schemas.AttachmentMeta,
      format: %Schema{type: :integer, description: "3 for a format 3 session or target"},
      parts: %Schema{
        type: :array,
        description:
          "Format 3 start: the server's plan. Part `n` holds segments `first_seg` to " <>
            "`last_seg` (0-based, inclusive) and is exactly `len` sealed bytes.",
        items: %Schema{
          type: :object,
          properties: %{
            n: %Schema{type: :integer},
            first_seg: %Schema{type: :integer},
            last_seg: %Schema{type: :integer},
            len: %Schema{type: :integer}
          },
          required: [:n, :first_seg, :last_seg, :len]
        }
      },
      formats: %Schema{
        type: :array,
        items: %Schema{type: :integer},
        description: "`format_unsupported`: the formats to seal the file in instead"
      },
      segment_index: %Schema{
        type: :string,
        format: :byte,
        description: "Format 3 target: the sealed segment index (opens under the file key)"
      },
      retry: %Schema{
        type: :boolean,
        description: "Download target past this response's segment index cap: ask again"
      }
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
            },
            base_hash: EngramWeb.Schemas.AttachmentBaseHash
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
      ids: %Schema{type: :array, maxItems: 100, items: %Schema{type: :string, format: :uuid}},
      formats: %Schema{
        type: :array,
        items: %Schema{type: :integer},
        description:
          "Attachment formats the client opens; default [2]. List 3 for format 3 targets."
      }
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
