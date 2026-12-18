# A deliberate copy of bounded_index_build.exs (Engram.Repo.Migrations.
# BoundedIndexBuild) plus the UNIQUE form in `create/1`. Not a delegation:
# the `migrations-immutable` CI guard forbids editing that shipped helper,
# and the N-1 gate runs new migrations against the previous tree's copy of
# it. A fix to the shared logic (budget, lock poll, INVALID drop) must go
# into both files until the two are merged when migrations are squashed.
defmodule Engram.Repo.Migrations.BoundedIndexBuildV2 do
  @moduledoc """
  `BoundedIndexBuild` (bounded_index_build.exs) plus UNIQUE builds. That
  file is frozen (applied migrations require it, and the N-1 gate runs a
  new migration against the PREVIOUS tree's copy of it), so the one new
  behaviour lives here. Every rule is the same and is explained there and
  in 20261112100000: one pinned connection checked out for at most
  `checkout_ms`, `statement_timeout` set before each statement to what is
  left of that budget less a 5 s margin (raise under a 10 s floor), a
  polled session advisory lock per migration, an INVALID leftover dropped
  and each index built IF NOT EXISTS, so a rerun needs no operator step.
  No `lock_timeout`: a CONCURRENTLY build blocks no DML, and its waits on
  older transactions are bounded by the budget alone.

  An index is `{name, spec}` (`CREATE INDEX`) or `{name, spec, :unique}`
  (`CREATE UNIQUE INDEX`). Use `:unique` only where a constraint already
  holds the same key columns (the expand half of a key swap): a unique
  build that fails leaves an INVALID index that still checks uniqueness on
  every write until the next boot drops it, which is then no new check.

  Shared through `Code.require_file("bounded_index_build_v2.exs",
  __DIR__)`, not `lib/`, for the reason in lock_timeout_retry.exs. Frozen
  once a merged migration requires it: change behaviour in a new file.
  """

  @margin_ms 5_000
  @min_statement_ms 10_000
  @lock_poll_ms 1_000

  @doc """
  Builds `indexes` on `repo`. `opts`: `:lock_key` (integer, unique per
  migration), `:checkout_ms` (default 110_000) and `:label` (for the floor
  error).
  """
  def build!(repo, indexes, opts) do
    checkout_ms = Keyword.get(opts, :checkout_ms, 110_000)

    budget = %{
      deadline: System.monotonic_time(:millisecond) + checkout_ms,
      checkout_ms: checkout_ms,
      label: Keyword.fetch!(opts, :label)
    }

    lock_key = Keyword.fetch!(opts, :lock_key)

    repo.checkout(
      fn ->
        lock!(repo, budget, lock_key)

        try do
          for index <- indexes do
            {name, sql} = create(index)

            if invalid?(repo, name),
              do: bounded!(repo, budget, "DROP INDEX CONCURRENTLY IF EXISTS #{name}")

            bounded!(repo, budget, sql)
          end
        after
          repo.query!("RESET statement_timeout")
          repo.query!("SELECT pg_advisory_unlock($1)", [lock_key], log: false)
        end
      end,
      timeout: checkout_ms
    )
  end

  defp create({name, spec}),
    do: {name, "CREATE INDEX CONCURRENTLY IF NOT EXISTS #{name} #{spec}"}

  defp create({name, spec, :unique}),
    do: {name, "CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS #{name} #{spec}"}

  defp invalid?(repo, name) do
    %{rows: rows} =
      repo.query!(
        "SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid " <>
          "WHERE c.relname = $1 AND NOT i.indisvalid",
        [name],
        log: false
      )

    rows != []
  end

  defp bounded!(repo, budget, sql) do
    repo.query!("SET statement_timeout = #{left!(budget)}")
    repo.query!(sql, [], timeout: :infinity)
  end

  defp lock!(repo, budget, lock_key) do
    _ = left!(budget)

    case repo.query!("SELECT pg_try_advisory_lock($1)", [lock_key], log: false) do
      %{rows: [[true]]} ->
        :ok

      _ ->
        Process.sleep(@lock_poll_ms)
        lock!(repo, budget, lock_key)
    end
  end

  defp left!(%{deadline: deadline, checkout_ms: checkout_ms, label: label}) do
    left = deadline - System.monotonic_time(:millisecond) - @margin_ms

    if left < @min_statement_ms,
      do:
        raise(
          "#{label}: #{left} ms left of the #{checkout_ms} ms budget, under the " <>
            "#{@min_statement_ms} ms floor; the next boot retries"
        )

    left
  end
end
