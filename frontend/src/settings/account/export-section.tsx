import {
	type AccountExport,
	type AccountExports,
	isExportActive,
	useAccountExports,
	useDownloadExport,
	useRequestExport,
} from "@/api/account-exports";
import { Button } from "@/components/ui/button";
import { useConfig } from "@/config-context";
import { useT } from "@/i18n/locale-provider";
import { formatDate } from "@/lib/format-date";
import { intlLocale } from "@/lib/intl-locale";
import { notify } from "@/lib/notify";
import { formatBytes } from "@/viewer/attachment-preview";
import { ExportDialog } from "./export-dialog";
import { SettingsSectionCard } from "./section-card";

function RequestButton({ data }: { data: AccountExports }) {
	const { t } = useT();
	const request = useRequestExport();
	const [latest] = data.exports;
	const busy = request.isPending || isExportActive(latest);
	// Trying again does not make a vault smaller.
	const retry = latest?.status === "failed" && latest.error !== "too_large";
	let label = retry ? t("Try again") : t("Export");
	if (busy) {
		label = t("Exporting...");
	}

	return (
		<ExportDialog
			label={label}
			disabled={busy || data.blocked !== null}
			onConfirm={() =>
				request.mutate(undefined, {
					onError: () => notify.error(t("Could not start the export. Try again.")),
				})
			}
		/>
	);
}

function hasStatus({ exports, blocked }: AccountExports): boolean {
	const [latest] = exports;
	return blocked !== null || (latest !== undefined && latest.status !== "expired");
}

function ExportStatus({ data }: { data: AccountExports }) {
	const [latest] = data.exports;
	// A failed retry must not hide an archive that can still be downloaded.
	const ready = data.exports.find((e) => e.archives.length > 0);
	return (
		<div className="space-y-3 text-muted-foreground text-sm empty:hidden" aria-live="polite">
			<LatestStatus latest={latest} />
			{ready && !isExportActive(latest) ? <Archives ready={ready} /> : null}
			<BlockedReason data={data} />
		</div>
	);
}

function LatestStatus({ latest }: { latest: AccountExport | undefined }) {
	const { t } = useT();
	const { billingEnabled } = useConfig();
	if (isExportActive(latest)) {
		return (
			<p>
				{billingEnabled
					? t("We are making your export. We will email you when it is ready.")
					: t("We are making your export. You can close this page and come back.")}
			</p>
		);
	}
	if (latest?.error === "too_large") {
		return <p className="text-destructive">{t("One of your vaults is too large to export.")}</p>;
	}
	if (latest?.status === "failed") {
		return <p className="text-destructive">{t("The last export failed.")}</p>;
	}
	if (latest?.status === "ready" && latest.archives.length === 0) {
		return <p>{t("Your vaults are empty, so there is nothing to export.")}</p>;
	}
	return null;
}

function BlockedReason({ data }: { data: AccountExports }) {
	const { t, renderedLocale } = useT();
	switch (data.blocked) {
		case "lifetime_exceeded":
			return <p>{t("You have used the export included in your plan.")}</p>;
		case "too_large":
			return <p>{t("Your vaults are larger than your plan can export.")}</p>;
		case "rate_exceeded":
			return data.retry_at ? (
				<p>
					{t("You can export again on {date}.", {
						date: new Date(data.retry_at).toLocaleString(intlLocale(renderedLocale), {
							dateStyle: "medium",
							timeStyle: "short",
						}),
					})}
				</p>
			) : null;
		default:
			return null;
	}
}

function Archives({ ready }: { ready: AccountExport }) {
	const { t, tn, renderedLocale } = useT();
	const locale = intlLocale(renderedLocale);
	const download = useDownloadExport();

	return (
		<>
			{ready.expires_at ? (
				<p>{t("Ready until {date}.", { date: formatDate(ready.expires_at, locale) })}</p>
			) : null}
			<ul className="space-y-2">
				{ready.archives.map(({ part, vault_name, size_bytes, warnings }) => {
					const name = vault_name ?? t("Vault");
					return (
						<li key={part} className="flex items-center justify-between gap-3">
							<span className="min-w-0 text-foreground">
								<span className="block truncate">{name}</span>
								<small className="block text-muted-foreground text-xs">
									{formatBytes(size_bytes, locale)}
								</small>
								{warnings > 0 ? (
									<small className="block text-muted-foreground text-xs">
										{tn(
											{
												one: "{count} item could not be exported in full. See {file} in the zip.",
												other:
													"{count} items could not be exported in full. See {file} in the zip.",
											},
											warnings,
											{ file: "EXPORT-WARNINGS.txt" },
										)}
									</small>
								) : null}
							</span>
							<Button
								type="button"
								aria-label={t("Download {name}", { name })}
								disabled={download.isPending}
								onClick={() =>
									download.mutate(
										{ id: ready.id, part },
										{ onError: () => notify.error(t("Could not download the export. Try again.")) },
									)
								}
							>
								{t("Download")}
							</Button>
						</li>
					);
				})}
			</ul>
		</>
	);
}

/** Settings > Account: ask for a zip of everything, and download it. Renders
 *  nothing where the server offers no exports. */
export function ExportSection() {
	const { t } = useT();
	const { data } = useAccountExports();
	if (!data?.enabled) {
		return null;
	}
	return (
		<SettingsSectionCard
			title={t("Export your data")}
			description={t("Get a zip of all notes and files in each vault.")}
			centerAction
			headerAction={<RequestButton data={data} />}
		>
			{hasStatus(data) ? <ExportStatus data={data} /> : null}
		</SettingsSectionCard>
	);
}

/** The same export, offered where the account is about to be deleted. */
export function ExportOffer() {
	const { t } = useT();
	const { data } = useAccountExports();
	if (!data?.enabled) {
		return null;
	}
	return (
		<section
			aria-label={t("Export your data")}
			className="min-w-0 space-y-3 rounded-md border border-border p-3"
		>
			<div className="flex flex-wrap items-center justify-between gap-3">
				<p className="text-foreground text-sm">
					{t("Download a copy first. Deleting your account deletes the export too.")}
				</p>
				<RequestButton data={data} />
			</div>
			<ExportStatus data={data} />
		</section>
	);
}
