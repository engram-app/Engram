defmodule Engram.IndexingEmbedInputsPinnedTest do
  @moduledoc """
  Pins every byte an indexing pass hands the embedder (chunk text plus the
  dense prefix) and the chunk text search re-derives (`display_chunks/4`),
  for a fixed set of notes. A change that moves any of them re-embeds every
  note, so it must ride the one planned re-embed (label `embed-bundle`).

  The digest was recorded on main before SQL phase 2 T3c (Engram#3051); that
  change and any later one that is not an embed-bundle change must leave it
  as is. Only the digest is asserted, so no note text reaches the log.
  """
  use Engram.DataCase, async: false

  import Engram.IndexingTestHelpers
  import Mox

  alias Engram.Indexing
  alias Engram.Notes

  setup :set_mox_global
  setup :verify_on_exit!

  @pad String.duplicate("filler words here ", 30)

  @notes [
    {"Plain.md", "Short plain note."},
    {"Health/Iron.md",
     "---\ntags: [health, labs]\naliases: [Ferritin]\n---\n# Iron\n\nFerritin levels are low.\n"},
    {"Projects/Sections.md",
     "## Alpha\n\nAlpha #{@pad}\n\n## Beta\n\nBeta #{@pad}\n\n### Beta child\n\nChild #{@pad}\n"},
    {"Long.md",
     Enum.map_join(1..12, "\n\n", fn i -> "## Part #{i}\n\nPart #{i} #{@pad}#{@pad}" end)}
  ]

  # sha256 over the embed inputs and display chunks of @notes, recorded on
  # main at 07ab4a408 (0.119.0).
  @pinned "2c52e04a748e27da19c7c3db13345a46c591df585e828c7cb42c9d71b63b90a2"

  setup do
    bypass = Bypass.open()
    Engram.ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

    Bypass.stub(bypass, :any, :any, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": true, "status": "ok"}))
    end)

    test_pid = self()

    embed = fn texts ->
      send(test_pid, {:embed, texts})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end

    stub(Engram.MockEmbedder, :embed_texts, embed)
    stub(Engram.MockEmbedder, :embed_texts, fn texts, _opts -> embed.(texts) end)

    {:ok, user} = Engram.Crypto.ensure_user_dek(insert(:user))
    {:ok, vault, _} = Engram.Vaults.register_vault(user, "Pinned", Ecto.UUID.generate())
    clear_vector_cache()
    %{user: user, vault: vault}
  end

  defp drain do
    receive do
      {:embed, texts} -> texts ++ drain()
    after
      0 -> []
    end
  end

  defp inputs(path, content, ctx) do
    {:ok, note} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => path, "content" => content},
        actor: "api"
      )

    _ = drain()

    {:ok, note} =
      note.id
      |> Engram.Fixtures.raw_note!()
      |> Engram.Crypto.maybe_decrypt_note_fields(Repo.reload!(ctx.user, skip_tenant_check: true))

    assert {:ok, count} = Indexing.index_note(note, ctx.vault)

    display =
      content
      |> Indexing.display_chunks(path, count, nil)
      |> Enum.sort()
      |> Enum.map(fn {pos, %{text: text, heading_path: hp}} ->
        [to_string(pos), text, inspect(hp)]
      end)

    embedded = drain()
    # An empty capture would pin nothing.
    assert embedded != [] and display != []

    [path, embedded, display]
  end

  test "chunk text and dense prefix are byte-identical to main", ctx do
    parts = for {path, content} <- @notes, do: inputs(path, content, ctx)

    digest =
      parts
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    assert digest == @pinned
  end
end
