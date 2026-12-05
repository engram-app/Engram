# Phase 2, on NEW (0.106): TrashPurge's strip of the one note the hook trashed
# and backdated past every restore window (Engram.Notes.HardDelete). Not
# through TrashPurge.perform/1: its `trash_purge` key is flags-only (no DB
# override) and this stack has no flags source, so it stays off. The strip
# is HardDelete.strip_trashed/2, what the worker calls per note, with the
# worker's own cutoff. Its first step, the per-note index delete, needs the
# vector store this stack lacks; when that fails (STRIP_INDEX_DELETE=failed)
# the strip's database half runs as strip_trashed/2 runs it after a good
# index delete, so OLD meets the same tombstone either way.
import Ecto.Query

alias Engram.Accounts.User
alias Engram.Billing
alias Engram.Notes.HardDelete
alias Engram.Repo

now = DateTime.utc_now()

found =
  Repo.cross_tenant(fn ->
    Repo.maintenance().all(
      from(n in HardDelete.user_trashed(DateTime.add(now, -30, :day)),
        select: %{id: n.id, user_id: n.user_id, vault_id: n.vault_id}
      )
    )
  end)

IO.puts("STRIP_CANDIDATES=#{length(found)}")

with [note] <- found do
  # TrashPurge's cutoff: the longer of 30 days and the owner's restore window.
  user = Repo.cross_tenant(fn -> Repo.maintenance().get!(User, note.user_id) end)
  days = max(30, Billing.trash_retention_days(user))
  cutoff = DateTime.add(now, -days, :day)
  IO.puts("STRIP_CUTOFF_DAYS=#{days}")

  result =
    case HardDelete.strip_trashed(note, cutoff) do
      {:error, reason} ->
        kind = if is_struct(reason), do: inspect(reason.__struct__), else: "non-struct"
        IO.puts("STRIP_INDEX_DELETE=failed #{kind}")

        {:ok, {ids, keys}} =
          Repo.with_tenant(note.user_id, fn ->
            from(n in HardDelete.user_trashed(cutoff),
              where: n.id == ^note.id,
              select: n.id,
              lock: "FOR UPDATE"
            )
            |> Repo.all()
            |> then(&HardDelete.strip_rows!(note.user_id, &1))
          end)

        :ok = HardDelete.delete_blobs(keys)
        if ids == [], do: :kept, else: :stripped

      other ->
        IO.puts("STRIP_INDEX_DELETE=ok")
        other
    end

  IO.puts("STRIP_RESULT=#{result}")
  IO.puts("STRIPPED_ID=#{note.id}")
end
