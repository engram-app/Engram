import { type FormEvent, useEffect, useState } from "react";
import { Link, useNavigate, useSearchParams } from "react-router";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useT } from "@/i18n/locale-provider";
import { Trans } from "@/i18n/trans";
import type { Translate } from "@/i18n/translate";
import { destructiveAlert, heading } from "@/lib/ui-classes";
import { cn } from "@/lib/utils";
import { getApiBase, joinApiUrl } from "../api/base";
import { SUPPORT_EMAIL, SUPPORT_MAILTO } from "../lib/support";
import { ROUTES } from "../routes";
import AuthLayout from "./auth-layout";
import { takeCredential } from "./credential-handoff";
import { safeReturnTo } from "./safe-return-to";
import { authUrlWithReturnTo } from "./sign-in-redirect";
import { useAuthAdapter } from "./use-auth-adapter";
import { useBootstrap } from "./use-bootstrap";
import { useLinkSecret } from "./use-link-secret";

interface InvitePreview {
	valid: boolean;
	label?: string | null;
}

// `raw` is an API error code (local_auth_controller) or one of the provider's
// English fallbacks. Anything else is server-written English: show the generic line.
function registrationErrorMessage(raw: string, t: Translate): string {
	switch (raw) {
		case "password_too_short":
			return t("That password is too short.");
		case "password_too_long":
			return t("That password is too long.");
		case "registration_closed":
			return t("Sign-ups are closed on this instance.");
		case "invite_required":
			return t("Sign-ups require an invite link. Contact your admin to request one.");
		case "invite_invalid":
			return t("This invite link is invalid or has already been used.");
		case "setup_token_required":
			return t("Enter the setup token from the server log.");
		case "setup_token_invalid":
			return t("That setup token is not valid. Use the newest one in the server log.");
		case "Registration not available for this auth provider":
			return t("Registration not available for this auth provider");
		default:
			return t("Registration failed");
	}
}

// What happens to sign-ups once this first account exists. It follows the mode
// the instance will actually use (the bootstrap response reports it before the
// claim), so an `open` or `closed` instance doesn't promise invite links.
// Whole sentences per mode, so each one translates as a unit.
function claimNote(mode: string | undefined, t: Translate): string {
	switch (mode) {
		case "open":
			return t(
				"This first account becomes the administrator. After signup, anyone with the link can create an account. Manage members, invites, and registration mode under Settings → Administration.",
			);
		case "closed":
			return t(
				"This first account becomes the administrator. After signup, no one else can create an account until you allow it. Manage members, invites, and registration mode under Settings → Administration.",
			);
		default:
			return t(
				"This first account becomes the administrator. After signup, new accounts will need an invite link. Manage members, invites, and registration mode under Settings → Administration.",
			);
	}
}

export default function LocalSignUp() {
	const { t } = useT();
	const { register, isSignedIn } = useAuthAdapter();
	const navigate = useNavigate();
	const [searchParams] = useSearchParams();
	const invite = useLinkSecret("invite", ROUTES.SIGN_UP);
	// Mirrors local-sign-in.tsx. Landing unconditionally on HOME dropped an
	// in-flight OAuth authorization for anyone who signed up mid-flow.
	const returnTo = safeReturnTo(searchParams.get("return_to"));
	const bootstrap = useBootstrap();
	// Keyed by the invite it was fetched for, so switching to a different (or
	// absent) invite yields null during render instead of leaving the previous
	// invite's banner up until an effect clears it.
	const [fetchedPreview, setFetchedPreview] = useState<{
		invite: string;
		preview: InvitePreview;
	} | null>(null);
	const invitePreview = invite && fetchedPreview?.invite === invite ? fetchedPreview.preview : null;
	const [email, setEmail] = useState("");
	const [password, setPassword] = useState("");
	const [confirm, setConfirm] = useState("");
	const [setupToken, setSetupToken] = useState("");
	const [error, setError] = useState("");
	const [loading, setLoading] = useState(false);

	// Navigate after auth state propagates (React 18 batching)
	useEffect(() => {
		if (isSignedIn) {
			navigate(returnTo, { replace: true });
		}
	}, [isSignedIn, navigate, returnTo]);

	// Preview the invite (non-enumerating: bad/expired/revoked → {valid:false}).
	useEffect(() => {
		if (!invite) {
			return;
		}
		// In the body: a path ends up in access logs.
		fetch(joinApiUrl(getApiBase(), "/api/auth/invite/preview"), {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ token: invite }),
		})
			.then((r) => r.json())
			.then((p: InvitePreview) => setFetchedPreview({ invite, preview: p }))
			.catch(() => setFetchedPreview({ invite, preview: { valid: false } }));
	}, [invite]);

	async function handleSubmit(e: FormEvent) {
		e.preventDefault();
		setError("");

		if (password !== confirm) {
			setError(t("Passwords do not match"));
			return;
		}

		setLoading(true);

		try {
			if (!register) {
				throw new Error("Registration not available for this auth provider");
			}
			await register(
				email,
				password,
				invite || undefined,
				bootstrap?.bootstrap_pending ? setupToken.trim() : undefined,
			);
			// Spent.
			takeCredential("invite", ROUTES.SIGN_UP);
		} catch (err) {
			setError(
				registrationErrorMessage(err instanceof Error ? err.message : "Registration failed", t),
			);
		} finally {
			setLoading(false);
		}
	}

	// While bootstrap is still in flight, render a card-shaped placeholder
	// so the layout doesn't shift and we don't flash the default form before
	// swapping in the mode-specific empty state.
	if (bootstrap === undefined) {
		return (
			<AuthLayout>
				<div
					role="status"
					aria-busy
					aria-label={t("Loading")}
					className="h-[420px] w-full max-w-sm rounded-2xl border border-border bg-card shadow-sm sm:p-8"
				/>
			</AuthLayout>
		);
	}

	// Gate the form when registration is administratively blocked. Only kicks
	// in after bootstrap closes — during bootstrap the operator is allowed
	// through regardless of mode (claim window).
	const gated =
		bootstrap && !bootstrap.bootstrap_pending
			? bootstrap.registration_mode === "closed"
				? "closed"
				: bootstrap.registration_mode === "invite_only" && !invite
					? "need_invite"
					: null
			: null;

	if (gated) {
		return (
			<AuthLayout>
				<section
					className="w-full max-w-sm space-y-4 rounded-2xl border border-border bg-card p-6 shadow-sm sm:p-8"
					role="status"
				>
					<div className="flex flex-col items-center gap-2 text-center">
						<img src="/engram-mark.svg" alt="Engram" className="size-12" />
						<h1 className={heading}>
							{gated === "closed" ? t("Sign-ups are closed") : t("Invite required")}
						</h1>
					</div>
					<p className="text-center text-muted-foreground text-sm">
						{gated === "closed"
							? t(
									"This Engram instance is not accepting new accounts. Contact your admin if you think this is a mistake.",
								)
							: t(
									"Sign-ups on this instance require an invite link. Contact your admin to request one — they can generate one from Settings → Administration.",
								)}
					</p>
					<p className="text-center text-muted-foreground text-sm">
						<Link
							to={authUrlWithReturnTo(ROUTES.SIGN_IN, returnTo)}
							className="font-medium text-primary-ink hover:underline"
						>
							{t("Back to sign in")}
						</Link>
					</p>
				</section>
			</AuthLayout>
		);
	}

	return (
		<AuthLayout>
			<form
				onSubmit={handleSubmit}
				className="w-full max-w-sm space-y-4 rounded-2xl border border-border bg-card p-6 shadow-sm sm:p-8"
			>
				<div className="flex flex-col items-center gap-2 text-center">
					<img src="/engram-mark.svg" alt="Engram" className="size-12" />
					<h1 className={heading}>
						{bootstrap?.bootstrap_pending ? t("Set up your instance") : t("Create your account")}
					</h1>
				</div>

				{Boolean(bootstrap?.bootstrap_pending) && (
					<>
						<aside
							className="rounded-md border border-primary/40 bg-primary/5 px-3 py-2 text-foreground text-sm"
							role="status"
						>
							<p className="font-medium">{t("Welcome — you're setting up this instance.")}</p>
							<p className="mt-1 text-muted-foreground">
								{claimNote(bootstrap?.registration_mode, t)}
							</p>
						</aside>

						<aside
							className="rounded-md border border-border bg-muted/30 px-3 py-2 text-muted-foreground text-xs"
							role="note"
						>
							<Trans
								text="Engram self-host is in active development — your feedback shapes what ships next. File issues at {repo} or email {email}."
								slots={{
									repo: (
										<a
											href="https://github.com/engram-app/Engram/issues"
											target="_blank"
											rel="noreferrer noopener"
											className="font-medium text-primary-ink hover:underline"
										>
											github.com/engram-app/Engram
										</a>
									),
									email: (
										<a
											href={SUPPORT_MAILTO}
											className="font-medium text-primary-ink hover:underline"
										>
											{SUPPORT_EMAIL}
										</a>
									),
								}}
							/>
						</aside>
					</>
				)}

				{invite && invitePreview ? (
					invitePreview.valid ? (
						<p className="rounded-md border border-primary/40 bg-primary/5 px-3 py-2 text-foreground text-sm">
							{invitePreview.label
								? t("You've been invited ({label}) — finish below to join.", {
										label: invitePreview.label,
									})
								: t("You've been invited — finish below to join.")}
						</p>
					) : (
						<p
							role="alert"
							className="rounded-md border border-destructive/40 bg-destructive/5 px-3 py-2 text-foreground text-sm"
						>
							{t("This invite link is invalid, expired, or already used.")}
						</p>
					)
				) : null}

				{Boolean(error) && (
					<p role="alert" className={cn(destructiveAlert, "p-3 text-foreground")}>
						{error}
					</p>
				)}

				{Boolean(bootstrap?.bootstrap_pending) && (
					<div>
						<label className="block">
							<span className="font-medium text-foreground text-sm">{t("Setup token")}</span>
							<Input
								type="text"
								required
								autoComplete="off"
								spellCheck={false}
								value={setupToken}
								onChange={(e) => setSetupToken(e.target.value)}
								aria-describedby="setup-token-hint"
								className="mt-1 block font-mono"
							/>
						</label>
						<p id="setup-token-hint" className="mt-1 text-muted-foreground text-xs">
							{t("Printed in the Engram server log when it started.")}
						</p>
					</div>
				)}

				<label className="block">
					<span className="font-medium text-foreground text-sm">{t("Email")}</span>
					<Input
						type="email"
						required
						value={email}
						onChange={(e) => setEmail(e.target.value)}
						className="mt-1 block"
					/>
				</label>

				<label className="block">
					<span className="font-medium text-foreground text-sm">{t("Password")}</span>
					<Input
						type="password"
						required
						minLength={8}
						value={password}
						onChange={(e) => setPassword(e.target.value)}
						className="mt-1 block"
					/>
				</label>

				<label className="block">
					<span className="font-medium text-foreground text-sm">{t("Confirm password")}</span>
					<Input
						type="password"
						required
						value={confirm}
						onChange={(e) => setConfirm(e.target.value)}
						className="mt-1 block"
					/>
				</label>

				<Button type="submit" disabled={loading} className="w-full">
					{loading ? t("Creating account…") : t("Create account")}
				</Button>

				{/* Hidden during first-run: no account exists yet, and /sign-in
				    bounces straight back here while bootstrap is pending. */}
				{!bootstrap?.bootstrap_pending && (
					<p className="text-center text-muted-foreground text-sm">
						<Trans
							text="Already have an account? {signin}"
							slots={{
								signin: (
									<Link
										to={authUrlWithReturnTo(ROUTES.SIGN_IN, returnTo)}
										className="font-medium text-primary-ink hover:underline"
									>
										{t("Sign in")}
									</Link>
								),
							}}
						/>
					</p>
				)}
			</form>
		</AuthLayout>
	);
}
