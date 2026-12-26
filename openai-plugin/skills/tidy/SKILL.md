---
name: tidy
description: Checks the notes in one folder against its index and fixes the ones the user picks, such as names, tags, properties and notes in the wrong place. Use when the user asks to tidy, clean up, sort or standardize a folder or a group of notes.
---

# Tidy a folder

One folder at a time. Change nothing the user has not picked.

## 1. Find the rules

Call `list_folder` on the folder. Its index, `_index.md`, says what belongs there and how notes are written. If the reply does not show one, look for `_index.md` in the folder and in each folder above it. The closest one wins.

**With no index there is nothing to tidy against.** Say so and offer to draft a short one first: what belongs here, how notes are named, which tags and properties they carry. Base it on what most of the notes already do, show it, and save it with `write_note` after a yes.

## 2. Compare

Check the names in the list first. Then open notes with `read_notes`, up to 20 in one call. In a large folder start with the newest, and say how many you checked.

Look for:

- names that do not follow the rule
- missing or differently spelled tags and properties
- notes that belong in another folder
- two notes on the same thing
- notes that miss the headings the index or its format note asks for

## 3. Show a list, then wait

One line per note: what is off and what you would change. Put the ones you are unsure about in their own group. Ask which to fix.

If many notes break the same rule, the rule may be wrong. Offer to change the index instead.

## 4. Fix what the user picked

| Fix | Tool |
|---|---|
| Name or folder | `move_item`, which also updates links to the note |
| Tags and properties | `update_frontmatter` |
| Headings or text | `edit_note` |

- To respell a tag, give the note's full new list of tags in `set`.
- Do one note first and show the result. Then do the rest in small groups.
- Two notes on the same thing: show both and ask which one stays. Copy over what the other has and the user wants to keep before you delete it.
- Never drop or rewrite the user's text to make a note fit.

## 5. Report

Say how many notes you changed, how many you left alone and why. If five or more notes are the same kind but written differently, offer to make a template for them.
