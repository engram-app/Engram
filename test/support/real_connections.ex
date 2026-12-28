defmodule Engram.RealConnections do
  @moduledoc """
  Races on REAL, separately committing connections.

  In the sandbox every process shares one connection inside one transaction,
  so a lock never blocks. A race test instead takes real connections, and gets
  its order from locks, not timing:

      holder = hold(fn -> Repo.query!("SELECT ... FOR UPDATE", [id]) end)
      racer = async(fn -> the_call_under_test() end)
      await_lock_waiters(1)
      release(holder)
      Task.await(racer)

  Rows really commit and outlive the test: delete them in `on_exit`
  (`Engram.CheckpointInterleave.cleanup/1` for a user with notes). Use
  `async: false`.
  """

  import ExUnit.Assertions

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Repo

  @hold_timeout 15_000
  @wait_timeout 10_000

  @doc """
  Checks out a real connection for the calling process: the test, each task it
  starts, and an `on_exit` callback (which runs in its own process). A second
  call in one process is a no-op, as two `on_exit` callbacks share theirs.
  """
  @spec checkout!() :: :ok
  def checkout! do
    case Sandbox.checkout(Repo, sandbox: false) do
      :ok -> :ok
      {:already, :owner} -> :ok
    end
  end

  @doc "`Task.async/1` on its own real connection."
  @spec async((-> result)) :: Task.t() when result: term()
  def async(fun) do
    Task.async(fn ->
      checkout!()
      fun.()
    end)
  end

  @doc """
  Runs `fun` in a transaction of its own that stays open, with the locks it
  took, until `release/1`. `before_commit`, if given, runs in the same
  transaction after the release. Rolls back if never released.
  """
  @spec hold((-> term()), (-> term()) | nil) :: Task.t()
  def hold(fun, before_commit \\ nil) do
    test = self()
    ref = make_ref()

    holder =
      async(fn ->
        Repo.transaction(fn ->
          held = fun.()
          send(test, {ref, :held})

          receive do
            :release -> if before_commit, do: before_commit.(), else: held
          after
            @hold_timeout -> Repo.rollback(:test_timeout)
          end
        end)
      end)

    assert_receive {^ref, :held}, @wait_timeout
    holder
  end

  @doc "Lets a `hold/2` commit, and returns what its last function returned."
  @spec release(Task.t()) :: term()
  def release(holder) do
    send(holder.pid, :release)
    assert {:ok, result} = Task.await(holder, @hold_timeout)
    result
  end

  @doc """
  Waits until at least `n` backends of this database wait on a lock.

  Call it outside a transaction: `pg_stat_activity` is read once per
  transaction, so inside one the count would never change.
  """
  @spec await_lock_waiters(pos_integer()) :: :ok
  def await_lock_waiters(n \\ 1), do: await(n, &lock_waiters/0)

  @doc "How many backends of this database wait on a lock now."
  @spec lock_waiters() :: non_neg_integer()
  def lock_waiters, do: count_waiting("datname = current_database()", [])

  @doc """
  Waits until the backend with this pid (`backend_pid/0`) waits on a lock, for
  a test whose other backends may wait too.
  """
  @spec await_backend_waiting(integer()) :: :ok
  def await_backend_waiting(backend) do
    await(1, fn -> count_waiting("pid = $1", [backend]) end)
  end

  @doc "The Postgres pid of the calling process's connection."
  @spec backend_pid() :: integer()
  def backend_pid do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  @doc """
  For `on_exit`: deletes the committed jobs that name this user. No foreign key
  ties `oban_jobs` to users, and a job left behind fails suites that assert on
  the queue.
  """
  @spec delete_jobs(String.t()) :: :ok
  def delete_jobs(user_id) do
    Repo.query!("DELETE FROM oban_jobs WHERE args->>'user_id' = $1", [user_id])
    :ok
  end

  defp count_waiting(where, params) do
    %{rows: [[n]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND " <> where,
        params
      )

    n
  end

  defp await(n, count, deadline \\ now() + @wait_timeout) do
    waiting = count.()

    cond do
      waiting >= n ->
        :ok

      now() > deadline ->
        flunk("#{waiting} of #{n} backends waited on a lock")

      true ->
        Process.sleep(10)
        await(n, count, deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
