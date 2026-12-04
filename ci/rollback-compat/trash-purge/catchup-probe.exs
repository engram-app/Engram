# Phase 2 on NEW (control) and phase 3 on OLD: the stripped tombstone in the
# catch-up feed a device reads from cursor 0, the call crdt_catchup_since
# makes (Engram.Sync.merged_changes_page/8, every page). The tombstone is the
# only note deleted more than 30 days ago (the hook backdated it). PASS
# needs exactly one feed row for it, deleted, with no content and a path (the
# plugin applies a catch-up delete by path); a raise fails the rpc.
import Ecto.Query

alias Engram.Accounts.User
alias Engram.Notes.Note
alias Engram.Repo
alias Engram.Vaults.Vault

cut = DateTime.add(DateTime.utc_now(), -30, :day)

rows =
  Repo.cross_tenant(fn ->
    Repo.maintenance().all(
      from(n in Note,
        where: n.kind == "note" and n.deleted_at < ^cut,
        select: {n.id, n.user_id, n.vault_id}
      )
    )
  end)

IO.puts("FEED_STRIPPED_ROWS=#{length(rows)}")

with [{id, uid, vid}] <- rows do
  {user, vault} =
    Repo.cross_tenant(fn ->
      {Repo.maintenance().get!(User, uid), Repo.maintenance().get!(Vault, vid)}
    end)

  walk = fn walk, seq, cid, acc ->
    %{page: page, has_more: more, next: next} =
      Engram.Sync.merged_changes_page(user, vault, seq, cid, 500, :all)

    case {more, next} do
      {true, {s, i}} -> walk.(walk, s, i, acc ++ page)
      _ -> acc ++ page
    end
  end

  changes = walk.(walk, 0, nil, [])
  IO.puts("FEED_ROWS=#{length(changes)}")

  case Enum.filter(changes, &(to_string(&1.id) == to_string(id))) do
    [c] ->
      IO.puts(
        "FEED_TOMBSTONE=deleted=#{c[:deleted] == true} content_empty=#{c[:content] in [nil, ""]} " <>
          "path=#{is_binary(c[:path]) and c[:path] != ""}"
      )

    other ->
      IO.puts("FEED_TOMBSTONE=rows:#{length(other)}")
  end
end
