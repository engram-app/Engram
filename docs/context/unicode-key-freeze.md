# Unicode key freeze (Engram.Casefold)

Stored keys (name and path HMACs, link keys, frontmatter and type hmacs, vault slugs, normalized emails) are computed from folded text. Since the OTP 29 / Elixir 1.20 upgrade (0.110.0) the runtime ships Unicode 17.0, but every key is still folded as Unicode 15.1 case mappings (Elixir 1.17) and 15.0 normalization (OTP 27).

- Fold with `Engram.Casefold.downcase/1` and `Engram.Casefold.normalize/2`, never `String.downcase/1` or `String.normalize/2`, for anything that is stored or compared as a key. A raw call gives a different key for names that hold code points assigned after 15.0/15.1, so old rows stop matching.
- Look up users by email with `Engram.Accounts.where_email/2`: it matches both `lower()` and the frozen fold.
- `Engram.CasefoldTest` checks every code point against Elixir 1.17.3 / OTP 27 output. A test pins `String.Unicode.version/0` to the OTP release; bumping OTP fails it on purpose.
- Grapheme lengths come from OTP, not Elixir, so the link-key stamp (`@link_keys_version` in `lib/engram/links.ex`) follows the Unicode version. A Unicode bump re-stamps every attachment and note link lazily (about 940k rows in prod at 0.110.0): deploy it off-peak.
