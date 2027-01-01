defmodule Engram.Notes.CrdtText do
  @moduledoc """
  A note's text derived from its stored CRDT state plus its
  `crdt_update_log` tail, in one native call (`Engram.Native.crdt_text/2`,
  native/engram_native/src/crdt_text.rs). SQL phase 2 workstream B ("store
  the note body once"): readers derive the text from `crdt_ct`, and
  `note_bodies.content_ct` keeps only a text the state cannot carry.

  B0 (this module's first caller is `Engram.Notes.BodyDriftAudit`) proves
  the derive matches today's projection byte for byte (`content_hash` must
  not move: a moved hash is a paid re-embed) and is fast enough. B1 runs it
  beside a sample of real reads (`Engram.Notes.BodyShadow`), never serving
  its text; B2 switches the readers.

  The result equals `CrdtBridge.project/2` on a doc built from the same
  state and tail:

    * markdown (`:text`): Rust decodes the doc and reads the body and
      frontmatter parts; `Frontmatter.project/4` emits the YAML through
      the canonical Rust emit (`frontmatter_emit` NIF, #3036).
    * `:fallback` (a frontmatter value or order entry that is not a string)
      and canvas (`:canvas`, Jason's number formatting) project through Yex,
      exactly the code reads run today.

  Pinned by `test/engram/notes/crdt_text_golden_test.exs`.
  """

  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Native
  alias Engram.Notes.{CanvasCodec, CrdtBridge, Frontmatter}

  require Logger

  @bad_row_event [:engram, :notes, :crdt_derive_bad_row]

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

  A bad row is never silent (Todd 12-16): a state it refuses, and each tail
  row it skips (failed the bounds walk, did not decode or did not apply),
  goes through `bad_rows/3`, a warning with the hashed note id (`note_id:`
  in `opts`) plus a `#{inspect([:engram, :notes, :crdt_derive_bad_row])}`
  count, as `CrdtPersistence.apply_tail_rows/4` warns on a row it skips.
  """
  @spec derive(binary() | nil, [binary()], kind(), keyword()) ::
          {:ok, String.t(), non_neg_integer()} | {:error, error()}
  def derive(state, tail, kind, opts \\ [])

  def derive(state, tail, :text, opts) do
    case Native.crdt_text(state, tail) do
      {{:text, text}, clients, skipped} ->
        bad_rows(:tail_skipped, skipped, opts)
        {:ok, text, clients}

      {{:parts, body, order, values, raws}, c, skipped} ->
        bad_rows(:tail_skipped, skipped, opts)
        {:ok, Frontmatter.project(order, values, body, raws), c}

      {:fallback, _, _} ->
        via_yex(state, tail, :text, opts)

      {reason, _, _} when reason in [:unsafe, :undecodable] ->
        refused(reason, opts)
    end
  end

  def derive(state, tail, :canvas, opts), do: via_yex(state, tail, :canvas, opts)

  @doc """
  Reports `count` bad rows of one note: one warning (the note id only as
  its HMAC digest, never text) and one
  `#{inspect([:engram, :notes, :crdt_derive_bad_row])}` event, `%{count:
  count}` tagged `reason` (`:unsafe` / `:undecodable` for a refused state,
  `:tail_skipped` for skipped tail rows, `:tail_decrypt` for tail rows a
  caller could not decrypt). Nothing for 0.
  """
  @spec bad_rows(atom(), non_neg_integer(), keyword()) :: :ok
  def bad_rows(_reason, 0, _opts), do: :ok

  def bad_rows(reason, count, opts) when is_atom(reason) and count > 0 do
    :telemetry.execute(@bad_row_event, %{count: count}, %{reason: reason})

    Logger.warning(
      "crdt derive bad row",
      Metadata.with_category(:warning, :sync,
        note_hmac: hashed(opts[:note_id]),
        reason: reason,
        failed_count: count
      )
      |> Metadata.ship_to_loki()
    )
  end

  defp hashed(nil), do: nil
  defp hashed(note_id), do: HMAC.hash_id(note_id)

  defp refused(reason, opts) do
    bad_rows(reason, 1, opts)
    {:error, reason}
  end

  # Today's projection, for the shapes the NIF does not answer. Yex's own
  # decoder: the same bytes the read path hands it today.
  defp via_yex(state, tail, kind, opts) do
    case CrdtBridge.doc_from_state(state) do
      {:ok, doc} ->
        bad_rows(:tail_skipped, apply_all(doc, tail), opts)
        text = if kind == :canvas, do: CanvasCodec.project(doc), else: CrdtBridge.project_doc(doc)
        {:ok, text, CrdtBridge.client_count(doc)}

      _ ->
        refused(:undecodable, opts)
    end
  end

  # A row that will not apply is skipped and the rest go on, as
  # `CrdtPersistence.apply_tail_rows/4` does today (the NIF does the same).
  # Returns how many were skipped.
  defp apply_all(doc, tail), do: Enum.count(tail, &(Yex.apply_update(doc, &1) != :ok))
end
