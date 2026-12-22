defmodule Engram.RotationRace do
  @moduledoc """
  Starts a key rotation in the gap an unlocked check leaves (#3198): after the
  writer read that nobody is rotating, before its first write.

  `lock_after_check/2` sets the lock right after the calling process's `n`-th
  read of the user's lock column. A read inside a transaction sets it once the
  next transaction begins, before that one's opening statement: a rotation
  cannot start while a gated write is open, only between two of them.
  """
  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.Repo

  def lock!(user) do
    {1, _} =
      Repo.update_all(
        from(u in User, where: u.id == ^user.id),
        [set: [dek_rotation_locked_at: DateTime.utc_now()]],
        skip_tenant_check: true
      )

    :ok
  end

  @doc "Returns a function that says whether the lock was set."
  def lock_after_check(user, n \\ 1) do
    test = self()
    left = :counters.new(1, [])
    :counters.put(left, 1, n)
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:engram, :repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if self() == test and :counters.get(left, 1) >= 0 do
          if query =~ ~r/^SELECT.*dek_rotation_locked_at/s, do: :counters.sub(left, 1, 1)

          if :counters.get(left, 1) <= 0 and (query == "begin" or not Repo.in_transaction?()) do
            :counters.put(left, 1, -1)
            lock!(user)
          end
        end
      end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
    fn -> :counters.get(left, 1) == -1 end
  end
end
