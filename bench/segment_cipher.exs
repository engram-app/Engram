# Seal and open one attachment segment: the old path (SegmentedCipher built
# the AAD in Elixir and framed `nonce <> ct` around Envelope, one extra copy
# of the segment) against the `segment_seal`/`segment_open` NIFs that now
# own framing and AAD (native/engram_core/src/segment.rs).
#
#   MIX_ENV=test mise exec -- mix run --no-start bench/segment_cipher.exs
{:ok, _} = Application.ensure_all_started(:telemetry)

alias Engram.Attachments.SegmentedCipher
alias Engram.Crypto
alias Engram.Crypto.Envelope

key = :crypto.strong_rand_bytes(32)
up = Ecto.UUID.generate()

# The pre-engram_core implementation, verbatim in effect.
old_aad = fn i, n ->
  {:ok, raw} = Ecto.UUID.dump(up)
  final = if i == n - 1, do: 1, else: 0
  Crypto.aad_prefix(:attachments, :segment) <> raw <> <<i::32, n::32, final::8>>
end

old_seal = fn plain, i, n ->
  {ct, nonce} = Envelope.encrypt(plain, key, old_aad.(i, n))
  nonce <> ct
end

old_open = fn <<nonce::binary-12, ct::binary>>, i, n ->
  Envelope.decrypt(ct, nonce, key, old_aad.(i, n))
end

time = fn runs, fun ->
  fun.()
  {us, _} = :timer.tc(fn -> Enum.each(1..runs, fn _ -> fun.() end) end)
  Float.round(us / runs, 1)
end

for {label, size, runs} <- [
      {"1 KiB", 1024, 20_000},
      {"64 KiB", 65_536, 2_000},
      {"8 MiB", 8_388_608, 40}
    ] do
  plain = :crypto.strong_rand_bytes(size)
  sealed = SegmentedCipher.seal_segment(plain, key, up, 0, 2)
  {:ok, ^plain} = old_open.(sealed, 0, 2)
  {:ok, ^plain} = SegmentedCipher.open_segment(old_seal.(plain, 0, 2), key, up, 0, 2)

  IO.puts(
    "#{label}: seal old #{time.(runs, fn -> old_seal.(plain, 0, 2) end)} us, " <>
      "new #{time.(runs, fn -> SegmentedCipher.seal_segment(plain, key, up, 0, 2) end)} us; " <>
      "open old #{time.(runs, fn -> old_open.(sealed, 0, 2) end)} us, " <>
      "new #{time.(runs, fn -> SegmentedCipher.open_segment(sealed, key, up, 0, 2) end)} us"
  )
end
