defmodule Engram.Connections.LogoAllowlist do
  @moduledoc """
  Identity metadata for OAuth clients, and the one rule for verifying them.

  ## Two independent questions

  **Who is this?** Four sources, in precedence order: the CIMD `client_id` host,
  the `redirect_uri` host, the RFC 7591 `software_id` (which now names only our
  own plugin), and the normalized `client_name`.

  **Can we prove it?** Two sources, and both are the same proof in different
  clothes — "this party controls a host the vendor owns":

    * A vendor-owned HTTPS **redirect** host. A forger can claim
      `redirect_uri=https://claude.ai/...`, but the auth code is then delivered
      to Anthropic, not to them.
    * A **CIMD** `client_id` URL. We fetched a metadata document from that exact
      host and it declared the same `client_id`; nobody but Anthropic can serve a
      document at `claude.ai`.

  CIMD is the one that reaches local-first clients. Claude Code, Cline, Cursor
  and OpenCode all redirect to loopback, so the redirect can never prove anything
  about them — see `Engram.OAuth.Cimd`.

  `software_id` and `client_name` both arrive inside the DCR request body, so
  they are things the client *says about itself*. Neither may grant
  `verified: true`; they supply identity only. (Tightened 2026-07-30:
  `software_id` previously granted the badge outright.)

  As of 2026-07-31 a self-asserted `software_id` buys **no vendor identity at
  all**. The four guessed entries that previously handed out Claude's, Cursor's,
  ChatGPT's and VS Code's logos were deleted, leaving only our own
  `engram-vault-sync` plugin. A rogue client registering
  `software_id: "anthropic-claude-desktop"` now resolves to the unverified
  placeholder and renders with the "Unverified client" chip, rather than
  appearing in the victim's connections list wearing Anthropic's logo.

  This closed the last gap where a claim, not a proof, drove what the user sees.
  The security boundary is still `verified`; this removed the cosmetic
  trustworthiness that made a rogue grant look not worth revoking.

  Loopback and custom schemes (Cursor desktop registers
  `cursor://anysphere.cursor-mcp/…`) never match the host map, so
  local-first clients are unverifiable by construction, not misconfigured.

  ## One redirect, not a list

  `resolve/4` takes the **single** redirect a grant actually used, never the
  client's registered `redirect_uris`. The signature is the fix for #1204.

  DCR is public, so a client may register several redirects and choose per
  authorization. Resolving over the list meant *any* entry could carry the
  badge, so an attacker registered

      ["http://localhost:9999/steal", "https://claude.ai/api/mcp/auth_callback"]

  authorized with the loopback, took delivery of the code on their own machine,
  and still appeared in the victim's connections list as Claude, verified,
  wearing Anthropic's logo. The proof the badge asserts — "the code went to a
  host the vendor owns" — was never actually made; only a claim that it could
  have been.

  The used redirect is validated against the registered list at `/authorize`
  and stored on `oauth_authorization_codes.redirect_uri`; it is now copied onto
  `oauth_refresh_tokens.redirect_uri` at exchange and carried across rotation.
  `nil` (grants predating that column, and every non-OAuth caller) resolves
  unverified. Passing a list here is a type error, which is the point: the
  any-match shape cannot be written again.
  """

  @empty %{verified: false, logo: nil, display_name: nil, slug: nil}

  # Keyed on RFC 7591 software_id. Entries here must be OBSERVED on a real
  # registration, never guessed: this map is the one place a self-asserted
  # string still buys a vendor's logo, so every speculative key is a free
  # impersonation for anyone who reads the source.
  #
  # `engram-vault-sync` is our own plugin, and it needs the entry: it redirects
  # to a custom scheme, so the host map can never attribute it, and its
  # `client_name` does not derive to a catalog slug.
  #
  # Four guessed entries (`anthropic-claude-desktop`, `cursor.sh`,
  # `openai-chatgpt`, `vscode-engram`) were deleted 2026-07-31. None was ever
  # observed in prod; all nine real connectors are attributed by redirect host
  # or `client_name`, and Cursor in fact registers `cursor://` with no
  # software_id at all.
  @software_id %{
    "engram-vault-sync" => %{
      logo: "/assets/clients/engram-vault-sync.svg",
      display_name: "Obsidian Vault Sync",
      slug: nil
    }
  }

  # Keyed on redirect_uri host. Vendor-owned HTTPS hosts only. Every entry here
  # was observed on a real grant — the first five in prod on 2026-07-30, Devin
  # and LobeHub on staging on 2026-08-01. Staging counts because what the rule
  # is actually guarding is "a real client really redirected here", not which
  # environment answered; a guessed host is the thing that must never land. Do
  # not add speculative hosts; an entry that never fires is dead config that
  # reads as coverage.
  # `logo: nil` where we have no asset yet; the UI falls back to a plug icon.
  @redirect_host %{
    "claude.ai" => %{
      logo: "/assets/clients/claude.svg",
      display_name: "Claude",
      slug: "claude"
    },
    "chatgpt.com" => %{
      logo: "/assets/clients/chatgpt.svg",
      display_name: "ChatGPT",
      slug: "chatgpt"
    },
    "grok.com" => %{logo: nil, display_name: "Grok", slug: "grok"},
    "callback.mistral.ai" => %{logo: nil, display_name: "Mistral", slug: "mistral"},
    # Antigravity registers as "antigravity-client", which does NOT derive to the
    # `antigravity` slug; the host is what carries it. Shared by Antigravity 2.0,
    # the IDE, and the CLI (one documented callback for all three).
    "antigravity.google" => %{logo: nil, display_name: "Antigravity", slug: "antigravity"},
    # Devin's CLOUD agent. `slug` is not only the onboarding-checklist key — the
    # connections page resolves a brand mark by slug FIRST (`ToolMark`), then the
    # backend `logo`, then a generic icon. So `slug: nil` here meant no icon at
    # all, unlike every other `logo: nil` entry above, which all pair with a slug
    # that exists in the frontend BRANDS map.
    #
    # `devin` IS in `Engram.Onboarding.valid_tools/0` (onboarding.ex:41), so it
    # is a selectable FTUX answer as well as a connection slug. This comment
    # previously asserted the opposite; acting on that and removing the slug
    # would 422 every Devin pre-answer at `set_profile/2`, and the consent
    # page's pre-answer swallows its own errors, so the only symptom would be
    # one vendor's users seeing a tools step they should not.
    #
    # A slug only *creates* a checklist row when the user picked that tool in
    # the questionnaire; connection slugs merely mark existing rows complete.
    #
    # Vendor note: Cognition, which makes Devin, acquired Windsurf in 2025 and
    # renamed that IDE "Devin Desktop" on 2026-06-02. Same vendor as the
    # `windsurf` slug, but a different client — the IDE redirects to loopback,
    # this is the server-side agent.
    "api.devin.ai" => %{logo: nil, display_name: "Devin", slug: "devin"},
    # LobeHub is the cloud host; LobeChat is the product and the catalog slug, so
    # the row already exists in onboarding and this host ticks it. The observed
    # `client_name` is "LobeHub", which is why the host map has to carry the
    # mapping — the name does not derive to `lobechat`.
    "app.lobehub.com" => %{logo: nil, display_name: "LobeChat", slug: "lobechat"},
    # Meta Muse, observed in prod 2026-10-14 (DCR client_name "Muse", redirect
    # origin https://agent.meta.ai). Brand mark comes from the frontend by slug.
    "agent.meta.ai" => %{logo: nil, display_name: "Meta Muse", slug: "muse"}
  }

  # Slugs a client may self-report via `client_name`. `web_only` / `other_mcp`
  # are questionnaire answers, not products. No client may claim them. `muse` is
  # a hosted-only product with one vendor redirect, so a name claiming it gets
  # nothing: only the `agent.meta.ai` host attributes Muse.
  @derivable_slugs Engram.Onboarding.valid_tools() -- ~w(web_only other_mcp muse)

  # Normalized names that don't match their catalog slug. Keys are the exact
  # string `normalize_name/1` produces, so a `mcp_dcr_unattributed_client` Loki
  # line can be pasted straight in as a key.
  #
  # `visual_studio_code` is INFERRED, not observed: VS Code drives MCP OAuth
  # itself and registers under the product name, so a Copilot user's grant
  # arrives as "Visual Studio Code". The tripwire will confirm or refute it.
  @name_aliases %{"visual_studio_code" => "github_copilot"}

  @type entry :: %{
          verified: boolean(),
          logo: String.t() | nil,
          display_name: String.t() | nil,
          slug: String.t() | nil
        }

  @doc """
  Resolve a client's identity, and separately decide whether it is verified.

  **Identity** (logo / display_name / slug) comes from the first source that
  matches, **proven before claimed**: the CIMD `client_id` host, then the
  redirect host, then `software_id`, then the normalized `client_name`.

  The two host sources lead because they are the only ones that are not
  self-asserted. A client claiming `software_id: "engram-vault-sync"` while
  redirecting to `claude.ai` must not be listed as our plugin: the grant is
  delivered to Anthropic, so Anthropic is who the user is actually connected to.

  **`verified`** is decided by two sources, and by nothing else:

    * the redirect landing on a vendor-owned HTTPS host, or
    * a CIMD `client_id` whose metadata document we fetched from that host.

  Both are the same argument — "this party controls a host the vendor owns" —
  and CIMD is the one that reaches loopback clients, which no redirect can
  prove. Note that CIMD grants the badge **without** the host having to appear
  in `@redirect_host`: fetching the document already established who serves it.

  Identity and verification are deliberately computed independently, because
  `software_id` and `client_name` both arrive in the DCR body and are equally
  self-asserted, so neither may ever grant the badge.

  `redirect_uri` is the ONE redirect the grant used, not the registered list —
  see "One redirect, not a list" above for why that distinction is the whole
  security property.
  """
  @spec resolve(String.t() | nil, String.t() | nil, String.t() | nil, String.t() | nil) ::
          entry()
  def resolve(software_id, redirect_uri, client_name \\ nil, cimd_url \\ nil) do
    by_cimd = lookup_by_cimd(cimd_url)
    by_host = lookup_by_host(redirect_uri)
    by_id = lookup(software_id)

    identity =
      cond do
        by_cimd != @empty -> fill_slug(by_cimd, client_name)
        by_host != @empty -> by_host
        by_id != @empty -> by_id
        true -> lookup_by_name(client_name)
      end

    %{identity | verified: by_cimd != @empty or by_host != @empty}
  end

  @doc """
  What a user sees an app connection called, in every list. Their own label
  wins: `identity.display_name` (`resolve/4`) is the client's name, identical
  across two grants of one client, which a label exists to tell apart.
  """
  def app_name(label, identity, client_name),
    do: label || identity.display_name || client_name

  @doc """
  The same for a device. The Obsidian plugin is the only device-flow client
  today, so an unlabelled one goes by the plugin's name.
  """
  def device_name(label), do: label || lookup("engram-vault-sync").display_name

  # A CIMD vendor we have no `@redirect_host` entry for still deserves its
  # checklist row, and the name-derived slug is exactly the mechanism loopback
  # clients already use. Safe for the same reason it is safe there: a slug ticks a
  # row in the user's own checklist and grants neither logo nor badge. A CIMD
  # client has *more* standing than a loopback one, not less.
  defp fill_slug(%{slug: nil} = identity, client_name),
    do: %{identity | slug: lookup_by_name(client_name).slug}

  defp fill_slug(identity, _client_name), do: identity

  # A CIMD `client_id` is an HTTPS URL whose document we fetched from that exact
  # host, and the document's own `client_id` had to equal the URL. So the host
  # owner authored this client, by the same argument that makes a vendor redirect
  # host un-spoofable — and unlike the redirect, it works for loopback clients,
  # which is the entire reason CIMD is worth implementing.
  #
  # Verification therefore does NOT depend on recognising the host: fetching the
  # document already proved who serves it. `@redirect_host` is consulted only to
  # dress the row (logo, product name, catalog slug) for vendors we know.
  defp lookup_by_cimd(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil}}
      when is_binary(host) and host != "" ->
        @empty
        |> Map.merge(Map.get(@redirect_host, String.downcase(host), %{}))
        |> Map.put(:verified, true)
        |> put_host_display_name(host)

      _ ->
        @empty
    end
  end

  defp lookup_by_cimd(_), do: @empty

  # An unrecognised CIMD vendor shows its host as the display name. The host is
  # proven (that is what fetching the document established), so this is honest,
  # and it beats a blank name on a row the UI is about to call verified.
  defp put_host_display_name(%{display_name: nil} = identity, host),
    do: %{identity | display_name: host}

  defp put_host_display_name(identity, _host), do: identity

  # Slug-only attribution from the self-asserted `client_name`. UNVERIFIED BY
  # CONSTRUCTION: this path may set `slug` and nothing else.
  #
  # Why it exists: local-first clients (Claude Code, Cursor, Cline, …) redirect
  # to loopback, which is un-verifiable on purpose (see lookup_by_host/1). Until
  # this fallback they all resolved to `slug: nil`, so their onboarding
  # checklist row could never tick. A structural dead end for the whole class,
  # not a bug in any one connector.
  #
  # Rather than hand-feed a vendor map, we normalize the name back into slug
  # shape and accept it if the catalog already knows that slug. The catalog
  # slugs were coined from the product names, so this round-trips for
  # connectors we have never seen ("GitHub Copilot" -> github_copilot).
  #
  # The trailing-parenthetical strip is load-bearing: Claude Code registers as
  # "Claude Code (<mcp-server-name>)", where the suffix is whatever the user
  # named the server, so an exact match would miss every real installation.
  #
  # Spoofing this is not a security boundary; the worst outcome is a user
  # ticking a row in their own checklist. `verified` and `logo` stay gated on
  # software_id / vendor host, which is where the real spoofing risk lives.
  defp lookup_by_name(name) when is_binary(name) do
    case name |> normalize_name() |> then(&Map.get(@name_aliases, &1, &1)) do
      slug when slug in @derivable_slugs -> %{@empty | slug: slug}
      _ -> @empty
    end
  end

  defp lookup_by_name(_), do: @empty

  @doc """
  Folds a self-asserted `client_name` into slug shape: drops the trailing
  parenthetical, lowercases, and collapses punctuation to underscores.

  Public because the DCR tripwire logs this form: it is both the key you'd add
  to `@name_aliases` and, by dropping the parenthetical, free of the user-chosen
  server name that would otherwise land in Loki.
  """
  @spec normalize_name(String.t() | nil) :: String.t()
  def normalize_name(name) when is_binary(name) do
    name
    |> String.replace(~r/\s*\([^)]*\)\s*$/u, "")
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "_")
    |> String.trim("_")
  end

  def normalize_name(_), do: ""

  @doc """
  Identity for a known `software_id`: logo, display_name, slug.

  Never sets `verified`: `software_id` is an RFC 7591 field the client sends
  about itself, so anyone can register claiming to be anyone. Only `resolve/3`
  decides verification, from the host.

  The map is deliberately down to our own plugin, so an unrecognized claim
  returns the placeholder rather than a vendor's logo. Adding a key here on a
  guess re-opens that impersonation; add one only for an id observed on a real
  registration.
  """
  @spec lookup(String.t() | nil) :: entry()
  def lookup(software_id) when is_binary(software_id) do
    case Map.get(@software_id, software_id) do
      nil -> @empty
      entry -> Map.merge(@empty, entry)
    end
  end

  def lookup(_), do: @empty

  # Only a vendor-owned HTTPS host with no userinfo grants verification. A
  # custom-scheme redirect (`com.evil.app://claude.ai/cb`) or `http://` host
  # parses to host "claude.ai" but delivers the auth code to an attacker-
  # controlled handler, so the un-spoofability argument does not hold, reject
  # both. Hosts are case-insensitive (RFC 3986 §3.2.2).
  #
  # ONE URI, never a list. See the "One redirect" section of the moduledoc:
  # scanning a registered list for any vendor host is what #1204 was.
  defp lookup_by_host(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{scheme: "https", host: host, userinfo: nil} when is_binary(host) ->
        case Map.get(@redirect_host, String.downcase(host)) do
          nil -> @empty
          entry -> Map.merge(@empty, Map.put(entry, :verified, true))
        end

      _ ->
        @empty
    end
  end

  defp lookup_by_host(_), do: @empty
end
