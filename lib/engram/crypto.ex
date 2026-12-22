defmodule Engram.Crypto do
  @moduledoc """
  Public API for encryption. Wraps the KeyProvider behaviour and DekCache.

  Lazy DEK provisioning: users get a DEK only when encryption is first needed.
  """

  import Ecto.Query, only: [from: 2]

  alias Engram.Accounts
  alias Engram.Accounts.User
  alias Engram.Crypto.{DekCache, DekUnavailableError, Envelope, KeyProvider}
  alias Engram.Crypto.KeyProvider.Resolver
  alias Engram.Logger.DecryptFailure
  alias Engram.Logger.Metadata
  alias Engram.Notes.{BodyRead, BodyShadow, BodyStamp}
  alias Engram.Repo

  require Logger

  # T3.6 / H1 — per-row encryption format version.
  #   1 = legacy: ciphertext was written with empty AAD (`<<>>`).
  #   2 = AAD-bound: ciphertext is bound to `<table> 0 <column> 0 <16-byte uuid>`
  #       (NUL-separated, see `aad_for_row/3`; or
  #       "qdrant:<collection>:<qdrant_id>:<field>" for Qdrant payloads).
  # Writers stamp `:aad_bound` (= 2) on every new row. Reads dispatch on the
  # row's stored value: legacy rows decrypt with empty AAD, AAD-bound rows
  # reconstruct the bind string from the row's identity.
  #
  # Distinct from `users.dek_version` (master-key generation, T3.5) and from
  # the wrap-format byte on `users.encrypted_dek` (0x01 = no AAD,
  # 0x02 = AAD-bound, T3.6). The three version concepts are intentionally
  # orthogonal — a user can hold an AAD-bound wrapped DEK (0x02) while still
  # carrying legacy `dek_version=1` rows pending the rebind backfill, or vice
  # versa during the migration window.
  @row_version_legacy 1
  @row_version_aad_bound 2

  @doc "Per-row encryption format version stamped on AAD-bound writes."
  def row_version_aad_bound, do: @row_version_aad_bound

  @doc "Per-row legacy version (no AAD)."
  def row_version_legacy, do: @row_version_legacy

  @doc """
  AAD for a relational row's column. T3.6 / H1.

  The PG18+UUIDv7 rework swapped all domain PKs from bigserial to UUID.
  `row_id` is now a canonical UUID string ("01923a4b-cdef-7000-89ab-cdef01234567");
  this encoder validates it and packs the 16 raw bytes into the AAD. Non-UUID
  input raises — every legacy `Integer.to_string/1` and `to_string/1` coercion
  at the call sites was dropped in the same wave.

  Format: `<table>\\0<column>\\0<16-byte-uuid>`. Distinct from the legacy
  `"<table>:<column>:<bigint>"` format; no migration window exists because
  the schema swap is destructive (no in-place backfill of UUID PKs).
  """
  @spec aad_for_row(atom() | binary(), atom() | binary(), binary()) :: binary()
  def aad_for_row(table, column, row_id),
    do: aad_prefix(table, column) <> encode_row_id(row_id)

  @doc """
  The row-independent head of `aad_for_row/3`: `<table> 0 <column> 0`. The one
  place the v2 AAD shape is defined; `Envelope`'s compression policy matches on it.
  """
  @spec aad_prefix(atom() | binary(), atom() | binary()) :: binary()
  def aad_prefix(table, column) when is_atom(table), do: aad_prefix(Atom.to_string(table), column)

  def aad_prefix(table, column) when is_atom(column),
    do: aad_prefix(table, Atom.to_string(column))

  def aad_prefix(table, column) when is_binary(table) and is_binary(column),
    do: table <> <<0>> <> column <> <<0>>

  defp encode_row_id(row_id) when is_binary(row_id) do
    case Ecto.UUID.dump(row_id) do
      {:ok, raw} ->
        raw

      :error ->
        raise ArgumentError,
              "aad_for_row: row_id must be a canonical UUID string, got: " <>
                inspect(row_id)
    end
  end

  defp encode_row_id(other),
    do:
      raise(
        ArgumentError,
        "aad_for_row: row_id must be a canonical UUID string, got: " <> inspect(other)
      )

  @doc "AAD string for a Qdrant payload field. Bound to point UUID, not chunk_index."
  @spec aad_for_qdrant(binary(), binary(), atom() | binary()) :: binary()
  def aad_for_qdrant(collection, qdrant_id, field) when is_atom(field),
    do: aad_for_qdrant(collection, qdrant_id, Atom.to_string(field))

  def aad_for_qdrant(collection, qdrant_id, field)
      when is_binary(collection) and is_binary(qdrant_id) and is_binary(field),
      do: "qdrant:" <> collection <> ":" <> qdrant_id <> ":" <> field

  @doc "AAD string for a wrapped DEK. Binds the wrap to the user it belongs to."
  @spec aad_for_wrapped_dek(term()) :: binary()
  def aad_for_wrapped_dek(user_id), do: "dek:v1:" <> to_string(user_id)

  @doc """
  True when a row at `dek_version` binds its ciphertext to its own id (AAD),
  false for a legacy empty-AAD row. The one rule every decrypt applies, batch
  or per row. `nil` reads as bound: Erlang term order puts an atom above any
  integer, which is what the guard below has always done.
  """
  @spec aad_bound?(integer() | nil) :: boolean()
  def aad_bound?(dek_version), do: dek_version >= @row_version_aad_bound

  @doc """
  The AAD of `table.column` on `row` (a struct with `id` and
  `dek_version`), for an encrypt or decrypt of that row's envelope: the
  bind string when `aad_bound?/1`, `<<>>` for a legacy row or anything
  without a `dek_version`.
  """
  @spec row_aad(term(), atom(), atom()) :: binary()
  def row_aad(%_{dek_version: v} = row, table, column), do: row_aad(table, column, row.id, v)
  def row_aad(_row, _table, _column), do: <<>>

  @doc "`row_aad/3` for a row read as bare values."
  @spec row_aad(atom(), atom(), Ecto.UUID.t(), integer() | nil) :: binary()
  def row_aad(table, column, id, dek_version) do
    if aad_bound?(dek_version), do: aad_for_row(table, column, id), else: <<>>
  end

  @doc """
  Ensures the user has a wrapped DEK stored. Idempotent — returns the user
  untouched if `encrypted_dek` is already present.
  """
  @spec ensure_user_dek(User.t()) :: {:ok, User.t()} | {:error, term()}
  def ensure_user_dek(%User{encrypted_dek: blob} = user) when is_binary(blob) do
    mark_sensitive()
    {:ok, user}
  end

  def ensure_user_dek(%User{id: user_id}) do
    mark_sensitive()

    case stored_dek(user_id) do
      {:ok, _user} = ok -> ok
      :none -> provision_dek(user_id)
    end
  end

  @doc """
  `ensure_user_dek/1`, then loads the DEK so it is cached. For a request that
  is about to read a body, take a lock or open a transaction: every KMS call it
  needs happens here, and a KMS failure is returned before any of that.
  """
  @spec ensure_dek_loaded(User.t()) :: {:ok, User.t()} | {:error, term()}
  def ensure_dek_loaded(%User{} = user) do
    with {:ok, user} <- ensure_user_dek(user),
         {:ok, _dek} <- get_dek(user),
         do: {:ok, user}
  end

  defp stored_dek(user_id) do
    case user_row!(from(u in User, where: u.id == ^user_id)) do
      %User{encrypted_dek: blob} = user when is_binary(blob) -> {:ok, user}
      %User{} -> :none
    end
  end

  defp user_row!(query), do: Repo.one!(query, skip_tenant_check: true)

  # The wrap is a KMS call that can stall for seconds, so it runs before the
  # transaction in store_dek/3, holding no connection and no row lock.
  # Concurrent first writes can therefore each wrap a DEK of their own;
  # store_dek/3 keeps the first and the others use that one.
  defp provision_dek(user_id) do
    provider = Resolver.provider_for(user_id)
    dek = provider.generate_dek()

    case provider.wrap_dek(dek, %{user_id: user_id}) do
      {:ok, wrapped} ->
        store_dek(user_id, dek, %{
          encrypted_dek: wrapped,
          dek_version: 1,
          key_provider: Atom.to_string(provider.name())
        })

      {:error, _reason} = error ->
        # Another first write may have stored one while this wrap failed.
        with :none <- stored_dek(user_id), do: error
    end
  end

  # T3.1 / C1: compare-and-set under `SELECT ... FOR UPDATE`. A second writer
  # blocks until the first commits, then sees its `encrypted_dek` and drops its
  # own DEK. Without the re-check under the lock, last-write-wins would
  # permanently corrupt any ciphertext written under the loser's DEK.
  #
  # `dek` leaves this function only through `DekCache.put/2`, AFTER the
  # transaction that stored it: a DEK that was not stored, or was rolled back,
  # must never be cached.
  defp store_dek(user_id, dek, attrs) do
    txn_result =
      Repo.transaction(fn ->
        locked = user_row!(from(u in User, where: u.id == ^user_id, lock: "FOR UPDATE"))

        case locked do
          %User{encrypted_dek: blob} when is_binary(blob) ->
            {:existing, locked}

          %User{} ->
            case Accounts.update_user_encryption(locked, attrs) do
              {:ok, updated} -> {:provisioned, updated}
              {:error, changeset} -> Repo.rollback(changeset)
            end
        end
      end)

    case txn_result do
      {:ok, {:existing, user}} ->
        {:ok, user}

      {:ok, {:provisioned, user}} ->
        :ok = DekCache.put(user.id, dek)
        {:ok, user}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Renders a `get_dek/1` error reason as a short, log-safe string.

  The reasons `get_dek/1` returns are plain atoms defined in this codebase
  (`:no_dek`, `:unrecognised_blob`, `:malformed_wrapped_blob`,
  `:kms_access_denied`, ...) — safe to surface by name. Some KeyProvider
  errors nest an arbitrary term (e.g. `{:kms_decrypt_failed, reason}`, where
  `reason` can be a raw AWS SDK error carrying request context); the
  catch-all keeps that out of logs and error messages instead of
  `inspect/1`-ing it into them.
  """
  @spec format_dek_error(term()) :: String.t()
  def format_dek_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  def format_dek_error(_reason), do: "dek_unwrap_failed"

  @doc """
  Reloads a user whose `encrypted_dek` is nil in memory.

  `get_dek/1` answers `:no_dek` from the STRUCT when its `encrypted_dek` is
  nil (only a non-nil blob is re-read from the DB), so a caller holding a copy
  taken before provisioning gets `:no_dek` for a user who has a DEK. That is only a
  missed cache normally — but a folder-delete guard reads `:no_dek` as "nothing
  encrypted here", so a stale struct could make a full folder look empty.
  """
  @spec fresh_user(User.t()) :: User.t()
  def fresh_user(%User{encrypted_dek: nil} = user), do: Engram.Repo.reload!(user)
  def fresh_user(%User{} = user), do: user

  @dek_load_retries 2

  # DEK failures that clear on retry: the load stalled behind another loader (a
  # slow KMS call) or kept losing its claim, or KMS throttled it, was down or
  # could not be reached, on a load (unwrap) or on the first write that creates
  # the DEK (`:kms_encrypt_failed`, the wrap). Not a crypto fault. A refusal
  # (access denied, a disabled or missing key), a blob that does not open and
  # any error not listed here are permanent.
  @transient_dek_errors [
    :dek_load_timeout,
    :dek_load_contended,
    :kms_throttled,
    {:kms_decrypt_failed, :network_error},
    {:kms_encrypt_failed, :throttled},
    {:kms_encrypt_failed, :network_error}
  ]

  @doc """
  True for a `get_dek/1` or `ensure_user_dek/1` error that a retry can clear (`#{inspect(@transient_dek_errors)}`).
  The web layer answers these with a retryable 503, every other DEK error
  with a 500.
  """
  @spec transient_dek_error?(term()) :: boolean()
  def transient_dek_error?(reason), do: reason in @transient_dek_errors

  @doc """
  What a background job does with a user whose DEK it could not load
  (`nil` = the user row is gone, else `get_dek/1`'s error): `:park` when
  no retry can ever succeed, `:later` otherwise. Pure, so callers and tests
  share one mapping.

  Parks: a missing user, `:no_dek`, and a wrapped blob no provider reads
  (`:unrecognised_blob`, `:malformed_wrapped_blob`). Everything else is
  `:later`: a provider throttle, outage or denial (`:kms_*`), a load timeout
  or contention (`:dek_load_timeout`, `:dek_load_contended`), and
  `:invalid_wrapping`, an authentication failure that a missed
  `MASTER_KEY_VERSION` bump also gives for every user until the operator
  fixes it (docs/context/encryption-operations.md, the M4 footgun).
  """
  @spec key_outcome(nil | {:error, term()}) :: :park | :later
  def key_outcome(nil), do: :park

  def key_outcome({:error, reason})
      when reason in [:no_dek, :unrecognised_blob, :malformed_wrapped_blob],
      do: :park

  def key_outcome({:error, _reason}), do: :later

  @doc """
  The owner's DEK for a backfill walk, or what to do with their rows when it
  does not load: `{:ok, dek}`, else `{key_outcome/1, key_reason/1}`. A user
  mid DEK rotation is `{:later, :rotation_in_progress}`: the walk leaves the
  rows and a later walk retries them. Used by `BackfillNoteNames`.
  """
  @spec walk_dek(User.t() | nil) :: {:ok, binary()} | {:park | :later, atom()}
  def walk_dek(user) do
    with %User{} <- user,
         :ok <- Engram.Crypto.RotationGate.check_user(user),
         {:ok, dek} <- get_dek(user) do
      {:ok, dek}
    else
      failed -> {key_outcome(failed), key_reason(failed)}
    end
  end

  @doc """
  The bounded label of a failed key load, for the counters and logs next to
  `key_outcome/1`: `:no_user` for a missing user, the error atom, or
  `:dek_error` for anything else (never the term itself).
  """
  @spec key_reason(nil | {:error, term()}) :: atom()
  def key_reason(nil), do: :no_user
  def key_reason({:error, reason}) when is_atom(reason), do: reason
  def key_reason({:error, _}), do: :dek_error

  @doc """
  Returns the plaintext DEK for a user, unwrapping via the provider if not cached.
  """
  @spec get_dek(User.t()) :: {:ok, <<_::256>>} | {:error, term()}
  def get_dek(%User{encrypted_dek: nil}), do: {:error, :no_dek}

  def get_dek(%User{id: user_id} = user) do
    mark_sensitive()

    case DekCache.fetch(user_id) do
      {:ok, dek, generation} ->
        loaded(user_id, dek, generation)

      :miss ->
        load_dek(user, @dek_load_retries)
    end
  end

  @doc """
  `:ok` once `user`'s key is loaded (or they have none, so nothing encrypted
  either), else `get_dek/1`'s error. For a read that skips rows it cannot
  decrypt: ask first, or a key outage reads as every row damaged.
  """
  @spec key_ready(User.t()) :: :ok | {:error, term()}
  def key_ready(user) do
    case get_dek(user) do
      {:ok, _dek} -> :ok
      {:error, :no_dek} -> :ok
      {:error, _reason} = err -> err
    end
  end

  @doc """
  `user`'s DEK for a read whose empty answer means "nothing is there": nil
  only when they have none, so nothing encrypted either. A key that exists but
  does not load raises `DekUnavailableError`, since the caller cannot tell.
  """
  @spec dek_or_nil!(User.t()) :: <<_::256>> | nil
  def dek_or_nil!(user) do
    case get_dek(user) do
      {:error, :no_dek} -> nil
      result -> unwrap_key!(result)
    end
  end

  @doc "`dek_or_nil!/1` for a read that already found encrypted rows: no key raises too."
  @spec dek!(User.t()) :: <<_::256>>
  def dek!(user), do: user |> get_dek() |> unwrap_key!()

  @doc """
  The value of a call that can only fail on the user's key: its error is
  raised as `DekUnavailableError`, so no caller can read it as "nothing".
  """
  # `{:error, reason}` is taken too. Dialyzer wants only what returns here.
  @spec unwrap_key!({:ok, value}) :: value when value: term()
  def unwrap_key!({:ok, value}), do: value
  def unwrap_key!({:error, reason}), do: raise(DekUnavailableError, reason)

  @doc "`dek_filter_key/1` under the rule of `dek_or_nil!/1`."
  @spec filter_key_or_nil!(User.t()) :: binary() | nil
  def filter_key_or_nil!(user) do
    if dek = dek_or_nil!(user), do: dek_filter_key_from_bytes(dek)
  end

  @doc "`dek_filter_key/1` under the rule of `dek!/1`."
  @spec filter_key!(User.t()) :: binary()
  def filter_key!(user), do: user |> dek!() |> dek_filter_key_from_bytes()

  # Single flight: one caller per node unwraps, concurrent misses wait for its
  # DEK or share its error. A `:retry` (loader died, or an invalidate landed)
  # asks again; past the budget the caller fails rather than claim over the
  # holder, so contention never turns into competing unwraps.
  defp load_dek(user, retries) do
    case DekCache.claim_or_await(user.id) do
      {:ok, dek, generation} -> loaded(user.id, dek, generation)
      {:error, _} = err -> err
      {:claimed, token} -> load_claimed(user, token)
      :retry when retries > 0 -> load_dek(user, retries - 1)
      :retry -> {:error, :dek_load_contended}
    end
  end

  # A gated write is refused if the key moved since (`RotationGate`).
  defp loaded(user_id, dek, generation) do
    :ok = Engram.Crypto.RotationGate.key_loaded(user_id, generation)
    {:ok, dek}
  end

  # Claim BEFORE reading the blob: a flip that commits after the read
  # invalidates the slot, and put_if_claimed then refuses to store the
  # retired DEK this call unwrapped. A raise (DB error in wrapped_dek, a
  # provider bug) must release too: callers that rescue keep the loader
  # alive, so its monitor would never fire and waiters would sit out the
  # await budget.
  defp load_claimed(%User{id: user_id} = user, token) do
    case unwrap_and_cache(user_id, token, wrapped_dek(user)) do
      {:ok, _dek} = ok ->
        ok

      {:error, reason} = err ->
        :ok = DekCache.release(user_id, token, reason)
        err
    end
  catch
    kind, reason ->
      :ok = DekCache.release(user_id, token, :dek_load_crashed)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # The wrapped DEK as the DB holds it NOW, not as the caller's struct does:
  # the struct may come from the `:user` cache and predate a DEK rotation's
  # final flip, and unwrapping that retired blob would put the old DEK back
  # into DekCache for its whole TTL. One query per DekCache miss (hourly).
  # A struct with no row (built, never inserted) keeps its own blob.
  defp wrapped_dek(%User{id: user_id} = user) do
    case Engram.Repo.one(
           from(u in User,
             where: u.id == ^user_id,
             select: {u.encrypted_dek, u.dek_version, u.dek_generation}
           ),
           skip_tenant_check: true
         ) do
      nil -> {user.encrypted_dek, user.dek_version, user.dek_generation}
      fresh -> fresh
    end
  end

  defp unwrap_and_cache(_user_id, _token, {nil, _version, _generation}), do: {:error, :no_dek}

  defp unwrap_and_cache(user_id, token, {blob, dek_version, generation}) do
    with {:ok, dek, source_provider} <- unwrap_blob(user_id, blob, dek_version) do
      _ = DekCache.put_if_claimed(user_id, token, dek, nil, generation)
      maybe_enqueue_lazy_migration(user_id, source_provider)
      loaded(user_id, dek, generation)
    end
  end

  @doc """
  The key a rotation saved for this user (`users.encrypted_dek_pending`).
  Never cached: until the rotation finishes, the user's key is the old one.
  """
  @spec open_pending_dek(User.t()) :: {:ok, <<_::256>>} | {:error, term()}
  def open_pending_dek(%User{id: user_id, encrypted_dek_pending: blob, dek_version: version})
      when is_binary(blob) do
    mark_sensitive()

    with {:ok, dek, _provider} <- unwrap_blob(user_id, blob, version), do: {:ok, dek}
  end

  # Phase 3 — dispatch unwrap by blob tag, not by Resolver.provider/0.
  # Lets mixed-state fleets read seamlessly during Local↔KMS backfill
  # windows. Writes still follow Resolver (see ensure_user_dek/1).
  defp unwrap_blob(user_id, blob, dek_version) do
    # T3.5 / M4 — pass user.dek_version + master_key_version so the
    # provider can gate the `_PREVIOUS` fallback (audit M4).
    ctx = %{
      user_id: user_id,
      dek_version: dek_version,
      master_key_version: Engram.Crypto.Config.master_key_version()
    }

    with {:ok, provider} <- KeyProvider.identify_from_blob(blob),
         {:ok, dek} <- provider.unwrap_dek(blob, ctx),
         do: {:ok, dek, provider}
  end

  # Phase 3 — fire-and-forget lazy migration. Never blocks the read path,
  # never raises. Oban uniqueness `[:user_id, :target_provider]` collapses
  # duplicate enqueues against the active backfill drain.
  defp maybe_enqueue_lazy_migration(user_id, source_provider) do
    configured = Resolver.provider()

    if source_provider != configured do
      target_atom =
        case configured do
          Engram.Crypto.KeyProvider.Local -> :local
          Engram.Crypto.KeyProvider.AwsKms -> :aws_kms
          _ -> nil
        end

      if target_atom do
        try do
          _ =
            %{"user_id" => user_id, "target_provider" => Atom.to_string(target_atom)}
            |> Engram.Workers.MigrateUserProvider.new()
            |> Oban.insert()

          :ok
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
      end
    end

    :ok
  end

  # T3.3 / M9 — mark every caller process that touches a plaintext DEK as
  # `:sensitive`, so its heap is excluded from any future BEAM crash dump.
  # Set-once-per-process: process_flag/2 is sticky for the process lifetime.
  # Cost is negligible — Phoenix request handlers and Oban workers process
  # encryption-bearing requests on essentially every job.
  @compile {:inline, mark_sensitive: 0}
  defp mark_sensitive do
    :erlang.process_flag(:sensitive, true)
    :ok
  end

  @doc """
  Encrypts a Yjs CRDT state binary under the user's DEK, AAD-bound to the
  note row (`aad_for_row(:notes, :crdt_state, note_id)`). Returns the
  `{ciphertext, nonce}` pair the caller stamps into `crdt_state_ciphertext`
  / `crdt_state_nonce`. Posture C — same envelope as every other note column.
  """
  @spec encrypt_crdt_state(binary(), User.t(), String.t()) ::
          {:ok, {binary(), binary()}} | {:error, term()}
  def encrypt_crdt_state(state, %User{} = user, note_id)
      when is_binary(state) and is_binary(note_id) do
    with {:ok, user} <- ensure_user_dek(user),
         {:ok, dek} <- get_dek(user) do
      aad = aad_for_row(:notes, :crdt_state, note_id)
      {ct, nonce} = Envelope.encrypt(state, dek, aad)
      {:ok, {ct, nonce}}
    end
  end

  @doc """
  Encrypts a vault's index Yjs state (`filemeta_v0`, #1151) under the user's
  DEK, AAD-bound to the `vault_index_states` row.

  Separate from `encrypt_crdt_state/3` because the AAD binds to the VAULT, not
  a note — the index is per-vault and its row is keyed by `vault_id`. Binding
  it means a snapshot copied onto another vault's row fails to decrypt instead
  of silently handing that vault someone else's file index.
  """
  @spec encrypt_index_state(binary(), User.t(), String.t()) ::
          {:ok, {binary(), binary()}} | {:error, term()}
  def encrypt_index_state(state, %User{} = user, vault_id)
      when is_binary(state) and is_binary(vault_id) do
    with {:ok, user} <- ensure_user_dek(user),
         {:ok, dek} <- get_dek(user) do
      aad = aad_for_row(:vault_index_states, :state, vault_id)
      {ct, nonce} = Envelope.encrypt(state, dek, aad)
      {:ok, {ct, nonce}}
    end
  end

  @doc """
  Decrypts a `VaultIndexState` row into the raw Yjs v1 state binary.

  Always AAD-bound: the table was created after the AAD migration, so unlike
  the note columns there is no legacy `dek_version < 2` empty-AAD case to fall
  back to. A row that will not decrypt is an error, never an empty index —
  silently binding an empty doc would look exactly like a fresh vault and let a
  later checkpoint overwrite the real snapshot with nothing.
  """
  @spec decrypt_index_state(Engram.Notes.VaultIndexState.t(), User.t()) ::
          {:ok, binary()} | {:error, term()}
  def decrypt_index_state(%Engram.Notes.VaultIndexState{} = row, %User{} = user) do
    aad = aad_for_row(:vault_index_states, :state, row.vault_id)

    with {:ok, dek} <- get_dek(user) do
      case Envelope.decrypt(row.state_ciphertext, row.state_nonce, dek, aad) do
        {:ok, state} -> {:ok, state}
        :error -> {:error, :decrypt_failed}
      end
    end
  end

  @doc """
  Encrypts one `filemeta_v0` update for the index tail log (#1391).

  AAD binds to the LOG ROW's id, not the vault, because each row is an
  independent append that is later pruned by exact id — binding to the vault
  would make every row of a vault interchangeable under AAD.
  """
  @spec encrypt_index_update(binary(), User.t(), String.t()) ::
          {:ok, {binary(), binary()}} | {:error, term()}
  def encrypt_index_update(update, %User{} = user, row_id)
      when is_binary(update) and is_binary(row_id) do
    with {:ok, user} <- ensure_user_dek(user),
         {:ok, dek} <- get_dek(user) do
      aad = aad_for_row(:vault_index_update_log, :update, row_id)
      {ct, nonce} = Envelope.encrypt(update, dek, aad)
      {:ok, {ct, nonce}}
    end
  end

  @doc """
  Decrypts one index tail row into the raw Yjs v1 update binary.
  """
  @spec decrypt_index_update(Engram.Notes.VaultIndexUpdateLog.t(), User.t()) ::
          {:ok, binary()} | {:error, term()}
  def decrypt_index_update(%Engram.Notes.VaultIndexUpdateLog{} = row, %User{} = user) do
    aad = aad_for_row(:vault_index_update_log, :update, row.id)

    with {:ok, dek} <- get_dek(user) do
      case Envelope.decrypt(row.update_ciphertext, row.update_nonce, dek, aad) do
        {:ok, update} -> {:ok, update}
        :error -> {:error, :decrypt_failed}
      end
    end
  end

  @doc """
  Decrypts a note's `crdt_state_ciphertext` into the raw Yjs v1 state binary.
  Returns `{:ok, nil}` when the column is unpopulated (lazy-seed case).
  Legacy `dek_version < 2` rows decrypt with empty AAD; AAD-bound rows
  reconstruct the bind string from the row id (mirrors `row_aad/3`).
  """
  @spec decrypt_crdt_state(Engram.Notes.Note.t(), User.t()) ::
          {:ok, binary() | nil} | {:error, term()}
  def decrypt_crdt_state(%Engram.Notes.Note{crdt_state_ciphertext: nil}, _user), do: {:ok, nil}

  def decrypt_crdt_state(%Engram.Notes.Note{} = note, %User{} = user) do
    with {:ok, dek} <- get_dek(user), do: decrypt_crdt_state_under(note, dek)
  end

  @doc """
  `decrypt_crdt_state/2` for a caller that goes on without the state when it
  is damaged: `{:error, :decrypt_failed}` means that and nothing else. A key
  that does not load raises (`dek!/1`).
  """
  @spec open_crdt_state!(Engram.Notes.Note.t(), User.t()) ::
          {:ok, binary() | nil} | {:error, :decrypt_failed}
  def open_crdt_state!(%Engram.Notes.Note{crdt_state_ciphertext: nil}, _user), do: {:ok, nil}
  def open_crdt_state!(note, user), do: decrypt_crdt_state_under(note, dek!(user))

  @doc "`decrypt_crdt_state/2` under a DEK the caller already holds."
  @spec decrypt_crdt_state_under(Engram.Notes.Note.t(), <<_::256>>) ::
          {:ok, binary() | nil} | {:error, :decrypt_failed}
  def decrypt_crdt_state_under(%Engram.Notes.Note{crdt_state_ciphertext: nil}, _dek),
    do: {:ok, nil}

  def decrypt_crdt_state_under(%Engram.Notes.Note{} = note, dek) do
    aad = row_aad(note, :notes, :crdt_state)

    case Envelope.decrypt(note.crdt_state_ciphertext, note.crdt_state_nonce, dek, aad) do
      {:ok, state} -> {:ok, state}
      :error -> {:error, :decrypt_failed}
    end
  end

  @doc """
  Encrypts `content` + `title` from `attrs` and replaces them with
  `_ciphertext` + `_nonce` keys. Phase B.4: encryption is mandatory — there
  is no `vault.encrypted` flag and no passthrough path.

  Phase B.3: `tags` are encrypted into `tags_ciphertext` by every write via
  `Engram.Notes.phase_b_keyword_for/4`. This helper does not touch tags —
  that's a Phase B contract.
  """
  @spec encrypt_note_fields(map(), User.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def encrypt_note_fields(attrs, %User{} = user, note_id) when is_binary(note_id) do
    with {:ok, user} <- ensure_user_dek(user),
         {:ok, dek} <- get_dek(user) do
      content = Map.get(attrs, :content) || Map.get(attrs, "content") || ""
      title = Map.get(attrs, :title) || Map.get(attrs, "title") || ""

      content_aad = aad_for_row(:notes, :content, note_id)
      title_aad = aad_for_row(:notes, :title, note_id)
      {content_ct, content_nonce} = Envelope.encrypt(content, dek, content_aad)
      {title_ct, title_nonce} = Envelope.encrypt(title, dek, title_aad)

      {:ok,
       attrs
       |> Map.drop([:content, :title, "content", "title"])
       |> Map.put(:id, note_id)
       |> Map.put(:dek_version, @row_version_aad_bound)
       |> Map.put(:content_ciphertext, content_ct)
       |> Map.put(:content_nonce, content_nonce)
       |> Map.put(:title_ciphertext, title_ct)
       |> Map.put(:title_nonce, title_nonce)}
    end
  end

  @doc """
  If note has ciphertext columns populated, decrypt them into the matching
  plaintext virtual fields. Phase 4 ciphertext (`content` / `title` / `tags`)
  and Phase B ciphertext (`path` / `folder`) are decrypted independently — a
  note can have one set populated and not the other (e.g., legacy unencrypted
  vault that has been B.1-backfilled but not Phase 4-encrypted).

  Returns `{:ok, note}` unchanged when no ciphertext is present.
  """
  @spec maybe_decrypt_note_fields(Engram.Notes.Note.t(), User.t()) ::
          {:ok, Engram.Notes.Note.t()} | {:error, term()}
  def maybe_decrypt_note_fields(%Engram.Notes.Note{} = note, %User{} = user),
    do: decrypt_note_fields(note, user, :read)

  @doc """
  `maybe_decrypt_note_fields/2` with the body always decrypted from
  `content_ct`, whatever `:body_from_state` says, and never sampled by the
  shadow. Only for the code that compares the stored body with the derived
  text (`Engram.Notes.BodyShadow`, `Engram.Notes.BodyDriftAudit`): every
  reader MUST use `maybe_decrypt_note_fields/2`.
  """
  @spec decrypt_note_fields_stored(Engram.Notes.Note.t(), User.t()) ::
          {:ok, Engram.Notes.Note.t()} | {:error, term()}
  def decrypt_note_fields_stored(%Engram.Notes.Note{} = note, %User{} = user),
    do: decrypt_note_fields(note, user, :stored)

  # Every field but the body, then the body: through `BodyRead.put_content/2`
  # for a read (the one switch between `content_ct` and the CRDT state), or
  # from `content_ct` for the drift compare. A read that skips the body
  # (`content_ciphertext` nil) decrypts none.
  defp decrypt_note_fields(note, user, source) do
    body = note.content_ciphertext

    result =
      with {:ok, meta} <- decrypt_note_fields_unscrubbed(%{note | content_ciphertext: nil}, user),
           do: read_body(%{meta | content_ciphertext: body}, user, source)

    # Single read-boundary scrub for note bodies: content is encrypted as bytea
    # (no Postgres UTF-8 guard), so a legacy row can hold invalid bytes that crash
    # Jason at every JSON boundary that reads a note — get_note, the REST note /
    # changes endpoints, and the sync Channel broadcast (#727/#738). Scrubbing the
    # decrypted text fields once here covers all of them. Valid input is returned
    # byte-identical (String.valid? fast path), so content_hash and round-trips
    # are unaffected.
    case result do
      {:ok, decrypted} ->
        decrypted = scrub_note_text_fields(decrypted)
        # B1 shadow compare on a sampled body read: a flag read, the work
        # runs in a task and never changes this result.
        if body && source == :read, do: BodyShadow.maybe_sample(decrypted, user)
        {:ok, decrypted}

      other ->
        other
    end
  end

  @doc """
  `maybe_decrypt_note_fields/2` for every field but the body: `content` stays
  nil and `content_ciphertext` is kept, so a caller that only needs the row's
  path, title and tags does not decrypt a body of any size.
  """
  @spec maybe_decrypt_note_meta(Engram.Notes.Note.t(), User.t()) ::
          {:ok, Engram.Notes.Note.t()} | {:error, term()}
  def maybe_decrypt_note_meta(%Engram.Notes.Note{} = note, %User{} = user) do
    with {:ok, decrypted} <- maybe_decrypt_note_fields(%{note | content_ciphertext: nil}, user),
         do: {:ok, %{decrypted | content_ciphertext: note.content_ciphertext}}
  end

  @doc """
  The body half of `maybe_decrypt_note_meta/2`: decrypts `content` only
  (scrubbed like `maybe_decrypt_note_fields/2`), for a row whose other fields
  are already decrypted.
  """
  @spec maybe_decrypt_note_body(Engram.Notes.Note.t(), User.t()) ::
          {:ok, Engram.Notes.Note.t()} | {:error, term()}
  def maybe_decrypt_note_body(%Engram.Notes.Note{} = note, %User{} = user),
    do: decrypt_note_body(note, user, :read)

  @doc """
  `maybe_decrypt_note_body/2` from `content_ct`, whatever `:body_from_state`
  says, and never sampled by the shadow. Only for code that judges the
  stored body itself (`Engram.Notes.CanvasHeal`, which re-projects a canvas
  whose `content_ct` is empty): every reader MUST use
  `maybe_decrypt_note_body/2`.
  """
  @spec decrypt_note_body_stored(Engram.Notes.Note.t(), User.t()) ::
          {:ok, Engram.Notes.Note.t()} | {:error, term()}
  def decrypt_note_body_stored(%Engram.Notes.Note{} = note, %User{} = user),
    do: decrypt_note_body(note, user, :stored)

  defp decrypt_note_body(%Engram.Notes.Note{content_ciphertext: nil} = note, _user, _source),
    do: {:ok, note}

  defp decrypt_note_body(note, user, source) do
    with {:ok, note} <- read_body(note, user, source) do
      note = %{note | content: scrub_field(note.content)}
      if source == :read, do: BodyShadow.maybe_sample(note, user)
      {:ok, note}
    end
  end

  defp read_body(%Engram.Notes.Note{content_ciphertext: nil} = note, _user, _source),
    do: {:ok, note}

  defp read_body(note, user, source) do
    with {:ok, dek} <- get_dek(user) do
      case source do
        :read -> BodyRead.put_content(note, dek)
        :stored -> decrypt_stored_content(note, dek)
      end
    end
  end

  @doc """
  Decrypts a note's encrypted fields WITHOUT the read-boundary UTF-8 scrub.

  Internal — only the #739 backfill (`Engram.Notes.Utf8Backfill`) uses this, to
  detect rows whose plaintext is invalid UTF-8 at rest (the scrub in
  `maybe_decrypt_note_fields/2` would mask the corruption). Every other reader
  MUST use `maybe_decrypt_note_fields/2` so egress stays JSON-safe.
  """
  @spec decrypt_note_fields_unscrubbed(Engram.Notes.Note.t(), User.t()) ::
          {:ok, Engram.Notes.Note.t()} | {:error, term()}
  def decrypt_note_fields_unscrubbed(%Engram.Notes.Note{} = note, %User{} = user) do
    if needs_note_decrypt?(note) do
      with {:ok, dek} <- get_dek(user), do: decrypt_note_fields_under(note, dek)
    else
      {:ok, note}
    end
  end

  @doc """
  `maybe_decrypt_note_fields/2` under an explicit DEK. Only for DEK rotation,
  which reads its freshly rewrapped rows under the NEW key before the user
  row is flipped, so `get_dek/1` would still hand back the old one.
  """
  @spec maybe_decrypt_note_fields_with_dek(Engram.Notes.Note.t(), binary()) ::
          {:ok, Engram.Notes.Note.t()} | {:error, term()}
  def maybe_decrypt_note_fields_with_dek(%Engram.Notes.Note{} = note, <<_::256>> = dek) do
    with {:ok, note} <- decrypt_note_fields_under(note, dek),
         do: {:ok, scrub_note_text_fields(note)}
  end

  defp decrypt_note_fields_under(note, dek) do
    with {:ok, note} <- decrypt_phase_4_note_fields(note, dek),
         {:ok, note} <- decrypt_phase_b_note_fields(note, dek),
         {:ok, note} <- decrypt_phase_b_tags(note, dek) do
      decrypt_okf_fields(note, dek)
    end
  end

  defp scrub_note_text_fields(%Engram.Notes.Note{} = note) do
    %{
      note
      | content: scrub_field(note.content),
        title: scrub_field(note.title),
        path: scrub_field(note.path),
        folder: scrub_field(note.folder),
        tags: scrub_tags(note.tags),
        type: scrub_field(note.type),
        description: scrub_field(note.description),
        resource: scrub_field(note.resource)
    }
  end

  defp scrub_field(value) when is_binary(value),
    do: Engram.Notes.Helpers.scrub_utf8(value, :read)

  defp scrub_field(value), do: value

  defp scrub_tags(tags) when is_list(tags), do: Enum.map(tags, &scrub_field/1)
  defp scrub_tags(tags), do: tags

  defp needs_note_decrypt?(%Engram.Notes.Note{} = note) do
    # T3.0.4 — gate on the three independent ciphertext "groups." Sub-helpers
    # short-circuit on each field's own nil, so we only need to check one
    # representative per group: content (with title), path (with folder),
    # and tags (standalone). Any group present → load DEK + run decrypt.
    not is_nil(note.content_ciphertext) or
      not is_nil(note.title_ciphertext) or
      not is_nil(note.path_ciphertext) or
      not is_nil(note.tags_ciphertext) or
      not is_nil(note.type_ciphertext) or
      not is_nil(note.description_ciphertext) or
      not is_nil(note.resource_ciphertext)
  end

  # Content and title decrypt independently: metadata-only listings project
  # out content_ciphertext (the big column) while still carrying title.
  defp decrypt_phase_4_note_fields(%Engram.Notes.Note{} = note, dek) do
    with {:ok, note} <- decrypt_stored_content(note, dek) do
      decrypt_note_title(note, dek)
    end
  end

  @doc """
  `content` decrypted from the row's stored body (`content_ct`) under `dek`,
  unscrubbed; derived from the CRDT state when the row stores none
  (`Engram.Notes.BodyStamp`). Readers get the body through `Engram.Notes.BodyRead`, which
  calls this when the text comes from the stored body.
  """
  @spec decrypt_stored_content(Engram.Notes.Note.t(), <<_::256>>) ::
          {:ok, Engram.Notes.Note.t()} | {:error, :decrypt_failed}
  def decrypt_stored_content(%Engram.Notes.Note{content_ciphertext: nil} = note, _dek),
    do: {:ok, note}

  def decrypt_stored_content(%Engram.Notes.Note{} = note, dek) do
    if BodyStamp.stamped?(note.content_ciphertext) do
      BodyRead.derive_content(note, dek)
    else
      aad = row_aad(note, :notes, :content)

      case Envelope.decrypt(note.content_ciphertext, note.content_nonce, dek, aad) do
        {:ok, content} -> {:ok, %{note | content: content}}
        :error -> {:error, :decrypt_failed}
      end
    end
  end

  @doc """
  The row's text as a `{ciphertext, nonce}` envelope under the notes content
  AAD: the stored one byte for byte, or, for a row whose text is only in its
  CRDT state (`Engram.Notes.BodyStamp`), the derived text sealed now. For
  code that keeps a copy of the envelope (version history, export).
  """
  @spec content_envelope(Engram.Notes.Note.t(), User.t()) ::
          {:ok, {binary() | nil, binary() | nil}} | {:error, term()}
  def content_envelope(%Engram.Notes.Note{} = note, %User{} = user) do
    if BodyStamp.stamped?(note.content_ciphertext) do
      with {:ok, dek} <- get_dek(user),
           {:ok, %{content: text}} <- BodyRead.derive_content(note, dek),
           do: {:ok, Envelope.encrypt(text, dek, aad_for_row(:notes, :content, note.id))}
    else
      {:ok, {note.content_ciphertext, note.content_nonce}}
    end
  end

  defp decrypt_note_title(%Engram.Notes.Note{title_ciphertext: nil} = note, _dek),
    do: {:ok, note}

  defp decrypt_note_title(%Engram.Notes.Note{} = note, dek) do
    aad = row_aad(note, :notes, :title)

    case Envelope.decrypt(note.title_ciphertext, note.title_nonce, dek, aad) do
      {:ok, title} -> {:ok, %{note | title: title}}
      :error -> {:error, :decrypt_failed}
    end
  end

  defp decrypt_phase_b_note_fields(%Engram.Notes.Note{path_ciphertext: nil} = note, _dek),
    do: {:ok, note}

  # The folder is the path's (T2d, #2523 C7): the `folder_ciphertext`
  # envelope is never read, so a writer may stop writing it (T3). A keyless
  # note's path and folder come from `Engram.Notes.Location` the same way.
  defp decrypt_phase_b_note_fields(%Engram.Notes.Note{} = note, dek) do
    path_aad = row_aad(note, :notes, :path)

    case Envelope.decrypt(note.path_ciphertext, note.path_nonce, dek, path_aad) do
      {:ok, path} ->
        {:ok, %{note | path: path, folder: Engram.Notes.Helpers.extract_folder(path)}}

      :error ->
        {:error, :decrypt_failed}
    end
  end

  # Phase B.3: tags ciphertext is populated for every note (encrypted or
  # unencrypted vault). Decrypts only when the ciphertext is present.
  defp decrypt_phase_b_tags(%Engram.Notes.Note{tags_ciphertext: nil} = note, _dek),
    do: {:ok, note}

  defp decrypt_phase_b_tags(%Engram.Notes.Note{} = note, dek) do
    tags_aad = row_aad(note, :notes, :tags)

    case Envelope.decrypt(note.tags_ciphertext, note.tags_nonce, dek, tags_aad) do
      {:ok, tags_bin} ->
        {:ok, %{note | tags: Engram.Notes.TagsTerm.decode!(tags_bin)}}

      :error ->
        {:error, :decrypt_failed}
    end
  end

  # OKF fields (type/description/resource) decrypt independently; a note
  # written before this feature has none of them and passes through.
  defp decrypt_okf_fields(%Engram.Notes.Note{} = note, dek) do
    with {:ok, note} <- decrypt_okf_field(note, dek, :type, :type_ciphertext, :type_nonce),
         {:ok, note} <-
           decrypt_okf_field(note, dek, :description, :description_ciphertext, :description_nonce) do
      decrypt_okf_field(note, dek, :resource, :resource_ciphertext, :resource_nonce)
    end
  end

  defp decrypt_okf_field(note, dek, virtual, ct_field, nonce_field) do
    case Map.get(note, ct_field) do
      nil ->
        {:ok, note}

      ct ->
        aad = row_aad(note, :notes, virtual)

        case Envelope.decrypt(ct, Map.get(note, nonce_field), dek, aad) do
          {:ok, plaintext} -> {:ok, Map.put(note, virtual, plaintext)}
          :error -> {:error, :decrypt_failed}
        end
    end
  end

  @doc """
  Decrypts a list of notes as one instrumented batch. Returns per-note
  result tuples in input order — a corrupt row yields `{:error, reason}`
  in place without aborting the rest of the batch.

  The user's DEK is warmed into the cache once up front, so the per-note
  `get_dek/1` calls inside `maybe_decrypt_note_fields/2` are pure ETS hits
  even when the batch is the first crypto touch of the request.
  """
  @spec decrypt_notes_batch([Engram.Notes.Note.t()], User.t()) ::
          [{:ok, Engram.Notes.Note.t()} | {:error, term()}]
  def decrypt_notes_batch([], _user), do: []

  def decrypt_notes_batch(notes, %User{} = user) when is_list(notes) do
    _ = get_dek(user)

    measure_decrypt_batch(:notes, length(notes), fn ->
      parallel_map(notes, &maybe_decrypt_note_fields(&1, user))
    end)
  end

  # Below this size the per-task spawn/copy overhead rivals the AES-GCM
  # work itself (path-sized payloads decrypt in ~µs), so small batches
  # stay inline on the caller.
  @parallel_map_threshold 32

  @doc """
  Chunked parallel map for CPU-bound crypto batches. Splits `items` into
  one chunk per scheduler and decrypts chunks concurrently, preserving
  input order. Batches at or below #{@parallel_map_threshold} items run
  inline — task overhead beats the win there.

  Ciphertext binaries are refc (heap-shared), so fan-out does not copy
  payload bytes. Workers touching the DEK mark themselves `:sensitive`
  via `get_dek/1` exactly like the caller (T3.3 / M9).

  A worker exit (timeout, raise inside `fun`) re-raises in the caller,
  matching the sequential behavior where the exception propagates.
  """
  @spec parallel_map([item], (item -> result)) :: [result]
        when item: var, result: var
  def parallel_map(items, fun) when length(items) <= @parallel_map_threshold do
    Enum.map(items, fun)
  end

  def parallel_map(items, fun) do
    schedulers = System.schedulers_online()
    chunk_size = items |> length() |> Kernel./(schedulers) |> ceil() |> max(1)

    items
    |> Enum.chunk_every(chunk_size)
    |> Task.async_stream(fn chunk -> Enum.map(chunk, fun) end,
      max_concurrency: schedulers,
      ordered: true,
      timeout: :timer.seconds(60)
    )
    |> Enum.flat_map(fn
      {:ok, results} -> results
      {:exit, reason} -> exit(reason)
    end)
  end

  @doc """
  Runs `fun` and emits one `[:engram, :crypto, :decrypt_batch]` event with
  `%{count: count, duration_us: ...}` tagged `%{kind: kind}`. Count-zero
  batches run untimed — they'd only skew the duration summaries.
  """
  @spec measure_decrypt_batch(atom(), non_neg_integer(), (-> result)) :: result
        when result: var
  def measure_decrypt_batch(_kind, 0, fun), do: fun.()

  def measure_decrypt_batch(kind, count, fun) when is_atom(kind) and is_integer(count) do
    start = System.monotonic_time(:microsecond)
    result = fun.()
    duration_us = System.monotonic_time(:microsecond) - start

    :telemetry.execute(
      [:engram, :crypto, :decrypt_batch],
      %{count: count, duration_us: duration_us},
      %{kind: kind}
    )

    result
  end

  @doc """
  Decrypts the Phase B `path_ciphertext` on an attachment into the virtual
  `path` field. No-op when ciphertext is nil (legacy pre-B.1 row).
  """
  @spec maybe_decrypt_attachment_fields(Engram.Attachments.Attachment.t(), User.t()) ::
          {:ok, Engram.Attachments.Attachment.t()} | {:error, term()}
  def maybe_decrypt_attachment_fields(
        %Engram.Attachments.Attachment{path_ciphertext: nil} = att,
        _user
      ),
      do: {:ok, att}

  def maybe_decrypt_attachment_fields(
        %Engram.Attachments.Attachment{} = att,
        %User{} = user
      ) do
    with {:ok, dek} <- get_dek(user), do: decrypt_attachment_fields_under(att, dek)
  end

  @doc """
  `maybe_decrypt_attachment_fields/2` under a DEK the caller already holds, so
  one key load serves a list. nil (the user has none) opens no ciphertext.
  """
  @spec decrypt_attachment_fields_under(Engram.Attachments.Attachment.t(), <<_::256>> | nil) ::
          {:ok, Engram.Attachments.Attachment.t()} | {:error, :decrypt_failed | :no_dek}
  def decrypt_attachment_fields_under(
        %Engram.Attachments.Attachment{path_ciphertext: nil} = att,
        _dek
      ),
      do: {:ok, att}

  def decrypt_attachment_fields_under(_att, nil), do: {:error, :no_dek}

  def decrypt_attachment_fields_under(%Engram.Attachments.Attachment{} = att, dek) do
    path_aad = row_aad(att, :attachments, :path)

    case Envelope.decrypt(att.path_ciphertext, att.path_nonce, dek, path_aad) do
      {:ok, path} -> {:ok, %{att | path: path}}
      :error -> {:error, :decrypt_failed}
    end
  end

  @doc """
  Decrypts `name_ciphertext` on a vault into the virtual `name` field.
  No-op when ciphertext is nil (legacy pre-B.1 row).
  """
  @spec maybe_decrypt_vault_fields(Engram.Vaults.Vault.t(), User.t()) ::
          {:ok, Engram.Vaults.Vault.t()} | {:error, term()}
  def maybe_decrypt_vault_fields(%Engram.Vaults.Vault{name_ciphertext: nil} = vault, _user),
    do: {:ok, vault}

  def maybe_decrypt_vault_fields(%Engram.Vaults.Vault{} = vault, %User{} = user) do
    name_aad = row_aad(vault, :vaults, :name)

    with {:ok, dek} <- get_dek(user),
         {:ok, name} <- Envelope.decrypt(vault.name_ciphertext, vault.name_nonce, dek, name_aad) do
      # The slug is not stored (the slug_hmac change):
      # it is derived from the decrypted name here, where every read path
      # already passes.
      {:ok,
       %{
         vault
         | name: name,
           slug: Engram.Vaults.derive_slug(name, vault),
           index_name: vault_index_name(vault, dek)
       }}
    else
      :error -> {:error, :decrypt_failed}
      {:error, _} = err -> err
    end
  end

  # Always bound to the row: the column is younger than the bound AAD. An
  # unreadable one falls back to the default name rather than cost the vault.
  defp vault_index_name(%{index_name_ciphertext: nil}, _dek), do: nil

  defp vault_index_name(vault, dek) do
    aad = aad_for_row(:vaults, :index_name, vault.id)

    case Envelope.decrypt(vault.index_name_ciphertext, vault.index_name_nonce, dek, aad) do
      {:ok, name} ->
        name

      :error ->
        Logger.error(
          "vault index name decrypt_failed",
          Metadata.with_category(:error, :crypto, vault_id: vault.id)
        )

        nil
    end
  end

  @doc """
  The v3/v4 (legacy) point payload: encrypts `text`, `title`, `heading_path`
  in the Qdrant payload map using the user's DEK. The indexer no longer
  writes this layout (v5 points carry no text); it is the inverse of
  `decrypt_qdrant_candidates/4`, which still reads v3/v4 points a collection
  holds from before the v5 layout. Adds `text_nonce`, `title_nonce`, `heading_path_nonce`
  keys; all six crypto fields are base64-encoded binaries. Other keys
  (user_id, vault_id, chunk_index, and the `*_hmac` filter fields) are
  untouched. As of #590 the payload carries NO plaintext
  source_path/folder/tags — those display values are rehydrated from the
  encrypted `notes` row at search time.

  Phase B.4: encryption is mandatory. Does NOT call `ensure_user_dek/1` —
  Qdrant indexing only runs after a note has been written through
  `Notes.upsert_note/3`, which provisions the DEK. A missing DEK here
  signals a config bug; fail-loud via Oban retry + telemetry is preferable
  to silent lazy-provisioning.

  T3-audit M4 — the legacy 2-arity form (no AAD) was privatized. All
  production + test callers thread `(collection, qdrant_id)` through this
  4-arity form, ensuring every emitted point is AAD-bound.
  """
  @spec encrypt_qdrant_payload(map(), User.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def encrypt_qdrant_payload(payload, %User{} = user, collection, qdrant_id)
      when is_binary(collection) and is_binary(qdrant_id) do
    with {:ok, dek} <- get_dek(user) do
      text_aad = aad_for_qdrant(collection, qdrant_id, :text)
      title_aad = aad_for_qdrant(collection, qdrant_id, :title)
      hp_aad = aad_for_qdrant(collection, qdrant_id, :heading_path)

      {text_ct, text_nonce} = Envelope.encrypt(Map.get(payload, :text) || "", dek, text_aad)
      {title_ct, title_nonce} = Envelope.encrypt(Map.get(payload, :title) || "", dek, title_aad)
      {hp_ct, hp_nonce} = Envelope.encrypt(Map.get(payload, :heading_path) || "", dek, hp_aad)

      # Base64: the v3/v4 point layout `decrypt_qdrant_candidates/4` reads.
      {:ok,
       payload
       |> Map.put(:text, Base.encode64(text_ct))
       |> Map.put(:text_nonce, Base.encode64(text_nonce))
       |> Map.put(:title, Base.encode64(title_ct))
       |> Map.put(:title_nonce, Base.encode64(title_nonce))
       |> Map.put(:heading_path, Base.encode64(hp_ct))
       |> Map.put(:heading_path_nonce, Base.encode64(hp_nonce))
       |> Map.put(:aad_version, @row_version_aad_bound)}
    end
  end

  @doc """
  Decrypts a list of Qdrant search candidates in-place. Phase B.4:
  encryption is mandatory, so every candidate with a known vault is
  expected to carry ciphertext.

  - Per-candidate decrypt failure → `Logger.error` + telemetry
    `[:engram, :search, :decrypt_failed]` + candidate dropped.
  - Missing vault entry in `vaults_by_id` → telemetry
    `[:engram, :search, :payload_shape_mismatch]` + candidate dropped.
  - All candidates dropped → `{:error, :decrypt_failed}`.
  - Empty input → `{:ok, []}`.
  """
  @spec decrypt_qdrant_candidates([map()], User.t(), %{
          String.t() => Engram.Vaults.Vault.t()
        }) ::
          {:ok, [map()]} | {:error, :decrypt_failed}
  def decrypt_qdrant_candidates(candidates, user, vaults_by_id, collection \\ nil)

  def decrypt_qdrant_candidates([], _user, _vaults_by_id, _collection), do: {:ok, []}

  def decrypt_qdrant_candidates(candidates, %User{} = user, vaults_by_id, collection)
      when is_list(candidates) and is_map(vaults_by_id) do
    # Lazy DEK load — only fetch if at least one candidate carries
    # ciphertext. Mocked test traffic that returns plaintext-only
    # candidates against an encrypted-by-default user shouldn't 500.
    case maybe_load_dek(user, candidates) do
      {:ok, dek_or_nil} ->
        decrypted =
          candidates
          |> Enum.flat_map(&decrypt_one(&1, vaults_by_id, dek_or_nil, collection))

        if decrypted == [] do
          {:error, :decrypt_failed}
        else
          {:ok, decrypted}
        end

      {:error, _} = err ->
        err
    end
  end

  defp maybe_load_dek(user, _candidates) do
    case get_dek(user) do
      {:ok, dek} ->
        {:ok, dek}

      {:error, reason} ->
        DecryptFailure.log("qdrant_decrypt_dek_load_failed", reason, user_id: user.id)

        {:error, :decrypt_failed}
    end
  end

  defp candidate_vault_id(candidate) do
    case Map.get(candidate, :vault_id) do
      nil -> nil
      v -> to_string(v)
    end
  end

  # Returns [decrypted_candidate] on success, [] on drop.
  # Phase B.4: every production payload MUST carry vault_id + text_nonce.
  # Anything else is a shape mismatch — dropped + telemetry, no plaintext
  # passthrough that could leak ciphertext-as-plaintext on a malformed point.
  defp decrypt_one(candidate, vaults_by_id, dek, collection) do
    vault_id_key = candidate_vault_id(candidate)

    cond do
      is_nil(vault_id_key) ->
        emit_shape_mismatch(nil, candidate, "missing vault_id")
        []

      not Map.has_key?(candidate, :text_nonce) ->
        emit_shape_mismatch(vault_id_key, candidate, "missing text_nonce")
        []

      true ->
        lookup_and_decrypt(candidate, vault_id_key, vaults_by_id, dek, collection)
    end
  end

  defp emit_shape_mismatch(vault_id_key, candidate, reason) do
    qdrant_id = Map.get(candidate, :qdrant_id)

    :telemetry.execute(
      [:engram, :search, :payload_shape_mismatch],
      %{count: 1},
      %{vault_id: vault_id_key, qdrant_id: qdrant_id}
    )

    Logger.error(
      "qdrant decrypt shape mismatch: vault_id=#{inspect(vault_id_key)} qdrant_id=#{inspect(qdrant_id)} reason=#{reason}",
      Metadata.with_category(:error, :crypto, qdrant_id: qdrant_id)
    )
  end

  defp lookup_and_decrypt(candidate, vault_id_key, vaults_by_id, dek, collection) do
    case Map.get(vaults_by_id, vault_id_key) do
      nil ->
        emit_shape_mismatch(vault_id_key, candidate, "vault not in lookup map")
        []

      %Engram.Vaults.Vault{} ->
        do_decrypt_candidate(candidate, dek, collection)
    end
  end

  # T3.6 — AAD-bound payloads carry `aad_version >= 2`. Older points written
  # before this PR have neither key — fall back to empty AAD. `collection`
  # may be nil when callers haven't been threaded through yet (legacy reads
  # only); empty AAD applies in that case too.
  #
  # Task 15.7: a v5 point stores no `aad_version`; the v5 payload format
  # (`format: :v5`, set by `Qdrant` from the short keys) implies it is bound.
  # v3/v4 points still read through their stored `aad_version`.
  defp qdrant_aad(candidate, collection, field) do
    aad_version = Map.get(candidate, :aad_version)
    qdrant_id = Map.get(candidate, :qdrant_id)
    bound? = Map.get(candidate, :format) == :v5 or aad_version_aad_bound?(aad_version)

    if is_binary(collection) and is_binary(qdrant_id) and bound?,
      do: aad_for_qdrant(collection, qdrant_id, field),
      else: <<>>
  end

  defp aad_version_aad_bound?(v) when is_integer(v) and v >= @row_version_aad_bound, do: true
  defp aad_version_aad_bound?(_), do: false

  defp do_decrypt_candidate(candidate, dek, collection) do
    text_aad = qdrant_aad(candidate, collection, :text)
    title_aad = qdrant_aad(candidate, collection, :title)
    hp_aad = qdrant_aad(candidate, collection, :heading_path)

    with {:ok, text_ct} <- safe_decode64(Map.get(candidate, :text)),
         {:ok, text_nonce} <- safe_decode64(Map.get(candidate, :text_nonce)),
         {:ok, hp_ct} <- safe_decode64(Map.get(candidate, :heading_path)),
         {:ok, hp_nonce} <- safe_decode64(Map.get(candidate, :heading_path_nonce)),
         {:ok, text} <- Envelope.decrypt(text_ct, text_nonce, dek, text_aad),
         {:ok, title} <- decrypt_optional_title(candidate, dek, title_aad),
         {:ok, heading_path} <- Envelope.decrypt(hp_ct, hp_nonce, dek, hp_aad) do
      decrypted =
        candidate
        |> Map.put(:text, text)
        |> Map.put(:title, title)
        |> Map.put(:heading_path, heading_path)
        |> Map.drop([:text_nonce, :title_nonce, :heading_path_nonce])

      [decrypted]
    else
      reason ->
        qdrant_id = Map.get(candidate, :qdrant_id)
        vault_id = Map.get(candidate, :vault_id)

        :telemetry.execute(
          [:engram, :search, :decrypt_failed],
          %{count: 1},
          %{
            qdrant_id: qdrant_id,
            vault_id: to_string(vault_id),
            reason: Metadata.safe_reason(reason)
          }
        )

        Logger.error(
          "qdrant decrypt: failed for qdrant_id=#{inspect(qdrant_id)} vault_id=#{inspect(vault_id)} reason=#{Metadata.safe_reason(reason)}",
          Metadata.with_category(:error, :crypto,
            qdrant_id: qdrant_id,
            reason: Metadata.safe_reason(reason)
          )
        )

        []
    end
  end

  # Search takes the title from the note row (`rehydrate_display_fields/2`),
  # so a point need not carry one: absent decrypts to nil rather than failing
  # the whole candidate. Present-but-corrupt still fails, as before.
  defp decrypt_optional_title(candidate, dek, aad) do
    case {Map.get(candidate, :title), Map.get(candidate, :title_nonce)} do
      {nil, nil} ->
        {:ok, nil}

      {ct64, nonce64} ->
        with {:ok, ct} <- safe_decode64(ct64),
             {:ok, nonce} <- safe_decode64(nonce64),
             do: Envelope.decrypt(ct, nonce, dek, aad)
    end
  end

  defp safe_decode64(nil), do: :error
  defp safe_decode64(s) when is_binary(s), do: Base.decode64(s)
  defp safe_decode64(_), do: :error

  @doc """
  Lowercase-hex SHA-256 digest of `data`.

  Canonical helper for secret-token fingerprints stored for indexed DB
  lookup (refresh tokens, API keys, invite / password-reset / device-flow
  tokens, OAuth authorization codes). The raw secret never touches the DB;
  only this digest does. NOT for note-content hashing — that is per-user
  keyed to defeat cross-user correlation (see `hmac_content_hash/2`).
  """
  @spec sha256_hex(iodata()) :: String.t()
  def sha256_hex(data) do
    :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
  end

  @filter_key_info "engram-filter-v1"
  @content_hash_info "engram-content-hash-v1"

  @doc """
  Derives a 32-byte HMAC filter key from the user's DEK.

  Used for deterministic fingerprinting of filterable fields (path, folder,
  tags, vault name). Computed as `HMAC-SHA256(DEK, "engram-filter-v1")`,
  i.e. a single-block HMAC PRF with a versioned domain-separation info
  string. Equivalent to one round of HKDF-Expand (RFC 5869, L=32, T(1)
  with a counter byte omitted) — the construction is sound because the
  DEK is already a uniform 32-byte secret, so a full HKDF-Extract step is
  unnecessary. Computed on demand — never stored.

  BYOK-ready: the DEK is always available in plaintext after the configured
  KeyProvider unwraps it, regardless of whether the wrapping CMK is local,
  AWS KMS, or a customer-supplied CMK. Filter key derivation is identical
  across providers.

  Returns `{:ok, filter_key}` or `{:error, reason}` propagated from `get_dek/1`.
  """
  def dek_filter_key(user) do
    with {:ok, dek} <- get_dek(user) do
      {:ok, :crypto.mac(:hmac, :sha256, dek, @filter_key_info)}
    end
  end

  @doc """
  T3.7 — derives filter_key from raw DEK bytes without going through the
  cache. Used by the rotation orchestrator which already holds the new
  plaintext DEK in process heap and must NOT round-trip through `get_dek/1`
  (which returns the old cached DEK during rotation).
  """
  @spec dek_filter_key_from_bytes(<<_::256>>) :: binary()
  def dek_filter_key_from_bytes(<<_::256>> = dek) do
    :crypto.mac(:hmac, :sha256, dek, @filter_key_info)
  end

  @doc """
  Computes an HMAC-SHA256 fingerprint of `value` using `filter_key`.

  Used to produce indexed equality predicates on encrypted-at-rest fields:
  `WHERE folder_hmac = hmac_field(filter_key, "projects/2026-q3")`.

  Always 32 bytes. Deterministic — same inputs always produce the same
  output, which is what makes equality lookups possible. This is also why
  the filter key MUST NOT be reused for content encryption (same-key reuse
  across deterministic and randomized cryptographic operations weakens both).
  """
  @spec hmac_field(binary(), binary()) :: binary()
  def hmac_field(filter_key, value)
      when is_binary(filter_key) and byte_size(filter_key) == 32 and is_binary(value) do
    :crypto.mac(:hmac, :sha256, filter_key, value)
  end

  @doc """
  Derives a 32-byte HMAC content-hash subkey from the user's DEK.

  Computed as `HMAC-SHA256(DEK, "engram-content-hash-v1")` — same single-
  block PRF construction as `dek_filter_key/1`, with a different domain-
  separation info string so that note-content fingerprints share no key
  material with path/folder/tag fingerprints. Replaces the legacy global
  MD5 `content_hash` (Phase A of Tier 2): per-user keying defeats cross-
  user dedup oracles and dictionary attacks against known content.
  """
  def dek_content_hash_key(user) do
    with {:ok, dek} <- get_dek(user), do: {:ok, dek_content_hash_key_from_bytes(dek)}
  end

  @doc "`dek_content_hash_key/1` for a raw DEK (DEK rotation, as `dek_filter_key_from_bytes/1`)."
  @spec dek_content_hash_key_from_bytes(<<_::256>>) :: <<_::256>>
  def dek_content_hash_key_from_bytes(<<_::256>> = dek),
    do: :crypto.mac(:hmac, :sha256, dek, @content_hash_info)

  @doc """
  Computes the HMAC-SHA256 content-hash hex digest using a content-hash key
  from `dek_content_hash_key/1`. Returns 64-char lowercase hex.

  Stored in `notes.content_hash` and used by the embedding pipeline to detect
  body changes. Per-user — same content under different users yields different
  digests, so an attacker with DB access cannot cross-correlate notes by body.
  """
  @spec hmac_content_hash(binary(), binary()) :: String.t()
  def hmac_content_hash(content_key, content)
      when is_binary(content_key) and byte_size(content_key) == 32 and is_binary(content) do
    :crypto.mac(:hmac, :sha256, content_key, content) |> Base.encode16(case: :lower)
  end

  # Phase B.3: vault decryption is retired. At-rest encryption is mandatory
  # for every vault — there is no public path to roll a vault back to
  # plaintext. Per-note read paths still decrypt on demand (see
  # `maybe_decrypt_note_fields/2`); whole-vault decryption is a concept
  # that no longer exists.
end
