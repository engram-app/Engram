defmodule EngramWeb.CSP do
  @moduledoc """
  Content-Security-Policy header builder, computed from runtime config.

  Each external integration (Clerk auth, Paddle billing, Cloudflare
  Turnstile) contributes its own host allowlist via a private builder
  function. The aggregator dedups + flattens into the final header
  string. Adding a new integration = adding one builder function and
  one entry in `extra_directives/0`. No CSP edit required when a
  Clerk custom-domain operator deploys to a new tenant zone — the
  host is derived from `:engram, :clerk_issuer` at request time.

  ## Why runtime, not compile-time

  The legacy implementation stored the full CSP string in a module
  attribute (`@csp_policy`) so it was baked into the BEAM at compile
  time. That made custom-domain Clerk impossible: the issuer host
  isn't known until `runtime.exs` reads `CLERK_ISSUER` at boot, after
  modules are already compiled. Pulling the lookup into `header/0`
  costs ~µs per request — Phoenix's existing header pipeline does
  similar map merges on every response.

  ## Test contract

  - `EngramWeb.CSPTest` asserts the function-of-env-var behaviour:
    given `:clerk_issuer`, the rendered header contains the host in
    `script-src` / `connect-src` / `frame-src`. The test does not
    pin the literal CSP string — that would fossilize the policy.
  """

  @static %{
    "default-src" => ["'self'"],
    "script-src" => ["'self'", "'unsafe-inline'"],
    "style-src" => ["'self'", "'unsafe-inline'"],
    "img-src" => ["'self'", "data:", "blob:", "https:"],
    "font-src" => ["'self'", "data:"],
    "connect-src" => ["'self'"],
    "frame-src" => [],
    "worker-src" => ["'self'", "blob:"],
    "form-action" => ["'self'"],
    "base-uri" => ["'self'"],
    "frame-ancestors" => ["'none'"]
  }

  @directive_order [
    "default-src",
    "script-src",
    "style-src",
    "img-src",
    "font-src",
    "connect-src",
    "frame-src",
    "worker-src",
    "form-action",
    "base-uri",
    "frame-ancestors"
  ]

  @doc """
  Render the full Content-Security-Policy header value.

  Returns a single-line string suitable for `put_resp_header/3`.
  Empty directives (e.g. `frame-src` with no integrations contributing)
  are dropped from the output entirely.
  """
  @spec header() :: String.t()
  def header do
    extra_directives()
    |> Enum.reduce(@static, &merge_directives/2)
    |> render()
  end

  # ── Aggregation ────────────────────────────────────────────────────

  defp extra_directives do
    [
      clerk_directives(),
      paddle_directives(),
      turnstile_directives(),
      cloudflare_insights_directives(),
      sentry_directives(),
      posthog_directives()
    ]
  end

  defp merge_directives(addition, acc) do
    Map.merge(acc, addition, fn _directive, base, more ->
      Enum.uniq(base ++ more)
    end)
  end

  defp render(directives) do
    @directive_order
    |> Enum.map_join("; ", fn name ->
      sources = Map.get(directives, name, [])

      case sources do
        [] -> ""
        list -> name <> " " <> Enum.join(list, " ")
      end
    end)
    |> String.replace(~r/; +;/, ";")
    |> String.replace(~r/;\s*$/, "")
    |> String.replace(~r/^;\s*/, "")
    |> String.replace(~r/(?:^|; )(; )+/, "; ")
  end

  # ── Integrations ───────────────────────────────────────────────────

  # Clerk auth (Frontend API).
  #
  # Static hosts cover Clerk's dev instances (`*.clerk.accounts.dev`)
  # and the legacy multi-tenant Clerk frontend (`*.clerk.com`). The
  # `custom` entry derives the host from `:engram, :clerk_issuer`
  # which `runtime.exs:223` populates from `CLERK_ISSUER` — supports
  # Clerk's "custom domain" feature where each tenant gets a
  # `clerk.<their-zone>` Frontend API host (e.g. `clerk.engram.page`
  # for prod). Without this derivation the prod SPA cannot load
  # `clerk.browser.js` and Clerk auth silently fails.
  defp clerk_directives do
    static = ["https://*.clerk.accounts.dev", "https://*.clerk.com"]
    custom = clerk_custom_domain_host()
    hosts = static ++ custom

    %{
      "script-src" => hosts,
      "connect-src" => hosts,
      "frame-src" => hosts
    }
  end

  defp clerk_custom_domain_host do
    case Application.get_env(:engram, :clerk_issuer) do
      nil ->
        []

      "" ->
        []

      url when is_binary(url) ->
        url
        |> String.trim()
        |> String.trim_trailing("/")
        |> URI.parse()
        |> case do
          %URI{host: host, scheme: scheme}
          when is_binary(host) and host != "" and scheme in ["http", "https"] ->
            ["https://#{host}"]

          _ ->
            []
        end
    end
  end

  # Paddle billing (Checkout overlay + Frontend SDK).
  # Both sandbox and live Paddle environments serve from `*.paddle.com`.
  # PADDLE_ENV (read in runtime.exs:341) selects which Paddle backend
  # API the server calls; the browser-facing CDN hosts are stable.
  #
  # `style-src` is required because Paddle Checkout injects a `<link>`
  # to `sandbox-cdn.paddle.com/paddle/v2/assets/css/paddle.css` (the
  # live CDN equivalent in production). Without it the overlay renders
  # unstyled and the browser console shows a `style-src` CSP violation
  # — the exact failure mode that surfaced on staging 2026-06-06.
  defp paddle_directives do
    hosts = ["https://*.paddle.com"]

    # Paddle Retain (in-app payment recovery, ProfitWell) loads its script and
    # talks to these hosts once Paddle.js is initialised with a customer id.
    # Same list the marketing site's CSP uses (engram-marketing#290);
    # `retain-widgets.paddle.com` is already covered by `*.paddle.com`.
    retain_connect = [
      "https://www2.profitwell.com",
      "https://retain-api.profitwell.com",
      "https://api.profitwell-events.com"
    ]

    %{
      "script-src" => hosts ++ ["https://public.profitwell.com"],
      "style-src" => hosts,
      "connect-src" => hosts ++ retain_connect,
      "frame-src" => hosts ++ ["https://www2.profitwell.com", "https://retain-api.profitwell.com"]
    }
  end

  # Cloudflare Turnstile (Clerk's integrated bot protection).
  # When Clerk is configured to require Turnstile on sign-up/sign-in,
  # the widget loads its frame + script from challenges.cloudflare.com.
  # No `connect-src` entry — the widget reports verification status
  # through Clerk's Frontend API, not directly to Cloudflare.
  defp turnstile_directives do
    hosts = ["https://challenges.cloudflare.com"]

    %{
      "script-src" => hosts,
      "frame-src" => hosts
    }
  end

  # Cloudflare Web Analytics (cookieless, edge-injected).
  #
  # When the Cloudflare dashboard's Web Analytics toggle is on, the
  # orange-cloud edge proxy injects a `<script src="https://static.
  # cloudflareinsights.com/beacon.min.js/...">` tag into HTML responses
  # — without ever touching the backend. The beacon then POSTs page-view
  # events back to the same host, so CSP needs both `script-src` (load)
  # and `connect-src` (telemetry POST).
  #
  # This is unconditionally on because (a) the source-of-truth is a CF
  # dashboard toggle, not a backend env var, and (b) workspace memory
  # [[project_observability_stack_plan]] and the cookie-audit decision
  # [[cookie-audit-2026-05-24]] both rely on cookieless CF Insights
  # working in prod as the foundation of the no-banner launch posture.
  # Self-host operators who don't front their app with Cloudflare see
  # no traffic to this host; the extra CSP entry is harmless dead air.
  defp cloudflare_insights_directives do
    hosts = ["https://static.cloudflareinsights.com"]

    %{
      "script-src" => hosts,
      "connect-src" => hosts
    }
  end

  # Sentry error reporting (browser SDK).
  #
  # The SDK itself ships bundled in the SPA (no extra script-src host),
  # but every captured event POSTs to the project's ingest host. Sentry
  # uses regional shards — the actual ingest hostname is
  # `<orgId>.ingest.<region>.sentry.io` (e.g.
  # `o4511498169942016.ingest.us.sentry.io`), four labels after the org
  # prefix. CSP wildcards match exactly ONE label, so the single
  # `*.ingest.sentry.io` did NOT cover regional shards even though
  # Sentry's docs imply it does. Listing both `*.ingest.<region>.
  # sentry.io` and the bare `*.ingest.sentry.io` covers projects on the
  # legacy non-sharded ingest plus US/EU regions.
  #
  # Without these entries the browser blocks the POST and exceptions
  # never reach Sentry — a silent-success failure mode where the SDK
  # reports "queued" but the event evaporates at the CSP gate. This
  # exact failure surfaced on staging 2026-06-06: DSN was correct,
  # ingest was on us-region, CSP only listed the unsharded wildcard.
  #
  # Unconditionally on because the frontend bundle is the same for
  # SaaS + self-host; the actual `Sentry.init` call is gated on
  # `VITE_SENTRY_DSN`, and self-host builds without the DSN never
  # produce any traffic to this host.
  defp sentry_directives do
    hosts = [
      "https://*.ingest.sentry.io",
      "https://*.ingest.us.sentry.io",
      "https://*.ingest.de.sentry.io"
    ]

    %{
      "connect-src" => hosts
    }
  end

  # PostHog product analytics (browser SDK).
  #
  # SDK is bundled (no script-src host). As of the first-party proxy
  # (VITE_POSTHOG_HOST=/ph in .env.production, forwarded to PostHog by
  # `frontend/worker/index.ts`'s proxyToPostHog), the browser POSTs
  # same-origin and is already covered by `connect-src 'self'` — these
  # wildcard regional hosts are not needed for that path today. Kept as a
  # fallback `connect-src` entry (harmless: an unused allowance, not a
  # missing one) for any deploy where VITE_POSTHOG_HOST reverts to a direct
  # PostHog host.
  #
  # Same silent-failure trap as Sentry: without this `connect-src`
  # entry, `posthog.capture(...)` looks like it succeeded — the SDK
  # queues the event and the network POST returns blocked, swallowed
  # by the fetch promise. No backend funnel data, no clue why.
  defp posthog_directives do
    hosts = ["https://*.i.posthog.com", "https://*.posthog.com"]

    %{
      "connect-src" => hosts
    }
  end
end
