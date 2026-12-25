#!/usr/bin/env python3
"""Fails if mcp-tools.json differs from a fresh `mix engram.mcp.tools_json <file>`. Used by CI and .githooks/pre-push."""
import difflib
import json
import sys

committed, generated = (json.load(open(path)) for path in ("mcp-tools.json", sys.argv[1]))
if committed != generated:
    old, new = (json.dumps(x, indent=2, sort_keys=True).splitlines(keepends=True) for x in (committed, generated))
    print("".join(difflib.unified_diff(old, new, "mcp-tools.json", "generated")))
    print("::error::mcp-tools.json is stale. Run: mix engram.mcp.tools_json")
    sys.exit(1)
