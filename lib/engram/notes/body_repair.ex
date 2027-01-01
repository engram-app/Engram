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

  Keeps both texts in version history as a linked pair and reads them back,
  then writes the chosen text through `Notes.upsert_note/4`, so devices get it,
  only if the row is still the one read. Then reads both copies again. `:undo`
  writes the replaced text of the newest pair back, unless the note was edited
  after the repair. It restores the text, not the old CRDT state.

  Outcomes: `would_repair`, `repaired`, `would_undo`, `undone`, `same`,
  `not_judged` (`:on` without `seen` and a side), `changed_since`,
  `edit_waiting`, `hash_not_stored` (the stored body is not the last text a save
  wrote), `not_restorable` (a save cannot hold the chosen text whole),
  `copy_failed`, `copy_missing`, `not_confirmed` (written, but it does not read
  back as chosen: look at it), `trashed`, `not_found`, `rotation_locked`,
  `unreadable`, `failed`.
  """
  import Ecto.Query

  alias Engram.Crypto
  alias Engram.Crypto.{HMAC, RotationGate, RotationInProgressError}
  alias Engram.{Notes, Repo}

  alias Engram.Notes.{
    BodyRead,
    CrdtBridge,
    CrdtPersistence,
    DriftedBody,
    DriftReason,
    Location,
    Note,
    NoteScan,
    Revision,
    Revisions
  }

  @max_listed 100
  @entry ~r/\A([0-9a-f]{64})(?::([0-9a-f]{16}):(stored|state))?\z/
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

  defp gated(user, vault, note_id, entry, mode) do
    RotationGate.gated(fn ->
      case read(user, vault, note_id) do
        {:ok, seen} when mode == :undo -> undo(seen)
        {:ok, seen} -> judge(seen, entry, mode)
        {:error, outcome} -> {outcome, []}
      end
    end)
  rescue
    RotationInProgressError -> {:rotation_locked, []}
  end

  # One read of the note: the row, both texts, and whether an edit waits.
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
         derived: derived,
         stored: stored || "",
         kind: kind,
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

  # Every write of either copy takes a fresh nonce, and every edit a seq.
  defp seen(raw) do
    [raw.id, raw.seq, raw.content_hash, raw.content_nonce, raw.crdt_state_nonce]
    |> :erlang.term_to_binary()
    |> HMAC.hash_id()
    |> binary_part(0, 16)
  end

  defp judge(seen, entry, mode) do
    cond do
      seen.derived == seen.stored -> {:same, []}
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

  defp undo(seen) do
    case pair(seen) do
      {:ok, replaced, chosen} ->
        cond do
          same?(seen, seen.derived, replaced) and seen.stored == seen.derived -> {:same, []}
          seen.waiting or not same?(seen, seen.derived, chosen) -> {:changed_since, []}
          not restorable?(seen, replaced) -> {:not_restorable, []}
          true -> {write(seen, replaced, :undone), []}
        end

      :none ->
        {:copy_missing, []}
    end
  end

  # Byte for byte; a canvas is rendered by the codec, so there the same data.
  defp same?(%{kind: :text}, a, b), do: a == b

  defp same?(%{kind: :canvas}, a, b) do
    case {Engram.Json.decode(a), Engram.Json.decode(b)} do
      {{:ok, x}, {:ok, y}} -> x == y
      _ -> a == b
    end
  end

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

  defp doc(%{state: state, note: note}),
    do: CrdtBridge.doc_from_state(state, CrdtBridge.lineage(note))

  # Both texts in history, linked, and read back. A run that died before its
  # write left the pair: it is used again, not doubled.
  defp kept?(seen, replaced, chosen) do
    match?({:ok, ^replaced, ^chosen}, pair(seen)) or
      (keep(seen, replaced, chosen) == :ok and
         match?({:ok, ^replaced, ^chosen}, pair(seen)))
  end

  defp keep(%{user: user, note: note}, replaced, chosen) do
    Repo.with_tenant!(user.id, fn ->
      # `drift`: retention skips it, and it may be the only copy.
      with {:ok, id} <-
             Revisions.keep_text(note, user, replaced, %{actor: "maintenance", origin: "drift"}),
           {:ok, _} <-
             Revisions.keep_text(note, user, chosen, %{
               actor: @result_actor,
               origin: "edit",
               restored_from_id: id
             }),
           do: :ok
    end)
  end

  # `{:ok, replaced, chosen}` of the note's newest repair.
  defp pair(%{user: user, note: note}) do
    Repo.with_tenant!(user.id, fn ->
      newest =
        from(chosen in Revision,
          join: replaced in Revision,
          on: replaced.id == chosen.restored_from_id and replaced.note_id == chosen.note_id,
          where: chosen.note_id == ^note.id and chosen.actor == @result_actor,
          order_by: [desc: chosen.id],
          limit: 1,
          select: {replaced, chosen}
        )

      with {replaced, chosen} <- Repo.one(newest),
           {:ok, old} <- Revisions.read_text(replaced, user),
           {:ok, new} <- Revisions.read_text(chosen, user) do
        {:ok, old, new}
      else
        _ -> :none
      end
    end)
  end

  # `expected_note:` refuses the write unless the locked row is the one read.
  # Merged into the state's own doc, so nothing of the stored body is taken for
  # text the writer left alone. `force:`: the chosen text may be the one a
  # reader sees already, while the other copy is not.
  defp write(%{user: user, vault: vault, note: note} = seen, text, done) do
    {:ok, doc} = doc(seen)

    opts = [
      actor: "maintenance",
      expected_note: note,
      merge_doc: doc,
      current_text: seen.derived,
      force: true
    ]

    case Notes.upsert_note(user, vault, %{"path" => note.path, "content" => text}, opts) do
      {:ok, _} -> if confirmed?(seen, text), do: done, else: :not_confirmed
      {:error, :stale_note} -> :changed_since
      _ -> :failed
    end
  end

  # Both copies, read again from the database.
  defp confirmed?(%{user: user, vault: vault, note: note} = seen, text) do
    case read(user, vault, note.id) do
      {:ok, now} ->
        not now.waiting and now.derived == now.stored and same?(seen, now.derived, text)

      _ ->
        false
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
      changed_state: labels(state),
      changed_body: labels(body)
    ]
  end

  defp facts(:canvas, %{derived: derived, stored: stored} = seen) do
    {:ok, doc} = doc(seen)

    [
      # `same`: a REST or MCP write from before #2737 stored the body, and the
      # state's cards are a device's. Which came last is not known.
      board_text: board_text(CrdtBridge.body_of(doc), stored),
      fields: labels(fields(derived, stored))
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
      characters_match?(String.codepoints(derived), String.codepoints(stored))
  end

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

  defp labels(counts),
    do: counts |> Enum.sort() |> Enum.map_join(" ", fn {name, n} -> "#{name}=#{n}" end)
end
