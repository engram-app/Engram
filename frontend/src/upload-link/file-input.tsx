import type { Ref } from "react";
import { useT } from "@/i18n/locale-provider";

interface FileInputProps {
	id: string;
	ref: Ref<HTMLInputElement>;
	onFiles: (files: File[]) => void;
	/** One file per pick: the input drops `multiple`. */
	single: boolean;
	/** The picker came back empty, so switch to one-at-a-time. */
	onSingle: () => void;
	disabled?: boolean;
}

/** The hidden file input of the /upload page and the MCP Apps widget; a button
 *  beside it is its keyboard and screen reader control. The Claude mobile app
 *  returns an EMPTY FileList for a multi-select (anthropics/claude-ai-mcp#416);
 *  a change with no files means that, since a cancelled pick fires no change
 *  event. Then ask for one file at a time. */
function FileInput({ id, ref, onFiles, single, onSingle, disabled }: FileInputProps) {
	const { t } = useT();
	return (
		<input
			id={id}
			ref={ref}
			type="file"
			hidden
			aria-label={t("Choose files")}
			multiple={!single}
			disabled={disabled}
			onChange={(e) => {
				const files = Array.from(e.target.files ?? []);
				e.target.value = "";
				if (files.length === 0) {
					onSingle();
				} else {
					onFiles(files);
				}
			}}
		/>
	);
}

export type { FileInputProps };
export { FileInput };
