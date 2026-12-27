"""Why the plugin wrote conflict copies, recorded while it decides.

A leftover copy after a server delete (Engram-obsidian#885) cannot be explained
afterwards: the delete clears the note's row, id and doc. So the two engine
methods that decide are wrapped first, and only flags, counts and method names
are kept. Never note text or hashes: CI logs of this repo are public.
"""

from __future__ import annotations

import json

from helpers.cdp import ENGINE_PATH

_WATCH = f"""
(() => {{
    const e = {ENGINE_PATH};
    const ask = e.shouldKeepDriftCopy, write = e.writeDriftConflictCopy;
    if (typeof ask !== 'function' || typeof write !== 'function') return false;
    if (e.__copyReasons) return true;
    const seen = e.__copyReasons = [];
    const add = (x) => {{ if (seen.length < 50) seen.push(x); }};
    const t0 = performance.now();
    const probe = (f) => {{ try {{ return f() ?? null; }} catch (x) {{ return 'threw'; }} }};
    const state = (path, id, text) => {{
        const row = e.syncState?.get(path);
        return {{
            ms: Math.round(performance.now() - t0),
            row: !!row,
            hashed: !!row?.hash,
            seq: row?.seq ?? null,
            unconfirmed: !!row?.unconfirmed,
            unbanked: row?.unbanked ?? null,
            differs: probe(() => e.needsColdReconcile(path, text)),
            id: !!id,
            mapped: probe(() => e.noteIdMap.pathForId(id) === path),
            undelivered: probe(() => e.crdt.hasUndeliveredOps(id)),
            receipt: probe(() => e.crdt.hasCurrentDeliveryReceipt(id)),
            resident: probe(() => e.crdt.hasDoc(id)),
            newHere: probe(() => e.createdThisSession(path)),
            creating: probe(() => e.creatingPaths.has(path)),
            live: probe(() => e.isLiveBound(path)),
        }};
    }};
    e.shouldKeepDriftCopy = async function (path, text, id) {{
        const before = state(path, id, text);
        const keep = await ask.call(this, path, text, id);
        if (keep) add({{ asked: path, length: text.length, before, after: state(path, id, text) }});
        return keep;
    }};
    e.writeDriftConflictCopy = function (path, text, ...rest) {{
        const by = String(new Error().stack).split('\\n').slice(2, 9)
            .map((l) => (/at (?:async )?([\\w$.]+)/.exec(l) ?? [])[1] ?? '?');
        const id = e.noteIdMap?.get(path);
        add({{ wrote: path, length: text.length, by, now: state(path, id, text) }});
        return write.call(this, path, text, ...rest);
    }};
    return true;
}})()
"""


async def watch_copy_reasons(cdp) -> bool:
    """Record from here on. False when the plugin no longer has these methods."""
    return await cdp.evaluate(_WATCH) is True


async def copy_reasons(cdp) -> str:
    """What was recorded, one line each, for an assertion message."""
    raw = await cdp.evaluate(f"JSON.stringify({ENGINE_PATH}.__copyReasons ?? null)")
    seen = json.loads(raw) if isinstance(raw, str) else None
    if seen is None:
        return "copy reasons: not recorded"
    if not seen:
        return "copy reasons: none asked, none written"
    return "copy reasons:\n" + "\n".join(json.dumps(s) for s in seen)


async def stop_watching(cdp) -> None:
    """Take the wrappers off: later tests share this Obsidian."""
    names = "shouldKeepDriftCopy writeDriftConflictCopy __copyReasons"
    await cdp.evaluate(f"'{names}'.split(' ').forEach((k) => delete {ENGINE_PATH}[k])")
