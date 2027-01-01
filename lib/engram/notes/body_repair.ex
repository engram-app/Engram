defmodule Engram.Notes.BodyRepair do
  @moduledoc """
  Makes the two copies of a listed note's text one again (Engram#3395): the
  stored body (`content_ct`) and the text of its CRDT state, which contradict.
  A person names the notes and, for each, the copy that is right; nothing here
  picks a winner. Run by `Engram.Workers.BodyRepairRun`.

  ## How the copies came apart

  Text: a device cut an emoji in two (Yjs counts UTF-16 units). yrs before 0.28
  (y_ex before 0.14) kept the whole emoji on one side of the cut, so a deleted
  emoji beside another one that shares half of its units left the WRONG one: of
  `😀😁` with the first deleted it kept `😀`. That text was stored. yrs 0.28
  reads the same state as Yjs does, with U+FFFD for the half. So the stored
  character may be the neighbour the user deleted, not the one they kept:
  better than U+FFFD, not proven right.

  Canvas: until Engram#2737 a device's canvas edit reached only the state, and
  a REST or MCP write only the stored body and the doc's old text.

  ## Was the note edited since?

  Every save and checkpoint of a text note stores the text of the state it
  writes, so a text note whose copies differ, whose `content_hash` is the stored
  body's and which has no waiting edit was not edited since the copies came
  apart (`edited_after: no`). A canvas may have been, by a device before #2737,
  and nothing in the database says so: `unknown`. Hence an explicit side.

  ## An entry of the list

      <note_hmac>                       enough for `:dry_run` and `:undo`
      <note_hmac>:<seen>:stored         the stored body is right
      <note_hmac>:<seen>:state          the CRDT copy is right

  `seen` is in the dry run's line. It names the exact row that was judged: a
  note whose row moved since counts `changed_since` and is left alone.

  ## What `:on` does

  Keeps both texts in version history as a linked pair (`RevisionPair`) and
  reads them back, then writes the chosen text through `Notes.upsert_note/4`, only
  if the row is still the one read. Then reads both copies again. The write
  rebuilds the note's links and search index, whose text may be the other one.
  `:undo` writes the replaced text of the newest repair back, unless the note was
  edited after it. It restores the text, not the old CRDT state. A repair that
  died before its write left a pair under another actor, which `:undo` never
  takes; one that died right after it, before the pair was marked, cannot be
  undone here (both texts are in history).

  Markdown texts are compared without CR, and a save stores LF.

  ## Devices

  A connected device gets the repaired note. One that was offline, and had
  recorded the stored text's hash, skips the row at its next catch-up: after a
  `stored` repair the hash is the same, and the plugin takes an equal hash for
  an equal file. Its file stays as it is until the note is opened or edited
  there. The server has no small way to make it look: the hash must name the
  text, and a new lineage (`CrdtGeneration`) is a compaction.

  ## Key rotation

  The replaced text is kept as a `drift` version, which refuses the rotation of
  that user's key until #1713.

  Outcomes: `would_repair`, `repaired`, `would_undo`, `undone`, `same`,
  `not_judged` (`:on` without `seen` and a side), `changed_since`,
  `edit_waiting`, `hash_not_stored` (the stored body is not the last text a save
  wrote), `not_restorable` (a save cannot hold the chosen text whole),
  `copy_failed`, `copy_missing`, `copy_unreadable`, `not_confirmed` (written, but it does not read
  back as chosen: look at it), `trashed`, `not_found`, `rotation_locked`,
  `unreadable`, `failed`.
  """
  alias Engram.Crypto
  alias Engram.Crypto.HMAC
  alias Engram.Logger.Metadata
  alias Engram.{Notes, Repo}

  alias Engram.Notes.{
    BodyRead,
    CrdtBridge,
    CrdtPersistence,
    DriftedBody,
    DriftReason,
    LineEndings,
    Location,
    Note,
    NoteScan,
    Revision,
    RevisionPair
  }

  @max_listed 100
  # Reads of a note whose row moves while it is undone.
  @tries 3
  @entry ~r/\A([0-9a-f]{64})(?::([0-9a-f]{16}):(stored|state))?\z/
  # The chosen text before its write, and after: only the second can be undone.
  @pending_actor "body_repair"
  @result_actor "body_repair_result"
  @replacement "\u{FFFD}"
  # Standard JSON Canvas fields. Any other key is the user's: `other`.
  @fields ~w(type x y width height color text file subpath url label background backgroundStyle
             fromNode fromSide fromEnd toNode toSide toEnd)

  @type mode :: :dry_run | :on | :undo
  @type entry :: %{hmac: String.t(), seen: String.t() | nil, side: :stored | :state | nil}

  @doc "The list's entries, or `:error` for one that is malformed, repeated or too many."
  @spec parse(term()) :: {:ok, [entry()]} | :error
  def parse(list) when is_list(list) and length(list) <= @max_listed do
    entries = Enum.map(list, &entry/1)

    if :error in entries or entries != Enum.uniq_by(entries, & &1.hmac),
      do: :error,
      else: {:ok, entries}
  end

  def parse(_list), do: :error

  defp entry(line) when is_binary(line) do
    case Regex.run(@entry, line, capture: :all_but_first) do
      [hmac] -> %{hmac: hmac, seen: nil, side: nil}
      [hmac, seen, "stored"] -> %{hmac: hmac, seen: seen, side: :stored}
      [hmac, seen, "state"] -> %{hmac: hmac, seen: seen, side: :state}
      nil -> :error
    end
  end

  defp entry(_line), do: :error

  @doc """
  The outcome of one listed note and, where its copies differ, facts for the
  log: no text, title, path or key of the user's.
  """
  @spec run(map() | nil, map() | nil, Ecto.UUID.t(), entry(), mode()) :: {atom(), keyword()}
  def run(user, vault, note_id, entry, mode) do
    with {:error, _} <- NoteScan.safe(fn -> gated(user, vault, note_id, entry, mode) end),
         do: {:failed, []}
  end

  defp gated(user, vault, note_id, entry, mode, tries \\ @tries) do
    answer =
      RevisionPair.gated(fn ->
        case read(user, vault, note_id) do
          {:ok, seen} when mode == :undo -> undo(seen)
          {:ok, seen} -> judge(seen, entry, mode)
          {:error, outcome} -> outcome
        end
      end)

    case answer do
      # The row moved between the read and the write. An open note's checkpoint
      # does that without an edit, so an undo judges the note afresh. `:on` does
      # not: its side was chosen for the exact row in `entry.seen`.
      :moved when mode == :undo and tries > 1 ->
        gated(user, vault, note_id, entry, mode, tries - 1)

      :moved ->
        {:changed_since, []}

      outcome when is_atom(outcome) ->
        {outcome, []}

      {:moved, facts} ->
        {:changed_since, facts}

      answer ->
        answer
    end
  end

  # One read of the note: the row, both texts, and the text with the log's tail
  # (`current`, nil when a row of it cannot be read).
  defp read(user, vault, note_id) do
    with %Note{deleted_at: nil} = raw <- NoteScan.read_note(user, vault, note_id),
         nil <- vault.deleted_at,
         {:ok, dek} <- Crypto.get_dek(user),
         {:ok, derived, kind} <- BodyRead.derive(raw, dek),
         {:ok, %{content: stored}} <- Crypto.decrypt_stored_content(raw, dek),
         {:ok, state} <- Crypto.decrypt_crdt_state(raw, user),
         {:ok, note} <- Crypto.maybe_decrypt_note_fields(raw, user) do
      tail = Repo.with_tenant!(user.id, fn -> CrdtPersistence.tail_rows(note_id, vault.id) end)

      {:ok,
       %{
         user: user,
         vault: vault,
         note: Location.with_shown_path(user, note),
         state: state,
         current: current(state, user, note, tail, derived),
         derived: derived,
         stored: stored || "",
         kind: kind,
         tail: tail,
         waiting: tail != [],
         seen: seen(raw)
       }}
    else
      {:error, reason} when reason in [:owner_missing, :not_found] -> {:error, :not_found}
      %Note{} -> {:error, :trashed}
      %DateTime{} -> {:error, :trashed}
      _ -> {:error, :unreadable}
    end
  end

  defp current(_state, _user, _note, [], derived), do: derived

  defp current(state, user, note, tail, _derived) do
    case CrdtPersistence.strict_doc(state, user, note.id, tail) do
      {:ok, doc} -> CrdtBridge.project(doc, Location.with_shown_path(user, note).path)
      {:error, _} -> nil
    end
  end

  # Every write of either copy takes a fresh nonce, and every edit a seq.
  defp seen(raw) do
    [raw.id, raw.seq, raw.content_hash, raw.content_nonce, raw.crdt_state_nonce]
    |> :erlang.term_to_binary()
    |> HMAC.hash_id()
    |> binary_part(0, 16)
  end

  defp judge(seen, entry, mode) do
    cond do
      same?(seen, seen.derived, seen.stored) -> {:same, []}
      seen.waiting -> {:edit_waiting, facts(seen)}
      not hash_of_stored?(seen) -> {:hash_not_stored, facts(seen)}
      mode == :dry_run -> {:would_repair, facts(seen)}
      is_nil(entry.side) -> {:not_judged, []}
      entry.seen != seen.seen -> {:changed_since, []}
      true -> {repair(seen, entry.side), [side: entry.side]}
    end
  end

  defp hash_of_stored?(%{note: note, user: user, stored: stored}) do
    {:ok, key} = Crypto.dek_content_hash_key(user)
    DriftedBody.stored?(note, stored, key)
  end

  defp repair(seen, :stored), do: repair(seen, seen.derived, seen.stored)
  defp repair(seen, :state), do: repair(seen, seen.stored, seen.derived)

  defp repair(seen, replaced, chosen) do
    cond do
      not restorable?(seen, chosen) -> :not_restorable
      not kept?(seen, replaced, chosen) -> :copy_failed
      true -> write(seen, chosen, :repaired)
    end
  end

  defp undo(%{user: user, note: note} = seen) do
    case tenant(user, fn -> pair(note, user, @result_actor) end) do
      {:copy, outcome} ->
        outcome

      {:ok, texts} ->
        undone =
          RevisionPair.undo(seen.kind, seen.current, texts,
            restorable?: &restorable?(seen, &1),
            write: &write(seen, &1, :undone)
          )

        if undone == :same_as_before, do: :same, else: undone
    end
  end

  defp same?(%{kind: kind}, a, b), do: RevisionPair.same?(kind, a, b)

  # The save, tried on a doc of its own.
  defp restorable?(seen, text) do
    %{note: note} = seen

    with {:ok, doc} <- doc(seen),
         {:ok, _} <-
           CrdtBridge.merge_plaintext_into_doc(
             doc,
             text,
             CrdtBridge.merge_opts(note.path, note.id)
           ) do
      same?(seen, CrdtBridge.project(doc, note.path), text)
    else
      _ -> false
    end
  end

  # The doc a write continues: the state, and a tail that changes no text (the
  # room's log of the repair, when undone before the next checkpoint). Only the rows
  # `read/3` judged: an edit logged since is not in this doc, so the write keeps it.
  defp doc(%{state: state, note: note, user: user} = seen) do
    with {:ok, doc} <- CrdtBridge.doc_from_state(state, CrdtBridge.lineage(note)) do
      replay = fn -> CrdtPersistence.apply_tail_rows(doc, user, note.id, seen.tail) end
      _ = if seen.tail != [] and seen.current != nil, do: tenant(user, replay)
      {:ok, doc}
    end
  end

  # Both texts in history, linked, and read back. A run that died before its
  # write left the pair: it is used again, not doubled.
  defp kept?(%{user: user, note: note}, replaced, chosen) do
    tenant(user, fn ->
      reads? = fn -> pair(note, user, @pending_actor) == {:ok, {replaced, chosen}} end
      # `drift`: retention skips it, and it may be the only copy.
      old = {replaced, %{actor: "maintenance", origin: "drift"}}
      new = {chosen, %{actor: @pending_actor, origin: "edit"}}

      reads?.() or (match?({:ok, _}, RevisionPair.keep(note, user, old, new)) and reads?.())
    end)
  end

  defp pair(note, user, actor),
    do: note.id |> RevisionPair.newest(actor) |> RevisionPair.read(user)

  # The repair is written: its pair can be undone.
  defp written(%{user: user, note: note}) do
    tenant(user, fn ->
      with %Revision{} = chosen <- RevisionPair.newest(note.id, @pending_actor),
           do: chosen |> Ecto.Changeset.change(actor: @result_actor) |> Repo.update!()
    end)
  end

  defp tenant(user, fun), do: Repo.with_tenant!(user.id, fun)

  # `expected_note:` refuses the write unless the locked row is the one read.
  # Merged into the state's own doc, so nothing of the stored body is taken for
  # text the writer left alone. `force:`: the chosen text may be the one a
  # reader sees already, while the other copy is not. `reindex:`: for the same
  # reason the hash may not change, while the index holds the other text.
  defp write(%{user: user, vault: vault, note: note} = seen, text, done) do
    {:ok, doc} = doc(seen)

    opts = [
      actor: "maintenance",
      expected_note: note,
      merge_doc: doc,
      current_text: seen.current,
      force: true,
      reindex: true
    ]

    case Notes.upsert_note(user, vault, %{"path" => note.path, "content" => text}, opts) do
      {:ok, _} ->
        _ = if done == :repaired, do: written(seen)
        if confirmed?(seen, text), do: done, else: :not_confirmed

      {:error, :stale_note} ->
        :moved

      _ ->
        :failed
    end
  end

  # Both copies, and the text with the log's tail: an open note's room logs the
  # repair itself, so a tail is an edit only if it reads otherwise.
  defp confirmed?(%{user: user, vault: vault, note: note} = seen, text) do
    case read(user, vault, note.id) do
      {:ok, now} -> Enum.all?([now.derived, now.stored, now.current], &same?(seen, &1, text))
      _ -> false
    end
  end

  # What a person needs to choose a side, without a word of the note.
  defp facts(%{kind: kind} = seen) do
    [
      seen: seen.seen,
      kind: kind,
      edited_after: edited_after(seen),
      state_bytes: byte_size(seen.derived),
      body_bytes: byte_size(seen.stored),
      saved_on: seen.note.updated_at && Date.to_iso8601(seen.note.updated_at),
      restorable: restorable?(seen, seen.stored)
    ] ++ facts(kind, seen)
  end

  defp facts(:text, %{derived: derived, stored: stored}) do
    %{state: state, body: body} = DriftReason.changed(derived, stored)

    [
      replacement_only: replacement_only?(derived, stored),
      changed_state: Metadata.labels(state),
      changed_body: Metadata.labels(body)
    ]
  end

  defp facts(:canvas, %{derived: derived, stored: stored} = seen) do
    {:ok, doc} = doc(seen)

    [
      # `same`: a REST or MCP write from before #2737 stored the body, and the
      # state's cards are a device's. Which came last is not known.
      board_text: board_text(CrdtBridge.body_of(doc), stored),
      fields: Metadata.labels(fields(derived, stored))
    ]
  end

  defp edited_after(%{waiting: true}), do: :waiting
  defp edited_after(%{kind: :canvas}), do: :unknown
  defp edited_after(%{kind: :text}), do: :no

  defp board_text("", _stored), do: :none
  defp board_text(text, text), do: :same
  defp board_text(_text, _stored), do: :other

  @doc "Whether `stored` is `derived` with one character for each U+FFFD, and nothing else."
  @spec replacement_only?(String.t(), String.t()) :: boolean()
  def replacement_only?(derived, stored) do
    String.contains?(derived, @replacement) and
      characters_match?(points(derived), points(stored))
  end

  defp points(text), do: text |> LineEndings.to_lf() |> String.codepoints()

  defp characters_match?([@replacement | a], [_ | b]), do: characters_match?(a, b)
  defp characters_match?([c | a], [c | b]), do: characters_match?(a, b)
  defp characters_match?(a, b), do: a == [] and b == []

  @doc """
  How many cards and edges of two boards differ in each standard JSON Canvas
  field, every other key as `other`; `only_in_state` and `only_in_body` count
  those one side lacks.
  """
  @spec fields(String.t(), String.t()) :: %{optional(String.t()) => pos_integer()}
  def fields(derived, stored) do
    with {:ok, state} <- Engram.Json.decode(derived),
         {:ok, body} <- Engram.Json.decode(stored) do
      for list <- ["nodes", "edges"], reduce: %{} do
        acc -> count_fields(by_id(state[list]), by_id(body[list]), acc)
      end
    else
      _ -> %{"unreadable" => 1}
    end
  end

  defp by_id(items) when is_list(items),
    do: for(%{"id" => id} = item <- items, into: %{}, do: {id, item})

  defp by_id(_items), do: %{}

  defp count_fields(state, body, acc) do
    acc
    |> add("only_in_state", map_size(Map.drop(state, Map.keys(body))))
    |> add("only_in_body", map_size(Map.drop(body, Map.keys(state))))
    |> then(fn acc ->
      for {id, a} <- state,
          b = body[id],
          key <- Map.keys(Map.merge(a, b)),
          Map.fetch(a, key) != Map.fetch(b, key),
          reduce: acc do
        acc -> add(acc, if(key in @fields, do: key, else: "other"), 1)
      end
    end)
  end

  defp add(acc, _name, 0), do: acc
  defp add(acc, name, n), do: Map.update(acc, name, n, &(&1 + n))
end
