# Phase 2, on NEW (0.107.0): index the three chunk notes through 0.107.0's
# own commit, Indexing.commit_index/2, so ChunkRows.write!/3 (and its
# write_chunks?/1 gate) and the chunk_points write are 0.107.0's. Not through
# EmbedNote: its prepare step needs the vector store this stack lacks. The
# rows are what a pass that reuses every point writes: one per chunk of the
# real parser (Engram.Parsers.Markdown, as display_chunks/3 re-derives it),
# a fresh point id each, the chunk's real slice_sum. Reused points skip the
# pre-commit purge; the post-commit stale delete has nothing to delete.
#
# Prints the gates, then per note:
#   INDEXED <path> <id> chunks=<n> points=<n> same=<rows equal> term=<n>
#   POINT <path> <point id> <sha256 of the chunk text>
import Ecto.Query

alias Engram.{Crypto, Indexing, Notes, Repo}
alias Engram.Accounts.User
alias Engram.Indexing.ChunkRows
alias Engram.Notes.{Chunk, ChunkPoint}
alias Engram.Parsers.Markdown
alias Engram.Vaults.Vault

term = "zephyrquartz107"
paths = ["chunks-alpha.md", "chunks-beta.md", "chunks-gone.md"]

IO.puts("POINTS_READ=#{ChunkRows.points?()}")
IO.puts("WRITE_CHUNKS=#{ChunkRows.write_chunks?()}")
IO.puts("FLOOR=#{Engram.Release.Floor.tag()}")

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
  chunks = Markdown.parse(note.content, note.path)

  built =
    for c <- chunks do
      id = Ecto.UUID.generate()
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

  result = Indexing.commit_index(prepared)
  IO.puts("COMMIT #{path} #{inspect(result)}")

  {:ok, {c_rows, p_rows}} =
    Repo.with_tenant(user.id, fn ->
      {Repo.all(
         from(c in Chunk,
           where: c.note_id == ^note.id,
           order_by: c.position,
           select: {c.qdrant_point_id, c.position, c.char_start, c.char_end, c.context_hmac}
         ),
         skip_tenant_check: true
       ),
       Repo.all(
         from(p in ChunkPoint,
           where: p.note_id == ^note.id,
           order_by: p.position,
           select: {p.point_id, p.position, p.char_start, p.char_end, p.context_hmac}
         ),
         skip_tenant_check: true
       )}
    end)

  hits = Enum.count(built, fn {_, _, text} -> String.contains?(text, term) end)

  IO.puts(
    "INDEXED #{path} #{note.id} chunks=#{length(c_rows)} points=#{length(p_rows)} " <>
      "same=#{c_rows == p_rows and length(c_rows) == length(ids)} term=#{hits}"
  )

  for {r, _, text} <- built, do: IO.puts("POINT #{path} #{r.qdrant_point_id} #{sha.(text)}")
end
