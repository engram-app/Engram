defmodule Engram.Workers.NormalizeFrontmatter do
  @moduledoc """
  The off-peak frontmatter normalization pass (#3065, follow-up to #3036).
  Rewrites stored note text (`content_ct`) into the canonical frontmatter
  form for notes whose stored text differs from the CRDT projection ONLY in
  frontmatter formatting (`Engram.Notes.BodyDrift` class
  `:frontmatter_format_only`: keys written twice alike before #2579, or a
  `[a, b]` flow list where the canonical form is a dash list). On
  staging 12-16 that was 696 of 5,975 notes.

  ## The write

  The CRDT already holds the canonical form: frontmatter lives in the doc's
  Y.Map and order array, and every projection renders it through the Rust
  serializer (#3074). Only the materialized text lags. So the write is the
  materialize step of the one CRDT write path, `CrdtCheckpoint.checkpoint_pruning/5`,
  given the stored state and `format_only: {stored_hash, canonical_hash}`:
  a normal content write (version, seq, state fanout, announce), so clients
  receive an ordinary edit, fenced on the row version and the snapshot.

  It costs no embed. The checkpoint queues no embed or link job for a
  format-only write and moves `embed_hash` / `dense_indexed_hash` to the new
  hash where they were current, so `ReconcileEmbeddings` never picks the
  note up. That is safe because a format-only change sends nothing to Voyage
  anyway (`docs/context/canonical-frontmatter.md`, "Cost of a format-only
  change"): body chunk fingerprints exclude offsets, the raw frontmatter
  chunk is keyword-only, and the properties-only dense chunk reads parsed
  values, which are equal by the class's definition.

  ## Which notes

  Only notes that are quiet and current, judged per row from columns the
  page already selects:
    * markdown, live, with a CRDT state and no update-log tail;
    * no live room (`CrdtRegistry.lookup/1`): nobody has it open;
    * not edited within `EmbedNoteDense.quiet_before/1` (the dense pass's
      own "still being edited" line, default 5 min);
    * `embed_hash == content_hash`: fully indexed at its current text, so
      carrying the stamp forward is exact.
  The class itself leaves out every note whose stored text holds something
  the canonical one lacks: a comment, another value of a repeated key, a
  number's own spelling, an unquoted text (`Engram.Notes.BodyDrift`). Those
  are left alone for good, not picked one way.

  And a property guard right before the write: YamlElixir, not our parser,
  must read identical properties from both texts (`BodyDrift.same_yaml?/2`).
  A note that fails it is left untouched and counted (`props_differ`, HMAC id
  warned).

  The text a write replaces goes into version history first, in the same
  transaction (`Engram.Notes.DriftedBody`): a failed copy stops the write.
  Without its `drifted_body_copy` switch, or past its cap of copies, none is
  made.

  A skipped note is picked up by a later run. Everything else (a real
  drift, a canvas, a match) is left alone.

  ## Pacing

  A cursor chain, one job per page: `#{100}` notes by id (keyset), constant
  work per page, then the successor is scheduled `#{30}` s later (at most
  about 200 notes a minute). Only inside the shared off-peak window
  (10:00-11:15 UTC, `config/config.exs`); outside it the job snoozes to the
  next window start, keeping its cursor. `Engram.Backfill.Throttle.pressure/0`
  snoozes a page while the database is busy. The flag and a `#{20}` s budget
  are read after every note, since `crdt_backfill` has one slot a node; a page
  cut short goes on from its last note. A crash mid-page retries the
  same cursor: the notes it already wrote now match and are left alone.

  ## Kill switch

  HOLD (recorded on #3065): stays off until the quoted-key fixes are live
  on all three surfaces (plugin, web, server key order code).

  Service flag `:frontmatter_normalize`, default OFF. Off, a job snoozes
  before any read (nothing dropped, the cursor kept). It must stay off until
  the plugin release that renders with the shared serializer (#3036 PR B)
  is live and adopted, or server and disk rewrite each other
  (`docs/context/crdt-bloat-measurement-traps.md`, Trap 0b).

  Start a run on a worker node (one user first on staging):

      bin/engram rpc 'Engram.Workers.NormalizeFrontmatter.start(user_id: "<uuid>")'
      bin/engram rpc 'Engram.Workers.NormalizeFrontmatter.start()'

  Never logs note text, titles or paths: counts and HMAC ids only. Args
  carry ids only.
  """
  use Oban.Worker,
    queue: :crdt_backfill,
    priority: 3,
    max_attempts: 5,
    unique: Engram.Jobs.unique(__MODULE__)

  import Ecto.Query

  alias Engram.Backfill.{PacedChain, Throttle}
  alias Engram.{Crypto, Repo, ServiceConfig}
  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Notes.{BodyDrift, CrdtCheckpoint, CrdtRegistry, CrdtText, CrdtUpdateLog}
  alias Engram.Notes.{Location, Note, NoteScan}
  alias Engram.Workers.EmbedNoteDense

  require Logger

  @flag :frontmatter_normalize
  @batch 100
  @hop_seconds 30
  # One slot serves every backfill of a node: a page of huge notes gives it up.
  @hop_ms 20_000
  @paused_snooze 300
  @pressure_snooze 60
  # Minutes of the UTC day, [start, end): the shared off-peak window.
  @window {10 * 60, 11 * 60 + 15}

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @doc "Whether the pass may write: the `#{@flag}` service flag (default off)."
  @spec enabled?() :: boolean()
  def enabled?, do: ServiceConfig.get(@flag, false) == true

  @doc """
  Queue the first page. `user_id:` limits the run to one user (staging
  first), `after_id:` resumes past an id. One chain at a time, whatever its
  args: while a page is queued or running this returns that job (`conflict?: true`).
  """
  @spec start(keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def start(opts \\ []) do
    %{}
    |> put_arg("user_id", opts[:user_id])
    |> put_arg("after_id", opts[:after_id])
    |> new(unique: Engram.Jobs.unique({__MODULE__, :start}))
    |> Oban.insert()
  end

  defp put_arg(args, _key, nil), do: args
  defp put_arg(args, key, value), do: Map.put(args, key, value)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    now = DateTime.utc_now()

    cond do
      not enabled?() -> {:snooze, @paused_snooze}
      not in_window?(now) -> {:snooze, seconds_to_window(now)}
      Throttle.pressure() != nil -> {:snooze, @pressure_snooze}
      true -> run_page(args)
    end
  end

  defp run_page(args) do
    case Repo.maintenance_only("normalize_frontmatter", unsafe_reason(), fn -> page(args) end) do
      {:error, _} = err ->
        err

      [] ->
        log_page(%{}, nil, :done)
        :ok

      rows ->
        {counts, last_id} = walk(rows)
        log_page(counts, last_id, :more)

        {:ok, _} =
          args |> Map.put("after_id", last_id) |> new(schedule_in: hop_seconds()) |> Oban.insert()

        :ok
    end
  end

  defp unsafe_reason,
    do: "RLS is enforced and no maintenance pool is configured, so discovery would read zero rows"

  # One keyset page of `{user, vault, row}` (`row`: the id and the columns the
  # skip rules read), owners in batched reads (`NoteScan.owned/1`). No filter
  # but liveness in SQL, so a page is always `batch` index rows: constant work
  # however few notes qualify.
  defp page(args) do
    query =
      from(n in Note,
        as: :note,
        where: n.kind == "note" and is_nil(n.deleted_at),
        order_by: n.id,
        limit: ^batch(),
        select:
          {n.user_id, n.vault_id,
           %{
             id: n.id,
             content_hash: n.content_hash,
             embed_hash: n.embed_hash,
             updated_at: n.updated_at,
             tail?: exists(from(l in CrdtUpdateLog, where: l.note_id == parent_as(:note).id))
           }}
      )

    query = if id = args["after_id"], do: where(query, [n], n.id > ^id), else: query
    query = if id = args["user_id"], do: where(query, [n], n.user_id == ^id), else: query

    NoteScan.owned(query)
  end

  # The page's notes in order, until the hop's time is up or the flag is off:
  # `{counts, last_id}`. The first note always runs, so a chain progresses.
  defp walk(rows) do
    deadline = PacedChain.deadline(hop_ms())

    Enum.reduce_while(rows, {%{}, nil}, fn {_user, _vault, row} = note, {counts, last_id} ->
      if last_id != nil and (PacedChain.past?(deadline) or not enabled?()),
        do: {:halt, {counts, last_id}},
        else: {:cont, {Map.update(counts, normalize_row(note), 1, &(&1 + 1)), row.id}}
    end)
  end

  defp normalize_row({user, vault, row}) do
    cond do
      is_nil(user) or is_nil(vault) -> :owner_missing
      busy?(row, DateTime.utc_now()) -> :busy
      true -> safe_normalize(user, vault, row.id)
    end
  end

  # The "being edited right now" rules (moduledoc, "Which notes").
  defp busy?(row, now) do
    row.tail? or is_nil(row.embed_hash) or row.embed_hash != row.content_hash or
      DateTime.compare(row.updated_at, EmbedNoteDense.quiet_before(now)) == :gt or
      CrdtRegistry.lookup(row.id) != nil
  end

  # One malformed note must not end the page (`NoteScan.safe/1`, which keeps
  # the exception and its bytes out of the logs).
  defp safe_normalize(user, vault, note_id) do
    case NoteScan.safe(fn -> normalize_note(user, vault, note_id) end) do
      {:error, :error} -> :error
      outcome -> outcome
    end
  end

  @doc """
  Normalizes one note when its stored text differs from its CRDT projection
  only in frontmatter format. Returns `:normalized`, or why it did not
  (`:match`, `:not_format_only`, `:props_differ`, `:not_markdown`, `:no_state`, `:stale`,
  `:skipped`, `:decrypt`, `:not_found`). Idempotent: a normalized note
  matches its projection, so a second call is `:match` and writes nothing.
  """
  @spec normalize_note(map(), map(), Ecto.UUID.t()) :: atom()
  def normalize_note(user, vault, note_id) do
    with %Note{deleted_at: nil} = note <- NoteScan.read_note(user, vault, note_id),
         {:ok, plain} <- ok_or(Crypto.decrypt_note_fields_stored(note, user), :decrypt),
         {:ok, state} <- ok_or(Crypto.decrypt_crdt_state(note, user), :decrypt),
         plain = Location.with_keyless_path(user, plain),
         true <- CrdtText.kind(plain.path) == :text || :not_markdown,
         true <- is_binary(state) || :no_state,
         {:ok, :frontmatter_format_only, text, _clients} <-
           BodyDrift.derive_classify(:text, state, plain.content || "", note_id, note.version),
         true <- BodyDrift.same_yaml?(plain.content || "", text) || props_differ(note_id),
         {:ok, key} <- ok_or(Crypto.dek_content_hash_key(user), :decrypt) do
      write(user, vault, note, state, Crypto.hmac_content_hash(key, text))
    else
      %Note{} -> :not_found
      {:ok, :match, _text, _clients} -> :match
      {:ok, _class, _text, _clients} -> :not_format_only
      {:error, reason} when is_atom(reason) -> reason
      reason when is_atom(reason) -> reason
    end
  end

  # The property guard failed: the canonical text would change or lose a
  # property (the quoted-key bug class). Left untouched, counted, and
  # warned with the HMAC id only.
  defp props_differ(note_id) do
    Logger.warning(
      "frontmatter normalize left a note: properties differ",
      Metadata.with_category(:warning, :data, note_hmac: HMAC.hash_id(note_id))
    )

    :props_differ
  end

  defp ok_or({:ok, value}, _reason), do: {:ok, value}
  defp ok_or(_other, reason), do: {:error, reason}

  # The CRDT write path's materialize step on the stored state (no tail, no
  # room: nothing to prune). Fenced on the version this read saw and on the
  # stored and canonical hashes (`:format_only`).
  defp write(user, vault, note, state, canonical_hash) do
    case CrdtCheckpoint.checkpoint_pruning(user.id, vault.id, note.id, state,
           generation: note.crdt_generation || 0,
           captured_version: note.version,
           format_only: {note.content_hash, canonical_hash}
         ) do
      {:written, _pruned, _kind} -> :normalized
      :stale -> :stale
      :skipped -> :skipped
    end
  end

  @doc false
  # Whether `now` falls in the off-peak window ([start, end) minutes, UTC).
  @spec in_window?(DateTime.t()) :: boolean()
  def in_window?(now) do
    {from, to} = window()
    minute = now.hour * 60 + now.minute
    minute >= from and minute < to
  end

  # Seconds until the window next opens (at least 1).
  defp seconds_to_window(now) do
    {from, _to} = window()
    seconds = now.hour * 3600 + now.minute * 60 + now.second
    max(1, Integer.mod(from * 60 - seconds, 86_400))
  end

  defp window, do: Application.get_env(:engram, :frontmatter_normalize_window, @window)
  defp batch, do: Application.get_env(:engram, :frontmatter_normalize_batch, @batch)

  defp hop_ms, do: Application.get_env(:engram, :frontmatter_normalize_hop_ms, @hop_ms)

  defp hop_seconds,
    do: Application.get_env(:engram, :frontmatter_normalize_hop_seconds, @hop_seconds)

  defp log_page(counts, last_id, phase) do
    Logger.info(
      "frontmatter normalize page",
      Metadata.with_category(:info, :data,
        phase: phase,
        normalized: counts[:normalized] || 0,
        busy: counts[:busy] || 0,
        props_differ: counts[:props_differ] || 0,
        unchanged: (counts[:match] || 0) + (counts[:not_format_only] || 0),
        skipped:
          Enum.sum(
            Map.values(
              Map.drop(counts, [:normalized, :busy, :props_differ, :match, :not_format_only])
            )
          ),
        last_id_hmac: last_id && HMAC.hash_id(last_id)
      )
      |> Metadata.ship_to_loki()
    )
  end
end
