defmodule Engram.Notes.PathWrites do
  @moduledoc """
  Whether a live note write leaves the row keyless: no `path_*` columns
  (`path_ciphertext`, `path_nonce`, `path_hmac`, `path_ci_hmac`,
  `path_length`, `link_keys_stamp`), its name stamp anchored on the name's
  own nonce (release N of retiring `notes.path_*`). Its folder row
  (`folder_ref_id`) and name are its only address, read by release M's
  `Engram.Notes.Location`. Tombstones always keep their path (the shape
  CHECK needs it on a deleted note). `Engram.Notes`' path builder is the one
  caller.

  On once release P's drop has run (`contracted?/0`), unconditionally: the
  live path indexes are gone, so a keyed write would answer no lookup.
  Before that, only while all of these hold, read per write, so an upgrade
  needs no operator step:

    * the `path_write_stop` flag is not false (flags-only kill switch,
      default on). Off, writes store paths again; rows already keyless stay
      keyless and every release from M on reads them, so nothing needs a
      repair. Once any keyless row exists, the rollback floor must never
      drop below release M (0.99.0), whatever this flag says. Ignored once
      the drop has run;
    * the rollback floor is at or above `@reads_release`, the first release
      that reads keyless rows (M), so no rollback lands on a release that
      cannot. Compile-time; `:write_stop_floors, :assume` (test config only)
      skips it, as for `Engram.Folders.WriteStop`;
    * the database takes keyless rows (`db_ready?/0`, cached a minute per
      node): release L's name collision guard `notes_name_live` is VALID
      (without it two racing creates at one path both insert: a NULL
      `path_hmac` never conflicts on `notes_path_live`), and L's shape relax
      dropped `notes_kind_shape_v4_check` (which refuses a NULL `path_hmac`).
      `notes_name_unique_build` ships dark in L, so this stays off until an
      owner turns that flag on.

  Cost: an ETS read per write; one catalog statement per node a minute.
  """

  alias Engram.Release.{Floor, NotesPathExpand}
  alias Engram.Repo
  alias Engram.ServiceConfig

  # Release M (Engram#2729), the first release that reads keyless notes.
  @reads_release "release-v0.99.0"

  @ready_sql "SELECT coalesce((SELECT i.indisvalid FROM pg_index i " <>
               "JOIN pg_class c ON c.oid = i.indexrelid " <>
               "JOIN pg_namespace n ON n.oid = c.relnamespace " <>
               "WHERE c.relname = $1 AND n.nspname = 'public'), false) " <>
               "AND NOT EXISTS (SELECT 1 FROM pg_constraint " <>
               "WHERE conname = 'notes_kind_shape_v4_check')"

  @doc "The first release that reads keyless notes: the rollback floor must reach it."
  @spec reads_release() :: String.t()
  def reads_release, do: @reads_release

  @doc "Whether a live note write stores no path (see the moduledoc)."
  @spec stop?() :: boolean()
  def stop?,
    do:
      contracted?() or
        (ServiceConfig.get(:path_write_stop, true) != false and floors?() and gate?())

  # The columns gone, or the first index the drop removes (`notes_path_live`,
  # its first `DROP INDEX`) or the manifest's covering one: a drop whose
  # column ALTER deferred has already taken the indexes the keyed writes
  # and M's full read lean on, so names are the only address from there.
  @contracted_sql "SELECT NOT EXISTS (SELECT 1 FROM pg_attribute " <>
                    "WHERE attrelid = 'notes'::regclass AND attname = 'path_ci_hmac' " <>
                    "AND NOT attisdropped) " <>
                    "OR to_regclass('public.notes_path_live') IS NULL " <>
                    "OR to_regclass('public.notes_manifest') IS NULL"

  @doc """
  Whether release P's drop has run (`Engram.Release.NotesPathContract`: the
  link-key columns are gone, or its index drops have begun). From then on
  names are a note's only address whatever any flag says: path writes stay
  stopped (`stop?/0`) and the manifest never takes its full-read fallback. Cached a minute per node in
  prod (`:path_contracted` unset). Test builds set it false
  (config/test.exs: no statement per call, no cached answer leaking between
  sandboxes); a test that runs the drop sets it `:db` (the catalog,
  uncached).
  """
  @spec contracted?() :: boolean()
  def contracted? do
    case ServiceConfig.get(:path_contracted, :read) do
      :read -> Engram.Cache.fetch(:path_write_gate, :contracted, &contracted_db?/0)
      :db -> contracted_db?()
      value -> value == true
    end
  end

  defp contracted_db? do
    %{rows: [[gone]]} = Repo.query!(@contracted_sql, [], log: false)
    gone
  end

  @doc "Whether the rollback floor covers the release that reads keyless notes."
  @spec floors?(:assume | :enforce) :: boolean()
  def floors?(mode \\ Application.get_env(:engram, :write_stop_floors, :enforce)),
    do: mode == :assume or Floor.at_least?(@reads_release)

  # `:path_write_gate` is unset in prod (the catalog is read); test builds
  # set it (config/test.exs: false, so the suite writes paths unless a test
  # turns it on), since a cached answer would leak between sandboxes.
  defp gate? do
    case ServiceConfig.get(:path_write_gate, :read) do
      :read -> Engram.Cache.fetch(:path_write_gate, :ready, &db_ready?/0)
      value -> value == true
    end
  end

  @guard_sql "SELECT coalesce((SELECT i.indisvalid FROM pg_index i " <>
               "JOIN pg_class c ON c.oid = i.indexrelid " <>
               "JOIN pg_namespace n ON n.oid = c.relnamespace " <>
               "WHERE c.relname = $1 AND n.nspname = 'public'), false)"

  @doc """
  Whether `notes_name_live` is VALID: a folder row and exact name name at
  most one live note (release O's `Engram.Notes.Location.names_only?/0`).
  Cached a minute per node in prod. A test that opens the gate
  (`:path_write_gate` true) still reads the catalog, uncached, so a test
  that never built the index keeps release N's reads.
  """
  @spec name_guard_valid?() :: boolean()
  def name_guard_valid? do
    case ServiceConfig.get(:path_write_gate, :read) do
      :read -> Engram.Cache.fetch(:path_write_gate, :name_guard, &guard_db?/0)
      true -> guard_db?()
      _ -> false
    end
  end

  defp guard_db? do
    %{rows: [[valid]]} = Repo.query!(@guard_sql, [NotesPathExpand.unique_index()], log: false)
    valid
  end

  @doc """
  Whether the database takes keyless notes: `notes_name_live` is valid and
  `notes_kind_shape_v4_check` is gone. One catalog statement, uncached.
  """
  @spec db_ready?() :: boolean()
  def db_ready? do
    %{rows: [[ready]]} = Repo.query!(@ready_sql, [NotesPathExpand.unique_index()], log: false)
    ready
  end
end
