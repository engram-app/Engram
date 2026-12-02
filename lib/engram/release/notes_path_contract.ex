defmodule Engram.Release.NotesPathContract do
  @moduledoc """
  Release P's owner-run boot step, the contract of retiring `notes.path_*`:
  drops the seven live-path indexes and the four link-key columns, with the
  statements of migration 20261129100000 (kept there so the migration-gates
  reference check sees every drop; this module parses the file, it never
  loads it, `BootStep.migration_statements/1`). The tombstone path columns
  (`path_ciphertext`, `path_nonce`, `path_hmac`, `path_id`) and their two
  indexes stay: every delete freezes its shown path into them.

  It is an `Engram.Release.BootStep` (ledger `notes_path_contract` v1, flag
  `notes_path_contract`, default on, never fails boot), run after release
  L's steps. Before any DDL it checks, and defers when one fails (the
  ledger stays open, the next boot retries, boot continues):

    * the rollback floor is at or above `reads_release/0`, 0.101.1: release
      O (0.101.0) is the first release that reads none of the four columns
      (release N, 0.100.0, selects them in every `Note` struct read and
      resolves links on them), and 0.101.1 adds the `name_key` gate and
      keyless batch reads. Below it a rollback would fail or miss note
      reads (`floor_test.exs` pins Engram#2739, #2741 and #2745 in
      `priv/release_floor_contains`);
    * the `note_name`, `root_refs` and `note_name_key` ledgers are done:
      until then O keeps release N's stored-key reads, which need the
      indexes this drops (a warning each boot, as release L's steps defer).
      Once the drop has run, `Engram.Notes.PathWrites.contracted?/0` latches
      names-only reads: a later reopen of `note_name_key` by its daily
      re-verify never sends reads back to the dropped keys;
    * the name collision guard `notes_name_live` is VALID (L's
      `notes_name_unique_build`, flag default off on a self-host): O reads
      by name alone only then (`Engram.Notes.Location.names_only?/0`), and
      it replaces `notes_path_live` and `notes_user_vault_path_v2`, which
      this drops (a warning each boot);
    * no live note lacks a `name_key` (counted through the maintenance
      credential, `NotesPathExpand.count/2`): every live note must be
      findable by its folder row and name once its path keys are gone.

  Then, in order, each statement once per boot (`BootStep.exec/3`): the
  `notes_derive_core_keys` function and trigger without the two link keys
  (a function lock, then SHARE ROW EXCLUSIVE on `notes` under the 5 s
  `lock_timeout`), the index drops (CONCURRENTLY: no DML blocked, waits
  bounded by the boot budget), then the four column drops in one ALTER
  (catalog only, ACCESS EXCLUSIVE for milliseconds under the 5 s
  `lock_timeout`, a lock timeout retried, `drop_columns/3`). All are
  idempotent, so a deferred step resumes from any point; once the index
  drops have begun, `Engram.Notes.PathWrites.contracted?/0` is true.
  """

  alias Engram.DataMigrations
  alias Engram.DataMigrations.{NoteName, NoteNameKey, RootRefs}
  alias Engram.Logger.Metadata
  alias Engram.Release.{BootStep, Floor, NotesPathExpand}

  require Logger

  @migration_file "priv/repo/migrations/20261129100000_drop_notes_path_keys_drops.exs"

  @unkeyed "SELECT count(*) FROM notes WHERE deleted_at IS NULL AND kind = 'note' " <>
             "AND name_key IS NULL"

  # The ledgers that make every live note findable by name: the S2 name fill,
  # the S6 1b root folder references and the legacy notes' `name_key` fill.
  @prior for m <- [NoteName, RootRefs, NoteNameKey], do: {m.name(), m.version()}

  @doc "The `{name, version}` ledgers the drop waits for (see the moduledoc)."
  @spec prior() :: [{String.t(), pos_integer()}]
  def prior, do: @prior

  # Release O (0.101.0) stops reading the four columns, but misses
  # NULL-`name_key` notes and keyless MCP reads; 0.101.1 (Engram#2741,
  # Engram#2745) is the first safe rollback target past the drop.
  @reads_release "release-v0.101.1"

  @doc "The first release that reads none of the dropped columns (see the moduledoc)."
  @spec reads_release() :: String.t()
  def reads_release, do: @reads_release

  @doc "The ledger name."
  def name, do: "notes_path_contract"

  @doc "The step, for `Engram.Release.boot_steps/0`."
  @spec step() :: BootStep.t()
  def step do
    %BootStep{name: name(), version: 1, flag: :notes_path_contract, apply: &contract/1}
  end

  @doc "The DDL, in order (the drops migration's `@statements`)."
  @spec statements() :: [String.t(), ...]
  def statements, do: BootStep.migration_statements(@migration_file)

  defp contract(session) do
    with :ok <- floor(),
         :ok <- prior_ledgers(session),
         :ok <- name_guard(session),
         :ok <- all_keyed(session) do
      {ddl, [columns]} = Enum.split(statements(), -1)
      with :ok <- BootStep.exec(session, ddl), do: drop_columns(session, columns)
    end
  end

  @alter_attempts 3
  @alter_backoff_ms 250

  @doc false
  # The column ALTER, last: it needs ACCESS EXCLUSIVE on a hot table, so a
  # `lock_timeout` (5 s) is retried, up to 3 attempts with
  # a growing pause, inside the boot budget (`BootStep.query/4` refuses a
  # statement once it is spent). Left deferred, the index drops have run
  # and `Engram.Notes.PathWrites.contracted?/0` already answers true.
  @spec drop_columns(BootStep.session(), String.t(), pos_integer()) :: :ok | {:defer, term()}
  def drop_columns(session, sql, attempt \\ 1) do
    case BootStep.query(session, sql) do
      {:ok, _} ->
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}}
      when attempt < @alter_attempts ->
        Logger.warning(
          "notes_path_contract column drop lock timeout attempt=#{attempt}; retrying",
          Metadata.with_category(:warning, :boot, migration: name())
        )

        Process.sleep(@alter_backoff_ms * attempt)
        drop_columns(session, sql, attempt + 1)

      {:error, e} ->
        {:defer, e}
    end
  end

  # Every install, a fresh one included: the running release's rollback
  # target may read the columns.
  # `:contract_floors` (test config only): `:hold` keeps the drop waiting
  # (config/test.exs: `mix test`'s pre-suite migrate never contracts the
  # shared test DB), `:assume` is for tests that run the drop itself.
  defp floor do
    case Application.get_env(:engram, :contract_floors, :enforce) do
      :assume -> :ok
      :hold -> deferred("floor_held")
      :enforce -> if Floor.at_least?(@reads_release), do: :ok, else: waiting_floor()
    end
  end

  defp waiting_floor do
    Logger.warning(
      "notes_path_contract floor=#{Floor.tag()} below #{@reads_release}; the drop waits for it",
      Metadata.with_category(:warning, :boot, migration: name())
    )

    {:defer, "floor_below=#{@reads_release}"}
  end

  # SaaS has both done. Any install that has not keeps N's stored-key
  # reads in release O, a fresh one included until its runner closes them.
  defp prior_ledgers(_session) do
    case for {n, v} <- @prior, not DataMigrations.done?(n, v), do: n do
      [] -> :ok
      open -> deferred("ledgers_open=#{Enum.join(open, ",")}")
    end
  end

  defp name_guard(session) do
    case BootStep.index_state(session, NotesPathExpand.unique_index()) do
      :valid -> :ok
      state -> deferred("name_guard=#{state}")
    end
  end

  # A warning: the install is not ready yet (a self-host with the guard's
  # flag off, a backfill still running), not broken.
  defp deferred(reason) do
    Logger.warning(
      "notes_path_contract #{reason}; the drop waits for it",
      Metadata.with_category(:warning, :boot, migration: name())
    )

    {:defer, reason}
  end

  defp all_keyed(session) do
    case NotesPathExpand.count(session, @unkeyed) do
      {:ok, 0} -> :ok
      {:ok, n} -> waiting("unkeyed=#{n}")
      {:error, e} -> {:defer, e}
    end
  end

  # An error line (alertable): the drop waits until the cause is fixed, and
  # the ledger stays open.
  defp waiting(reason) do
    Logger.error(
      "notes_path_contract #{reason}; the drop waits for it",
      Metadata.with_category(:error, :boot, migration: name())
    )

    {:defer, reason}
  end
end
