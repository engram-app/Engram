import { fetchUpdates, IndexeddbPersistence } from "y-indexeddb";
import * as Y from "yjs";
import { rememberCrdtDb } from "./idb-registry";
import { LocalStoreError, loaded, SlowOpenings } from "./local-store";
import { crdtMark } from "./perf";

interface Entry {
	doc: Y.Doc;
	persistence: IndexeddbPersistence;
	text: Y.Text;
	ready: Promise<void>;
	/** The lineage generation this doc is (backend `CrdtGeneration`). Stored in
	 *  the doc's OWN IndexedDB database (y-indexeddb's custom store), so it can
	 *  never outlive or be lost apart from the doc. Absent means 0: every doc
	 *  stored before generations existed. */
	gen: number;
}

/** y-indexeddb custom-store key of the doc's lineage generation. */
const GEN_KEY = "crdt_gen";

async function readGen(persistence: IndexeddbPersistence): Promise<number> {
	try {
		const v: unknown = await persistence.get(GEN_KEY);
		return typeof v === "number" && Number.isInteger(v) && v >= 0 ? v : 0;
	} catch {
		return 0;
	}
}

/** What this browser stored of a note, apart from the live doc. */
interface StoredCopy {
	doc: Y.Doc;
	persistence: IndexeddbPersistence;
	gen: number;
}

async function closeCopy({ doc, persistence }: Omit<StoredCopy, "gen">): Promise<void> {
	// First, as destroying the doc would drop the promise a failed open rejects.
	await persistence.destroy().catch(() => undefined);
	doc.destroy();
}

async function openCopy(dbName: string): Promise<StoredCopy> {
	const doc = new Y.Doc();
	const persistence = new IndexeddbPersistence(dbName, doc);
	try {
		await loaded(persistence);
		return { doc, persistence, gen: await readGen(persistence) };
	} catch (err) {
		await closeCopy({ doc, persistence });
		throw err;
	}
}

/**
 * Origin stamped on remotely-applied updates. The single update listener skips
 * these (the server already has them); web has no local file, so there is no
 * disk-flush side effect (unlike the plugin's manager).
 */
export const REMOTE_ORIGIN = "remote";

/** Local IndexedDB namespace for CRDT docs. The wire doc_id is the bare
 *  note_id (globally unique, rename-stable); this prefix exists purely so a
 *  logout wipe can enumerate-and-delete without touching other same-origin
 *  DBs (Clerk, etc.). */
export const CRDT_IDB_PREFIX = "engram-crdt/";

/** A state vector as Yjs keeps it: how much of each client's edits a doc holds. */
export type StateBefore = Map<number, number>;

export interface CrdtManagerOptions {
	/** Emitted on every local Y.Doc update (origin !== REMOTE_ORIGIN). */
	onUpdate: (
		docId: string,
		update: Uint8Array,
		origin: unknown,
		/** What the doc held before an edit made here. Absent for stored text that is
		 *  being loaded. */
		before?: StateBefore,
	) => void;
	/** IndexedDB persistence failure (e.g. quota). Sync continues over the WS. */
	onPersistError?: (noteId: string, err: unknown) => void;
}

export class CrdtManager {
	private readonly opts: CrdtManagerOptions;
	private readonly copies = new SlowOpenings<StoredCopy>(closeCopy);
	private readonly docs = new Map<string, Entry>();

	constructor(opts: CrdtManagerOptions) {
		this.opts = opts;
	}

	/** The doc id — identity over the note's stable note_id. Used as both the
	 *  wire doc_id and (with CRDT_IDB_PREFIX) the local IndexedDB key. Rename-
	 *  stable: a path/move never changes this since note_id doesn't change. */
	docId(noteId: string): string {
		return noteId;
	}

	async getDoc(noteId: string): Promise<Y.Doc> {
		return (await this.entry(noteId)).doc;
	}

	/** The shared Y.Text bound to CodeMirror via yCollab.
	 *
	 *  The ONLY `entry()` caller on the note-open path, and therefore the only
	 *  one that times it — see `entry`'s `timed` parameter. */
	async getSharedText(noteId: string): Promise<Y.Text> {
		return (await this.entry(noteId, true)).text;
	}

	/** Apply a binary Yjs update from the server (suppresses re-send). */
	async applyRemoteUpdate(noteId: string, update: Uint8Array): Promise<void> {
		const e = await this.entry(noteId);
		Y.applyUpdate(e.doc, update, REMOTE_ORIGIN);
	}

	async encodeStateVector(noteId: string): Promise<Uint8Array> {
		return Y.encodeStateVector((await this.entry(noteId)).doc);
	}

	async encodeStateAsUpdate(noteId: string, sv?: Uint8Array): Promise<Uint8Array> {
		return Y.encodeStateAsUpdate((await this.entry(noteId)).doc, sv);
	}

	/** The lineage generation of the note's live doc (0 when none is open).
	 *  Read after `getDoc`/`getSharedText`, which wait for it to load. */
	getGen(noteId: string): number {
		return this.docs.get(this.docId(noteId))?.gen ?? 0;
	}

	/** Record that the live doc IS generation `gen` (the server answered
	 *  `lineage_current`: the doc was already of that lineage). */
	async setGen(noteId: string, gen: number): Promise<void> {
		const e = await this.entry(noteId);
		await e.persistence.set(GEN_KEY, gen);
		e.gen = gen;
	}

	/** Drop the note's doc AND its stored data, then start an empty doc of
	 *  generation `gen` for the server to fill. Clear first, record the
	 *  generation after: a crash in between leaves no doc (generation 0, empty,
	 *  which the server rebases as a no-op), never an old-lineage doc tagged
	 *  with the new generation, which would merge the two lineages. */
	async resetDoc(noteId: string, gen: number): Promise<void> {
		const id = this.docId(noteId);
		const old = this.docs.get(id);
		this.copies.drop(id); // of the old lineage
		if (old) {
			this.docs.delete(id);
			old.doc.destroy();
			await old.persistence.clearData();
		}
		await this.setGen(noteId, gen);
	}

	/** True if a Y.Doc entry is currently live for this note (opened via openDoc
	 *  or active via enrollment). False after closeDoc. Used to drop late inbound
	 *  frames instead of resurrecting a closed doc. */
	hasDoc(noteId: string): boolean {
		return this.docs.has(this.docId(noteId));
	}

	/** The note's doc if it is open. */
	liveDoc(noteId: string): Y.Doc | undefined {
		return this.docs.get(this.docId(noteId))?.doc;
	}

	/** Read what this browser stored of a note, without opening the note: loading
	 *  a doc into an entry sends its bytes to the server. Rejects if it cannot be read. */
	readStored<T>(noteId: string, read: (doc: Y.Doc, gen: number) => T, waitMs?: number): Promise<T> {
		const id = this.docId(noteId);
		const readNow = async ({ doc, persistence, gen }: StoredCopy) => {
			// It may have been opened for an earlier try: add what was stored since.
			await fetchUpdates(persistence).catch((err: unknown) => {
				throw new LocalStoreError(err);
			});
			if ((await readGen(persistence)) !== gen) {
				throw new LocalStoreError("replaced while it was read");
			}
			return read(doc, gen);
		};
		return this.copies.use(id, () => openCopy(CRDT_IDB_PREFIX + id), readNow, waitMs);
	}

	/** Bring what other tabs stored for an open note into its doc. */
	async pullStored(noteId: string, waitMs?: number): Promise<void> {
		if (!this.hasDoc(noteId)) {
			return;
		}
		const update = await this.readStored(noteId, (doc) => Y.encodeStateAsUpdate(doc), waitMs);
		if (this.hasDoc(noteId)) {
			await this.applyRemoteUpdate(noteId, update);
		}
	}

	closeDoc(noteId: string): void {
		const id = this.docId(noteId);
		const e = this.docs.get(id);
		if (!e) {
			return;
		}
		e.doc.destroy();
		e.persistence.destroy();
		this.docs.delete(id);
	}

	async destroy(): Promise<void> {
		this.copies.clear();
		for (const [id, e] of this.docs) {
			e.doc.destroy();
			await e.persistence.destroy();
			this.docs.delete(id);
		}
	}

	/** `timed` gates the open-path perf marks. Every other caller — `getDoc`
	 *  from the channel bridge, `applyRemoteUpdate` from the frame handler,
	 *  the state-vector helpers — runs on inbound TRAFFIC, not on an open, and
	 *  stamping there attributed a collaborator's edit to whatever open was
	 *  last seen for that note. Marks belong where they mean what they say. */
	private async entry(noteId: string, timed = false): Promise<Entry> {
		const id = this.docId(noteId);
		const cached = this.docs.get(id);
		if (cached) {
			if (timed) {
				crdtMark(noteId, "entry:warm");
			}
			await cached.ready;
			return cached;
		}
		if (timed) {
			crdtMark(noteId, "entry:cold");
		}
		const doc = new Y.Doc();
		const dbName = CRDT_IDB_PREFIX + id;
		// Write the name down BEFORE opening it: on a browser with no
		// indexedDB.databases() the logout wipe has no other way to find this
		// database, and a crash between open and register would strand plaintext
		// note content on disk (#873).
		rememberCrdtDb(dbName);
		const persistence = new IndexeddbPersistence(dbName, doc);
		const text = doc.getText("content");
		persistence.on("error", (err: unknown) => this.opts.onPersistError?.(noteId, err));
		// Single listener: local updates go to the channel; remote-origin updates
		// are skipped. No disk-flush listener — the web has no local file.
		doc.on("update", (update: Uint8Array, origin: unknown, _doc, { beforeState }) => {
			if (origin === REMOTE_ORIGIN) {
				return;
			}
			this.opts.onUpdate(id, update, origin, origin === persistence ? undefined : beforeState);
		});
		// y-indexeddb (9.0.12) never fires `synced` once destroy() runs, so a
		// bare whenSynced would hang every awaiter if the doc is closed mid-load.
		// Race it against the doc's "destroy" event (closeDoc/destroy call
		// doc.destroy() before persistence.destroy()) so awaiters ALWAYS resume.
		let isDestroyed = false;
		const destroyed = new Promise<void>((resolve) =>
			doc.on("destroy", () => {
				isDestroyed = true;
				resolve();
			}),
		);
		const ready: Promise<void> = Promise.race([loaded(persistence), destroyed]);
		const entry: Entry = { doc, persistence, text, ready, gen: 0 };
		entry.ready = ready.then(async () => {
			if (!isDestroyed) {
				entry.gen = await readGen(persistence);
			}
		});
		this.docs.set(id, entry);
		try {
			await entry.ready;
		} catch (err) {
			// Not kept: a doc without its stored text would pass for an empty note, and
			// the next caller opens the store again.
			if (this.docs.get(id) === entry) {
				this.docs.delete(id);
			}
			persistence.destroy().catch(() => undefined);
			doc.destroy();
			this.opts.onPersistError?.(noteId, err);
			throw err;
		}
		if (timed) {
			crdtMark(noteId, "idb:synced");
		}
		return entry;
	}
}
