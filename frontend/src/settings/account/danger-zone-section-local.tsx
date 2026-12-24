import { useState } from "react";
import { useNavigate } from "react-router";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import {
	Dialog,
	DialogClose,
	DialogContent,
	DialogDescription,
	DialogFooter,
	DialogHeader,
	DialogTitle,
	DialogTrigger,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { useT } from "@/i18n/locale-provider";
import { notify } from "@/lib/notify";
import { serverErrorMessage } from "@/lib/server-error";
import { useDeleteSelf } from "../../api/queries";
import { useAuthAdapter } from "../../auth/use-auth-adapter";
import { ROUTES } from "../../routes";
import { ExportOffer } from "./export-section";
import { SettingsSectionCard } from "./section-card";

export function DangerZoneSectionLocal() {
	const { t } = useT();
	const { logout } = useAuthAdapter();
	const navigate = useNavigate();
	const deleter = useDeleteSelf();
	const [open, setOpen] = useState(false);
	const [password, setPassword] = useState("");
	const [confirmed, setConfirmed] = useState(false);
	const [error, setError] = useState<string | null>(null);

	function reset() {
		setPassword("");
		setConfirmed(false);
		setError(null);
	}

	async function onDelete() {
		setError(null);
		try {
			await deleter.mutateAsync({ password });
			notify.success(t("Account deleted"));
			await logout();
			navigate(ROUTES.SIGN_IN);
		} catch (err) {
			const msg = err instanceof Error ? err.message : t("Delete failed");
			if (msg.includes("last_admin")) {
				setError(
					t(
						"You're the only admin on this instance. Promote another user to admin first, then try again.",
					),
				);
			} else if (msg.includes("invalid_password")) {
				setError(t("Incorrect password."));
			} else {
				setError(serverErrorMessage(err, t("Delete failed"), t));
			}
		}
	}

	return (
		<SettingsSectionCard
			destructive
			title={t("Danger zone")}
			description={t(
				"Permanent actions. Deleting your account signs you out and blocks future sign-ins to this user.",
			)}
		>
			<Dialog
				open={open}
				onOpenChange={(v) => {
					setOpen(v);
					if (!v) {
						reset();
					}
				}}
			>
				<DialogTrigger asChild>
					<Button type="button" variant="destructive">
						{t("Delete account")}
					</Button>
				</DialogTrigger>
				<DialogContent>
					<DialogHeader>
						<DialogTitle>{t("Delete your account?")}</DialogTitle>
						<DialogDescription>
							{t(
								"This deletes your account, and you won't be able to sign back in. Your vault data stays until an admin removes it.",
							)}
						</DialogDescription>
					</DialogHeader>
					<ExportOffer />
					<fieldset className="space-y-3">
						<label className="block font-medium text-foreground text-sm">
							{t("Password")}
							<Input
								className="mt-1 block"
								type="password"
								autoComplete="current-password"
								value={password}
								onChange={(e) => setPassword(e.target.value)}
							/>
						</label>
						<label className="flex items-center gap-2 text-sm">
							<Checkbox
								checked={confirmed}
								onCheckedChange={(v) => setConfirmed(v === true)}
								aria-label={t("I understand this is irreversible")}
							/>
							{t("I understand this is irreversible")}
						</label>
						{Boolean(error) && <p className="text-destructive text-sm">{error}</p>}
					</fieldset>
					<DialogFooter>
						<DialogClose asChild>
							<Button type="button" variant="outline">
								{t("Cancel")}
							</Button>
						</DialogClose>
						<Button
							type="button"
							variant="destructive"
							disabled={!confirmed || password.length === 0 || deleter.isPending}
							onClick={onDelete}
						>
							{t("Delete")}
						</Button>
					</DialogFooter>
				</DialogContent>
			</Dialog>
		</SettingsSectionCard>
	);
}
