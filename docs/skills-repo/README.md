# Engram AI Memory

Engram is AI memory you can read and edit. It keeps what you save as plain markdown notes, and you can open the same notes in Obsidian, in the Engram web app or on your phone. This plugin connects Claude to your notes and adds six skills for keeping them in order.

You need an [Engram](https://engram.page) account. Add the plugin, connect **Engram** under Connectors and sign in.

## Try it

<!-- try-it -->

## Skills

| Skill | What it does |
|---|---|
| `get-started` | Checks the connection and shows what Engram can do |
| `save` | Saves to the right note without overwriting or duplicating |
| `organize` | Checks a folder against its index, merges duplicates, and changes only what you pick |
| `make-a-template` | Turns notes that look alike into a template |
| `make-a-skill` | Writes a skill for a job you repeat, as a note you can edit |
| `bring-skills-in` | Copies skills you already have into Engram, one list for you to pick from |

## What it can reach

- **Your Engram notes.** Claude searches, reads, writes, moves and deletes notes, and adds files you choose to upload, through `https://mcp.engram.page`, in the vaults you allow when you sign in. Deleted notes go to a trash you can restore from for a limited time.
- **Skill files on your computer, only with `bring-skills-in`.** When you ask for it, and the app can read local files, Claude looks in skill folders such as `~/.claude/skills`. It shows you a list and copies only the ones you pick to your Engram account. The skill tells Claude to leave passwords and keys out.
- **The Engram team, only for feedback.** When you ask, or an Engram tool fell short, Claude can send us a short message. It is told never to include your notes or personal data.

The plugin has no scripts and no hooks. What you save is stored in your Engram account, encrypted at rest. You can revoke access from your account at any time. See the [privacy policy](https://engram.page/privacy).

## Help

[Setup for each app](https://engram.page/docs/mcp), [every tool explained](https://engram.page/docs/mcp/tools), and [support](https://engram.page/support).

## Other AI apps

Connect `https://mcp.engram.page` in the app, then add the skills:

```bash
npx skills add engram-app/skills
```

## Changes

This repository is a copy. The source is [`openai-plugin/skills`](https://github.com/engram-app/Engram/tree/main/openai-plugin/skills) in the Engram repository, and each change there replaces what is here. Open issues and pull requests there.

## License

These files are under the terms in [LICENSE](LICENSE). Organizations above its Small Business threshold need the [commercial license](https://github.com/engram-app/Engram/blob/main/LICENSE-COMMERCIAL.md).
