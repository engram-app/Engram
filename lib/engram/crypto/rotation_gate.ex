defmodule Engram.Crypto.RotationGate do
  @moduledoc """
  T3.7 — gate for per-user operations that must NOT run while a DEK
  rotation holds the user's lock.

  The `RotationLockCheck` plug already gates REST routes. This helper
  is for the other write paths — Phoenix channels and Oban workers —
  that don't pass through the plug pipeline.

  ## Usage

      case Engram.Crypto.RotationGate.check(user_id) do
        :ok -> proceed_with_write(...)
        {:error, :rotation_in_progress} -> back_off(...)
      end

  Or, when you have the user struct already loaded (e.g., from
  `socket.assigns.current_user`), pass it directly to skip the DB
  round-trip:

      Engram.Crypto.RotationGate.check_user(%User{} = user)

  Caveat: a user struct loaded BEFORE rotation begins will say
  `dek_rotation_locked_at: nil`. For correctness in long-lived
  contexts (open WebSocket sockets, Oban jobs that may have been
  enqueued seconds before lock acquire), prefer `check/1` which
  re-reads the user row.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.Repo

  @doc """
  Reads the lock fresh. With `share_lock: true` (inside a transaction) the
  user row is also held `FOR SHARE` until commit: `RotationLock.acquire/2`
  updates that row, so a rotation starting after this check waits for the
  caller's write to commit, and its sweep then sees the row. Without it, a
  write that passed the check can still commit after the sweep went by.

  With `dek_version: v`, also refuses when `users.dek_version` is no longer
  `v`: a rotation that started AND finished after the caller read its DEK
  leaves the lock clear, and only the version shows the key moved. Read `v`
  with `dek_version/1` BEFORE deriving anything from the DEK.

  With `repo: r`, the read (and its `FOR SHARE`) runs on that repo, so a
  caller writing through the maintenance pool holds the share lock on the
  connection that writes, not on another one.
  """
  @spec check(Ecto.UUID.t(), keyword()) ::
          :ok | {:error, :rotation_in_progress | :user_not_found}
  def check(user_id, opts \\ []) when is_binary(user_id) do
    # Select `{id, locked_at}` so we can distinguish "user not found" (nil)
    # from "user found, lock nil" ({id, nil}).
    query =
      from(u in User,
        where: u.id == ^user_id,
        select: {u.id, u.dek_rotation_locked_at, u.dek_version}
      )

    query = if opts[:share_lock], do: from(u in query, lock: "FOR SHARE"), else: query

    case Keyword.get(opts, :repo, Repo).one(query, skip_tenant_check: true) do
      nil -> {:error, :user_not_found}
      {_id, %DateTime{}, _version} -> {:error, :rotation_in_progress}
      {_id, nil, version} -> same_version(opts, version)
    end
  end

  @doc """
  Run `fun` with every top-level `Repo.with_tenant/2` it opens refusing a
  user whose DEK rotation is locked: the transaction's own `tenant_enter`
  reads the lock (no extra round trip) and raises
  `Engram.Crypto.RotationInProgressError` before the block runs, so nothing is
  written. Called inside a tenant transaction (whose re-entrant blocks run
  no tenant_enter) it reads the lock once up front instead.

  A write that passed holds a shared lock on the user until its transaction
  ends, and a rotation starts only once it holds that lock alone, so no write
  can commit behind the sweeps. It is an advisory lock: it writes nothing and
  does not touch the user's row.

  Refuses too when the key moved after `fun` loaded it (`key_loaded/2`): a
  rotation that started and finished in between leaves no lock to see.
  """
  @spec gated((-> result)) :: result when result: term()
  def gated(fun) when is_function(fun, 0) do
    previous = Process.put(:engram_write_gate, true)

    try do
      tenant = Process.get(:engram_tenant)

      if tenant && Repo.in_transaction?() && !Process.get(:engram_dek_gate) do
        %{rows: [row]} =
          Repo.query!("SELECT open, locked, generation FROM dek_write_gate($1::uuid)", [
            Ecto.UUID.dump!(tenant)
          ])

        entered!(tenant, row)
      end

      fun.()
    after
      unless previous, do: close()
    end
  end

  @doc """
  `gated/1` for a unit of work that waits the rotation out: a refused write
  answers `{:error, :rotation_in_progress}`. A job wraps its whole run in it:
  one check at the start says nothing about a rotation that starts later. What
  committed before the refusal stays, so the run must be safe to repeat.
  """
  @spec run((-> result)) :: result | {:error, :rotation_in_progress} when result: term()
  def run(fun) do
    gated(fun)
  rescue
    Engram.Crypto.RotationInProgressError -> {:error, :rotation_in_progress}
  end

  @doc "`run/1` as a job's result: a refusal, `fun`'s own included, snoozes it."
  @spec run_job((-> result), pos_integer()) :: result | {:snooze, pos_integer()}
        when result: term()
  def run_job(fun, snooze_s \\ 60) do
    case run(fun) do
      {:error, :rotation_in_progress} -> {:snooze, snooze_s}
      result -> result
    end
  end

  @doc "Ends the gate of a unit of work, and forgets the keys it loaded."
  @spec close() :: :ok
  def close do
    Process.delete(:engram_write_gate)
    Process.delete(:engram_dek_loaded)
    :ok
  end

  @doc false
  # `dek_write_gate`'s row, right after the transaction took the lock.
  @spec entered!(Ecto.UUID.t(), [term()]) :: :ok
  # No such user: nothing to rotate, and the write fails or misses on its own.
  def entered!(_user_id, [_open, _locked, nil]), do: :ok

  def entered!(user_id, [open, locked, generation]) do
    # Not open: a rotation is taking the lock.
    if locked || !open, do: refuse!()

    case Process.get(:engram_dek_loaded) do
      %{^user_id => loaded} when loaded != generation -> key_moved!(user_id)
      _ -> :ok
    end

    Process.put(:engram_dek_gate, {user_id, generation})
    :ok
  end

  @doc false
  # `Crypto.get_dek/1` handed out a key of this generation. The lock keeps the
  # generation still while the transaction is open, so each side compares once.
  @spec key_loaded(Ecto.UUID.t(), pos_integer()) :: :ok
  def key_loaded(user_id, generation) do
    if Process.get(:engram_write_gate) do
      case Process.get(:engram_dek_gate) do
        {^user_id, current} when current != generation -> key_moved!(user_id)
        _ -> :ok
      end

      loaded = Process.get(:engram_dek_loaded, %{})

      # Two generations in one unit of work: what the first one sealed is old.
      if Map.get(loaded, user_id, generation) != generation, do: key_moved!(user_id)
      Process.put(:engram_dek_loaded, Map.put(loaded, user_id, generation))
    end

    :ok
  end

  # The next attempt loads the key again.
  @spec key_moved!(Ecto.UUID.t()) :: no_return()
  defp key_moved!(user_id) do
    Engram.Crypto.DekCache.invalidate(user_id)
    refuse!()
  end

  @spec refuse!() :: no_return()
  defp refuse! do
    Process.delete(:engram_dek_loaded)
    raise Engram.Crypto.RotationInProgressError
  end

  @doc """
  The key of the user's write lock: gated writes hold it shared, a starting
  rotation alone (`Engram.Crypto.RotationLock.acquire/3`). `dek_write_gate`
  builds the same one.
  """
  @spec write_lock_id(Ecto.UUID.t()) :: String.t()
  def write_lock_id(user_id), do: "dek_writes:" <> user_id

  @doc """
  Run `fun` with `gated/1`'s (or `RotationLockCheck`'s) write gate lifted, for
  cleanup that must still run after the gate refused the write, such as
  checking whether a just-stored blob is referenced before deleting it.
  """
  @spec ungated((-> result)) :: result when result: term()
  def ungated(fun) when is_function(fun, 0) do
    previous = Process.delete(:engram_write_gate)

    try do
      fun.()
    after
      if previous, do: Process.put(:engram_write_gate, previous)
    end
  end

  defp same_version(opts, version) do
    case Keyword.fetch(opts, :dek_version) do
      {:ok, expected} when expected != version -> {:error, :rotation_in_progress}
      _ -> :ok
    end
  end

  @doc "`users.dek_version`, read fresh (bumped by every DEK rotation)."
  @spec dek_version(Ecto.UUID.t()) :: integer() | nil
  def dek_version(user_id) when is_binary(user_id) do
    Repo.one(from(u in User, where: u.id == ^user_id, select: u.dek_version),
      skip_tenant_check: true
    )
  end

  @spec check_user(User.t()) :: :ok | {:error, :rotation_in_progress}
  def check_user(%User{dek_rotation_locked_at: %DateTime{}}), do: {:error, :rotation_in_progress}
  def check_user(%User{}), do: :ok
end
