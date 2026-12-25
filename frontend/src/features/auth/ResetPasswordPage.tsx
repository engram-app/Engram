import { type FormEvent, useState } from "react";
import { Link } from "react-router";
import { getApiBase, joinApiUrl } from "@/api/base";
import { takeCredential } from "@/auth/credential-handoff";
import { useLinkSecret } from "@/auth/use-link-secret";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { useT } from "@/i18n/locale-provider";
import AuthPanel from "@/layout/auth-panel";
import AuthShell from "@/layout/auth-shell";
import { destructiveAlert, heading } from "@/lib/ui-classes";
import { cn } from "@/lib/utils";
import { ROUTES } from "@/routes";

// The path this page mounts on — the same constant the router mounts it at, so
// the two cannot drift. A handoff is stamped with where it was captured and
// only handed back on a match, so a reset token stashed here cannot be consumed
// by /link, and vice versa.
const RESET_PATH = ROUTES.RESET_PASSWORD;

export default function ResetPasswordPage() {
	const { t } = useT();
	// The token IS the credential that lets the bearer set this account's
	// password.
	const token = useLinkSecret("token", RESET_PATH);
	const [password, setPassword] = useState("");
	const [confirm, setConfirm] = useState("");
	const [error, setError] = useState("");
	const [loading, setLoading] = useState(false);
	// Tied to the token: a second link opened in this tab does not reload the
	// page, and must get the form.
	const [spentToken, setSpentToken] = useState("");
	const done = spentToken !== "" && spentToken === token;

	async function submit(e: FormEvent) {
		e.preventDefault();
		setError("");

		if (!token) {
			setError(t("This reset link is missing its token."));
			return;
		}

		if (password !== confirm) {
			setError(t("Passwords do not match"));
			return;
		}

		setLoading(true);
		try {
			const res = await fetch(joinApiUrl(getApiBase(), "/api/auth/password/reset"), {
				method: "POST",
				headers: { "Content-Type": "application/json" },
				body: JSON.stringify({ token, password }),
			});

			if (res.ok) {
				// Spent. Nothing should be able to replay it from this tab.
				takeCredential("token", RESET_PATH);
				setSpentToken(token);
				setPassword("");
				setConfirm("");
			} else {
				const body = await res.json().catch(() => ({}));
				// 422 invalid_token is the common case — keep the copy non-leaky.
				setError(
					body.error === "invalid_token"
						? t("This reset link is invalid or expired.")
						: (body.error ?? t("Could not reset password")),
				);
			}
		} catch {
			setError(t("Could not reach the server"));
		} finally {
			setLoading(false);
		}
	}

	return (
		<AuthShell navLabel={t("Reset password")}>
			<AuthPanel>
				{done ? (
					<section className="space-y-3 text-center">
						<h1 className={heading}>{t("Password updated")}</h1>
						<p className="text-muted-foreground text-sm">
							{t(
								"You can sign in with your new password now. Any old sessions have been signed out.",
							)}
						</p>
						<Button asChild>
							<Link to={ROUTES.SIGN_IN}>{t("Sign in")}</Link>
						</Button>
					</section>
				) : (
					<form onSubmit={submit} className="space-y-4">
						<div className="text-center">
							<h1 className={heading}>{t("Set a new password")}</h1>
							<p className="mt-1 text-muted-foreground text-sm">
								{t("Choose something at least 8 characters long.")}
							</p>
						</div>

						{Boolean(error) && (
							<p role="alert" className={cn(destructiveAlert, "p-3 text-foreground")}>
								{error}
							</p>
						)}

						<label className="block">
							<span className="font-medium text-foreground text-sm">{t("New password")}</span>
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
							{loading ? t("Updating…") : t("Set password")}
						</Button>
					</form>
				)}
			</AuthPanel>
		</AuthShell>
	);
}
