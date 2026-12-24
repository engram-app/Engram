defmodule EngramWeb.Schemas.VaultTreeNote do
  @moduledoc "A note entry in the vault tree (no content, title, tags or hash — see controller moduledoc)."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "VaultTreeNote",
    type: :object,
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      path: %Schema{type: :string},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    },
    required: [:id, :path, :created_at, :updated_at]
  })
end

defmodule EngramWeb.Schemas.VaultTreeAttachment do
  @moduledoc "An attachment entry in the vault tree."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "VaultTreeAttachment",
    type: :object,
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      path: %Schema{type: :string},
      mime_type: %Schema{type: :string, nullable: true},
      size_bytes: %Schema{type: :integer},
      mtime: %Schema{type: :number, format: :float, description: "Client mtime (epoch seconds)"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    },
    required: [:id, :path, :size_bytes, :mtime, :updated_at]
  })
end

defmodule EngramWeb.Schemas.VaultTreeResponse do
  @moduledoc "Every folder, note and attachment the file tree renders, in one response."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "VaultTreeResponse",
    type: :object,
    properties: %{
      folders: %Schema{type: :array, items: EngramWeb.Schemas.Folder},
      notes: %Schema{type: :array, items: EngramWeb.Schemas.VaultTreeNote},
      attachments: %Schema{type: :array, items: EngramWeb.Schemas.VaultTreeAttachment},
      change_seq: %Schema{type: :integer, description: "Current per-vault sequence watermark."}
    },
    required: [:change_seq]
  })
end

defmodule EngramWeb.Schemas.VaultTreeRow do
  @moduledoc "A folder, note or attachment row of a bounded tree read (`Engram.VaultTree`)."
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "VaultTreeRow",
    type: :object,
    properties: %{
      id: %Schema{type: :string, format: :uuid},
      parent_id: %Schema{
        type: :string,
        format: :uuid,
        nullable: true,
        description: "The folder it sits in; null at the top level."
      },
      name: %Schema{type: :string},
      path: %Schema{
        type: :string,
        description: "Instead of `name`: the full path of a file not placed by its folder yet."
      },
      implied: %Schema{
        type: :boolean,
        description: "True on a folder nobody made by hand: hide it while nothing is in it."
      },
      deleted: %Schema{type: :boolean, description: "True on a deletion, which has only an id."},
      created_at: %Schema{type: :string, format: :"date-time", description: "Notes."},
      updated_at: %Schema{
        type: :string,
        format: :"date-time",
        description: "Notes and attachments."
      },
      mime_type: %Schema{type: :string, nullable: true, description: "Attachments."},
      size_bytes: %Schema{type: :integer, nullable: true, description: "Attachments."},
      mtime: %Schema{
        type: :number,
        format: :float,
        nullable: true,
        description: "Attachments: client mtime (epoch seconds)."
      }
    },
    required: [:id]
  })
end

defmodule EngramWeb.Schemas.VaultTreePage do
  @moduledoc "One bounded read of the vault tree (`Engram.VaultTree`)."
  alias EngramWeb.Schemas.VaultTreeRow
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "VaultTreePage",
    type: :object,
    properties: %{
      version: %Schema{type: :integer, description: "Payload shape; a change means walk again."},
      head: %Schema{
        type: :integer,
        description:
          "The vault's sequence number. Ask for changes since the first `head` you were given."
      },
      next: %Schema{type: :string, nullable: true, description: "Cursor; null on the last page."},
      reset: %Schema{type: :boolean, description: "Drop the kept rows and walk again."},
      skipped: %Schema{type: :integer, description: "Rows left out: they did not decrypt."},
      folders: %Schema{type: :array, items: VaultTreeRow},
      notes: %Schema{type: :array, items: VaultTreeRow},
      attachments: %Schema{type: :array, items: VaultTreeRow}
    },
    required: [:version, :head, :next, :skipped, :folders, :notes, :attachments]
  })
end
