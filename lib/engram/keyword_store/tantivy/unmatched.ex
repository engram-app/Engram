defmodule Engram.KeywordStore.Tantivy.Unmatched do
  @moduledoc """
  What a bulk push (`Tantivy.Bulk`) says and does about chunk rows that match
  none of the note's current chunks (`Engram.Indexing.keyword_docs/3`).
  Dropped in silence, their points stayed in the note's `keep` set with no
  doc, so every daily diff pushed the note again (192 prod notes, 2026-12-19
  to 12-21).

  `keyword_docs/3` now covers such rows with the note's own unmatched text, so
  kwsearch is complete and equal to Postgres after one push, for free. A
  re-index would only cut the note's points at today's chunk edges.

  Every such note is counted (`[:engram, :keyword_reconcile, :unmatched]`:
  `notes`, `points`, and what a re-index would embed: `chunks`, `tokens`) and
  logged with ids and that cost, by `outcome`:

    * `:edited`: its content changed since its last index, so its own index
      pass is due and rewrites the rows. Its rows have no doc until then. Not
      logged or priced.
    * `:covered`: done. The only other outcome unless the paid re-index is on.

  ## The paid re-index

  Off by default (`:keyword_repair_reembed`, a flags file key): a deploy or a
  daily walk never spends money by itself. On, a note the walk pushes is also
  queued for `RebuildStaleNote.enqueue_reread/2`:

    * `:reindex`: queued.
    * `:tried`: queued today already, or on #{3} days for this content.
    * `:capped`: #{1_000} notes are already being tracked.
    * `:held`: it would pass the day's token cap, or could not be priced.

  Turning it on does not bring back notes already covered: they equal Postgres,
  so only a full walk pushes them again.

  It reuses the vector of every chunk whose fingerprint still matches (0
  Voyage tokens). All of it together may cost #{20_000_000} estimated tokens a
  UTC day (`Indexing.rebuild_estimate/2`): $2.40 on voyage-4-large, $0.40 on
  voyage-4-lite. The estimate is a token per 4 bytes; dense text (CJK) can
  bill up to about 3 times that. The jobs are paced by the maintenance token
  bucket.

  The tries are a persisted map (`Engram.Maintenance.Cursor`) of note id to
  content hash, last day and count. An entry goes when a push finds every row
  of the note matched, else #{30} days after its last try.
  """

  alias Engram.EmbedModels
  alias Engram.Indexing
  alias Engram.Logger.Metadata
  alias Engram.Maintenance.Cursor
  alias Engram.Notes.Note
  alias Engram.ServiceConfig
  alias Engram.Workers.RebuildStaleNote

  require Logger

  @cursor "keyword_unmatched"
  # ponytail: one JSON row, ~130 bytes a note. A table if this ever fills.
  @max_notes 1_000
  @max_tries 3
  @forget_days 30
  @tokens_cursor "keyword_unmatched_tokens"
  @daily_tokens 20_000_000
  @event [:engram, :keyword_reconcile, :unmatched]

  @doc """
  Handles one push of `user`'s notes: `unmatched` maps a note id to
  `{decrypted note, rows that match no chunk}`, `matched` lists the notes
  whose every row matches (or that are gone). Called outside any transaction, under the
  reconcile's run lock.
  """
  @spec handle(map(), %{String.t() => {Note.t(), pos_integer()}}, [String.t()]) :: :ok
  def handle(user, unmatched, matched) do
    before = Cursor.get(@cursor) || %{}
    today = Date.to_iso8601(Date.utc_today())
    expired = Date.utc_today() |> Date.add(-@forget_days) |> Date.to_iso8601()

    kept =
      before
      |> Map.drop(matched)
      |> Map.reject(fn {_id, %{"on" => on}} -> on <= expired end)

    tried =
      Enum.reduce(unmatched, kept, fn {id, {note, points}}, tried ->
        tries = tries(tried[id], note)
        outcome = outcome(note, tried, tries, today)
        cost = if outcome != :edited, do: cost(note, user)
        outcome = if outcome == :reindex, do: booked(cost, today), else: outcome
        report(user, id, points, outcome, cost)

        if outcome == :reindex do
          :ok = RebuildStaleNote.enqueue_reread(id, user.id)
          Map.put(tried, id, %{"tag" => tag(note), "on" => today, "tries" => tries + 1})
        else
          tried
        end
      end)

    if tried == before, do: :ok, else: Cursor.put(@cursor, tried)
  end

  # How often this content was queued before.
  defp tries(%{"tag" => tag, "tries" => n}, note), do: if(tag == tag(note), do: n, else: 0)
  defp tries(nil, _note), do: 0

  defp outcome(note, tried, tries, today) do
    cond do
      note.content_hash == nil or note.content_hash != note.embed_hash -> :edited
      not reembed?() -> :covered
      tries >= @max_tries or (tries > 0 and tried[note.id]["on"] == today) -> :tried
      map_size(tried) >= @max_notes and not is_map_key(tried, note.id) -> :capped
      true -> :reindex
    end
  end

  @doc "Estimated embedding tokens these re-indexes may cost a UTC day."
  @spec daily_tokens() :: pos_integer()
  def daily_tokens, do: @daily_tokens

  @doc "True while the paid re-index is switched on (default off)."
  @spec reembed?() :: boolean()
  def reembed?, do: ServiceConfig.get(:keyword_repair_reembed, false) == true

  # `{chunks, tokens}` a re-index of `note` would embed, nil if it cannot be
  # priced. No Voyage call.
  defp cost(note, user) do
    case Indexing.rebuild_estimate(note, user) do
      {:ok, est} -> {est.new_points, est.est_tokens}
      {:error, _reason} -> nil
    end
  end

  # Books the re-index's cost against the day's cap: `:reindex`, or `:held`
  # when it does not fit. The run lock makes the read and write safe.
  defp booked(nil, _today), do: :held

  defp booked({_chunks, tokens}, today) do
    spent =
      case Cursor.get(@tokens_cursor) do
        %{"on" => ^today, "tokens" => tokens} -> tokens
        _another_day -> 0
      end

    if tokens == 0 or spent + tokens <= @daily_tokens do
      :ok = Cursor.put(@tokens_cursor, %{"on" => today, "tokens" => spent + tokens})
      :reindex
    else
      :held
    end
  end

  # The content hash is keyed per user (`Crypto.dek_content_hash_key/1`).
  defp tag(note), do: String.slice(note.content_hash || "", 0, 16)

  defp report(user, note_id, points, outcome, cost) do
    {chunks, tokens} = cost || {0, 0}

    :telemetry.execute(
      @event,
      %{notes: 1, points: points, chunks: chunks, tokens: tokens},
      %{outcome: outcome}
    )

    # An edited note is routine: its own pass is on the way.
    if outcome != :edited do
      Logger.warning(
        "keyword docs: chunk rows match no current chunk (#{outcome}), " <>
          would_embed(cost, user),
        Metadata.with_category(:warning, :search,
          user_id: user.id,
          note_id: note_id,
          total_count: points,
          reason: outcome
        )
      )
    end

    :ok
  end

  # In the message: numbers only, and every formatter prints it.
  defp would_embed(nil, _user), do: "re-index cost unknown"

  defp would_embed({chunks, tokens}, user) do
    usd = tokens * EmbedModels.price(EmbedModels.doc_model(user)) / 1.0e12

    "a re-index would embed #{chunks} chunks, #{tokens} tokens, " <>
      "$#{:erlang.float_to_binary(usd, decimals: 6)}"
  end
end
