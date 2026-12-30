defmodule EngramWeb.Router do
  use EngramWeb, :router

  pipeline :api do
    plug :accepts, ["json"]

    plug :put_secure_browser_headers, %{
      "x-content-type-options" => "nosniff",
      "x-frame-options" => "DENY",
      # Phoenix's put_secure_defaults/1 always emits a CSP, and its default is
      # `frame-ancestors 'self'` — which per CSP Level 2 section 7.4.1
      # SUPERSEDES the x-frame-options DENY set right above it. Left implicit,
      # this pipeline claimed DENY and got 'self'. These routes answer JSON, so
      # nothing here is framable anyway; the point is that the header and the
      # effective policy now agree.
      # `form-action` is not covered by `default-src`, so it is named. Kept a
      # literal (not a module attribute) so sobelow's Config.CSP check sees it.
      "content-security-policy" =>
        "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
    }
  end

  # Same as `:api` minus content negotiation. Used only by the MCP
  # method-not-allowed routes below: a Streamable-HTTP client opens the
  # server→client stream with `Accept: text/event-stream`, which
  # `plug :accepts, ["json"]` answers 406 — before the controller that would
  # have told it "POST-only". Negotiating a representation for a request we are
  # rejecting on method alone is meaningless, so this pipeline simply does not.
  pipeline :api_any_accept do
    plug :put_secure_browser_headers, %{
      "x-content-type-options" => "nosniff",
      "x-frame-options" => "DENY",
      # Phoenix's put_secure_defaults/1 always emits a CSP, and its default is
      # `frame-ancestors 'self'` — which per CSP Level 2 section 7.4.1
      # SUPERSEDES the x-frame-options DENY set right above it. Left implicit,
      # this pipeline claimed DENY and got 'self'. These routes answer JSON, so
      # nothing here is framable anyway; the point is that the header and the
      # effective policy now agree.
      # `form-action` is not covered by `default-src`, so it is named. Kept a
      # literal (not a module attribute) so sobelow's Config.CSP check sees it.
      "content-security-policy" =>
        "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
    }
  end

  pipeline :rate_limit_auth do
    plug EngramWeb.Plugs.RateLimit, limit: 10, period: 60_000
  end

  # Shared auth / abuse / onboarding / rate-limit stack for authenticated API
  # endpoints. Used by BOTH the vault-scoped REST scope and the MCP scope so a
  # new security control can't be added to one and silently missed on the other.
  # Each scope appends its own tail (VaultPlug for REST; OAuthScopeEnforce for
  # MCP) after this pipeline.
  @authed_parser_opts EngramWeb.BodyLimits.authed_parser_opts()

  pipeline :authed_api do
    # Vault and MCP requests: every tenant transaction gets the write bound.
    plug EngramWeb.Plugs.StatementTimeout, :write
    plug EngramWeb.Plugs.PreAuthRateLimit
    plug EngramWeb.Plugs.Auth
    plug EngramWeb.Plugs.PreAuthRateLimit, phase: :verified
    # The body, up to `BodyLimits.max_bytes/0`, only now that the caller is
    # verified and within its rate limit (`EngramWeb.Plugs.DeferAuthedBody`
    # kept the endpoint from parsing it).
    plug EngramWeb.Plugs.McpBodyParser, @authed_parser_opts
    plug EngramWeb.Plugs.BodyParser, @authed_parser_opts
    plug EngramWeb.Plugs.AccountDeleted
    plug EngramWeb.Plugs.DeviceFingerprint
    plug EngramWeb.Plugs.RotationLockCheck
    plug EngramWeb.Plugs.RequireOnboarding
    plug EngramWeb.Plugs.RequireActiveSubscription
    plug EngramWeb.Plugs.BumpActivity
    plug EngramWeb.Plugs.WebActivity
    # AFTER BumpActivity, deliberately. An earlier position gave a nicer
    # message (upgrade beats "finish onboarding") and cost liveness: a refused
    # request never stamps `last_active_at`, both transports refuse a
    # below-floor client, and `InactivityCleanup` soft-deletes at 90 days —
    # dropping Qdrant points and S3 attachments for someone syncing daily.
    # `ChannelGate` already refuses that trade for `api_access/2` in as many
    # words: "data loss beats a stale row". Message precedence is worth less.
    plug EngramWeb.Plugs.RequireAccountNotPaused
    plug EngramWeb.Plugs.RequirePluginVersion
    plug EngramWeb.Plugs.RequireApiRpsBudget
  end

  # Account, onboarding and billing scopes: reads get the short DB statement
  # bound, writes the vault one (EngramWeb.Plugs.StatementTimeout).
  pipeline :auth_statement_timeout do
    plug EngramWeb.Plugs.StatementTimeout, :auth
  end

  # RequireSession that still admits API keys: rejects third-party OAuth grants
  # and plugin device tokens. A named pipeline because `pipe_through` cannot
  # pass plug options.
  pipeline :require_session_allow_api_key do
    plug EngramWeb.Plugs.RequireSession, allow_api_key: true
  end

  # As above, plus the plugin's device token. Only for the feedback box.
  pipeline :require_session_allow_plugin do
    plug EngramWeb.Plugs.RequireSession, allow_api_key: true, allow_device_token: true
  end

  # As above, plus an upload-link session (`Engram.Attachments.UploadLinks`).
  # Only for the three direct upload routes that declare
  # `token_surface: :upload_link` (`POST /logs` declares it too, and has no
  # `RequireSession`).
  pipeline :require_session_allow_upload_link do
    plug EngramWeb.Plugs.RequireSession,
      allow_api_key: true,
      allow_device_token: true,
      allow_upload_link: true
  end

  # First-party browser session only. `RequireAdmin` checks WHO the user is,
  # not HOW they authenticated, so without `RequireSession` any API key, OAuth
  # grant or plugin token an admin issued inherits the admin plane, including
  # password-reset tokens for every user. `OAuthScopeEnforce` sets the assigns
  # `RequireSession` keys on.
  pipeline :require_admin do
    plug EngramWeb.Plugs.RequireAdmin
    plug EngramWeb.Plugs.OAuthScopeEnforce
    plug EngramWeb.Plugs.RequireSession
  end

  # Internal scrape pipeline for the PromEx /metrics endpoint. Fails closed
  # via shared bearer token (see EngramWeb.Plugs.MetricsAuth) so the route
  # is safe even though the path is publicly reachable through the ALB —
  # the Grafana Agent sidecar is the only legitimate caller.
  pipeline :metrics_internal do
    plug :accepts, ["text"]
    plug EngramWeb.Plugs.MetricsAuth
  end

  pipeline :oauth_api do
    plug :accepts, ["json"]

    # Keyed per client on token/revoke and per IP elsewhere (#1974): vendor
    # backends share IPs, so a per-IP token limit refused every user of a
    # connector at once. Tagged `purpose: :oauth`; the metric tag is what
    # alerts, the request log carries the 429 line (#1643).
    plug EngramWeb.Plugs.OAuthRateLimit

    # Not all of this pipeline answers JSON. `GET /oauth/authorize` renders
    # HTML on the error paths (OAuthAuthorizeController.render_client_error/2
    # and render_server_error/2 both send `text/html`), so the OAuth entry
    # point was serving framable, sniffable documents with no headers at all.
    #
    # The CSP is set EXPLICITLY, not left to the default. `put_secure_browser_headers/2`
    # runs `put_secure_defaults/1` first and merges your map over it, so it
    # always emits a CSP — Phoenix's default is `frame-ancestors 'self'`, and
    # per CSP Level 2 §7.4.1 `frame-ancestors` SUPERSEDES `x-frame-options` in
    # every browser that supports both. Sending DENY next to a default CSP
    # produces an effective policy of `'self'`: the header says one thing and
    # the browser does another.
    #
    # `default-src 'none'` is exact here rather than merely strict — these
    # pages are a heading and two paragraphs, with no script, style, image or
    # fetch of any kind. It also applies to this pipeline's JSON routes, where
    # a CSP is inert.
    plug :put_secure_browser_headers, %{
      "x-content-type-options" => "nosniff",
      "x-frame-options" => "DENY",
      "referrer-policy" => "origin",
      "content-security-policy" =>
        "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
    }
  end

  # OpenAPI spec serving — PutApiSpec needs its `module:` option, which a
  # bare `pipe_through` can't supply, so it lives in its own pipeline.
  pipeline :openapi do
    plug OpenApiSpex.Plug.PutApiSpec, module: EngramWeb.ApiSpec
  end

  # Applied to the handful of PUBLIC, UNAUTHENTICATED documents that are pure
  # functions of (dialed host, deploy) and are cached at the Cloudflare edge:
  # the OAuth discovery documents and the OpenAPI spec. One pipeline for all of
  # them so the cache header and the CORS correction below cannot drift apart.
  pipeline :public_cacheable do
    plug :public_cacheable_headers
  end

  # `/api/openapi` is ~72 KB of JSON that `OpenApiSpex.Plug.RenderSpec`
  # re-renders on EVERY request, and it changes only when a deploy changes the
  # spec. It was going out as `max-age=0, private, must-revalidate` (Phoenix's
  # default), so the edge reported `cf-cache-status: DYNAMIC` and every docs
  # page load, API explorer and codegen run crossed Cloudflare -> ALB ->
  # Fargate to rebuild a constant.
  #
  # Safe for the CI drift gate: that gate generates the spec locally with
  # `mix openapi.spec.json` and diffs it against the committed `openapi.json`
  # (verify.yml). It never fetches this endpoint, so a cached copy cannot make
  # it pass on stale content.
  #
  # Same 5 minute TTL as the OAuth discovery documents, deliberately. This
  # payload is far bigger so a longer TTL is tempting, but it buys little: a
  # docs reader fetches it once per page and 5 minutes already covers a
  # browsing session, while a short window keeps a bad deploy from being
  # pinned at the edge.
  #
  # The OTHER header these paths need — a constant
  # `access-control-allow-origin` — is NOT set here. It lives in
  # `EngramWeb.Plugs.CORS`, keyed on PATH, because that is the predicate the
  # edge uses. A router pipeline only runs for a matched ROUTE, so pinning it
  # here left a request under `/.well-known/oauth-` that matches no route
  # getting an echoed Origin on a response the edge already considered
  # cacheable. See the comment on `@cacheable_prefixes` there.
  #
  # This header alone is NOT sufficient at the edge. Cloudflare's default Cache
  # Level only treats known static file extensions as eligible, so these
  # extensionless JSON paths stay `cf-cache-status: DYNAMIC` no matter what we
  # send here. The paired Cache Rule lives in engram-infra
  # (`main/cloudflare/cache.tf`) and is host-scoped to api/mcp, because the same
  # paths return the SPA shell on app/staging. If you see DYNAMIC after
  # deploying, that rule is missing or its host list is wrong — not this header.
  defp public_cacheable_headers(conn, _opts) do
    Plug.Conn.put_resp_header(conn, "cache-control", "public, max-age=300")
  end

  # SPA shell pipeline — HTML responses with strict browser-security headers.
  # x-frame-options=DENY is critical for /oauth/consent: without it the consent
  # UI could be iframed by an attacker site and the approval click hijacked.
  #
  # CSP: built per request by `EngramWeb.CSP` from the policy file shared with
  # the Cloudflare saas bundle (frontend/scripts/csp-policy.json). script-src
  # has no 'unsafe-inline': `put_csp_header` mints a nonce, and SpaController
  # stamps it on the runtime-config <script> and index.html's inline script.
  # A stricter Report-Only policy rides along as the next tightening step.
  #
  # Sobelow's Config.CSP check only reads a literal map, so it flags this
  # pipeline. Skipped by name here, not by line in `.sobelow-skips`: a line
  # pin broke on every edit above this point. `csp_pipeline_test.exs` is the
  # guard that the CSP plug stays wired.
  # sobelow_skip ["Config.CSP"]
  pipeline :spa do
    plug :accepts, ["html"]

    plug :put_secure_browser_headers, %{
      "x-content-type-options" => "nosniff",
      "x-frame-options" => "DENY",
      # Mirrors frontend/public/_headers, which covers ONLY the Cloudflare
      # bundle. This pipeline serves the self-hosted SPA (and staging).
      # `strict-origin`: scheme+host only, and nothing on an https->http
      # downgrade. Not Phoenix's default `strict-origin-when-cross-origin`,
      # which sends the full path same-origin, i.e. `/link?code=` and
      # `/reset-password?token=` ride the Referer of every same-origin
      # subresource, including the lazy route chunk that loads before the
      # page can scrub the URL.
      #
      # Self-host is where this matters MOST: password reset sits behind
      # RequireLocalAuth, so the token flow only exists on this deployment.
      #
      # Only set here. The :api pipelines answer JSON, not documents, and a
      # referrer policy governs requests a document makes.
      "referrer-policy" => "strict-origin"
    }

    plug :put_csp_header
  end

  pipeline :rate_limit_oauth_clients do
    plug EngramWeb.Plugs.OAuthRateLimit
  end

  pipeline :rate_limit_device_auth do
    plug EngramWeb.Plugs.DeviceAuthRateLimit
  end

  defp put_csp_header(conn, _opts) do
    nonce = EngramWeb.CSP.nonce()

    conn
    |> Plug.Conn.assign(:csp_nonce, nonce)
    |> Plug.Conn.put_resp_header("content-security-policy", EngramWeb.CSP.header(nonce))
    |> Plug.Conn.put_resp_header(
      "content-security-policy-report-only",
      EngramWeb.CSP.report_only_header(nonce)
    )
  end

  # PromEx Prometheus scrape endpoint. Bearer-auth guarded; the
  # Grafana Agent sidecar in the prod ECS task is the only legitimate
  # caller. Token is set via :metrics_auth_token in runtime.exs.
  scope "/" do
    pipe_through :metrics_internal
    forward "/metrics", PromEx.Plug, prom_ex_module: Engram.PromEx
  end

  # Paddle webhooks — no auth, raw body for signature verification
  scope "/webhooks", EngramWeb do
    pipe_through :api

    post "/paddle", WebhookController, :paddle
    post "/clerk", WebhookController, :clerk
    post "/resend", WebhookController, :resend
  end

  # OAuth 2.1 discovery documents — RFC 8414 + RFC 9728. Public, no auth.
  # MCP clients (Claude Connectors, Cursor, ChatGPT custom GPTs, etc.)
  # probe these to learn how to negotiate auth against /api/mcp.
  scope "/.well-known", EngramWeb do
    pipe_through [:api, :public_cacheable]

    get "/oauth-protected-resource", WellKnownController, :protected_resource
    get "/oauth-authorization-server", WellKnownController, :authorization_server

    # RFC 9728 §3.1 inserts the well-known segment BEFORE the resource's path,
    # so a resource at `https://host/api/mcp` publishes here. A strict client
    # derives this URL from the resource it dialed and tries it FIRST; we served
    # only the bare form above, so this 404'd and only clients that also guess
    # the root convention ever reached discovery. Same document either way — on
    # the dedicated MCP host the resource is the bare host (#634), for which the
    # bare form above is already the spec-correct location.
    get "/oauth-protected-resource/api/mcp", WellKnownController, :protected_resource
  end

  # MCP Server Card + AI Catalog (experimental-ext-server-card). Directories
  # (Smithery, MCPRush) read the card when their scanners cannot get past OAuth
  # to call `tools/list` themselves. `:api_any_accept`, NOT `:api`: the spec has
  # clients send `Accept: application/mcp-server-card+json`, which
  # `plug :accepts, ["json"]` would 406.
  scope "/.well-known", EngramWeb do
    pipe_through [:api_any_accept, :public_cacheable]

    get "/mcp/server-card.json", WellKnownController, :mcp_server_card
    get "/ai-catalog.json", WellKnownController, :ai_catalog
  end

  # `<streamable-http-url>/server-card`, the location the spec reserves. On
  # mcp.engram.page, HostRewrite maps `/server-card` here.
  scope "/api", EngramWeb do
    pipe_through [:api_any_accept, :public_cacheable]

    get "/mcp/server-card", WellKnownController, :mcp_server_card
  end

  # OpenAI's plugin portal, Google Connected Console and Meta's Muse portal prove
  # we own the MCP domain by fetching these and comparing the token to theirs. No
  # pipeline: `:api` 406s a text/plain Accept, and `:public_cacheable` would pin
  # a stale token at the edge after a new draft rotates it.
  scope "/.well-known", EngramWeb do
    get "/openai-apps-challenge", WellKnownController, :openai_apps_challenge
    get "/google-connected-apps", WellKnownController, :google_connected_apps
    get "/muse-challenge/:token", WellKnownController, :muse_challenge
  end

  # OAuth 2.1 endpoints — public + rate-limited per IP. Endpoint handlers
  # validate client_id, redirect_uri, and PKCE themselves; no router-level
  # auth. DCR mints public PKCE clients with no `client_secret`.
  scope "/oauth", EngramWeb do
    pipe_through :oauth_api

    post "/register", OAuthRegisterController, :register
    post "/token", OAuthTokenController, :exchange
    post "/revoke", OAuthRevokeController, :revoke
  end

  # OAuth 2.1 user-facing authorize endpoint (RFC 6749 §4.1.1).
  # PUBLIC: browsers hit this via 302 from the OAuth client and do not
  # carry Bearer headers on navigation. The controller validates
  # client_id + redirect_uri + PKCE then 302s to the SPA at
  # /oauth/consent, which mediates consent under the user's existing
  # JWT session.
  scope "/oauth", EngramWeb do
    pipe_through :oauth_api

    get "/authorize", OAuthAuthorizeController, :show
  end

  # All API routes under /api prefix
  scope "/api", EngramWeb do
    # Public endpoints (no auth required, no rate limit)
    pipe_through :api
    get "/health", HealthController, :index
    get "/health/deep", HealthController, :deep
  end

  # Paddle.js boot config for /pay (Paddle's default payment link), which opens
  # in fresh, often logged-out tabs. The client-side token is public by design.
  # NOT :public_cacheable: CORS echoes the request Origin here, so a shared
  # cache would replay one origin's ACAO to another (and keep a self-host 404),
  # see docs/context/edge-cache-request-varying-headers.md. One fetch per
  # page load does not need an edge cache. Rate limited per IP, and
  # app-wide in `Billing.check_payment_link/1`: with a transaction id it reads
  # Paddle under our server key.
  scope "/api", EngramWeb do
    pipe_through [:api, :rate_limit_auth]
    get "/billing/paddle-client", BillingController, :paddle_client
  end

  # OpenAPI spec: public, no auth, on purpose. It drives the docs site and AI
  # clients, and the same document is committed to this public repo
  # (`openapi.json`), so gating the route would hide nothing. Every route it
  # lists enforces its own auth.
  # No EngramWeb alias on this scope: RenderSpec is an open_api_spex plug,
  # not an Engram controller.
  scope "/api" do
    pipe_through [:api, :openapi, :public_cacheable]
    get "/openapi", OpenApiSpex.Plug.RenderSpec, []
  end

  # Full dependency matrix for humans + Grafana. Admin-gated so the
  # response (which names every dep + its status) is not a public
  # information leak. NOT used by ALB or container HCs.
  scope "/api", EngramWeb do
    pipe_through [:api, EngramWeb.Plugs.Auth, :require_admin]
    get "/health/diagnostics", HealthController, :diagnostics
  end

  scope "/api", EngramWeb do
    # Device flow: unauthenticated, limited per credential so people sharing
    # one network address do not share a bucket.
    pipe_through [:api, :rate_limit_device_auth]
    post "/auth/device", DeviceAuthController, :start
    post "/auth/device/token", DeviceAuthController, :token
    post "/auth/token/refresh", DeviceAuthController, :refresh
  end

  scope "/api", EngramWeb do
    pipe_through [:api, :rate_limit_auth]

    # Self-host install census collector (SaaS only; self-host answers 404).
    post "/telemetry/ping", InstallPingController, :create

    # Upload link redeem: no bearer, the single-use link token in the body.
    # Limited per address before anything runs; every failure is one 410.
    post "/upload-links/redeem", UploadLinksController, :redeem
  end

  # Clear-Site-Data for a Clerk sign-out (the local logout sets it itself).
  # Bearer-only, so a cross-site form cannot make a browser drop its cache; the
  # SPA calls it before Clerk ends the session. Rate limited before Auth.
  scope "/api", EngramWeb do
    pipe_through [:api, :rate_limit_auth, EngramWeb.Plugs.Auth]

    post "/auth/clear-cache", ClearCacheController, :create
  end

  # Local auth endpoints — always compiled, guarded at runtime by RequireLocalAuth plug
  scope "/api/auth", EngramWeb do
    pipe_through [:api, :rate_limit_auth, EngramWeb.Plugs.RequireLocalAuth]

    post "/register", LocalAuthController, :register
    post "/login", LocalAuthController, :login
    post "/refresh", LocalAuthController, :refresh
    post "/logout", LocalAuthController, :logout

    # Public preview — confirms an invite is valid + shows its label before signup.
    post "/invite/preview", LocalAuthController, :invite_preview

    # Public self-host bootstrap probe — drives first-run UX on the sign-in/up pages.
    get "/bootstrap", LocalAuthController, :bootstrap

    # Public reset — the one-time token is itself the credential.
    post "/password/reset", PasswordController, :reset
  end

  # User-scoped authenticated endpoints (no vault context needed)
  scope "/api", EngramWeb do
    pipe_through [
      :api,
      :auth_statement_timeout,
      EngramWeb.Plugs.Auth,
      # Surfaces oauth_scope_vault_ids so GET /vaults can filter its list to
      # the grant (Engram.Permissions.vault_scope reads this assign). Must run
      # before anything that resolves the vault list.
      EngramWeb.Plugs.OAuthScopeEnforce,
      # Stamps app.user_id on the request span right after Auth resolves
      # current_user. No current_vault at this scope, so app.vault_id is
      # simply absent from these spans.
      EngramWeb.Plugs.TraceUserAttrs,
      # Gate deleted (410) / suspended (403) accounts off the management plane.
      # A user soft-deleted by the inactivity sweep or admin-suspended still
      # holds a valid JWT; without this they could mint API keys, CRUD vaults,
      # and change billing until token expiry.
      EngramWeb.Plugs.AccountLifecycle,
      EngramWeb.Plugs.WebActivity,
      EngramWeb.Plugs.RotationLockCheck,
      EngramWeb.Plugs.RequireApiRpsBudget
    ]

    # User info
    get "/user/storage", StorageController, :index
    get "/me", UsersController, :me
    patch "/me", UsersController, :update

    # Authenticated password change (old + new). Reset (token-gated) is public.
    post "/auth/password/change", PasswordController, :change

    # Credential + account-wide primitives — first-party session only. Neither a
    # vault-restricted API key nor a third-party OAuth grant may mint, enumerate
    # or revoke credentials for this user, or delete the account: issuing
    # yourself a broader credential than your grant is privilege escalation.
    scope "/" do
      pipe_through EngramWeb.Plugs.RequireSession
      get "/api-keys", AuthController, :list_api_keys
      post "/api-keys", AuthController, :create_api_key
      delete "/api-keys/:id", AuthController, :revoke_api_key
      get "/connections", ConnectionsController, :index
      delete "/connections/oauth/:client_id", ConnectionsController, :delete_oauth
      patch "/connections/oauth/:client_id", ConnectionsController, :update_oauth
      delete "/connections/device/:family_id", ConnectionsController, :delete_device
      post "/connections/pat", ConnectionsController, :create_pat
      delete "/connections/pat/:id", ConnectionsController, :delete_pat
      patch "/connections/pat/:id", ConnectionsController, :update_pat
      get "/security-events", SecurityEventsController, :index

      # Account deletion is the most account-wide primitive there is.
      delete "/me", UsersController, :delete

      # A full copy of the account: for the person, not for an app's grant.
      get "/account/exports", AccountExportsController, :index
      post "/account/exports", AccountExportsController, :create
      post "/account/exports/:id/parts/:part/download", AccountExportsController, :download
      get "/account/exports/:id/parts/:part/file", AccountExportsController, :file

      # Device-flow approval MINTS a device refresh token bound to any vault the
      # user owns (or a brand-new one via vault_id: "new"). `/auth/device/start`
      # is public, so without this a third-party grant could start its own
      # device flow and approve it with its own token — the same escalation as
      # POST /api-keys. The approval UX is the browser, which always carries a
      # session; verified against the SPA, the e2e helpers and the plugin.
      post "/auth/device/authorize", DeviceAuthController, :authorize

      # Purge is IMMEDIATE, irreversible destruction of user data, so it needs
      # the human at the keyboard rather than an app acting on their behalf.
      # An OAuth grant — even an all-vaults one — is consent to read and write
      # notes; it is not consent to destroy a vault beyond recovery. Its sibling
      # `delete` is soft and restorable (`Engram.Trash` window + a `restore` route), so
      # that one stays on the per-vault scope check in VaultsController, which
      # is the right guard for a reversible action.
      post "/vaults/:id/purge", VaultsController, :purge

      # Billing WRITES and capability mints. A grant to read and write notes is
      # not consent to change what the user pays. `portal` and
      # `payment-update-transaction` are GETs, but each MINTS a Paddle-hosted
      # bearer URL/transaction over the user's payment methods, so they are
      # writes in everything but verb. Read-only billing stays on the open
      # pipeline below. Verified callers: the SPA only (frontend/src/api and
      # billing-page.tsx); no API key or OAuth grant calls these in lib/, test/,
      # e2e/ or frontend/.
      get "/billing/portal", BillingController, :customer_portal
      get "/billing/payment-update-transaction", BillingController, :payment_update_transaction
      post "/billing/cancel-subscription", BillingController, :cancel_subscription
      post "/billing/reverse-cancel", BillingController, :reverse_cancel
      post "/billing/resume", BillingController, :resume_subscription
      post "/billing/plan-change/confirm", BillingController, :plan_change_confirm

      # Billing PII reads. Subscription detail, transaction history and invoices
      # carry the user's name, address and payment history; a grant to read and
      # write notes is not consent to that. Verified callers: the SPA only. The
      # plugin reads `/billing/usage` (open pipeline below).
      get "/billing/subscription", BillingController, :subscription_detail
      get "/billing/transactions", BillingController, :transactions
      get "/billing/transactions/:id/invoice", BillingController, :transaction_invoice

      # Consent MINTS an authorization code for whatever `client_id` and
      # `vault_ids` the caller passes, and ownership is checked against the USER
      # rather than the calling credential. `/oauth/register` is public DCR, so
      # off this pipeline a third-party app could register its own client,
      # self-consent, and exchange for an all-vaults token with no user in the
      # loop — a grant scoped to vault A minting one covering A and B.
      #
      # Every real caller is a browser under a first-party session: the SPA
      # (Clerk on SaaS; `Local.issue_access_token/2` on self-host, which sets no
      # `scope` claim) and the e2e helpers, which authenticate with Clerk
      # session tokens (`e2e/tests/api_only/test_71_connections.py`,
      # `e2e/helpers/mcp_conformance.py`).
      post "/oauth/authorize/consent", OAuthAuthorizeController, :consent
    end

    # Vault management (user-level, not vault-scoped)
    get "/vaults", VaultsController, :index
    post "/vaults/register", VaultsController, :register
    get "/vaults/:id", VaultsController, :show
    patch "/vaults/:id", VaultsController, :update
    delete "/vaults/:id", VaultsController, :delete
    post "/vaults/:id/restore", VaultsController, :restore
    # `/vaults/:id/purge` is NOT here — it sits in the RequireSession block
    # above. Irreversible destruction is session-only; see the note there.

    # Billing READS. Paddle checkout opens client-side via paddle.js, so the
    # backend only exposes status, usage and the public client config here.
    # Subscription detail, transactions and invoices carry PII (name, address,
    # payment history), and everything that CHANGES what the user pays — or
    # mints a Paddle-hosted capability — sits in the RequireSession block above.
    # `plan-change/preview` is a POST but changes nothing and mints nothing:
    # it prices a hypothetical swap, so it stays a read.
    get "/billing/status", BillingController, :status
    get "/billing/usage", BillingController, :usage
    get "/billing/config", BillingController, :config
    # Status only, of a checkout the caller opened: read during onboarding.
    get "/billing/checkout-transactions/:id", BillingController, :checkout_transaction
    post "/billing/plan-change/preview", BillingController, :plan_change_preview
  end

  # Onboarding scope — same as the user-scoped pipeline above, but WITHOUT
  # `RequireApiRpsBudget`. Every tier's `api_rps_cap` is 30/s (#1974), but an
  # override of 0 is the per-user kill switch, and onboarding must still
  # complete for a user so switched off. Onboarding endpoints are bounded by
  # the Auth-pipe rate limit instead.
  scope "/api", EngramWeb do
    pipe_through [
      :api,
      :auth_statement_timeout,
      EngramWeb.Plugs.Auth,
      # Surfaces oauth_scope_vault_ids so GET /bootstrap's embedded vault list
      # gets the same grant-scoped filtering as GET /vaults — this scope is a
      # separate pipe_through from the one above, so it needs its own copy.
      EngramWeb.Plugs.OAuthScopeEnforce,
      # Stamps app.user_id on the request span (no current_vault at this
      # onboarding scope, so app.vault_id stays absent here too).
      EngramWeb.Plugs.TraceUserAttrs,
      EngramWeb.Plugs.AccountLifecycle,
      EngramWeb.Plugs.RotationLockCheck
    ]

    # Consolidated first-load payload: onboarding + capabilities + vaults
    # (+ billing when enabled) in one round-trip. Sits here (not the
    # vault-scoped pipeline) so the SPA can fetch it before onboarding is
    # complete to learn `next_step`.
    get "/bootstrap", BootstrapController, :show

    # The index counters on their own, so the SPA can refresh the cap banner
    # after a note create/delete without re-running the whole first-load
    # payload. Same pipeline as /bootstrap deliberately: it is seeded from
    # there and must stay reachable under the same conditions.
    get "/index-status", BootstrapController, :index_status

    # Onboarding wizard — status + TOS acceptance. Exempt from
    # RequireOnboarding (the plug is only on the vault-scoped pipeline)
    # so the wizard can actually function before completion.
    get "/onboarding/status", OnboardingController, :status

    # Consent writes. Accepting the ToS / Free tier is a binding act by the
    # human, and the current ToS version + hash are public, so a third-party
    # OAuth grant must never record it. API keys stay allowed: Free users
    # onboard with one (see the scope comment above).
    scope "/" do
      pipe_through :require_session_allow_api_key
      post "/onboarding/accept-terms", OnboardingController, :accept_terms
      # Free-tier acceptance — Continue with Free CTA in /onboard/billing.
      # Sets `free_tier_accepted_at` (idempotent) and returns updated status.
      post "/onboarding/accept_free_tier", OnboardingController, :accept_free_tier
      # FTUX questionnaire — PATCH (frontend api client has no PUT helper).
      patch "/onboarding/profile", OnboardingController, :set_profile
    end

    # User-voice answers (onboarding survey, cancel reason, feedback box).
    # Not the vault scope: the survey is answered mid-wizard. Admits the
    # plugin's device token too, since its feedback modal posts here.
    scope "/" do
      pipe_through :require_session_allow_plugin
      post "/feedback", FeedbackController, :create
      # The plugin's first-sync summary (counts only), for product analytics.
      post "/analytics/sync-summary", AnalyticsController, :sync_summary
    end

    post "/onboarding/actions", OnboardingController, :record

    # The web app's funnel events into our event log (never PostHog). Here,
    # not the vault scope: onboarding steps are sent mid-wizard. Browser
    # session only: no API key, plugin token or OAuth grant sends them.
    scope "/" do
      pipe_through EngramWeb.Plugs.RequireSession
      post "/analytics/events", AnalyticsController, :events
    end

    # Client trace beacon ingest. Must work before onboarding completes (the
    # SPA emits render/sync spans from the very first screen), so it lives in
    # this scope rather than the vault-scoped/RequireOnboarding pipeline.
    post "/telemetry/spans", TelemetryController, :create
  end

  # Operator insights: every tenant's analytics, read-only. Its own scope
  # and plug (role "operator" on a browser session, else 404), never a role
  # switch on another route. See Engram.Insights.
  scope "/api/operator/insights", EngramWeb.Operator, as: :operator do
    pipe_through [
      :api,
      EngramWeb.Plugs.Auth,
      EngramWeb.Plugs.OAuthScopeEnforce,
      EngramWeb.Plugs.RequireOperator
    ]

    get "/", InsightsController, :index
    get "/users/:user_id", InsightsController, :timeline
    get "/:report", InsightsController, :show
  end

  # Self-host admin scope. 404 under Clerk (RequireAdmin gates on local auth);
  # 403 for non-admins. There is no named `:authenticated` pipeline, so we list
  # EngramWeb.Plugs.Auth explicitly. Invite/user routes are added in their own
  # phases (B4/C4); only registration-mode routes exist for now.
  scope "/api/admin", EngramWeb.Admin, as: :admin do
    pipe_through [:api, EngramWeb.Plugs.Auth, :require_admin]

    get "/registration", RegistrationController, :show
    # PATCH (not PUT): the frontend `api` client exposes get/post/patch/del, no put.
    patch "/registration", RegistrationController, :update

    # Self-host install census opt-in (what is sent + the operator's answer).
    get "/telemetry", TelemetryController, :show
    patch "/telemetry", TelemetryController, :update

    resources "/invites", InviteController, only: [:index, :create, :delete]

    get "/users", UserController, :index
    patch "/users/:id", UserController, :update
    delete "/users/:id", UserController, :delete
    post "/users/:id/password-reset", UserController, :password_reset
  end

  # OAuth public client metadata — surfaces `client_name` to the SPA
  # consent UI without exposing it in the redirect URL bar. Public
  # because client_id is itself public (returned by DCR); client_name
  # is non-secret. Rate-limited per IP across all ids to deter enumeration.
  scope "/api/oauth", EngramWeb do
    pipe_through [:api, :rate_limit_oauth_clients]

    get "/clients/:client_id", OAuthClientsController, :show
  end

  # The vault-scoped REST tail after `:authed_api`, shared by the two
  # vault-scoped scopes below. Plugs listed in `pipe_through` itself, not a
  # pipeline: `vault_access_attack_test.exs` finds vault routes by
  # `VaultPlug in route_info.pipe_through`. Defined here, not beside the
  # pipelines, so the `.sobelow-skips` fingerprints (they carry line numbers)
  # stay put.
  @vault_tail [
    # Surfaces oauth_scope_vault_ids so VaultPlug's Permissions check sees the
    # grant; must run before VaultPlug, which reads that assign.
    EngramWeb.Plugs.OAuthScopeEnforce,
    EngramWeb.Plugs.VaultPlug,
    # Runs last so both current_user and current_vault are resolved:
    # stamps app.user_id AND app.vault_id on the request span.
    EngramWeb.Plugs.TraceUserAttrs
  ]

  # `POST /api/logs`: the vault-scoped stack with `ClientLogsThrottle` in front.
  # A client already refused over its log line budget is answered there from
  # one ETS read, before PreAuthRateLimit, Auth or any DB query. Its own scope
  # because a pipeline is per scope; this one matches before the scope below.
  scope "/api", EngramWeb do
    pipe_through [:api, EngramWeb.Plugs.ClientLogsThrottle, :authed_api] ++ @vault_tail

    # Also open to an upload-link session: the MCP Apps widget's warn/error
    # lines (#3120). Write only; `GET /logs` does not declare the surface.
    post "/logs", LogsController, :ingest, private: %{token_surface: :upload_link}
  end

  # Vault-scoped authenticated endpoints (VaultPlug resolves current_vault)
  scope "/api", EngramWeb do
    # PreAuthRateLimit runs FIRST — before Auth — so 401-loop attacks against
    # any vault-scoped path (notes, search, folders, tags, attachments, logs,
    # sync, mcp) are bucketed per {path-category, ip, jwt-sub-or-anon} and
    # rejected with 429 even when the Bearer token is garbage. Cloudflare
    # cannot count response-conditional (auth-rejected) requests on the Free
    # tier, so this is the only thing standing between an attacker and the
    # auth gate. RequireOnboarding gates vault access on TOS + active
    # subscription (skipped entirely in self-host mode; see
    # lib/engram/onboarding.ex).
    # RequireInteractionsBudget: API-key requests only; the web app, plugin and
    # MCP are not metered here (see the plug's moduledoc).
    pipe_through [:api, :authed_api, EngramWeb.Plugs.RequireInteractionsBudget] ++ @vault_tail

    # Notes CRUD
    post "/notes/rename", NotesController, :rename
    post "/notes/append", NotesController, :append
    post "/notes/ctime", NotesController, :set_ctimes
    post "/notes", NotesController, :upsert
    get "/notes/changes", NotesController, :changes
    get "/notes/by-id/:id", NotesController, :show_by_id
    get "/notes/by-id/:id/backlinks", NotesController, :backlinks
    delete "/notes/by-id/:id", NotesController, :delete_by_id
    # REST /notes/:id/updates + GET /vault/heads DELETED (Phase E3/#1088) — Yjs
    # deltas AND head discovery travel ONLY over the crdt: socket topic now.
    get "/notes/*path", NotesController, :show
    delete "/notes/*path", NotesController, :delete

    # Notes + folders batch ops — IdempotencyKey enforces X-Idempotency-Key +
    # replay cache so retries (mobile flaps, double-clicks) don't double-execute.
    # The plug halts with the cached response BEFORE the action runs.
    scope "/" do
      pipe_through EngramWeb.Plugs.IdempotencyKey
      post "/notes/batch-delete", NotesController, :batch_delete
      post "/notes/batch-move", NotesController, :batch_move
      post "/folders/batch-delete", FoldersController, :batch_delete
      post "/folders/batch-move", FoldersController, :batch_move
      post "/attachments/batch-move", AttachmentsController, :batch_move
      post "/attachments/batch-delete", AttachmentsController, :batch_delete
    end

    # Metadata
    get "/tags", TagsController, :index
    get "/types", TypesController, :index
    get "/trash", TrashController, :index
    post "/trash/:kind/:id/restore", TrashController, :restore

    # Erases for good, so the web app only: no API key, plugin token or AI
    # connection, which can all delete and restore, gets this.
    scope "/" do
      pipe_through EngramWeb.Plugs.RequireSession
      post "/trash/empty", TrashController, :empty
      delete "/trash/:kind/:id", TrashController, :delete
    end

    get "/fields", FieldsController, :index
    get "/folders/explicit", FoldersController, :explicit
    get "/folders/list", FoldersController, :list
    get "/folders/by-id/:id/notes", FoldersController, :list_notes
    post "/folders/rename", FoldersController, :rename
    post "/folders/batch", FoldersController, :batch_create
    post "/folders", FoldersController, :create
    get "/folders", FoldersController, :index
    delete "/folders/*path", FoldersController, :delete

    # One read for the whole web file tree. See VaultTreeController's moduledoc
    # for why the per-folder endpoints could not serve this.
    get "/vault/tree", VaultTreeController, :show
    get "/vault/tree/page", VaultTreePagesController, :page
    get "/vault/tree/changes", VaultTreePagesController, :changes
    get "/vault/tree/children", VaultTreePagesController, :children

    # Search
    post "/search", SearchController, :search

    # Sync
    get "/sync/manifest", SyncController, :manifest
    get "/sync/quiescence", SyncController, :quiescence

    # Attachments
    # `token_surface: :mcp`: an MCP OAuth token may upload here, as the
    # `get_attachment_upload_target` tool instructs (see `Plugs.Auth`).
    post "/attachments", AttachmentsController, :upload, private: %{token_surface: :mcp}
    get "/attachments", AttachmentsController, :index
    get "/attachments/changes", AttachmentsController, :changes
    # rename must come before *path wildcard so it is not swallowed
    post "/attachments/rename", AttachmentsController, :rename
    # Read-only, so outside the IdempotencyKey scope: a retry just asks again.
    post "/attachments/hash-match", AttachmentsController, :hash_match
    # Before the `*path` catch-all, which would otherwise swallow it. It shadows
    # a vault file stored literally at `by-id/<id>/backlinks` (no extension),
    # which `GET /attachments/*path` can then not fetch. Same class as
    # `/attachments/changes` above; accepted as vanishingly unlikely.
    get "/attachments/by-id/:id/backlinks", AttachmentsController, :backlinks
    # `token_surface: :mcp`: an MCP OAuth token may read (download) here, as
    # the `get_attachment_download_target` tool instructs. Delete and rename
    # stay off the MCP surface.
    get "/attachments/*path", AttachmentsController, :show, private: %{token_surface: :mcp}
    delete "/attachments/*path", AttachmentsController, :delete

    # Chunked uploads. Own prefix: under /attachments/ they would shadow the
    # *path show/delete routes for vault files in an `uploads/` folder. The
    # same MCP token surface as `POST /attachments`; every route, GET
    # included, is a write (`EngramWeb.ReadOnlyRoutes`).
    scope "/attachment-uploads" do
      post "/", AttachmentUploadsController, :start, private: %{token_surface: :mcp}
      get "/:id", AttachmentUploadsController, :status, private: %{token_surface: :mcp}

      put "/:id/parts/:n", AttachmentUploadsController, :put_part, private: %{token_surface: :mcp}

      post "/:id/complete", AttachmentUploadsController, :complete,
        private: %{token_surface: :mcp}

      delete "/:id", AttachmentUploadsController, :abort, private: %{token_surface: :mcp}

      # Staged (MCP) direct uploads (spec 2026-12-18): plaintext parts
      # straight to the private staging bucket, sealed by a background job.
      # The parts protocol's credentials (the MCP token surface); the status
      # and abort routes above dispatch on the session kind.
      post "/staged", AttachmentStagedController, :start, private: %{token_surface: :mcp}

      post "/staged/:id/part-urls", AttachmentStagedController, :part_urls,
        private: %{token_surface: :mcp}

      post "/staged/:id/complete", AttachmentStagedController, :complete,
        private: %{token_surface: :mcp}

      # Direct-to-S3 client-sealed transfer (#2896): first-party credentials
      # only, never the MCP token surface (an agent cannot run the client
      # crypto), so an OAuth grant is refused 403. The `:upload_link` surface
      # also admits an upload-link session (spec 2026-12-18 section 4.4):
      # these three routes and `POST /logs`, and no other, declare it.
      scope "/" do
        pipe_through :require_session_allow_upload_link

        post "/direct", AttachmentDirectController, :start,
          private: %{token_surface: :upload_link}

        post "/complete", AttachmentDirectController, :complete,
          private: %{token_surface: :upload_link}

        post "/:id/part-urls", AttachmentDirectController, :part_urls,
          private: %{token_surface: :upload_link}
      end
    end

    # A read (`EngramWeb.ReadOnlyRoutes`): a read-level key and a read-only
    # vault download direct too.
    scope "/" do
      pipe_through :require_session_allow_plugin
      post "/attachments/download-targets", AttachmentDirectController, :download_targets
    end

    # Remote logging (`POST /logs` is in its own scope above)
    get "/logs", LogsController, :index

    # Embedding status
    get "/embed-status", EmbedStatusController, :index
  end

  # MCP endpoint (JSON-RPC 2.0 over HTTP POST). Same auth / onboarding /
  # rate-limit stack as the vault-scoped API above, but deliberately WITHOUT
  # VaultPlug: McpController resolves the target vault itself (from the tool's
  # vault_id arg or the OAuth scope). VaultPlug would resolve the *default*
  # vault up front and either 404 the whole request when there is no default
  # (deleted default vault, #951) or 403 a restricted key whose permitted set
  # excludes the default — blocking valid clients before the controller's own
  # credential-scoped resolution (#729) can run. OAuthScopeEnforce surfaces the
  # vault_id/scope claims from OAuth-issued JWTs so the controller can honor the
  # bound vault.
  scope "/api", EngramWeb do
    pipe_through [
      :api,
      # BEFORE :authed_api — it must register its before_send callback while the
      # conn is still moving, since Plugs.Auth inside :authed_api halts. The
      # callback runs on halted conns and keys off the status actually sent, so
      # it covers OAuthScopeEnforce's 401s too, not just Auth's.
      EngramWeb.Plugs.McpAuthChallenge,
      # BEFORE :authed_api, for the same reason as the challenge above: the
      # seven halting plugs inside it never reach McpController, so their REST
      # bodies would go out as-is. Registers a before_send that rewrites a
      # refusal body into a JSON-RPC error while leaving the status alone.
      EngramWeb.Plugs.McpErrorEnvelope,
      # AFTER McpErrorEnvelope so its before_send callback is already
      # registered and rewrites this 403 into JSON-RPC, and BEFORE :authed_api
      # so a DNS-rebinding probe is refused on its own terms instead of
      # reaching auth (#1259). 403 is the status `2025-11-25` names for an
      # invalid Origin.
      EngramWeb.Plugs.McpOriginGuard,
      :authed_api,
      # No VaultPlug: McpController self-resolves the vault. TraceUserAttrs still
      # stamps app.user_id (app.vault_id stays nil — MCP is multi-vault per
      # connection, so there is no single request-level vault to tag).
      EngramWeb.Plugs.TraceUserAttrs,
      EngramWeb.Plugs.OAuthScopeEnforce
    ]

    post "/mcp", McpController, :handle, private: %{token_surface: :mcp}
  end

  # MCP transport is POST-only JSON-RPC (see the authed scope above).
  # Streamable-HTTP clients open a GET on the endpoint for a server→client
  # SSE stream, and DELETE to end a session — we offer neither. Answer 405 +
  # Allow here rather than letting GET/DELETE fall through to Phoenix's 404,
  # which clients treat as a missing endpoint and abort. Auth-free on
  # purpose: an unsupported method is a method-level fact, not an authz one.
  #
  # `:api_any_accept`, NOT `:api`: the GET that opens the stream carries
  # `Accept: text/event-stream`, and `plug :accepts, ["json"]` 406s it before
  # this controller runs. That made the 405 above unreachable for precisely the
  # clients it exists to serve — observed with Cursor, which falls back to the
  # legacy HTTP+SSE transport and aborts on the 406.
  scope "/api", EngramWeb do
    pipe_through :api_any_accept
    get "/mcp", McpController, :unsupported_transport_get
    delete "/mcp", McpController, :unsupported_transport_delete
  end

  # SPA routes, every path here mounts the React app. The static entries
  # below are whitelisted (not a blanket /*path catch-all) so unknown URLs
  # hit Phoenix's default 404 instead of silently rendering an HTML 200
  # over a typo'd API/OAuth/asset request. Every new top-level static SPA
  # route must be added here.
  #
  # Static SPA paths, then the vault namespace. Nothing dynamic lives at the
  # root: every path here is either a literal or sits under `/v`. That is
  # what retired both the reserved-slug list and the non-SPA deny-list --
  # see the comment on the `/v` routes below.
  #
  # Adding a route here that the React router does not have (or vice versa)
  # is caught by test/engram_web/spa_route_parity_test.exs, which reads the
  # same frontend/src/spa-routes.json the TS side does.
  scope "/", EngramWeb do
    pipe_through :spa

    get "/", SpaController, :index
    get "/sign-in", SpaController, :index
    get "/sign-up", SpaController, :index
    # /reset-password is a HARD load by construction: the link is minted
    # server-side (admin/user_controller.ex) and mailed to a user who is
    # locked out, so the SPA must boot from this URL with no prior session.
    # It survived for months only by falling through the old root
    # `get "/:slug"` wildcard; when that was deleted this became a 404 and
    # self-host password recovery broke outright. The route-parity test in
    # test/engram_web/spa_route_parity_test.exs now fails if any top-level
    # React route lacks an entry here.
    get "/reset-password", SpaController, :index
    # Paddle's default payment link (`/pay?_ptxn=<txn id>`), mailed for
    # renewals and payment-method updates: a hard load in a logged-out tab.
    get "/pay", SpaController, :index
    get "/link", SpaController, :index
    # Upload link page: the token rides in the fragment, never sent here.
    get "/upload", SpaController, :index
    get "/onboard", SpaController, :index
    get "/onboard/*path", SpaController, :index
    get "/settings", SpaController, :index
    get "/settings/*path", SpaController, :index
    get "/note/*path", SpaController, :index
    get "/oauth/consent", SpaController, :index
    # Operator insights page; the SPA shows a 404 to anyone else.
    get "/operator", SpaController, :index

    # Vault-scoped SPA routes. These mirror the React subtree under
    # `/v/:slug` EXACTLY -- index and `:itemId` -- rather than a single greedy
    # `/v/*path`.
    #
    # Greedy was wrong for the reason the deleted deny-list existed: it made
    # `/v/work/n-1/extra` a 200 SPA shell that renders an in-app 404, so a
    # broken deep link reports healthy to an uptime monitor and gets indexed
    # as a soft-404. Matching only the real shapes means an over-deep path has
    # no route and gets a real 404.
    #
    # There was a `/v/:slug/wiki/*path` entry here for the wikilink resolver
    # route. That route is gone -- an unresolved wikilink now creates the note
    # on click instead of rendering a "doesn't exist yet" interstitial -- and
    # `spa-routes.json` lists both wiki shapes under `mustNotResolve` so it
    # cannot come back by accident.
    get "/v", SpaController, :index
    get "/v/:slug", SpaController, :index
    get "/v/:slug/:id", SpaController, :index
  end
end
