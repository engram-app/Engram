defmodule Engram.Vaults do
  @moduledoc """
  Vaults context — CRUD, registration, and default resolution for vaults.
  All write operations are tenant-scoped via Repo.with_tenant/2.
  """

  import Ecto.Query

  alias Engram.Billing
  alias Engram.Logger.Metadata
  alias Engram.Repo
  alias Engram.Vaults.IndexName
  alias Engram.Vaults.Vault

  @doc """
  Composable tenant-scope query: `Vault` rows owned by the given user (struct
  or bare user id). This predicate IS the multi-tenant isolation boundary —
  vault queries must compose from `scoped/1` (plus `active/1` / `deleted/1`
  for the soft-delete split); `tenant_scope_lint_test.exs` flags hand-inlined
  `user_id == ^` predicates so a dropped clause can't slip in.
  """
  @spec scoped(map() | term()) :: Ecto.Query.t()
  def scoped(%{id: user_id}), do: scoped(user_id)
  def scoped(user_id), do: from(v in Vault, where: v.user_id == ^user_id)

  @doc "Composer: restrict a vault query to non-deleted rows."
  @spec active(Ecto.Queryable.t()) :: Ecto.Query.t()
  def active(query), do: from(v in query, where: is_nil(v.deleted_at))

  @doc "Composer: restrict a vault query to soft-deleted rows."
  @spec deleted(Ecto.Queryable.t()) :: Ecto.Query.t()
  def deleted(query), do: from(v in query, where: not is_nil(v.deleted_at))

  # FTUX vault page subscribes to user channel and waits for this event so
  # it can auto-transition to the dashboard once a vault appears (e.g. the
  # Obsidian plugin creates one via its OAuth flow). Fire-and-forget; if
  # nobody's listening, Phoenix.PubSub drops it.
  defp broadcast_vault_created(user_id, vault) do
    _ =
      EngramWeb.Endpoint.broadcast(
        "user:#{user_id}",
        "vault_created",
        %{vault_id: vault.id, name: vault.name}
      )

    :ok
  end

  # Pricing v2 §J — telemetry-only per-account vault count. Emitted on every
  # vault create/delete so a downstream aggregator can spot Pro-as-team
  # accounts (15+ vaults) as Team-tier launch candidates.
  defp emit_vault_count(user_id, op) do
    count = count_vaults(user_id)

    :telemetry.execute(
      [:engram, :abuse, :vault_count],
      %{count: count},
      %{user_id: user_id, op: op}
    )

    :ok
  end

  # ── Seq allocator ────────────────────────────────────────────────────────────
  #
  # LOCK ORDER (#2159): any transaction that locks both the vault row and
  # attachment (or note) rows takes the VAULT row first. `next_seq!/2` and
  # `next_seq_block!/3` lock it as a side effect of the `change_seq` UPDATE;
  # a writer that must lock content rows BEFORE it knows how many seqs it
  # needs calls `lock_seq!/1` first. Locking rows first and the vault second
  # (as an early batch move did) cycles with every upload and delete, which
  # go vault then row, and Postgres aborts one side with 40P01.

  @doc """
  Allocates the next monotonic change sequence for a vault.

  MUST be called inside the caller's existing `Repo.with_tenant/2`
  transaction so the bump participates in the same atomic unit as the row
  write it stamps (and inherits RLS tenant context). The row-level lock on
  the vault row serializes seq assignment per vault.

  `opts` is passed straight to `Repo.query!/3` (`repo:` picks another
  repo, the caller's transaction's). The batch upsert path passes
  `mode: :savepoint` so a failed bump (e.g. bigint overflow) rolls back to a
  per-statement savepoint instead of poisoning the shared batch transaction.
  """
  # Its own literal statement, not `next_seq_block!(id, 1)`: tests and query
  # budgets locate the single-seq bump by this exact SQL.
  def next_seq!(vault_id, opts \\ []) do
    # `repo:` a caller on another repo (the maintenance repo's heal pass).
    {repo, opts} = Keyword.pop(opts, :repo, Repo)

    %{rows: [[seq]]} =
      repo.query!(
        "UPDATE vaults SET change_seq = change_seq + 1 WHERE id = $1 RETURNING change_seq",
        [Ecto.UUID.dump!(vault_id)],
        opts
      )

    seq
  end

  @doc """
  Gives back `seq`, the one `next_seq!/2` returned last in this transaction,
  when nothing was written under it: a refusal that commits would otherwise
  move the seq the listings' caches and etags key on. The row lock is still
  held, so no other writer has read it; a seq moved again since stays.
  """
  @spec return_seq!(Ecto.UUID.t(), pos_integer()) :: :ok
  def return_seq!(vault_id, seq) do
    _ =
      Repo.query!(
        "UPDATE vaults SET change_seq = change_seq - 1 WHERE id = $1 AND change_seq = $2",
        [Ecto.UUID.dump!(vault_id), seq]
      )

    :ok
  end

  @doc """
  Takes the vault row's seq lock without allocating a seq: the same row lock
  mode (`FOR NO KEY UPDATE`) the `change_seq` UPDATE takes, so a later
  `next_seq!`/`next_seq_block!` in the same transaction re-enters it. Call it
  before locking content rows (see LOCK ORDER above). Same contract: inside
  the caller's `Repo.with_tenant/2` transaction.
  """
  def lock_seq!(vault_id), do: :ok = lock_seq(vault_id)

  @doc """
  `lock_seq!/1` for a caller that may not own the vault: `:none` (nothing
  locked) when the row is not visible to the tenant, instead of raising.
  `repo`: the caller's transaction's, as in `next_seq!/2`.
  """
  @spec lock_seq(Ecto.UUID.t(), module()) :: :ok | :none
  def lock_seq(vault_id, repo \\ Repo) do
    case repo.query!("SELECT 1 FROM vaults WHERE id = $1 FOR NO KEY UPDATE", [
           Ecto.UUID.dump!(vault_id)
         ]) do
      %{num_rows: 1} -> :ok
      %{num_rows: 0} -> :none
    end
  end

  @doc """
  The folder-write lock of `vault_id`: a transaction-scoped advisory lock
  (released at COMMIT or ROLLBACK), taken by a folder rename or batch move
  before it scans. It excludes only `DataMigrations.FolderTable`'s heal
  (`try_folder_write_locks!/2`), so no heal commits between the write's scan
  and its writes; ordinary writers never take it, so neither side blocks them.
  Touches no table: call it in any transaction.
  """
  @spec lock_folder_writes!(Ecto.UUID.t()) :: :ok
  def lock_folder_writes!(vault_id), do: Repo.advisory_lock!(folder_writes_key(vault_id))

  @doc """
  Tries `lock_folder_writes!/1`'s lock on every vault of `user_id`, inside the
  caller's transaction on `repo`, without waiting. Raises `Postgrex.Error`
  (`:lock_not_available`, as `lock_user_vaults_nowait!/2` does) when a folder
  write holds one, so the sweep counts the user blocked and retries.
  """
  @spec try_folder_write_locks!(module(), Ecto.UUID.t()) :: :ok
  def try_folder_write_locks!(repo, user_id) do
    %{rows: rows} =
      repo.query!("SELECT id::text FROM vaults WHERE user_id = $1", [Ecto.UUID.dump!(user_id)])

    if folder_write_locks_free?(repo, List.flatten(rows)),
      do: :ok,
      else:
        raise(Postgrex.Error,
          # 55P03: `lock_not_available`, the SQLSTATE a NOWAIT lock raises.
          postgres: %{code: "55P03", message: "a folder write holds the vault"}
        )
  end

  @doc """
  True when no folder write holds any of `vault_ids` (and the caller now
  holds their folder-write locks to the end of its transaction on `repo`).
  """
  @spec folder_write_locks_free?(module(), [Ecto.UUID.t()]) :: boolean()
  def folder_write_locks_free?(repo, vault_ids),
    do: Repo.try_advisory_locks(repo, Enum.map(vault_ids, &folder_writes_key/1))

  # The ONE key of a vault's folder-write lock, for both sides.
  defp folder_writes_key(vault_id), do: "folder_writes:" <> vault_id

  @doc """
  Takes `FOR KEY SHARE NOWAIT` on every vault row of `user_id`, in id order, or
  raises `Postgrex.Error` (`:lock_not_available`) at once when one is held.

  For a per-user background sweep that inserts rows referencing `vaults`. An
  account delete deletes the vault rows first and the user row second
  (`Accounts.Lifecycle.hard_delete/2`); a sweep that took the user row first
  and the vault row second is the opposite order, which Postgres resolves by
  killing the delete (#2339). Taking the vaults first puts the sweep in the
  delete's order: it never waits on a delete, and a delete that starts after
  waits for the sweep's transaction. Inside the caller's transaction, on the
  repo that will write.
  """
  @spec lock_user_vaults_nowait!(module(), Ecto.UUID.t()) :: :ok
  def lock_user_vaults_nowait!(repo, user_id) do
    repo.query!(
      "SELECT id FROM vaults WHERE user_id = $1 ORDER BY id FOR KEY SHARE NOWAIT",
      [Ecto.UUID.dump!(user_id)]
    )

    :ok
  end

  @doc """
  Allocates `n` contiguous seqs in one statement and returns the LAST of the
  block (`last - n + 1 .. last`). Same contract as `next_seq!/2`: call it
  inside the caller's `Repo.with_tenant/2` write transaction.
  """
  def next_seq_block!(vault_id, n, opts \\ []) when is_integer(n) and n > 0 do
    %{rows: [[seq]]} =
      Repo.query!(
        "UPDATE vaults SET change_seq = change_seq + $2 WHERE id = $1 RETURNING change_seq",
        [Ecto.UUID.dump!(vault_id), n],
        opts
      )

    seq
  end

  @doc """
  Reads the vault's current `change_seq` watermark (read-only).

  Unlike `next_seq!/1` — which the docstring requires callers run inside
  their own `Repo.with_tenant/2` write transaction — this is a standalone
  read, so it sets the tenant itself. The `vaults` table is under FORCE ROW
  LEVEL SECURITY (policy `tenant_isolation_vaults`), so a raw query without
  `app.current_tenant` set would match zero rows. Mirrors `next_seq!/1`'s
  raw-SQL + `Ecto.UUID.dump!/1` access idiom otherwise.
  """
  def current_seq(user_id, vault_id) do
    seq = Repo.with_tenant!(user_id, fn -> raw_current_seq(vault_id) end)

    seq
  end

  @doc """
  The `current_seq/2` query without the `with_tenant/2` wrapper — MUST run
  inside the caller's own `Repo.with_tenant/2` block. Extracted so callers
  that already need a tenant-scoped transaction for other reads (e.g.
  `VaultTreeController`, batching this alongside note/attachment fetches)
  can fold this query in instead of paying for a separate transaction.

  Raw SQL (not an `Ecto.Query`), so `Repo.prepare_query/3`'s structural
  tenant guard — which only hooks `Ecto.Query` operations — can't catch a
  misuse the way it would for a bare Ecto query against a tenant table.
  This explicit check is the substitute for that missing structural net.
  """
  @spec raw_current_seq(term()) :: integer()
  def raw_current_seq(vault_id) do
    if is_nil(Process.get(:engram_tenant)) do
      raise Engram.TenantError,
        message: "Tenant context not set! raw_current_seq/1 must run inside Repo.with_tenant/2."
    end

    %{rows: [[seq]]} =
      Repo.query!(
        "SELECT change_seq FROM vaults WHERE id = $1",
        [Ecto.UUID.dump!(vault_id)]
      )

    seq
  end

  # ── Create (single path) ────────────────────────────────────────────────────

  @doc """
  Creates a vault, keyed by `client_id`. **This is the only way a vault is
  created** — every caller (HTTP, device link, tests) comes through here, so
  the billing check, slug allocation, default-vault rule, encryption
  injection, telemetry, onboarding action and `vault_created` broadcast can
  only be applied one way.

  Idempotent: returns the existing vault if a non-deleted vault with this
  `client_id` already exists for the user. That is the whole point of the
  key — a caller that retries after a timeout resolves to the vault its first
  attempt may already have created, instead of minting a second one.

  `extra_attrs` carries optional columns (e.g. `:description`); `:name`,
  `:client_id`, `:slug`, `:user_id` and `:is_default` are computed here and
  cannot be overridden.

  `opts`: `create?: false` resolves an existing vault only and returns
  `{:error, :create_forbidden}` instead of inserting one (#1869 — a
  vault-restricted credential may fetch, never create).

  Returns:
    {:ok, vault, :created}   — new vault was inserted
    {:ok, vault, :existing}  — matched an existing vault
    {:error, :invalid_client_id}  — client_id is not a non-blank string
    {:error, {:vault_limit_reached, limit, current}}
    {:error, changeset}
  """
  def register_vault(user, name, client_id, extra_attrs \\ %{}, opts \\ [])

  def register_vault(_user, _name, client_id, _extra_attrs, _opts) when not is_binary(client_id),
    do: {:error, :invalid_client_id}

  def register_vault(user, name, client_id, extra_attrs, opts) do
    # A blank client_id cannot serve as this function's idempotency key, and
    # fails in the worst direction: `Vault.changeset/2` casts `:client_id`, so
    # Ecto's default `:empty_values` drops "" and the row stores NULL — which
    # `find_by_client_id/2`'s `client_id == ^""` then never matches. Every
    # retry would mint ANOTHER vault until `vaults_cap` rejected it. Reject it
    # here rather than at the controller so any future caller inherits the
    # guard along with the contract it protects.
    if String.trim(client_id) == "" do
      {:error, :invalid_client_id}
    else
      Engram.Onboarding.log_gate_opening(user, "vault", fn ->
        do_register_vault(user, name, client_id, atomize_keys(extra_attrs), opts)
      end)
    end
  end

  defp do_register_vault(user, name, client_id, extra_attrs, opts) do
    # Ensure user has a DEK before Phase B injection
    with {:ok, user} <- Engram.Crypto.ensure_user_dek(user) do
      Repo.with_tenant(user.id, fn ->
        case find_by_client_id(user.id, client_id) do
          %Vault{} = vault ->
            {:ok, decrypt_vault_if_needed(vault, user), :existing}

          nil ->
            if Keyword.get(opts, :create?, true),
              do: insert_vault(user, name, client_id, extra_attrs),
              else: {:error, :create_forbidden}
        end
      end)
      |> unwrap_register_transaction()
      |> tap(fn
        {:ok, _vault, :created} -> evict_vaults(user.id)
        _ -> :ok
      end)
    end
  end

  # Runs inside the caller's `Repo.with_tenant/2` transaction.
  defp insert_vault(user, name, client_id, extra_attrs) do
    # NOT reordered behind `Billing.limit_enforced?/2` like the other cap checks
    # (#1502). The count has a SECOND consumer here — `is_default: current_count
    # == 0` below — so skipping it when no cap applies would mark every vault as
    # the default and collide on the unique index. The name says "current_count"
    # and reads like limit bookkeeping; it is also a business decision.
    current_count = count_vaults(user.id)

    case Billing.check_limit(user, :vaults_cap, current_count) do
      {:error, :limit_reached} ->
        # Free-tier launch §4.5 — carry the resolved limit + current count back
        # to the controller so the 402 body can populate them. The resolver
        # call here is the same one check_limit already made internally; a
        # second call is cheaper than threading the value out of check_limit
        # (no hot path).
        limit = Billing.effective_limit(user, :vaults_cap)
        {:error, {:vault_limit_reached, limit, current_count}}

      :ok ->
        vault_id = Ecto.UUID.generate()

        attrs =
          extra_attrs
          |> Map.merge(%{
            name: name,
            client_id: client_id,
            user_id: user.id,
            is_default: current_count == 0
          })
          |> put_slug(user, name, vault_id, nil)
          |> inject_name_phase_b(user, vault_id)

        # `mode: :savepoint` is load-bearing, not defensive. The lookup above is
        # a read-then-insert, so two concurrent registers of the same client_id
        # both see `nil` and both insert. The partial unique index on
        # (user_id, client_id) correctly rejects the loser — but a constraint
        # violation ABORTS the surrounding transaction, and without a savepoint
        # to roll back to, `with_tenant`'s role reset then dies with 25P02
        # `in_failed_sql_transaction` and the caller gets a 500. The savepoint
        # keeps the transaction usable so we can turn the loss into the right
        # answer below.
        case insert_racing_default(vault_id, attrs) do
          {:ok, vault} ->
            emit_vault_count(user.id, :created)
            _ = Engram.Onboarding.record_action(user.id, :first_vault_created)
            decrypted = decrypt_vault_if_needed(vault, user)
            broadcast_vault_created(user.id, decrypted)
            {:ok, decrypted, :created}

          {:error, cs} ->
            # Losing the race is not an error: idempotency means resolving to
            # whichever vault won. Re-read rather than inspecting the changeset
            # errors, because BOTH unique constraints here (user_id+client_id
            # and user_id+slug) report on `:user_id`, so the error key cannot
            # tell them apart. A genuine validation failure (blank name) finds
            # nothing and still surfaces as the changeset.
            case find_by_client_id(user.id, client_id) do
              %Vault{} = vault -> {:ok, decrypt_vault_if_needed(vault, user), :existing}
              nil -> {:error, cs}
            end
        end
    end
  end

  # `is_default` comes from a COUNT, so two concurrent first-registrations both
  # compute `true` and the loser trips `vaults_user_id_default_index`. The
  # loser is by definition not the first vault: retry once as non-default.
  defp insert_racing_default(vault_id, attrs) do
    case Repo.insert(Vault.changeset(%Vault{id: vault_id}, attrs), mode: :savepoint) do
      {:error, %Ecto.Changeset{errors: [{:is_default, {_, opts}} | _]}} = err ->
        if opts[:constraint] == :unique,
          do:
            Repo.insert(Vault.changeset(%Vault{id: vault_id}, %{attrs | is_default: false}),
              mode: :savepoint
            ),
          else: err

      other ->
        other
    end
  end

  @doc """
  Product analytics for a vault a caller just created: `vault_created` with
  the user's live vault count as `vault_number` and the `surface` it came
  from. Ids and counts only, never the name.
  """
  @spec track_created(map(), Vault.t(), String.t()) :: :ok
  def track_created(user, %Vault{id: id}, surface) do
    Engram.Analytics.track(user, "vault_created", %{
      vault_id: id,
      vault_number: length(list_vaults(user)),
      surface: surface
    })
  end

  @doc "`vault_deleted` for a vault a caller just deleted, with the live vaults left."
  @spec track_deleted(map(), Vault.t(), String.t()) :: :ok
  def track_deleted(user, %Vault{id: id}, surface) do
    Engram.Analytics.track(user, "vault_deleted", %{
      vault_id: id,
      vaults_left: length(list_vaults(user)),
      surface: surface
    })
  end

  # ── List ────────────────────────────────────────────────────────────────────

  @doc """
  Returns all non-deleted vaults for a user, ordered by inserted_at ascending.
  """
  #
  # Cached per user (`:vaults`), so `get_vault/2`, `get_default_vault/1`,
  # `get_vault_by_ref/2` and `has_vault?/1` filter it in memory (a user has a
  # handful of vaults). Evicted on every node by the `vaults_changed` trigger
  # and locally after each write here. The trigger skips change_seq /
  # updated_at-only updates, so `change_seq` on these structs is stale by
  # design: read the seq with `current_seq/2`.
  def list_vaults(user) do
    Engram.Cache.fetch(:vaults, user.id, fn -> load_vaults(fresh_user(user)) end)
  end

  # A row that failed to decrypt (transient KMS / DEK error) is returned
  # undecrypted as before, but the list is not cached: the next request
  # retries instead of serving the failure for the TTL.

  defp load_vaults(user) do
    {:ok, vaults} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(
          from(v in active(scoped(user)),
            order_by: [asc: fragment("created_at"), asc: v.id]
          )
        )
      end)

    results = Enum.map(vaults, &decrypt_vault(&1, user))
    list = Enum.map(results, &elem(&1, 1))

    if Enum.any?(results, &match?({:error, _}, &1)),
      do: Engram.Cache.no_store(list),
      else: list
  end

  @doc """
  Records the Obsidian-plugin version a `sync:` join reported for `vault_id`,
  so `list_vaults` can say when that vault's sync is blocked on an update.

  Writes only when the version changed or the stamp is over an hour old, so a
  client rejoining in a loop costs an indexed read, not a write per join. A
  vault that is not the user's matches no row. `nil` (the web SPA and every
  plugin that predates reporting) records nothing.
  """
  # ponytail: last writer wins per vault; two devices on different versions
  # flip it on each join. Per-device rows if that ever confuses anyone.
  @spec record_plugin_version(map(), Ecto.UUID.t(), String.t() | nil) :: :ok
  def record_plugin_version(_user, _vault_id, nil), do: :ok

  def record_plugin_version(%{id: user_id}, vault_id, version) when is_binary(version) do
    now = DateTime.utc_now(:second)
    stale = DateTime.add(now, -3600)

    # A WARM vault list answers the common case (same version, stamped within
    # the hour) with no transaction. Only peeked, never loaded: a miss would
    # decrypt every vault name just to skip one cheap conditional UPDATE.
    cached =
      case Engram.Cache.get(:vaults, user_id) do
        {:ok, vaults} when is_list(vaults) -> vaults
        _ -> []
      end

    if Enum.any?(cached, &(&1.id == vault_id and current_stamp?(&1, version, stale))),
      do: :ok,
      else: write_plugin_version(user_id, vault_id, version, now, stale)
  end

  defp current_stamp?(vault, version, stale),
    do:
      vault.plugin_version == version and is_struct(vault.plugin_version_seen_at, DateTime) and
        DateTime.compare(vault.plugin_version_seen_at, stale) != :lt

  # A blocked version stops counting a week after it was last seen: the
  # device that reported it may be gone, and a stale "update your plugin"
  # would send the user chasing nothing.
  @sync_blocked_window_s 7 * 86_400

  @doc """
  Whether `vault`'s Obsidian plugin last reported (within a week) a version
  below its owner's minimum (`Engram.ClientGate.minimum/1`), so its sync joins are refused.
  """
  @spec plugin_sync_blocked?(Vault.t()) :: boolean()
  def plugin_sync_blocked?(
        %Vault{plugin_version: v, plugin_version_seen_at: %DateTime{} = at} = vault
      )
      when is_binary(v) do
    DateTime.diff(DateTime.utc_now(), at) <= @sync_blocked_window_s and
      not Engram.PluginVersion.supported?(
        v,
        false,
        Engram.ClientGate.minimum(%{id: vault.user_id})
      )
  end

  def plugin_sync_blocked?(_vault), do: false

  defp write_plugin_version(user_id, vault_id, version, now, stale) do
    {:ok, {n, _}} =
      Repo.with_tenant(user_id, fn ->
        from(v in scoped(user_id),
          where: v.id == ^vault_id,
          where:
            fragment("? IS DISTINCT FROM ?", v.plugin_version, ^version) or
              is_nil(v.plugin_version_seen_at) or v.plugin_version_seen_at < ^stale
        )
        |> Repo.update_all(set: [plugin_version: version, plugin_version_seen_at: now])
      end)

    if n > 0, do: evict_vaults(user_id)
    :ok
  end

  # Local + cluster broadcast, after the write's transaction: the trigger's
  # NOTIFY covers every node on commit; this makes the writing node coherent
  # for the rest of its own request without waiting for that round trip.
  defp evict_vaults(user_id), do: Engram.Cache.evict(:vaults, user_id)

  @doc """
  Returns all soft-deleted vaults for a user, newest-deleted first.
  """
  def list_deleted_vaults(user) do
    user = fresh_user(user)

    {:ok, vaults} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(
          from(v in deleted(scoped(user)),
            order_by: [desc: v.deleted_at, desc: v.id]
          )
        )
      end)

    switch_at = if vaults != [], do: Engram.Trash.switch_at()
    now = DateTime.utc_now()

    vaults
    |> Enum.filter(
      &DateTime.after?(
        Engram.Trash.expires_at(&1.deleted_at, Engram.Trash.days(), switch_at),
        now
      )
    )
    |> Enum.map(&decrypt_vault_if_needed(&1, user))
  end

  @doc """
  Loads vaults owned by `user` whose IDs appear in `vault_ids`.

  `vault_ids` is a list of strings (as they arrive from Qdrant payload JSON).
  Non-integer entries are silently filtered (they cannot match an integer PK).
  Returns a map keyed by stringified vault id: `%{"5" => %Vault{}}`.

  Runs inside `Repo.with_tenant/2`. The explicit `user_id == ^user_id` clause
  stays, but it is NOT the guarantee this docstring used to claim: `vaults`
  carries FORCE ROW LEVEL SECURITY and the policy filters FIRST, so unscoped
  this returned `%{}` no matter how correct the app-level predicate looked.
  See `count_for/1` below, which already documents the same lesson.

  Excludes soft-deleted vaults, matching `list_vaults/1` and `get_vault/2`.
  """
  @spec list_for_ids(Engram.Accounts.User.t(), [String.t()]) :: %{String.t() => Vault.t()}
  def list_for_ids(%Engram.Accounts.User{id: user_id}, vault_ids) when is_list(vault_ids) do
    ids =
      vault_ids
      |> Enum.uniq()
      |> Enum.flat_map(fn s ->
        case Ecto.UUID.cast(to_string(s)) do
          {:ok, uuid} -> [uuid]
          :error -> []
        end
      end)

    if ids == [] do
      %{}
    else
      Repo.with_tenant!(user_id, fn ->
        scoped(user_id)
        |> active()
        |> where([v], v.id in ^ids)
        |> Repo.all()
      end)
      |> Map.new(fn v -> {to_string(v.id), v} end)
    end
  end

  @doc """
  Count of non-deleted vaults owned by `user`, off the cached vault list.
  """
  @spec count_for(Engram.Accounts.User.t()) :: non_neg_integer()
  def count_for(%Engram.Accounts.User{} = user) do
    # The cached active-vault list (list_vaults/1, loaded under the user's
    # tenant: #1354) keeps every active vault, undecryptable ones included, so
    # its length is the count.
    length(list_vaults(user))
  end

  # ── Content counts ───────────────────────────────────────────────────────

  @zero_counts %{notes: 0, attachments: 0, populated: false}

  @doc """
  Returns a map of `%{vault_id => %{notes: n, attachments: m, populated: bool}}`
  for the given vaults, counting only non-deleted notes/attachments owned by
  `user`. `populated` is true once a note other than the seeded welcome note
  exists.

  Two batched GROUP BY queries (one per table) — no N+1, both inside a single
  `Repo.with_tenant/2`. The notes one is index-only (R5). The explicit `user_id == ^user_id` clause stays, but
  the policy filters first: unscoped, both reads returned `[]` and the
  zero-fallback below then reported `%{notes: 0, attachments: 0}` for every
  vault — an answer a caller cannot tell apart from a genuine zero.
  """
  @spec content_counts_for(Engram.Accounts.User.t(), [Vault.t()]) ::
          %{integer() => %{notes: integer(), attachments: integer(), populated: boolean()}}
  def content_counts_for(%Engram.Accounts.User{} = user, vaults) when is_list(vaults) do
    ids = Enum.map(vaults, & &1.id)
    do_content_counts(user, ids)
  end

  @doc """
  Returns `%{notes: n, attachments: m, populated: bool}` for a single vault id
  owned by `user`.
  """
  @spec content_counts(Engram.Accounts.User.t(), integer()) :: %{
          notes: integer(),
          attachments: integer(),
          populated: boolean()
        }
  def content_counts(%Engram.Accounts.User{} = user, vault_id) do
    Map.get(do_content_counts(user, [vault_id]), vault_id, @zero_counts)
  end

  defp do_content_counts(_user, []), do: %{}

  # Cached per owner (:note_counts, keyed {user_id, _} and evicted per user).
  defp do_content_counts(%Engram.Accounts.User{id: user_id} = user, ids) do
    Engram.Cache.fetch(:note_counts, {user_id, {:content, ids}}, fn ->
      load_content_counts(user, ids)
    end)
  end

  defp load_content_counts(%Engram.Accounts.User{id: user_id} = user, ids) do
    # `populated`: a live note other than the seeded welcome note. The same
    # predicate as `Notes`' vault_populated probe, so a client can tell whether
    # that event is still to come. `note_count` keeps counting the welcome note.
    # A live note of the outer group's vault other than the welcome seed.
    # With no filter key the seed cannot be recognised: every note is real.
    real =
      case Engram.Vaults.WelcomeNote.real_note(user) do
        nil ->
          nil

        not_seed ->
          from(r in Engram.Notes.Note,
            where:
              r.user_id == ^user_id and r.vault_id == parent_as(:n).vault_id and
                is_nil(r.deleted_at) and r.kind == "note",
            where: ^not_seed,
            select: 1
          )
      end

    # Both reads in ONE `with_tenant/2` rather than two: they are a single
    # logical answer, and `notes` + `attachments` are both FORCE-RLS, so
    # unscoped each returned `[]` and the `Map.new/2` fallback below turned
    # that into a confident `%{notes: 0, attachments: 0}` per vault.
    {note_counts, attachment_counts} =
      Repo.with_tenant!(user_id, fn ->
        notes =
          from(n in Engram.Notes.Note,
            as: :n,
            where:
              n.user_id == ^user_id and n.vault_id in ^ids and is_nil(n.deleted_at) and
                n.kind == "note",
            group_by: n.vault_id
          )
          |> select_note_counts(real)
          |> Repo.all()
          |> Map.new()

        attachments =
          from(a in Engram.Attachments.Attachment,
            where: a.user_id == ^user_id and a.vault_id in ^ids and is_nil(a.deleted_at),
            group_by: a.vault_id,
            select: {a.vault_id, count(a.id)}
          )
          |> Repo.all()
          |> Map.new()

        {notes, attachments}
      end)

    Map.new(ids, fn id ->
      {notes, populated} = Map.get(note_counts, id, {0, false})
      {id, %{notes: notes, attachments: Map.get(attachment_counts, id, 0), populated: populated}}
    end)
  end

  # `{vault_id, {all notes, populated?}}` (R5): `count(*)` reads only a
  # partial index's keys, and `populated` is an EXISTS per vault group that
  # stops at its first real note, so its seed match (`name_hmac` and
  # `folder_ref_id`, `WelcomeNote.real_note/1`) costs at most two heap rows. The old
  # `count(id) FILTER (path_hmac ...)` heap-scanned every live note (55 ms
  # vs ~5 ms on a 10k-note vault).
  defp select_note_counts(query, nil), do: select(query, [n], {n.vault_id, {count(), true}})

  defp select_note_counts(query, real),
    do: select(query, [n], {n.vault_id, {count(), exists(real)}})

  # ── Get ─────────────────────────────────────────────────────────────────────

  @doc """
  Returns {:ok, vault} for a non-deleted vault owned by the user,
  or {:error, :not_found}.
  """
  def get_vault(user, vault_id) do
    # A lookup must never raise on bad input: a malformed UUID would otherwise
    # trigger an Ecto cast error at query time (callers pass raw client values).
    case Ecto.UUID.cast(vault_id) do
      {:ok, vault_id} -> fetch_vault(user, vault_id)
      :error -> {:error, :not_found}
    end
  end

  @doc """
  Like `get_vault/2`, but also accepts a slug or display name.

  For callers that take a vault reference from a human or a model rather than
  from a previous API response — today, the MCP tool layer, where requiring a
  UUID forced a `list_vaults` round trip before every vault-scoped call.

  A non-UUID reference is matched against each vault's exact display name via
  `name_hmac` first, then falls back to `slugify_ref/1` against `slug`,
  which is unique per user (`vaults_user_id_slug_index`). Going through
  `slugify/1` rather than comparing raw strings is what makes "Test Vault",
  "test vault" and "test-vault" all land on the same vault: it is the very
  function that produced the slug from the name in the first place.

  Display names themselves are encrypted at rest, so there is nothing to match
  on directly — the slug is the plaintext handle derived from the name.
  """
  def get_vault_by_ref(user, ref) when is_binary(ref) do
    # A UUID string is ITSELF a valid slug (`@slug_format` is alphanumeric
    # groups joined by hyphens), so a vault may legitimately be named
    # "550e8400-e29b-41d4-a716-446655440000". The UUID branch must not be
    # exclusive: on a miss, fall through to the slug lookup. Without this,
    # `set_vault` (which tries both, ungated) confirmed refs every other tool
    # rejected — the same self-contradicting-server problem the 36-byte gate
    # was added to fix, pointing the other way.
    #
    # Falling through cannot widen scope: the slug query is user-scoped and
    # tenant-bound exactly like `get_vault/2`.
    with {:ok, vault_id} <- uuid_ref(ref),
         {:ok, vault} <- get_vault(user, vault_id) do
      {:ok, vault}
    else
      _ -> resolve_name_ref(user, ref)
    end
  end

  def get_vault_by_ref(_user, _ref), do: {:error, :not_found}

  # Length-gated BEFORE casting. `Ecto.UUID.cast/1` has a `cast(<<_::128>>)`
  # clause that accepts any RAW 16-byte binary, so a 16-character vault name
  # ("Engram Workspace") casts to a garbage UUID and never reaches the slug
  # lookup — the name path silently fails for a whole class of names.
  defp uuid_ref(ref) when byte_size(ref) == 36, do: Ecto.UUID.cast(ref)
  defp uuid_ref(_ref), do: :error

  # Display NAME first, slug only as a fallback.
  #
  # `slugify/1` is many-to-one on names (#1665): "Work Notes", "Work-Notes" and
  # "work_notes" all reduce to `work-notes`, and `unique_slug/3` gives the
  # second vault `work-notes-2`. Resolving by slug alone therefore strips the
  # distinction and silently lands on whichever vault won the base slug — a
  # wrong-target WRITE for `write_note` / `delete_note`, needing nothing more
  # unusual than two similarly-named vaults.
  #
  # Names are encrypted at rest so they cannot be compared in SQL, but
  # `name_hmac` is maintained for exactly this equality lookup (see
  # `inject_name_phase_b/3`). An exact name match is the strongest signal a
  # caller can give, so it wins; two vaults sharing a name is genuinely
  # ambiguous and refuses rather than guessing. A ref that names no vault falls
  # through to the slug lookup, which is unique by construction.
  #
  # Both matches run over the cached `list_vaults/1` rows, comparing the same
  # `name_hmac` / `slug_hmac` columns the SQL used to filter on.
  defp resolve_name_ref(user, ref) do
    vaults = list_vaults(user)

    # Both lookups need the key. One that does not load raises: "no such
    # vault" would have the caller pick another one, or make it.
    case user |> fresh_user() |> Engram.Crypto.filter_key_or_nil!() do
      nil -> {:error, :not_found}
      filter_key -> resolve_name_ref(filter_key, vaults, ref)
    end
  end

  defp resolve_name_ref(filter_key, vaults, ref) do
    name_hmac = Engram.Crypto.hmac_field(filter_key, ref)

    case Enum.filter(vaults, &(&1.name_hmac == name_hmac)) do
      [vault] -> {:ok, vault}
      [_ | _] = many -> {:error, {:ambiguous_ref, Enum.map(many, &to_string(&1.id))}}
      [] -> get_vault_by_slug(filter_key, vaults, ref)
    end
  end

  defp get_vault_by_slug(filter_key, vaults, ref) do
    with {:ok, slug} <- slugify_ref(ref),
         slug_hmac = Engram.Crypto.hmac_field(filter_key, slug),
         %Vault{} = vault <- Enum.find(vaults, &(&1.slug_hmac == slug_hmac)) do
      {:ok, vault}
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_vault(user, vault_id) do
    case Enum.find(list_vaults(user), &(&1.id == vault_id)) do
      nil -> {:error, :not_found}
      vault -> {:ok, vault}
    end
  end

  @doc """
  Returns {:ok, vault} for the user's default vault, or {:error, :no_default_vault}.
  """
  def get_default_vault(user) do
    case Enum.find(list_vaults(user), & &1.is_default) do
      nil -> {:error, :no_default_vault}
      vault -> {:ok, vault}
    end
  end

  # ── Update ──────────────────────────────────────────────────────────────────

  @doc """
  Updates a vault's attributes.

  - If `is_default: true` is set, clears is_default on all other vaults first.
  - If `name` changes, regenerates the slug.

  Returns {:ok, vault} or {:error, :not_found} or {:error, changeset}.
  """
  def update_vault(user, vault_id, attrs) do
    # Ensure user has a DEK before Phase B injection
    with {:ok, user} <- Engram.Crypto.ensure_user_dek(user) do
      Repo.with_tenant(user.id, fn ->
        case fetch_active(user.id, vault_id) do
          nil ->
            {:error, :not_found}

          vault ->
            attrs = atomize_keys(attrs)

            if blank_name?(attrs) do
              # Without this guard a blank rename would slip through as a
              # half-update: inject_name_phase_b skips it (trio keeps the old
              # name) while maybe_regenerate_slug still rewrites the slug
              # from "".
              {:error, blank_name_changeset(vault)}
            else
              with {:ok, attrs} <- inject_index_name(attrs, user, vault),
                   do: do_update_vault(user, vault, attrs)
            end
        end
      end)
      |> unwrap_transaction()
      |> tap(fn _ -> evict_vaults(user.id) end)
    end
  end

  @doc """
  Names the vault's index notes `name` if it has no name stored, and returns the
  vault with the name it has now. The row is locked, so a name the user sets
  meanwhile is never replaced.
  """
  @spec name_index(map(), Ecto.UUID.t(), String.t()) :: {:ok, Vault.t()} | {:error, term()}
  def name_index(user, vault_id, name) do
    Repo.with_tenant(user.id, fn ->
      query = from(v in active(scoped(user.id)), where: v.id == ^vault_id, lock: "FOR UPDATE")

      case Repo.one(query) do
        nil ->
          {:error, :not_found}

        %{index_name_ciphertext: nil} = vault ->
          with {:ok, attrs} <- inject_index_name(%{index_name: name}, user, vault),
               do: do_update_vault(user, vault, attrs)

        vault ->
          {:ok, decrypt_vault_if_needed(vault, user)}
      end
    end)
    |> unwrap_transaction()
    |> tap(fn _ -> evict_vaults(user.id) end)
  end

  defp do_update_vault(user, vault, attrs) do
    attrs =
      attrs
      |> then(&maybe_regenerate_slug(user, vault, &1))
      |> inject_name_phase_b(user, vault.id)

    if Map.get(attrs, :is_default) == true do
      clear_defaults(user.id, vault.id)
    end

    vault
    |> Vault.changeset(attrs)
    |> Repo.update()
    |> case do
      {:ok, v} -> {:ok, decrypt_vault_if_needed(v, user)}
      other -> other
    end
  end

  defp blank_name?(attrs) do
    name = attrs[:name]
    is_binary(name) and String.trim(name) == ""
  end

  defp blank_name_changeset(vault) do
    vault
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.add_error(:name, "can't be blank", validation: :required)
  end

  # ── Delete (soft) ───────────────────────────────────────────────────────────

  @doc """
  Soft-deletes a vault by setting deleted_at and clearing is_default.

  If the deleted vault was the default, promotes the next oldest non-deleted vault.

  Note: background cleanup (Qdrant vectors, S3 attachments) is handled by
  CleanupVault — a job is enqueued here for the end of the trash window
  (`Engram.Trash`).

  Returns {:ok, vault} or {:error, :not_found}.
  """
  def delete_vault(user, vault_id) do
    Repo.with_tenant(user.id, fn ->
      case fetch_active(user.id, vault_id) do
        nil ->
          {:error, :not_found}

        vault ->
          was_default = vault.is_default

          result =
            vault
            |> Vault.changeset(%{
              deleted_at: DateTime.utc_now(:second),
              is_default: false
            })
            |> Repo.update()

          case result do
            {:ok, deleted} ->
              # Promote only after the row is actually flipped. `with_tenant`
              # wraps this in a transaction, so a RAISING promote would roll the
              # delete back with it — but an `{:error, changeset}` update does
              # not roll anything back, and promoting there would COMMIT a second
              # is_default row alongside the still-default, still-undeleted
              # original. `get_default_vault` uses Repo.one, which raises on two
              # rows: every client that sends no X-Vault-ID (the Obsidian plugin,
              # MCP) would 500 until the data was repaired by hand.
              if was_default do
                promote_next_default(user.id)
              end

              # Connected devices unlink the vault on this. A device that misses it
              # learns from its next join, refused with `vault_not_found`. Sent
              # after commit, and queued before the revoke below, which kicks the
              # sockets of devices linked to this vault.
              _ =
                Engram.Sync.Broadcast.emit(
                  "sync:#{deleted.user_id}:#{deleted.id}",
                  "vault_deleted",
                  %{"vault_id" => deleted.id}
                )

              _ = Engram.Connections.revoke_by_vault(deleted.user_id, deleted.id)
              # Not at the purge weeks later: a copy is plaintext.
              :ok = Engram.Attachments.DownloadCopies.drop_vault(deleted.id)

              _ =
                Engram.Workers.CleanupVault.enqueue(
                  deleted.id,
                  deleted.user_id,
                  deleted.deleted_at
                )

              _ = Engram.Workers.VaultDeletedEmail.enqueue(deleted.user_id, deleted.id)
              emit_vault_count(deleted.user_id, :deleted)

              require Logger

              Logger.info(
                "vault deleted",
                Metadata.with_category(:info, :lifecycle,
                  user_id: deleted.user_id,
                  vault_id: deleted.id,
                  # 0 here closes the onboarding gate again (vault step).
                  vaults_left: count_vaults(deleted.user_id)
                )
              )

              result

            _ ->
              result
          end
      end
    end)
    |> unwrap_transaction()
    |> tap(fn _ -> evict_vaults(user.id) end)
    |> tap(fn
      {:ok, deleted} ->
        # Rooms must not outlive the vault (#954): orphaned rooms kept ticking
        # checkpoints against rows being purged (2026-07-07 error storms).
        # Post-commit on purpose — a rolled-back delete must not kill rooms.
        _ = Engram.Notes.kill_live_rooms_for_vault(deleted.user_id, deleted.id)
        # Deleting the last vault can flip the onboarding gate back to
        # failing — drop the cached pass verdict so it re-derives.
        Engram.Onboarding.GateCache.evict(user.id)

      _ ->
        :ok
    end)
  end

  # ── Restore (soft-delete reversal) ──────────────────────────────────────────

  @doc """
  Restores a soft-deleted vault by clearing deleted_at.

  Refuses (`{:error, {:limit_reached, limit, current}}`) if restoring would
  exceed the user's vault cap. The vault is restored as non-default; the user
  re-sets default explicitly. The pending CleanupVault job becomes a no-op
  once deleted_at is nil.

  Refuses (`{:error, :purge_started}`) once its permanent deletion has begun
  (`purge_started_at`, stamped by CleanupVault before the first batch): the
  purge commits in batches, so a vault whose purge failed part-way is missing
  rows and must not come back as if whole. The purge job retries to the end.
  Same answer once its trash window is over (`Engram.Trash.expires_at/3`), the
  moment from which that purge may run.

  Returns {:ok, vault}, {:error, {:limit_reached, limit, current}},
  {:error, :purge_started}, or {:error, :not_found}.
  """
  def restore_vault(user, vault_id) do
    # Restoring the only vault reopens the vault step of the onboarding gate.
    Engram.Onboarding.log_gate_opening(user, "vault_restore", fn ->
      do_restore_vault(user, vault_id)
    end)
  end

  defp do_restore_vault(user, vault_id) do
    user = fresh_user(user)

    Repo.with_tenant(user.id, fn ->
      # FOR UPDATE: CleanupVault stamps `purge_started_at` under the same row
      # lock, so either this sees the stamp, or the stamp waits and finds the
      # vault restored (and the purge stops before deleting anything).
      case Repo.one(
             from(v in deleted(scoped(user.id)), where: v.id == ^vault_id, lock: "FOR UPDATE")
           ) do
        nil ->
          {:error, :not_found}

        %Vault{purge_started_at: %DateTime{}} ->
          {:error, :purge_started}

        vault ->
          if DateTime.after?(Engram.Trash.expires_at(vault.deleted_at), DateTime.utc_now()),
            do: restore_locked(user, vault),
            else: {:error, :purge_started}
      end
    end)
    |> unwrap_transaction()
    |> tap(fn _ -> evict_vaults(user.id) end)
  end

  # `vault` is locked, deleted and inside its trash window.
  defp restore_locked(user, vault) do
    # Skip the COUNT when no cap applies (#1502). Unlike insert_vault/4
    # this count has no second consumer — it feeds `check_limit/3` and the
    # 402 body, nothing else. The `0` is never observable: it can only
    # reach the error tuple below via `{:error, :limit_reached}`, which
    # `check_limit/3` cannot return when the cap is unenforced.
    active_count =
      if Billing.limit_enforced?(user, :vaults_cap), do: count_vaults(user.id), else: 0

    case Billing.check_limit(user, :vaults_cap, active_count) do
      {:error, :limit_reached} ->
        limit = Billing.effective_limit(user, :vaults_cap)
        {:error, {:limit_reached, limit, active_count}}

      :ok ->
        vault
        |> Vault.changeset(%{deleted_at: nil})
        |> Repo.update()
        |> case do
          {:ok, v} ->
            emit_vault_count(user.id, :restored)
            # crdt_state_seed skips deleted vaults, so it may have
            # closed while this one sat in the trash. Same transaction:
            # a rolled-back restore enqueues nothing.
            {:ok, _} = Engram.Workers.BackfillCrdtState.enqueue_vault(user.id, v.id)
            # IndexVersions skips deleted vaults too, so its notes may sit
            # on an older index version: one version re-check, same
            # transaction.
            {:ok, _} = Engram.Workers.ReconcileEmbeddings.version_check(v.id)
            {:ok, decrypt_vault_if_needed(v, user)}

          other ->
            other
        end
    end
  end

  @doc """
  Immediately hard-deletes a soft-deleted vault by enqueuing a force CleanupVault
  job. Only soft-deleted vaults can be purged.

  Returns {:ok, vault} or {:error, :not_found}.
  """
  def purge_vault(user, vault_id) do
    user = fresh_user(user)

    Repo.with_tenant(user.id, fn ->
      case fetch_deleted(user.id, vault_id) do
        nil ->
          {:error, :not_found}

        vault ->
          {:ok, _job} = Engram.Workers.CleanupVault.enqueue_now(vault.id, vault.user_id)
          {:ok, vault}
      end
    end)
    |> unwrap_transaction()
  end

  # ── API key vault restrictions ──────────────────────────────────────────

  @doc """
  Returns an API key's vault-restriction set: `:all` for an unrestricted key
  (or `nil`, i.e. non-API-key auth), or the explicit list of permitted vault
  ids. One query, so a caller filters a vault list in memory rather than
  round-tripping per vault.

  `Engram.Permissions` is the only caller — it is the single place that answers
  "may this credential reach this vault", and this is the API-key half of that
  answer. Do not call it directly from a plug, channel or controller.
  """
  def accessible_vault_ids(nil), do: :all

  # `:all | [vault_id]` for a pre-#332 key; a leveled key (one with a
  # new-vaults policy) returns its `Engram.Permissions` scope.
  #
  # Read from the key's own `:api_key` cache entry (`Accounts.cached_api_key/1`),
  # so scope and key are one entry. A key that no longer exists reaches NO
  # vault: `[]`, never the `:all` its now-empty mapping would read as.
  def accessible_vault_ids(api_key) do
    case Engram.Accounts.cached_api_key(api_key.key_hash) do
      {_key, scope} -> scope
      nil -> []
    end
  end

  @doc """
  Verifies every id in `ids` is one of `user`'s ACTIVE vaults, in one query.

  `{:ok, %{callers_spelling => canonical_id}}`, or `:error` when any id is
  malformed, unowned, soft-deleted or unknown: a credential is never minted
  over part of what the user picked. The one ownership check both OAuth
  consent and API-key creation run.
  """
  @spec owned_active_ids(map(), [String.t()]) :: {:ok, %{String.t() => Ecto.UUID.t()}} | :error
  def owned_active_ids(_user, []), do: {:ok, %{}}

  def owned_active_ids(user, ids) when is_list(ids) do
    cast = Map.new(ids, &{&1, Ecto.UUID.cast(&1)})

    if Enum.any?(cast, fn {_, c} -> c == :error end) do
      :error
    else
      canonical = Map.new(cast, fn {raw, {:ok, id}} -> {raw, id} end)
      wanted = canonical |> Map.values() |> Enum.uniq()

      found =
        Repo.with_tenant!(user.id, fn ->
          Repo.all(from(v in active(scoped(user)), where: v.id in ^wanted, select: v.id))
        end)

      if length(found) == length(wanted), do: {:ok, canonical}, else: :error
    end
  end

  @doc "Ids of the user's active vaults (no decrypt, ids only)."
  @spec active_vault_ids(Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def active_vault_ids(user_id) do
    Repo.with_tenant!(user_id, fn ->
      Repo.all(from(v in active(scoped(user_id)), select: v.id))
    end)
  end

  @doc "When `user`'s vault `vault_id` was soft-deleted, or nil when it is not (or not theirs)."
  @spec deleted_at(map(), Ecto.UUID.t()) :: DateTime.t() | nil
  def deleted_at(user, vault_id) do
    Repo.with_tenant!(user.id, fn ->
      Repo.one(from(v in deleted(scoped(user)), where: v.id == ^vault_id, select: v.deleted_at))
    end)
  end

  @doc "Ids of `user`'s soft-deleted vaults (no decrypt, ids only)."
  @spec deleted_vault_ids(map()) :: [Ecto.UUID.t()]
  def deleted_vault_ids(user) do
    Repo.with_tenant!(user.id, fn ->
      Repo.all(from(v in deleted(scoped(user)), select: v.id))
    end)
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  # Phase B.1 — inject HMAC + ciphertext for the vault name.
  # Callers MUST call ensure_user_dek/1 before invoking this helper.
  # If get_dek still fails after ensure, that is a real bug — raises rather
  # than silently skipping to enforce the "Phase B is mandatory" contract.
  defp inject_name_phase_b(attrs, user, vault_id) do
    name = attrs[:name] || attrs["name"]

    # A blank name is treated as absent: the trio stays unpopulated and the
    # changeset surfaces `name can't be blank`, same as an omitted name.
    if is_binary(name) and String.trim(name) != "" do
      {:ok, dek} = Engram.Crypto.get_dek(user)
      {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
      aad = Engram.Crypto.aad_for_row(:vaults, :name, vault_id)
      {ct, n} = Engram.Crypto.Envelope.encrypt(name, dek, aad)

      attrs
      |> Map.merge(%{
        name_ciphertext: ct,
        name_nonce: n,
        name_hmac: Engram.Crypto.hmac_field(filter_key, name),
        dek_version: Engram.Crypto.row_version_aad_bound()
      })
    else
      attrs
    end
  end

  # `dek_version` is left alone: it says how the NAME is bound, and this column
  # is always bound to its row (`Crypto.maybe_decrypt_vault_fields/2`).
  defp inject_index_name(%{index_name: given} = attrs, user, vault) do
    case IndexName.cast(given) do
      {:ok, name} ->
        {:ok, dek} = Engram.Crypto.get_dek(user)
        aad = Engram.Crypto.aad_for_row(:vaults, :index_name, vault.id)
        {ct, nonce} = Engram.Crypto.Envelope.encrypt(name, dek, aad)
        {:ok, Map.merge(attrs, %{index_name_ciphertext: ct, index_name_nonce: nonce})}

      {:error, message} ->
        {:error,
         vault |> Ecto.Changeset.change() |> Ecto.Changeset.add_error(:index_name, message)}
    end
  end

  defp inject_index_name(attrs, _user, _vault), do: {:ok, attrs}

  defp count_vaults(user_id) do
    Repo.one!(from(v in active(scoped(user_id)), select: count(v.id)))
  end

  @doc """
  True when `user` owns at least one non-deleted vault. Used by the
  onboarding gate to decide whether to surface the `/onboard/vault` step.
  Tenant-scoped per the Vaults RLS policy.
  """
  def has_vault?(user), do: list_vaults(user) != []

  defp fetch_active(user_id, vault_id) do
    Repo.one(from(v in active(scoped(user_id)), where: v.id == ^vault_id))
  end

  defp fetch_deleted(user_id, vault_id) do
    Repo.one(from(v in deleted(scoped(user_id)), where: v.id == ^vault_id))
  end

  defp find_by_client_id(user_id, client_id) do
    Repo.one(from(v in active(scoped(user_id)), where: v.client_id == ^client_id))
  end

  defp clear_defaults(user_id, except_vault_id) do
    Repo.update_all(
      from(v in scoped(user_id),
        where: v.id != ^except_vault_id and v.is_default == true
      ),
      set: [is_default: false]
    )
  end

  defp promote_next_default(user_id) do
    next =
      Repo.one(
        from(v in active(scoped(user_id)),
          order_by: [asc: fragment("created_at")],
          limit: 1
        )
      )

    if next do
      Repo.update_all(
        from(v in Vault, where: v.id == ^next.id),
        set: [is_default: true]
      )
    end
  end

  defp maybe_regenerate_slug(user, vault, attrs) do
    new_name = Map.get(attrs, :name) || Map.get(attrs, "name")

    if new_name && new_name != vault.name,
      do: put_slug(attrs, user, new_name, vault.id, vault.id),
      else: attrs
  end

  # Only the keyed hmac and the suffix flag are stored; the slug is derived on
  # read (`derive_slug/2`). `slug: nil` also clears a legacy plaintext slug on
  # rename, so the old name does not linger until the reconciler runs.
  # Callers have run ensure_user_dek/1.
  defp put_slug(attrs, user, name, vault_id, except_id) do
    {:ok, filter_key} = Engram.Crypto.dek_filter_key(user)
    {slug, suffixed?} = unique_slug(user.id, filter_key, slugify(name), vault_id, except_id)

    Map.merge(attrs, %{
      slug: nil,
      slug_hmac: Engram.Crypto.hmac_field(filter_key, slug),
      slug_suffixed: suffixed?
    })
  end

  @doc """
  The vault's URL slug, derived from its decrypted `name`: `slugify(name)`,
  plus the last 6 characters of the id when the vault took the collision
  suffix at mint (`slug_suffixed`). The slug is never stored; `slug_hmac`
  carries lookup and uniqueness.
  """
  @spec derive_slug(String.t(), Vault.t()) :: String.t()
  def derive_slug(name, %Vault{id: id, slug_suffixed: suffixed?}) do
    base = slugify(name)
    if suffixed?, do: "#{base}-#{String.slice(id, -6, 6)}", else: base
  end

  # slugify/1 truncates here, well under Vault's `validate_length(:slug, max: 120)`.
  # The gap is deliberate: `unique_slug/4` appends a 7-char id suffix,
  # and without headroom a maximal base slug would produce a slug the changeset
  # then rejects -- a 422 on a field the client never sent.
  @slug_max_base 100

  # Latin letters NFKD does not decompose, because the diacritic is a stroke or
  # the letter is a ligature rather than base + combining mark. Without these
  # they fall through the ASCII filter and are silently AMPUTATED:
  # "Ørsted" -> "rsted", "Łódź" -> "odz", "Þor" -> "or" -- i.e. a Norwegian,
  # Polish or Icelandic user loses the first letter of their vault name.
  @transliterations %{
    "ø" => "o",
    "ł" => "l",
    "đ" => "d",
    "æ" => "ae",
    "œ" => "oe",
    "þ" => "th",
    "ð" => "d",
    "ß" => "ss",
    "ħ" => "h",
    "ŧ" => "t",
    "ı" => "i",
    "ĸ" => "k"
  }

  @doc """
  Turns a user-supplied vault name into a URL-safe ASCII slug.

  Guarantees the output matches `Vault`'s `@slug_format`
  (`~r/\\A[a-z0-9]+(-[a-z0-9]+)*\\z/`) and is at most #{@slug_max_base}
  characters. That guarantee is load-bearing: it is why the changeset needs no
  reserved-word list (vault URLs live under `/v/:slug`, so a slug cannot shadow
  a route) and why a slug is safe to interpolate into a path.

  Every regex carries `/u`. Without it PCRE matches BYTE-wise, so
  `~r/[^\\w\\s-]/` sliced multi-byte codepoints in half and emitted invalid
  UTF-8: `slugify("Café Notes")` returned `<<99, 97, 102, 195, 45, ...>>`, which
  `String.valid?/1` rejects and Postgres refuses with
  `:character_not_in_repertoire`. Creating a vault named "Café" was a 500.

  Order is load-bearing too. `[\\s_]+ -> "-"` runs BEFORE the ASCII filter,
  otherwise the filter deletes `_` first and `my_vault` becomes `myvault`
  rather than `my-vault` -- silently moving an existing vault's URL the next
  time its name is edited, since `maybe_regenerate_slug/3` recomputes on every
  rename.

  Accent handling is NFKD (not NFD, which misses ligatures and fullwidth
  forms) plus `@transliterations` for stroke letters NFKD leaves intact.
  "Zürich Notes" is `zurich-notes`, "Ørsted" is `orsted`, "ﬁle" is `file`.
  Scripts with no ASCII fallback (CJK, Cyrillic) reduce to the empty string and
  take the `"vault"` default, where `unique_slug/3` gives them `vault-2`,
  `vault-3` and so on. The display name is unaffected -- it is stored
  separately and encrypted.
  """
  def slugify(name) do
    case slug_base(name) do
      "" -> "vault"
      slug -> slug
    end
  end

  @doc """
  The slug a caller-supplied reference reduces to, or `:error` if it reduces to
  nothing.

  `slugify/1` substitutes the literal `"vault"` for an empty result. That is
  right at MINT time — every vault needs a slug — and wrong at LOOKUP time: a
  ref with no ASCII fallback (CJK, Cyrillic, punctuation, emoji, "") would
  otherwise resolve to whichever vault holds the `"vault"` slug, which by
  `unique_slug/3` is the user's FIRST such vault. That is a silent
  wrong-target write, the #1491/#1492 class.
  """
  def slugify_ref(name) do
    case slug_base(name) do
      "" -> :error
      slug -> {:ok, slug}
    end
  end

  defp slug_base(name) do
    name
    |> to_nfkd()
    |> Engram.Casefold.downcase()
    |> transliterate()
    # Combining marks left behind by the NFKD decomposition above.
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.replace(~r/[\s_]+/u, "-")
    |> String.replace(~r/[^a-z0-9-]/u, "")
    |> String.replace(~r/-+/u, "-")
    |> String.trim("-")
    |> String.slice(0, @slug_max_base)
    # Truncation can land mid-group and leave a trailing hyphen, which
    # @slug_format rejects.
    |> String.trim("-")
  end

  # Invalid UTF-8 slugs to "" (the stored slug is ASCII). Plug and Jason both
  # reject invalid UTF-8 upstream so this is currently unreachable over HTTP,
  # but a FunctionClauseError deep in a normalization pipeline is a bad way to
  # find that out. NFKD at Unicode 15.0 (`Engram.Casefold`): the slug is
  # stored and `slugify_ref/1` compares against it.
  defp to_nfkd(name) do
    if String.valid?(name), do: Engram.Casefold.normalize(name, :nfkd), else: ""
  end

  defp transliterate(binary) do
    Enum.reduce(@transliterations, binary, fn {from, to}, acc ->
      String.replace(acc, from, to)
    end)
  end

  # The slug this vault takes: `base_slug`, or `base_slug-<last 6 of its id>`
  # when a live sibling already holds the base. Returns `{slug, suffixed?}`.
  #
  # The suffix is derivable from the vault itself (id + the `slug_suffixed`
  # flag), not from sibling state, because the slug is moving to
  # derive-on-read from the decrypted name and the plaintext `slug` column is
  # being retired. The old `-2`/`-3` counter could not be re-derived. `except_id`
  # excludes the vault itself on rename.
  defp unique_slug(user_id, filter_key, base_slug, vault_id, except_id) do
    base_hmac = Engram.Crypto.hmac_field(filter_key, base_slug)
    query = from(v in active(scoped(user_id)), where: v.slug_hmac == ^base_hmac, select: v.id)
    query = if except_id, do: from(v in query, where: v.id != ^except_id), else: query

    if Repo.exists?(query),
      do: {"#{base_slug}-#{String.slice(vault_id, -6, 6)}", true},
      else: {base_slug, false}
  end

  # with_tenant wraps the result in {:ok, value} — unwrap it cleanly.
  defp unwrap_transaction({:ok, {:ok, vault}}), do: {:ok, vault}
  defp unwrap_transaction({:ok, {:error, reason}}), do: {:error, reason}
  defp unwrap_transaction({:error, _} = err), do: err

  defp unwrap_register_transaction({:ok, {:ok, vault, tag}}), do: {:ok, vault, tag}
  defp unwrap_register_transaction({:ok, {:error, reason}}), do: {:error, reason}
  defp unwrap_register_transaction({:error, _} = err), do: err

  # Converts string-keyed maps to atom-keyed so atom merges don't produce mixed
  # maps. `create/2` passes raw controller params, so an unknown string key
  # must be dropped rather than crash on String.to_existing_atom — the
  # downstream Vault.changeset cast already discards non-permitted fields, so
  # dropping unrecognized keys here is behavior-preserving.
  defp atomize_keys(attrs) when is_map(attrs) do
    Enum.reduce(attrs, %{}, fn
      {k, v}, acc when is_binary(k) ->
        try do
          Map.put(acc, String.to_existing_atom(k), v)
        rescue
          ArgumentError -> acc
        end

      {k, v}, acc ->
        Map.put(acc, k, v)
    end)
  end

  # Reload the user struct if its in-memory `encrypted_dek` is nil — the
  # caller may be holding a stale struct from before a write provisioned a
  # DEK. Same hazard the Attachments context handles via fresh_user/1.
  defp fresh_user(%Engram.Accounts.User{encrypted_dek: nil} = user), do: Repo.reload!(user)
  defp fresh_user(%Engram.Accounts.User{} = user), do: user

  # Decrypts vault.name from name_ciphertext when populated. On decrypt
  # failure logs and returns the row unchanged — operator visibility without
  # killing the request. Mirrors `decrypt_if_needed` in Notes context.
  defp decrypt_vault_if_needed(%Vault{} = vault, user),
    do: vault |> decrypt_vault(user) |> elem(1)

  defp decrypt_vault(%Vault{} = vault, user) do
    case Engram.Crypto.maybe_decrypt_vault_fields(vault, user) do
      {:ok, decrypted} ->
        {:ok, decrypted}

      {:error, reason} ->
        require Logger

        Logger.error(
          "vault decrypt_failed",
          Metadata.with_category(:error, :crypto,
            user_id: user.id,
            vault_id: vault.id,
            reason: Metadata.safe_reason(reason)
          )
        )

        {:error, vault}
    end
  end
end
