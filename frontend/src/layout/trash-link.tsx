import { Trash2 } from "lucide-react";
import { NavLink } from "react-router";
import { useActiveVaultSlug } from "@/api/vault-slug";
import { useT } from "@/i18n/locale-provider";
import { listRowClass, PICKER_ROW_HEIGHT } from "@/lib/ui-classes";
import { cn } from "@/lib/utils";
import { TRASH_SEGMENT, vaultPath } from "../routes";

/** The way into the active vault's Trash page, under the file tree. */
export default function TrashLink({ onNavigate }: { onNavigate?: () => void }) {
	const { t } = useT();
	const slug = useActiveVaultSlug();
	if (!slug) {
		return null;
	}
	return (
		<nav aria-label={t("Deleted items")} className="shrink-0 border-border border-t px-2 py-1">
			<NavLink
				to={vaultPath(slug, TRASH_SEGMENT)}
				onClick={onNavigate}
				className={({ isActive }) =>
					cn(listRowClass({ selected: isActive }), PICKER_ROW_HEIGHT, "gap-2 pl-2 text-sm")
				}
			>
				<Trash2 aria-hidden className="size-4 shrink-0" />
				{t("Trash")}
			</NavLink>
		</nav>
	);
}
