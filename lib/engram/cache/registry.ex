defmodule Engram.Cache.Registry do
  @moduledoc """
  Every node-local cache in the app, declared once. `Engram.Cache.Server`
  creates one ETS table per entry. Options:

    * `ttl` - ms, or `:infinity`. A backstop: freshness comes from eviction.
    * `cache_nil` - store a `nil` loader result (negative caching).
    * `evict_match` - `:key` evicts the exact key; `:first_elem` evicts every
      `{id, _}` key for `id` (a per-user cache keyed by `{user_id, x}`).
    * `pg_channel` - Postgres NOTIFY channel whose payload (a string) is the
      key to evict. Fired by AFTER-write triggers, so raw SQL is covered too.
    * `pg_clear_channel` - optional NOTIFY channel that clears the WHOLE cache
      (its payload is not this cache's key).

  Every cache with either channel is also cleared whenever the LISTEN
  connection (re)connects (`Engram.Cache.Listener`): notifications sent
  while it was down are lost.
  """

  # The "last used" debounce caches (`Engram.LastUsed`) expire after twice
  # the debounce window: an active id is restamped first, an idle one swept.
  @last_used_ttl Engram.LastUsed.cache_ttl_ms()

  @base [
    # Hits AND misses of user_limit_overrides, keyed {user_id, limit_key};
    # evicted per user (Postgres NOTIFY payload is the user id).
    %{
      name: :billing_override,
      ttl: 60_000,
      cache_nil: true,
      evict_match: :first_elem,
      pg_channel: "user_limit_overrides_changed"
    },
    # Fully resolved capability map per user. Freshness is explicit eviction;
    # the 24h TTL is only a backstop.
    %{
      name: :billing_entitlement,
      ttl: 86_400_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: "user_limit_overrides_changed"
    },
    # Attachment bytes in use per user, as this node last summed or committed
    # them (`Engram.Attachments`). Only the advisory pre-checks read it, and
    # only to answer :ok; a refusal and the check under the quota lock always
    # sum fresh. TTL-only.
    %{name: :storage_usage, ttl: 60_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # Per-vault avgdl (BM25 length normalizer); a soft value, TTL-only.
    %{name: :avgdl, ttl: 600_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # The v5 rebuild's halt flag (`:halted`) and pinned avgdl per vault
    # (`{:avgdl, vault_id}`, nil when unpinned), read only while
    # INDEX_REBUILD is not off. A halt evicts cluster-wide; the TTL bounds a
    # lost eviction, and `Rebuild.debit/1` refuses spend on its own anyway.
    %{name: :rebuild, ttl: 30_000, cache_nil: true, evict_match: :key, pg_channel: nil},
    # CIMD client signing keys by jwks_uri; public keys, TTL-only. The TTL is
    # the 7-day STALE limit: freshness is judged by JwksCache from each entry's
    # own fetched_at, so a failing vendor keeps verifying on its last keys.
    %{name: :jwks, ttl: 7 * 86_400_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # RequireOnboarding PASS verdict per user (value is the expiry deadline).
    %{
      name: :onboarding_gate,
      ttl: 60_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # Latest accepted terms version per {user_id, document}. Accepting evicts
    # it cluster-wide; the TTL bounds a lost eviction.
    %{name: :terms, ttl: 300_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # Last usage_meters.last_active_at stamp per user (debounce).
    %{
      name: :activity,
      ttl: @last_used_ttl,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # Last api_keys.last_used stamp per key id (debounce, Accounts).
    %{
      name: :api_key_used,
      ttl: @last_used_ttl,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # Last oauth_refresh_tokens.last_used_at stamp per grant family (debounce, OAuth).
    %{
      name: :oauth_grant_used,
      ttl: @last_used_ttl,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # `{note_id, content_hash}` of a canvas the bind-time repair refused
    # (`Engram.Notes.CanvasHeal`): a changed body has another key. TTL-only.
    %{
      name: :canvas_conflict,
      ttl: 86_400_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # Plan limits maps by plan id; plan rows are static at runtime.
    %{name: :plan, ttl: :infinity, cache_nil: true, evict_match: :key, pg_channel: nil},
    # Per-request auth and tenancy lookups. Freshness comes from the
    # AFTER-write NOTIFY triggers (migration 20261009120001), which fire for
    # every writer including raw SQL; the TTL is only a backstop.
    # users.id => %User{} (subscription NOT loaded). Carries deleted_at,
    # suspended_at, dek_rotation_locked_at, so every users UPDATE evicts.
    %{name: :user, ttl: 60_000, cache_nil: false, evict_match: :key, pg_channel: "users_changed"},
    # api_keys.key_hash (the hex text the trigger sends) => {%ApiKey{} without
    # :user, vault scope (:all | [vault_id])}. Key and scope are ONE entry so
    # the scope can never outlive or reload apart from its key row (a deleted
    # one-vault key must not come back as :all). A mapping change carries only
    # the api_key_id, so it clears the whole cache (mapping writes are rare).
    %{
      name: :api_key,
      ttl: 30_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: "api_keys_changed",
      pg_clear_channel: "api_key_vaults_changed"
    },
    # oauth_refresh_tokens.family_id (the access token's `gid` claim) =>
    # `{:live, %{user_id, vault_access, default_access, vault_ids,
    # granted_at}}` | `:revoked`: what an OAuth grant may do now and whose it
    # is, read from its rows so the token need carry neither a per-vault map
    # nor a trusted vault list (Engram.OAuth.expand_claims/1). The NOTIFY
    # trigger (migration 20261015030000) evicts on a revoke, a level or
    # vault-list change and a delete; every revoke also evicts its families
    # locally (`OAuth.grants_changed/1`); the TTL is only a backstop.
    %{
      name: :oauth_grant,
      ttl: 60_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: "oauth_refresh_tokens_changed"
    },
    # device_refresh_tokens.family_id (a device access token's `dfid` claim)
    # => `{:live, user_id}` | `:revoked` (Engram.Auth.DeviceFlow.family_claims/1).
    # Every revoke path evicts the families it killed, here and on peers
    # (`DeviceFlow.families_revoked/2`); the TTL is only a backstop.
    %{
      name: :device_family,
      ttl: 60_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # users.id => %Subscription{} | nil (nil cached: most users have none).
    %{
      name: :subscription,
      ttl: 60_000,
      cache_nil: true,
      evict_match: :key,
      pg_channel: "subscriptions_changed"
    },
    # users.id => active vaults, decrypted. The trigger ignores change_seq /
    # updated_at-only updates (every note write bumps them), so never read the
    # seq off these structs: use Vaults.current_seq/2.
    %{
      name: :vaults,
      ttl: 60_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: "vaults_changed"
    },
    # users.id => recorded onboarding action names. Its only writers
    # (Onboarding.record_action/2, Onboarding.Backfill) evict it.
    %{
      name: :onboarding_actions,
      ttl: 60_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # {users.id, what} => per-vault content counts (Vaults). Evicted per user
    # by the note_counts_changed trigger (a notes/attachments row entering or leaving the counted set,
    # migration 20261009130000) and, on the writing node, by UsageMeters' note
    # counter, so a create or delete is visible to the writer's next read.
    %{
      name: :note_counts,
      ttl: 60_000,
      cache_nil: false,
      evict_match: :first_elem,
      pg_channel: "note_counts_changed"
    },
    # {vault_id, what} => {change_seq, a decrypted whole-vault aggregate} (tags,
    # types, folder counts, attachment folders, last long listing; Engram.Notes.VaultScanCache).
    # Never evicted: every write to a note or attachment row takes a new
    # change_seq, and an entry answers only for the seq it holds, so a write
    # turns every node's copy into a miss at once. The next read replaces it;
    # the TTL reaps vaults nobody reads.
    %{name: :vault_scan, ttl: 600_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # Whether every notes row carries wave 3's 16-byte ids (Engram.Notes.Keys);
    # the NoteSplit ledger, read at most once a minute per node.
    %{name: :note_split, ttl: 60_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # Whether the S2 `note_name` and `note_name_key` ledgers are done
    # (Engram.Notes.Location.on?/0, names_only?/0), read at most once a minute per node.
    %{name: :note_name, ttl: 60_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # The v3 verify lane's wait and bytes, and the small seal queue's wait
    # (`Engram.Attachments.VerifyLane`), read by direct start's backpressure;
    # refreshed every 30 s per node by its poller. TTL-only.
    %{name: :verify_lane, ttl: 30_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # Whether listings read `folders.explicit` (Engram.Folders.Rows.explicit_reads?/0):
    # its ledgers, read at most once a minute per node.
    %{name: :explicit_folders, ttl: 60_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # Clerk Backend API answer (`verified_primary_email/1`) per Clerk user id,
    # errors included (Engram.Auth.Providers.Clerk). Only a refused legacy link
    # asks, and a refused client retries every request: this caps it at one
    # Clerk call per id per node per minute. TTL-only.
    %{
      name: :clerk_primary_email,
      ttl: 60_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # Legal floor / current version / hash per document; evicted on publish.
    %{
      name: :legal_version,
      ttl: :infinity,
      cache_nil: true,
      evict_match: :key,
      pg_channel: nil
    },
    # User ids whose MCP tool result already carried today's legal notice line
    # (McpController). Node-local on purpose: a second node may repeat the
    # line once, which beats a cluster broadcast on every tool call.
    %{
      name: :mcp_legal_note,
      ttl: 86_400_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # :last => the previous CrdtBloatSweep's {taken_at, %{note_id => version}}
    # for the notes written in its window, the baseline the next sweep's
    # per-note write rate is a delta against. Node-local like the sweep's own
    # last_value gauges: a run on another node has no baseline and skips the
    # rate for that hour. 3h TTL so a stale baseline is never diffed.
    %{
      name: :crdt_sweep_versions,
      ttl: 3 * 3_600_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # :all => the runtime config overrides (`Engram.ServiceConfig.Overrides`),
    # the whole `service_overrides` table. A write evicts it cluster-wide; the
    # TTL bounds a lost eviction and a raw-SQL edit. Short in the suite so the
    # TTL test does not sleep 15s.
    %{
      name: :service_overrides,
      ttl: if(Mix.env() == :test, do: 200, else: 15_000),
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # :all => the last overrides read successfully, served while the table is
    # unreadable so a DB blip cannot flip a node back to env values.
    %{
      name: :service_overrides_last_good,
      ttl: :infinity,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # Search by note id (immutable chunk index, Engram#2263): `{:n_index,
    # base URL}` => the collection has its `n` payload index. TTL-only: the
    # index only ever appears, and a minute of the payload-only filter path is
    # correct, just without the subtree folder match.
    %{name: :note_id_filter, ttl: 60_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # Users whose `Engram.Workers.PurgeTrashedVectors` this node has just seen
    # pending. TTL-only, and far shorter than the shortest wait (an hour).
    %{
      name: :trashed_vectors_armed,
      ttl: 300_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # Collection => the 4-bit vector's fill verified that no point lacks it
    # (`Engram.Vector.DenseVectors`). Evicted on every change; the TTL bounds
    # a lost eviction.
    %{name: :dense4_verified, ttl: 30_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # `{Qdrant base URL, collection}` => `{the vectors it has, when this node
    # last asked}`. No TTL: `Qdrant.keyword_vector?/1` and
    # `Qdrant.dense_vectors/2` refresh it each minute and keep the last answer
    # when Qdrant gives none. One row per collection.
    %{
      name: :qdrant_keyword_vector,
      ttl: :infinity,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # Whether the DB takes keyless notes (`Engram.Notes.PathWrites.db_ready?/0`,
    # read on every note path write). TTL-only: an index built or dropped is
    # seen within the minute; until then the old answer holds.
    %{name: :path_write_gate, ttl: 60_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # Azure storage account => what `Engram.Attachments.BlobOwner` found: ours
    # to fetch from (an hour), or not (a minute). TTL-only; it caps both.
    %{name: :blob_owner, ttl: 3_600_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    %{
      name: :blob_owner_refused,
      ttl: 60_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # Qdrant base URL => `%{disk:, heap:}` percent (Qdrant.pressure/0). The
    # TTL is the freshness: EmbedNote's preflight reads it per job.
    %{name: :qdrant_pressure, ttl: 60_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # Qdrant base URL => server Version (Qdrant.cached_server_version/0). It
    # moves only on a Qdrant upgrade; the TTL bounds how long a tick after one
    # gates guards on the old version.
    %{name: :qdrant_version, ttl: 600_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # Qdrant base URL => server Version, or :unknown when unreadable, for the
    # search path's tenant IDF gate (Search.tenant_idf?/1). Unknown is cached
    # too, so a search probes `GET /` at most once per TTL.
    %{
      name: :tenant_idf_version,
      ttl: 300_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # user_id => the account's point count, for the tenant IDF threshold. A
    # soft value (it only feeds a >= 1,000 test), TTL-only.
    %{name: :tenant_points, ttl: 600_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # user_id => true while the user had a 4-bit shadow compare on this node
    # (Search.Dense4Shadow): the TTL is how long until they may have another.
    %{
      name: :dense4_shadow_user,
      ttl: 600_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # {vault_id, {user_id, change_seq}} => the vault's field catalog
    # (Notes.FieldCatalog), decrypted. A write moves change_seq, so an old
    # entry is never read again; an index pass (which writes note_attrs but
    # not the seq) evicts every entry of the vault. The TTL only reaps
    # entries of seqs that have moved on.
    %{
      name: :field_catalog,
      ttl: 600_000,
      cache_nil: false,
      evict_match: :first_elem,
      pg_channel: nil
    },
    # {note_id, embed key} => dense vectors Voyage was paid for, held across
    # the commit so a retry after any failure (backpressure, a raise) reuses
    # them instead of paying again. Evicted on a successful commit. Byte cap
    # and one-per-note live in Indexing.RetainedVectors; `:first_elem` lets it
    # evict by note_id.
    %{
      name: :retained_vectors,
      ttl: 1_800_000,
      cache_nil: false,
      evict_match: :first_elem,
      pg_channel: nil
    },
    # {vault_id, note_id} => true: a stale index claim ProjectVaultIndex
    # enqueued a release for. A client that re-claims the id is not released
    # again until the TTL passes (the 2026-10-23 storm). Node-local on
    # purpose: a pass on another node may release the same id once more per
    # window, so the ceiling is one extra release per node per hour, and each
    # is a batched job, not a job per id. ~200 B a row, so a 15k-id vault is
    # ~3 MB per node until the sweep reaps it. Short in the suite so the
    # window test does not sleep an hour.
    # Room-free doc updates this node applied (Engram.Notes.DocUpdateDedup):
    # {vault_id, note_id, update_id} => {head, epoch}. TTL-only plus a row
    # cap there; a row only hits while its note's epoch below is current.
    %{name: :doc_update_seen, ttl: 600_000, cache_nil: false, evict_match: :key, pg_channel: nil},
    # note_id => the epoch (a ref) DocUpdateDedup stamps rows with. Evicted
    # cluster-wide (`evict_many/2`) whenever the note's room is terminated:
    # delete, vault delete, quarantine, state backfill, genesis race.
    %{
      name: :doc_update_epoch,
      ttl: 1_800_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    %{
      name: :released_index_claims,
      ttl: 3_600_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    },
    # {vault_id, note_id} => times ProjectVaultIndex released the id on this
    # node. A third release counts toward `index_projection_reclaim_loop_total`
    # (prod 2026-11-29: 1,338 ids released 53 times). 24 h, refreshed on each
    # release, so an hourly loop never ages out; ~200 B a row.
    %{
      name: :released_index_claim_counts,
      ttl: 86_400_000,
      cache_nil: false,
      evict_match: :key,
      pg_channel: nil
    }
  ]

  if Mix.env() == :test do
    @test_caches [
      %{
        name: :test_cache,
        ttl: 50,
        cache_nil: false,
        evict_match: :key,
        pg_channel: "test_cache_changed"
      },
      %{name: :test_cache_nil, ttl: 50, cache_nil: true, evict_match: :key, pg_channel: nil},
      %{
        name: :test_cache_forever,
        ttl: :infinity,
        cache_nil: false,
        evict_match: :key,
        pg_channel: nil
      },
      %{
        name: :test_cache_pairs,
        ttl: 60_000,
        cache_nil: false,
        evict_match: :first_elem,
        pg_channel: nil
      }
    ]
  else
    @test_caches []
  end

  @tables Map.new(@base ++ @test_caches, &{&1.name, :"engram_cache_#{&1.name}"})

  # No @spec: the precise map type is inferred, and `[map()]` is a supertype
  # that fails dialyzer's :underspecs.
  def caches, do: @base ++ @test_caches

  @doc "Every NOTIFY channel any cache listens on."
  @spec channels() :: [String.t()]
  def channels do
    caches()
    |> Enum.flat_map(&[&1.pg_channel, Map.get(&1, :pg_clear_channel)])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @spec fetch!(atom()) :: map()
  def fetch!(name),
    do:
      Enum.find(caches(), &(&1.name == name)) ||
        raise(ArgumentError, "unknown cache #{inspect(name)}")

  @spec table(atom()) :: atom()
  def table(name) do
    # Table atoms are built at compile time from the declared caches, so an
    # unknown name raises ArgumentError (which Engram.Cache treats as a miss)
    # instead of minting an atom at runtime.
    case Map.fetch(@tables, name) do
      {:ok, table} -> table
      :error -> raise ArgumentError, "unknown cache #{inspect(name)}"
    end
  end
end
