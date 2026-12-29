defmodule Engram.LinkRenameHelpers do
  @moduledoc """
  Steps for tests that rename a note and read what its links became, end to
  end: the extraction job stores the links, a real rename enqueues the rewrite,
  and a device edits its own copy of the linking note offline.
  """
  use Oban.Testing, repo: Engram.Repo

  import Ecto.Query, only: [from: 2]
  import ExUnit.Assertions

  alias Engram.{Fixtures, Notes, Repo, Vaults}
  alias Engram.Notes.{CrdtBridge, CrdtPersistence}
  alias Engram.Workers.{ExtractNoteLinks, RewriteNoteLinks}

  # A device's client id at its hardest: one above the highest id the rewrite
  # may draw (`CrdtBridge.yielding_doc/0`), so a rewrite that drew from the full
  # range would beat it nearly every time.
  @device_id 0x10_0001

  def tenant! do
    {:ok, user} = Fixtures.user_with_dek_fixture()
    {:ok, vault, _} = Vaults.register_vault(user, "Links", Ecto.UUID.generate())
    %{user: user, vault: vault}
  end

  def write!(%{user: user, vault: vault}, path, content) do
    {:ok, note} =
      Notes.upsert_note(user, vault, %{"path" => path, "content" => content}, actor: "api")

    note
  end

  def extract!(%{user: user}, note),
    do: assert(:ok = perform_job(ExtractNoteLinks, %{note_id: note.id, user_id: user.id}))

  # Every rewrite the rename enqueued, its sweep and repairs included. The rows
  # stay, completed as Oban leaves them: the repair finds a rename by its row.
  def settle! do
    case all_enqueued(worker: RewriteNoteLinks) do
      [] ->
        :ok

      jobs ->
        for job <- jobs do
          assert :ok = perform_job(RewriteNoteLinks, job.args)
          complete!(job.id)
        end

        settle!()
    end
  end

  defp complete!(job_id) do
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job_id),
      set: [state: "completed", completed_at: DateTime.utc_now()]
    )
  end

  def rename!(%{user: user, vault: vault}, old, new) do
    {:ok, note} = Notes.rename_note(user, vault, old, new, actor: "mcp")
    settle!()
    note
  end

  @doc "The note's text as a reader gets it."
  def text!(%{user: user}, note) do
    {:ok, text} = Notes.authoritative_content(user, Fixtures.raw_note!(note.id))
    text
  end

  def doc!(%{user: user}, note) do
    row = Fixtures.raw_note!(note.id)
    {:ok, state} = Engram.Crypto.decrypt_crdt_state(row, user)
    {:ok, doc} = CrdtBridge.doc_from_state(state)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        CrdtPersistence.replay_tail(doc, user, note.id, row.vault_id)
      end)

    doc
  end

  # A device's own copy of the note as it is now, to edit offline.
  def device_copy(ctx, note) do
    device = Yex.Doc.with_options(%{CrdtBridge.doc_options() | client_id: @device_id})
    :ok = Yex.apply_update(device, Yex.encode_state_as_update!(doc!(ctx, note)))
    device
  end

  # The device comes online: its edits reach the note, and the jobs they queue run.
  def sync!(%{user: user, vault: vault} = ctx, device, note) do
    delta = Yex.encode_state_as_update!(device, Yex.encode_state_vector!(doc!(ctx, note)))
    state = %{user_id: user.id, vault_id: vault.id, note_id: note.id}
    _ = CrdtPersistence.update_v1(state, delta, nil, device)

    # The column defaults to now(), which in the sandbox is when the TEST began,
    # so the edit would read as older than the rename before it.
    Repo.update_all(
      from(l in Engram.Notes.CrdtUpdateLog, where: l.note_id == ^note.id),
      [set: [inserted_at: DateTime.utc_now()]],
      skip_tenant_check: true
    )

    extract!(ctx, note)
    settle!()
  end

  def tail_count(note) do
    Repo.aggregate(
      from(l in Engram.Notes.CrdtUpdateLog, where: l.note_id == ^note.id),
      :count,
      skip_tenant_check: true
    )
  end
end
