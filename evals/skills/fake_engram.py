"""A fake Engram MCP server over stdio, for skill evals.

Keeps a vault in one JSON file and logs every call, so a test can compare the
notes before and after. Tool texts come from tools.json (the live tool list);
reply shapes and error wording copy the live server. Search is plain word
overlap, so it shows whether an AI searches, not how good Engram's search is.
"""
import hashlib, json, re, sys, uuid
import yaml

STATE, LOG, TOOLS = sys.argv[1:4]
LAG = {"search_indexing_starts_in_seconds": 2, "search_note": "search_notes sees this change once indexing starts, at least 2s from now; use read_notes to read it until then."}


class Err(Exception):
    def __init__(self, text, code="tool_error"):
        super().__init__(f"Error: {text}\n(Engram error code: {code})")


def h(t): return hashlib.sha256(t.encode()).hexdigest()
def folder(p): return p.rsplit("/", 1)[0] if "/" in p else ""
def title(p): return p.rsplit("/", 1)[-1].removesuffix(".md")


def split(text):
    m = re.match(r"^---\n(.*?)\n---\n?", text, re.S)
    if not m: return {}, text
    try: fm = yaml.safe_load(m[1])
    except yaml.YAMLError: fm = None
    return (fm, text[m.end():]) if isinstance(fm, dict) else ({}, text)


def join(fm, body):
    if not fm: return body.lstrip("\n")
    return "---\n" + yaml.safe_dump(fm, sort_keys=False, allow_unicode=True) + "---\n\n" + body.lstrip("\n")


def tags(text):
    t = split(text)[0].get("tags") or []
    return [str(x) for x in (t if isinstance(t, list) else [t])]


def words(t): return set(w for w in re.findall(r"[\w-]+", t.lower()) if len(w) > 2)


class Vault:
    def __init__(self):
        self.s = json.load(open(STATE))

    def save(self): json.dump(self.s, open(STATE, "w"), ensure_ascii=False, indent=1)

    def pick(self, a):
        want = a.get("vault_id")
        names = list(self.s["vaults"])
        if want is None:
            if len(names) == 1: return names[0], self.s["vaults"][names[0]]
            raise Err("You own several vaults, so vault_id is required. Call list_vaults to see them.", "vault_required")
        for n in names:
            if want.lower() in (n.lower(), self.vid(n)): return n, self.s["vaults"][n]
        raise Err(f"Vault not found or not accessible: {want}. Call list_vaults to see the vaults you can use.", "vault_not_found")

    @staticmethod
    def vid(n): return str(uuid.uuid5(uuid.NAMESPACE_DNS, n))

    def note(self, v, p):
        if p in v: return p
        if p + ".md" in v: return p + ".md"
        raise Err(f"Note not found: {p}", "note_not_found")

    def index(self, v, f):
        """The closest index at or above folder f, as the live replies show it."""
        while True:
            p = f"{f}/_index.md" if f else "_index.md"
            if p in v: return f"Index for {f or 'the vault'} ({p}):\n{v[p][:2000]}"
            if not f: return None
            f = folder(f)

    def with_index(self, v, path, reply):
        i = self.index(v, folder(path))
        if i and title(path) != "_index": reply["index"] = i
        return reply

    # Tools

    def list_vaults(self, a):
        return {"vaults": [{"id": self.vid(n), "is_default": i == 0, "name": n, "slug": n.lower().replace(" ", "-")} for i, n in enumerate(self.s["vaults"])]}

    def folders(self, v):
        out = set()
        for p in v:
            f = folder(p)
            while f: out.add(f); f = folder(f)
        return sorted(out)

    def list_folder(self, a):
        _, v = self.pick(a); f = (a.get("folder") or "").strip("/")
        all_f = self.folders(v)
        if f and f not in all_f: raise Err(f"Folder not found: {f}", "folder_not_found")
        subs = [x for x in all_f if (x.startswith(f + "/") if f else True) and (a.get("recursive") or folder(x) == f)]
        r = {"attachments": [], "folder": f, "folders": [{"path": x, "note_count": sum(folder(p) == x for p in v)} for x in subs],
             "next_cursor": None, "notes": [{"path": p, "tags": tags(t), "title": title(p)} for p, t in sorted(v.items()) if folder(p) == f], "truncated": False}
        i = self.index(v, f)
        if i: r["index"] = i
        return r

    def search_notes(self, a):
        many = len(self.s["vaults"]) > 1
        names = [self.pick(a)[0]] if a.get("vault_id") else list(self.s["vaults"])
        rows = []
        q = words(a.get("query") or "")
        for n in names:
            for p, t in self.s["vaults"][n].items():
                fm, body = split(t)
                f = (a.get("folder") or "").strip("/")
                if f and not (folder(p) == f or p.startswith(f + "/")): continue
                if any(x not in tags(t) for x in a.get("tags") or []): continue
                if a.get("type") and str(fm.get("type", "")).lower() != a["type"].lower(): continue
                if any(str(fm.get(x["key"])) != str(x.get("value")) for x in a.get("fields") or [] if x.get("op", "eq") == "eq"): continue
                day = str(fm.get("updated") or fm.get("date") or "2026-06-01")[:10]
                if a.get("updated_after", "")[:10] > day or a.get("updated_before", "9")[:10] < day: continue
                if a.get("created_after", "")[:10] > day or a.get("created_before", "9")[:10] < day: continue
                if not a.get("query"):
                    rows.append((day, n, p, t, body[:300], title(p))); continue
                if a.get("mode") == "keyword" and a["query"].strip('"').lower() in t.lower():
                    score = 9
                else: score = len(q & words(p)) * 2 + len(q & words(t))
                if score:
                    parts = re.split(r"\n(?=## )", body)
                    best = max(parts, key=lambda c: len(q & words(c)))
                    head = re.match(r"#+ (.*)", best.strip())
                    rows.append((score, n, p, t, best.strip()[:600], head[1] if head else title(p)))
        rows.sort(key=lambda r: r[0], reverse=True)
        out = []
        for i, (_, n, p, t, chunk, head) in enumerate(rows[: a.get("limit", 5)]):
            r = {"heading_path": head, "score": 1 / (i + 1), "source_path": p, "tags": tags(t), "text": chunk, "title": title(p)}
            if many: r.update(vault=n, vault_id=self.vid(n))
            out.append(r)
        return {"results": out}

    def read_notes(self, a):
        _, v = self.pick(a); out = []
        for p in a["paths"][:20]:
            try: p = self.note(v, p)
            except Err: out.append(f"Note not found: {p}"); continue
            t = v[p]; head = f"**Path:** {p}\n**Folder:** {folder(p)}\n"
            if a.get("outline"):
                out.append(head + "\n" + "\n".join(re.findall(r"^#+ .*$", t, re.M))); continue
            if a.get("section"):
                s = self.section(t, a["section"], None)
                out.append(head + "\n" + t[s[0]:s[2]] if s else f"Heading not found in {p}: {a['section']}."); continue
            extra = ""
            if a.get("include_links"):
                back = [x for x, y in v.items() if re.search(r"\[\[" + re.escape(title(p)) + r"[\]|#]", y) and x != p]
                extra = "\n\n**Backlinks:** " + (", ".join(back) or "none")
            out.append(head + f"**Content hash:** {h(t)}\n\n{t}{extra}")
        return "\n\n---\n\n".join(out)

    def put(self, v, p, t): v[p] = t

    def create_note(self, a):
        _, v = self.pick(a)
        f = (a.get("suggested_folder") or "").strip("/")
        if not f:
            score = lambda x: sum(len(words(a["title"] + " " + a["content"]) & words(t)) for p, t in v.items() if folder(p) == x) / (1 + sum(folder(p) == x for p in v))
            f = max(self.folders(v) or [""], key=score)
        p = f"{f}/{a['title']}.md" if f else f"{a['title']}.md"
        if p in v: raise Err(f"A note already exists at {p}, so nothing was written.", "path_conflict")
        self.put(v, p, a["content"])
        return self.with_index(v, p, {"content_hash": h(a["content"]), "path": p, **LAG})

    def check(self, a, p, v):
        if a.get("base_hash") and a["base_hash"] != h(v[p]):
            raise Err(f"{p} changed since you read it (base_hash no longer matches), so nothing was written. Call read_notes on it, apply your change to the content it returns, and retry with base_hash = the content_hash it returns. To change one section, use edit_note instead.", "version_conflict")

    def write_note(self, a):
        _, v = self.pick(a); p = a["path"] if a["path"].endswith(".md") else a["path"] + ".md"
        if p in v:
            if not a.get("base_hash"):
                raise Err(f"A note already exists at {p}, so nothing was written: replacing it needs a base_hash. Retry write_note with base_hash = the note's content_hash, from read_notes or from the write_note/create_note reply that made it. To change one section, use edit_note instead.", "version_conflict")
            self.check(a, p, v)
        self.put(v, p, a["content"])
        return self.with_index(v, p, {"content_hash": h(a["content"]), "path": p, **LAG})

    def append_to_note(self, a):
        _, v = self.pick(a); p = a["path"] if a["path"].endswith(".md") else a["path"] + ".md"
        made = p not in v
        if made: v[p] = f"# {title(p)}\n"
        else: self.check(a, p, v)
        fm = re.match(r"^---\n.*?\n---\n?", v[p], re.S)
        cut = fm.end() if fm else 0
        if a.get("position") == "start": v[p] = v[p][:cut] + a["text"] + "\n" + v[p][cut:]
        else: v[p] = v[p].rstrip("\n") + "\n" + a["text"] + "\n"
        return self.with_index(v, p, {"created": made, "path": p, **LAG}) if made else {"created": made, "path": p, **LAG}

    @staticmethod
    def section(t, heading, level):
        """(heading start, body start, end), smaller headings included."""
        for m in re.finditer(r"^(#{1,6}) (.*)$", t, re.M):
            if m[2].strip() == heading.strip().lstrip("# ") and level in (None, len(m[1])):
                n = re.search(r"^#{1,%d} " % len(m[1]), t[m.end():], re.M)
                return m.start(), m.end(), m.end() + n.start() if n else len(t)

    def edit_note(self, a):
        _, v = self.pick(a); p = self.note(v, a["path"]); self.check(a, p, v); t = v[p]; count = None
        if a["mode"] == "replace_text":
            n = t.count(a.get("find") or "\0")
            if not n: raise Err(f"Text not found in {p}")
            if a.get("expected_replacements") not in (None, n): raise Err(f"Expected {a['expected_replacements']} matches but found {n} in {p}, so nothing was written.")
            o = a.get("occurrence", 0); count = n if o == -1 else 1
            if o == -1: t = t.replace(a["find"], a.get("replace", ""))
            else:
                at = -1
                for _ in range(o + 1):
                    at = t.find(a["find"], at + 1)
                    if at < 0: raise Err(f"Occurrence {o} not found in {p}")
                t = t[:at] + a.get("replace", "") + t[at + len(a["find"]):]
        else:
            lv = a.get("level", 2); s = self.section(t, a.get("heading", ""), lv)
            if not s: raise Err(f"Heading not found: {'#' * lv} {a.get('heading')}", "heading_not_found")
            _, b, e = s; c = a.get("content", "").strip("\n")
            if a["mode"] == "replace_section": mid = f"\n\n{c}\n\n"
            elif a.get("position") == "start": mid = f"\n\n{c}\n" + t[b:e]
            else: mid = t[b:e].rstrip("\n") + f"\n{c}\n\n"
            t = (t[:b] + mid + t[e:]).rstrip("\n") + "\n"
        self.put(v, p, t)
        return {"heading": a.get("heading"), "mode": a["mode"], "path": p, "replacements": count, **LAG}

    def update_frontmatter(self, a):
        _, v = self.pick(a); p = self.note(v, a["path"]); self.check(a, p, v)
        named = [k for x in ("set", "add", "remove") for k in (a.get(x) or {})] + list(a.get("unset") or [])
        for k in named:
            if named.count(k) > 1: raise Err(f"{k} is named more than once; use one of set, unset, add or remove")
        fm, body = split(v[p]); fm = dict(fm)
        as_list = lambda k: (x if isinstance(x := fm.get(k) or [], list) else [x])
        fm.update(a.get("set") or {})
        for k, x in (a.get("add") or {}).items(): fm[k] = as_list(k) + [y for y in x if y not in as_list(k)]
        for k, x in (a.get("remove") or {}).items(): fm[k] = [y for y in as_list(k) if y not in x]
        for k in a.get("unset") or []: fm.pop(k, None)
        self.put(v, p, join(fm, body))
        return {"frontmatter": fm, "path": p, **LAG}

    def list_properties(self, a):
        _, v = self.pick(a); vals = {}
        for t in v.values():
            for k, x in split(t)[0].items():
                for y in x if isinstance(x, list) else [x]: vals.setdefault(k, {}).setdefault(str(y), 0); vals[k][str(y)] += 1
        top = lambda d: sorted(d.items(), key=lambda i: -i[1])
        return {"fields": [{"name": k, "kinds": ["string"], "list": k == "tags", "note_count": sum(k in split(t)[0] for t in v.values()), "number_range": None, "date_range": None, "values": [{"value": y, "count": c} for y, c in top(d)[:50]]} for k, d in vals.items()],
                "tags": [{"name": y, "count": c} for y, c in top(vals.get("tags", {}))], "next_cursor": None}

    def move_item(self, a):
        _, v = self.pick(a); out = []
        for src in a["paths"]:
            to = a["to"]; is_f = src.endswith("/") or (src not in v and src + ".md" not in v)
            try:
                if is_f:
                    f = src.strip("/"); hit = [p for p in v if p.startswith(f + "/")]
                    if not hit: raise Err(f"Folder not found: {f}", "folder_not_found")
                    base = to.strip("/") + ("/" + f.rsplit("/", 1)[-1] if to.endswith("/") else "")
                    pairs = [(p, base + p[len(f):]) for p in hit]; kind, end = "folder", base
                else:
                    p = self.note(v, src); end = to + p.rsplit("/", 1)[-1] if to.endswith("/") else (to if to.endswith(".md") else to + ".md")
                    pairs = [(p, end.lstrip("/"))]; kind, end = "note", end.lstrip("/")
                if any(n in v for _, n in pairs): raise Err(f"Path is taken: {end}", "path_conflict")
            except Err as e:
                out.append({"from": src, "to": to, "ok": False, "error": str(e).split("\n")[0][7:]}); continue
            for o, n in pairs:
                v[n] = v.pop(o)
                if title(o) != title(n):
                    for k in v: v[k] = re.sub(r"\[\[" + re.escape(title(o)) + r"(?=[\]|#])", lambda _: "[[" + title(n), v[k])
            out.append({"from": src, "kind": kind, "ok": True, "to": end})
        return {"results": out}

    def delete_item(self, a):
        n, v = self.pick(a); out = []; gone = {}
        for src in a["paths"]:
            hit = [p for p in v if p in (src, src + ".md")] or [p for p in v if p.startswith(src.strip("/") + "/")]
            is_f = bool(hit) and hit[0] not in (src, src + ".md")
            if is_f and not a.get("recursive"):
                out.append({"path": src, "ok": False, "kind": "folder", "error": "Folder is not empty; pass recursive: true to delete it with everything inside."}); continue
            for p in hit: gone[p] = v.pop(p)
            out.append({"path": src, "ok": True, "deleted": bool(hit), "kind": "folder" if is_f else "note"})
        op = str(uuid.uuid4()) if gone else None
        if gone: self.s.setdefault("trash", {})[op] = {"vault": n, "notes": gone}
        return {"delete_op_id": op, "restorable_until": "2027-06-01T00:00:00Z" if gone else None, "results": out}

    def restore_deleted(self, a):
        t = self.s.get("trash", {}).pop(a["op_id"], None)
        if not t: raise Err("Nothing to restore for that op_id.")
        v = self.s["vaults"][t["vault"]]
        for p, x in t["notes"].items(): v.setdefault(p, x)
        return {"notes": len(t["notes"]), "folders": 0, "attachments": 0, "skipped": [], **LAG}

    def setup_index(self, a):
        _, v = self.pick(a); f = (a.get("folder") or "").strip("/"); p = f"{f}/_index.md" if f else "_index.md"
        name = f or "The vault"; inside = {k: t for k, t in v.items() if k.startswith(f + "/") or not f}
        if p in v: idx = f"{name} has an index, {p}:\n{v[p]}"; nxt = f"NOTHING IS SAVED YET. Next:\n1. Compare the index with the facts above and draft only what should change.\n2. Show the user the change, ask, and STOP.\n3. When they agree, change it with edit_note."
        else:
            idx = f"{name} has NO index of its own. Without one, AI guesses where notes go and how they are written, and guesses differently each time. An index is a note at {p} that says, in the user's own way, what belongs here and how notes are named, tagged and formatted. It covers the folders below too."
            nxt = f"These steps are for the index. If the user asked to sort or move notes, use the facts above and skip them.\nNOTHING IS SAVED YET. Next:\n1. Read three to five of the notes, then draft {p}: what belongs here and what does not, how notes are named, tagged and formatted, and links to at most 10 key notes. Write it in the language of the notes. Write no rule the notes do not show, and do not list every note. With no notes yet, ask the user what belongs here.\n2. Show the user the whole draft, ask what to change, and STOP. Being asked to set up an index is not a yes to the draft.\n3. When they agree, save it with write_note at {p}. If you have no write_note, give the user the text to save."
        count = {}
        for t in inside.values():
            for x in tags(t): count[x] = count.get(x, 0) + 1
        over = f"**Overview of:** {name}\n\n**Notes here and below:** {len(inside)}\n\n**Tags:** " + ", ".join(f"{k} {c}" for k, c in sorted(count.items(), key=lambda i: -i[1])) + "\n\n**Folders:** " + (", ".join(x for x in self.folders(v) if x.startswith(f + "/") or not f) or "none") + "\n\n**Newest notes:**\n" + "\n".join(f"- {k}" for k in list(inside)[:20])
        return {"folder": f, "index": idx, "next": nxt, "overview": over}

    def send_feedback(self, a): return {"ok": True}
    def upload_attachment(self, a): raise Err("Uploads are off in this test vault.")
    def import_chat_files(self, a): raise Err("Uploads are off in this test vault.")


def main():
    tools = json.load(open(TOOLS))
    for line in sys.stdin:
        m = json.loads(line); mid, method = m.get("id"), m.get("method")
        if mid is None: continue
        r = {}
        if method == "initialize":
            r = {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "engram", "version": "eval"},
                 "instructions": "Engram is a personal knowledge base. Tools read and write notes in a vault; pass vault_id (a name or UUID) on every vault-scoped call."}
        elif method == "tools/list":
            r = {"tools": [{k: t[k] for k in ("name", "title", "description", "inputSchema", "annotations") if k in t} for t in tools]}
        elif method == "tools/call":
            name, args = m["params"]["name"], m["params"].get("arguments") or {}
            v = Vault(); bad = False
            try: out = getattr(v, name)(args); v.save()
            except Err as e: out, bad = str(e), True
            except (KeyError, TypeError, AttributeError) as e: out, bad = f"Error: invalid arguments ({e!r})\n(Engram error code: invalid_arguments)", True
            with open(LOG, "a") as f: f.write(json.dumps({"tool": name, "args": args, "error": bad}, ensure_ascii=False) + "\n")
            r = {"content": [{"type": "text", "text": out if isinstance(out, str) else json.dumps(out, ensure_ascii=False, default=str)}], "isError": bad}
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": r}), flush=True)


if __name__ == "__main__": main()
