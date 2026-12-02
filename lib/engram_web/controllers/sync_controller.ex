defmodule EngramWeb.SyncController do
  use EngramWeb, :controller
  use OpenApiSpex.ControllerSpecs

  import Ecto.Query

  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Location, as: AttachmentLocation
  alias Engram.Crypto
  alias Engram.Crypto.PathCrypto
  alias Engram.Logger.Metadata
  alias Engram.Notes.CrdtUpdateLog
  alias Engram.Notes.Location
  alias Engram.Notes.Note
  alias Engram.Notes.NoteBody
  alias Engram.Notes.PathWrites
  alias Engram.Repo
  alias EngramWeb.Schemas

  require Logger

  operation(:manifest,
    operation_id: "sync-manifest",
    summary: "Get the full vault manifest",
    tags: ["Sync"],
    description:
      "Every live note + attachment path, content hash, and change seq, for sync " <>
        "reconciliation. Pass `since_seq` (the `change_seq` of a previous manifest) to " <>
        "short-circuit: when nothing has changed the response is just " <>
        "`{unchanged: true, change_seq}` with the body omitted.",
    parameters: [
      since_seq: [
        in: :query,
        type: :string,
        required: false,
        description:
          "Watermark from a prior manifest's `change_seq`; invalid values are ignored.",
        example: "1042"
      ]
    ],
    responses: [ok: {"Manifest", "application/json", Schemas.ManifestResponse}]
  )

  operation(:quiescence,
    operation_id: "sync-quiescence",
    summary: "Check whether the server still owes this vault sync work",
    tags: ["Sync"],
    description:
      "The vault's `change_seq`, the op-log feed's head `feed_seq`, and how many " <>
        "CRDT updates still await their checkpoint. A client whose catch-up cursor " <>
        "has reached `feed_seq` while both counts are 0 has seen every change the " <>
        "server will make on its own (`change_seq` also counts folder rows, which " <>
        "the feed never serves). " <>
        "`deferred_checkpoints` (held by a live room) is reported but is not " <>
        "owed work. `checkpoints_capped` is true when more pending checkpoints exist " <>
        "than the server reads per call; `pending_checkpoints` is then at least 1, " <>
        "never 0.",
    responses: [ok: {"Sync quiescence", "application/json", Schemas.SyncQuiescenceResponse}]
  )

  def quiescence(conn, _params) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    {current, feed, pending_updates} =
      Repo.with_tenant!(user.id, fn ->
        pending =
          Repo.one(from(l in CrdtUpdateLog, where: l.vault_id == ^vault.id, select: count()))

        # compat(plugin): moved_folder_feed - remove when plugin floor reaches WriteStop.s4_plugin/0 (#2523)
        # Both heads: the caller (e2e, which sends no plugin version) picks
        # by the plugin it waits on.
        feed =
          {Engram.Sync.feed_head(user, vault, moved: false), Engram.Sync.feed_head(user, vault)}

        {Engram.Vaults.raw_current_seq(vault.id), feed, pending}
      end)

    {owed, deferred, capped?} = checkpoint_counts(vault.id)

    json(conn, %{
      change_seq: current,
      feed_seq: elem(feed, 0),
      feed_seq_moved: elem(feed, 1),
      pending_crdt_updates: pending_updates,
      # Past the cap the unread jobs may be owed, so never report quiet.
      pending_checkpoints: if(capped?, do: max(owed, 1), else: owed),
      deferred_checkpoints: deferred,
      checkpoints_capped: capped?
    })
  end

  # A checkpoint is owed unless a live room holds it: CheckpointNote snoozes
  # while one is up, and the room materializes the note itself on exit (and
  # re-times the job; see `CheckpointNote`). A `scheduled` (snoozed) job with
  # no live room is still owed: the job is unique per note, so it absorbed the
  # enqueue of a room exit that has since happened. A key rotation also snoozes
  # it, but this endpoint answers 503 for the whole rotation.
  defp checkpoint_counts(vault_id) do
    {note_ids, capped?} =
      Engram.Jobs.pending_note_ids_for_vault(
        Engram.Workers.CheckpointNote,
        vault_id,
        ~w(available executing retryable scheduled)
      )

    owed = Enum.count(note_ids, &(is_binary(&1) and Engram.Notes.CrdtRegistry.lookup(&1) == nil))
    {owed, length(note_ids) - owed, capped?}
  end

  def manifest(conn, params) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault
    since = parse_since_seq(params["since_seq"])

    # Phase E1 (#1065): when the client's last-validated watermark still equals
    # the vault's change_seq, nothing in the vault has changed — skip the
    # decrypt-heavy full render entirely. Invalid/absent since_seq falls
    # through to the full manifest, never errors. One read-only snapshot
    # (`Repo.with_tenant_snapshot!/2`, as /vault/tree) reads the seq and,
    # only when it moved, the rows (see manifest_rows/3): the notes, the
    # folder rows and the moved notes' locations all come from one commit.
    {current, rows} =
      Repo.with_tenant_snapshot!(user.id, fn ->
        current = Engram.Vaults.raw_current_seq(vault.id)

        if since == current,
          do: {current, :unchanged},
          else: {current, manifest_rows(user, vault)}
      end)

    if rows == :unchanged do
      json(conn, %{unchanged: true, change_seq: current})
    else
      # Phase B.3: paths live only as ciphertext. Project ONLY the columns we
      # need (path ciphertext + nonce + content_hash) so a 10k-note vault
      # doesn't pull megabyte-sized `content_ciphertext` blobs into BEAM.
      # Decrypt path Elixir-side, then sort. Older `select: n` shape pulled
      # full rows + sorted in Elixir — measurable OOM risk on the largest
      # vault under load.
      # No DEK = brand-new user with zero writes. No notes/attachments are
      # possible without a DEK (every upsert provisions one), so short-circuit
      # to an empty manifest instead of crashing on `{:ok, dek}` match.
      case Crypto.get_dek(user) do
        {:ok, dek} ->
          render_manifest(conn, rows, dek, current)

        {:error, :no_dek} ->
          render_empty_manifest(conn, current)

        {:error, reason} ->
          # Anything else (:unrecognised_blob, a propagated unwrap_dek/2
          # failure) is a real crypto fault, not "this vault is empty".
          # Reaching render_empty_manifest here would be worse than a 500:
          # the plugin diffs this manifest against the local vault, so an
          # empty one reads as "every note was deleted remotely". Fail
          # loudly. Previously fell through to a CaseClauseError — same
          # 500, but with nothing logged to diagnose it.
          Logger.error(
            "sync manifest: DEK unavailable, refusing to render",
            Metadata.with_category(:error, :crypto,
              user_id: user.id,
              vault_id: vault.id,
              reason: Crypto.format_dek_error(reason)
            )
          )

          raise Crypto.DekUnavailableError, reason
      end
    end
  end

  defp parse_since_seq(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_since_seq(_), do: nil

  defp render_empty_manifest(conn, current_seq) do
    json(conn, %{
      notes: [],
      attachments: [],
      total_notes: 0,
      total_attachments: 0,
      change_seq: current_seq
    })
  end

  # MUST run inside the caller's with_tenant block.
  defp manifest_rows(user, vault, named_ok? \\ true) do
    # T3.6 — project `id` and `dek_version` so AAD-bound rows (v ≥ 2) can
    # reconstruct the bind string ("notes:path:<id>" / "attachments:path:<id>")
    # at decrypt time. Legacy rows (v = 1) decrypt with empty AAD.
    #
    # #1211: both fetches share the caller's with_tenant block (with the seq
    # read): they are adjacent, DB-only reads with nothing CPU-bound between
    # them. Decrypt (render_manifest/4) stays OUTSIDE the block on purpose:
    # holding a DB connection across CPU-bound decrypt work is the shape
    # behind the 2026-07-09 CRDT pool-exhaustion incident.
    # `crdt_head` from the note's body row (`NoteBody`), the rest from notes.
    # The notes read also answers whether the vault holds a folder moved
    # without a cascade (`Location.moved_column/1`, an uncorrelated EXISTS on
    # `folders_moved_live`, once per statement), so no statement of its own.
    moved = Location.moved_column(vault.id)

    # Names on (release N): ONE read, index-only on `notes_manifest_name`
    # (every stamped live note, with its location columns); the rows the
    # derived rule cannot serve get their stored path afterwards, by id
    # (`with_stored_paths/3`). Off (the kill switch, or names not filled
    # yet): release M's read of the stored paths, plus the locations
    # (`Location.listing_moves/3`).
    # The named read only while release N's write gate is open: it requires
    # a valid `notes_name_live`, so no two live notes share a folder row and
    # name, and no two share a derived path. Closed, M's read.
    # Once release P's drop has run, the named read whatever any flag says:
    # the full read below probes indexes P dropped (`notes_manifest*`).
    named =
      if named_ok? and
           (PathWrites.contracted?() or
              (Location.on?() and PathWrites.stop?())),
         do: complete_named(user, vault, moved)

    names? = is_list(named)

    notes =
      if names?,
        do: named,
        else:
          Repo.all(
            union_all(
              manifest_notes(user, vault, :short, moved),
              ^manifest_notes(user, vault, :long, moved)
            )
          )

    attachments =
      Repo.all(
        from(a in Attachment,
          where: a.user_id == ^user.id and a.vault_id == ^vault.id and is_nil(a.deleted_at),
          select:
            {a.id, fragment("uuid_send(?)", a.id), a.dek_version, a.path_ciphertext, a.path_nonce,
             a.content_hash, a.seq}
        )
      )

    # The folder-op wire's folder rows (#2523 S4), nil with its switch off;
    # and, in a vault holding a folder moved without a cascade (none before
    # S5), the notes' locations, so they are served where their folder rows
    # put them.
    moves =
      if names?,
        do: Location.listing_from(Enum.map(notes, &location_row(&1, vault.id))),
        else: Location.listing_moves(user, vault, notes)

    {notes, attachments, Engram.Folders.Wire.manifest_rows(vault), moves,
     if(names?, do: :named, else: :full)}
  end

  # The named read, or nil when it does not hold every live note of the
  # vault: a note missing from the manifest reads to the plugin as a remote
  # delete, and it trashes the file. The vault's live-note count rides the
  # same statement (`live__`, an index-only count on an index bound on the
  # vault: the planner takes `notes_folder_ref_live_id`, ManifestLocationFoldTest);
  # an empty read counts in a statement of its own. A gap is a live note
  # with no name stamp (which no writer leaves since the `note_name`
  # ledger): logged at error, counted as `keyless_unanchored`, and this
  # request falls back to release M's full read.
  defp complete_named(user, vault, moved) do
    rows = Repo.all(manifest_named_notes(user, vault, moved))

    live =
      case rows do
        [%{live__: live} | _] ->
          live

        [] ->
          Repo.one(
            from(n in Engram.Notes.scoped_live(user, vault),
              where: n.kind == "note",
              select: count()
            )
          )
      end

    case live - length(rows) do
      0 ->
        rows

      gap ->
        :telemetry.execute([:engram, :location, :keyless_unanchored], %{count: gap}, %{})
        unstamped(vault, gap, PathWrites.contracted?())
    end
  end

  # Before release P's drop the full read serves the gap at its stored path.
  # After it the full read runs on dropped indexes and raises on any row
  # written keyless (no stored path, no stamp to derive one). The drop's
  # gate leaves no such row and no writer clears a stamp, so this is a
  # writer bug: a manifest without the note would read to the plugin as a
  # remote delete, so the request is refused (503, the client retries).
  defp unstamped(vault, gap, false = _contracted) do
    Logger.error(
      "sync manifest: live notes without a name stamp, full read",
      Metadata.with_category(:error, :sync, vault_id: vault.id, not_derivable: gap)
    )

    nil
  end

  defp unstamped(vault, gap, true) do
    Logger.error(
      "sync manifest: live notes without a name stamp, refusing to render",
      Metadata.with_category(:error, :sync, vault_id: vault.id, not_derivable: gap)
    )

    raise EngramWeb.ManifestIncompleteError
  end

  # Every live note with a name stamp (prod: every live note), read
  # index-only from `notes_manifest_name`, whose predicate this states
  # verbatim (`Engram.Release.NotesPathExpand`): its key and INCLUDE columns
  # are all this reads. No stored path: `ct` is nil until
  # `with_stored_paths/3` fills it for the few rows that need it.
  defp manifest_named_notes(user, vault, moved) do
    from(n in Note,
      where:
        n.user_id == ^user.id and n.vault_id == ^vault.id and is_nil(n.deleted_at) and
          n.kind == "note" and not is_nil(n.name_stamp),
      select: %{
        id: n.id,
        raw: fragment("uuid_send(?)", n.id),
        v: n.dek_version,
        ct: type(^nil, :binary),
        nonce: n.path_nonce,
        hash: n.content_hash,
        seq: n.seq,
        folder_ref_id: n.folder_ref_id,
        name_ciphertext: n.name_ciphertext,
        name_nonce: n.name_nonce,
        name_stamp: n.name_stamp,
        live__:
          fragment(
            "(SELECT count(*) FROM notes c WHERE c.user_id = ? AND c.vault_id = ? AND c.deleted_at IS NULL AND c.kind = 'note')",
            type(^user.id, Ecto.UUID),
            type(^vault.id, Ecto.UUID)
          )
      }
    )
    |> NoteBody.join()
    |> select_merge(^Map.put(moved, :crdt_head, NoteBody.head_off_notes_scan()))
  end

  # The stored path ciphertext of the `rows` the derived rule left out
  # (`shown`: not derivable, a broken chain), read by primary key, so the
  # cost is those rows, never the vault (prod 2026-11-29: none). Rows read
  # by M's statement carry theirs already.
  defp with_stored_paths(user, rows, shown) do
    case for(r <- rows, is_nil(r.ct), not is_map_key(shown, r.id), do: r.id) do
      [] ->
        rows

      ids ->
        stored =
          Repo.with_tenant!(user.id, fn ->
            Repo.all(
              from(n in Note,
                where: n.id in ^ids and n.kind == "note",
                select: {n.id, {n.path_ciphertext, n.path_nonce, n.dek_version}}
              )
            )
          end)
          |> Map.new()

        Enum.map(rows, fn r ->
          case stored[r.id] do
            {ct, nonce, v} -> %{r | ct: ct, nonce: nonce, v: v}
            nil -> r
          end
        end)
    end
  end

  # The manifest's notes, in two halves of one statement (UNION ALL). A
  # path ciphertext up to 2,000 bytes is read index-only from
  # `notes_manifest`, which carries every column below. A longer one (no
  # total path cap, and a btree entry over 2,704 bytes refuses the write)
  # stays out of it and is read from the heap through the near-empty
  # `notes_manifest_long_path`. Each clause is its index predicate verbatim,
  # literal 2000 included, so a generic plan can prove it (migration
  # 20261103050000). The no-body head fallback probes `notes` by primary
  # key per row (`NoteBody.head_off_notes_scan/0`), so it does not pull
  # `crdt_head` into the scan. EngramWeb.SyncManifestPlanTest.
  defp manifest_notes(user, vault, half, moved) do
    from(n in Note,
      where:
        n.user_id == ^user.id and n.vault_id == ^vault.id and is_nil(n.deleted_at) and
          n.kind == "note",
      select: %{
        id: n.id,
        raw: fragment("uuid_send(?)", n.id),
        v: n.dek_version,
        ct: n.path_ciphertext,
        nonce: n.path_nonce,
        hash: n.content_hash,
        seq: n.seq
      }
    )
    |> path_half(half)
    |> NoteBody.join()
    |> select_merge(^Map.put(moved, :crdt_head, NoteBody.head_off_notes_scan()))
  end

  # A manifest row as `Location` reads one (`Location.listing_from/1`).
  defp location_row(row, vault_id) do
    Map.merge(
      Map.take(row, [
        :id,
        :folder_ref_id,
        :name_ciphertext,
        :name_nonce,
        :name_stamp,
        :moved__
      ]),
      %{
        vault_id: vault_id,
        deleted_at: nil,
        path_nonce: row.nonce,
        path_ciphertext: row.ct,
        dek_version: row.v
      }
    )
  end

  # A note under a folder moved without a cascade is served at the later of
  # its own seq and the move's (`Location.listing_seqs/1`).
  defp shown_seq(seq, nil), do: seq
  defp shown_seq(seq, moved), do: max(seq || 0, moved)

  defp path_half(query, :short),
    do: where(query, [n], fragment("octet_length(?) <= 2000", n.path_ciphertext))

  defp path_half(query, :long),
    do: where(query, [n], fragment("(octet_length(?) <= 2000) IS NOT TRUE", n.path_ciphertext))

  defp render_manifest(
         conn,
         {note_rows, attachment_rows, folder_rows, moves, mode},
         dek,
         current_seq
       ) do
    user = conn.assigns.current_user
    moved = Location.listing_paths(user, moves)
    moved_seqs = Location.listing_seqs(moves)
    note_rows = with_stored_paths(user, note_rows, moved)
    notes = listed_notes(note_rows, moved, moved_seqs, dek)

    cond do
      mode != :named or not shared_path?(notes) ->
        render_listed(conn, notes, note_rows, attachment_rows, folder_rows, dek, current_seq)

      PathWrites.contracted?() ->
        {notes, note_rows} = shared_at_stored(conn, notes, note_rows, moved, moved_seqs, dek)
        render_listed(conn, notes, note_rows, attachment_rows, folder_rows, dek, current_seq)

      true ->
        full_manifest(conn, dek)
    end
  end

  # One batch native call per column (`PathCrypto.decrypt_many!/3`): one key
  # schedule, AAD built in Rust from the raw ids selected above. Measured
  # 2-5x the per-row loop (docs/context/native-nifs.md). Parallel was
  # slower: copying results back rivals the AES-GCM work.
  defp listed_notes(note_rows, moved, moved_seqs, dek) do
    Crypto.measure_decrypt_batch(:manifest_notes, length(note_rows), fn ->
      fields = Enum.map(note_rows, &{&1.raw, &1.v, &1.ct, &1.nonce})

      paths =
        PathCrypto.listing_paths!(:notes, Enum.map(note_rows, & &1.id), fields, moved, dek)

      for {row, path} <- Enum.zip(note_rows, paths) do
        %{
          id: row.id,
          path: path,
          content_hash: row.hash,
          seq: shown_seq(row.seq, moved_seqs[row.id]),
          crdt_head: row.crdt_head
        }
      end
    end)
    |> Enum.sort_by(& &1.path)
  end

  # After release P's drop the full read has nothing to add over the named
  # read but the stored paths, which survive on every row written keyed
  # before the drop: the colliding notes are read by id (only those ids)
  # and each one that has a stored path is served at it, as M would. A
  # collision left (no stored path to tell them apart) refuses the manifest
  # (503): served, the plugin would trash the file at the path neither note
  # was served at.
  defp shared_at_stored(conn, notes, note_rows, moved, moved_seqs, dek) do
    shared = shared_ids(notes)
    note_rows = with_stored_paths(conn.assigns.current_user, note_rows, Map.drop(moved, shared))
    stored = for r <- note_rows, r.id in shared, is_binary(r.ct), do: r.id
    notes = listed_notes(note_rows, Map.drop(moved, stored), moved_seqs, dek)
    left? = shared_path?(notes)

    Logger.error(
      "sync manifest: two notes at one derived path, " <>
        if(left?, do: "refusing to render", else: "served at their stored paths"),
      Metadata.with_category(:error, :sync,
        user_id: conn.assigns.current_user.id,
        vault_id: conn.assigns.current_vault.id
      )
    )

    if left?, do: raise(EngramWeb.ManifestIncompleteError)
    {notes, note_rows}
  end

  defp shared_ids(notes) do
    notes
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn [a, b] ->
      if is_binary(a.path) and a.path == b.path, do: [a.id, b.id], else: []
    end)
    |> Enum.uniq()
  end

  # Backstop for the named read: two notes served at one path cannot happen
  # while `notes_name_live` holds (the read's gate), and would let the
  # plugin trash the file at the path neither note was served at. Logged at
  # error; this request is served by release M's full read.
  defp shared_path?(notes) do
    notes
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [a, b] -> is_binary(a.path) and a.path == b.path end)
  end

  defp full_manifest(conn, dek) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    Logger.error(
      "sync manifest: two notes at one derived path, full read",
      Metadata.with_category(:error, :sync, user_id: user.id, vault_id: vault.id)
    )

    {current, rows} =
      Repo.with_tenant_snapshot!(user.id, fn ->
        {Engram.Vaults.raw_current_seq(vault.id), manifest_rows(user, vault, false)}
      end)

    render_manifest(conn, rows, dek, current)
  end

  defp render_listed(conn, notes, note_rows, attachment_rows, folder_rows, dek, current_seq) do
    # Attachments shown under a folder moved without a cascade (S6 step 6),
    # read only when the notes read says the vault holds one (or holds no
    # note to say it).
    {att_paths, att_seqs} =
      cond do
        Location.folders_moved?(note_rows) ->
          AttachmentLocation.listing(
            conn.assigns.current_user,
            conn.assigns.current_vault.id,
            true
          )

        note_rows == [] ->
          AttachmentLocation.listing(conn.assigns.current_user, conn.assigns.current_vault.id)

        true ->
          {%{}, %{}}
      end

    attachments =
      Crypto.measure_decrypt_batch(:manifest_attachments, length(attachment_rows), fn ->
        fields =
          Enum.map(attachment_rows, fn {_, raw, v, ct, nonce, _, _} -> {raw, v, ct, nonce} end)

        Enum.zip_with(attachment_rows, PathCrypto.decrypt_many!(:attachments, fields, dek), fn
          {id, _, _, _, _, hash, seq}, path ->
            %{
              id: id,
              path: Map.get(att_paths, id, path),
              content_hash: hash,
              seq: shown_seq(seq, att_seqs[id])
            }
        end)
      end)
      |> Enum.sort_by(& &1.path)

    body =
      Engram.Folders.Wire.manifest(
        %{
          notes: notes,
          attachments: attachments,
          total_notes: length(notes),
          total_attachments: length(attachments),
          change_seq: current_seq
        },
        folder_rows,
        dek
      )

    json(conn, body)
  end
end
