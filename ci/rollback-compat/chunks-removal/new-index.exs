# Phase 2, on NEW (R4): index the three chunk notes through R4's own commit,
# Indexing.commit_index/2, so the chunk_points write, ChunkRows.retire!/1
# (a no-op once copied?/0 is true, as on SaaS) and the recount are R4's.
# Not through EmbedNote: its prepare step needs the vector store this stack
# lacks. The rows are what a pass that reuses every point writes: one per
# chunk of the real parser (Engram.Parsers.Markdown), the chunk's real
# slice_sum, so a hit's display text is re-derived from the note. Reused
# points skip the pre-commit purge; the post-commit stale delete has nothing
# to delete.
#
# Point ids are derived from (path, position), the same derivation as
# hits-probe.exs, so the probe can ask for a note's points on OLD without
# reading either chunk table to find them.
#
# Prints COPIED (ChunkRows.copied?/0), then per note:
#   INDEXED <path> <note id> points=<n> chunks=<n> term=<n>
#   POINT <path> <point id> <sha256 of the chunk text>
import Ecto.Query

alias Engram.{Crypto, Indexing, Notes, Repo}
alias Engram.Accounts.User
alias Engram.Indexing.ChunkRows
alias Engram.Notes.{Chunk, ChunkPoint}
alias Engram.Parsers.Markdown
alias Engram.Vaults.Vault

term = "quillvortex2824"
paths = ["r4-alpha.md", "r4-beta.md", "r4-decoy.md"]

point_id = fn path, pos ->
  <<b::binary-16, _::binary>> = :crypto.hash(:sha256, "rbc chunks-removal #{path} #{pos}")
  {:ok, id} = Ecto.UUID.load(b)
  id
end

IO.puts("COPIED=#{ChunkRows.copied?()}")

[vault] = Repo.cross_tenant(fn -> Repo.maintenance().all(Vault) end)
user = Repo.cross_tenant(fn -> Repo.maintenance().get!(User, vault.user_id) end)
{:ok, dek} = Crypto.get_dek(user)
ck = Crypto.dek_content_hash_key_from_bytes(dek)
sha = &Base.encode16(:crypto.hash(:sha256, &1), case: :lower)

for path <- paths do
  {:ok, found} = Notes.get_note(user, vault, path)
  {:ok, row} = Notes.fetch_note_for_worker(found.id, user.id)
  {:ok, note} = Crypto.maybe_decrypt_note_fields(row, user)
  note = Notes.Location.with_path(user, note)

  built =
    for c <- Markdown.parse(note.content, note.path) do
      id = point_id.(path, c.position)
      hmac = Base.encode16(:crypto.mac(:hmac, :sha256, ck, c.context_text), case: :lower)

      {%{
         note_id: note.id,
         user_id: note.user_id,
         vault_id: note.vault_id,
         position: c.position,
         char_start: c.char_start,
         char_end: c.char_end,
         token_count: nil,
         qdrant_point_id: id,
         context_hmac: hmac,
         member_hmacs: nil
       },
       %{
         point_id: id,
         note_id: note.id,
         user_id: note.user_id,
         char_start: c.char_start,
         char_end: c.char_end,
         token_count: nil,
         context_hmac: hmac,
         slice_sum: Indexing.text_sum(ck, c.text),
         position: c.position,
         member_fps: nil,
         display_ct: nil
       }, c.text}
    end

  ids = for {r, _, _} <- built, do: r.qdrant_point_id

  prepared = %{
    note: note,
    chunk_rows: for({r, _, _} <- built, do: r),
    point_rows: for({_, p, _} <- built, do: p),
    qdrant_points: [],
    point_kinds: [],
    reused_point_ids: ids,
    legacy_reused: 0,
    stale_point_ids: [],
    payload_hash: Indexing.identity_hash(note),
    keyword_pending: nil
  }

  IO.puts("COMMIT #{path} #{inspect(Indexing.commit_index(prepared))}")

  {:ok, {points, chunks}} =
    Repo.with_tenant(user.id, fn ->
      {Repo.one(from(p in ChunkPoint, where: p.note_id == ^note.id, select: count()),
         skip_tenant_check: true
       ),
       Repo.one(from(c in Chunk, where: c.note_id == ^note.id, select: count()),
         skip_tenant_check: true
       )}
    end)

  hits = Enum.count(built, fn {_, _, text} -> String.contains?(text, term) end)
  IO.puts("INDEXED #{path} #{note.id} points=#{points} chunks=#{chunks} term=#{hits}")

  for {r, _, text} <- built, do: IO.puts("POINT #{path} #{r.qdrant_point_id} #{sha.(text)}")
end
