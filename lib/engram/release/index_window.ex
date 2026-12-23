defmodule Engram.Release.IndexWindow do
  @moduledoc """
  The index work of SQL phase 2's W1 window (Engram#3040), as an owner-login
  one-off (`entrypoint.sh index-window`, `Engram.Release.OwnerOneoff`). Never
  a boot step: it runs for minutes, in the quiet window.

  Steps, in order (`step_names/0`):

    * `reindex_c3`: `REINDEX INDEX CONCURRENTLY` of `c3_indexes/0`, one at a
      time. The two `*_link_keys_stale_index`es are bloat around almost no
      entries; each build reads its whole table, too long for a boot step.

    * `index_key_swap`: the `name_terms` and `chunk_points` primary keys move
      onto their covering indexes (`IndexContract.swap_keys/1`, Engram#3045).
      The abort flag is read right before it and does not stop it once it
      runs. A deferred swap is an abort (exit 1); a rerun resumes it.

  `INDEX_WINDOW_STEPS` (comma separated) selects the steps; unselected steps
  never run, and an empty list is a cleanup-only run. Each step has:

    * its own flags-only switch, default OFF. `false` or absent stops it;
    * its own ledger row; `reindex_c3` also one per index
      (`reindex_c3/<index>`), so a rerun resumes after the last finished one.

  `index_window_abort: true` stops every step and wins over the switches. Both
  are read together before each step, before each index and every 10 s during
  a build, where a stop cancels the running statement. An unreadable source
  stops the next index from starting, but not a build already going.

  Each index also needs the repack's disk check first
  (`NotesRepack.ensure_disk/2`, so the task needs `NOTES_REPACK_RDS_INSTANCE`):
  low or unknown free storage stops the run. Its ledger closes only once the
  catalog says the rebuilt index is valid; one that did not shrink is logged
  as a warning (a rerun of an already compact index cannot shrink).

  A REINDEX that dies leaves an INVALID `<index>_ccnew<n>` (or
  `_ccold<n>`, after its swap) that every write still maintains. Each run
  lists the invalid copies first and last (`leftover copies ours=... other=...`)
  and drops only its own: the index's ledger row is opened right before its
  build, so a copy is ours only while that row is open. Any other copy is left
  alone, and that index is not built until someone has looked at it. If the
  first drop fails nothing is built. A run with no steps, before any build,
  therefore changes nothing. The original index stays valid and in use
  throughout.

  The run holds the repack's lock (`NotesRepack.with_lock/2`): it never
  overlaps a repack, and a deploy with pending migrations is refused while it
  runs. Locks on the tables are SHARE UPDATE EXCLUSIVE: reads and writes
  continue, DDL and vacuum wait.
  """

  @behaviour Engram.Release.OwnerOneoff

  alias Engram.DataMigrations
  alias Engram.Logger.Metadata
  alias Engram.Release
  alias Engram.Release.BootStep
  alias Engram.Release.IndexContract
  alias Engram.Release.NotesRepack
  alias Engram.Release.OwnerOneoff

  require Logger

  @c3 "reindex_c3"
  @swap "index_key_swap"
  @version 1
  @c3_indexes ~w(note_attrs_vault_id_key_id_h_index note_links_pkey
                 note_links_source_note_id_position_index note_attrs_pkey
                 note_links_link_keys_stale_index attachments_link_keys_stale_index)
  # Step name to its flag, in run order.
  @steps [{@c3, :reindex_c3}, {@swap, :index_key_swap}]
  @abort_flag :index_window_abort

  @tick_ms 10_000
  # Waiting for older transactions counts as a lock wait. It blocks no app
  # query, so it may be long; the statement cap bounds the whole build.
  @build_lock_ms :timer.minutes(5)
  @build_statement_ms :timer.minutes(30)
  @cleanup_lock_ms :timer.seconds(30)
  # A concurrent drop waits several times, each up to the lock timeout.
  @cleanup_statement_ms :timer.minutes(2)

  @type result :: :done | :skipped | :disabled | {:error, term()}
  @type run_result :: [{String.t(), result()}] | :busy | {:error, term()}

  @doc "The step names, in run order."
  @spec step_names() :: [String.t(), ...]
  def step_names, do: Enum.map(@steps, &elem(&1, 0))

  @doc "The indexes of batch C3."
  @spec c3_indexes() :: [String.t(), ...]
  def c3_indexes, do: @c3_indexes

  @impl OwnerOneoff
  def oneoff(repo) do
    steps =
      "INDEX_WINDOW_STEPS"
      |> System.get_env("")
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)

    result = run(repo, steps: steps)
    code = exit_code(result)
    log(:info, "exit steps=#{Enum.join(steps, ",")} result=#{describe(result)} code=#{code}")
    code
  end

  @doc "0 only when every selected step is done, by this run or an earlier one."
  @spec exit_code(run_result()) :: 0 | 1
  def exit_code(results) when is_list(results),
    do: if(Enum.all?(results, fn {_, r} -> r in [:done, :skipped] end), do: 0, else: 1)

  def exit_code(_busy_or_error), do: 1

  @doc """
  Runs the selected `:steps` in order on `repo` (a migrator-credential repo)
  and stops at the first that does not end done or skipped. Returns
  `[{step, result}]`, `:busy`, or `{:error, reason}` when nothing ran.

  Test seams: `:flag` (1-arity fun of the flag key), `:free_bytes`
  (`NotesRepack.run/2`'s), `:tick_ms`, `:cleanup_lock_ms`,
  `:cleanup_statement_ms`.
  """
  @spec run(module(), keyword()) :: run_result()
  def run(repo, opts) do
    selected = Keyword.fetch!(opts, :steps)

    case selected -- step_names() do
      [] -> NotesRepack.with_lock(repo, fn -> locked_run(repo, selected, opts) end)
      unknown -> abort({:unknown_steps, unknown})
    end
  end

  defp locked_run(repo, selected, opts) do
    with :ok <- cleanup(repo, opts) do
      results = run_steps(repo, selected, opts)
      _ = cleanup(repo, opts)
      results
    end
  after
    repo.query!("RESET lock_timeout")
    repo.query!("RESET statement_timeout")
  end

  defp run_steps(repo, selected, opts) do
    @steps
    |> Enum.filter(fn {name, _} -> name in selected end)
    |> Enum.reduce_while([], fn {name, flag}, acc ->
      result = step(repo, name, flag, opts)
      acc = [{name, result} | acc]
      if result in [:done, :skipped], do: {:cont, acc}, else: {:halt, acc}
    end)
    |> Enum.reverse()
  end

  defp step(repo, name, flag, opts) do
    if DataMigrations.done?(name, @version) do
      log(:info, "#{name} already done")
      :skipped
    else
      case flag(flag, opts) do
        true -> apply_step(repo, name, flag, opts)
        :unreadable -> abort(:flag_unreadable)
        :abort -> abort(:abort_flag)
        _off -> :disabled
      end
    end
  rescue
    e -> abort({:raised, Metadata.safe_reason(e)})
  end

  defp apply_step(repo, @c3, flag, opts) do
    pending =
      Enum.reject(@c3_indexes, &DataMigrations.done?(ledger(&1), @version))

    with :ok <- each_ok(pending, &reindex(repo, &1, flag, opts)) do
      :ok = DataMigrations.mark_done(@c3, @version)
      log(:info, "#{@c3} done")
      :done
    end
  end

  # `step/4` has just read the flags; a running swap reads none.
  defp apply_step(repo, @swap, _flag, _opts) do
    case IndexContract.swap_keys(repo) do
      :ok ->
        :ok = DataMigrations.mark_done(@swap, @version)
        log(:info, "#{@swap} done")
        :done

      {:defer, reason} ->
        abort({:deferred, reason})
    end
  end

  defp each_ok(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp ledger(index), do: "#{@c3}/#{index}"

  defp reindex(repo, index, flag, opts) do
    with {:ok, before} <- existing_size(repo, index),
         :ok <- no_copies(repo, index),
         {:ok, free} <- NotesRepack.ensure_disk(before, opts),
         :ok <- may_start(flag, opts) do
      log(:info, "reindex started index=#{index} bytes=#{before} free_bytes=#{free}")
      build(repo, index, before, flag, opts)
    else
      {:error, reason} -> abort(reason)
    end
  end

  defp build(repo, index, before, flag, opts) do
    started = now()
    # From here on an invalid copy of this index is ours (`cleanup/2`).
    _ = DataMigrations.note_open(ledger(index), @version)
    repo.query!("SET lock_timeout = #{@build_lock_ms}")
    repo.query!("SET statement_timeout = #{@build_statement_ms}")

    with :ok <- watched(repo, "REINDEX INDEX CONCURRENTLY public.#{index}", flag, opts) do
      state = BootStep.index_state(%{repo: repo, deadline: 0}, index)
      bytes = size(repo, index)

      sizes =
        "index=#{index} bytes_before=#{before} bytes_after=#{bytes} " <>
          "elapsed_ms=#{now() - started}"

      case verdict(state, before, bytes) do
        :not_valid ->
          abort({:not_valid, index})

        ok ->
          if ok == :not_smaller, do: log(:warning, "reindex did not shrink #{sizes}")
          :ok = DataMigrations.mark_done(ledger(index), @version)
          log(:info, "reindex done #{sizes}")
      end
    end
  end

  @doc false
  # What the catalog says about a rebuilt index.
  def verdict(:valid, before, bytes) when bytes < before, do: :smaller
  def verdict(:valid, _before, _bytes), do: :not_smaller
  def verdict(_invalid_or_absent, _before, _bytes), do: :not_valid

  defp existing_size(repo, index) do
    case size(repo, index) do
      nil -> {:error, {:missing_index, index}}
      bytes -> {:ok, bytes}
    end
  end

  defp size(repo, index) do
    %{rows: [[bytes]]} =
      repo.query!("SELECT pg_relation_size(to_regclass($1))", ["public." <> index])

    bytes
  end

  # Runs `sql` on this pinned session while a second process reads the flag
  # every tick and cancels the statement when it goes off.
  defp watched(repo, sql, flag, opts) do
    %{rows: [[pid]]} = repo.query!("SELECT pg_backend_pid()")
    ref = make_ref()
    parent = self()

    # Traps exits: a lost cancel session must not take this run down with it.
    watcher =
      Task.async(fn ->
        Process.flag(:trap_exit, true)
        watch(repo, pid, flag, opts, {parent, ref})
      end)

    result = repo.query(sql, [], timeout: :infinity)
    _ = Task.shutdown(watcher, :brutal_kill)

    stop =
      receive do
        {^ref, reason} -> reason
      after
        0 -> nil
      end

    case result do
      {:ok, _} -> :ok
      {:error, _} when stop != nil -> abort(stop)
      {:error, e} -> abort({:sql, Metadata.safe_reason(e)})
    end
  end

  defp watch(repo, pid, flag, opts, {parent, ref} = notify) do
    Process.sleep(Keyword.get(opts, :tick_ms, @tick_ms))

    stop = stop_reason(flag, opts)

    if stop do
      send(parent, {ref, stop})
      if cancel(repo, pid) == :ok, do: :ok, else: watch(repo, pid, flag, opts, notify)
    else
      watch(repo, pid, flag, opts, notify)
    end
  end

  # On a session of its own: the pool's may all be busy. A failure is
  # retried on the next tick.
  defp cancel(repo, pid) do
    Release.with_lock_session(repo.config(), fn conn ->
      _ = Postgrex.query!(conn, "SELECT pg_cancel_backend($1)", [pid])
      :ok
    end)
  rescue
    e -> cancel_failed(e)
  catch
    :exit, reason -> cancel_failed(reason)
  end

  defp cancel_failed(reason) do
    log(:warning, "cancel failed, retrying reason=#{Metadata.safe_reason(reason)}")
    :error
  end

  # Lists the invalid copies of the indexes here and drops those a dead build
  # of this command left behind.
  defp cleanup(repo, opts) do
    statement_ms = Keyword.get(opts, :cleanup_statement_ms, @cleanup_statement_ms)
    repo.query!("SET lock_timeout = #{Keyword.get(opts, :cleanup_lock_ms, @cleanup_lock_ms)}")
    repo.query!("SET statement_timeout = #{statement_ms}")

    {ours, other} =
      @c3_indexes
      |> Enum.flat_map(fn index ->
        ours? = DataMigrations.open?(ledger(index), @version)
        Enum.map(invalid_copies(repo, index), &{ours?, &1})
      end)
      |> Enum.split_with(&elem(&1, 0))

    level = if ours == [] and other == [], do: :info, else: :warning
    log(level, "leftover copies ours=#{names(ours)} other=#{names(other)}")

    for {_, copy} <- ours do
      repo.query!("DROP INDEX CONCURRENTLY IF EXISTS public.#{copy}", [], timeout: :infinity)
      log(:warning, "dropped invalid #{copy}")
    end

    :ok
  rescue
    e -> abort({:cleanup, Metadata.safe_reason(e)})
  end

  defp names([]), do: "none"
  defp names(copies), do: Enum.map_join(copies, ",", &elem(&1, 1))

  # The first cleanup dropped ours, so a copy still here is someone else's.
  # Building now would make it look like ours afterwards.
  defp no_copies(repo, index) do
    case invalid_copies(repo, index) do
      [] -> :ok
      [copy | _] -> {:error, {:copy_not_ours, copy}}
    end
  end

  defp invalid_copies(repo, index) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT c.relname FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        WHERE c.relnamespace = 'public'::regnamespace AND NOT i.indisvalid AND c.relname ~ $1
        """,
        ["^" <> index <> "_cc(new|old)[0-9]*$"]
      )

    List.flatten(rows)
  end

  # Whether the next index may start. Unlike a running build, it needs a
  # readable switch: an abort nobody can read must not start more work.
  defp may_start(key, opts) do
    case flag(key, opts) do
      true -> :ok
      :unreadable -> {:error, :flag_unreadable}
      :abort -> {:error, :abort_flag}
      _off -> {:error, :flag_off}
    end
  end

  # Why a running build must stop, or nil. An unreadable source is no reason.
  defp stop_reason(key, opts) do
    case flag(key, opts) do
      :abort -> :abort_flag
      off when off in [false, :absent] -> :flag_off
      _on_or_unreadable -> nil
    end
  end

  # The step's switch, or `:abort` when the abort flag is on (it wins).
  defp flag(key, opts) do
    keys = [@abort_flag, key]

    {source, [abort, value]} =
      case Keyword.fetch(opts, :flag) do
        {:ok, fun} -> {"opts", Enum.map(keys, fun)}
        :error -> OwnerOneoff.read_flags(keys)
      end

    log(:info, "flags read source=#{source} #{key}=#{value} #{@abort_flag}=#{abort}")
    if abort == true, do: :abort, else: value
  end

  defp abort(reason) do
    log(:error, "aborted reason=#{safe(reason)}")
    {:error, reason}
  end

  defp describe(results) when is_list(results),
    do: Enum.map_join(results, ",", fn {name, r} -> "#{name}:#{describe(r)}" end)

  defp describe({:error, reason}), do: "error:" <> safe(reason)
  defp describe(result), do: to_string(result)

  defp safe({:unknown_steps, names}), do: "unknown_steps #{inspect(names)}"
  defp safe({:deferred, why}), do: "deferred " <> safe(why)
  defp safe(reason), do: NotesRepack.safe(reason)

  defp log(level, msg) do
    Logger.log(
      level,
      "index_window #{msg}",
      Metadata.with_category(level, :boot, migration: "index_window", version: @version)
    )
  end

  defp now, do: System.monotonic_time(:millisecond)
end
