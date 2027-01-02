defmodule Engram.DataMigrations.NoteNameKey do
  @moduledoc """
  Every live note the `notes_set_name_key` trigger (20261113100000) would key
  carries `name_key`, the key the names-only lookup reads
  (`Engram.Notes.Location.names_only?/0`, `Engram.Folders.WalkSql.note_id_by_key/0`).
  The trigger keys only rows a writer touches on a name or folder input; rows
  written before it keep a NULL key (prod, 2026-12-02: 138,810 of 208,446 live
  notes), and under names-only reads such a note is found at no path. This
  ledger touches them through `Engram.Notes.Name.fill_keys/2` (the folder
  move's filler): `SET name_stamp = name_stamp`, which fires the trigger and
  changes nothing else.

  Done means no keyable live note is unkeyed. A row that is not keyable (no
  folder row, or a stale or parked name) is not its work (`NoteName` names rows);
  the write that places or names it fires the trigger. `names_only?/0` waits on this ledger, and
  so must release P's drop of the stored path keys.

  Discovery and writes go through `Engram.Backfill.IdWindows.heal_pass/4`
  (`notes` primary-key windows of 200; one fleet walk on the maintenance pool
  on SaaS, per tenant on self-host). Each window is one statement under
  `SET LOCAL lock_timeout = '2s'` and `statement_timeout = '5s'`,
  `FOR NO KEY UPDATE ... SKIP LOCKED`: a row a writer holds is skipped and
  counts as left. Per row one non-HOT update (`name_key` is indexed). Per-pass
  cap: the `note_name_key_max_fixed` service override (rows, default 50,000).

  Kill switch: `enabled?/0` is the `note_name_key` service override (default
  on). Re-verified daily: every writer since 20261113100000 keys its row, so a
  reopen is only a trigger that was missing, or a row a writer held at the
  10:00 pass. A reopen turns names-only reads off until a clean walk; safe
  while the stored path indexes exist. Release P, which drops them, must not
  follow a reopen back to stored-key reads (latch its gate).
  """
  @behaviour Engram.DataMigration

  alias Engram.Backfill.IdWindows
  alias Engram.Logger.Metadata
  alias Engram.Notes.{Name, Note}

  require Logger

  @batch 200
  # 138,810 unkeyed prod rows (2026-12-02): 3 capped hourly passes plus one
  # clean walk, about 4 h. 5,000 took ~29 passes.
  @max_fixed 50_000

  @impl true
  def name, do: "note_name_key"

  @impl true
  def version, do: 1

  @doc "Kill switch: the `note_name_key` service override (default on)."
  @impl true
  def enabled?, do: Engram.ServiceConfig.get(:note_name_key, true) == true

  @impl true
  def reverify?, do: true

  @impl true
  def run_pass, do: run_pass([])

  @doc false
  # `batch:` / `max_fixed:` override the window size and per-pass cap.
  def run_pass(opts) do
    IdWindows.heal_pass(name(), Note, &key/2,
      batch_size: Keyword.get(opts, :batch, @batch),
      max_fixed: Keyword.get_lazy(opts, :max_fixed, &max_fixed/0)
    )
  end

  @doc false
  def max_fixed do
    case Engram.ServiceConfig.get(:note_name_key_max_fixed, @max_fixed) do
      n when is_integer(n) and n > 0 ->
        n

      _ ->
        Logger.warning(
          "note_name_key_max_fixed is not a positive integer, using #{@max_fixed}",
          Metadata.with_category(:warning, :data)
        )

        @max_fixed
    end
  end

  defp key(ids, %{repo: repo}) do
    _ = repo.query!("SET LOCAL lock_timeout = '2s'", [])
    _ = repo.query!("SET LOCAL statement_timeout = '5s'", [])
    {Name.fill_keys(repo, ids), Name.keyable_left?(repo, ids)}
  end
end
