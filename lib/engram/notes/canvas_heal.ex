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
  so a bad heal is reversible from history. No snapshot, no heal.

  Accepted risk: the heal (like `CanvasCodec.project/1`) unions the text's
  JSON into the maps, so a node a device deleted while the JSON still sat in
  the text comes back (see `CanvasCodec`).

  Kill switch: the `canvas_shape_heal` service override, DEFAULT OFF (prod
  needs the owner's yes). Off, bind leaves a bad-shape room exactly as it was
  and the sweep runs no pass. The write and read fixes are not gated.
  """

  alias Engram.Accounts.User
  alias Engram.Crypto

  alias Engram.Notes.{
    CanvasCodec,
    CrdtBridge,
    CrdtCheckpoint,
    CrdtRegistry,
    Note,
    NoteBody,
    Revisions
  }

  alias Engram.Workers.CheckpointNote

  @event [:engram, :notes, :canvas_healed]
  @actor "canvas_heal"

  @doc "Kill switch, shared with the sweep: `Engram.DataMigrations.CanvasShape.enabled?/0`."
  @spec enabled?() :: boolean()
  def enabled?, do: Engram.DataMigrations.CanvasShape.enabled?()

  @doc """
  The bind-time heal of a canvas room's `doc` (snapshot + tail, already
  loaded). Runs inside bind's tenant transaction. The heal is a doc
  transaction the room appends and broadcasts like any update. `:noop` when
  the switch is off, there is nothing to heal, or the history snapshot
  failed (no snapshot, no heal: the room binds as it was).
  """
  @spec heal_bound(User.t(), Ecto.UUID.t(), Yex.Doc.t()) :: :healed | :noop
  def heal_bound(_user, note_id, doc) do
    with true <- enabled?() and CrdtBridge.body_of(doc) != "",
         :healed <- heal_text(note_id, doc) do
      emit("text_seeded", "bind")
      :healed
    else
      _ -> :noop
    end
  end

  @doc """
  The sweep's heal of one note: `:fixed` (a checkpoint wrote it), `:ok`
  (nothing to do) or `:left` (try again on a later pass: a live room, which
  heals the note on its own bind, an unreadable row, a failed snapshot, or a
  checkpoint that lost its fence). Call outside any transaction: it rebuilds
  the doc and checkpoints it like `Engram.Workers.CheckpointNote`.
  """
  @spec heal_swept(User.t(), Ecto.UUID.t(), Ecto.UUID.t()) :: :fixed | :ok | :left
  def heal_swept(user, vault_id, note_id) do
    with nil <- CrdtRegistry.lookup(note_id),
         {:ok, %Note{} = note} <- read_canvas(user, note_id),
         {:ok, token} <- CheckpointNote.rebuild_detached(user.id, vault_id, note_id) do
      sweep(user, note, token)
    else
      :not_canvas -> :ok
      :skip -> :ok
      _live_room_or_error -> :left
    end
  end

  defp sweep(user, note, %{doc: doc} = token) do
    cond do
      CrdtBridge.body_of(doc) != "" ->
        case Engram.Repo.with_tenant(user.id, fn -> heal_text(note.id, doc) end) do
          {:ok, :healed} -> written(token, "text_seeded")
          {:ok, :unparseable} -> :ok
          _snapshot_failed_or_error -> :left
        end

      note.content in [nil, ""] and not CanvasCodec.empty?(doc) ->
        written(token, "reprojected")

      true ->
        :ok
    end
  end

  # Counted only once the checkpoint committed the healed doc.
  defp written(%{user_id: u, vault_id: v, note_id: n, doc: doc, prune_ids: ids} = token, kind) do
    case CrdtCheckpoint.checkpoint_pruning(u, v, n, doc,
           prune_ids: ids,
           generation: Map.get(token, :generation, 0)
         ) do
      {:written, _pruned} ->
        emit(kind, "sweep")
        :fixed

      _stale_or_skipped ->
        :left
    end
  end

  # The note, decrypted, when it is a canvas. The body is decrypted for
  # canvases only: every other row of the walk pays the path alone. The
  # STORED body (`content_ct`), never the B2 derived text: the sweep
  # re-projects a canvas whose stored body is empty, which a read from the
  # state would hide.
  defp read_canvas(user, note_id) do
    {:ok, read} =
      Engram.Repo.with_tenant(user.id, fn ->
        with %Note{} = raw <- NoteBody.get(note_id),
             {:ok, meta} <- Crypto.maybe_decrypt_note_meta(raw, user),
             %Note{path: path} = meta <- Engram.Notes.Location.with_keyless_path(user, meta),
             true <- CrdtBridge.shape(path) == :canvas || :not_canvas do
          Crypto.decrypt_note_body_stored(meta, user)
        else
          nil -> :not_canvas
          other -> other
        end
      end)

    read
  end

  # Inside the caller's tenant transaction: snapshot, then heal, never one
  # without the other.
  defp heal_text(note_id, doc) do
    case CanvasCodec.parse(CrdtBridge.body_of(doc)) do
      {:ok, _} ->
        if snapshot(note_id) == :ok do
          :healed = CanvasCodec.heal_text_seeded(doc)
        else
          :snapshot_failed
        end

      # Not a canvas: those bytes are all the room has. Leave them.
      :error ->
        :unparseable
    end
  end

  # The pre-heal body into version history, whatever the tier's history
  # setting: this copy is the undo of a heal, not a user feature.
  defp snapshot(note_id) do
    case NoteBody.get(note_id) do
      %Note{} = raw -> snapshot_fun().(raw)
      nil -> :error
    end
  end

  # Test seam: compiled in only where `:canvas_heal_test_seams` is set at
  # compile time (config/test.exs), so no runtime config can swap the history
  # write in prod. There, `:canvas_heal_snapshot` stands in for it so a test
  # can prove a failed snapshot blocks the heal.
  if Application.compile_env(:engram, :canvas_heal_test_seams, false) do
    defp snapshot_fun,
      do:
        Application.get_env(:engram, :canvas_heal_snapshot) ||
          (&Revisions.record_write(&1, @actor, true))
  else
    defp snapshot_fun, do: &Revisions.record_write(&1, @actor, true)
  end

  defp emit(kind, source),
    do: :telemetry.execute(@event, %{count: 1}, %{kind: kind, source: source})
end
