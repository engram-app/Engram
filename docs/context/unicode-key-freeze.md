# Unicode key freeze (Engram.Casefold)

Stored keys (name and path HMACs, link keys, frontmatter and type hmacs, vault slugs, normalized emails) are computed from folded text. Since the OTP 29 / Elixir 1.20 upgrade (#2767, first shipped in the release after 0.109.0) the runtime ships Unicode 17.0, but every key is still folded as Unicode 15.1 case mappings (Elixir 1.17) and 15.0 normalization (OTP 27).

- Fold with `Engram.Casefold.downcase/1` and `Engram.Casefold.normalize/2`, never `String.downcase/1` or `String.normalize/2`, for anything that is stored or compared as a key. A raw call gives a different key for names that hold code points assigned after 15.0/15.1, so old rows stop matching.
- Look up users by email with `Engram.Accounts.where_email/2`: it matches both `lower()` and the frozen fold.
- `Engram.CasefoldTest` checks every code point against Elixir 1.17.3 / OTP 27 output. `Engram.Notes.NoteKeysTest` pins the pair (`String.Unicode.version/0`, OTP release); bumping either fails it on purpose.
- The link-key stamp (`@link_keys_version` in `lib/engram/links.ex`) names Elixir's Unicode version, but `path_length` counts graphemes segmented by OTP (`:unicode_util`), so moving either pin needs a new stamp. A new stamp makes every attachment and note link key stale: reads stay exact but decrypt until the `BackfillLinkKeys` Oban backfill re-stamps them (about 940k rows in prod at the OTP 29 upgrade, not re-verified), so deploy it off-peak. The `*_link_keys_stale_index`es inline the version too and need a rebuild migration (`link_keys_index_test.exs` fails until then).
