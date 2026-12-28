import { isMap, isScalar, parseDocument } from "yaml";
import type * as Y from "yjs";
import { buildAliases, canonicalKey, type KeyCatalog } from "@/i18n/frontmatter-keys";
import { LOCALES, type Locale } from "@/i18n/locales";
import type { MsgKey } from "@/i18n/ui-text";
import { isMember } from "@/lib/is-member";
import { msg } from "../i18n/msg";
import type { FrontmatterEmit } from "../lib/engram-core";
import { coerceValue, PROPERTY_TYPES, type PropertyType } from "../viewer/property-types";
import { keyText, type ParsedFrontmatter, parseFrontmatter, uniqueKeys } from "./frontmatter-codec";

const EMPTY_DEFAULT: Record<PropertyType, unknown> = {
	text: "",
	list: [],
	number: null,
	checkbox: false,
	date: "",
	datetime: "",
};

/** Every index `key` holds in the order, highest first, ready to delete. */
function positionsOf(order: Y.Array<string>, key: string): number[] {
	return order
		.toArray()
		.flatMap((k, i) => (k === key ? [i] : []))
		.reverse();
}

/**
 * The one way to write a property's value (a JSON string). Every reader writes a
 * key's raw span in place of its value, so the span goes in the same
 * transaction: left behind, it silently reverts the edit (#1932). Clearing a
 * span writes the value even when it is the same: an undo tells its own edits
 * from another device's by the value it changed (`dropStaleSpans`).
 */
function putValue(doc: Y.Doc, key: string, encoded: string): void {
	const { values } = frontmatterMaps(doc);
	const raws = rawMap(doc);
	doc.transact(() => {
		const held = raws.has(key);
		if (held || values.get(key) !== encoded) {
			values.set(key, encoded);
		}
		if (held) {
			raws.delete(key);
		}
	});
}

/** The one way to drop a property's value, with its span: a span left behind
 *  would keep the name taken. */
function dropValue(doc: Y.Doc, key: string): void {
	doc.transact(() => {
		frontmatterMaps(doc).values.delete(key);
		rawMap(doc).delete(key);
	});
}

/**
 * Is the raw span all this key holds? Its row then shows an empty field. An
 * empty value beside a span counts too: older web clients wrote one on a type
 * change, and a cleared number field is `null`. Replacing the span with it would
 * lose the text.
 */
function holdsOnlyRaw(doc: Y.Doc, key: string): boolean {
	const value = frontmatterMaps(doc).values.get(key);
	return (
		rawMap(doc).has(key) &&
		(value === undefined ||
			value === "null" ||
			PROPERTY_TYPES.some((type) => value === JSON.stringify(coerceValue(undefined, type))))
	);
}

/** `to` as a YAML key, spelled by the shared writer (engram_core's
 *  `frontmatter_emit`), which quotes what some reader takes for more than text
 *  (`on`, `2024`). Always quoted while that writer is not loaded. */
function spellKey(to: string, emit: FrontmatterEmit | null): string {
	const rest = ": 0\n";
	const line = emit?.([to], { [to]: "0" });
	return line?.endsWith(rest) ? line.slice(0, -rest.length) : JSON.stringify(to);
}

/** The scalar key node of a span that is exactly one property, else null. */
function spanKey(span: string) {
	const { contents, errors } = parseDocument(span, { intAsBigInt: true });
	const only = isMap(contents) && contents.items.length === 1 ? contents.items[0]?.key : null;
	return errors.length === 0 && isScalar(only) ? only : null;
}

/**
 * A raw span under another name: only the key's own characters change, every
 * other byte is copied. Null when the key cannot be found for certain (the span
 * is not readable YAML, or spells another name).
 */
function respellSpan(
	span: string,
	from: string,
	to: string,
	emit: FrontmatterEmit | null,
): string | null {
	const key = spanKey(span);
	if (!key?.range || keyText(key) !== from) {
		return null;
	}
	const [start, end] = key.range;
	const next = span.slice(0, start) + spellKey(to, emit) + span.slice(end);
	return keyText(spanKey(next)) === to ? next : null;
}

/** The order after an edit: the text's own when the user changed it, minus
 *  keys gone from the doc, plus keys that arrived since `base`. */
function nextOrder(
	current: string[],
	parsed: ParsedFrontmatter,
	base: ParsedFrontmatter | null,
	live: (key: string) => boolean,
): string[] {
	if (base === null) {
		return parsed.order;
	}
	if (
		base.order.length === parsed.order.length &&
		base.order.every((k, i) => k === parsed.order[i])
	) {
		return current;
	}
	const known = new Set([...parsed.order, ...base.order]);
	return [...parsed.order.filter(live), ...current.filter((k) => !known.has(k))];
}

// The named fields' localized key names (translategemma, locale/keys/*.json): the
// same catalogs the backend's KeyAliases reads, so `種類` is `type` on both sides.
const KEY_CATALOGS: Partial<Record<Locale, KeyCatalog>> = Object.fromEntries(
	Object.entries(
		import.meta.glob<KeyCatalog>(
			["../i18n/locale/keys/*.json", "!../i18n/locale/keys/state.json"],
			{
				eager: true,
				import: "default",
			},
		),
	).flatMap(([path, catalog]) => {
		const code = path.slice(path.lastIndexOf("/") + 1, -".json".length);
		return isMember(LOCALES, code) ? [[code, catalog]] : [];
	}),
);
const KEY_ALIASES = buildAliases(KEY_CATALOGS, LOCALES);

// The fields Engram READS rather than merely stores, and what each one buys
// you -- the source for the field highlight and the `?` panel beside the
// Properties heading. Spec 3.3b (flat schema): our own FLAT keys, each a
// typed search filter (`filterable`), plus `description`, which is embedded
// but not a filter. `Engram.Notes.FlatFields` and `OkfFields` read them.
//
// The aliases are not cosmetic: the backend reads OKF's names too (`date` for
// created, `modified`/`timestamp`/`generated.at` for updated, `resource` for
// source ...), and the flat key wins when a note has both. Listing only the
// flat names would tell the user an aliased note is not indexed. Nested
// aliases (`generated.at`, `verified[].by`) cannot be edited as a property
// here or in Obsidian; only a raw edit, MCP or an AI writes them.
// What the backend can actually read out of a date field. `parse_datetime/1`
// tries DateTime.from_iso8601 then Date.from_iso8601 and nothing else, so a
// plain date works and a datetime works ONLY with an offset. Notably the
// `datetime-local` picker emits `2026-08-29T14:30` -- no seconds, no offset --
// which neither accepts.
const OKF_DATE_RE = /^\d{4}-\d{2}-\d{2}$/;
const OKF_DATETIME_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/;

export const OKF_FIELD_HELP: ReadonlyArray<{
	key: string;
	aliases: readonly string[];
	expects: readonly PropertyType[];
	expectsLabel: MsgKey;
	what: MsgKey;
	/** A typed search filter once the v5 payload format is on (spec 3.3b).
	 *  Data only: the panel claims no filter until search has one (#2083). */
	filterable?: true;
}> = [
	{
		key: "type",
		aliases: [],
		expects: ["text"],
		expectsLabel: msg("text"),
		what: msg("What kind of note this is. Search can filter on it."),
		filterable: true,
	},
	{
		key: "tags",
		aliases: [],
		// A bare `tags: work` is indexed too -- the scanner is a regex over the
		// raw line, not a list parser -- so "text" belongs here.
		expects: ["list", "text"],
		expectsLabel: msg("a list, or one name"),
		what: msg("Topics. Browsable and searchable across the vault."),
		filterable: true,
	},
	{
		key: "status",
		aliases: [],
		expects: ["text"],
		expectsLabel: msg("text"),
		what: msg("Where the note stands, such as draft or stable."),
		filterable: true,
	},
	{
		key: "author",
		aliases: ["generated.by"],
		expects: ["text"],
		expectsLabel: msg("text"),
		what: msg("Who wrote the note, a person or an agent."),
		filterable: true,
	},
	{
		key: "reviewed_by",
		aliases: ["verified[].by"],
		expects: ["text"],
		expectsLabel: msg("text"),
		what: msg("Who last checked the note."),
		filterable: true,
	},
	{
		key: "source",
		aliases: ["resource", "sources[]"],
		expects: ["list", "text"],
		expectsLabel: msg("a list, or one name"),
		what: msg("What the note is based on, usually a URL."),
		filterable: true,
	},
	{
		key: "project",
		aliases: [],
		expects: ["text"],
		expectsLabel: msg("text"),
		what: msg("The project the note belongs to."),
		filterable: true,
	},
	{
		key: "created",
		aliases: ["date"],
		expects: ["date", "datetime"],
		expectsLabel: msg("a date (YYYY-MM-DD)"),
		what: msg("When the note came into being."),
		filterable: true,
	},
	{
		key: "updated",
		aliases: ["modified", "timestamp", "generated.at"],
		expects: ["date", "datetime"],
		expectsLabel: msg("a date (YYYY-MM-DD)"),
		what: msg("When it last changed."),
		filterable: true,
	},
	{
		key: "reviewed",
		aliases: ["verified[].at"],
		expects: ["date", "datetime"],
		expectsLabel: msg("a date (YYYY-MM-DD)"),
		what: msg("When it was last checked."),
		filterable: true,
	},
	{
		key: "expires",
		aliases: ["stale_after"],
		expects: ["date", "datetime"],
		expectsLabel: msg("a date (YYYY-MM-DD)"),
		what: msg("When the note goes out of date."),
		filterable: true,
	},
	{
		key: "due",
		aliases: [],
		expects: ["date", "datetime"],
		expectsLabel: msg("a date (YYYY-MM-DD)"),
		what: msg("When the work in the note is due."),
		filterable: true,
	},
	{
		key: "priority",
		aliases: [],
		expects: ["number"],
		expectsLabel: msg("a number"),
		what: msg("How much the note matters, as a number."),
		filterable: true,
	},
	{
		key: "description",
		aliases: [],
		expects: ["text"],
		expectsLabel: msg("text"),
		what: msg("A one-line summary of the note."),
	},
];

/** A named field's key name in `locale` (`種類` for `type` in ja), only when it
 *  resolves back to that field (a word two fields share is dropped); undefined
 *  otherwise, so the caller shows the English key alone. */
export function fieldKeyLabel(key: string, locale: Locale): string | undefined {
	const local = KEY_CATALOGS[locale]?.[key];
	const name = Array.isArray(local) ? local[0] : local;
	return typeof name === "string" && canonicalKey(name, KEY_ALIASES) === key ? name : undefined;
}

/** The flat key an alias stands for; `undefined` for a flat key or an unknown name. */
export function okfAliasOf(name: string): string | undefined {
	return OKF_FIELD_HELP.find((f) => f.aliases.includes(name))?.key;
}

/** A nested OKF alias (`generated.at`, `verified[].by`): not editable as a property. */
export function isNestedAlias(name: string): boolean {
	return name.includes(".") || name.endsWith("[]");
}

export const CONTENT_KEY = "content";
export const FRONTMATTER_KEY = "frontmatter";
export const ORDER_KEY = "frontmatter_order";
export const TYPES_KEY = "frontmatter_types";

export interface FrontmatterMaps {
	values: Y.Map<string>;
	order: Y.Array<string>;
	types: Y.Map<string>;
}

export function frontmatterMaps(doc: Y.Doc): FrontmatterMaps {
	return {
		values: doc.getMap<string>(FRONTMATTER_KEY),
		order: doc.getArray<string>(ORDER_KEY),
		types: doc.getMap<string>(TYPES_KEY),
	};
}

/** The doc's key order, each key once at its first position (`uniqueKeys`). */
export function keyOrder(doc: Y.Doc): string[] {
	return uniqueKeys(frontmatterMaps(doc).order.toArray());
}

export interface PropertyRow {
	key: string;
	value: unknown;
	typeOverride: string | null;
}

export function readRows(doc: Y.Doc): PropertyRow[] {
	const { values, types } = frontmatterMaps(doc);
	return keyOrder(doc).map((key) => {
		const raw = values.get(key);
		let value: unknown = raw;
		if (typeof raw === "string") {
			try {
				value = JSON.parse(raw);
			} catch {
				value = raw;
			}
		}
		return { key, value, typeOverride: types.get(key) ?? null };
	});
}

export function setValue(doc: Y.Doc, key: string, value: unknown): void {
	putValue(doc, key, JSON.stringify(value));
}

/**
 * Is this name already spoken for?
 *
 * Checking `values` alone is NOT enough: a DEGRADED key — one whose YAML we
 * could not model, kept verbatim — lives in `order` and the raw map and
 * deliberately never appears in `values`. Waving one of those through puts the
 * name in `order` twice, and since the emitter gives raws precedence the
 * other property's value stops being emitted at all. That corruption then
 * materialises and syncs out to the vault.
 */
export function isTaken(doc: Y.Doc, key: string): boolean {
	return frontmatterMaps(doc).values.has(key) || rawMap(doc).has(key);
}

export function addKey(doc: Y.Doc, key: string, type: PropertyType): boolean {
	const trimmed = key.trim();
	if (trimmed === "") {
		return false;
	}
	const { order, types } = frontmatterMaps(doc);
	if (isTaken(doc, trimmed)) {
		return false;
	}
	doc.transact(() => {
		putValue(doc, trimmed, JSON.stringify(EMPTY_DEFAULT[type]));
		types.set(trimmed, type);
		order.push([trimmed]);
	});
	return true;
}

export function removeKey(doc: Y.Doc, key: string): void {
	const { order, types } = frontmatterMaps(doc);
	doc.transact(() => {
		dropValue(doc, key);
		types.delete(key);
		for (const i of positionsOf(order, key)) {
			order.delete(i, 1);
		}
	});
}

/**
 * Rename a property, keeping its value, its type and where it sits.
 *
 * Deliberately NOT removeKey + addKey: that would drop the value and push the
 * property to the end of the order, so renaming a key would silently reshuffle
 * the frontmatter. One transaction, so peers never observe the old and new
 * names at once.
 *
 * A key that holds only a raw span keeps its text: the span spells the name
 * itself, so that is rewritten in it (`respellSpan`), or the rename is refused.
 * `emit` spells that name; null when it is not loaded.
 */
export function renameKey(
	doc: Y.Doc,
	from: string,
	to: string,
	emit: FrontmatterEmit | null,
): boolean {
	const trimmed = to.trim();
	const { values, order, types } = frontmatterMaps(doc);
	const value = values.get(from);
	const held = holdsOnlyRaw(doc, from) ? rawMap(doc).get(from) : undefined;
	const span = held === undefined ? null : respellSpan(held, from, trimmed, emit);
	if (
		trimmed === "" ||
		trimmed === from ||
		(held === undefined ? value === undefined : span === null) ||
		isTaken(doc, trimmed)
	) {
		return false;
	}
	doc.transact(() => {
		const type = types.get(from);
		if (value !== undefined) {
			putValue(doc, trimmed, value);
		}
		if (span !== null) {
			rawMap(doc).set(trimmed, span);
		}
		if (type !== undefined) {
			types.set(trimmed, type);
		}
		dropValue(doc, from);
		types.delete(from);
		// Every copy goes; the new name takes the first one's place.
		const at = positionsOf(order, from);
		for (const i of at) {
			order.delete(i, 1);
		}
		const first = at.at(-1);
		if (first === undefined) {
			order.push([trimmed]);
		} else {
			order.insert(first, [trimmed]);
		}
	});
	return true;
}

/** Choose a property's type and coerce its value to it. A key that holds only a
 *  raw span has no value to coerce, so its text stays until one is typed. */
export function setType(doc: Y.Doc, key: string, type: PropertyType): void {
	const { types } = frontmatterMaps(doc);
	const rows = readRows(doc);
	const row = rows.find((r) => r.key === key);
	doc.transact(() => {
		types.set(key, type);
		if (row && !holdsOnlyRaw(doc, key)) {
			putValue(doc, key, JSON.stringify(coerceValue(row.value, type)));
		}
	});
}

export const RAW_FRONTMATTER_KEY = "frontmatter_raw";

export function rawMap(doc: Y.Doc): Y.Map<string> {
	return doc.getMap<string>(RAW_FRONTMATTER_KEY);
}

export function readRaws(doc: Y.Doc): Record<string, string> {
	const out: Record<string, string> = {};
	rawMap(doc).forEach((v, k) => {
		out[k] = v;
	});
	return out;
}

/** Emit the frontmatter block (inner YAML, no fences) from the live maps. */
export function emitFrontmatterText(doc: Y.Doc, emit: FrontmatterEmit): string {
	const { values } = frontmatterMaps(doc);
	const valuesRec: Record<string, string> = {};
	values.forEach((v, k) => {
		valuesRec[k] = v;
	});
	return emit(keyOrder(doc), valuesRec, readRaws(doc));
}

/**
 * The emitted block read back: what an edit of that text starts from. When one
 * degraded span is no YAML the block cannot be read whole, so each property is
 * read alone; an unreadable one gets "" (never JSON), so fixing it is a change.
 */
export function readEmitted(doc: Y.Doc, emit: FrontmatterEmit): ParsedFrontmatter {
	const whole = parseFrontmatter(emitFrontmatterText(doc, emit), emit);
	if (whole !== null) {
		return whole;
	}
	const { values } = frontmatterMaps(doc);
	const raws = rawMap(doc);
	const entries = keyOrder(doc).flatMap((key): [string, string][] => {
		const value = values.get(key);
		const raw = raws.get(key);
		const block = emit(
			[key],
			value === undefined ? {} : { [key]: value },
			raw === undefined ? {} : { [key]: raw },
		);
		const one = parseFrontmatter(block, emit);
		return one === null ? [[key, ""]] : Object.entries(one.values);
	});
	return { order: entries.map(([key]) => key), values: Object.fromEntries(entries) };
}

/**
 * Apply a parsed frontmatter block to the Y.Map with a MINIMAL per-key diff, in
 * one transaction. `parsed.values` are JSON strings (from parseFrontmatter) and
 * are stored as-is, do NOT re-JSON.stringify.
 *
 * `base` is the block the text was edited from. A key that reads the same in
 * both was not touched: its stored value stays (reading the emitted text back
 * can change it: the text ".5" is written plain and reads as a number), and a
 * property another client changed, added or removed meanwhile is not undone.
 * For the same reason a value with no order entry is never taken for removed: it
 * is in no `base`, and is often the last copy of a dropped property (Engram#3139).
 * Null when there is no base: every key counts as touched.
 *
 * Keys held in frontmatter_raw are preserved unless touched. Types are left to the pills.
 */
export function applyParsedFrontmatter(
	doc: Y.Doc,
	parsed: ParsedFrontmatter,
	base: ParsedFrontmatter | null = null,
): void {
	const { values, order } = frontmatterMaps(doc);
	const raws = rawMap(doc);
	doc.transact(() => {
		for (const [key, next] of Object.entries(parsed.values)) {
			const touched = !(base && Object.hasOwn(base.values, key) && base.values[key] === next);
			if (touched) {
				putValue(doc, key, next);
			}
		}
		const removed = (key: string) =>
			!Object.hasOwn(parsed.values, key) && (base === null || Object.hasOwn(base.values, key));
		for (const key of [...values.keys(), ...raws.keys()]) {
			// With a base the user saw the degraded key and took it out.
			if (removed(key) && (base !== null || !raws.has(key))) {
				dropValue(doc, key);
			}
		}
		// Compared as readers see it: a duplicate alone is not a change to write.
		const current = keyOrder(doc);
		const next = nextOrder(current, parsed, base, (key) => values.has(key) || raws.has(key));
		if (current.length !== next.length || current.some((k, i) => k !== next[i])) {
			order.delete(0, order.length);
			if (next.length > 0) {
				order.insert(0, next);
			}
		}
	});
}

/** Would the backend actually index this property as the field it is named for?
 *
 *  Not "is the key spelled right" and not "does the widget render it as the
 *  right type". Both of those were tried and both lied:
 *
 *    - matching the key case-INSENSITIVELY once highlighted `Type:`, which the
 *      backend then read literally. It now folds a named field's key (NFKC, lower
 *      case, localized names: `KeyAliases`), so this does the same through
 *      `canonicalKey`; `tags` and the OKF aliases still match as written.
 *    - trusting the rendered type highlighted `created` holding the
 *      datetime-local picker's own output, which `parse_datetime/1` rejects,
 *      and left `tags: work` muted even though the tag scanner does index an
 *      inline scalar.
 *    - and an EMPTY value highlighted from the moment a key was added, though
 *      `string_field/1` refuses "" outright.
 *
 *  So this asks the same questions the backend asks, on the value. Getting it
 *  wrong in the generous direction is the worse failure: the whole point is
 *  that a mismatch is silently unindexed, and a highlight that over-promises
 *  removes the only signal the user gets. */
export function isOkfMatch(key: string, type: PropertyType, value: unknown): boolean {
	const name = canonicalKey(key, KEY_ALIASES) ?? key;
	const field = OKF_FIELD_HELP.find((f) => f.key === name || f.aliases.includes(name));
	if (field === undefined || !field.expects.includes(type)) {
		return false;
	}
	if (field.expects.includes("number")) {
		return typeof value === "number" && Number.isFinite(value);
	}
	if (field.key === "tags" || field.key === "source") {
		// `helpers.ex` accepts a YAML list AND a bare inline scalar, so both index.
		if (Array.isArray(value)) {
			return value.some((v) => String(v).trim() !== "");
		}
		return typeof value === "string" && value.trim() !== "";
	}
	if (field.expects.includes("date")) {
		return typeof value === "string" && (OKF_DATE_RE.test(value) || OKF_DATETIME_RE.test(value));
	}
	// type / description / resource: `string_field/1` takes a non-empty binary.
	return typeof value === "string" && value !== "";
}
