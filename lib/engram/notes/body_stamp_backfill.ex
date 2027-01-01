defmodule Engram.Notes.BodyStampBackfill do
  @moduledoc """
  Empties the old full copies in `note_bodies.content_ct` (#3039): a note
  saved before `:body_write_stop` stores its text twice until its next save.
  Where the CRDT state gives that text back exactly, the stored copy becomes
  the `Engram.Notes.BodyStamp` a save would have left. The column itself
  stays: it is the one home of a text the state cannot carry.

  ## What is stamped

  Each note, live or trashed, in a live or a trashed vault, is met once. The
  rule is a save's own, `BodyWrite.verdict/3`, over the row as readers see it.
  Anything else keeps its text and is counted as `kept`, by reason:
  `not_projectable` (`.txt`, `.base`, a `.MD` in capitals), `no_state`,
  `text_differs`, `blank_canvas`, `state_decrypt`, `derive_failed`, `no_kind`,
  and `old_key_format` (a row older than the AAD-bound version, which a stamp
  cannot stand in for). `failed` notes were not judged, by `failed_why`; they
  keep their text too, and a new run tries them again.

  A note with edits still in `crdt_update_log` is stamped like any other: the
  stored text is the state's alone, and a reader that serves the edits builds
  them on that state, never on the stored text. A save followed by an edit
  leaves the same row.

  ## The write

  One `note_bodies` column changes (`NoteBody.stamp/2`), with the row's own
  nonce kept. `notes` is not written: no seq, version, hash or timestamp, so
  no device hears of it. It applies only to the content and the state that
  were compared, by their nonces. A row another transaction holds is never
  waited for: it is read and compared again, three times at most, then counted
  as `failed` (`moving`).

  Right before each write the run asks the switches again: its own flag and
  `BodyWrite.on?/0`. One of them off, and the note in hand is left as it is
  and met first by the next hop.

  Undo: none is needed for reads, a stamped row reads right whatever the
  switches say. With `:body_write_stop` off, its next save stores the text
  again.
  """
  @behaviour Engram.Notes.NoteWalk

  alias Engram.Crypto
  alias Engram.Crypto.RotationGate
  alias Engram.Notes.{BodyStamp, BodyWrite, Note, NoteBody, NoteScan, NoteWalk}
  alias Engram.Repo

  @tries 3
  @counts ~w(met would_stamp stamped already_stamped empty no_body kept failed gone)a

  @impl NoteWalk
  def spec do
    %{
      label: "body stamp backfill",
      counts: @counts,
      failed: :failed,
      failed_line: "failed",
      whys: %{would_stamp: :kinds, stamped: :kinds, kept: :why, failed: :failed_why}
    }
  end

  @doc "One hop (`NoteWalk.advance/4`). `:dry_run` writes nothing and needs no switch."
  @impl NoteWalk
  def advance(snapshot, mode, opts \\ []) when mode in [:dry_run, :on],
    do: NoteWalk.advance(spec(), snapshot, &note(&1, &2, &3, mode, opts, @tries), opts)

  defp note(_user, _vault, _id, _mode, _opts, 0), do: {:failed, :moving}

  defp note(user, vault, id, mode, opts, tries) do
    with %Note{} = note <- NoteScan.read_note(user, vault, id),
         {:ok, dek} <- Crypto.get_dek(user) do
      case judge(note, dek) do
        {:stamp, kind} when mode == :dry_run ->
          {:would_stamp, kind}

        {:stamp, kind} ->
          case write(note, kind, opts) do
            :stamped -> {:stamped, kind}
            :stopped -> :stopped
            :moved -> note(user, vault, id, mode, opts, tries - 1)
          end

        {:error, :decrypt_failed} ->
          {:failed, unreadable(user)}

        outcome ->
          outcome
      end
    end
  end

  defp judge(%Note{content_ciphertext: nil}, _dek), do: :no_body

  defp judge(%Note{} = note, dek) do
    cond do
      BodyStamp.stamped?(note.content_ciphertext) ->
        :already_stamped

      note.dek_version < Crypto.row_version_aad_bound() ->
        {:kept, :old_key_format}

      true ->
        with {:ok, %Note{content: text}} <- Crypto.decrypt_stored_content(note, dek) do
          case BodyWrite.verdict(text, note, dek) do
            {:stamp, kind} -> {:stamp, kind}
            {:keep, :empty, _kind} -> :empty
            {:keep, reason, _kind} -> {:kept, reason}
          end
        end
    end
  end

  # A rotation under way moves rows to a key this walk does not hold.
  defp unreadable(user) do
    if RotationGate.check(user.id) == {:error, :rotation_in_progress},
      do: :rotating,
      else: :unreadable
  end

  defp write(note, kind, opts) do
    Repo.with_tenant!(note.user_id, fn ->
      if NoteScan.asked?(opts, :continue?, true) and BodyWrite.on?(),
        do: if(NoteBody.stamp(note, kind), do: :stamped, else: :moved),
        else: :stopped
    end)
  end
end
