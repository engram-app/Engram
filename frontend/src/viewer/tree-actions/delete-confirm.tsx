import { Button } from "@/components/ui/button";
import {
	Dialog,
	DialogContent,
	DialogDescription,
	DialogFooter,
	DialogTitle,
} from "@/components/ui/dialog";
import { useT } from "@/i18n/locale-provider";

type Node = { kind: "file"; path: string } | { kind: "folder"; path: string; childCount: number };

interface Props {
	nodes: Node[];
	onConfirm: () => void;
	onCancel: () => void;
}

function buildMessage(nodes: Node[], { t, tn }: Pick<ReturnType<typeof useT>, "t" | "tn">): string {
	if (nodes.length > 1) {
		return tn({ one: "Delete {count} item?", other: "Delete {count} items?" }, nodes.length);
	}
	const [node] = nodes;
	if (!node) {
		return t("Delete?");
	}
	return node.kind === "file"
		? t("Delete {path}?", { path: node.path })
		: tn(
				{ one: "Delete {path}/ and {count} item?", other: "Delete {path}/ and {count} items?" },
				node.childCount,
				{ path: node.path },
			);
}

// What can come back, or null when nothing can: only notes and files go to the
// Trash, never a folder.
function restoreHint(nodes: Node[], t: ReturnType<typeof useT>["t"]): string | null {
	if (nodes.every((n) => n.kind === "folder" && n.childCount === 0)) {
		return null;
	}
	return nodes.length === 1 && nodes[0]?.kind === "file"
		? t("It stays in the trash for a limited time and can be restored until then.")
		: t("Notes and files stay in the trash for a limited time and can be restored until then.");
}

export function DeleteConfirm({ nodes, onConfirm, onCancel }: Props) {
	const { t, tn } = useT();
	const hint = restoreHint(nodes, t);
	return (
		<Dialog open onOpenChange={(open) => !open && onCancel()}>
			<DialogContent
				showCloseButton={false}
				{...(hint === null ? { "aria-describedby": undefined } : {})}
			>
				<DialogTitle className="text-sm">{buildMessage(nodes, { t, tn })}</DialogTitle>
				{hint === null ? null : <DialogDescription className="text-xs">{hint}</DialogDescription>}
				<DialogFooter>
					<Button variant="outline" onClick={onCancel}>
						{t("Cancel")}
					</Button>
					<Button variant="destructive" onClick={onConfirm}>
						{t("Delete")}
					</Button>
				</DialogFooter>
			</DialogContent>
		</Dialog>
	);
}
