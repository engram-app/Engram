defmodule Engram.Logger.Metadata do
  @moduledoc """
  Builds Logger metadata with a validated `category` and the computed
  Loki routing decision. Use at log call sites:

      Logger.info("subscription created",
        Engram.Logger.Metadata.with_category(:info, :billing,
          paddle_subscription_id: id))
  """
  alias Engram.Logger.Category

  @spec with_category(Logger.level(), atom(), keyword()) :: keyword()
  @doc """
  A log-safe rendering of a rescued exception.

  `Exception.message/1` is not "our own text". `CaseClauseError`, `MatchError`,
  `KeyError`, `Protocol.UndefinedError` and `Jason.EncodeError` all render
  `inspect(term)` of the value that blew up — and in this codebase the terms
  flowing through a rescue are frequently note content, a path, or a search
  query.

  Moving such a message into metadata does NOT make it safe:
  `Engram.Logger.RedactFilter` scrubs by KEY, and neither `:error`, `:reason`
  nor `:message` is in its set, so Loki and CloudWatch print it verbatim. (The
  Sentry metadata allowlist in `Engram.Application` is separate and narrower.)

  So the filter is on the exception TYPE. An allowlist, not a denylist: a new
  exception type in Elixir or a dependency defaults to safe-and-useless rather
  than to leaking.

  ## What is NOT allowlisted, and why

  The first version of this list said allowlisted messages were "our own text
  or the database's". Three of its five entries were traced to their
  `message/1` and shown to render user data:

    * `Ecto.StaleEntryError` → `inspect(changeset.data)`, i.e. the WHOLE
      `%Note{}` including `:content`. `Engram.Notes.Note` has no
      `@derive Inspect`, and `utf8_backfill_test.exs` asserts exactly that the
      struct inspects its plaintext. This is the round-3 defect —
      `Exception.message/1` renders `inspect(term)` — reintroduced by name in
      the fix for it.
    * `Ecto.QueryError` → renders the query with PINNED PARAMS verbatim.
    * `Postgrex.Error` → `message` (which quotes an offending value), plus
      `build_query/1` (the SQL) and `build_detail/1` (Postgres `DETAIL`, i.e.
      "Failing row contains (…)").

  Postgres is still the most useful signal on this path, so it is rendered
  STRUCTURALLY from fields that are codes rather than values. Never
  `Exception.message/1`.
  """
  # Only types whose message/1 was read in deps/ and confirmed to contain no
  # value from the row, the query, or the changeset.
  @safe_message_exceptions [
    # Built from safe_reason itself (Engram.Logger.SafeException).
    Engram.Logger.RedactedError,
    # Constraint NAMES only.
    Ecto.ConstraintError,
    # Operator text ("tcp recv: closed"). One latent path renders
    # `inspect(other)` on a bad pool return, which cannot hold note content.
    DBConnection.ConnectionError
  ]

  # The two RuntimeErrors Oban.Worker.from_string/1 raises when a node cannot
  # resolve a job's worker (deps/oban/lib/oban/worker.ex). The only variable is
  # the `worker` column, a module name our own code writes. Matched on the
  # whole message and a module-name charset, so the prefix alone never vouches
  # for what follows it; every other RuntimeError stays redacted.
  #
  # The charset is not the last guard: "unknown worker: Medical" (one
  # capitalised word) passes from ANY raiser, and safe_message?/1 feeds every
  # sink. Never raise a RuntimeError with this text around a user value.
  @oban_worker_resolution ~r/\A(?:unknown worker|module is not a worker): [A-Z]\w*(?:\.[A-Z]\w*)*\z/

  @spec safe_reason(Exception.t() | struct() | any()) :: String.t()
  def safe_reason(%mod{} = e) when mod in @safe_message_exceptions, do: Exception.message(e)

  # Severity + SQLSTATE + the atom name. Everything a responder actually greps
  # for, and no field that can hold a row value.
  def safe_reason(%Postgrex.Error{postgres: %{} = pg}) do
    [Map.get(pg, :severity), Map.get(pg, :pg_code), Map.get(pg, :code)]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(" ", &to_string/1)
    |> case do
      "" -> "Postgrex.Error"
      rendered -> rendered
    end
  end

  def safe_reason(%mod{}), do: inspect(mod)

  # Atoms are the single most common reason shape in this codebase
  # (`:not_found`, `:timeout`, `:version_conflict`) and cannot carry note
  # content — nothing on these paths interns user text as an atom. Without this
  # they all collapsed to "unknown", which is the failure mode that makes
  # on-call route around a filter instead of trusting it.
  def safe_reason(reason) when is_atom(reason), do: inspect(reason)

  # Storage errors. The status and the S3 error code are exactly what an
  # operator needs (a misconfigured MinIO secret is otherwise invisible), and
  # neither can hold user data — an S3 code is a bare alphabetic identifier,
  # while a storage key is "user/vault/<path>" and contains separators.
  #
  # ExAws hands the third element over in TWO shapes, and the first version of
  # this clause only handled one of them:
  #
  #   4xx  `client_error/2` → the whole response MAP, `%{status_code:, body:, ...}`
  #   5xx  `Map.get(resp, :body)` → a bare binary
  #
  # A 403 SignatureDoesNotMatch — the case named in the original comment as the
  # motivation — therefore took the map branch and extracted nothing, so the
  # comment described behaviour the code did not have. Review caught it; both
  # shapes are handled now and both are covered by tests built from the real
  # `ExAws.Request` construction rather than a hand-written tuple.
  def safe_reason({:http_error, status, body}) when is_integer(status) do
    ["http_error", to_string(status), storage_code(body)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  # `{:error, :not_found}` / `{:notes_cap_reached, used, cap}` — the tag names
  # what went wrong and cannot hold note content. The payload is dropped: it is
  # where a %Note{}, a changeset or a Yjs frame would ride. Without this every
  # tuple reason collapsed to "unknown", which is how a filter earns being
  # routed around.
  # `{:error, :aad_mismatch}` and friends: BOTH elements are atoms, so neither
  # can hold user data and dropping the payload costs the entire signal. The
  # general tuple clause below renders this ":error", which tells an operator
  # nothing at all — the failure mode that gets a filter routed around rather
  # than fixed.
  def safe_reason({tag, payload}) when is_atom(tag) and is_atom(payload),
    do: "#{inspect(tag)} #{inspect(payload)}"

  # Qdrant refusals: `{:qdrant_scroll, status, body}` from `Qdrant.scroll/2`
  # and `{status, body}` from its payload writes. The status is the whole
  # triage signal (#2138 burned 1812 jobs as a bare ":error"); the body is
  # dropped, a Qdrant error message can echo filter values.
  def safe_reason({:qdrant_scroll, status, _body}) when is_integer(status),
    do: ":qdrant_scroll #{status}"

  def safe_reason({status, _body}) when status in 100..599, do: "http #{status}"

  def safe_reason(reason) when is_tuple(reason) and tuple_size(reason) > 0 do
    case elem(reason, 0) do
      tag when is_atom(tag) -> inspect(tag)
      _ -> "unknown"
    end
  end

  # A rescue always binds a struct, but this is called from a shared logging
  # module and its @spec invites `catch :exit, reason`. `hmac_ref/1` in
  # notes.ex got a fallback in the same commit for exactly this reason — "a log
  # helper must not be the thing that breaks it" — and the reasoning was not
  # carried one function over. A FunctionClauseError raised from inside an
  # isolation rescue defeats the isolation.
  def safe_reason(_other), do: "unknown"

  @doc "True for exception types whose `message/1` is known to hold no user data."
  @spec safe_message?(term()) :: boolean()
  def safe_message?(%mod{}) when mod in @safe_message_exceptions, do: true

  def safe_message?(%RuntimeError{message: message}) when is_binary(message),
    do: Regex.match?(@oban_worker_resolution, message)

  def safe_message?(_), do: false

  @doc """
  Where a raise happened, with no argument values.

  `Exception.format_stacktrace/1` is NOT safe to log. BEAM puts the failing
  call's actual ARGUMENT LIST in the top frame for `FunctionClauseError`,
  `UndefinedFunctionError` and any BIF/NIF `badarg`, and the formatter inspects
  each one at `:printable_limit` (4096 bytes) — so a `FunctionClauseError` in
  `Crypto.hmac_content_hash(key, text)` prints ~4 KB of the note body.

  This renders `Module.function/arity` per frame and nothing else. Locations
  answer "where"; the values were never the part that helped.
  """
  @spec format_location(Exception.stacktrace()) :: String.t()
  def format_location(stacktrace) when is_list(stacktrace) do
    stacktrace
    |> Enum.take(5)
    |> Enum.map_join(" <- ", fn
      {mod, fun, arity, _loc} when is_integer(arity) -> "#{inspect(mod)}.#{fun}/#{arity}"
      {mod, fun, args, _loc} when is_list(args) -> "#{inspect(mod)}.#{fun}/#{length(args)}"
      _other -> "?"
    end)
  end

  def format_location(_other), do: "?"

  @doc """
  Redacts the user-id segment of a channel topic for logging.

  Channel topics are `crdt:<user_id>:<vault_id>`, `sync:<user_id>:<vault_id>`,
  and `user:<user_id>` — so logging `socket.topic` verbatim (join/leave lines,
  the fanout breadcrumb) puts the raw account UUID in `client_logs` / CloudWatch
  / Loki, the same cleartext id every other log field takes care to hash. This
  replaces only the user segment with `HMAC.hash_user_id/1` (the digest used for
  the `:user_id` metadata everywhere else), so a topic still correlates to a
  user's other lines by the same key while the vault id and prefix stay intact.
  """
  @spec redact_topic(String.t()) :: String.t()
  def redact_topic(topic) when is_binary(topic) do
    case String.split(topic, ":") do
      [prefix, user_id | rest] ->
        Enum.join([prefix, Engram.Crypto.HMAC.hash_user_id(user_id) | rest], ":")

      _ ->
        topic
    end
  end

  def redact_topic(other), do: other

  @doc """
  The upstream provider's own error string, or nil.

  `error_kind` + `status` name the CLASS of an upstream failure but not the
  cause: a Voyage 400 is "batch too large" or "input over the context length"
  or "bad model", and the status cannot tell them apart. On 2026-09-09 that gap
  cost a day — six notes sat in an embed poison loop and the only way to guess
  why was to read the chunker. Surface the provider's own words instead.

  **Fails closed.** The message must be a provider diagnostic, and provider
  diagnostics are short prose. Anything carrying a newline, a brace, a bracket,
  a `#` or an `@` is rejected outright rather than truncated, because those are
  the shapes note content, a URL, an email or an echoed JSON payload take —
  and `:detail` is NOT in `RedactFilter`'s sensitive-key set, so nothing
  downstream will scrub what this lets through.

  Only reads a provider's designated error field. It never reaches for an
  echoed request body: `Engram.Billing.Reconciliation` documents why (a Paddle
  error body is echoed JSON that can carry customer PII), and that reasoning
  holds for any provider that mirrors the request back.
  """
  @spec upstream_error(term()) :: String.t() | nil
  def upstream_error({_status, body}), do: upstream_error(body)
  def upstream_error(%{"detail" => detail}), do: safe_upstream_message(detail)
  def upstream_error(%{"error" => %{"message" => msg}}), do: safe_upstream_message(msg)
  def upstream_error(%{"status" => %{"error" => err}}), do: safe_upstream_message(err)
  def upstream_error(%{"message" => msg}), do: safe_upstream_message(msg)
  def upstream_error(_other), do: nil

  # Letters, digits, spaces and the punctuation a diagnostic sentence needs.
  # No newlines, no `{}[]`, no `#`, no `@` — see the fails-closed note above.
  #
  # `\A`/`\z`, not `^`/`$`: `$` also matches before a FINAL newline, so
  # `"message\n"` satisfied the anchors even though the class rejects `\n`.
  # A lone trailing newline is harmless, but "no newlines" has to mean it.
  @upstream_message ~r/\A[A-Za-z0-9 ,.:;()'"\/_-]{3,200}\z/

  defp safe_upstream_message(msg) when is_binary(msg) do
    if Regex.match?(@upstream_message, msg), do: msg
  end

  defp safe_upstream_message(_other), do: nil

  # An S3/XML error code, or nil. Accepts ONLY a bare alphabetic identifier, so
  # a message, a URL or a storage key (all of which carry `/`, `.` or spaces)
  # can never qualify.
  # The 4xx shape: dig the body out and re-enter. Only `:body`, and only when it
  # is a binary — a response map also carries headers, and a blanket
  # `inspect(map)` here would reintroduce exactly what this module exists to
  # prevent.
  defp storage_code(%{body: body}), do: storage_code(body)

  defp storage_code(body) when is_binary(body) do
    candidate =
      case Regex.run(~r|<Code>([A-Za-z]{3,40})</Code>|, body) do
        [_, code] -> code
        _ -> body
      end

    if Regex.match?(~r/^[A-Za-z]{3,40}$/, candidate), do: candidate
  end

  defp storage_code(_other), do: nil

  @doc """
  A log-safe rendering of a `catch :exit, reason` value.

  `inspect(reason)` is not safe here for the same reason a raw stacktrace is
  not: an exit from a crashed GenServer is `{exception, stacktrace}`, and a
  `GenServer.call` timeout is `{:timeout, {GenServer, :call, [pid, request, _]}}`
  — where `request` on these paths is a Yjs frame or note content, rendered at
  `:printable_limit`.

  Keeps the shape and the location, drops every value.
  """
  @spec safe_exit_reason(any()) :: String.t()
  def safe_exit_reason({%{__exception__: true} = e, stacktrace}) when is_list(stacktrace),
    do: "#{safe_reason(e)} at #{format_location(stacktrace)}"

  def safe_exit_reason({:timeout, {mod, fun, args}}) when is_list(args),
    do: "timeout in #{inspect(mod)}.#{fun}/#{length(args)}"

  def safe_exit_reason({tag, _payload}) when is_atom(tag), do: inspect(tag)
  def safe_exit_reason(reason) when is_atom(reason), do: inspect(reason)
  def safe_exit_reason(_other), do: "unknown"

  @doc "Counts by name as one sorted value, `a=1 b=2`."
  @spec labels(Enumerable.t()) :: String.t()
  def labels(counts),
    do: counts |> Enum.sort() |> Enum.map_join(" ", fn {name, n} -> "#{name}=#{n}" end)

  def with_category(level, category, metadata \\ []) do
    unless Category.valid?(category) do
      raise ArgumentError, "unknown log category: #{inspect(category)}"
    end

    metadata
    |> Keyword.put(:category, category)
    |> Keyword.put(:loki_ship, Category.loki_ship?(level, category))
    |> put_trace_context()
  end

  @doc """
  Force a single entry to Loki, overriding its category's default.

  Sets `:loki_ship` (the Elixir-side concept every test and reader knows) AND
  `:ship`, the plain string Fluent Bit actually routes on. Fluent Bit decides
  what reaches Loki with string compares over the parsed record
  (`envs/prod/fluent-bit/firelens.conf`) and deliberately does not read a
  boolean, whose rendering it does not guarantee.

  Setting the boolean alone is the bug this exists to prevent: for months both
  overrides — the plugin's verbose-diagnostics dial (`Engram.Logs`) and
  `expected_client_status` (`EngramWeb.RequestLogger`) — set a flag nothing
  downstream read and shipped nothing, with no error anywhere
  (engram-app/engram-infra#1095).

  Deliberately NOT called from `with_category/3`. The category defaults are
  already matched by the config's `$severity` and `$metadata['category']`
  rules, and stamping `:ship` on them too would widen those rules by side
  effect — `:info` + `:websocket` ships per `Category`'s list but is absent
  from the config's, so it would start flowing to a billed-on-ingest Loki
  without anyone deciding to. That divergence is real and worth resolving; it
  is not this function's to resolve silently.

  So: `:ship` marks an OVERRIDE and nothing else, which is exactly what the
  paired config rule says it matches.
  """
  @spec ship_to_loki(keyword()) :: keyword()
  def ship_to_loki(metadata),
    do: metadata |> Keyword.put(:loki_ship, true) |> Keyword.put(:ship, Category.ship_marker())

  defp put_trace_context(metadata) do
    case Engram.Observability.Otel.span_context() do
      {trace_id, span_id} ->
        metadata
        |> Keyword.put(:trace_id, trace_id)
        |> Keyword.put(:span_id, span_id)

      nil ->
        metadata
    end
  end
end
