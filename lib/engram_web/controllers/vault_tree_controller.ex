defmodule EngramWeb.VaultTreeController do
  @moduledoc """
  One read for the web file tree.

  The tree needs every folder, note and attachment in the vault at once.
  `/api/folders/list?folder=` was built for the plugin, which walks one
  folder at a time, so the SPA was firing one request per folder — 20-33
  requests moving 39.5 KB, serialized 6-at-a-time by the HTTP/1.1
  connection limit, up to 5.6s of pure queueing before the last one was
  even sent. This is that same data in one response.

  Payload is deliberately minimal: `noteToTreeItem` derives title and
  extension from `path`, so `title`, `tags`, `version`, `mtime`,
  `content_hash` and `crdt_head` are all omitted. Reusing the sync
  manifest was rejected for exactly that reason — it carries ~128 bytes
  per note of hashes the tree never reads (~1.3 MB at 10k notes).
  """
  use EngramWeb, :controller
  use OpenApiSpex.ControllerSpecs

  alias Engram.Attachments
  alias Engram.Crypto
  alias Engram.Logger.Metadata
  alias Engram.Notes
  alias Engram.Notes.Location
  alias Engram.Notes.TreeGate
  alias Engram.Repo
  alias Engram.Vaults
  alias EngramWeb.ETag
  alias EngramWeb.Schemas

  require Logger

  operation(:show,
    operation_id: "vault-tree",
    summary: "Get the whole vault tree in one read",
    tags: ["Vaults"],
    description: "Every folder, note and attachment the file tree renders, in one response.",
    responses: [ok: {"Vault tree", "application/json", Schemas.VaultTreeResponse}]
  )

  def show(conn, _params) do
    user = conn.assigns.current_user
    vault = conn.assigns.current_vault

    # Nothing moved since the client's copy: one seq read, no slot.
    # One build per vault at a time: it holds every row and the encoded body,
    # and a client that went away does not stop it. The wait holds no database
    # connection. Sent after the slot is back, so a slow download holds none.
    conn =
      unchanged(conn, user, vault) ||
        TreeGate.run(vault.id, fn -> build(conn, user, vault) end)

    send_resp(conn)
  end

  # The 304, or nil. A real DEK fault still 500s in `build/3` rather than
  # hiding behind one.
  defp unchanged(conn, user, vault) do
    if get_req_header(conn, "if-none-match") != [] and dek_usable?(Crypto.get_dek(user)) do
      seq = Repo.with_tenant!(user.id, fn -> Vaults.raw_current_seq(vault.id) end)
      etag = etag(user, vault, seq, Location.on?())
      if ETag.matches?(conn, etag), do: conn |> put_cache_headers(etag) |> resp(304, "")
    end
  end

  defp put_cache_headers(conn, etag) do
    conn
    |> put_resp_header("etag", etag)
    # Per-user, per-vault body: a browser may keep it but must revalidate
    # every time, and no shared cache may store it. Not on the Cloudflare
    # Cache Rule (docs/context/edge-cache-request-varying-headers.md).
    |> put_resp_header("cache-control", "private, no-cache")
  end

  defp build(conn, user, vault) do
    # Computed once, before the transaction opens — no DB access (a pure
    # struct decrypt), so nothing is lost by resolving it up front instead
    # of inside with_tenant. Branching on the precomputed value below (never
    # calling Crypto.get_dek/1 again) means a DEK failure doesn't also pay
    # for the note/folder/attachment queries it can't use.
    dek_result = Crypto.get_dek(user)
    # Read once: the ETag and the payload's shape must agree.
    names? = Location.on?()

    # One with_tenant block for every DB read this endpoint needs (was 5:
    # current_seq + notes + folder counts + folder markers + attachments,
    # each its own transaction). Decrypt happens entirely below, OUTSIDE
    # this block — holding a DB connection across that CPU-bound work is
    # the shape behind the 2026-07-09 CRDT pool-exhaustion incident (#1211).
    # One snapshot (`Repo.with_tenant_snapshot!/2`): the seq, the etag and
    # every row set below agree, so a folder count cannot disagree with the
    # rows it is shown beside.
    raw =
      Repo.with_tenant_snapshot!(user.id, fn ->
        seq = Vaults.raw_current_seq(vault.id)
        etag = etag(user, vault, seq, names?)

        case dek_result do
          {:ok, _} ->
            folder_rows = Notes.raw_folder_count_rows(user, vault)

            %{
              seq: seq,
              etag: etag,
              note_rows: Notes.raw_tree_note_rows(user, vault),
              folder_rows: folder_rows,
              attachment_rows: Attachments.raw_tree_rows(user, vault),
              moves: moves(user, vault, folder_rows, names?)
            }

          _ ->
            # No usable DEK: nothing decryptable exists to fetch (:no_dek) or
            # the caller is about to 500 without using rows anyway (any other
            # error) — skip the note/folder/attachment queries entirely.
            %{seq: seq, etag: etag}
        end
      end)

    conn = put_cache_headers(conn, raw.etag)

    case {raw, dek_result} do
      {_, {:ok, dek}} ->
        render_tree(conn, raw, dek, user, names?)

      {_, {:error, :no_dek}} ->
        # Brand-new user, zero writes yet: every upsert provisions a DEK, so
        # no DEK means nothing encrypted exists to render.
        put_json(conn, empty_tree(raw.seq))

      {_, {:error, reason}} ->
        # Anything else (:unrecognised_blob, a propagated unwrap_dek/2
        # failure) is a real crypto fault, not "no notes yet" — rendering an
        # empty tree here would tell the user their vault is gone when it
        # isn't. Log with enough to diagnose and let it fail loudly (500)
        # instead of disguising it as an empty vault. A transient load
        # failure (a stalled KMS call) raises as a retryable 503 instead.
        Logger.error(
          "vault tree: DEK unavailable, refusing to render",
          Metadata.with_category(:error, :crypto,
            user_id: user.id,
            vault_id: vault.id,
            reason: Crypto.format_dek_error(reason)
          )
        )

        raise Crypto.DekUnavailableError, reason
    end
  end

  # Every write to a note, folder marker or attachment row takes a fresh seq
  # from vaults.change_seq (Vaults.next_seq!/1), the same invariant the sync
  # manifest's `since_seq` short-circuit relies on, so the seq alone tracks
  # the payload. Writes that skip it (DEK rotation, AAD rebind) re-encrypt
  # the same plaintext and change nothing the tree shows. user and vault ids
  # keep a tag unusable against another tree (two fresh vaults share seq 0);
  # the release version (and the name-reads switch) retires every tag when
  # the payload shape changes.
  defp etag(user, vault, seq, names?) do
    vsn = Application.spec(:engram, :vsn)
    # The name reads change the payload's shape (`folder_tree`, `folder_id`),
    # so flipping their switch retires every tag too.
    names = if names?, do: "n", else: "p"
    hash = :crypto.hash(:sha256, "#{user.id}:#{vault.id}:#{seq}:#{vsn}:#{names}")
    ~s(") <> Base.url_encode64(binary_part(hash, 0, 16), padding: false) <> ~s(")
  end

  # Where each note sits by its folder row and name. With names on, its chain
  # comes out of the folder rows already read: a recursive read of them again
  # was most of the time this held its connection on a vault of thousands of
  # folders. Names off, only a vault with a moved folder needs it.
  defp moves(user, vault, rows, true),
    do: Location.listing_moves_from(user, vault, Notes.live_folder_rows(rows))

  defp moves(user, vault, _rows, false), do: Location.vault_moves(user, vault)

  defp dek_usable?({:ok, _}), do: true
  defp dek_usable?({:error, :no_dek}), do: true
  defp dek_usable?(_), do: false

  defp empty_tree(current_seq) do
    %{folders: [], notes: [], attachments: [], change_seq: current_seq}
  end

  # `json/2` without the send.
  defp put_json(conn, body) do
    conn
    |> put_resp_content_type("application/json")
    |> resp(200, Phoenix.json_library().encode_to_iodata!(body))
  end

  defp render_tree(conn, raw, dek, user, names?) do
    moved = Location.listing_paths(user, raw.moves)

    notes =
      Notes.decrypt_tree_note_rows(raw.note_rows, dek, moved)

    # Additive: each note's `folder_id` and `name`, and `folder_tree:
    # [%{id, parent_id, name}]` (folder rows; `folders` keeps its counts
    # shape for the SPA). Both absent with names off.
    listing = Notes.folder_listing(raw.folder_rows, dek)

    {notes, extra} =
      if names? do
        {notes, tree} = Location.place_in(notes, listing.tree)
        {notes, %{folder_tree: tree}}
      else
        {notes, %{}}
      end

    folders = Notes.combine_folders_payload(listing.counts, listing.explicit)
    chains = Notes.live_folder_rows(raw.folder_rows)
    attachments = Attachments.decrypt_tree_rows(raw.attachment_rows, user, chains)

    put_json(
      conn,
      Map.merge(extra, %{
        folders: folders,
        notes: Enum.sort_by(notes, & &1.path),
        # decrypt_tree_rows/2 carries content_hash for the sync-facing listing;
        # the tree never reads it, and the whole point of this endpoint is that
        # it does not ship per-file hashes (see the moduledoc). Dropped here so
        # the attachment half keeps the promise the notes half already makes.
        attachments:
          attachments |> Enum.sort_by(& &1.path) |> Enum.map(&Map.delete(&1, :content_hash)),
        change_seq: raw.seq
      })
    )
  end
end
