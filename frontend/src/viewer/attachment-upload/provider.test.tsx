import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { setActiveVaultId } from "@/api/active-vault";
import { captureServerFeatures, resetServerFeatures } from "@/api/server-features";
import { AttachmentUploadProvider, useAttachmentUpload } from "./provider";

const mutateAsync = vi.fn();
let mockLimits: Record<string, number | null> = {
	max_file_bytes: null,
	attachment_bytes_cap: null,
};
// undefined = the attachments list has not loaded yet.
let mockAttachments: { path: string; size_bytes: number }[] | undefined;
let mockAttachmentsError = false;
// The list on show is last visit's.
let mockOld = false;
const refetchList = vi.fn(() => Promise.resolve());
vi.mock("@/api/queries", () => ({
	useFolders: () => ({ data: [{ name: "docs" }] }),
	useAttachments: () => ({
		data: mockAttachments,
		isError: mockAttachmentsError,
		refetch: refetchList,
	}),
	useTreeIsOld: () => mockOld,
	useUploadAttachment: () => ({ mutateAsync }),
	useCapabilities: () => ({ data: { tier: "free", limits: mockLimits, plan_limits: {} } }),
}));
vi.mock("@/config-context", () => ({ useConfig: () => ({ billingEnabled: true }) }));
vi.mock("./upload-limit-dialog", () => ({
	UploadLimitDialog: ({ tooLarge, noRoom }: { tooLarge: File[]; noRoom: File[] }) => (
		<div data-testid="limit-dialog">{[...tooLarge, ...noRoom].map((f) => f.name).join(",")}</div>
	),
}));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));
// Render a sentinel instead of the real dialog so this test stays unit-scoped.
vi.mock("./upload-dialog", () => ({
	AttachmentUploadDialog: ({
		initialFiles,
		vaultId,
	}: {
		initialFiles: File[];
		vaultId?: string | null;
	}) => (
		<div data-testid="dialog" data-vault={vaultId}>
			{initialFiles.map((f) => f.name).join(",")}
		</div>
	),
}));
function TriggerButton() {
	const { openUpload } = useAttachmentUpload();
	return (
		<button type="button" onClick={() => openUpload([new File(["x"], "fromButton.txt")])}>
			open
		</button>
	);
}

function fileDragEvent(type: string, withFiles: boolean) {
	const ev = new Event(type, { bubbles: true, cancelable: true }) as unknown as DragEvent;
	Object.defineProperty(ev, "dataTransfer", {
		value: {
			types: withFiles ? ["Files"] : ["text/plain"],
			files: withFiles ? [new File(["y"], "dropped.txt")] : [],
		},
	});
	return ev;
}

beforeEach(() => {
	vi.clearAllMocks();
	resetServerFeatures();
	mockLimits = { max_file_bytes: null, attachment_bytes_cap: null };
	mockAttachments = [{ path: "docs/a.png", size_bytes: 3 }];
	mockAttachmentsError = false;
	mockOld = false;
});

describe("AttachmentUploadProvider plan limits", () => {
	function pick(container: HTMLElement, files: File[]) {
		const input = container.querySelector('input[type="file"]') as HTMLInputElement;
		fireEvent.change(input, { target: { files } });
	}
	const sized = (name: string, size: number) => new File([new Uint8Array(size)], name);

	it("refuses an oversize file at pick time and says so, before the upload dialog", () => {
		mockLimits = { max_file_bytes: 10, attachment_bytes_cap: null };
		const { container } = render(<AttachmentUploadProvider>{null}</AttachmentUploadProvider>);
		pick(container, [sized("big.zip", 11)]);
		expect(screen.getByTestId("limit-dialog")).toHaveTextContent("big.zip");
		expect(screen.queryByTestId("dialog")).toBeNull();
	});

	it("still opens the upload dialog with the files that fit", () => {
		mockLimits = { max_file_bytes: 10, attachment_bytes_cap: null };
		const { container } = render(<AttachmentUploadProvider>{null}</AttachmentUploadProvider>);
		pick(container, [sized("big.zip", 11), sized("ok.txt", 2)]);
		expect(screen.getByTestId("limit-dialog")).toHaveTextContent(/^big\.zip$/u);
		expect(screen.getByTestId("dialog")).toHaveTextContent(/^ok\.txt$/u);
	});

	it("counts what is already stored against the storage cap", () => {
		mockLimits = { max_file_bytes: null, attachment_bytes_cap: 10 };
		const { container } = render(<AttachmentUploadProvider>{null}</AttachmentUploadProvider>);
		// 3 bytes already stored (docs/a.png): 8 more does not fit.
		pick(container, [sized("fits.txt", 7), sized("full.txt", 1)]);
		expect(screen.getByTestId("limit-dialog")).toHaveTextContent(/^full\.txt$/u);
	});
});

describe("AttachmentUploadProvider executables", () => {
	function pick(container: HTMLElement, files: File[]) {
		const input = container.querySelector('input[type="file"]') as HTMLInputElement;
		fireEvent.change(input, { target: { files } });
	}

	it("refuses an executable from the picker before the dialog opens", () => {
		captureServerFeatures({ features: { blocked_extensions: [".appimage"] } });
		const { container } = render(<AttachmentUploadProvider>{null}</AttachmentUploadProvider>);
		pick(container, [new File(["x"], "Tool.AppImage")]);
		expect(screen.queryByTestId("dialog")).toBeNull();
	});

	it("opens the dialog with only the files that can sync", async () => {
		captureServerFeatures({ features: { blocked_extensions: [".appimage"] } });
		const { container } = render(<AttachmentUploadProvider>{null}</AttachmentUploadProvider>);
		pick(container, [new File(["x"], "Tool.AppImage"), new File(["x"], "ok.pdf")]);
		await waitFor(() => expect(screen.getByTestId("dialog")).toHaveTextContent(/^ok\.pdf$/u));
	});
});

describe("AttachmentUploadProvider", () => {
	it("opens the dialog when openUpload is called with files", async () => {
		render(
			<AttachmentUploadProvider>
				<TriggerButton />
			</AttachmentUploadProvider>,
		);
		fireEvent.click(screen.getByText("open"));
		await waitFor(() => expect(screen.getByTestId("dialog")).toHaveTextContent("fromButton.txt"));
	});
});

describe("AttachmentUploadProvider drops", () => {
	it("never opens the dialog for a dropped file; it blocks the browser opening it", () => {
		render(
			<AttachmentUploadProvider>
				<span data-testid="outside">elsewhere</span>
			</AttachmentUploadProvider>,
		);
		const ev = fileDragEvent("drop", true);
		act(() => {
			screen.getByTestId("outside").dispatchEvent(ev);
		});
		expect(screen.queryByTestId("dialog")).toBeNull();
		expect(ev.defaultPrevented).toBe(true);
	});

	it("shows 'not allowed' for a file dragged over a non-target, and leaves targets alone", () => {
		render(
			<AttachmentUploadProvider>
				<span data-testid="outside">elsewhere</span>
				<div data-file-drop>
					<span data-testid="target">here</span>
				</div>
			</AttachmentUploadProvider>,
		);
		const out = fileDragEvent("dragover", true);
		act(() => {
			screen.getByTestId("outside").dispatchEvent(out);
		});
		expect(out.defaultPrevented).toBe(true);
		const over = fileDragEvent("dragover", true);
		act(() => {
			screen.getByTestId("target").dispatchEvent(over);
		});
		expect(over.defaultPrevented).toBe(false);
	});

	it("ignores internal (non-file) drags", () => {
		render(
			<AttachmentUploadProvider>
				<span data-testid="outside">elsewhere</span>
			</AttachmentUploadProvider>,
		);
		const ev = fileDragEvent("dragover", false);
		act(() => {
			screen.getByTestId("outside").dispatchEvent(ev);
		});
		expect(ev.defaultPrevented).toBe(false);
	});

	it("uploadFiles uploads straight to the folder with no dialog", async () => {
		mutateAsync.mockResolvedValue({});
		function Drop() {
			const { uploadFiles } = useAttachmentUpload();
			return (
				<button type="button" onClick={() => uploadFiles([new File(["x"], "a.png")], "docs")}>
					drop
				</button>
			);
		}
		render(
			<AttachmentUploadProvider>
				<Drop />
			</AttachmentUploadProvider>,
		);
		fireEvent.click(screen.getByText("drop"));
		await waitFor(() =>
			expect(mutateAsync).toHaveBeenCalledWith(expect.objectContaining({ path: "docs/a 1.png" })),
		);
		expect(screen.queryByTestId("dialog")).toBeNull();
	});

	describe("before the attachments list has loaded", () => {
		function Drop() {
			const { uploadFiles, openUpload } = useAttachmentUpload();
			return (
				<>
					<button type="button" onClick={() => uploadFiles([new File(["x"], "a.png")], "docs")}>
						drop
					</button>
					<button type="button" onClick={() => openUpload([new File(["x"], "a.png")], "docs")}>
						open
					</button>
				</>
			);
		}
		const tree = () => (
			<AttachmentUploadProvider>
				<Drop />
			</AttachmentUploadProvider>
		);

		// An empty list would claim the bare name, and the server's upsert by path
		// would silently replace the file already stored there.
		it("a drop waits for the list, then claims a free name", async () => {
			mockAttachments = undefined;
			mutateAsync.mockResolvedValue({});
			const { rerender } = render(tree());
			fireEvent.click(screen.getByText("drop"));
			await act(async () => {
				await Promise.resolve();
			});
			expect(mutateAsync).not.toHaveBeenCalled();
			mockAttachments = [{ path: "docs/a.png", size_bytes: 3 }];
			rerender(tree());
			// A suffixed name, never the bare "docs/a.png" (the number depends on
			// what earlier tests reserved in this module).
			await waitFor(() =>
				expect(mutateAsync).toHaveBeenCalledWith(
					expect.objectContaining({ path: expect.stringMatching(/^docs\/a \d+\.png$/u) }),
				),
			);
		});

		it("keeps the vault the files were picked in, for a drop and for the dialog", async () => {
			setActiveVaultId("vault-A");
			let finish: () => void = () => undefined;
			mutateAsync.mockImplementationOnce(
				() =>
					new Promise((r) => {
						finish = () => r({});
					}),
			);
			mutateAsync.mockResolvedValue({});
			function TwoFiles() {
				const { uploadFiles, openUpload } = useAttachmentUpload();
				const files = [new File(["x"], "b.png"), new File(["x"], "c.png")];
				return (
					<>
						<button type="button" onClick={() => uploadFiles(files, "")}>
							two
						</button>
						<button type="button" onClick={() => openUpload(files)}>
							dialog
						</button>
					</>
				);
			}
			render(
				<AttachmentUploadProvider>
					<TwoFiles />
				</AttachmentUploadProvider>,
			);
			fireEvent.click(screen.getByText("dialog"));
			fireEvent.click(screen.getByText("two"));
			await waitFor(() => expect(mutateAsync).toHaveBeenCalledTimes(1));
			act(() => setActiveVaultId("vault-B"));
			finish();
			await waitFor(() => expect(mutateAsync).toHaveBeenCalledTimes(2));
			expect(mutateAsync.mock.calls.map(([body]) => body.vaultId)).toEqual(["vault-A", "vault-A"]);
			expect(screen.getByTestId("dialog")).toHaveAttribute("data-vault", "vault-A");
			act(() => setActiveVaultId(null));
		});

		it("refuses files for this vault while the dialog is open for another", async () => {
			setActiveVaultId("vault-A");
			render(tree());
			fireEvent.click(screen.getByText("open"));
			expect(screen.getByTestId("dialog")).toBeInTheDocument();
			act(() => setActiveVaultId("vault-B"));
			fireEvent.click(screen.getByText("drop"));
			const { toast } = await import("sonner");
			await waitFor(() => expect(toast.error).toHaveBeenCalled());
			expect(mutateAsync).not.toHaveBeenCalled();
			act(() => setActiveVaultId(null));
		});

		// The other vault's list says nothing about which names are taken here.
		it("uploads nothing if the vault changes before its list has loaded", async () => {
			setActiveVaultId("vault-A");
			mockAttachments = undefined;
			const { rerender } = render(tree());
			fireEvent.click(screen.getByText("drop"));
			act(() => setActiveVaultId("vault-B"));
			mockAttachments = [];
			rerender(tree());
			const { toast } = await import("sonner");
			await waitFor(() => expect(toast.error).toHaveBeenCalled());
			expect(mutateAsync).not.toHaveBeenCalled();
			act(() => setActiveVaultId(null));
		});

		it("the upload dialog opens only once the list has loaded", async () => {
			mockAttachments = undefined;
			const { rerender } = render(tree());
			fireEvent.click(screen.getByText("open"));
			await act(async () => {
				await Promise.resolve();
			});
			expect(screen.queryByTestId("dialog")).toBeNull();
			mockAttachments = [{ path: "docs/a.png", size_bytes: 3 }];
			rerender(tree());
			expect(await screen.findByTestId("dialog")).toHaveTextContent("a.png");
		});

		// A file added on another device since is not in last visit's list.
		it("a drop waits while the list is last visit's", async () => {
			mockAttachments = [];
			mockOld = true;
			mutateAsync.mockResolvedValue({});
			const { rerender } = render(tree());
			fireEvent.click(screen.getByText("drop"));
			await act(async () => {
				await Promise.resolve();
			});
			expect(mutateAsync).not.toHaveBeenCalled();
			mockAttachments = [{ path: "docs/a.png", size_bytes: 3 }];
			mockOld = false;
			rerender(tree());
			await waitFor(() =>
				expect(mutateAsync).toHaveBeenCalledWith(
					expect.objectContaining({ path: expect.stringMatching(/^docs\/a \d+\.png$/u) }),
				),
			);
		});

		it.each([
			["nothing is loaded", undefined, false],
			["last visit's list is on show", [], true],
		])(
			"after a failed read, with %s, a drop is refused and the list read again",
			async (_when, list, old) => {
				mockAttachments = list;
				mockOld = old;
				mockAttachmentsError = true;
				render(tree());
				fireEvent.click(screen.getByText("drop"));
				const { toast } = await import("sonner");
				await waitFor(() => expect(toast.error).toHaveBeenCalled());
				expect(refetchList).toHaveBeenCalled();
				expect(mutateAsync).not.toHaveBeenCalled();
			},
		);

		it("a list that fails to load uploads nothing and says so", async () => {
			mockAttachments = undefined;
			const { rerender } = render(tree());
			fireEvent.click(screen.getByText("drop"));
			mockAttachmentsError = true;
			rerender(tree());
			const { toast } = await import("sonner");
			await waitFor(() => expect(toast.error).toHaveBeenCalled());
			expect(mutateAsync).not.toHaveBeenCalled();
		});
	});
});
