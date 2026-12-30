defmodule Engram.Auth.DeviceFlow do
  @moduledoc """
  Manages the OAuth device authorization flow.

  Flow: plugin starts → user authorizes in browser → plugin exchanges code for tokens.
  """

  import Ecto.Query

  alias Engram.{Accounts, Vaults}
  alias Engram.Accounts.User
  alias Engram.Auth.{DeviceAuthorization, DeviceRefreshToken, RefreshLeeway}
  alias Engram.Crypto.OneTimeToken
  alias Engram.Repo
  alias Engram.SecurityEvents

  require Logger

  @device_code_bytes 32
  @refresh_token_prefix "engram_rt_"
  @refresh_token_bytes 32
  # Those bytes in unpadded base64.
  @refresh_token_body_chars ceil(@refresh_token_bytes * 4 / 3)
  @refresh_token_ttl_days 90
  @device_code_ttl_seconds 300
  # How long an approved code waits for its device. Counted from the approval:
  # a phone freezes the plugin while the browser is in front, so an approval
  # near the end of the code's life left no time to come back and collect it.
  @pickup_ttl_seconds 600
  # Leeway-window policy lives in `Engram.Auth.RefreshLeeway` so both
  # local-auth and device-flow refresh paths share the same window.

  # Characters excluding ambiguous: 0, O, 1, I, L
  @user_code_chars ~c"ABCDEFGHJKMNPQRSTUVWXYZ2345679"

  def start_device_flow(client_id, vault_name \\ nil, device_name \\ nil, requester_ip \\ nil) do
    device_code = Base.encode16(:crypto.strong_rand_bytes(@device_code_bytes), case: :lower)
    user_code = generate_user_code()

    expires_at =
      DateTime.utc_now()
      |> DateTime.add(@device_code_ttl_seconds, :second)
      |> DateTime.truncate(:second)

    %DeviceAuthorization{}
    |> DeviceAuthorization.changeset(%{
      device_code: device_code,
      user_code: user_code,
      client_id: client_id,
      status: "pending",
      expires_at: expires_at,
      vault_name: vault_name,
      device_name: normalize_device_name(device_name),
      requester_ip: requester_ip
    })
    |> Repo.insert(skip_tenant_check: true)
  end

  # Look up a pending device-link row on behalf of the authenticated user
  # reading it, and report BOTH whether the code is usable and the suggested
  # vault name the plugin sent at start_device_flow time.
  #
  #   {:ok, name} — real, pending, unexpired, claimable by this user
  #   {:ok, nil}  — same, but the plugin never sent a vault-name hint
  #   :error      — unknown, expired, already authorized, or claimed by
  #                 a different authenticated user
  #
  # `{:ok, nil}` and `:error` are DELIBERATELY distinct. This used to return a
  # bare name, so a valid-but-unnamed code and a bogus code were both `nil`;
  # /link had no way to tell them apart and waved through any 8-character
  # typo, deferring the real check to authorize three clicks later. Callers
  # must not collapse them again.
  #
  # The lookup is bound to the first authenticated user who reads the code
  # — set atomically on the same row in this UPDATE. Without this binding
  # any signed-in user could probe an observed user_code (shoulder-surfed
  # off the plugin's modal, screen-shared, scraped from a chat thread, etc.)
  # and read the original user's local Obsidian vault name. The row's main
  # `user_id` is set later, at authorize time, and so is unsuitable as a
  # pre-authorize ownership check.
  def view_pending_code(user_code, user_id) when is_binary(user_id) do
    with {:ok, %{vault_name: vault_name}} <- view_pending_hints(user_code, user_id) do
      {:ok, vault_name}
    end
  end

  @doc """
  Like `view_pending_code/2`, but returns every hint the plugin sent at start
  (`vault_name` and `device_name`), plus where and when the flow was started
  (`requester_ip`, `requested_at`), from the one read that claims the code.
  """
  @spec view_pending_hints(String.t(), String.t()) ::
          {:ok,
           %{
             vault_name: String.t() | nil,
             device_name: String.t() | nil,
             requester_ip: String.t() | nil,
             requested_at: DateTime.t()
           }}
          | :error
  def view_pending_hints(user_code, user_id) when is_binary(user_id) do
    now = DateTime.utc_now()

    query =
      from(da in DeviceAuthorization,
        where:
          da.user_code == ^user_code and
            da.status == "pending" and
            da.expires_at > ^now and
            (is_nil(da.viewer_user_id) or da.viewer_user_id == ^user_id)
      )

    # One statement claims the code and returns its hints, so a row that
    # expires or is cleaned up between a claim and a separate read cannot turn
    # into `{:ok, nil}`.
    claim =
      from(da in query,
        select: %{
          vault_name: da.vault_name,
          device_name: da.device_name,
          requester_ip: da.requester_ip,
          requested_at: da.inserted_at
        }
      )

    case Repo.update_all(claim, [set: [viewer_user_id: user_id]], skip_tenant_check: true) do
      {1, [hints]} -> {:ok, hints}
      _ -> :error
    end
  end

  # The start endpoint is unauthenticated and the name is only a hint, so a bad
  # one (over-long, wrong type) is dropped rather than failing the link. Capped
  # well under the 120-character label limit: it is shown pre-filled on a
  # signed-in user's page, so a long one only helps an impersonator.
  @max_device_name_chars 64

  defp normalize_device_name(name) do
    case Engram.OAuth.resolve_label(name) do
      {:ok, nil} -> nil
      {:ok, name} -> if String.length(name) <= @max_device_name_chars, do: name
      :error -> nil
    end
  end

  @doc """
  True when `device_code` names a real authorization that is still pending
  and unexpired. Gate for `EngramWeb.DeviceChannel` joins — without it the
  `device:*` topic space would be an unauthenticated fan-out surface anyone
  could hold subscriptions against.

  Deliberately NOT a token check: it answers "is this worth waiting on", and
  the actual credential exchange stays in the single-use REST endpoint.
  """
  @spec pending_device_code?(String.t()) :: boolean()
  def pending_device_code?(device_code) when is_binary(device_code) do
    now = DateTime.utc_now()

    Repo.exists?(
      from(da in DeviceAuthorization,
        where: da.device_code == ^device_code and da.status == "pending" and da.expires_at > ^now
      ),
      skip_tenant_check: true
    )
  end

  @doc """
  Tell anyone waiting on `device:{device_code}` that the code was approved,
  so they can exchange it immediately instead of discovering it on the next
  poll tick.

  The payload is deliberately empty. A broadcast reaches every subscriber at
  once while the token exchange is single-use, so shipping credentials here
  would be weaker than the endpoint it front-runs. See
  `EngramWeb.DeviceChannel`.

  Always returns `:ok`. This is an optimisation, not a step of the flow — the
  plugin keeps a slow fallback poll running — so a PubSub failure must not
  fail the user's authorize call. Logged rather than raised.
  """
  @spec notify_authorized(String.t()) :: :ok
  def notify_authorized(device_code) when is_binary(device_code) do
    case EngramWeb.Endpoint.broadcast("device:#{device_code}", "authorized", %{}) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("device-flow authorized notify failed", reason: inspect(reason))
        :ok
    end
  end

  def authorize_device(user_code, user, vault_id, label \\ nil) do
    case Engram.OAuth.resolve_label(label) do
      {:ok, label} -> do_authorize_device(user_code, user, vault_id, label)
      :error -> {:error, :invalid_label}
    end
  end

  defp do_authorize_device(user_code, user, vault_id, label) do
    now = DateTime.utc_now()

    query =
      from(da in DeviceAuthorization,
        where: da.user_code == ^user_code and da.status == "pending" and da.expires_at > ^now
      )

    case Repo.one(query, skip_tenant_check: true) do
      nil ->
        {:error, :not_found_or_expired}

      auth ->
        # `vaults` carries FORCE ROW LEVEL SECURITY. Unscoped this returned nil
        # and the caller got `{:error, :vault_not_found}` — device linking
        # refused a vault the user owns, and blamed the vault rather than the
        # missing tenant. The `device_authorizations` reads above need no scope:
        # that table carries no policy.
        case Repo.with_tenant!(user.id, fn ->
               Repo.one(
                 from(v in Vaults.Vault,
                   where: v.id == ^vault_id and v.user_id == ^user.id and is_nil(v.deleted_at)
                 )
               )
             end) do
          nil ->
            {:error, :vault_not_found}

          _vault ->
            approve(from(da in query, where: da.id == ^auth.id),
              user_id: user.id,
              vault_id: vault_id,
              status: "authorized",
              label: label,
              expires_at: DateTime.add(DateTime.utc_now(:second), @pickup_ttl_seconds)
            )
        end
    end
  end

  # `pending` still says "pending and unexpired", so the write itself decides:
  # a code is approved once, and one already used is never changed.
  defp approve(pending, changes) do
    from(da in pending, select: da)
    |> Repo.update_all([set: changes], skip_tenant_check: true)
    |> case do
      {1, [auth]} -> {:ok, auth}
      {0, _} -> {:error, :not_found_or_expired}
    end
  end

  @doc """
  Ends every approved code of `user_id` that no device has collected yet, for
  the paths that end all of the user's tokens. The caller holds
  `RefreshLeeway.lock_user!/1`, as an exchange does, so none is in flight.
  """
  @spec end_approved_codes(Ecto.UUID.t()) :: :ok
  def end_approved_codes(user_id) do
    # Not a tenant table: no RLS, and the tenant guard never fires here.
    _ =
      Repo.delete_all(
        from(da in DeviceAuthorization,
          where: da.user_id == ^user_id and da.status == "authorized"
        )
      )

    :ok
  end

  def exchange_device_code(device_code) do
    now = DateTime.utc_now()

    query =
      from(da in DeviceAuthorization,
        where: da.device_code == ^device_code and da.expires_at > ^now
      )

    case Repo.one(query, skip_tenant_check: true) do
      nil ->
        {:error, :expired_or_invalid}

      %{status: "pending"} ->
        {:error, :authorization_pending}

      %{status: "authorized", user_id: user_id} = auth when is_binary(user_id) ->
        with {:ok, _} = result <- consume_and_issue_tokens(auth) do
          _ = Engram.Onboarding.record_action(user_id, :plugin_connected)
          result
        end

      _other ->
        {:error, :expired_or_invalid}
    end
  end

  @doc """
  Rotates a refresh token: a new access token and the next refresh token.

  `next_refresh_token` is the next token as chosen, and already saved, by the
  client. When the reply is lost, the client sends the same pair again and gets
  the same `next` back (#3236), until cleanup deletes the old row a week after
  its rotation; from then on the pair is refused, like any unknown token.
  `next` never proves who is asking: the owner comes from the old token alone.
  Anything malformed counts as absent: the server mints the next token.
  """
  def refresh_access_token(raw_refresh_token, next_refresh_token \\ nil) do
    token_hash = hash_token(raw_refresh_token)
    next = client_token(next_refresh_token)

    # The owner, unlocked, only to take their lock; everything that decides is
    # re-read under it. Never `next`'s owner: anyone can store a token they
    # copied in their own account, and would sign this device in to it.
    case token_owner(token_hash) do
      nil ->
        {:error, :invalid_refresh_token}

      user_id ->
        # Owns the after-commit queue: a breach kill evicts and disconnects
        # only once the family's delete has committed.
        case Repo.transaction_after_commit(fn ->
               RefreshLeeway.lock_user!(user_id)
               classify_refresh(token_hash, next, DateTime.utc_now())
             end) do
          {:ok, result} -> result
          # `next` was taken (`create_refresh_token/5`): nothing was written.
          {:error, :invalid_refresh_token} = refused -> refused
        end
    end
  end

  defp token_owner(token_hash) do
    from(rt in DeviceRefreshToken, where: rt.token_hash == ^token_hash, select: rt.user_id)
    |> Repo.one(skip_tenant_check: true)
  end

  # A next token the client chose, or nil for anything not shaped like one of
  # ours. Never an error: shipped plugins read a 400 as a final sign-out.
  defp client_token(@refresh_token_prefix <> body = raw)
       when byte_size(body) == @refresh_token_body_chars do
    case Base.url_decode64(body, padding: false) do
      {:ok, bytes} when byte_size(bytes) == @refresh_token_bytes -> raw
      _ -> nil
    end
  end

  defp client_token(_), do: nil

  # Runs under `RefreshLeeway.lock_user!/1`, so no revoke of this user's
  # tokens can commit between this read and the child insert.
  defp classify_refresh(token_hash, nil, now), do: rotate(token_hash, nil, now, :none)

  # The client named its next token (#3236). Whether `next` is already stored
  # tells a first send from the repeat of one whose reply was lost. Apart from
  # that repeat, no `next` gets more out of `old` than `old` sent alone.
  defp classify_refresh(token_hash, next, now) do
    next_hash = hash_token(next)
    states = token_states([token_hash, next_hash])

    case {states[token_hash], states[next_hash]} do
      # `next == old`. Refused without a kill, whatever state `old` is in.
      _ when next_hash == token_hash ->
        {:error, :invalid_refresh_token}

      # `old` was deleted while this waited for the lock.
      {nil, _} ->
        {:error, :invalid_refresh_token}

      {_, nil} ->
        rotate(token_hash, next, now, :unknown)

      # `next` is the live successor of a replaced `old`: this rotation is
      # done, only its reply was lost. Ends when cleanup deletes `old`, a week
      # after its rotation.
      {%{revoked_at: %DateTime{}, family_id: fid} = old, %{revoked_at: nil, family_id: fid}} ->
        repeat_reply(old, next_hash, next, now)

      # Any other pair from one sign-in proves no more than `old` alone, so it
      # gets the same rules. A live `old` must rotate: a refusal would let a
      # thief ask again and again unseen, until the device rotates `old` and
      # the same request lands inside the leeway.
      {%{family_id: fid}, %{family_id: fid}} ->
        rotate(token_hash, nil, now, :replaced)

      # Another sign-in's token. Refused without a kill: it is no evidence that
      # `old` was stolen.
      _ ->
        {:error, :invalid_refresh_token}
    end
  end

  # Both tokens in one read, keyed by hash; an unknown one is absent. A family
  # never crosses users, so an equal `family_id` alone says "same owner".
  defp token_states(hashes) do
    from(rt in DeviceRefreshToken,
      where: rt.token_hash in ^hashes,
      select: {rt.token_hash, map(rt, [:family_id, :revoked_at])}
    )
    # Not a tenant table: no RLS (see `cleanup_expired/0`).
    |> Repo.all()
    |> Map.new()
  end

  # Nothing is written: `next` keeps its row, and its own expiry.
  defp repeat_reply(old, next_hash, next, now) do
    case usable_token(next_hash, now) do
      nil ->
        {:error, :invalid_refresh_token}

      token ->
        # `:past` is a sign-out this repeat prevented.
        leeway =
          if RefreshLeeway.within_window?(old.revoked_at, now), do: :inside, else: :past

        :telemetry.execute([:engram, :auth, :device_refresh_repeat], %{count: 1}, %{
          leeway: leeway
        })

        token_reply(token, next)
    end
  end

  # Looks the token up regardless of revocation state — a *revoked* token still
  # has to be classified (benign retry within leeway vs. reuse breach), not
  # silently rejected. Expired tokens are out of scope entirely. A refused
  # account's rows (`active_users/0`) are left for the revoke paths.
  defp usable_token(token_hash, now) do
    from(rt in DeviceRefreshToken,
      join: u in ^active_users(),
      on: u.id == rt.user_id,
      where: rt.token_hash == ^token_hash and rt.expires_at > ^now,
      preload: [user: u]
    )
    |> Repo.one(skip_tenant_check: true)
  end

  # Who may be given a token, on exchange and refresh alike: a deleted or
  # suspended account mints nothing (same rule as `Accounts.verify_password/2`).
  defp active_users,
    do: from(u in User, where: is_nil(u.deleted_at) and is_nil(u.suspended_at))

  # `next` (or nil: the server mints one) becomes the child's token.
  # `client_next` is what the client named, for the breach log only.
  defp rotate(token_hash, next, now, client_next) do
    case usable_token(token_hash, now) do
      nil ->
        {:error, :invalid_refresh_token}

      %{revoked_at: nil} = old_token ->
        # Active token: normal single-use rotation. Stamp revoked_at so the
        # leeway is measured from this first rotation and can't be slid forward.
        # Same transaction as the child insert: a concurrent retry never sees
        # the family with no live token.
        {1, _} =
          from(rt in DeviceRefreshToken, where: rt.id == ^old_token.id and is_nil(rt.revoked_at))
          |> Repo.update_all([set: [revoked_at: DateTime.truncate(now, :second)]],
            skip_tenant_check: true
          )

        RefreshLeeway.count_side_by_side(:device, old_token)
        issue_child(old_token, next)

      old_token ->
        cond do
          # Revoked within the leeway, family still live: benign retry (lost
          # rotation, concurrent request). Issue a child without re-revoking.
          RefreshLeeway.benign?(old_token, now) ->
            RefreshLeeway.count_reuse(:device, old_token)
            issue_child(old_token, next)

          # Reuse of a rotated token outside the leeway → breach (RFC 9700
          # §4.14.2). Invalidate the whole family so the legitimate holder of
          # the current token is forced to re-authenticate.
          RefreshLeeway.family_live?(old_token) ->
            invalidate_family(old_token, now, client_next)
            {:error, :invalid_refresh_token}

          # Family already dead (Disconnect, vault delete): refuse, and keep the
          # rows, which Disconnect's idempotency and the swap cooldown read.
          true ->
            {:error, :invalid_refresh_token}
        end
    end
  end

  @family_claim "dfid"

  @doc """
  Checks a device access token's family (`dfid`) against its refresh-token
  rows, the way `Engram.OAuth.expand_claims/1` checks an OAuth grant's `gid`.

    * no `dfid`: the claims as they are. Every device token minted before
      the claim existed, valid until its own `exp` (15 minutes); its next
      refresh mints one that names the family. Nothing is logged out.
    * a live family OF THE TOKEN'S USER: the claims.
    * a dead (every row revoked, or deleted) or foreign family, or a
      malformed id: `:revoked`. Callers refuse the request.

  Cached per family (`:device_family`); every revoke path evicts the families
  it killed (`families_revoked/2`).
  """
  @spec family_claims(map()) :: {:ok, map()} | :revoked
  def family_claims(%{@family_claim => fid} = claims) do
    with {:ok, family_id} <- Ecto.UUID.cast(fid),
         {:live, owner} <-
           Engram.Cache.fetch(:device_family, family_id, fn -> load_family(family_id) end),
         true <- is_binary(owner) and owner == claims["user_id"] do
      {:ok, claims}
    else
      _ -> :revoked
    end
  end

  def family_claims(claims), do: {:ok, claims}

  # A family is live while one of its rows is unrevoked: rotation always
  # leaves a live successor, and Disconnect, vault delete, logout-everywhere
  # and a breach kill revoke or delete every row (`RefreshLeeway.benign?/2`).
  defp load_family(family_id) do
    from(rt in DeviceRefreshToken,
      where: rt.family_id == ^family_id and is_nil(rt.revoked_at),
      limit: 1,
      select: rt.user_id
    )
    # Not a tenant table: no RLS (see `cleanup_expired/0`).
    |> Repo.one(skip_tenant_check: true)
    |> case do
      nil -> :revoked
      user_id -> {:live, user_id}
    end
  end

  @doc """
  After device families were revoked or deleted (a `{family_id, user_id,
  label}` per revoked token): once the caller's transaction commits, evicts each
  family's cached state here and on every peer, so its access tokens are refused
  at once, disconnects each owner's live sockets, so a socket riding one
  reconnects through the check, and records each family that ended
  (`Engram.SecurityEvents`). The eviction keeps the contract of
  `Engram.OAuth.grants_changed/1`.
  Nothing revoked, nothing happens. `disconnect: false` skips the kick for a
  caller that kicks the owner once itself
  (`Engram.Auth.SessionInvalidator.credentials_revoked/3`).
  """
  @spec families_revoked([{Ecto.UUID.t(), Ecto.UUID.t(), String.t() | nil}], keyword()) :: :ok
  def families_revoked(tokens, opts \\ []) do
    families = Enum.uniq_by(tokens, &elem(&1, 0))
    pairs = Enum.map(families, fn {family_id, user_id, _label} -> {family_id, user_id} end)

    # Eviction first: a slow event write must not keep a dead token working.
    :ok = Engram.Auth.SessionInvalidator.credentials_revoked(:device_family, pairs, opts)
    SecurityEvents.devices_revoked(families)
  end

  def cleanup_expired do
    cutoff = DateTime.utc_now() |> DateTime.add(-3600, :second)

    {auth_count, statuses} =
      from(da in DeviceAuthorization, where: da.expires_at < ^cutoff, select: da.status)
      |> Repo.delete_all(skip_tenant_check: true)

    # The user approved and saw "linked" in the browser, the device never came
    # for its tokens. Nothing else records that (Engram-obsidian#682).
    lost = Enum.count(statuses, &(&1 == "authorized"))

    if lost > 0 do
      Logger.warning(
        "device links approved but never collected: #{lost}",
        Engram.Logger.Metadata.with_category(:warning, :auth, [])
      )
    end

    revoke_cutoff = DateTime.utc_now() |> DateTime.add(-7 * 24 * 3600, :second)

    # Each predicate matches a partial index exactly
    # (device_refresh_tokens_revoked_at_index / _unrevoked_expires_at_index).
    {token_count, _} =
      from(rt in DeviceRefreshToken,
        where: not is_nil(rt.revoked_at) and rt.revoked_at < ^revoke_cutoff
      )
      |> Repo.delete_all(skip_tenant_check: true)

    # Expired without ever being rotated (an abandoned device). Expired tokens
    # are refused before revocation is looked at (refresh_access_token/1), so
    # deleting one changes no outcome. Same week of grace as revoked rows.
    {expired_count, _} =
      from(rt in DeviceRefreshToken,
        where: is_nil(rt.revoked_at) and rt.expires_at < ^revoke_cutoff
      )
      # Not a tenant table: no RLS, and the tenant guard never fires here.
      |> Repo.delete_all()

    {auth_count + token_count + expired_count, nil}
  end

  # ── Private ─────────────────────────────────────────────────────

  # `cred` marks the access token as a plugin (delegated) credential, so
  # `EngramWeb.Plugs.RequireSession` keeps it off session-only routes. `dfid`
  # names its refresh-token family, so a revoke ends the access token at once
  # (`family_claims/1`), not at `exp`.
  defp device_claims(family_id), do: %{"cred" => "device", @family_claim => family_id}

  # A code is exchanged once: the token is stored and the code marked used
  # together, or neither. The user lock serializes this with every other
  # exchange and with every revoke of the user's tokens.
  #
  # Token first: its foreign key locks the vault row, which a vault purge or an
  # account delete locks before the code's row. The other order could deadlock.
  #
  # The owner and the vault are read again under the lock: the account may have
  # been deleted or suspended, or the vault deleted, since the approval. That
  # refusal writes nothing, like a refused refresh, so the code is not marked
  # used. It gives nothing while the account is refused or the vault is in the
  # trash, and it still expires. The plugin reads the answer as final. A vault
  # delete still in flight waits for this lock, then revokes the new token
  # (`Connections.revoke_by_vault/2`).
  defp consume_and_issue_tokens(auth) do
    Repo.transaction_after_commit(fn ->
      RefreshLeeway.lock_user!(auth.user_id)
      user = active_user(auth.user_id) || Repo.rollback(:expired_or_invalid)

      if auth.vault_id not in Vaults.active_vault_ids(user.id),
        do: Repo.rollback(:expired_or_invalid)

      {:ok, tokens} = issue_first_tokens(auth, user)
      now = DateTime.utc_now()

      from(da in DeviceAuthorization,
        where: da.id == ^auth.id and da.status == "authorized" and da.expires_at > ^now
      )
      |> Repo.update_all([set: [status: "consumed"]], skip_tenant_check: true)
      |> case do
        {1, _} -> tokens
        {0, _} -> Repo.rollback(:expired_or_invalid)
      end
    end)
  end

  defp active_user(user_id) do
    # Not a tenant table: no RLS (see `cleanup_expired/0`).
    Repo.one(from(u in active_users(), where: u.id == ^user_id))
  end

  defp issue_first_tokens(auth, user) do
    family_id = Ecto.UUID.generate()
    access_token = Accounts.generate_jwt(user, device_claims(family_id))

    {raw_refresh, _hash} =
      create_refresh_token(
        auth.user_id,
        auth.vault_id,
        family_id,
        auth.label,
        new_refresh_token()
      )

    :ok = SecurityEvents.device_linked(auth.user_id, family_id, auth.label)

    {:ok,
     %{
       access_token: access_token,
       refresh_token: raw_refresh,
       vault_id: auth.vault_id,
       user_email: user.email,
       user: user,
       expires_in: Engram.Token.ttl_seconds()
     }}
  end

  # Rotate the verified old token into a fresh one within its family, minting a
  # new access token. Inherits the old token's owner, so a token can only ever
  # mint tokens for its own user/vault.
  defp issue_child(old_token, next) do
    {raw_refresh, _hash} =
      create_refresh_token(
        old_token.user_id,
        old_token.vault_id,
        old_token.family_id,
        old_token.label,
        next || new_refresh_token()
      )

    token_reply(old_token, raw_refresh)
  end

  # A new access token for `token`'s owner and family, with `raw_refresh`.
  defp token_reply(token, raw_refresh) do
    {:ok,
     %{
       access_token: Accounts.generate_jwt(token.user, device_claims(token.family_id)),
       refresh_token: raw_refresh,
       expires_in: Engram.Token.ttl_seconds()
     }}
  end

  # Reuse breach: hard-delete the entire family. Deleting (rather than stamping
  # revoked_at) is deliberate — a freshly-revoked current token would otherwise
  # fall inside the leeway window and be mistaken for a benign retry, defeating
  # the revocation. Scoped by family_id (owner-bound, a family never crosses
  # users), so only the compromised lineage is touched.
  #
  # `seconds_since_revoked` splits the causes apart: seconds means a concurrent
  # duplicate presentation, hours means a second device sharing a synced token
  # or a rotation the client never persisted.
  #
  # `client_next` says whether the client has the lost-reply fix (#3236):
  # `:none` is one without it. A fixed one sends `:unknown` (a token not stored
  # here) or `:replaced` (one of this family, itself used up).
  defp invalidate_family(old_token, now, client_next) do
    Logger.warning(
      "device refresh-token reuse detected; revoking family",
      Engram.Logger.Metadata.with_category(:warning, :auth,
        family_id: old_token.family_id,
        user_id: old_token.user_id,
        seconds_since_revoked: DateTime.diff(now, old_token.revoked_at),
        client_next: client_next
      )
    )

    from(rt in DeviceRefreshToken, where: rt.family_id == ^old_token.family_id)
    |> Repo.delete_all(skip_tenant_check: true)

    families_revoked([{old_token.family_id, old_token.user_id, old_token.label}])
  end

  # A nil family_id starts a new family (fresh login); rotation passes the old
  # token's family_id to keep the lineage together.
  defp create_refresh_token(user_id, vault_id, family_id, label, raw) do
    token_hash = hash_token(raw)

    expires_at =
      DateTime.utc_now()
      |> DateTime.add(@refresh_token_ttl_days * 24 * 3600, :second)
      |> DateTime.truncate(:second)

    %DeviceRefreshToken{}
    |> DeviceRefreshToken.changeset(%{
      token_hash: token_hash,
      family_id: family_id || Ecto.UUID.generate(),
      user_id: user_id,
      vault_id: vault_id,
      label: label,
      expires_at: expires_at
    })
    |> Repo.insert(skip_tenant_check: true)
    |> case do
      {:ok, _} ->
        {raw, token_hash}

      # A client-chosen token another user stored since `token_states/1` (that
      # user's lock is not ours). Undo the whole rotation: `old` stays live.
      {:error, %{errors: [token_hash: _]}} ->
        Repo.rollback(:invalid_refresh_token)

      {:error, changeset} ->
        raise Ecto.InvalidChangesetError, action: :insert, changeset: changeset
    end
  end

  defp new_refresh_token,
    do: OneTimeToken.raw(prefix: @refresh_token_prefix, bytes: @refresh_token_bytes)

  defp hash_token(raw), do: OneTimeToken.hash(raw)

  # User codes are typed by a human to authorize a device, so a predictable
  # PRNG (Enum.random/:rand) is a brute-force/guessing weakness. Draw each
  # character from a CSPRNG with rejection sampling to avoid modulo bias.
  defp generate_user_code do
    "#{random_code_part(4)}-#{random_code_part(4)}"
  end

  defp random_code_part(length) do
    for _ <- 1..length, into: "", do: <<Enum.at(@user_code_chars, random_index())>>
  end

  defp random_index do
    n = length(@user_code_chars)
    # Reject the high bytes that would skew the modulo distribution.
    max = 256 - rem(256, n)
    byte = :crypto.strong_rand_bytes(1) |> :binary.first()

    if byte < max, do: rem(byte, n), else: random_index()
  end
end
