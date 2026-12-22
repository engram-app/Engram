defmodule Engram.FactoryRepo do
  @moduledoc """
  The repo `Engram.Factory` inserts through: `Engram.Repo.insert!/2`, then,
  for a note, its body row as every app writer leaves it
  (`Engram.Notes.NoteBody.put!/2`). Prod never holds a note without one
  (the copy trigger that used to make it is gone), so neither does a test
  unless it deletes the row and says why.

  A note with no `folder_ref_id` is placed at its vault's root row
  (`Engram.Folders.Rows.root_id/1`, made here if missing), as every app
  writer places it: `notes_live_folder_ref_check` refuses a live note
  without one (release Q3), and a tombstone a test restores raw must
  carry one too.
  """

  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Folders.Rows
  alias Engram.Notes.{Note, NoteBody}
  alias Engram.Repo
  alias Engram.Vaults.Vault

  def insert!(struct_or_changeset, opts \\ [])

  def insert!(%Note{kind: "note", folder_ref_id: nil} = note, opts) do
    note = with_vault(note)
    :ok = ensure_roots!([note.vault_id])
    insert!(%{note | folder_ref_id: Rows.root_id(note.vault_id)}, opts)
  end

  def insert!(struct_or_changeset, opts) do
    case Repo.insert!(struct_or_changeset, opts) do
      %Note{kind: "note", id: id} = note ->
        # The body ciphertexts are virtual on `Note` (R8(b2)): put the
        # values the struct carries, as a writer does.
        _ = NoteBody.put!({id, Map.take(note, NoteBody.body_fields())})
        note

      other ->
        other
    end
  end

  # A built vault is inserted first (its user with it), so the root row has
  # a vault to name. The factory builds the note's user and its vault's user
  # as one struct: hand the note the inserted one, or it is inserted twice.
  defp with_vault(%Note{vault: %Vault{__meta__: %{state: :built}} = vault} = note) do
    vault = Repo.insert!(vault)
    user = if same_user?(note.user, vault.user), do: vault.user, else: note.user
    %{note | vault: vault, vault_id: vault.id, user: user}
  end

  # A loaded vault: Ecto would copy its id at insert; the root needs it now.
  defp with_vault(%Note{vault: %Vault{id: id}, vault_id: nil} = note), do: %{note | vault_id: id}
  defp with_vault(note), do: note

  defp same_user?(%{id: id}, %{id: id}), do: id != nil
  defp same_user?(_, _), do: false

  @doc """
  The root row of each vault (kept where one exists): the app's
  (`Rows.ensure_root/2`) for a user with a DEK, so a test mixing factory
  notes and app writes reads a real root name; else a placeholder one
  (factory users have no DEK), all of those in one statement.
  """
  def ensure_roots!(vault_ids) do
    owners =
      Repo.all(
        from(u in User,
          join: v in Vault,
          on: v.user_id == u.id,
          where: v.id in ^vault_ids,
          select: {v.id, u}
        ),
        skip_tenant_check: true
      )

    {keyed, bare} = Enum.split_with(owners, fn {_, user} -> user.encrypted_dek end)

    for {vault_id, user} <- keyed,
        do: {:ok, _} = Repo.with_tenant!(user.id, fn -> Rows.ensure_root(user, vault_id) end)

    if bare != [],
      do: Engram.FolderRows.insert_placeholder_roots!(Enum.map(bare, &elem(&1, 0)))

    :ok
  end
end
