defmodule Engram.Notes.VaultScanCacheTest do
  use ExUnit.Case, async: true

  alias Engram.Cache.Registry
  alias Engram.Notes.VaultScanCache

  # Prod 2026-12-23: one full copy per change_seq, each kept 10 minutes, took a
  # web node's tables from 11 to 196 MB during an import.
  test "a vault written to and read all the time keeps one copy" do
    vault = Ecto.UUID.generate()
    for seq <- 1..20, do: VaultScanCache.put(vault, seq, :folder_counts, [seq])
    VaultScanCache.put(vault, 20, :types, [:t])

    assert VaultScanCache.get(vault, 20, :folder_counts) == {:ok, [20]}
    assert VaultScanCache.get(vault, 20, :types) == {:ok, [:t]}
    assert VaultScanCache.get(vault, 19, :folder_counts) == :miss
    assert VaultScanCache.get(vault, 21, :folder_counts) == :miss

    held =
      for {key, _, _} <- :ets.tab2list(Registry.table(:vault_scan)),
          key |> Tuple.to_list() |> hd() == vault,
          do: key

    assert length(held) == 2
  end
end
