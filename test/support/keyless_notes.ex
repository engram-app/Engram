defmodule Engram.KeylessNotes do
  @moduledoc """
  Release N's live note shape in a test, as N's `keyless_kw` writes it: no
  stored path (`path_ciphertext`, `path_nonce`, `path_hmac` NULL) and no link
  resolution keys (`path_ci_hmac`, `path_length`, `link_keys_stamp` NULL;
  `basename_hmac` kept), the name stamp anchored on the name's own nonce. Release M is N's rollback target, so it must read, find, delete,
  index and rotate such a note.

  `install_shape!/0` puts prod's shape CHECK (release L's
  `notes_kind_shape_v5_check`, `Engram.Release.NotesPathExpand.shape_v5/0`)
  in place of v4 inside the test's sandbox transaction: a keyless note is
  allowed only while live. Call it in `setup`.
  """
  alias Engram.Crypto.NameKeys
  alias Engram.Repo

  @spec install_shape!() :: :ok
  def install_shape! do
    Repo.query!("ALTER TABLE notes DROP CONSTRAINT IF EXISTS notes_kind_shape_v4_check")
    Repo.query!("ALTER TABLE notes DROP CONSTRAINT IF EXISTS notes_kind_shape_v5_check")
    Repo.query!(Engram.Release.NotesPathExpand.shape_v5())
    :ok
  end

  @spec keyless!(Ecto.UUID.t()) :: :ok
  def keyless!(id) do
    Repo.query!(
      "UPDATE notes SET path_hmac = NULL, path_ciphertext = NULL, path_nonce = NULL, " <>
        "path_ci_hmac = NULL, path_length = NULL, link_keys_stamp = NULL, " <>
        "name_stamp = name_nonce || $2 WHERE id = $1",
      [Ecto.UUID.dump!(id), NameKeys.version()]
    )

    :ok
  end
end
