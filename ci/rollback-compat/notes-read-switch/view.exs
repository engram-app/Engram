# On NEW (M) or OLD (L): the node's read switches, then its catch-up feed
# since 0 through the entry point crdt_catchup_since calls
# (Engram.Sync.merged_changes_page/8), every page, tombstones included.
# `args` is "<user_id> <vault_id>" (hooks.sh rs_args).
[uid, vid] = String.split(args)
user = Engram.Accounts.get_user!(uid)
{:ok, vault} = Engram.Vaults.get_vault(user, vid)
IO.puts("NAME_READS=#{Engram.Notes.Location.on?()}")
IO.puts("FOLDER_OPS=#{Engram.Folders.Wire.enabled?()}")

walk = fn walk, seq, id, pages ->
  %{page: page, has_more: more, next: next} =
    Engram.Repo.with_tenant!(user.id, fn ->
      Engram.Sync.merged_changes_page(user, vault, seq, id, 500, :meta, nil)
    end)

  for c <- page do
    row = %{id: c.id, path: c.path, deleted: c.deleted, type: Map.get(c, :type), content_hash: Map.get(c, :content_hash)}
    IO.puts("CHANGE " <> Jason.encode!(row))
  end

  case {more, next} do
    {true, {s, i}} when pages < 100 -> walk.(walk, s, i, pages + 1)
    _ -> more
  end
end

IO.puts(if walk.(walk, 0, nil, 1), do: "CATCHUP_TRUNCATED", else: "CATCHUP_END")
