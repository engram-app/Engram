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
    * `body_seeded`: a board only the stored body holds (`BodyDrift`
      `:canvas_blank_with_body`, #3136). A device sees it empty, and a card
      added there would replace the board at the next checkpoint. The doc is
      seeded from the stored body before a device can edit it.
    * `reprojected` (sweep only): a plugin canvas whose `notes.content` was
      never projected (the structural checkpoint left it ""). The checkpoint
      writes the projection; the doc is not changed.

  The heal never picks a winner between two copies that contradict
  (`BodyDrift.contradicts?/2`): a `text_seeded` board whose stored body holds
  other contents is left as it is, counted `conflict_skipped` and logged by
  hashed id, for a person to look at.

  A board the user emptied is never seeded. Its doc still holds the ops that
  made and deleted the cards (a Yjs state vector never shrinks), so only a doc
  that never held one op (`CrdtBridge.client_count/1` 0, snapshot and tail) is
  seeded. The seed is minted under its own client id
  (`CrdtBridge.seed_doc/0`), so a board emptied right after it is told from
  one never seeded (`CrdtCheckpoint`'s board guard), and an edit made before
  the seed is saved wins over it. A row with no stored state is left: its
  lineage starts elsewhere (`CrdtBridge.doc_from_state/2`).

  Before a `text_seeded` or `body_seeded` heal changes a room, two linked
  versions go into history (`Revisions.keep_text/4`): the stored body as the
  heal saw it, and the board the heal will write, pointing at the first by
  `restored_from_id`. `Engram.Notes.CanvasUndo` restores from that link only.
  The copy is the old board text, not the old CRDT state: an undo writes the
  text's contents back and does not rebuild the old doc.
  No snapshot, no heal. A note whose stored body is empty gets neither: there
  is nothing to go back to. A `reprojected` board is not changed, so it has
  nothing to undo.

  Accepted risk: the heal (like `CanvasCodec.project/1`) unions the text's
  JSON into the maps, so a node a device deleted while the JSON still sat in
  the text comes back (see `CanvasCodec`).

  Kill switch: the `canvas_shape_heal` service override, DEFAULT OFF (prod
  needs the owner's yes). Off, bind leaves a bad-shape room exactly as it was
  and the sweep runs no pass. The write and read fixes are not gated.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata

  alias Engram.Notes.{
    BodyDrift,
    CanvasCodec,
    CrdtBridge,
    CrdtCheckpoint,
    CrdtRegistry,
    Note,
    NoteBody,
    Revisions
  }

  alias Engram.Workers.CheckpointNote

  require Logger

  @event [:engram, :notes, :canvas_healed]
  @actor "canvas_heal"

  # The board a heal writes. Its own actor, not an origin: a later save can
  # relabel any copy `drift` (`Revisions.keep_drifted/2`).
  @result_actor "canvas_heal_result"

  @doc "The history actor of the board a heal wrote."
  @spec result_actor() :: String.t()
  def result_actor, do: @result_actor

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
  def heal_bound(user, note_id, doc) do
    with true <- enabled?(),
         {kind, :healed} <- heal_doc(user, note_id, doc) do
      emit(kind, "bind")
      :healed
    else
      {_kind, :conflict} ->
        emit("conflict_skipped", "bind")
        :noop

      _ ->
        :noop
    end
  end

  # The heal `doc`'s shape needs, `{kind, result}`, or `:none`. Inside the
  # caller's tenant transaction. Bind and the sweep both start here.
  defp heal_doc(user, note_id, doc) do
    cond do
      CrdtBridge.body_of(doc) != "" -> {"text_seeded", heal_text(user, note_id, doc)}
      CrdtBridge.client_count(doc) == 0 -> {"body_seeded", seed_body(user, note_id, doc)}
      true -> :none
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
    case Engram.Repo.with_tenant(user.id, fn -> heal_doc(user, note.id, doc) end) do
      {:ok, {kind, :healed}} ->
        written(token, kind)

      {:ok, {_kind, :unparseable}} ->
        :ok

      # Left for a person: the walk is still complete.
      {:ok, {_kind, :conflict}} ->
        emit("conflict_skipped", "sweep")
        :ok

      {:ok, :none} ->
        if note.content in [nil, ""] and not CanvasCodec.empty?(doc),
          do: written(token, "reprojected", keep_state: true),
          else: :ok

      _snapshot_failed_or_error ->
        :left
    end
  end

  # Counted only once the checkpoint committed the healed doc.
  defp written(
         %{user_id: u, vault_id: v, note_id: n, doc: doc, prune_ids: ids} = token,
         kind,
         extra \\ []
       ) do
    opts = [prune_ids: ids, generation: Map.get(token, :generation, 0)] ++ extra

    case CrdtCheckpoint.checkpoint_pruning(u, v, n, doc, opts) do
      {:written, _pruned, _kind} ->
        emit(kind, "sweep")
        :fixed

      _stale_or_skipped ->
        :left
    end
  end

  @doc """
  The ids among `ids` (the user's notes) whose path is a canvas, from one
  query that reads no body and no CRDT state. A row whose path does not
  decrypt is kept, so `heal_swept/3` reports it.
  """
  @spec canvases(User.t(), [Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def canvases(user, ids) do
    {:ok, found} =
      Engram.Repo.with_tenant(user.id, fn ->
        from(n in Note, where: n.id in ^ids and n.kind == "note")
        |> NoteBody.select_note(meta_fields())
        |> Engram.Repo.all()
        |> Enum.filter(&(canvas_meta(user, &1) != :not_canvas))
        |> Enum.map(& &1.id)
      end)

    found
  end

  # No body field at all, so the read never joins `note_bodies`.
  defp meta_fields, do: NoteBody.note_fields() -- NoteBody.body_fields()

  # `{:ok, meta}` for a canvas row, `:not_canvas`, or the decrypt error.
  defp canvas_meta(user, row) do
    with {:ok, meta} <- Crypto.maybe_decrypt_note_meta(row, user),
         %Note{path: path} = meta <- Engram.Notes.Location.with_keyless_path(user, meta) do
      if CrdtBridge.shape(path) == :canvas, do: {:ok, meta}, else: :not_canvas
    end
  end

  # The note, decrypted, when it is a canvas: the body is read for canvases
  # only. The STORED body (`content_ct`), never the B2 derived text: the sweep
  # re-projects a canvas whose stored body is empty, which a read from the
  # state would hide.
  defp read_canvas(user, note_id) do
    {:ok, read} =
      Engram.Repo.with_tenant(user.id, fn ->
        with %Note{} = row <- NoteBody.get(note_id, meta_fields()),
             {:ok, meta} <- canvas_meta(user, row),
             %Note{} = raw <- NoteBody.get(note_id),
             {:ok, %Note{content: content}} <- Crypto.decrypt_note_body_stored(raw, user) do
          {:ok, %{meta | content: content}}
        else
          nil -> :not_canvas
          other -> other
        end
      end)

    read
  end

  # Inside the caller's tenant transaction: snapshot, then heal, never one
  # without the other.
  defp heal_text(user, note_id, doc) do
    case CanvasCodec.parse(CrdtBridge.body_of(doc)) do
      {:ok, _} -> heal_parsed_text(user, note_id, doc)
      # Not a canvas: those bytes are all the room has. Leave them.
      :error -> :unparseable
    end
  end

  defp heal_parsed_text(user, note_id, doc) do
    with %Note{} = raw <- NoteBody.get(note_id),
         {:ok, %Note{content: stored}} <- Crypto.decrypt_note_body_stored(raw, user),
         board = CanvasCodec.project(doc),
         false <- BodyDrift.contradicts?(board, stored || ""),
         :ok <- snapshot(raw, user, stored || "", board) do
      :healed = CanvasCodec.heal_text_seeded(doc)
    else
      true ->
        Logger.warning(
          "canvas heal skipped, copies contradict note=#{HMAC.hash_id(note_id)}",
          Metadata.with_category(:warning, :sync)
        )

        :conflict

      _ ->
        :snapshot_failed
    end
  end

  # `doc` never held an op. Seed it with the board the stored body holds, if
  # it holds one: snapshot, then seed, as heal_text/2. Minted in a seed doc
  # and applied as an update, so the ops carry the seed's client id. An empty
  # stored board and text that is not a canvas are `:unparseable`: nothing to
  # seed.
  defp seed_body(user, note_id, doc) do
    with %Note{crdt_state_ciphertext: state} = raw when is_binary(state) <- NoteBody.get(note_id),
         {:ok, %Note{content: stored}} when is_binary(stored) <-
           Crypto.decrypt_note_body_stored(raw, user),
         :canvas_blank_with_body <- BodyDrift.classify(BodyDrift.blank_canvas(), stored, :canvas),
         seed = CrdtBridge.seed_doc(),
         :ok <- CanvasCodec.seed_into(seed, stored),
         # `nodes` twice, the first empty: the seed holds none of the cards, and
         # would mark the doc as seeded.
         true <-
           not BodyDrift.no_board?(CanvasCodec.project(seed)) or
             BodyDrift.canvas_data(stored) != :repeated_key,
         {:ok, update} <- Yex.encode_state_as_update(seed) do
      if snapshot(raw, user, stored, CanvasCodec.project(seed)) == :ok and
           Yex.apply_update(doc, update) == :ok,
         do: :healed,
         else: :snapshot_failed
    else
      {:error, _} -> :snapshot_failed
      _ -> :unparseable
    end
  end

  # The pre-heal body goes into version history whatever the tier's history
  # setting: this copy is the undo of a heal, not a user feature.
  #
  # Test seam: compiled in only where `:canvas_heal_test_seams` is set at
  # compile time (config/test.exs), so no runtime config can swap the history
  # write in prod. There, `:canvas_heal_snapshot` stands in for it so a test
  # can prove a failed snapshot blocks the heal.
  if Application.compile_env(:engram, :canvas_heal_test_seams, false) do
    defp snapshot(raw, user, before, board) do
      case Application.get_env(:engram, :canvas_heal_snapshot) do
        nil -> keep_pair(raw, user, before, board)
        fun -> fun.(raw)
      end
    end
  else
    defp snapshot(raw, user, before, board), do: keep_pair(raw, user, before, board)
  end

  defp keep_pair(_raw, _user, "", _board), do: :ok

  # A heal whose checkpoint failed runs again: the pair it left is used again.
  defp keep_pair(raw, user, before, board) do
    with {:ok, key} <- Crypto.dek_content_hash_key(user),
         false <-
           Revisions.renew_pair?(
             raw.id,
             @result_actor,
             Crypto.hmac_content_hash(key, before),
             Crypto.hmac_content_hash(key, board)
           ) do
      keep = &Revisions.keep_text(raw, user, &1, &2)

      with {:ok, id} <- keep.(before, %{actor: @actor, origin: "baseline"}),
           {:ok, _} <-
             keep.(board, %{actor: @result_actor, origin: "edit", restored_from_id: id}) do
        :ok
      end
    else
      true -> :ok
      error -> error
    end
  end

  defp emit(kind, source),
    do: :telemetry.execute(@event, %{count: 1}, %{kind: kind, source: source})
end
