defmodule Engram.Folders.WriteStop do
  @moduledoc """
  Whether this install can move a folder at all. Since release Q2 a folder
  rename or move ALWAYS writes ONE folder row instead of cascading into
  every note under it (O(1) folder rename plan, S5, Engram#2523):
  `Engram.Folders.rename/5` moves the folder row with `notes_cascaded =
  false` at one seq, and readers derive each note's path from its folder
  chain plus its name (`Engram.Notes.Location`). The cascade runs for one
  case only, a merge into a live folder at the target (it re-points the
  notes into the target's rows, which one folder row cannot do). Any other
  op the write stop cannot serve (see
  `Engram.Notes.rename_folder_uncascaded/4`) is refused `{:error,
  :folder_unavailable}` (REST 503 with Retry-After, MCP
  `folder_unavailable`, the wire's `"failed"`, which the plugin retries with
  backoff and then answers with its per-file fallback). Each such op logs
  one `log_op/5` line.

  `on?/0` holds while all of these do, read per op, so an upgrade needs no
  operator step and a self-host that skipped releases refuses folder moves
  only until its ledgers catch up. Only a move of a folder with notes
  under it asks: a no-op writes nothing, a merge cascades, and a folder
  with no note under it leaves no reader anything to derive, so those are
  served whatever it says (`Engram.Notes.rename_folder_uncascaded/5`).

    * names are read (`Engram.Notes.Location.on?/0`: the `note_name` ledger
      is done, or release P's drop has run), so every reader derives;
    * the rollback floor is at or above the release with the moved-folder
      feed (`@reads_release`), so no rollback lands on code that misreads
      or mis-serves these rows. Compile-time; `:write_stop_floors, :assume`
      (test config only) skips this one check;
    * no connected node answers a build older than the readers
      (`Engram.Notes.Location.s5_reads/0` below 2, or no such function).

  ## Why the fleet check fails open (review of Q2, H1)

  In prod the floor already proves what the fleet check asked. Every node
  that can be in the cluster runs the release being deployed, the release
  it replaces, or a rollback target, and each of those is at or above the
  rollback floor (`priv/release_floor`, release-v0.101.1 today). That floor
  is at or above `@reads_release` (release-v0.88.0), and every release from
  release-v0.88.0 on answers `Location.s5_reads/0` with 2: it reads moved
  folders and serves them to old plugins through the moved-folder feed
  (`Engram.Notes.list_moved_changes/4`) and the manifest's moved seq, so no
  plugin floor is needed (god, 2026-11-17). The level is a constant of the
  build, not a node-local ledger, so nothing about it can differ between
  two nodes on the same release.

  So a node that is NOT connected, or that does not answer the erpc in
  time, is not a reason to refuse: during a deploy, a task restart or a DNS
  blip those windows are routine, and they were 409s on every rename. What
  the floor does not cover is a node the floor never governed: a multi-node
  self-host restarted in place from a release before release-v0.88.0
  (`Engram.Release.Floor` is not read at runtime). A connected peer that
  answers such a build still makes `on?/0` false; one that cannot be
  reached does not. A single node (every default self-host) has no peers.

  The `folder_write_stop` kill switch and the `folder_ops` gate are gone
  (release Q2): with no cascade to fall back to, a switch could only refuse
  every folder move. The folder-op wire is always on (`Engram.Folders.Wire`).

  Once moves exist, names stay read in those vaults whatever the
  `note_name` ledger says (`Engram.Notes.Location`'s latch): a
  path-only read there would show moved notes at their old paths and let a
  create at the shown path duplicate one. So a reopened ledger or a
  `NoteName` version bump only refuses NEW folder moves (this `on?/0` reads
  `Location.on?/0`); a bumped ledger refills names while every moved vault
  keeps reading them, each row trusted only while its name stamp is current.

  ## Preconditions to lower `s4_plugin`

  `@s4_plugin` is a sentinel, so every plugin gets the moved-folder feed.
  Lowering it to a real version turns the feed off for those clients.
  Before that, set `@verified_folder_move_plugin`
  (`Engram.Folders.WriteStopFloorTest` keeps `@s4_plugin` at or above it) to
  a release that meets all of:

    * it applies folder moves for folders it did not create (the plugin fix
      for `followFolderMoveOnDisk` resolving `from`);
    * it has at least 7 days of adoption;
    * a staging table with that plugin version passes with a fresh and an
      already-synced plugin.
  """

  alias Engram.Cluster.Readiness
  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Notes.Location
  alias Engram.Release.Floor

  require Logger

  # Why `Folders.rename/5` did not move one folder row (`log_op/5`): a
  # merge (`:cascade`) or a refusal (`:refused`). `not_ready` is `on?/0`
  # false; the rest are the write stop's own branches
  # (`Engram.Notes.rename_folder_uncascaded/4`).
  @reasons %{
    cascade: [:new_folder_exists, :merge_raced],
    refused: [:not_ready, :not_derivable, :drift, :unkeyed, :raced]
  }

  # The release with the moved-folder feed and the shown-path announces
  # (release A, Engram#2609). The rollback floor reaching it (release B,
  # `priv/release_floor`, which also requires the tag to contain 2609's merge
  # commit, `priv/release_floor_contains`) is what switches the writer on:
  # no rollback can then land on a release without them.
  #
  # S4 plugin: SENTINEL that no released plugin reaches, so every client gets
  # the moved-folder feed. Engram-obsidian#689 was cut as 1.40.0, but 1.40.0
  # does not learn uncascaded moves from `folder_changed` + the manifest (e2e
  # test_108: no notes or attachments under such a folder). Set this to the
  # first plugin release an e2e proves handles them, and flip
  # `Engram.Folders.WriteStopFloorTest` to match.
  @reads_release "release-v0.88.0"
  @s4_plugin "999.0.0"
  # See "Preconditions to lower `s4_plugin`" in the moduledoc. nil: none yet.
  @verified_folder_move_plugin nil
  # `Location.s5_reads/0` level a node needs: the readers plus the moved-folder feed.
  @fleet_level 2

  @doc """
  One structured line for a folder op the write stop did not serve with one
  folder row: `folder_op cascade reason=<r> result=<ok|error>` for a merge
  (`new_folder_exists`, or `merge_raced`: a folder appeared at the target
  during the locked move), `folder_op refused reason=<r> result=error` for
  a refusal (`not_ready` is `on?/0` false; `raced` a note written under the
  folder after the scan, on both attempts). Hashed user and vault ids only:
  no path, no name, no count of notes. Emitted once per op by
  `Folders.rename/5` after the claim retries settle, never per attempt or
  per note (a `raced` first attempt whose re-plan commits logs nothing).
  Shipped to Loki (`Metadata.ship_to_loki/1`). A reason not listed for its
  kind reads `unknown`, and this never raises.
  """
  @spec log_op(map(), map(), :cascade | :refused, term(), :ok | :error) :: :ok
  def log_op(user, vault, kind, reason, result)
      when kind in [:cascade, :refused] and result in [:ok, :error] do
    reason = if reason in Map.fetch!(@reasons, kind), do: reason, else: :unknown

    Logger.info(
      "folder_op #{kind} reason=#{reason} result=#{result}",
      :info
      |> Metadata.with_category(:sync,
        user_id: HMAC.hash_user_id(to_string(user.id)),
        vault_id: HMAC.hash_id(to_string(vault.id))
      )
      # `:info` + `:sync` alone never reaches Loki. Once per op, never per note.
      |> Metadata.ship_to_loki()
    )

    :ok
  rescue
    # Logging must never fail an op that has already committed (or been
    # refused): a raise here would turn a done rename into a 500.
    _ ->
      Logger.warning("folder_op log failed", Metadata.with_category(:warning, :sync, []))
      :ok
  end

  @doc "The first release with the S5 readers: the rollback floor must reach it."
  @spec reads_release() :: String.t()
  def reads_release, do: @reads_release

  @doc "The first plugin that skips the moved-folder feed (`Engram.Sync.moved_feed?/1`); a sentinel today."
  @spec s4_plugin() :: String.t()
  def s4_plugin, do: @s4_plugin

  @doc "The plugin release proven to apply uncascaded folder moves, or nil (see the moduledoc)."
  @spec verified_folder_move_plugin() :: String.t() | nil
  def verified_folder_move_plugin, do: @verified_folder_move_plugin

  @doc """
  Whether this install can serve a folder move that writes one folder row
  (see the moduledoc). `fleet_opts` go to `Readiness.peers_report/4` (tests
  name peers).
  """
  @spec on?(keyword()) :: boolean()
  def on?(fleet_opts \\ []), do: floors?() and Location.on?() and fleet?(fleet_opts)

  @doc "Whether the rollback floor covers the moved-folder feed release."
  @spec floors?(:assume | :enforce) :: boolean()
  def floors?(mode \\ Application.get_env(:engram, :write_stop_floors, :enforce)),
    do: mode == :assume or Floor.at_least?(@reads_release)

  # Membership is not checked (`role: nil, query: nil`: no DNS, no
  # `:global` sync): a peer still joining or gone is not a peer behind. Only
  # a connected peer that answers a build below `@fleet_level` refuses.
  defp fleet?(opts) do
    opts = Keyword.merge([role: nil, query: nil, sync: fn -> :ok end], opts)

    not match?(
      {:peer_behind, _},
      Readiness.peers_report(Location, :s5_reads, @fleet_level, opts)
    )
  end
end
