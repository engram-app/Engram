#!/usr/bin/env python3
"""Build engram-app/skills: the skills, as a Claude plugin and for `npx skills add`.

    python3 scripts/build_skills_repo.py OUT

Everything comes from openai-plugin/, so each app gets the same skills and server
address. README.md is also the text of the listing in Claude's directory.
"""

import json
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "openai-plugin"
# Permanent: people install the plugin by this name. Plain `engram` is another
# publisher's plugin in Claude's directory.
NAME = "engram-ai-memory"
# The directory refuses "Engram" as an author too: Engram AI Inc is listed there.
PUBLISHER = "Rasbandit Software Solutions LLC"


def read_listing():
    listing = json.loads((SOURCE / "plugin.json").read_text())
    return listing, listing["extensions"]["com.openai"]["interface"]


def manifest():
    # No `version`: Claude then takes the commit as the version, so every change
    # reaches the people who installed it. A pinned one holds them on the old copy.
    listing, interface = read_listing()
    return {
        "name": NAME,
        "displayName": interface["displayName"],
        "description": listing["description"],
        "author": {**listing["author"], "name": PUBLISHER},
        "homepage": listing["homepage"],
        "repository": "https://github.com/engram-app/skills",
        "privacyPolicyUrl": interface["privacyPolicyURL"],
        "keywords": listing["keywords"],
    }


def readme():
    prompts = "\n".join(f'- "{prompt}"' for prompt in read_listing()[1]["defaultPrompt"])
    return (ROOT / "docs/skills-repo/README.md").read_text().replace("<!-- try-it -->", prompts)


def servers():
    listed = json.loads((SOURCE / "mcp.json").read_text())["mcpServers"]
    return {"mcpServers": {name: {"type": "http", "url": server["url"]} for name, server in listed.items()}}


def build(out):
    """Replaces what we own in `out`. Leaves .git and .github, which infra manages."""
    for name in ("skills", ".claude-plugin"):
        shutil.rmtree(out / name, ignore_errors=True)
    (out / ".claude-plugin").mkdir(parents=True)
    shutil.copytree(SOURCE / "skills", out / "skills")
    (out / "README.md").write_text(readme())
    shutil.copy(ROOT / "LICENSE", out)
    # The directory reads the icon only at the first submission.
    shutil.copy(ROOT / "docs/skills-repo/icon.png", out / ".claude-plugin")
    for path, data in ((".claude-plugin/plugin.json", manifest()), (".mcp.json", servers())):
        (out / path).write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    build(Path(sys.argv[1]))
