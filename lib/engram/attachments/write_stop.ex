defmodule Engram.Attachments.WriteStop do
  @moduledoc """
  Whether a folder rename that the S5 write stop serves without a cascade
  (`Engram.Folders.WriteStop`) also leaves the attachments under the folder
  where they are: no attachment row written, no tombstone, no per-file
  broadcast (O(1) folder rename plan, S6 step 6 phase 2, Engram#2523).
  Readers find and show each such attachment by its folder row and name
  (`Engram.Attachments.Location`, release D). Off, or for an op this cannot
  serve, `Engram.Attachments.move_folder_pairs/3` cascades as before.

  On only while all of these hold, read per op before the transaction, so
  an upgrade needs no operator step and a self-host that skipped releases
  cascades until its ledgers catch up:

    * the `attachment_write_stop` service override is not false (a kill
      switch, default on, no deploy);
    * the S5 note write stop can serve folder moves
      (`Engram.Folders.WriteStop.on?/0`: names read);
    * the `attachment_name_key` ledger is done, so every keyable attachment
      can be found by name.

  No fleet check: every node that can run (at or above the rollback floor,
  which is above release D, 0.90.0) reads such attachments and serves them
  to plugins older than S4 through the moved-folder feed's attachment leg.
  `Engram.Attachments.Location.s6_reads/0` stays: releases up to this one
  still ask peers for it over `:erpc`.

  The op itself also falls back to the cascade when any attachment under
  the folder has no `name_key` (the trigger keys it only while its name and
  folder reference are current): such a row is read at
  its stored path, which the move would orphan.

  Turning it off needs no re-cascade: every release at or above the floor
  reads attachments already left this way, and writers settle them
  (`Engram.Attachments.settle/3`) when they next touch them.
  """

  alias Engram.DataMigrations
  alias Engram.DataMigrations.AttachmentNameKey
  alias Engram.Folders.WriteStop, as: NoteWriteStop

  # The rollback floor (`priv/release_floor`) is above release D (0.90.0,
  # PR 2640), the release with the attachment readers, so no rollback lands
  # on a release without them (`Engram.Release.FloorTest` pins it).

  @doc "Whether a folder rename the S5 write stop serves leaves attachments in place."
  @spec on?() :: boolean()
  def on? do
    Engram.ServiceConfig.get(:attachment_write_stop, true) != false and
      NoteWriteStop.on?() and ledger_done?()
  end

  # `:attachment_name_key_ledger` is unset outside tests (the ledger row is
  # read); a test sets `:done` per process, so it never flips the writer for
  # the rest of the suite (`done?/2` caches a `true` node-wide).
  defp ledger_done? do
    Engram.ServiceConfig.get(:attachment_name_key_ledger, :read) == :done or
      DataMigrations.done?(AttachmentNameKey.name(), AttachmentNameKey.version())
  end
end
