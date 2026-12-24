# The CPU half of GET /api/vault/tree on a folder-heavy vault: the shape of the
# 2026-12-23 prod import (64,000 live folders about 10 levels deep, 87% of them
# explicit, 1,300 holding a note). Decrypt, path building and the `folders` and
# `folder_tree` lists; no database, no JSON. "peak" is the building process's
# heap high-water mark, what the request process pays.
#
#   MIX_ENV=test mise exec -- mix run --no-start bench/vault_tree_folders.exs
#
# The NIF is built in the profile of the MIX_ENV (debug outside prod), so read
# the ratio, not the absolute time.
Code.require_file("test/support/process_peak.ex")

alias Engram.Crypto
alias Engram.Crypto.Envelope
alias Engram.Notes
alias Engram.Notes.Location

:rand.seed(:exsss, {1, 2, 3})
total = String.to_integer(System.get_env("FOLDERS", "64000"))
dek = :crypto.strong_rand_bytes(32)
version = Crypto.row_version_aad_bound()

# Each folder hangs off a random folder of the level above, sized like prod.
shares = [6, 17, 76, 530, 1138, 2315, 4361, 7358, 11248, 18819, 7711, 4899, 3162, 1741, 700, 113]

{rows, _} =
  Enum.flat_map_reduce(shares, {nil}, fn share, above ->
    count = max(1, div(share * total, Enum.sum(shares)))

    level =
      for _ <- 1..count do
        id = Ecto.UUID.generate()
        name = "folder-#{:rand.uniform(15_000)}"
        {ct, nonce} = Envelope.encrypt(name, dek, Crypto.row_aad(:folders, :name, id, version))

        %{
          id: id,
          parent_id: elem(above, :rand.uniform(tuple_size(above)) - 1),
          dek_version: version,
          ct: ct,
          nonce: nonce
        }
      end

    {level, level |> Enum.map(& &1.id) |> List.to_tuple()}
  end)

explicit = for {r, i} <- Enum.with_index(rows), rem(i, 100) < 87, do: r.id
noted = rows |> Enum.take_random(1_300) |> Enum.map(& &1.id)
IO.puts("#{length(rows)} folders, #{length(explicit)} explicit")

build =
  if function_exported?(Code.ensure_loaded!(Notes), :folder_listing, 2) do
    raw =
      Enum.map(rows, &%{folder_row: Map.merge(&1, %{live: true, root: false})}) ++
        Enum.map(explicit, &%{ref: &1, count: 0, explicit: true}) ++
        Enum.map(noted, &%{ref: &1, count: 1})

    fn ->
      listing = Notes.folder_listing(raw, dek)
      {[], tree} = Location.place_in([], listing.tree)
      {Notes.combine_folders_payload(listing.counts, listing.explicit), tree}
    end
  else
    # Before: the same rows arrive three times and are opened three times.
    raw =
      Enum.map(explicit, &%{ref: &1, count: 0}) ++
        Enum.map(noted, &%{ref: &1, count: 1}) ++
        Enum.map(rows, &%{folder_row: &1 |> Map.delete(:dek_version) |> Map.put(:dv, version)})

    fn ->
      {[], tree} = Location.place([], rows, dek)
      counts = Notes.decrypt_folder_count_rows(raw, dek)
      paths = Notes.decrypt_explicit_folder_rows({:folders, {explicit, rows}}, dek)
      {Notes.combine_folders_payload(counts, paths), tree}
    end
  end

# Outside the timing: the answer's fingerprint, equal before and after.
{folders, tree} = build.()

digest = fn list ->
  :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(list), [:deterministic]))
  |> Base.encode16()
  |> binary_part(0, 12)
end

IO.puts("folders #{length(folders)} #{digest.(Enum.map(folders, &{&1.name, &1.count}))}")
IO.puts("tree #{length(tree)}")

runs = for _ <- 1..3, do: build |> Engram.ProcessPeak.run() |> Map.delete(:result)
IO.inspect(runs, label: "runs")
