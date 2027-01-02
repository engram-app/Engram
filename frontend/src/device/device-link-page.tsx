import { useQueryClient } from "@tanstack/react-query";
import { useCallback, useEffect, useRef, useState } from "react";
import { Link, useLocation, useNavigate } from "react-router";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import {
	useVaultSearch,
	VaultOption,
	VaultRows,
	VaultSearchField,
	VaultSearchToggle,
} from "@/components/vault-list";
import { useAutofocus } from "@/hooks/use-autofocus";
import { useStableT, useT } from "@/i18n/locale-provider";
import { msg } from "@/i18n/msg";
import { Trans } from "@/i18n/trans";
import type { Tn, Translate } from "@/i18n/translate";
import type { MsgKey } from "@/i18n/ui-text";
import { serverErrorMessage } from "@/lib/server-error";
import { destructiveAlert, heading, selectableRow } from "@/lib/ui-classes";
import { cn } from "@/lib/utils";
import { errorCodeOf } from "../analytics/error-code";
import { track } from "../analytics/track";
import { setActiveVaultId } from "../api/active-vault";
import { api, isNotFound } from "../api/client";
import {
	type Connection,
	useBillingStatus,
	useConnections,
	useMe,
	useOnboardingStatus,
	useSetOnboardingProfile,
} from "../api/queries";
import { takeCredential } from "../auth/credential-handoff";
import { useAuthAdapter } from "../auth/use-auth-adapter";
import { connectionId as obsidianConnectionId } from "../billing/existing-connections-panel";
import { copyFor } from "../billing/limit-copy";
import { useConnectionCap } from "../billing/use-connection-cap";
import AuthPanel from "../layout/auth-panel";
import AuthShell from "../layout/auth-shell";
import { clearPendingAuthorization, stashPendingDeviceLink } from "../oauth/pending-authorization";
import { SyncStatusPill } from "../onboarding/sync-status-pill";
import { useVaultReadyEvents } from "../onboarding/use-vault-ready-events";
import { ROUTES } from "../routes";
import { settingsHash, settingsTo } from "../settings/settings-hash";
import { guessDeviceLabel, parseUserAgentOs } from "./guess-device-label";
import { findMatchingVault } from "./match-vault";

interface Vault {
	id: string;
	name: string;
	note_count: number;
	attachment_count?: number;
	is_default?: boolean;
	/** Has a note other than the seeded welcome note, i.e. `vault_populated`
	 *  has already fired. Absent from backends that predate it. */
	populated?: boolean;
}

type Step = "enter-code" | "verifying" | "confirm-device" | "pick-vault" | "success";

// Who asked for this link, as /vaults?user_code= reports it. Shown on the
// confirm step so the user can tell their own device from someone else's.
interface LinkRequest {
	deviceName: string;
	// null: unknown (a code from before the backend recorded it).
	fromThisNetwork: boolean | null;
	code: string;
}

// The heading names the step you're on. It used to be a single ternary that
// only special-cased pick-vault, so the success screen kept announcing "Link
// Obsidian Vault" for a job that was already done.
const STEP_TITLES: Record<Step, MsgKey> = {
	"enter-code": msg("Link Obsidian Vault"),
	// Same job as enter-code, just without the form — keep the same title so
	// the heading doesn't change under the user when the verify resolves.
	verifying: msg("Link Obsidian Vault"),
	"confirm-device": msg("Did you start this link?"),
	"pick-vault": msg("Choose a vault to sync"),
	success: msg("Finish in Obsidian"),
};

// RFC 8628 verification_uri_complete: the plugin sends the user to
// /link?code=ENGR-7X4K, so read and normalize the code it already knows.
// Returns "" when absent, and only returns the dashed 9-char form when the
// query held a full 8-character code — a partial value stays unformatted so
// the auto-verify below won't fire on it.
function readCodeFromQuery(search: string): string {
	const raw = new URLSearchParams(search).get("code") ?? "";
	const clean = raw
		.toUpperCase()
		.replace(/[^A-Z2-9]/gu, "")
		.slice(0, 8);
	return clean.length === 8 ? `${clean.slice(0, 4)}-${clean.slice(4)}` : clean;
}

function DeviceLinkPage() {
	const { t, tn } = useT();
	// Stable: handleVerifyCode feeds the auto-verify effect, which must not re-run (a second
	// verify call) when the language changes.
	const { t: tLater } = useStableT();
	const { isSignedIn } = useAuthAdapter();
	const navigate = useNavigate();
	const location = useLocation();
	const qc = useQueryClient();
	// Captured once at mount. `userCode` drifts as the user types, but whether
	// the code ARRIVED from the plugin is fixed — and only that earns an
	// automatic verify (see the effect below).
	// Read from the ROUTER's location, not window.location: the scrub below
	// goes through the router, so reading the raw window would leave the two
	// disagreeing about whether the code is still in the URL.
	// URL first, then the sign-in handoff. A signed-out arrival from the plugin
	// is redirected before this page ever renders, and the redirect strips the
	// code out of the URL — so for the most common case (first link, never
	// signed in on this browser) the handoff IS the code.
	const [urlCode] = useState(
		() =>
			readCodeFromQuery(location.search) ||
			readCodeFromQuery(`?code=${takeCredential("code", ROUTES.DEVICE_LINK)}`),
	);
	// Did the plugin hand us the code, or did the user type it? Only the first
	// skips RFC 8628's manual-entry speed bump, so only it needs the caution.
	const arrivedWithCode = urlCode.length === 9;
	// Arriving with a code means the code step has nothing left to ask, but the
	// verify behind it is async (it waits on /billing/status, then /vaults) —
	// so starting on "enter-code" painted a form the user never has to touch
	// and yanked it away a moment later. Start on the spinner instead and fall
	// BACK to the form only if the code turns out to be bad.
	const [step, setStep] = useState<Step>(arrivedWithCode ? "verifying" : "enter-code");
	// The code field is the only thing to do on that step, and the user usually
	// arrives from the plugin specifically to type into it — land with focus
	// already there. Keyed on the step so falling back to it re-focuses.
	const codeRef = useAutofocus<HTMLInputElement>(step === "enter-code");
	const [userCode, setUserCode] = useState(urlCode);
	const [vaults, setVaults] = useState<Vault[]>([]);
	// `selection` is the radio-row value: 'custom' (create new, named by the
	// input, which starts out as the plugin-suggested name) or the existing
	// vault id as a string.
	const [selection, setSelection] = useState<string>("custom");
	const [suggestedName, setSuggestedName] = useState("");
	const [customName, setCustomName] = useState("");
	// Seeded with a guess from the plugin's User-Agent once the code verifies;
	// the user can edit or clear it, and a blank label is not sent.
	const [label, setLabel] = useState("");
	const [linkedVaultId, setLinkedVaultId] = useState<string | null>(null);
	const [linkRequest, setLinkRequest] = useState<LinkRequest | null>(null);
	// Whether the success step has a first-sync milestone to wait for. False when
	// linking into a vault that already has notes — see handleAuthorize.
	const [awaitFirstSync, setAwaitFirstSync] = useState(true);
	const [error, setError] = useState("");
	const [loading, setLoading] = useState(false);
	// Device-flow is "I'm moving in" not "I want a 4th tab" — when at cap, we
	// DON'T block the flow. We warn the user the existing device will stop
	// syncing, and on Authorize we disconnect it first and then link this one.
	const capCheck = useConnectionCap("obsidian");
	// Only need the existing-connection details when at cap (for the heads-up
	// banner + the implicit disconnect on Authorize).
	const connections = useConnections({ enabled: capCheck.atCap });
	const existingObsidian = (connections.data ?? []).find(
		(c): c is Connection => c.kind === "obsidian",
	);
	// Vault cap awareness for the picker — Free has vaults_cap=1, so once the
	// user has any vault, the "create new" options would 402 on submit. Disable
	// them proactively and force a link-into-existing choice.
	const { data: billing, isPending: billingPending } = useBillingStatus();
	const vaultsCap = billing?.caps.vaults ?? null;
	const atVaultCap = typeof vaultsCap === "number" && vaultsCap > 0 && vaults.length >= vaultsCap;

	// useCallback (not a plain function) so the auto-verify effect below can
	// depend on it without re-firing every render.
	const handleVerifyCode = useCallback(async () => {
		const formatted = userCode.toUpperCase().replace(/[^A-Z2-9]/gu, "");
		if (formatted.length !== 8) {
			setError(tLater(msg("Code must be 8 characters (e.g., ENGR-7X4K)")));
			// Unreachable from "verifying" today (readCodeFromQuery only seeds a
			// 9-char code, and the form can't be typed into behind the spinner),
			// but every exit from this function has to restore a step the user
			// can act on. Two of three doing it is how the third becomes a
			// spinner with an error banner and no form under it.
			setStep("enter-code");
			return;
		}

		setLoading(true);
		setError("");
		try {
			const formattedCode = `${formatted.slice(0, 4)}-${formatted.slice(4)}`;
			const data = await api.get<{
				vaults: Vault[];
				suggested_vault_name?: string | null;
				user_code_valid?: boolean;
				suggested_device_name?: string | null;
				requested_from_this_network?: boolean | null;
			}>(`/vaults?user_code=${encodeURIComponent(formattedCode)}`);
			// This endpoint answers 200 with the caller's vault list whether or not
			// the code is real — `user_code_valid` is the only validity signal, and
			// a null `suggested_vault_name` is NOT one (a valid code from a plugin
			// that sent no hint has both). Without this check every 8-character
			// string reached the vault picker and only failed at authorize.
			//
			// Compared against `false`, never falsy: a frontend deployed ahead of
			// the backend sees `undefined` here and must still let the link through.
			// Normalize the field before the validity branch: rejecting the code
			// used to leave "ZZZZZZZZ" sitting in an input that formats every
			// other value as "ZZZZ-ZZZZ".
			setUserCode(formattedCode);
			if (data.user_code_valid === false) {
				setError(
					tLater(msg("This code is invalid or has expired. Please try again from Obsidian.")),
				);
				setStep("enter-code");
				return;
			}
			setVaults(data.vaults ?? []);
			// The plugin's own name wins. Without one, guess from this browser,
			// which assumes it is on the device being linked; editable when not.
			const suggestedLabel =
				data.suggested_device_name?.trim() || (await guessDeviceLabel(tLater)) || "";
			// Verifying again (back, fix the code) must not wipe a name already typed.
			setLabel((typed) => typed || suggestedLabel);
			const suggested = data.suggested_vault_name?.trim() || "";
			setSuggestedName(suggested);
			// Default selection:
			// - existing vault with the same name → pre-select that vault (link, don't dup)
			// - otherwise → 'custom' (create new), seeded with the suggested name
			//   when there is one; with no hint the user types one
			const existing = findMatchingVault(data.vaults ?? [], suggested);
			// If the user is at the Free vault cap, default to the first existing
			// vault (create-new rows are about to be disabled below).
			const fallbackExisting =
				(data.vaults ?? []).length >= (vaultsCap ?? Number.POSITIVE_INFINITY)
					? (data.vaults?.[0] ?? null)
					: null;
			setSelection(existing ? existing.id : fallbackExisting ? fallbackExisting.id : "custom");
			setCustomName(existing ? "" : suggested);
			setLinkRequest({
				deviceName: data.suggested_device_name?.trim() ?? "",
				fromThisNetwork: data.requested_from_this_network ?? null,
				code: formattedCode,
			});
			// A code that arrived in a URL skipped the typing step, which is
			// the only proof the user is looking at the requesting device
			// (RFC 8628 §5.4). Never go from a prefilled URL straight to the
			// vault picker: stop on an explicit "did you start this?" first.
			setStep(arrivedWithCode ? "confirm-device" : "pick-vault");
		} catch (e: unknown) {
			setError(
				serverErrorMessage(e, tLater(msg("Failed to load vaults. Please try again.")), tLater),
			);
			setStep("enter-code");
		} finally {
			setLoading(false);
		}
	}, [userCode, vaultsCap, tLater, arrivedWithCode]);

	// The plugin already knows the code, so a complete link URL means the only
	// step left is choosing a vault — run the verify for them and land there.
	//
	// Deliberately does NOT authorize. Linking stays an explicit Sync click on a
	// screen that names the vault, which is the consent beat that makes carrying
	// the code in a URL safe (RFC 8628's device-code phishing concern is about
	// approving someone ELSE's code, and only a real consent screen defends it).
	//
	// Scrubs the code out of the address bar too: it's a single-use credential
	// and shouldn't sit in history or survive a copy-pasted URL.
	// A plugin-first signup lands here straight out of Clerk, with no terms, plan
	// or profile. This page sits outside OnboardingGate (router.tsx), so without
	// this the vault picker renders and every Sync 403s `onboarding_required`.
	// Same detour as /oauth/consent: park the code, run the wizard, come back.
	// `gate_ok`, not `next_step`, for the reason given in oauth-authorize-page.
	const onboardingQuery = useOnboardingStatus({ enabled: isSignedIn });
	const gateOk = onboardingQuery.data?.gate_ok;
	const answeredObsidian = typeof onboardingQuery.data?.profile?.uses_obsidian === "boolean";
	const setProfile = useSetOnboardingProfile();
	const bounced = useRef(false);
	// No storage to park the code in (Safari private mode, quota). Bouncing would
	// lose it, and the vault step would then wait on a sync that can never
	// happen, so stay here and point at setup instead.
	const [cannotPark, setCannotPark] = useState(false);
	useEffect(() => {
		if (gateOk !== false || bounced.current) {
			return;
		}
		bounced.current = true;
		if (!stashPendingDeviceLink(urlCode)) {
			setCannotPark(true);
			return;
		}
		// Arriving from the plugin answers the vault step's "do you already use
		// Obsidian?", so answer it here, and records where the signup started
		// (it is not asked how it heard about us). Once saved, the vault step sends them
		// straight back to /link instead of asking. Never overwrite an answer a
		// returning user already gave (their gate can close for other reasons).
		// A failed write only means the question gets asked, so it must never
		// block the handoff.
		const preAnswer = answeredObsidian
			? Promise.resolve()
			: setProfile
					.mutateAsync({ uses_obsidian: true, signup_source: "plugin" })
					.catch((err: unknown) => console.warn("onboarding uses_obsidian pre-answer failed", err));
		preAnswer.finally(() => navigate("/onboard", { replace: true }));
	}, [gateOk, urlCode, answeredObsidian, navigate, setProfile]);

	// Back from the wizard: the parked trip is spent.
	useEffect(() => {
		if (gateOk) {
			clearPendingAuthorization();
		}
	}, [gateOk]);

	const autoVerified = useRef(false);
	useEffect(() => {
		// Wait for billing: `handleVerifyCode` picks the default selection using
		// `vaultsCap`, which is null until the query lands. The manual path is
		// never affected (typing takes longer than the fetch), but the auto path
		// fires at mount — and with a null cap an at-cap user defaulted to a
		// create-new row that is then rendered disabled, leaving Sync armed for
		// a guaranteed 402. `isPending` and not `data === undefined` so a FAILED
		// billing fetch still lets the link through.
		if (
			autoVerified.current ||
			!isSignedIn ||
			urlCode.length !== 9 ||
			billingPending ||
			onboardingQuery.isPending ||
			gateOk === false
		) {
			return;
		}
		autoVerified.current = true;
		// Scrub via the ROUTER, not window.history: the app runs on
		// createBrowserRouter, and a raw replaceState leaves react-router's own
		// location untouched — so `useLocation().search` kept the code, and the
		// billing links below (which preserve `search` on purpose) put the
		// credential straight back into the address bar and into history.
		// Delete only `code`; a blanket wipe would silently eat a future
		// redirect or auth-callback param.
		const scrubbed = new URLSearchParams(location.search);
		scrubbed.delete("code");
		navigate(
			{ pathname: location.pathname, search: scrubbed.toString(), hash: location.hash },
			{ replace: true },
		);
		handleVerifyCode();
	}, [
		isSignedIn,
		urlCode,
		handleVerifyCode,
		billingPending,
		onboardingQuery.isPending,
		gateOk,
		location,
		navigate,
	]);

	if (!isSignedIn) {
		return (
			<AuthShell>
				<AuthPanel className="flex flex-col gap-3">
					<h1 className={heading}>{t("Link Obsidian Vault")}</h1>
					<p className="text-muted-foreground text-sm">
						{t("Please sign in to link your Obsidian vault.")}
					</p>
				</AuthPanel>
			</AuthShell>
		);
	}

	if (cannotPark) {
		return (
			<AuthShell>
				<AuthPanel className="flex flex-col gap-3">
					<h1 className={heading}>{t("Link Obsidian Vault")}</h1>
					<p className="text-muted-foreground text-sm">
						<Trans
							text="Your account setup is not finished yet. {setup}, then click Link in Obsidian again."
							slots={{
								setup: (
									<Link to="/onboard" className="underline underline-offset-4">
										{t("Finish setting up")}
									</Link>
								),
							}}
						/>
					</p>
				</AuthPanel>
			</AuthShell>
		);
	}

	const createNew = selection === "custom";
	const effectiveNewName = createNew ? customName.trim() : "";

	async function handleAuthorize() {
		setLoading(true);
		setError("");
		const startedAt = Date.now();
		// vault_id only when linking into a known existing vault — a "new" or
		// "custom" selection has no id to report yet, and passing one of those
		// strings under a "uuid" key would just get silently dropped anyway.
		track("plugin_connect_started", createNew ? {} : { vault_id: selection });
		try {
			// If user is at cap, swap: disconnect the existing device first so the
			// authorize call doesn't 402. If the disconnect succeeds but authorize
			// fails, the user is left with 0 connections — surface that explicitly
			// instead of leaving them stranded silently.
			let swappedFromName: string | null = null;
			if (capCheck.atCap && existingObsidian) {
				const existingId = obsidianConnectionId(existingObsidian);
				if (existingId) {
					swappedFromName = existingObsidian.name ?? t("previous device");
					// Already gone (revoked in another tab) is the outcome we
					// wanted; letting that 404 through would read as an expired code.
					await api.del(`/connections/device/${existingId}`).catch((err: unknown) => {
						if (!isNotFound(err)) {
							throw err;
						}
					});
					await qc.invalidateQueries({ queryKey: ["connections"] });
					await qc.invalidateQueries({ queryKey: ["billing", "status"] });
				}
			}

			const trimmedLabel = label.trim();
			const body = {
				user_code: userCode,
				...(createNew
					? { vault_id: "new", vault_name: effectiveNewName }
					: { vault_id: selection }),
				...(trimmedLabel && { label: trimmedLabel }),
			};

			try {
				const { vault_id } = await api.post<{ ok: boolean; vault_id: string }>(
					"/auth/device/authorize",
					body,
				);
				// Stash the linked vault as active so subsequent navigations land in
				// the right one. We DON'T auto-navigate immediately — the plugin still
				// owes the first sync from inside Obsidian. The success step listens
				// for the `vault_populated` broadcast and forwards then.
				setActiveVaultId(vault_id);
				qc.invalidateQueries({ queryKey: ["vaults"] });

				// `vault_populated` fires on a vault's first REAL note, so a vault
				// that already has one can never emit it. Read `populated`, not
				// `note_count`: a vault made in the web app holds only the seeded
				// welcome note (note_count 1) and still has its event to come.
				// `note_count === 0` is the fallback for a backend without the field.
				//
				// That kills the WAITING, not the step. The user still has to go back
				// to Obsidian and finish the sync, so the instructions and the Open
				// Obsidian button must render either way — skipping straight to the
				// vault drops the one thing this screen exists to tell them.
				const target = createNew ? null : vaults.find((v) => String(v.id) === String(selection));
				setAwaitFirstSync(!(target && (target.populated ?? target.note_count > 0)));

				setLinkedVaultId(vault_id);
				setStep("success");
				track("plugin_connect_succeeded", { vault_id, duration_ms: Date.now() - startedAt });
			} catch (authErr) {
				if (swappedFromName) {
					// Disconnect succeeded but authorize did not — user is now at 0
					// connections instead of 1. Make that visible.
					setError(
						t(
							"Disconnected '{name}' but linking the new device failed. Re-link from Obsidian — no devices are currently synced.",
							{ name: swappedFromName },
						),
					);
					track("plugin_connect_failed", { reason: "unknown" });
					return;
				}
				throw authErr;
			}
		} catch (e: unknown) {
			// LimitExceededError is surfaced by UpgradeDialogProvider (the cap
			// dialog opens with Disconnect + Upgrade). Don't double-render its
			// raw message as an inline error.
			if (e instanceof Error && e.name === "LimitExceededError") {
				track("plugin_connect_failed", { reason: errorCodeOf(e) });
				return;
			}
			// By status, not message: a 403 "vault not found or not owned by
			// user" also says "not found", and its code is still good. Only the
			// authorize 404 means the code is gone.
			const notFound = isNotFound(e);
			if (notFound) {
				setError(t("This code is invalid or has expired. Please try again from Obsidian."));
				// Expired while picking: back to the code form so the new code
				// from Obsidian can go in. Staying on the picker is a dead end.
				setUserCode("");
				setStep("enter-code");
			} else {
				setError(serverErrorMessage(e, t("Authorization failed"), t));
			}
			track("plugin_connect_failed", { reason: notFound ? "not_found" : "unknown" });
		} finally {
			setLoading(false);
		}
	}

	const canAuthorize = createNew ? effectiveNewName.length > 0 : true;

	// No vault yet: this is the account's first sync, so greet instead of
	// asking them to "choose" from an empty list.
	const firstVault = step === "pick-vault" && vaults.length === 0;

	return (
		<AuthShell>
			<AuthPanel className="flex flex-col gap-4">
				<h1 className="font-bold text-2xl text-foreground tracking-tight sm:text-3xl">
					{firstVault ? t("Welcome to Engram") : t(STEP_TITLES[step])}
				</h1>
				{firstVault ? (
					<p className="text-muted-foreground">
						{t("Name your first vault. Your Obsidian notes will sync into it.")}
					</p>
				) : null}

				{capCheck.swapCooldownHours !== null && step !== "success" ? (
					// Cooldown gates the Sync button (line 319) regardless of whether
					// an active device still exists — the backend rejects a new family
					// inside the swap window. Render the banner on cooldown alone, not
					// gated on `atCap`, so the disabled button always has its reason.
					<div
						role="alert"
						className="rounded-md border border-amber-500/30 bg-amber-500/10 p-3 text-foreground text-sm"
					>
						<Trans
							text="You recently swapped devices. Your Free plan allows 1 swap every 24 hours — you can swap again in {hours}h. {upgrade} to connect as many devices as you like."
							slots={{
								hours: capCheck.swapCooldownHours,
								upgrade: (
									<a
										className="underline underline-offset-4"
										onClick={(e) => {
											e.preventDefault();
											navigate(settingsTo("billing", location.search));
										}}
										href={`${location.search}${settingsHash("billing")}`}
									>
										{t("Upgrade")}
									</a>
								),
							}}
						/>
					</div>
				) : capCheck.atCap && existingObsidian && step !== "success" ? (
					<div
						role="status"
						className="rounded-md border border-amber-500/30 bg-amber-500/10 p-3 text-foreground text-sm"
					>
						<Trans
							text="Heads up: you've reached your Free plan's device limit ({count}). Linking this device will disconnect {device}, which will stop receiving sync changes. {upgrade} to keep both connected."
							slots={{
								count: capCheck.limit,
								device: <strong>{describeObsidianDevice(existingObsidian, t, tn)}</strong>,
								upgrade: (
									<a
										className="underline underline-offset-4"
										onClick={(e) => {
											e.preventDefault();
											navigate(settingsTo("billing", location.search));
										}}
										href={`${location.search}${settingsHash("billing")}`}
									>
										{t("Upgrade")}
									</a>
								),
							}}
						/>
					</div>
				) : null}

				{step === "enter-code" && (
					<div className="flex flex-col gap-3">
						<p className="text-muted-foreground text-sm">
							{t("Enter the code shown in your Obsidian plugin:")}
						</p>
						<input
							ref={codeRef}
							type="text"
							value={userCode}
							onChange={(e) => setUserCode(e.target.value.toUpperCase())}
							placeholder="XXXX-XXXX"
							maxLength={9}
							className="h-auto py-2 text-center font-mono text-2xl tracking-widest md:text-2xl"
							onKeyDown={(e) => e.key === "Enter" && handleVerifyCode()}
						/>
						<Button type="button" onClick={handleVerifyCode} disabled={loading} className="w-full">
							{loading ? t("Verifying…") : t("Verify")}
						</Button>
					</div>
				)}

				{step === "verifying" && <SyncStatusPill message={t("Checking your code…")} />}

				{step === "confirm-device" && linkRequest && (
					<ConfirmDeviceStep
						request={linkRequest}
						onConfirm={() => setStep("pick-vault")}
						onCancel={() => {
							setLinkRequest(null);
							setUserCode("");
							setStep("enter-code");
						}}
					/>
				)}

				{step === "pick-vault" && (
					<div className="flex flex-col gap-3">
						<label className="flex flex-col gap-2 rounded-lg border border-border bg-muted/40 p-4">
							<span className="font-semibold text-base text-foreground">
								{t("Name this connection")}{" "}
								<span className="font-normal text-muted-foreground text-sm">{t("(optional)")}</span>
							</span>
							<span className="text-muted-foreground text-xs">
								{t("Shown in your connections list so you can tell your devices apart.")}
							</span>
							<Input
								type="text"
								maxLength={120}
								value={label}
								onChange={(e) => setLabel(e.target.value)}
								placeholder={t("Obsidian Vault Sync")}
							/>
						</label>

						<VaultPickerFieldset
							vaults={vaults}
							suggestedName={suggestedName}
							selection={selection}
							onSelect={setSelection}
							customName={customName}
							onCustomChange={setCustomName}
							atVaultCap={atVaultCap}
						/>
						{/* Informational, not a warning: linking another device to the
						    one vault is the normal Free path, not an error. */}
						{atVaultCap ? (
							<p className="text-muted-foreground text-sm">
								{vaultsCap === 1 ? (
									t("Your Free plan includes 1 vault, so this device syncs with the one above.")
								) : (
									<span className="block">{t(copyFor("vaults_cap_exceeded").title)}</span>
								)}{" "}
								<Button
									type="button"
									variant="link"
									className="h-auto p-0"
									onClick={() => navigate(settingsTo("billing", location.search))}
								>
									{t("Need more vaults? Upgrade")}
								</Button>
							</p>
						) : null}

						{/* The typed-code step IS the phishing defence RFC 8628 §5.4 names,
						    and arriving with ?code= skips it. `vault_name` is
						    attacker-supplied (POST /api/auth/device is unauthenticated),
						    so the name shown above is NOT evidence of who is asking —
						    say so on the path that lost the speed bump. */}
						{arrivedWithCode && (
							<p className="text-muted-foreground text-xs">
								{t(
									"Syncing gives this device access to your notes. Continue only if you started this link yourself. If someone else sent you here, close this page.",
								)}
							</p>
						)}

						<Button
							type="button"
							onClick={handleAuthorize}
							disabled={loading || !canAuthorize || capCheck.swapCooldownHours !== null}
							className="w-full"
						>
							{loading ? t("Syncing…") : t("Sync")}
						</Button>
					</div>
				)}

				{step === "success" && (
					<SuccessStep
						linkedVaultId={linkedVaultId}
						obsidianVaultName={suggestedName}
						awaitFirstSync={awaitFirstSync}
						onForward={() => navigate("/")}
					/>
				)}

				{Boolean(error) && (
					<p role="alert" className={cn(destructiveAlert, "p-3 text-foreground")}>
						{error}
					</p>
				)}
			</AuthPanel>
		</AuthShell>
	);
}

interface ConfirmDeviceStepProps {
	request: LinkRequest;
	onConfirm: () => void;
	onCancel: () => void;
}

// The explicit "did you start this?" beat for a code that arrived in a URL.
// Everything here except the network check is attacker-controlled (the device
// name comes from the unauthenticated start request), so the copy asks the
// user to compare the code with their own screen rather than trust the name.
function ConfirmDeviceStep({ request, onConfirm, onCancel }: ConfirmDeviceStepProps) {
	const { t } = useT();
	return (
		<section className="flex flex-col gap-3">
			<p className="text-foreground">
				{request.deviceName ? (
					<Trans
						text="{device} is asking to sync with your Engram account."
						slots={{ device: <strong>{request.deviceName}</strong> }}
					/>
				) : (
					t("A device you started just now is asking to sync with your Engram account.")
				)}
			</p>
			{request.fromThisNetwork === false ? (
				<p role="alert" className={cn(destructiveAlert, "p-3 text-foreground text-sm")}>
					{t(
						"This request came from a different network than this browser. If you did not just click Connect in Obsidian yourself, cancel: someone may be trying to get into your notes.",
					)}
				</p>
			) : request.fromThisNetwork ? (
				<p className="text-muted-foreground text-sm">
					{t("It was started just now from the same network as this browser.")}
				</p>
			) : null}
			<p className="text-muted-foreground text-sm">{t("Check that Obsidian shows this code:")}</p>
			<output className="text-center font-mono text-2xl text-foreground tracking-widest">
				{request.code}
			</output>
			<p className="text-muted-foreground text-xs">
				{t(
					"Engram never sends links asking you to link a vault. If someone sent you here, cancel.",
				)}
			</p>
			<Button type="button" onClick={onConfirm} className="w-full">
				{t("Yes, I started this. Continue")}
			</Button>
			<Button type="button" variant="outline" onClick={onCancel} className="w-full">
				{t("Cancel")}
			</Button>
		</section>
	);
}

interface SuccessStepProps {
	linkedVaultId: string | null;
	// The LOCAL Obsidian vault name the plugin sent at device-flow start, which
	// is what `obsidian://open?vault=` addresses — not the server-side vault the
	// user just picked, whose name may differ. Empty when the plugin sent no hint.
	obsidianVaultName: string;
	// False when the linked vault already has notes: there is no 0 -> 1
	// transition left, so there is no `vault_populated` coming and promising an
	// automatic hand-off would be a lie.
	awaitFirstSync: boolean;
	onForward: () => void;
}

function SuccessStep({
	linkedVaultId,
	obsidianVaultName,
	awaitFirstSync,
	onForward,
}: SuccessStepProps) {
	const { t } = useT();
	const { data: me } = useMe();
	const { vaultPopulated, vaultId } = useVaultReadyEvents({
		userId: me?.id ?? null,
		// A non-empty vault has no 0->1 transition left, so the step below tells
		// the user there is no automatic hand-off. Opening the socket anyway
		// would have forwarded them regardless — doing the thing we just said
		// we wouldn't.
		enabled: awaitFirstSync,
	});

	// Auto-forward to the dashboard once the plugin's first sync lands. Match
	// on `linkedVaultId` so we only forward for THIS link session — broadcasts
	// from an unrelated vault won't shove us anywhere.
	useEffect(() => {
		if (vaultPopulated && vaultId !== null && vaultId === linkedVaultId) {
			onForward();
		}
	}, [vaultPopulated, vaultId, linkedVaultId, onForward]);

	return (
		<div className="flex flex-col gap-4">
			{/* No second heading here — the panel's h1 already says "Finish in
			    Obsidian", and "Vault linked!" underneath it was the same news twice. */}
			{/* text-base, not the text-sm used for hints on the earlier steps: this
			    is the one instruction on the screen, and at text-sm it read like
			    fine print the user could skip. */}
			<p className="text-base text-foreground">
				{t("Your vault is linked. Obsidian is waiting for you to start the first sync.")}
			</p>

			{/* Only an empty vault has a 0 -> 1 transition left, so only an empty
			    vault can produce `vault_populated`. Showing a spinner and promising
			    an automatic hand-off anywhere else advertises something that is
			    never going to happen. */}
			{awaitFirstSync ? (
				<>
					<SyncStatusPill message={t("Waiting for your first sync…")} />
					<p className="text-muted-foreground text-sm">
						{t("We'll open your vault here the moment it lands.")}
					</p>
				</>
			) : (
				<p className="text-muted-foreground text-sm">
					{t("Your notes will appear here as they sync. You can come back any time.")}
				</p>
			)}

			{/* Actions bottom-right, matching the footer pattern used elsewhere
			    (e.g. settings/connections-page.tsx). Secondary first, primary last.

			    Obsidian registers the `obsidian://` URI scheme, so the primary is a
			    plain link — no integration, no detection. Deliberately a button and
			    not an automatic redirect: browsers suppress protocol launches
			    without a user gesture, and there is no success callback, so nothing
			    here may depend on the jump having worked. It also opens Obsidian on
			    whatever machine the BROWSER is on, which is why the escape hatch
			    beside it is always present. */}
			<footer className="flex justify-end gap-2 pt-2">
				<Button type="button" variant="outline" onClick={onForward}>
					{t("Continue to web app")}
				</Button>
				{obsidianVaultName ? (
					<Button asChild>
						<a href={`obsidian://open?vault=${encodeURIComponent(obsidianVaultName)}`}>
							{t("Open Obsidian")}
						</a>
					</Button>
				) : null}
			</footer>
		</div>
	);
}

interface VaultPickerFieldsetProps {
	vaults: Vault[];
	suggestedName: string;
	selection: string;
	onSelect: (next: string) => void;
	customName: string;
	onCustomChange: (next: string) => void;
	atVaultCap: boolean;
}

// Picker for the /link consent page, in two blocks:
//   1. Existing vaults as radio rows (the one matching the plugin's suggested
//      name first). Selecting one links into it, no creation.
//   2. A radio row holding a name field that creates a new vault. It starts
//      out as the plugin-suggested name; focusing or typing in it selects it.
function VaultPickerFieldset({
	vaults,
	suggestedName,
	selection,
	onSelect,
	customName,
	onCustomChange,
	atVaultCap,
}: VaultPickerFieldsetProps) {
	const { t } = useT();
	const matchedExisting = findMatchingVault(vaults, suggestedName);
	const otherVaults = matchedExisting ? vaults.filter((v) => v.id !== matchedExisting.id) : vaults;
	const isCustom = selection === "custom";
	const search = useVaultSearch(otherVaults);
	const hasOthers = otherVaults.length > 0;
	const sectionTitle = "font-semibold text-base text-foreground";
	// Filtering hides rows without changing the selection, so say what is still
	// chosen while the chosen row is out of sight.
	const selectedVault = vaults.find((v) => v.id === selection);
	const selectionStatus = selectedVault
		? t("Selected: {name}", { name: selectedVault.name })
		: isCustom
			? t("Creating a new vault")
			: undefined;
	const nameInput = (
		<Input
			type="text"
			value={customName}
			onChange={(e) => {
				onCustomChange(e.target.value);
				if (!isCustom) {
					onSelect("custom");
				}
			}}
			onFocus={() => onSelect("custom")}
			placeholder={t("choose a new name")}
			aria-label={t("New vault name")}
			maxLength={100}
			className={cn(isCustom && "border-primary")}
		/>
	);

	return (
		<fieldset className="flex flex-col gap-2">
			<legend className="sr-only">{t("Where should these notes sync?")}</legend>
			{matchedExisting ? (
				<>
					<p className={sectionTitle}>{t("Sync with your matching vault")}</p>
					<VaultOption
						vault={matchedExisting}
						type="radio"
						name="vault-target"
						checked={selection === matchedExisting.id}
						onChange={() => onSelect(matchedExisting.id)}
					/>
				</>
			) : null}
			{hasOthers ? (
				<>
					<header
						className={cn(
							"mb-1 flex items-center justify-between gap-2",
							matchedExisting && "mt-4",
						)}
					>
						<p className={sectionTitle}>
							{matchedExisting
								? t("Or sync with a different vault")
								: t("Sync with an existing vault")}
							{search.showFilter ? (
								<span className="block font-normal text-muted-foreground text-sm sm:ml-2 sm:inline">
									{t("(choose from {count} vaults)", { count: otherVaults.length })}
								</span>
							) : null}
						</p>
						<VaultSearchToggle search={search} />
					</header>
					<VaultSearchField search={search} status={search.needle ? selectionStatus : undefined} />
					<VaultRows scroll={search.showFilter}>
						{search.shown.map((v) => (
							<VaultOption
								key={v.id}
								vault={v}
								type="radio"
								name="vault-target"
								checked={selection === v.id}
								onChange={() => onSelect(v.id)}
							/>
						))}
						{search.showFilter && search.needle && search.shown.length === 0 && (
							<p className="p-3 text-muted-foreground text-sm">
								{t("No vaults match \u0022{filter}\u0022.", { filter: search.filter })}
							</p>
						)}
					</VaultRows>
				</>
			) : null}

			{/* Creating is a different decision from linking, so it gets its own
			    block: a rule and a title, and the custom name is a plain field
			    rather than a third radio row. Hidden at the vault cap, where
			    create would 402. */}
			{!atVaultCap && (
				<>
					{/* First vault: the page subtitle already says it. */}
					{vaults.length > 0 && (
						<p className={cn(sectionTitle, "mt-4")}>{t("Or create a new vault")}</p>
					)}
					{vaults.length > 0 ? (
						<label className={selectableRow(isCustom)}>
							<input
								type="radio"
								name="vault-target"
								checked={isCustom}
								onChange={() => onSelect("custom")}
								className="accent-primary"
							/>
							<span className="flex flex-1 flex-col gap-1.5">{nameInput}</span>
						</label>
					) : (
						// First vault: nothing to choose between, so no radio or card.
						nameInput
					)}
				</>
			)}
		</fieldset>
	);
}

// Build a user-facing identifier for the Obsidian device that's about to be
// disconnected. We layer signals from the Connection record so the banner
// reads as specifically as the data allows:
//   "the device on macOS that syncs your 'Notes' vault (last active 2 days ago)"
// Falls back to "your previous device" when nothing useful is available
// (e.g., a freshly seeded test row with no UA / no vault name).
function describeObsidianDevice(c: Connection, t: Translate, tn: Tn): string {
	// A device family is always bound to exactly one vault, so the first entry
	// is the whole story here.
	const vault = c.vault_names?.[0];
	const os = parseUserAgentOs(c.first_user_agent);
	const since = relativeTime(c.last_used_at ?? c.connected_at, tn, t);
	// One whole sentence fragment per combination, so a language can order the
	// parts its own way instead of inheriting English's gluing.
	if (vault && os && since) {
		return t("the device on {os} that syncs your '{vault}' vault (last active {since})", {
			vault,
			os,
			since,
		});
	}
	if (vault && os) {
		return t("the device on {os} that syncs your '{vault}' vault", { vault, os });
	}
	if (vault && since) {
		return t("the device that syncs your '{vault}' vault (last active {since})", { vault, since });
	}
	if (vault) {
		return t("the device that syncs your '{vault}' vault", { vault });
	}
	if (os && since) {
		return t("on {os} (last active {since})", { os, since });
	}
	if (os) {
		return t("on {os}", { os });
	}
	if (since) {
		return t("(last active {since})", { since });
	}
	return c.name ?? t("your previous device");
}

function relativeTime(iso: string | null, tn: Tn, t: Translate): string | null {
	if (!iso) {
		return null;
	}
	const then = new Date(iso).getTime();
	if (Number.isNaN(then)) {
		return null;
	}
	const secs = Math.max(0, Math.floor((Date.now() - then) / 1000));
	if (secs < 60) {
		return t("just now");
	}
	const mins = Math.floor(secs / 60);
	if (mins < 60) {
		return tn({ one: "{count} minute ago", other: "{count} minutes ago" }, mins);
	}
	const hours = Math.floor(mins / 60);
	if (hours < 24) {
		return tn({ one: "{count} hour ago", other: "{count} hours ago" }, hours);
	}
	const days = Math.floor(hours / 24);
	if (days < 30) {
		return tn({ one: "{count} day ago", other: "{count} days ago" }, days);
	}
	const months = Math.floor(days / 30);
	if (months < 12) {
		return tn({ one: "{count} month ago", other: "{count} months ago" }, months);
	}
	const years = Math.floor(months / 12);
	return tn({ one: "{count} year ago", other: "{count} years ago" }, years);
}

export default DeviceLinkPage;
