"""How a note splits into properties and text. Shared by the fake server and the checks."""
import re
import yaml


def split(text):
    """(properties, text, where the text starts). Broken properties count as text."""
    m = re.match(r"^---\n(.*?)\n---(?:\n|$)", text, re.S)
    try: fm = yaml.safe_load(m[1]) if m else None
    except yaml.YAMLError: fm = None
    return (fm, text[m.end():], m.end()) if isinstance(fm, dict) else ({}, text, 0)
