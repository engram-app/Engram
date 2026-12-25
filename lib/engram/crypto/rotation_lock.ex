defmodule Engram.Crypto.RotationLock do
  @moduledoc """
  Starts, resumes and finishes one user's key rotation, and holds the user
  locked in between.

      acquire(user_id, sealed)   # locks the user and saves the new key
      ... rotation work ...
      finish(user_id, slice)     # makes the saved key current, unlocks

  The new key is saved, sealed, before any row is converted, so a run that
  stops can be finished by another one (#3198): `acquire/2` on such a user
  hands back the saved key. `dek_rotation_progress.slice` numbers the runs,
  and only the run holding the current number may finish.

  A run is live while its heartbeat is under 10 minutes old; `hold/3` renews
  it for as long as the run's process lives. `pause/2` clears it, so the next
  run need not wait. A run that only looked dead (its node was cut off from
  the database) cannot write after a takeover: inside `hold/3` every tenant
  transaction first checks that the run still holds the rotation.

  While a key is saved, `dek_rotation_locked_at` holds a date far in the
  future. Releases before this one take over a lock older than 10 minutes,
  and would replace the saved key; they read this one as "in progress".

  A lock WITHOUT a saved key was left by such a release. The rows it
  converted are under a key that is gone, so it is never taken over:
  `{:error, :half_state_pending}`, and an operator restores the snapshot
  (runbook, "Half-state recovery").

  Lock order, for everything that writes the key or the lock: the user row
  `FOR UPDATE`, then the progress row.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts.User
  alias Engram.Attachments.Attachment
  alias Engram.Crypto.{RotationGate, RotationProgress}
  alias Engram.Logger.Metadata
  alias Engram.Notes.Revisions
  alias Engram.Repo

  require Logger

  @stale_after_seconds 10 * 60
  @heartbeat_ms 60_000

  # `dek_rotation_locked_at` while a key is saved (moduledoc).
  @locked_until ~U[9999-12-31 00:00:00.000000Z]

  # Direct-to-S3 attachments (#2896, spec section 4): a deferred rotation
  # starts the drain after this long, and a request older than the cap is
  # ignored (an abandoned rotation must not block direct uploads forever;
  # 16 h is past the slow-failure bound of about 15.5 h).
  @drain_after_seconds 10 * 60
  @drain_cap_seconds 16 * 3600

  @type run :: %{slice: pos_integer(), user: User.t(), cursor: map()}

  @doc """
  Locks the user and saves `sealed`, the new key, or resumes the rotation
  that stopped. `run.user` is the row as committed: its
  `encrypted_dek_pending` is the key to use, which on a resume is not
  `sealed`, and `run.cursor` the position the stopped run saved
  (`save_position!/3`). `sealed` may be nil when a saved key was seen before the call.

  With `sealed` nil it only resumes (`{:error, :nothing_to_resume}`). `on_lock`
  runs in the same transaction, once the lock is taken.

  Waits for pending attachment verifies (#2896): a verify job compares a
  hash made under the current DEK, so a rotation landing under it would
  brand a correct file failed. While the user has any row with
  `verified IS NULL AND storage_key IS NOT NULL` (live or tombstone), the
  acquire returns `{:error, :verify_pending}` (the caller snoozes) after
  committing `dek_rotation_requested_at`, the drain clock
  (`draining?/1`). The user row is locked `FOR UPDATE` before that check,
  so a direct complete holding it `FOR SHARE` either committed its pending
  row first or is refused afterwards. The drift copy check needs the same
  order (`DriftedBody.keep/1` holds the user row).
  """
  @spec acquire(Ecto.UUID.t(), binary() | nil, (-> :ok)) ::
          {:ok, run()}
          | {:error,
             :rotation_in_progress
             | :not_found
             | :half_state_pending
             | :verify_pending
             | :drift_copies_held
             | :nothing_to_resume
             | :writes_running}
  def acquire(user_id, sealed, on_lock \\ fn -> :ok end) when is_binary(user_id) do
    # A refusal is a value, not a rollback: it wrote nothing, or only the
    # drain clock, which must commit.
    {:ok, result} =
      Repo.transaction(fn ->
        result =
          with :ok <- wait_for_writes(user_id) do
            case lock_user(user_id) do
              nil -> {:error, :not_found}
              %User{encrypted_dek_pending: nil} = user -> start(user, sealed)
              %User{} = user -> resume(user)
            end
          end

        if match?({:ok, _}, result), do: :ok = on_lock.()
        result
      end)

    # Post-commit: evict now so cached-user readers on this node do not wait
    # for the NOTIFY. Write gates read the lock fresh (RotationGate.check/1).
    Engram.Accounts.evict_user(user_id)
    result
  end

  @doc """
  Runs `fun`, the sweeps of run `slice`, renewing the heartbeat meanwhile.
  Every tenant transaction this process opens for the user in `fun` calls
  `assert_held!/2` first (`Engram.Repo`), so no sweep can leave it out.

  With `slice_ms`, raises `RotationSliceOverError` once that long has passed
  or this node is stopping (a deploy: the job then ends inside Oban's grace
  and the next node goes on at once), at the start of the first transaction after a saved position: never inside a
  batch, nor between a file's upload and its row. So every slice moves the
  position by at least one batch, however short it is.
  """
  @spec hold(Ecto.UUID.t(), pos_integer(), non_neg_integer() | nil, (-> result)) :: result
        when result: term()
  def hold(user_id, slice, slice_ms \\ nil, fun) do
    deadline = slice_ms && System.monotonic_time(:millisecond) + slice_ms
    beater = start_heartbeat(user_id, slice)
    Process.put(:engram_dek_rotation_run, {user_id, slice})
    Process.put(:engram_dek_rotation_deadline, deadline)

    try do
      fun.()
    after
      Process.delete(:engram_dek_rotation_run)
      Process.delete(:engram_dek_rotation_deadline)
      Process.delete(:engram_dek_rotation_saved)
      stop_heartbeat(beater)
    end
  end

  @doc """
  Saves where run `slice` is, inside the caller's tenant transaction: the one
  that wrote the rows the position covers. Raises `RotationTakenOverError`
  (which undoes those rows) if another run holds the rotation.
  """
  @spec save_position!(Ecto.UUID.t(), pos_integer(), map()) :: :ok
  def save_position!(user_id, slice, %{} = cursor) do
    case Repo.update_all(progress(user_id, slice), set: [cursor: cursor]) do
      {1, _} ->
        Process.put(:engram_dek_rotation_saved, true)
        :ok

      {0, _} ->
        raise Engram.Crypto.RotationTakenOverError
    end
  end

  @doc """
  Saves the nonce of a file's new ciphertext, before the file is replaced in
  place: a run that stops after the upload and before the row's update would
  otherwise leave a file no key opens. One file at a time; every nonce tried
  for it is kept, since an upload given up on can still land.
  """
  @spec save_file_nonce!(Ecto.UUID.t(), pos_integer(), Ecto.UUID.t(), binary()) :: :ok
  def save_file_nonce!(user_id, slice, file_id, nonce) do
    nonces = Enum.map([nonce | file_nonces(user_id, file_id)], &Base.encode64/1)

    case Repo.update_all(progress(user_id, slice),
           set: [file_nonces: %{"id" => file_id, "nonces" => nonces}]
         ) do
      {1, _} -> :ok
      {0, _} -> raise Engram.Crypto.RotationTakenOverError
    end
  end

  @doc "The nonces `save_file_nonce!/4` kept for the file, the last one first."
  @spec file_nonces(Ecto.UUID.t(), Ecto.UUID.t()) :: [binary()]
  def file_nonces(user_id, file_id) do
    case Repo.one(
           from(p in RotationProgress, where: p.user_id == ^user_id, select: p.file_nonces)
         ) do
      %{"id" => ^file_id, "nonces" => nonces} -> Enum.map(nonces, &Base.decode64!/1)
      _ -> []
    end
  end

  @doc """
  Raises `RotationTakenOverError` unless run `slice` holds the rotation, and
  keeps it so until the caller's transaction ends: a takeover locks the user
  row `FOR UPDATE`, which waits for this `FOR KEY SHARE`. Two statements,
  because the second must see what committed while the first waited.
  """
  @spec assert_held!(Ecto.UUID.t(), pos_integer()) :: :ok
  def assert_held!(user_id, slice) do
    _ =
      Repo.one(from(u in User, where: u.id == ^user_id, select: u.id, lock: "FOR KEY SHARE"),
        skip_tenant_check: true
      )

    if not Repo.exists?(progress(user_id, slice)), do: raise(Engram.Crypto.RotationTakenOverError)

    # Only the first transaction after a saved position may end the slice.
    saved? = Process.delete(:engram_dek_rotation_saved)
    deadline = Process.get(:engram_dek_rotation_deadline)

    if saved? && deadline &&
         (System.monotonic_time(:millisecond) >= deadline or Engram.Drainer.draining?()),
       do: raise(Engram.Crypto.RotationSliceOverError)

    :ok
  end

  @doc "Renews run `slice`'s heartbeat. False: the run no longer holds the rotation."
  @spec beat(Ecto.UUID.t(), pos_integer()) :: boolean()
  def beat(user_id, slice) do
    {count, _} =
      Repo.with_tenant!(user_id, fn ->
        Repo.update_all(progress(user_id, slice), set: [heartbeat_at: DateTime.utc_now()])
      end)

    count == 1
  end

  @doc "Whether the user has a rotation that started and is not finished."
  @spec pending?(Ecto.UUID.t()) :: boolean()
  def pending?(user_id) do
    Repo.exists?(from(u in User, where: u.id == ^user_id and not is_nil(u.encrypted_dek_pending)),
      skip_tenant_check: true
    )
  end

  @doc """
  At most `limit` users with an unfinished rotation. Served by the partial
  index `users_dek_pending`, empty but for them.
  """
  @spec pending_user_ids(pos_integer()) :: [Ecto.UUID.t()]
  def pending_user_ids(limit) do
    Repo.all(
      from(u in User, where: not is_nil(u.encrypted_dek_pending), limit: ^limit, select: u.id),
      skip_tenant_check: true
    )
  end

  @doc """
  Says that run `slice` is over and the rotation is not: the next `acquire/2`
  resumes at once. The user stays locked. No-op for a run taken over.
  """
  @spec pause(Ecto.UUID.t(), pos_integer()) :: :ok
  def pause(user_id, slice) do
    Repo.with_tenant!(user_id, fn ->
      Repo.update_all(progress(user_id, slice), set: [heartbeat_at: nil])
    end)

    :ok
  end

  @doc """
  Makes the saved key current and unlocks the user, for run `slice` only.
  `then_fun` runs in the same transaction. Evicts the cached user after it;
  the caller then drops the cached key.
  """
  @spec finish(Ecto.UUID.t(), pos_integer(), pos_integer(), (-> result)) ::
          {:ok, result} | {:error, :rotation_taken_over | {:user_vanished_mid_rotation, binary()}}
        when result: term()
  def finish(user_id, slice, new_dek_version, then_fun) do
    result =
      Repo.transaction(fn ->
        user = lock_user(user_id) || Repo.rollback({:user_vanished_mid_rotation, user_id})

        {mine, _} =
          Repo.with_tenant!(user_id, fn -> Repo.delete_all(progress(user_id, slice)) end)

        if mine == 0 or is_nil(user.encrypted_dek_pending),
          do: Repo.rollback(:rotation_taken_over)

        _ =
          update_user!(user,
            encrypted_dek: user.encrypted_dek_pending,
            encrypted_dek_pending: nil,
            dek_version: new_dek_version,
            dek_generation: user.dek_generation + 1,
            dek_rotation_locked_at: nil
          )

        then_fun.()
      end)

    with {:ok, _} <- result, do: Engram.Accounts.evict_user(user_id)
    result
  end

  @spec locked?(Ecto.UUID.t()) :: boolean()
  def locked?(user_id) when is_binary(user_id) do
    Repo.one(
      from(u in User, where: u.id == ^user_id, select: not is_nil(u.dek_rotation_locked_at)),
      skip_tenant_check: true
    ) || false
  end

  @doc """
  Whether a deferred DEK rotation is draining `user`'s direct uploads: it
  first waited on pending verifies more than 10 minutes ago, and less than
  16 hours ago. Direct start, part-urls and complete then answer 503
  `rotation_in_progress` (a fallback to the server route, which creates no
  pending row), so the pending rows drain and the rotation can start.
  Server-route writes are never refused by it. Read under the users row
  `FOR SHARE` inside a transaction, ordered against `acquire/2`.
  """
  @spec draining?(Ecto.UUID.t(), DateTime.t()) :: boolean()
  def draining?(user_id, now \\ DateTime.utc_now()) when is_binary(user_id) do
    query = from(u in User, where: u.id == ^user_id, select: u.dek_rotation_requested_at)
    query = if Repo.in_transaction?(), do: from(u in query, lock: "FOR SHARE"), else: query

    case Repo.one(query, skip_tenant_check: true) do
      %DateTime{} = at ->
        age = DateTime.diff(now, at, :second)
        age > @drain_after_seconds and age <= @drain_cap_seconds

      nil ->
        false
    end
  end

  # ── private ─────────────────────────────────────────────────────────────

  # Linked, so a killed run (an Oban timeout kills without cleanup) takes its
  # heartbeat with it.
  defp start_heartbeat(user_id, slice) do
    every = Application.get_env(:engram, :dek_rotation_heartbeat_ms, @heartbeat_ms)
    {:ok, pid} = Task.start_link(fn -> heartbeat_loop(user_id, slice, every) end)
    pid
  end

  defp heartbeat_loop(user_id, slice, every) do
    receive do
      :stop -> :ok
    after
      every -> if try_beat(user_id, slice), do: heartbeat_loop(user_id, slice, every)
    end
  end

  # A failed beat must not take the run down: ten in a row have to fail before
  # anyone may take over, and the run then stops at its next transaction.
  defp try_beat(user_id, slice) do
    beat(user_id, slice)
  rescue
    e ->
      Logger.warning(
        "T3.7 rotation heartbeat failed",
        Metadata.with_category(:warning, :crypto,
          user_id: user_id,
          message: Metadata.safe_reason(e)
        )
      )

      true
  end

  # Waits for a beat in flight, which would otherwise land after `pause/2`.
  defp stop_heartbeat(pid) do
    ref = Process.monitor(pid)
    send(pid, :stop)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    end
  end

  @write_wait_ms 5_000

  # Until every write that passed `RotationGate.gated/1` has committed. The
  # waiting request keeps new ones out, so a busy user cannot starve it. Before
  # the user's row: a write may update that row while it holds the lock. In a
  # savepoint, so a timeout leaves the caller's transaction usable.
  defp wait_for_writes(user_id) do
    ms = Application.get_env(:engram, :dek_rotation_write_wait_ms, @write_wait_ms)
    %{rows: [[before]]} = Repo.query!("SELECT current_setting('lock_timeout')")
    _ = Repo.query!("SELECT set_config('lock_timeout', $1, true)", ["#{ms}ms"])

    result =
      Repo.query(
        "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
        [RotationGate.write_lock_id(user_id)],
        mode: :savepoint
      )

    _ = Repo.query!("SELECT set_config('lock_timeout', $1, true)", [before])

    case result do
      {:ok, _} ->
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} ->
        {:error, :writes_running}

      {:error, e} ->
        raise e
    end
  end

  defp lock_user(user_id) do
    Repo.one(from(u in User, where: u.id == ^user_id, lock: "FOR UPDATE"),
      skip_tenant_check: true
    )
  end

  defp progress(user_id, slice),
    do: from(p in RotationProgress, where: p.user_id == ^user_id and p.slice == ^slice)

  defp update_user!(%User{id: user_id} = user, changes) do
    {1, _} =
      from(u in User, where: u.id == ^user_id)
      |> Repo.update_all([set: changes], skip_tenant_check: true)

    struct!(user, changes)
  end

  # Asked to resume only, or the saved key seen before the call is gone: that
  # rotation has finished, and the caller did not ask for another.
  defp start(_user, nil), do: {:error, :nothing_to_resume}

  defp start(%User{dek_rotation_locked_at: %DateTime{} = at}, _sealed),
    do: {:error, if(stale?(at), do: :half_state_pending, else: :rotation_in_progress)}

  defp start(%User{} = user, sealed) do
    cond do
      # History is not converted yet (#1713), and a drift copy may be the only
      # copy of its text (`Engram.Notes.DriftedBody`).
      Repo.with_tenant!(user.id, fn -> Revisions.drift_copies?(user.id) end) ->
        {:error, :drift_copies_held}

      verify_pending?(user.id) ->
        _ = update_user!(user, dek_rotation_requested_at: requested_at(user))
        {:error, :verify_pending}

      true ->
        {:ok, %{slice: 1, user: save_key!(user, sealed), cursor: %{}}}
    end
  end

  defp save_key!(%User{} = user, sealed) do
    Repo.with_tenant!(user.id, fn ->
      Repo.insert!(%RotationProgress{user_id: user.id, heartbeat_at: DateTime.utc_now()})
    end)

    update_user!(user,
      encrypted_dek_pending: sealed,
      dek_generation: user.dek_generation + 1,
      dek_rotation_locked_at: @locked_until,
      dek_rotation_requested_at: nil
    )
  end

  defp resume(%User{id: user_id} = user) do
    taken =
      Repo.with_tenant!(user_id, fn ->
        run =
          Repo.one!(from(p in RotationProgress, where: p.user_id == ^user_id, lock: "FOR UPDATE"))

        if is_nil(run.heartbeat_at) or stale?(run.heartbeat_at) do
          {1, _} =
            Repo.update_all(progress(user_id, run.slice),
              set: [slice: run.slice + 1, heartbeat_at: DateTime.utc_now()]
            )

          %{slice: run.slice + 1, user: user, cursor: run.cursor}
        end
      end)

    if taken, do: {:ok, taken}, else: {:error, :rotation_in_progress}
  end

  # The drain clock is set once and kept, unless older than the cap (an
  # abandoned request), then reset.
  defp requested_at(%User{dek_rotation_requested_at: at}) do
    now = DateTime.utc_now(:microsecond)
    if at && DateTime.diff(now, at, :second) <= @drain_cap_seconds, do: at, else: now
  end

  # MUST be tenant-scoped: `attachments` is FORCE RLS, and an unscoped read is
  # filtered to no row instead of refused, which would let the rotation brand
  # correct files failed (`rotation_lock_rls_test.exs`). Served by `attachments_verify_pending_user`.
  defp verify_pending?(user_id) do
    Repo.with_tenant!(user_id, fn ->
      Repo.exists?(
        from(a in Attachment,
          where: a.user_id == ^user_id and is_nil(a.verified) and not is_nil(a.storage_key)
        )
      )
    end)
  end

  defp stale?(%DateTime{} = at) do
    DateTime.diff(DateTime.utc_now(), at, :second) > @stale_after_seconds
  end
end
