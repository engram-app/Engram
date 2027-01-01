defmodule Engram.Notes.BodyWrite do
  @moduledoc """
  B3 of "store the note body once" (SQL phase 2, #3038): the ONE decision
  whether a save stores the note's text in `content_ct`, `store/3`. Every
  writer of new note text calls it with the attrs it is about to write:
  create, rewrite (REST, MCP, web, imports), move and restore, single
  rename, and the CRDT checkpoint.

  ## Switch

  `:body_write_stop` (a reviewed flag in prod and staging, a DB row on
  self-host), default false. It acts only while `:body_from_state` is on
  too (`on?/0`): alone it does nothing. Turning either off makes the next
  save of each note store its text again; rows saved meanwhile keep a
  `Engram.Notes.BodyStamp` and are read from the state whatever the
  switches say (`Engram.Notes.BodyRead`), so no read turns stale or blank.

  ## What keeps `content_ct`

  The column stays for good: it is the one home of a text the state cannot
  carry (a file that is not `.md` or `.canvas`, a canvas that is not one).
  Rows saved before the switch are emptied by `Engram.Notes.BodyStampBackfill`,
  under the same rule (`verdict/3`).

  The text is dropped only when the state being stored, decrypted and
  derived here, gives back exactly this text. Otherwise the row stores both,
  counted by reason: `:empty` (nothing to save), `:not_projectable`,
  `:no_state`, `:state_decrypt`, `:derive_failed`, `:no_kind`, `:no_dek`, or
  `:text_differs` (e.g. a canvas write that is not a canvas, whose bytes
  live only in `content_ct`), or `:blank_canvas` (a doc with no board never
  vouches for a canvas: some boards exist only in `content_ct`).

  Writers that carry an existing envelope rather than new text do not come
  here: DEK rotation skips a stamp, `ReencodeEnvelopes` never selects one
  (`NoteBody.stamped/0`), `AadRebind` and the folder-rename cascade
  rewrite bodies of pre-AAD rows only, which hold none (a stamp is written
  with the AAD-bound version). Tombstones hold "".

  ## Output

  While on, `[:engram, :notes, :body_write]`, `%{count: 1}`, tagged `stored`
  (`:state`, `:both`), `reason` and `kind`, counted by
  `Engram.PromEx.Notes`. No text, title, path or id.
  """

  alias Engram.Crypto
  alias Engram.Notes.{BodyDrift, BodyRead, BodyStamp, Note}
  alias Engram.ServiceConfig

  @event [:engram, :notes, :body_write]

  @doc "Whether saves stop storing the text: `:body_write_stop` AND `:body_from_state`."
  @spec on?() :: boolean()
  def on?, do: BodyRead.on?() and ServiceConfig.get(:body_write_stop, false) == true

  @doc """
  `attrs` (a map or keyword list holding `content_ciphertext` and
  `content_nonce`) with the ciphertext replaced by a stamp when the text can
  be read back from the state, else unchanged.

  `body` is what is being stored: the note `id`, its new `path`, its `text`,
  and `row`, the pre-write note, whose state is the stored one when `attrs`
  carries no state (a rename).
  """
  @spec store(attrs, map(), %{
          required(:id) => Ecto.UUID.t(),
          required(:path) => String.t(),
          required(:text) => String.t() | nil,
          optional(:row) => Note.t()
        }) :: attrs
        when attrs: map() | keyword()
  def store(attrs, user, body) do
    if on?(), do: decide(attrs, user, body), else: attrs
  end

  defp decide(attrs, user, %{text: text} = body) do
    with {:ok, dek} <- dek(user, text),
         {:stamp, kind} <- verdict(text, state_note(attrs, body), dek) do
      emit(:state, :derived, kind)
      replace(attrs, BodyStamp.new(kind, attrs[:content_ciphertext], attrs[:content_nonce]))
    else
      {:keep, reason, kind} -> keep(attrs, reason, kind)
      {:error, _} -> keep(attrs, :no_dek, :other)
    end
  end

  # Nothing to save needs no key.
  defp dek(_user, text) when text in [nil, ""], do: {:keep, :empty, :other}
  defp dek(user, _text), do: Crypto.get_dek(user)

  @doc """
  Whether a row that holds `note`'s CRDT state needs `text` stored as well:
  `{:stamp, kind}` when a read derives exactly `text` from that state, else
  `{:keep, reason, kind}` (the moduledoc's reasons). The one rule of a save
  and of the backfill of old rows (`Engram.Notes.BodyStampBackfill`).
  """
  @spec verdict(String.t() | nil, Note.t(), <<_::256>>) ::
          {:stamp, :text | :canvas} | {:keep, atom(), :text | :canvas | :other}
  def verdict(text, _note, _dek) when text in [nil, ""], do: {:keep, :empty, :other}

  def verdict(text, %Note{} = note, dek) do
    case BodyRead.derive(note, dek) do
      {:ok, derived, kind} when derived != text -> {:keep, :text_differs, kind}
      {:ok, derived, :canvas} -> canvas_verdict(derived)
      {:ok, _same, kind} -> {:stamp, kind}
      {:fallback, reason, kind} -> {:keep, reason, kind}
    end
  end

  defp canvas_verdict(derived) do
    if BodyDrift.no_board?(derived),
      do: {:keep, :blank_canvas, :canvas},
      else: {:stamp, :canvas}
  end

  defp keep(attrs, reason, kind) do
    emit(:both, reason, kind)
    attrs
  end

  # The row as it will be stored, as far as the derive reads it.
  defp state_note(attrs, %{id: id, path: path} = body) do
    from = if attrs[:crdt_state_ciphertext], do: attrs, else: Map.get(body, :row) || %{}

    %Note{
      id: id,
      path: path,
      dek_version: Crypto.row_version_aad_bound(),
      crdt_state_ciphertext: get(from, :crdt_state_ciphertext),
      crdt_state_nonce: get(from, :crdt_state_nonce)
    }
  end

  defp get(from, key) when is_list(from), do: Keyword.get(from, key)
  defp get(from, key), do: Map.get(from, key)

  defp replace(attrs, ct) when is_list(attrs),
    do: Keyword.replace!(attrs, :content_ciphertext, ct)

  defp replace(attrs, ct), do: Map.replace!(attrs, :content_ciphertext, ct)

  defp emit(stored, reason, kind),
    do: :telemetry.execute(@event, %{count: 1}, %{stored: stored, reason: reason, kind: kind})
end
