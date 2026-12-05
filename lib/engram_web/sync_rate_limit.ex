defmodule EngramWeb.SyncRateLimit do
  @moduledoc """
  The per-device and per-account sync budgets the CRDT socket charges each
  frame, shared with the REST endpoints that do the same work (notes
  batch-delete), so a client cannot double its budget by switching transport.

  Two buckets, both must allow:

    1. per device, `<class>:<user_id>:<device>`. The `user_id` prefix is
       server-derived, so a client-supplied device id only refines within its
       own tenant: it can never collide with another user's bucket.
    2. per account, `<class>:acct:<user_id>` at `@account_multiplier` times the
       limit, so forging device ids or opening many sockets cannot multiply the
       budget without bound.

  Per device is checked first, so a device already over its own budget does
  not also spend from the account ceiling.
  """

  # 240 frames / 10 s is about 24 msg/s sustained: well above human typing with
  # a 2 s client debounce, low enough to stop scripted floods.
  @msg_limit 240
  @scale_ms 10_000

  # Handshake (STEP1/STEP2) budget, separate from @msg_limit so connect-time
  # enrollment (one STEP1 per note) can never starve edit frames (the
  # 2026-07-07 incident trigger on a ~230-note vault). 2400/10s enrolls a
  # 2400-note vault inside one window; bounded, not exempt.
  @hs_limit 2400

  # REST `POST /api/notes` per user, two fixed windows that must both allow
  # (Hammer has no token bucket). The burst limit is the `rest_writes_per_min`
  # limit key (default 300, see `Engram.Billing.LimitKeys`); the sustained
  # window allows twice it per 10 min. Measured 2026-11-18: before the
  # one-user flood (~10/s for 24 h, 300k writes) the WHOLE fleet's
  # `POST /api/notes` peaked at 0.007/s over 5 min (sync runs over CRDT
  # sockets; REST carries canvases and oversized notes). The plugin fails a
  # note push on 429 (only attachments defer), so a first sync must fit the
  # burst: at 300/min a 10/s loop is refused after 30 s, then held to 1/s.
  @rest_write_burst_ms 60_000
  @rest_write_sustained_ms 600_000
  @rest_write_sustained_factor 2

  # Account-wide ceiling = limit x this: "up to ten busy devices per account".
  @account_multiplier 10

  # Per-vault note CREATES over the socket (`crdt_create` that makes a row),
  # two fixed windows that must both allow, like the REST write budget.
  # A RUNAWAY guard, not a throttle: a first sync is where users decide to
  # buy, so a normal one must never wait on it. Measured prod 2026-11-30: a
  # 1,626-file first sync peaked at ~1,050 creates in one minute and ~1,450
  # in two. 2,000/min clears that peak with room. 20,000 per 10 minutes lets
  # a large vault hold that peak for the whole window (10,500 creates) with
  # room, and stops a client that creates notes in a loop for longer than
  # that. Below 10x the measured peak minute it would refuse a normal first
  # sync of a 10k+ note vault.
  @create_burst 2_000
  @create_burst_ms 60_000
  @create_sustained_factor 10
  @create_sustained_ms 600_000
  # Creates in the current 10-minute window after which a vault is
  # bulk-creating (a first sync, an import), not a person making notes. Its
  # jobs then rank behind live writes: ORDER only, never a slower lane. With
  # nothing else waiting they run at once, at full worker capacity.
  @create_bulk_after 30

  @type class :: :handshake | :edit
  @type create_lane :: :live | :bulk

  @doc """
  Charges `increment` units of `class` to the device and account buckets.
  `device` is the client's device id, or nil (one shared bucket per user).
  A refusal carries the ms until the refusing bucket frees, for `retry-after`.
  """
  @spec check(Ecto.UUID.t(), String.t() | nil, class(), pos_integer()) ::
          :ok | {:error, {:rate_limited, non_neg_integer()}}
  def check(user_id, device, class, increment \\ 1) do
    {prefix, limit} =
      case class do
        :handshake -> {"crdt_hs", hs_limit()}
        :edit -> {"crdt_msg", msg_limit()}
      end

    with {:allow, _} <- hit("#{prefix}:#{user_id}:#{device || "u"}", limit, increment),
         {:allow, _} <- hit("#{prefix}:acct:#{user_id}", limit * @account_multiplier, increment) do
      :ok
    else
      {:deny, retry_after_ms} -> {:error, {:rate_limited, retry_after_ms}}
    end
  end

  @doc """
  Charges one REST note write by `user` to the burst and sustained windows
  (`rest_write_limits/1`). Per user, not per device: a client-supplied device
  id must not multiply it. A refusal carries the ms until the refusing window
  frees. No limit (enforcement off, or a `-1` override) charges nothing.
  """
  @spec check_rest_write(%{required(:id) => Ecto.UUID.t(), optional(any()) => any()}) ::
          :ok | {:error, {:rate_limited, non_neg_integer()}}
  def check_rest_write(%{id: user_id} = user) do
    case rest_write_limits(user) do
      nil ->
        :ok

      {burst, sustained} ->
        hit_both(
          "rest_write:#{user_id}",
          "rest_write_10m:#{user_id}",
          burst,
          sustained,
          :rest_write
        )
    end
  end

  @doc """
  Whether `vault_id` may create one more note now, WITHOUT spending: a
  `crdt_create` is only a create once the write says so, so the caller
  charges `charge_vault_create/1` after a row was made. A rename or move
  through the same frame never spends.

  `{:ok, :bulk}` once the vault has created `vault_create_bulk_after/0` notes
  in the current sustained window: its writes' jobs go behind every live
  write (`Engram.Workers.EmbedNote.priority_for/2`). A refusal carries the ms
  until the exhausted window frees, for the client's wait.

  Peek then charge is not atomic, so concurrent creates can overshoot by the
  number in flight; like every limiter here, it errs permissive.
  """
  @spec admit_vault_create(Ecto.UUID.t()) ::
          {:ok, create_lane()} | {:error, {:rate_limited, pos_integer()}}
  def admit_vault_create(vault_id) do
    {{burst, burst_ms}, {sustained, sustained_ms}} = vault_create_limits()
    sustained_left = sustained_left(vault_id)

    cond do
      EngramWeb.RateLimiter.peek(create_key(:burst, vault_id), burst_ms, burst) == 0 ->
        {:error, {:rate_limited, EngramWeb.RateLimiter.window_reset_ms(burst_ms)}}

      sustained_left == 0 ->
        {:error, {:rate_limited, EngramWeb.RateLimiter.window_reset_ms(sustained_ms)}}

      true ->
        {:ok, lane(sustained, sustained_left)}
    end
  end

  @doc """
  The lane `vault_id`'s writes take right now, without spending:
  `admit_vault_create/1`'s, minus its refusal. For a write that is not a
  create but cannot tell a person from a bulk push on its own: a CRDT
  checkpoint of a never-embedded note is a person typing into a new note,
  unless the vault is bulk-creating (a first sync sends some bodies after
  their create, through the room).
  """
  @spec vault_lane(Ecto.UUID.t()) :: create_lane()
  def vault_lane(vault_id) do
    {_burst, {sustained, _ms}} = vault_create_limits()
    lane(sustained, sustained_left(vault_id))
  end

  defp sustained_left(vault_id) do
    {_burst, {sustained, sustained_ms}} = vault_create_limits()
    EngramWeb.RateLimiter.peek(create_key(:sustained, vault_id), sustained_ms, sustained)
  end

  defp lane(sustained, sustained_left) do
    if sustained - sustained_left >= vault_create_bulk_after(), do: :bulk, else: :live
  end

  @doc "Spends one create of `vault_id`'s budget (see `admit_vault_create/1`)."
  @spec charge_vault_create(Ecto.UUID.t()) :: :ok
  def charge_vault_create(vault_id) do
    {burst, sustained} = vault_create_limits()
    # Admitted already: a deny here is only a concurrent create's overshoot.
    _ =
      hit_both(
        create_key(:burst, vault_id),
        create_key(:sustained, vault_id),
        burst,
        sustained,
        :vault_create
      )

    :ok
  end

  @doc "Creates a vault makes in one sustained window before it is bulk-creating."
  # No `@spec`: the body is a constant, so pos_integer() is a dialyzer
  # `contract_supertype` (as `Engram.Jobs.retention_seconds/0`).
  def vault_create_bulk_after, do: @create_bulk_after

  # The burst limit is overridable for unit tests and CI/E2E stacks
  # (VAULT_CREATE_RATE_LIMIT_OVERRIDE, CI-gated, see Engram.RuntimeConfig);
  # the sustained window follows it.
  defp vault_create_limits do
    burst = Application.get_env(:engram, :vault_create_rate_limit_override) || @create_burst
    {{burst, @create_burst_ms}, {@create_sustained_factor * burst, @create_sustained_ms}}
  end

  defp create_key(:burst, vault_id), do: "vault_create:#{vault_id}"
  defp create_key(:sustained, vault_id), do: "vault_create_10m:#{vault_id}"

  # Both fixed windows must allow (Hammer has no token bucket); the burst
  # window is checked first so a refused burst does not spend sustained budget.
  defp hit_both(burst_key, sustained_key, {burst, burst_ms}, {sustained, sustained_ms}, purpose) do
    with {:allow, _} <- EngramWeb.RateLimiter.hit(burst_key, burst_ms, burst, purpose),
         {:allow, _} <- EngramWeb.RateLimiter.hit(sustained_key, sustained_ms, sustained, purpose) do
      :ok
    else
      {:deny, retry_after_ms} -> {:error, {:rate_limited, retry_after_ms}}
    end
  end

  @doc "`user`'s REST write windows, `{{burst, ms}, {sustained, ms}}`, or nil (none)."
  def rest_write_limits(user) do
    case Engram.Billing.cap(user, :rest_writes_per_min) do
      nil ->
        nil

      n ->
        {{n, @rest_write_burst_ms}, {@rest_write_sustained_factor * n, @rest_write_sustained_ms}}
    end
  end

  defp hit(key, limit, increment),
    do: EngramWeb.RateLimiter.hit(key, @scale_ms, limit, :other, increment)

  # Both limits are overridable via app env (a cached ETS read, so per-message
  # cheap). Two writers set it, never prod:
  #   - unit tests: Application.put_env(:engram, :crdt_msg_rate_limit_override, n)
  #     so a test need not push 241 frames.
  #   - CI/E2E release stacks: config/runtime.exs sets it from the CI-gated
  #     CRDT_*_RATE_LIMIT_OVERRIDE env (Engram.RuntimeConfig), because the
  #     harness's compressed workload legitimately exceeds the per-account budget.
  # Prod never sets either, so the constant applies there and the limiter stays
  # un-weakenable in production. `||`, not `get_env/3`'s default: a test
  # restoring an unset override leaves the key set to nil.
  defp msg_limit, do: Application.get_env(:engram, :crdt_msg_rate_limit_override) || @msg_limit
  defp hs_limit, do: Application.get_env(:engram, :crdt_hs_rate_limit_override) || @hs_limit
end
