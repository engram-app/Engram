defmodule EngramWeb.Schemas.NoteResponse do
  @moduledoc false
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "NoteResponse",
    type: :object,
    properties: %{note: EngramWeb.Schemas.Note},
    required: [:note]
  })
end

defmodule EngramWeb.Schemas.UpsertNoteRequest do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "UpsertNoteRequest",
    type: :object,
    properties: %{
      id: %Schema{
        type: :string,
        nullable: true,
        description:
          "The note this save is for. With `base_hash`, the write returns 409 with the " <>
            "note that is at `path` when that is another note, and changes nothing. " <>
            "A new note takes this id when it is a free UUID."
      },
      path: %Schema{type: :string},
      content: %Schema{type: :string},
      mtime: %Schema{type: :number, format: :float},
      ctime: %Schema{
        type: :number,
        format: :float,
        nullable: true,
        description:
          "Client file creation time (epoch seconds). Optional; omitted by older plugins."
      },
      version: %Schema{type: :integer, nullable: true},
      base_hash: %Schema{
        type: :string,
        nullable: true,
        description:
          "Compare-and-swap guard: the content_hash you last read for this note. " <>
            "If the note changed since, the write returns 409 instead of merging. " <>
            "Required with an API key to replace an existing note (409 without it)."
      },
      title: %Schema{type: :string, nullable: true},
      folder: %Schema{type: :string, nullable: true},
      tags: %Schema{type: :array, items: %Schema{type: :string}}
    },
    required: [:path, :mtime],
    example: %{
      "path" => "Projects/Engram.md",
      "content" => "# Engram\n\nAn AI-powered personal knowledge base.\n",
      "mtime" => 1_718_900_000.0,
      "tags" => ["project", "ai"]
    }
  })
end

defmodule EngramWeb.Schemas.RenameRequest do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "RenameRequest",
    type: :object,
    properties: %{old_path: %Schema{type: :string}, new_path: %Schema{type: :string}},
    required: [:old_path, :new_path],
    example: %{
      "old_path" => "Projects/Engram.md",
      "new_path" => "Archive/Engram.md"
    }
  })
end

defmodule EngramWeb.Schemas.RenameNoteResponse do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "RenameNoteResponse",
    type: :object,
    properties: %{
      renamed: %Schema{type: :boolean},
      old_path: %Schema{type: :string},
      new_path: %Schema{type: :string},
      note: EngramWeb.Schemas.Note
    }
  })
end

defmodule EngramWeb.Schemas.AppendRequest do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AppendRequest",
    type: :object,
    properties: %{path: %Schema{type: :string}, text: %Schema{type: :string}},
    required: [:path, :text],
    example: %{
      "path" => "Daily/2026-06-20.md",
      "text" => "\n- [ ] Ship the API docs coverage gate\n"
    }
  })
end

defmodule EngramWeb.Schemas.AppendResponse do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "AppendResponse",
    type: :object,
    properties: %{
      created: %Schema{type: :boolean},
      path: %Schema{type: :string},
      note: EngramWeb.Schemas.Note
    }
  })
end

defmodule EngramWeb.Schemas.BatchIdsRequest do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "BatchIdsRequest",
    type: :object,
    properties: %{ids: %Schema{type: :array, items: %Schema{type: :string, format: :uuid}}},
    required: [:ids],
    example: %{
      "ids" => [
        "9f1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5d",
        "1a2b3c4d-5e6f-7a8b-9c0d-1e2f3a4b5c6d"
      ]
    }
  })
end

defmodule EngramWeb.Schemas.BatchMoveNotesRequest do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "BatchMoveNotesRequest",
    type: :object,
    properties: %{
      ids: %Schema{type: :array, items: %Schema{type: :string, format: :uuid}},
      target_folder_id: %Schema{type: :string, description: "Folder UUID or \"root\"."},
      target_folder: %Schema{
        type: :string,
        description:
          "Destination folder path (alternative to target_folder_id; \"\" = vault root). " <>
            "Use this to move into a derived folder that has no marker."
      }
    },
    required: [:ids],
    example: %{
      "ids" => [
        "9f1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5d",
        "1a2b3c4d-5e6f-7a8b-9c0d-1e2f3a4b5c6d"
      ],
      "target_folder_id" => "7c8d9e0f-1a2b-3c4d-5e6f-7a8b9c0d1e2f"
    }
  })
end

defmodule EngramWeb.Schemas.SetCtimesRequest do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "SetCtimesRequest",
    type: :object,
    properties: %{
      entries: %Schema{
        type: :array,
        maxItems: 500,
        items: %Schema{
          type: :object,
          properties: %{
            path: %Schema{type: :string},
            ctime: %Schema{type: :number, format: :float, description: "Epoch seconds"}
          },
          required: [:path, :ctime]
        }
      }
    },
    required: [:entries],
    example: %{
      "entries" => [
        %{"path" => "Projects/plan.md", "ctime" => 1_729_400_000.0},
        %{"path" => "Inbox/idea.md", "ctime" => 1_729_486_400.5}
      ]
    }
  })
end

defmodule EngramWeb.Schemas.UpdatedCount do
  @moduledoc false
  alias OpenApiSpex.Schema
  require OpenApiSpex

  OpenApiSpex.schema(%{
    title: "UpdatedCount",
    type: :object,
    properties: %{updated: %Schema{type: :integer, example: 3}},
    required: [:updated]
  })
end
