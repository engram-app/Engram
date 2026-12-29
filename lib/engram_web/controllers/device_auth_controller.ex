defmodule EngramWeb.DeviceAuthController do
  use EngramWeb, :controller

  alias Engram.Auth.DeviceFlow
  alias Engram.Vaults

  require Logger

  # First, so a refused guess costs nothing further and every attempt counts.
  plug EngramWeb.Plugs.UserCodeRateLimit when action in [:authorize]

  # Fail the link at the moment the user clicks "connect", not later with a
  # silent socket refusal. This route sits on the user-scoped pipeline (it must
  # stay reachable for vault creation), so it does not inherit
  # `RequireOnboarding` from the vault-scoped pipeline — declare it here. The
  # socket-side gate in `SyncChannel`/`CrdtChannel` is the authority; this is
  # the readable error.
  # `skip_vault: true`: this endpoint CREATES the first vault (`vault_id: "new"`),
  # so gating it on "you already have one" makes it permanently unreachable for
  # the exact user who needs it. `Vaults.delete_vault/2` evicts the gate cache
  # on last-vault deletion precisely because zero-vault users are a real state.
  # Every other requirement (terms, subscription, profile) still applies, and
  # the sync channels enforce the vault rule too — nothing reaches data through
  # this relaxation.
  plug EngramWeb.Plugs.RequireOnboarding, [skip_vault: true] when action in [:authorize]

  # Gate new plugin connections at the per-tier obsidian cap. Only on
  # :authorize — start/token/refresh do not mint new connection families.
  plug EngramWeb.Plugs.EnforceDeviceCap when action in [:authorize]

  @verification_path "/link"

  def start(conn, params) do
    client_id = Map.get(params, "client_id", "unknown")
    vault_name = params |> Map.get("vault_name") |> normalize_vault_name()

    # The requester's IP (an IPv6 caller's /64, as RemoteIp keys it) lets /link
    # tell the approving user whether this link was started from their own
    # network (RFC 8628 §5.4 remote phishing).
    case DeviceFlow.start_device_flow(
           client_id,
           vault_name,
           Map.get(params, "device_name"),
           EngramWeb.RemoteIp.rate_limit_key(conn)
         ) do
      {:ok, auth} ->
        base_url = EngramWeb.Endpoint.url()

        json(conn, %{
          device_code: auth.device_code,
          user_code: auth.user_code,
          verification_url: base_url <> @verification_path,
          expires_in: 300,
          interval: 5
        })

      {:error, _changeset} ->
        conn |> put_status(422) |> json(%{error: "failed to start device flow"})
    end
  end

  # An invalid label is refused up front: on the "new" path a late failure
  # would leave the freshly created vault behind with nothing linked to it.
  def authorize(conn, %{"label" => label} = params) do
    case Engram.OAuth.resolve_label(label) do
      {:ok, _} -> authorize_vault(conn, params)
      :error -> conn |> put_status(422) |> json(%{error: "invalid_label"})
    end
  end

  def authorize(conn, params), do: authorize_vault(conn, params)

  defp authorize_vault(
         conn,
         %{"user_code" => user_code, "vault_id" => "new", "vault_name" => vault_name} = params
       ) do
    user = conn.assigns.current_user

    # `user_code` identifies THIS link attempt, so it doubles as the
    # idempotency key for the vault it creates: a double-tapped Authorize
    # resolves to the vault the first tap made instead of minting a second.
    case Vaults.register_vault(user, vault_name, "device-link:" <> user_code) do
      {:ok, vault, status} ->
        # No welcome note here (`Engram.Vaults.WelcomeNote`): the vault on disk
        # is about to be uploaded into this one. Only on :created, as a
        # re-tapped Authorize resolves to the existing vault.
        if status == :created, do: Vaults.track_created(user, vault, "obsidian_sync")

        do_authorize(conn, user_code, user, vault.id, params["label"])

      {:error, {:vault_limit_reached, limit, current}} ->
        # Free-tier launch §4.5 — standardized 402 shape via LimitResponse.
        EngramWeb.LimitResponse.halt(
          conn,
          "vaults_cap_exceeded",
          :vaults_cap,
          limit,
          current
        )

      {:error, reason} = error ->
        # The first vault creates the user's DEK. The code stays valid, so a
        # transient failure is the shared retryable 503.
        if Engram.Crypto.transient_dek_error?(reason),
          do: EngramWeb.FallbackController.call(conn, error),
          else: conn |> put_status(422) |> json(%{error: "failed to create vault"})
    end
  end

  defp authorize_vault(conn, %{"user_code" => user_code, "vault_id" => vault_id} = params) do
    user = conn.assigns.current_user

    case Ecto.UUID.cast(vault_id) do
      {:ok, uuid} ->
        do_authorize(conn, user_code, user, uuid, params["label"])

      :error ->
        conn |> put_status(400) |> json(%{error: "invalid_vault_id"})
    end
  end

  # Anything that is neither "link into a vault" nor "create a vault" (a missing
  # user_code or vault_id): the action used to have no clause for it, which
  # Phoenix turned into a 400.
  defp authorize_vault(conn, _params) do
    conn |> put_status(400) |> json(%{error: "invalid_request"})
  end

  defp do_authorize(conn, user_code, user, vault_id, label) do
    case DeviceFlow.authorize_device(user_code, user, vault_id, label) do
      {:ok, auth} ->
        # Wake the waiting plugin now instead of letting it find out on a poll
        # tick. This is a notification only — the plugin still exchanges the
        # code through the single-use REST endpoint. See EngramWeb.DeviceChannel.
        :ok = DeviceFlow.notify_authorized(auth.device_code)
        json(conn, %{ok: true, vault_id: auth.vault_id})

      {:error, :not_found_or_expired} ->
        conn |> put_status(404) |> json(%{error: "code not found or expired"})

      {:error, :vault_not_found} ->
        conn |> put_status(403) |> json(%{error: "vault not found or not owned by user"})

      {:error, :invalid_label} ->
        conn |> put_status(422) |> json(%{error: "invalid_label"})
    end
  end

  # Analytics only: the tokens are already minted, so a DB blip here must not
  # turn a successful link into a 500.
  defp device_number(user_id) do
    Engram.Connections.device_active_count(user_id)
  rescue
    e ->
      Logger.warning("device_number_failed #{Exception.message(e)}")
      nil
  end

  def token(conn, %{"device_code" => device_code} = params) do
    case DeviceFlow.exchange_device_code(device_code) do
      {:ok, result} ->
        # Activation milestone: the plugin actually holds credentials now.
        Engram.Analytics.track(result.user, "plugin_linked", %{})

        # Connection churn, paired with device_disconnected. `platform` is an
        # enum a newer plugin sends; anything else is dropped. `device_number`
        # is the live device-family count including this one (a re-link mints
        # a new family and the old one lives until revoked or expired, the same
        # way the connection cap counts them), so 2+ marks a multi-device user.
        Engram.Analytics.track(result.user, "device_connected", %{
          platform: if(params["platform"] in ~w(desktop mobile), do: params["platform"]),
          device_number: device_number(result.user.id)
        })

        json(conn, %{
          access_token: result.access_token,
          refresh_token: result.refresh_token,
          vault_id: result.vault_id,
          user_email: result.user_email,
          expires_in: result.expires_in
        })

      {:error, :authorization_pending} ->
        # RFC 8628 §3.5: `authorization_pending` is a 400 carrying the error in
        # the body. The old 428 ("Precondition Required") was never part of the
        # device flow. Clients keyed on 428 are unaffected in practice: both the
        # plugin poll loop and the e2e helpers fall through to "keep polling"
        # on an unrecognised status, and both now accept 400 explicitly.
        #
        # :expected_client_status marks this as a NORMAL protocol step so
        # RequestLogger logs it at :info. This is the happy path — the code is
        # alive and the human just has not clicked approve yet — and at a 5s
        # poll over a 300s TTL one successful login would otherwise emit ~60
        # WARN lines (prod 2026-08-13: ~82% of the warn stream).
        conn
        |> assign(:expected_client_status, true)
        |> put_status(400)
        |> json(%{error: "authorization_pending"})

      {:error, :expired_or_invalid} ->
        conn |> put_status(410) |> json(%{error: "expired_or_invalid"})
    end
  end

  defp normalize_vault_name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> Engram.Text.truncate(trimmed, 100)
    end
  end

  defp normalize_vault_name(_), do: nil

  # `next_refresh_token` (optional) is the token the client wants next, saved
  # on its side before it asks, so a lost reply can be asked for again (#3236).
  def refresh(conn, %{"refresh_token" => refresh_token} = params) do
    case DeviceFlow.refresh_access_token(refresh_token, params["next_refresh_token"]) do
      {:ok, result} ->
        json(conn, %{
          access_token: result.access_token,
          refresh_token: result.refresh_token,
          expires_in: result.expires_in
        })

      {:error, :invalid_refresh_token} ->
        conn |> put_status(401) |> json(%{error: "invalid or expired refresh token"})
    end
  end
end
