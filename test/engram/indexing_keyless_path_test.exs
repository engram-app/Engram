defmodule Engram.IndexingKeylessPathTest do
  @moduledoc """
  T2d (Engram#3047): the chunker picks data-file and canvas chunking by the
  path's extension (`Markdown.parse/3`, `metric_kind/2`). A note blanked by
  `NotePathBlank` reaches the index with no stored path, so every index
  entry point derives it (`Indexing.with_path/2`): the same chunks as
  before blanking, never a nil-path crash (Engram#3021) nor a `.canvas` or
  `.base` note chunked as markdown (a paid re-embed).
  """
  use Engram.DataCase, async: false

  import Ecto.Query
  import Mox

  alias Engram.Crypto
  alias Engram.Indexing
  alias Engram.KeylessNotes
  alias Engram.Notes
  alias Engram.Notes.Note
  alias Engram.ServiceConfig

  setup :verify_on_exit!

  @old_key :binary.copy(<<1>>, 32)
  @new_key :binary.copy(<<2>>, 32)

  @canvas Jason.encode!(%{
            "nodes" => [
              %{"id" => "a", "type" => "text", "text" => "Launch plan card", "x" => 0, "y" => 0},
              %{"id" => "b", "type" => "text", "text" => "Risk register card", "x" => 9, "y" => 9}
            ],
            "edges" => []
          })

  @base "views:\n  - type: table\n    name: Projects\nfilters:\n  and:\n    - status == \"open\"\n"

  setup do
    bypass = Bypass.open()
    ServiceConfig.put_override(:qdrant_url, "http://localhost:#{bypass.port}")

    Bypass.stub(bypass, :any, :any, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"result": {"points": []}}))
    end)

    test_pid = self()

    stub(Engram.MockEmbedder, :embed_texts, fn texts ->
      send(test_pid, {:embedded, texts})
      {:ok, Enum.map(texts, fn _ -> [0.1, 0.2, 0.3] end)}
    end)

    {:ok, user} = Crypto.ensure_user_dek(insert(:user))
    vault = insert(:vault, user: user)
    :ok = KeylessNotes.install_shape!()
    %{user: user, vault: vault}
  end

  # The keyed note, decrypted, and the same note after its row was blanked
  # (release N's shape), as a reader sees it before `Location` fills the
  # path: the stored path columns and the path are gone.
  defp keyed_and_blanked(ctx, path, content) do
    {:ok, note} =
      Notes.upsert_note(ctx.user, ctx.vault, %{"path" => path, "content" => content},
        actor: "api"
      )

    {:ok, keyed} = Crypto.maybe_decrypt_note_fields(note, ctx.user)
    assert keyed.path == path

    :ok = KeylessNotes.keyless!(note.id)

    row =
      Repo.one!(
        from(n in Note,
          where: n.id == ^note.id,
          select: map(n, [:path_ciphertext, :path_nonce, :path_hmac, :name_stamp])
        ),
        skip_tenant_check: true
      )

    assert row.path_hmac == nil
    {keyed, %{struct(keyed, row) | path: nil, folder: nil}}
  end

  defp drain_embedded do
    receive do
      {:embedded, texts} -> texts ++ drain_embedded()
    after
      0 -> []
    end
  end

  defp strip_dense(prepared),
    do:
      Enum.map(
        prepared.qdrant_points,
        &update_in(&1, [:vector], fn v -> Map.delete(v, "dense") end)
      )

  defp kinds(prepared), do: {prepared.chunk_rows, prepared.point_kinds}

  for {label, path, content, kind} <- [
        {"canvas", "Boards/plan.canvas", @canvas, "canvas"},
        {"base", "Data/projects.base", @base, "base"}
      ] do
    @path path
    @content content
    @kind kind

    test "a blanked #{label} note indexes to the same chunks as before blanking", ctx do
      {keyed, blanked} = keyed_and_blanked(ctx, @path, @content)

      # prepare_index (Markdown.parse at the pass, legacy twins, metric_kind)
      assert {:ok, before} = Indexing.prepare_index(keyed, ctx.vault, ctx.user)
      sent_before = drain_embedded()
      assert {:ok, after_blank} = Indexing.prepare_index(blanked, ctx.vault, ctx.user)
      sent_after = drain_embedded()
      assert kinds(after_blank) == kinds(before)
      # Same points and keyword vectors. The dense bytes are not compared:
      # the second pass may take the first one's vector from the vector
      # cache; what decides the paid embed is the text sent, compared here.
      assert strip_dense(after_blank) == strip_dense(before)
      # No text the keyed pass did not send (a vector reused from it sends
      # nothing at all): no re-embed.
      assert sent_after -- sent_before == []
      # metric_kind read the extension, not markdown's "prose".
      assert [{@kind, _} | _] = after_blank.point_kinds

      # rebuild_estimate
      assert Indexing.rebuild_estimate(blanked, ctx.user) ==
               Indexing.rebuild_estimate(keyed, ctx.user)

      # keyword_docs
      assert Indexing.keyword_docs(blanked, ctx.user, []) ==
               Indexing.keyword_docs(keyed, ctx.user, [])

      # resparse_note
      assert Indexing.resparse_note(blanked, ctx.user) ==
               Indexing.resparse_note(keyed, ctx.user)

      # rekey_fingerprints: the caller derives first (`with_keyless_path/3`);
      # a note with no path at all is refused, never chunked as markdown.
      derived = Notes.Location.with_keyless_path(ctx.user, blanked)
      assert derived.path == @path

      assert Indexing.rekey_fingerprints(derived, @old_key, @new_key) ==
               Indexing.rekey_fingerprints(keyed, @old_key, @new_key)

      assert_raise ArgumentError, ~r/no_derivable_path/, fn ->
        Indexing.rekey_fingerprints(blanked, @old_key, @new_key)
      end
    end
  end

  test "an empty path is derived, not chunked as markdown", ctx do
    {keyed, blanked} = keyed_and_blanked(ctx, "Boards/plan.canvas", @canvas)
    assert {:ok, before} = Indexing.prepare_index(keyed, ctx.vault, ctx.user)
    assert {:ok, got} = Indexing.prepare_index(%{blanked | path: ""}, ctx.vault, ctx.user)
    assert kinds(got) == kinds(before)
  end

  test "a note whose path cannot be derived is refused, not crashed", ctx do
    {_keyed, blanked} = keyed_and_blanked(ctx, "Boards/plan.canvas", @canvas)
    orphan = %{blanked | folder_ref_id: nil}

    assert {:error, :no_derivable_path} = Indexing.prepare_index(orphan, ctx.vault, ctx.user)
    assert {:error, :no_derivable_path} = Indexing.rebuild_estimate(orphan, ctx.user)
    assert {:error, :no_derivable_path} = Indexing.keyword_docs(orphan, ctx.user, [])
    assert {:error, :no_derivable_path} = Indexing.resparse_note(orphan, ctx.user)
  end
end
