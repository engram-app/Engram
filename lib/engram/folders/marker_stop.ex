defmodule Engram.Folders.MarkerStop do
  @moduledoc """
  Whether folder creates stop inserting `kind = 'folder'` marker rows and
  make the folder explicit on its `folders` row alone (S6 step 4, phase 2,
  Engram#2523). Listings read `folders.explicit` since phase 1
  (`Engram.Folders.Rows.explicit_reads?/0`), so a marker is redundant once
  every node that can serve, and every release a rollback can land on,
  reads the flag.

  On only while all of these hold, read per op, so an upgrade needs no
  operator step:

    * no runtime switch: release J dropped the `folder_marker_stop` service
      override (a row left under it is ignored), because a marker J writes
      lives forever (its delete ledger is retired) and keeps release I's
      hash-matching reconcile alive for the vault across a rollback. The
      `:folder_marker_stop` app env stays as the suites' lever (tests only,
      default on) for the marker path below;
    * listings read the flag (`Rows.explicit_reads?/0`: the `folder_table`
      ledger is done), so a self-host that skipped releases keeps writing
      markers until its ledger closes.

  The rollback floor (`priv/release_floor`) is above release D (0.90.0), the
  release with the phase 1 reads, so no rollback lands on a release that
  would not list a folder created without a marker
  (`Engram.Release.FloorTest` pins it).
  """

  alias Engram.Folders.Rows

  @doc "Whether folder creates skip the marker row (see the moduledoc)."
  @spec on?() :: boolean()
  def on? do
    Engram.ServiceConfig.env(:folder_marker_stop, true) != false and Rows.explicit_reads?()
  end
end
