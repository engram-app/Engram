defmodule Engram.Notes.BodyKeep do
  @moduledoc """
  Puts every stored note body (`note_bodies.content_ct`) that is not proven to
  be what the CRDT state projects into version history, encrypted as it is
  (`Engram.Notes.DriftedBody`), so reading text from the state (#3035) never
  rests on having classified a difference correctly. It changes no note: no
  text, seq, state or timestamp, and starts no room or job.

  ## What is copied

  Every note, live and trashed, is met once in id order. `equal` only when the
  state alone projects the stored text, line endings and the spelling of an
  empty board aside. Everything else with a text is copied, with `why`
  (`DriftedBody.judge/3`): a difference of any kind, JSON or YAML formatting
  included, no state, no path, a file type whose state is not its text, or a
  state that cannot be derived.

  ## When a copy counts

  Only once it was read back, after its commit, and its text hashes to the
  stored body's (`Revisions.drift_copy_reads?/4`; from storage once it moved
  there). A note already holding such a copy is `already_saved`, so a second
  run writes nothing. `not_saved` counts every note whose old text is in no
  copy, by `not_saved_why`, and logs its hashed id. Each still needs its
  stored body:

    * `full`: it holds `Revisions.max_drift_copies/0` copies; none is dropped,
    * `unreadable`: the stored body does not decrypt,
    * `unverified`: the copy did not read back,
    * `failed`, `rotating` (a key rotation), `moving` (saved again on every
      try), `owner_missing`, `not_found`, `error`: run it again.

  Every old text is in history when a `dry_run` after an `on` run ends with
  `would_save` and `not_saved` 0. That is a copy to go back to, never leave to
  drop `content_ct`: a live note counted `other_file` or `no_state` is still
  read from there.

  A key rotation refuses a user who holds a copy (`:drift_copies_held`, until
  #1713), so each user copied for here is one more.

  ## Locks

  A note is compared without a lock. The copy then takes the vault seq lock,
  as saves do, checks that the row still holds what was compared, and commits:
  a save waits a moment or was first, and then the note is compared again.
  """
  @behaviour Engram.Notes.NoteWalk

  alias Engram.Crypto
  alias Engram.Crypto.RotationInProgressError
  alias Engram.Notes.{BodyShadow, DriftedBody, Note, NoteScan, NoteWalk, Revisions}
  alias Engram.{Repo, Vaults}

  @tries 3
  @counts ~w(met empty equal would_save saved already_saved not_saved gone)a

  @type count ::
          :met | :empty | :equal | :would_save | :saved | :already_saved | :not_saved | :gone

  @impl NoteWalk
  def spec do
    %{
      label: "body keep",
      counts: @counts,
      failed: :not_saved,
      failed_line: "not saved",
      whys: %{would_save: :why, saved: :why, already_saved: :why, not_saved: :not_saved_why}
    }
  end

  @doc "The counts of a run."
  @spec counts() :: [count(), ...]
  def counts, do: @counts

  @doc """
  One hop (`NoteWalk.advance/4`). `:dry_run` writes nothing.
  """
  @impl NoteWalk
  def advance(snapshot, mode, opts \\ []) when mode in [:dry_run, :on] do
    :ok = BodyShadow.skip_in_this_process()
    NoteWalk.advance(spec(), snapshot, &note(&1, &2, &3, mode, @tries), opts)
  end

  defp note(_user, _vault, _id, _mode, 0), do: {:not_saved, :moving}

  defp note(user, vault, id, mode, tries) do
    with %Note{} = note <- NoteScan.read_note(user, vault, id),
         {:ok, key} <- Crypto.dek_content_hash_key(user),
         {why, {:keep, _, hash} = verdict} <-
           DriftedBody.judge(note, user, key) do
      reads? = fn -> Revisions.drift_copy_reads?(user, id, hash, key) end

      cond do
        reads?.() ->
          {:already_saved, why}

        mode == :dry_run ->
          would_save(user, id, why)

        true ->
          user |> copy(note, verdict) |> copied(why, reads?) ||
            note(user, vault, id, mode, tries - 1)
      end
    end
  end

  defp would_save(user, id, why) do
    if Repo.with_tenant!(user.id, fn -> Revisions.drift_copies_full?(id) end),
      do: {:not_saved, :full},
      else: {:would_save, why}
  end

  defp copy(user, note, verdict) do
    Repo.with_tenant!(user.id, fn ->
      :ok = Vaults.lock_seq!(note.vault_id)
      if DriftedBody.unchanged?(note), do: DriftedBody.copy(verdict), else: :moved
    end)
  rescue
    RotationInProgressError -> :rotating
  end

  # nil: a save came first, compare again.
  defp copied(:moved, _why, _reads?), do: nil

  defp copied(result, why, reads?) when result in [:kept, :already],
    do: if(reads?.(), do: {:saved, why}, else: {:not_saved, :unverified})

  defp copied(result, _why, _reads?), do: {:not_saved, result}
end
