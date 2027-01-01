#!/usr/bin/env python3
"""What Claude's directory refuses, checked before the files reach engram-app/skills."""

import json
import re
import struct
import tempfile
import unittest
from pathlib import Path

from build_skills_repo import SOURCE, build


class SkillsRepo(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.out = Path(temp.name)
        (self.out / "skills/gone").mkdir(parents=True)
        for kept in (".git", ".github"):
            (self.out / kept).mkdir()
        build(self.out)

    def json(self, path):
        return json.loads((self.out / path).read_text())

    def test_the_skills_are_the_same_and_a_deleted_one_goes_away(self):
        files = lambda top: {p.relative_to(top): p.read_bytes() for p in top.rglob("*") if p.is_file()}
        self.assertEqual(files(self.out / "skills"), files(SOURCE / "skills"))
        self.assertFalse((self.out / "skills/gone").exists())
        self.assertTrue((self.out / ".git").exists() and (self.out / ".github").exists())

    def test_the_manifest_has_what_the_directory_needs(self):
        manifest = self.json(".claude-plugin/plugin.json")
        self.assertRegex(manifest["name"], r"^[a-z0-9][a-z0-9-]{0,62}[a-z0-9]$")
        self.assertNotEqual(manifest["name"], "engram")
        self.assertTrue(manifest["description"])
        self.assertIn(manifest["author"]["name"], (self.out / "LICENSE").read_text())
        self.assertNotIn("engram", manifest["author"]["name"].lower())
        self.assertNotIn("version", manifest)
        self.assertTrue((self.out / "LICENSE").exists())
        icon = (self.out / ".claude-plugin/icon.png").read_bytes()
        width, height = struct.unpack(">II", icon[16:24])
        self.assertEqual(width, height)
        self.assertTrue(512 <= width <= 2048)

    def test_it_connects_to_the_same_server_over_https(self):
        listed = json.loads((SOURCE / "mcp.json").read_text())["mcpServers"]["engram"]
        self.assertEqual(self.json(".mcp.json"), {"mcpServers": {"engram": {"type": "http", "url": listed["url"]}}})
        self.assertTrue(listed["url"].startswith("https://"))

    def test_the_readme_names_every_skill_and_is_long_enough(self):
        readme = (self.out / "README.md").read_text()
        named = set(re.findall(r"^\| `([a-z-]+)` \|", readme, re.M))
        self.assertEqual(named, {p.name for p in (SOURCE / "skills").iterdir()})
        self.assertGreater(len(re.sub(r"```.*?```", "", readme, flags=re.S).split()), 40)


    def test_try_it_lists_the_starter_prompts(self):
        interface = json.loads((SOURCE / "plugin.json").read_text())["extensions"]["com.openai"]["interface"]
        section = (self.out / "README.md").read_text().split("## Try it")[1].split("\n## ")[0]
        self.assertEqual(re.findall(r'^- "(.*)"$', section, re.M), interface["defaultPrompt"])


if __name__ == "__main__":
    unittest.main()
