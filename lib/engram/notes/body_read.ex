defmodule Engram.Notes.BodyRead do
  @moduledoc """
  B2 of "store the note body once" (SQL phase 2, spec
  `docs/superpowers/specs/2026-12-12-sql-phase2-db-cleanup-perf-design.md`
  section 3, ticket #3037): the ONE function that turns a loaded note row's
  body into its text, `put_content/2`. Both decrypt points every text
  reader goes through call it (`Crypto.maybe_decrypt_note_fields/2` and
  `Crypto.maybe_decrypt_note_body/2`): the API and MCP reads, the sync
  feeds, search hit text, the embed, keyword and link workers, so one flag
  flips them all.

  ## Switch

  `:body_from_state` (a reviewed flag in prod and staging, a DB row on
  self-host), default false. Off: the text is `content_ct`, decrypted, as
  before. On: the text is derived from the row's CRDT state
  (`CrdtText.derive/4`). Writes still store both columns, so turning it off
  is a safe rollback with no deploy.

  On, the derive reads the state alone, never the `crdt_update_log` tail:
  `content_ct` and `crdt_ct` are written together at each checkpoint, so
  the state-only text is exactly the stored text (the B1 shadow compare and
  the drift audit measure that). A reader that serves a note's tail
  (`Notes.current_text/3`) already projects state plus tail itself.

  A read that wants a body loads the state too (`fields/1` on its field
  list), the row's path or, on a keyless row, its name gives the kind.

  ## Fallback

  These rows read `content_ct`, as today, and are counted:

    * `:no_state`: no CRDT state on the row (a legacy note not seeded yet,
      a genesis note whose body sits only in the tail, or a read that did
      not select the state),
    * `:not_projectable`: not markdown or canvas (its stored text is not its
      doc's projection, spec item 4),
    * `:no_kind`: neither path nor name decrypts,
    * `:blank_canvas`: a canvas whose doc has no board while `content_ct`
      holds text (`BodyDrift` `:canvas_blank_with_body`): the only copy,
    * `:state_decrypt`: the state does not decrypt,
    * `:derive_failed`: the derive refused the state (`CrdtText` already
      warns and counts the bad row).

  The last three also log one warning with the note id as an HMAC digest.
  Never note text, titles or paths.

  ## Output

  With the flag on, each body read emits `[:engram, :notes, :body_read]`,
  `%{count: 1}`, tagged `source` (`:state`, `:stored`), `reason`
  (`:derived` or a fallback reason above) and `kind` (`:text`, `:canvas`,
  `:other`), counted by `Engram.PromEx.Notes`. Off emits nothing.
  """

  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Notes.{BodyDrift, CrdtText, Name, Note}
  alias Engram.ServiceConfig

  require Logger

  @event [:engram, :notes, :body_read]
  @state_fields [:crdt_state_ciphertext, :crdt_state_nonce]
  @logged [:no_kind, :state_decrypt, :derive_failed]

  @doc "Whether reads derive the text from the CRDT state (`:body_from_state`)."
  @spec on?() :: boolean()
  def on?, do: ServiceConfig.get(:body_from_state, false) == true

  @doc """
  `fields` (a note read's field list) plus the CRDT state when the switch
  is on and the list loads the body: the state the derive reads. Off, or
  for a list without the body, `fields` unchanged.
  """
  @spec fields([atom()]) :: [atom()]
  def fields(fields) do
    if :content_ciphertext in fields and on?(),
      do: Enum.uniq(fields ++ @state_fields),
      else: fields
  end

  @doc """
  `note` with its text in `content`, under the user's `dek`. A row whose
  body was not loaded (`content_ciphertext` nil) is returned as is. Off:
  `content_ct` decrypted. On: derived from the state, else `content_ct`
  (see the moduledoc). The caller scrubs the text.
  """
  @spec put_content(Note.t(), <<_::256>>) :: {:ok, Note.t()} | {:error, term()}
  def put_content(%Note{content_ciphertext: nil} = note, _dek), do: {:ok, note}

  def put_content(%Note{} = note, dek) do
    if on?(), do: from_state(note, dek), else: Crypto.decrypt_stored_content(note, dek)
  end

  defp from_state(note, dek) do
    case derive(note, dek) do
      {:ok, text, :canvas} ->
        if text == BodyDrift.blank_canvas(),
          do: blank_canvas(note, text, dek),
          else: derived(note, text, :canvas)

      {:ok, text, kind} ->
        derived(note, text, kind)

      {:fallback, reason, kind} ->
        emit(:stored, reason, kind)
        if reason in @logged, do: warn(note.id, reason, kind)
        Crypto.decrypt_stored_content(note, dek)
    end
  end

  defp derived(note, text, kind) do
    emit(:state, :derived, kind)
    {:ok, %{note | content: text}}
  end

  # A doc with no board may stand beside a real one that only `content_ct`
  # holds: that body is the note (`Notes.doc_text/3`'s rule), and a rename or
  # move writes back what it reads. An empty stored body leaves the doc's
  # empty board.
  defp blank_canvas(note, text, dek) do
    case Crypto.decrypt_stored_content(note, dek) do
      {:ok, %{content: stored}} when stored in [nil, ""] ->
        derived(note, text, :canvas)

      other ->
        emit(:stored, :blank_canvas, :canvas)
        other
    end
  end

  defp derive(note, dek) do
    with {:kind, kind} when kind in [:text, :canvas] <- {:kind, kind_of(note, dek)},
         {:state, {:ok, state}, _} when is_binary(state) <-
           {:state, Crypto.decrypt_crdt_state_under(note, dek), kind},
         {:derive, {:ok, text, _clients}, _} <-
           {:derive, CrdtText.derive(state, [], kind, note_id: note.id), kind} do
      {:ok, text, kind}
    else
      {:kind, :unknown} -> {:fallback, :no_kind, :other}
      {:kind, nil} -> {:fallback, :not_projectable, :other}
      {:state, {:ok, nil}, kind} -> {:fallback, :no_state, kind}
      {:state, _, kind} -> {:fallback, :state_decrypt, kind}
      {:derive, _, kind} -> {:fallback, :derive_failed, kind}
    end
  end

  # The derive kind from the row's path, or a keyless row's name (release
  # N's write shape stores no path; the name carries the extension and is
  # on the row, so no folder chain is read). `:unknown` when neither reads.
  defp kind_of(%Note{path: path}, _dek) when is_binary(path), do: CrdtText.kind(path)

  defp kind_of(%Note{name_ciphertext: ct, name_nonce: nonce} = note, dek)
       when is_binary(ct) and is_binary(nonce) do
    case Name.decrypt(:notes, dek, note.id, ct, nonce) do
      {:ok, name} -> CrdtText.kind(name)
      _ -> :unknown
    end
  end

  defp kind_of(_note, _dek), do: :unknown

  defp emit(source, reason, kind),
    do: :telemetry.execute(@event, %{count: 1}, %{source: source, reason: reason, kind: kind})

  defp warn(note_id, reason, kind) do
    Logger.warning(
      "body read fallback",
      Metadata.with_category(:warning, :data,
        note_hmac: HMAC.hash_id(note_id),
        reason: reason,
        kind: kind
      )
      |> Metadata.ship_to_loki()
    )
  end
end
