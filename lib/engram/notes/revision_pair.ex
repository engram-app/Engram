defmodule Engram.Notes.RevisionPair do
  @moduledoc """
  Two linked versions in a note's history: the text a maintenance write
  replaced, and the text it chose, whose `restored_from_id` names the first. The
  pair is kept before the write, so the write can be undone. One owner of how it
  is kept, read, compared and undone, for `Engram.Notes.CanvasHeal`,
  `Engram.Notes.CanvasUndo` and `Engram.Notes.BodyRepair`.

  The chosen version's `actor` names the writer, and is what finds the pair. All
  but `undo/4` and `gated/1` run inside the user's tenant.
  """
  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Crypto.{RotationGate, RotationInProgressError}
  alias Engram.Notes.{LineEndings, Note, Revision, Revisions}
  alias Engram.Repo

  @type texts :: {replaced :: String.t(), chosen :: String.t()}

  @doc "Keeps both texts, each with the attrs of its version, and returns the chosen one's id."
  @spec keep(Note.t(), User.t(), {String.t(), map()}, {String.t(), map()}) ::
          {:ok, Ecto.UUID.t()} | :error
  def keep(note, user, {replaced, replaced_attrs}, {chosen, chosen_attrs}) do
    with {:ok, id} <- Revisions.keep_text(note, user, replaced, replaced_attrs),
         do: Revisions.keep_text(note, user, chosen, Map.put(chosen_attrs, :restored_from_id, id))
  end

  @doc "The chosen version of the note's newest pair by `actor`."
  @spec newest(Ecto.UUID.t(), String.t()) :: Revision.t() | nil
  def newest(note_id, actor) do
    Repo.one(
      from(r in Revision,
        where: r.note_id == ^note_id and r.actor == ^actor,
        order_by: [desc: r.id],
        limit: 1
      )
    )
  end

  @doc "Both texts of the pair `chosen` ends, checked against their hashes."
  @spec read(Revision.t() | nil, User.t()) ::
          {:ok, texts()} | {:copy, :copy_missing | :copy_unreadable}
  def read(nil, _user), do: {:copy, :copy_missing}

  def read(%Revision{} = chosen, user) do
    case chosen.restored_from_id && Repo.get(Revision, chosen.restored_from_id) do
      %Revision{note_id: id} = replaced when id == chosen.note_id ->
        with {:ok, old} <- Revisions.read_text(replaced, user),
             {:ok, new} <- Revisions.read_text(chosen, user) do
          {:ok, {old, new}}
        else
          _ -> {:copy, :copy_unreadable}
        end

      %Revision{} ->
        {:copy, :copy_unreadable}

      nil ->
        {:copy, :copy_missing}
    end
  end

  @doc """
  Whether two texts are the same note. A canvas: the same data, whole document
  (cards, edges, their order and unknown keys), since the codec renders it.
  Markdown: equal but for CR, which a save drops (`LineEndings`).
  """
  @spec same?(:text | :canvas, String.t() | nil, String.t() | nil) :: boolean()
  def same?(:text, a, b) when is_binary(a) and is_binary(b),
    do: LineEndings.to_lf(a) == LineEndings.to_lf(b)

  # A text that could not be read is no text, not an empty one.
  def same?(:text, _, _), do: false

  def same?(:canvas, a, b) do
    case {Engram.Json.decode(a || ""), Engram.Json.decode(b || "")} do
      {{:ok, x}, {:ok, y}} -> x == y
      _ -> a == b
    end
  end

  @doc """
  Puts the replaced text back with `write`, only while the note (`current`)
  still holds the chosen one: an edit since then wins. `restorable?` says
  whether a save can hold a text whole.
  """
  @spec undo(:text | :canvas, String.t() | nil, texts(),
          restorable?: (String.t() -> boolean()),
          write: (String.t() -> atom())
        ) :: atom()
  def undo(kind, current, {replaced, chosen}, restorable?: restorable?, write: write) do
    cond do
      same?(kind, current, replaced) -> :same_as_before
      not same?(kind, current, chosen) -> :changed_since
      not restorable?.(replaced) -> :not_restorable
      true -> write.(replaced)
    end
  end

  @doc "`fun`, refused as every other write while the user's key is being rotated."
  @spec gated((-> result)) :: result | :rotation_locked when result: term()
  def gated(fun) do
    RotationGate.gated(fun)
  rescue
    RotationInProgressError -> :rotation_locked
  end
end
