defmodule Engram.Notes.CrdtText do
  @moduledoc """
  A note's text derived from its stored CRDT state plus its
  `crdt_update_log` tail, in one native call (`Engram.Native.crdt_text/2`,
  native/engram_native/src/crdt_text.rs). SQL phase 2 workstream B ("store
  the note body once"): `note_bodies.content_ct` goes, and readers derive
  the text from `crdt_ct`.

  B0 (this module's first caller is `Engram.Notes.BodyDriftAudit`) proves
  the derive matches today's projection byte for byte (`content_hash` must
  not move: a moved hash is a paid re-embed) and is fast enough. No read
  path calls it yet; B1 puts it inside `Crypto.decrypt_note_content/2` and
  `Notes.current_text/3` behind the `body_from_state` flag.

  The result equals `CrdtBridge.project/2` on a doc built from the same
  state and tail:

    * markdown (`:text`): Rust decodes the doc and reads the body and
      frontmatter parts; `Frontmatter.project/4` emits the YAML here, as
      today (a Rust YAML emit was ported and not shipped, #1877).
    * `:fallback` (a frontmatter value or order entry that is not a string)
      and canvas (`:canvas`, Jason's number formatting) project through Yex,
      exactly the code reads run today.

  Pinned by `test/engram/notes/crdt_text_golden_test.exs`.
  """

  alias Engram.Native
  alias Engram.Notes.{CanvasCodec, CrdtBridge, Frontmatter}

  @type kind :: :text | :canvas
  @type error :: :unsafe | :undecodable

  @doc """
  The derive kind of a note at `path`: `:text` for markdown, `:canvas` for
  a canvas, `nil` for every other path (not projectable: its stored text is
  not its doc's projection, so it keeps `content_ct`, spec item 4).
  """
  @spec kind(term()) :: kind() | nil
  def kind(path) do
    cond do
      not CrdtBridge.projectable?(path) -> nil
      CrdtBridge.shape(path) == :canvas -> :canvas
      true -> :text
    end
  end

  @doc """
  `{:ok, text, clients}` for `state` (nil: none) then each update of `tail`
  applied in order, or `{:error, reason}` when no doc could be built.
  `clients` is the doc's client-id count.
  """
  @spec derive(binary() | nil, [binary()], kind()) ::
          {:ok, String.t(), non_neg_integer()} | {:error, error()}
  def derive(state, tail, :text) do
    case Native.crdt_text(state, tail) do
      {{:text, text}, clients} ->
        {:ok, text, clients}

      {{:parts, body, order, values, raws}, c} ->
        {:ok, Frontmatter.project(order, values, body, raws), c}

      {:fallback, _} ->
        via_yex(state, tail, :text)

      {reason, _} when reason in [:unsafe, :undecodable] ->
        {:error, reason}
    end
  end

  def derive(state, tail, :canvas), do: via_yex(state, tail, :canvas)

  # Today's projection, for the shapes the NIF does not answer. Yex's own
  # decoder: the same bytes the read path hands it today.
  defp via_yex(state, tail, kind) do
    case CrdtBridge.doc_from_state(state) do
      {:ok, doc} ->
        apply_all(doc, tail)
        text = if kind == :canvas, do: CanvasCodec.project(doc), else: CrdtBridge.project_doc(doc)
        {:ok, text, CrdtBridge.client_count(doc)}

      _ ->
        {:error, :undecodable}
    end
  end

  # A row that will not apply is skipped and the rest go on, as
  # `CrdtPersistence.apply_tail_rows/4` does today (the NIF does the same).
  defp apply_all(doc, tail), do: Enum.each(tail, &Yex.apply_update(doc, &1))
end
