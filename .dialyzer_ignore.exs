[
  # AAD helpers — `aad_for_row/3`, `aad_for_qdrant/3`, `aad_for_wrapped_dek/1` are
  # intentionally specced as `binary()` so callers don't depend on the exact byte
  # layout. Dialyzer's success typing (with the `:underspecs` flag) infers tighter
  # `<<_::N, _::_*8>>` shapes from the literal-string concatenation, but narrowing
  # the spec would leak implementation details to call sites and make any
  # caller-side `binary()` parameter type fail to match.
  # `aad_prefix/2` (the shared head of the v2 AAD, #1872) is the same case.
  # NO line numbers: dialyxir line-matches the `@spec`, and the pins at 86/95
  # broke as soon as `aad_prefix/2` was added above them. Instead each entry is
  # (file, exact short description), which names the function, so a new
  # `contract_supertype` anywhere else in crypto.ex still fails the gate.
  {"lib/engram/crypto.ex",
   "Type specification for aad_prefix is a supertype of the success typing."},
  {"lib/engram/crypto.ex",
   "Type specification for aad_for_qdrant is a supertype of the success typing."},
  {"lib/engram/crypto.ex",
   "Type specification for aad_for_wrapped_dek is a supertype of the success typing."},

  # `identify_from_blob/1` is intentionally specced as `term()` because callers
  # pass values straight from DB columns (which may be nil) or from arbitrary
  # external input — the function gracefully handles every shape via the
  # `_other` catch-all clause. Dialyzer's success typing infers a narrower
  # binary-shape union from the leading three pattern matches, but the spec
  # has to remain `term()` so future callers don't fail type-check at the
  # boundary. Same pattern as the AAD helpers above.
  {"lib/engram/crypto/key_provider.ex", :contract_supertype, 71},

  # `Links.backlinks_limit/0` is intentionally specced as `pos_integer()`
  # rather than the literal `200` dialyzer infers from the current
  # `@backlinks_limit` value — the spec documents the contract callers (and
  # tests) can rely on, not today's specific cap. Same pattern as above.
  # NO line number, for the reason recorded on the `embed_note.ex` entry below:
  # dialyxir line-matches the `@spec`, so any edit ABOVE it in the module
  # shifts the pin and costs a round-trip. Scoping the RLS wraps in this file
  # moved it 727 -> 804 and broke it exactly that way. `links.ex` has exactly
  # one `contract_supertype`, so (file, warning_type) stays narrow.
  {"lib/engram/links.ex", :contract_supertype},

  # `EmbedNote.backfill_priority/0` is intentionally specced as `pos_integer()`
  # rather than the literal `9` dialyzer infers from `@backfill_priority` — the
  # spec documents the contract ("some priority that loses to interactive"),
  # not today's value, so callers and tests don't bake the constant in a second
  # place. Same pattern as `Links.backlinks_limit/0` above.
  # NO line number, deliberately. This pin broke three times in a single
  # change-set (519 -> 553 -> 551) because dialyxir line-matches the @spec and
  # any edit ABOVE it in this module shifts it — each break costing a full CI
  # round-trip. `embed_note.ex` has exactly one contract_supertype, so scoping
  # to (file, warning_type) stays narrow while surviving unrelated edits.
  {"lib/engram/workers/embed_note.ex", :contract_supertype},

  # NOTE: the `Links.live_basename_count/3` `missing_range` pin was REMOVED
  # here, not re-pointed. It existed because the function summed two
  # `Repo.one(select: count(...))` results — `Repo.one/2` types as `term()`, so
  # dialyzer widened the `+` to `number()` and flagged `float()` as missing
  # from the `non_neg_integer()` spec.
  #
  # Scoping the function's body behind `Repo.with_tenant/2` moved the sum into
  # a private `do_live_basename_count/3`, and the public function now returns
  # the transaction's result — so the widened arithmetic no longer reaches the
  # spec and the warning stopped firing. Dialyzer reported it as an unnecessary
  # skip. Left as a comment rather than silently deleted, because the reasoning
  # is worth having if the shape ever comes back.

  # `InflateGate.slots/0` and `max_reads_per_user/0` are specced as
  # `pos_integer()` rather than the literals dialyzer infers (4, 8): the spec
  # is the contract, not today's cap (spec 2026-12-16 section 7). Same pattern
  # as `Links.backlinks_limit/0` above; no line numbers, for the same reason.
  {"lib/engram/attachments/inflate_gate.ex",
   "Type specification for slots is a supertype of the success typing."},
  {"lib/engram/attachments/inflate_gate.ex",
   "Type specification for max_reads_per_user is a supertype of the success typing."}
]
