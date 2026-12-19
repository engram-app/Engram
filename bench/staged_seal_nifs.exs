# The two NIFs the staged (MCP) seal job added (spec 2026-12-18): the v2
# plaintext digest from per-part SHA-256 values (`segment_digest_of_chunk_hashes`,
# over engram_core `segment::of_chunk_hashes`) against the same math in
# Elixir, and the streamed part-close rule (`segment_part_closes_v3`, over
# `Packer::closes`) against an Elixir comparison. Neither existed in Elixir
# before; the Elixir rows are what the code would have been.
#
#   MIX_ENV=test mise exec -- mix run --no-start bench/staged_seal_nifs.exs
alias Engram.Native

time = fn label, n, fun ->
  fun.()
  {us, _} = :timer.tc(fn -> for _ <- 1..n, do: fun.() end)
  IO.puts("#{label}: #{Float.round(us / n, 2)} us")
end

for count <- [3, 128, 2560] do
  sums = for _ <- 1..count, do: :crypto.strong_rand_bytes(32)
  elixir = fn -> :crypto.hash(:sha256, [<<count::32>> | sums]) end
  nif = fn -> Native.segment_digest_of_chunk_hashes(sums) end
  elixir_result = elixir.()
  ^elixir_result = nif.()
  time.("digest #{count} parts, elixir", 2000, elixir)
  time.("digest #{count} parts, nif", 2000, nif)
end

part_min = 5 * 1024 * 1024
time.("closes, elixir", 100_000, fn -> 6_000_000 >= part_min or false end)
time.("closes, nif", 100_000, fn -> Native.segment_part_closes_v3(6_000_000, false) end)
