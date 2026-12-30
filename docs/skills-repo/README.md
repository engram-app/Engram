# Engram skills

Skills that teach an AI app to work well with your [Engram](https://engram.page) notes.

## Install

1. Connect Engram to your AI app. Its MCP address is `https://mcp.engram.page`, and the [docs](https://engram.page/docs) have the steps for each app.
2. Add the skills:

```bash
npx skills add engram-app/skills
```

In ChatGPT, the Engram plugin brings the skills with it.

## What is in here

| Skill | What it does |
|---|---|
| `get-started` | Checks the connection and shows what Engram can do |
| `save` | Saves to the right note without overwriting or duplicating |
| `recall` | Answers from your notes and names the ones it used |
| `organize` | Drafts an index note that says what belongs in a folder |
| `tidy` | Checks a folder against its index and fixes what you pick |
| `make-a-template` | Turns notes that look alike into a template |
| `make-a-skill` | Writes a skill for a job you repeat |
| `bring-skills-in` | Copies skills you already have into Engram |

## Changes

This repository is a copy. The source is [`openai-plugin/skills`](https://github.com/engram-app/Engram/tree/main/openai-plugin/skills) in the Engram repository, and each change there replaces what is here. Open issues and pull requests there.

## License

These files are under the terms in [LICENSE](LICENSE). Organizations above its Small Business threshold need the [commercial license](https://github.com/engram-app/Engram/blob/main/LICENSE-COMMERCIAL.md).
