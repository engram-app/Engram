defmodule Engram.Notes.FolderCopy do
  @moduledoc """
  The per-note copy of a note's folder (`notes.folder_ciphertext` and
  `folder_nonce`), and the ONE decision whether a note write stores it
  (Engram#3052). A note's folder is the `folders` row its `folder_ref_id`
  names, or its path's on a tombstone; no reader needs the copy
  (Engram#3073). `Engram.Notes`' two location builders are the callers, so
  every create, move, rename, delete and restore goes through here.

  ## Switch

  `:folder_copy_write_stop` (a reviewed flag in prod and staging, a DB row on
  self-host), default false.

  On, a write that stores a note's location stores NULL in both columns, which
  also clears a copy the move made stale. A write that keeps the location (an
  edit) leaves the columns alone, so an old copy goes at the note's next move
  and nothing is blanked in bulk. Off, a note saved without a copy gets one
  again at its next save (`settled?/1`).

  ## What keeps its envelope

  Folder markers: theirs is the folder's own name, not a copy
  (`Engram.Notes`' marker writers). Writers that carry a stored envelope
  rather than a new folder (DEK rotation, `AadRebind`) re-seal the one the row
  holds and skip a row with none.

  A live note with no copy always has a `folder_ref_id`
  (`notes_live_folder_ref_check`), so the drift readers, which place a note
  with no reference by its copy, never meet one.
  """

  alias Engram.Crypto.Envelope
  alias Engram.ServiceConfig

  @doc "Whether note writes leave the folder copy out (see the moduledoc)."
  @spec stop?() :: boolean()
  def stop?, do: ServiceConfig.get(:folder_copy_write_stop, false) == true

  @doc """
  The `folder_*` columns of a note stored in `folder`, sealed with `aad`.
  `folder_hmac` is always NULL: a note carries no folder hash (release Q2),
  only a marker does.
  """
  @spec columns(String.t(), <<_::256>>, binary()) :: keyword()
  def columns(folder, dek, aad) do
    {ct, nonce} = if stop?(), do: {nil, nil}, else: Envelope.encrypt(folder, dek, aad)
    [folder_ciphertext: ct, folder_nonce: nonce, folder_hmac: nil]
  end

  @doc "Whether `note`'s stored copy may stay as it is: it holds one, or none is wanted."
  @spec settled?(map()) :: boolean()
  def settled?(note), do: is_binary(note.folder_ciphertext) or stop?()
end
