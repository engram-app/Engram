defmodule Engram.Notes.CanvasHeal do
  @moduledoc """
  Heals `.canvas` rooms the pre-codec REST/MCP/web write path left in the
  wrong shape (F4, docs/context/rest-canvas-empty-on-device.md), with no
  operator step. Two doors, one kill switch:

    * on room bind (`Engram.Notes.CrdtPersistence.bind/3`), for a room a
      device opens;
    * the `Engram.DataMigrations.CanvasShape` sweep, for every other row.

  Kinds (the `kind` tag of `[:engram, :notes, :canvas_healed]`):

    * `text_seeded`: JSON in the `content` Y.Text. `CanvasCodec.heal_text_seeded/1`
      adds every missing node/edge to the maps and clears the text, never
      deleting or overwriting an element (so a device's edit on the board it
      saw as empty unions with the server JSON).
    * `reprojected` (sweep only): a plugin canvas whose `notes.content` was
      never projected (the structural checkpoint left it ""). The checkpoint
      writes the projection; the doc is not changed.

  Before a `text_seeded` heal changes a room, the note's current body (the
  REST-written JSON the Y.Text holds) is snapshotted into version history
  through `Revisions.record_write/4`, the path every content write takes,
  so a bad heal is reversible from history.

  Kill switch: the `canvas_shape_heal` service override, DEFAULT OFF (prod
  needs the owner's yes). Off, bind leaves a bad-shape room exactly as it was
  and the sweep runs no pass. The write and read fixes are not gated.
  """

  alias Engram.Accounts.User
  alias Engram.Crypto
  alias Engram.Notes.{CanvasCodec, CrdtBridge, Note, NoteBody, Revisions}
  alias Engram.Workers.CheckpointNote

  @event [:engram, :notes, :canvas_healed]
  @actor "canvas_heal"

  @doc "Kill switch, shared with the sweep: `Engram.DataMigrations.CanvasShape.enabled?/0`."
  @spec enabled?() :: boolean()
  def enabled?, do: Engram.DataMigrations.CanvasShape.enabled?()

  @doc """
  The bind-time heal of a canvas room's `doc` (snapshot + tail, already
  loaded). Runs inside bind's tenant transaction. The heal is a doc
  transaction the room appends and broadcasts like any update.
  """
  @spec heal_bound(User.t(), Ecto.UUID.t(), Yex.Doc.t()) :: :healed | :noop
  def heal_bound(user, note_id, doc) do
    if enabled?() and CrdtBridge.body_of(doc) != "",
      do: heal_text(user, note_id, doc, "bind"),
      else: :noop
  end

  @doc """
  The sweep's heal of one note: `:fixed`, `:ok` (nothing to do) or `:left`
  (unreadable, try again later). Call outside any transaction: it rebuilds
  the doc and checkpoints it like `Engram.Workers.CheckpointNote`.
  """
  @spec heal_swept(User.t(), Ecto.UUID.t(), Ecto.UUID.t()) :: :fixed | :ok | :left
  def heal_swept(user, vault_id, note_id) do
    with {:ok, %Note{} = note} <- read_canvas(user, note_id),
         {:ok, token} <- CheckpointNote.rebuild_detached(user.id, vault_id, note_id) do
      sweep(user, note, token)
    else
      :not_canvas -> :ok
      :skip -> :ok
      {:error, _} -> :left
    end
  end

  defp sweep(user, note, %{doc: doc} = token) do
    cond do
      CrdtBridge.body_of(doc) != "" ->
        case Engram.Repo.with_tenant(user.id, fn -> heal_text(user, note.id, doc, "sweep") end) do
          {:ok, :healed} ->
            :ok = CheckpointNote.finalize(token)
            :fixed

          {:ok, :noop} ->
            :ok

          {:error, _} ->
            :left
        end

      note.content in [nil, ""] and not CanvasCodec.empty?(doc) ->
        :ok = CheckpointNote.finalize(token)
        emit("reprojected", "sweep")
        :fixed

      true ->
        :ok
    end
  end

  # The note, decrypted, when it is a canvas. The body is decrypted for
  # canvases only: every other row of the walk pays the path alone.
  defp read_canvas(user, note_id) do
    {:ok, read} =
      Engram.Repo.with_tenant(user.id, fn ->
        with %Note{} = raw <- NoteBody.get(note_id),
             {:ok, meta} <- Crypto.maybe_decrypt_note_meta(raw, user),
             %Note{path: path} = meta <- Engram.Notes.Location.with_path(user, meta),
             true <- CrdtBridge.shape(path) == :canvas || :not_canvas do
          Crypto.maybe_decrypt_note_body(meta, user)
        else
          nil -> :not_canvas
          other -> other
        end
      end)

    read
  end

  # Inside the caller's tenant transaction: snapshot, then heal.
  defp heal_text(user, note_id, doc, source) do
    case CanvasCodec.parse(CrdtBridge.body_of(doc)) do
      {:ok, _} ->
        _ = snapshot(user, note_id)
        :healed = CanvasCodec.heal_text_seeded(doc)
        emit("text_seeded", source)
        :healed

      # Not a canvas: those bytes are all the room has. Leave them.
      :error ->
        :noop
    end
  end

  # The pre-heal body into version history, whatever the tier's history
  # setting: this copy is the undo of a heal, not a user feature.
  defp snapshot(_user, note_id) do
    case NoteBody.get(note_id) do
      %Note{} = raw -> Revisions.record_write(raw, @actor, true)
      nil -> :skipped
    end
  end

  defp emit(kind, source),
    do: :telemetry.execute(@event, %{count: 1}, %{kind: kind, source: source})
end
