defmodule Engram.Folders.MovedFolderStalePathsTest do
  @moduledoc """
  A folder moved without a cascade (`Folders.rename/5` with the write stop
  on, S5/S6) leaves its notes' and attachments' STORED paths old. Every
  reader must show where a row IS (its folder chain), never the stored path
  (Engram#2923).
  """
  use Engram.DataCase, async: false
  use Oban.Testing, repo: Engram.Repo

  alias Engram.{Attachments, Folders, Links, Notes, ServiceConfig, Vaults}
  alias Engram.Workers.RewriteNoteLinks

  setup do
    ServiceConfig.put_override(:folder_ops, true)
    ServiceConfig.put_override(:attachment_name_key_ledger, :done)
    on_exit(fn -> Engram.Cache.clear_local(:note_name) end)

    user = insert(:user)
    insert(:user_limit_override, user: user, key: "vaults_cap", value: %{"v" => -1})
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    {:ok, vault, _} = Vaults.register_vault(user, "Moved", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  defp att!(user, vault, path) do
    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64("bytes of " <> path)
      })

    att
  end

  defp note!(user, vault, path, content \\ "x") do
    attrs = %{"path" => path, "content" => content}
    {:ok, n} = Notes.upsert_note(user, vault, attrs, actor: "api")
    n
  end

  # A folder holding a note moves WITHOUT a cascade (its folder row only);
  # one holding only attachments still cascades (`Folders.notes_leg/5`), so
  # every move here keeps a note in the folder.
  defp anchor!(user, vault, folder), do: note!(user, vault, folder <> "/anchor.md")

  defp embed!(user, vault, note, target) do
    :ok =
      Links.replace_links(user, vault, note.id, [
        %{target: target, alias: nil, anchor: nil, link_type: "embed", position: 0}
      ])
  end

  test "an embed resolves to the attachment's new folder, not the old one", ctx do
    %{user: u, vault: v} = ctx
    att = att!(u, v, "F/img.png")
    new_style = note!(u, v, "a.md")
    old_style = note!(u, v, "b.md")
    anchor!(u, v, "F")
    {:ok, _} = Folders.rename(u, v, "F", "G")

    embed!(u, v, new_style, "G/img.png")
    embed!(u, v, old_style, "F/img.png")

    assert [%{target_attachment_id: id, dangling: false}] = Links.links_for_note(u, new_style.id)
    assert id == att.id
    assert [%{dangling: true}] = Links.links_for_note(u, old_style.id)
  end

  test "backlinks_for_attachment matches the attachment's new path", ctx do
    %{user: u, vault: v} = ctx
    att = att!(u, v, "F/img.png")
    src = note!(u, v, "a.md")
    anchor!(u, v, "F")
    {:ok, _} = Folders.rename(u, v, "F", "G")
    embed!(u, v, src, "G/img.png")

    assert [%{source_note_id: id}] = Links.backlinks_for_attachment(u, v.id, att.id)
    assert id == src.id
  end

  test "a bare embed picks the shortest SHOWN path after a move", ctx do
    %{user: u, vault: v} = ctx
    moved = att!(u, v, "Archive/Old/Deep/readme.png")
    _other = att!(u, v, "Work/readme.png")
    src = note!(u, v, "a.md")
    anchor!(u, v, "Archive/Old/Deep")
    {:ok, _} = Folders.rename(u, v, "Archive/Old/Deep", "A")
    embed!(u, v, src, "readme.png")

    assert [%{target_attachment_id: id}] = Links.links_for_note(u, src.id)
    assert id == moved.id
  end

  test "the move queues a link rewrite for each moved attachment, and it writes the new path",
       ctx do
    %{user: u, vault: v} = ctx
    _att = att!(u, v, "F/img.png")
    src = note!(u, v, "a.md", "![[F/img.png]]")
    embed!(u, v, src, "F/img.png")
    anchor!(u, v, "F")
    {:ok, _} = Folders.rename(u, v, "F", "G")

    jobs = all_enqueued(worker: RewriteNoteLinks)

    assert Enum.any?(jobs, fn job ->
             Enum.any?(job.args["targets"] || [], &(&1["target_kind"] == "attachment"))
           end)

    for job <- jobs, do: perform_job(RewriteNoteLinks, job.args)

    {:ok, note} = Notes.get_note(u, v, "a.md")
    assert note.content =~ "G/img.png"
    refute note.content =~ "F/img.png"
  end

  # Prod's app role enforces RLS on `folders`; the suite's superuser does
  # not. The moved folder's id is read inside the move's transaction, which
  # sets no tenant, so unscoped it reads no row and the chain carries a nil
  # folder id: its old paths cannot be recovered and the embed stays old.
  test "the rewrite chain names the moved folder under the prod role", ctx do
    %{user: u, vault: v} = ctx
    _att = att!(u, v, "F/img.png")
    src = note!(u, v, "a.md", "![[F/img.png]]")
    embed!(u, v, src, "F/img.png")
    anchor!(u, v, "F")

    {:ok, _} = Engram.RlsCase.as_prod_role_committing(fn -> Folders.rename(u, v, "F", "G") end)

    jobs = all_enqueued(worker: RewriteNoteLinks)

    att_jobs =
      Enum.filter(jobs, fn job ->
        Enum.any?(job.args["targets"] || [], &(&1["target_kind"] == "attachment"))
      end)

    assert [_ | _] = att_jobs
    for job <- att_jobs, do: assert(is_binary(job.args["folder_move"]["folder_id"]))

    for job <- jobs, do: perform_job(RewriteNoteLinks, job.args)

    {:ok, note} = Notes.get_note(u, v, "a.md")
    assert note.content =~ "G/img.png"
    refute note.content =~ "F/img.png"
  end

  test "embeds follow a second move of an already moved folder", ctx do
    %{user: u, vault: v} = ctx
    _att = att!(u, v, "F/img.png")
    src = note!(u, v, "a.md", "![[F/img.png]]")
    embed!(u, v, src, "F/img.png")
    anchor!(u, v, "F")

    {:ok, _} = Folders.rename(u, v, "F", "G")
    for job <- all_enqueued(worker: RewriteNoteLinks), do: perform_job(RewriteNoteLinks, job.args)
    Repo.delete_all(Oban.Job)

    {:ok, _} = Folders.rename(u, v, "G", "H")
    for job <- all_enqueued(worker: RewriteNoteLinks), do: perform_job(RewriteNoteLinks, job.args)

    {:ok, note} = Notes.get_note(u, v, "a.md")
    assert note.content =~ "H/img.png"
    refute note.content =~ "G/img.png"
  end

  test "an edit under a moved folder answers at the new path", ctx do
    %{user: u, vault: v} = ctx
    note!(u, v, "F/n.md", "one")
    {:ok, _} = Folders.rename(u, v, "F", "G")
    assert Notes.list_folders_implied_by_notes(u, v) == {:ok, ["G"]}
    {:ok, got} = Notes.get_note(u, v, "G/n.md")

    assert {:ok, written} =
             Notes.upsert_note(u, v, %{"path" => "G/n.md", "content" => "two"},
               actor: "api",
               base_hash: got.content_hash
             )

    assert {written.path, written.folder} == {"G/n.md", "G"}
  end

  test "a version conflict hands back the note at its new folder", ctx do
    %{user: u, vault: v} = ctx
    note!(u, v, "F/n.md", "one")
    {:ok, _} = Folders.rename(u, v, "F", "G")

    assert {:error, :version_conflict, served} =
             Notes.upsert_note(u, v, %{"path" => "G/n.md", "content" => "two"},
               actor: "api",
               base_hash: String.duplicate("0", 64)
             )

    assert served.path == "G/n.md"
    assert served.folder == "G"
  end
end
