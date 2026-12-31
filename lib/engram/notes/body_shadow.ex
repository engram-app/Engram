defmodule Engram.Notes.BodyShadow do
  @moduledoc """
  B1 shadow compare for "store the note body once" (SQL phase 2, spec
  `docs/superpowers/specs/2026-12-12-sql-phase2-db-cleanup-perf-design.md`
  section 3, "Shadow mode in prod"). On a sample of real body reads the
  text is derived from the stored CRDT state (`CrdtText.derive/4`) and
  compared with `content_ct` by the drift audit's classifier
  (`BodyDrift.classify/3`). Metrics only: the read still returns
  `content_ct`, nothing is written, no read is switched. Pass (B2 gate): 0
  `unexplained` for 7 days.

  ## Where it runs

  `Crypto.maybe_decrypt_note_fields/2` and `maybe_decrypt_note_body/2`, the
  decrypt points every body reader goes through, call `maybe_sample/2`
  after a body was decrypted. The request pays one flag read and, when
  sampled, one task start; the compare runs in a supervised task
  (`Engram.BoundedTask`, at most #{2} at a time, else the sample is dropped
  as `busy`), so it adds no latency to the read.

  The compare reads the stored body through
  `Crypto.decrypt_note_fields_stored/2`, so it still compares `content_ct`
  while the B2 read switch (`Engram.Notes.BodyRead`) is on.

  The task re-reads the row and its `crdt_update_log` tail in one statement
  (`Notes.fetch_note_with_tail/2`), so `content_ct` and `crdt_ct`
  come from the same snapshot (written together by `NoteBody.put!/2`) and a
  write racing the request cannot read as drift. As in the audit, a note
  with a tail compares its state-only text (the stored body lags the tail by
  design) and is tagged `tail: true`. Its tail rows are then also derived
  once, so a row the derive cannot decrypt or apply is warned about and
  counted (`CrdtText.bad_rows/3`, Todd 12-16), as B2's reads will see it.

  ## Switch

  `:body_shadow_permille` (a reviewed flag in prod and staging, a DB row on
  self-host): reads sampled per 1,000. Default 0: off, and 0 is the kill
  switch.

  ## Output

  `[:engram, :notes, :body_shadow]`, `%{count: 1}`, tagged `class`, `kind`
  (`:text`, `:canvas`, `:other`, `:unknown`) and `tail` (`:tail`,
  `:no_tail`), counted by `Engram.PromEx.Notes`. `class` is a `BodyDrift` class or `:tail_only`,
  `:empty`, `:null_state_with_content`, `:other` (not projectable),
  `:unsafe` / `:undecodable` (state refused), `:decrypt`, `:trashed`
  (soft-deleted: a catch-up page or a restore reads those; only the audit
  compares them), `:not_found` (hard-deleted since the read, or read inside
  the transaction that creates it), `:error` (a raise) or `:busy` (dropped). An
  `:unexplained` note logs one warning with its id as an HMAC digest only.
  Note text, titles and paths are never logged.
  """

  alias Engram.BoundedTask
  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.Notes
  alias Engram.Notes.{BodyDrift, BodyStamp, CrdtPersistence, CrdtText, Location, Note}
  alias Engram.ServiceConfig

  require Logger

  @event [:engram, :notes, :body_shadow]
  @max_in_flight 2
  @skip_key {__MODULE__, :skip}

  @doc """
  Samples this read for a compare, by `:body_shadow_permille`. Never
  blocks, raises or changes the read: always `:ok`.
  """
  @spec maybe_sample(Note.t(), map()) :: :ok
  def maybe_sample(%Note{id: id, content: content}, user)
      when is_binary(id) and is_binary(content) do
    if sampled?() do
      case BoundedTask.start(__MODULE__, @max_in_flight, fn -> compare(user, id) end) do
        :ok -> :ok
        :busy -> emit(:busy, :unknown, false)
      end
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  def maybe_sample(_note, _user), do: :ok

  defp sampled? do
    permille = ServiceConfig.get(:body_shadow_permille, 0)

    is_integer(permille) and permille > 0 and Process.get(@skip_key) != true and
      :rand.uniform(1000) <= permille
  end

  @doc """
  Reads in this process stop being sampled: the compare's own decrypts, and
  callers that already compare every note (the drift audit).
  """
  @spec skip_in_this_process() :: :ok
  def skip_in_this_process do
    Process.put(@skip_key, true)
    :ok
  end

  @doc "Compares one note now and emits the result. Returns its class."
  @spec compare(map(), Ecto.UUID.t()) :: atom()
  def compare(user, note_id) do
    skip_in_this_process()

    {class, kind, tail?} =
      try do
        check(user, note_id)
      rescue
        _ -> {:error, :unknown, false}
      catch
        _kind, _reason -> {:error, :unknown, false}
      end

    emit(class, kind, tail?)
    if class == :unexplained, do: warn(note_id, kind, tail?)
    class
  end

  defp check(user, note_id) do
    case Notes.fetch_note_with_tail(note_id, user.id) do
      {:ok, raw, tail} -> check_row(user, note_id, raw, tail)
      {:error, missing} -> {missing, :unknown, false}
    end
  end

  defp check_row(user, note_id, raw, tail) do
    tail? = tail != []

    with {:ok, plain} <- Crypto.decrypt_note_fields_stored(raw, user),
         {:ok, state} <- Crypto.decrypt_crdt_state(raw, user) do
      plain = Location.with_keyless_path(user, plain)
      kind = CrdtText.kind(plain.path)

      # A row that stores no text has nothing to compare: `plain` came from
      # the state too, and would count as a match.
      class =
        if BodyStamp.stamped?(raw.content_ciphertext),
          do: :state_only,
          else: classify(kind, state, tail?, plain)

      if kind && state && tail?, do: derive_tail(user, note_id, state, tail, kind)
      {class, kind || :other, tail?}
    else
      _ -> {:decrypt, :unknown, tail?}
    end
  end

  # The audit's rules (`BodyDrift.uncompared/4`): no state is not a compare.
  defp classify(kind, state, tail?, plain) do
    case BodyDrift.uncompared(kind, state, tail?, plain.content || "") do
      nil -> derive_classify(kind, state, plain)
      class -> class
    end
  end

  defp derive_classify(kind, state, %Note{} = plain) do
    case BodyDrift.derive_classify(kind, state, plain.content || "", plain.id, plain.version) do
      {:ok, class, _text, _clients} -> class
      {:error, reason} -> reason
    end
  end

  # The read B2 will serve for a note with a tail: state plus the tail. Only
  # its bad rows matter here (warned and counted inside the derive).
  defp derive_tail(user, note_id, state, tail, kind) do
    {updates, failed} =
      Enum.reduce(tail, {[], 0}, fn row, {ok, failed} ->
        case CrdtPersistence.decrypt_tail_row(row, user, note_id) do
          {:ok, update} when is_binary(update) -> {[update | ok], failed}
          _ -> {ok, failed + 1}
        end
      end)

    CrdtText.bad_rows(:tail_decrypt, failed, note_id: note_id)
    _ = CrdtText.derive(state, Enum.reverse(updates), kind, note_id: note_id)
    :ok
  end

  defp emit(class, kind, tail?) do
    :telemetry.execute(@event, %{count: 1}, %{class: class, kind: kind, tail: tail_tag(tail?)})
  end

  defp tail_tag(true), do: :tail
  defp tail_tag(false), do: :no_tail

  defp warn(note_id, kind, tail?) do
    Logger.warning(
      "body shadow unexplained mismatch",
      Metadata.with_category(:warning, :data,
        note_hmac: HMAC.hash_id(note_id),
        kind: kind,
        drift_kind: tail_tag(tail?)
      )
      |> Metadata.ship_to_loki()
    )
  end
end
