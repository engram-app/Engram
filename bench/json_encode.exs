# Engram.Json against Jason, both ways, from socket-sized to sync-sized.
#   MIX_ENV=test mise exec -- mix run --no-start bench/json_encode.exs
alias Engram.Json

# Best of 25 batches, microseconds per call.
best = fn fun, n ->
  for(_ <- 1..25, do: elem(:timer.tc(fn -> Enum.each(1..n, fn _ -> fun.() end) end), 0))
  |> Enum.min()
  |> Kernel./(n)
end

row = fn i ->
  %{
    id: "0198c0de-0000-7000-8000-#{String.pad_leading("#{i}", 12, "0")}",
    path: "Projects/Client #{i}/Meeting notes #{i}.md",
    title: "Meeting notes #{i}",
    folder: "Projects/Client #{i}",
    version: i,
    size: i * 37,
    mtime: 1_766_900_000.25 + i,
    updated_at: ~U[2026-12-28 10:45:00.123456Z],
    tags: ["client", "meeting"],
    deleted: false
  }
end

line = "A paragraph about \"quoted\" things, café and 日本語.\n"

cases = [
  {"ok reply", %{status: "ok"}, 5_000},
  {"socket push", ["1", "42", "sync:abc", "phx_reply", %{status: :ok, response: %{seq: 42}}],
   5_000},
  {"one note row", row.(1), 3_000},
  {"20 rows", Enum.map(1..20, row), 300},
  {"200 rows", Enum.map(1..200, row), 30},
  {"5,000 rows", Enum.map(1..5_000, row), 3},
  {"20 rows, a Decimal each", Enum.map(1..20, &Map.put(row.(&1), :price, Decimal.new("1.5"))),
   300},
  {"200 KB note", %{note: %{content: String.duplicate(line, 3_700)}}, 50}
]

IO.puts("case | bytes | encode Jason us | Rust us | x | decode Jason us | Rust us | x")

for {name, term, n} <- cases do
  json = Jason.encode!(term)
  true = Json.encode!(term) == json
  true = Json.decode!(json) == Jason.decode!(json)
  f = &:erlang.float_to_binary(&1 * 1.0, decimals: 1)
  je = best.(fn -> Jason.encode_to_iodata!(term) end, n)
  re = best.(fn -> Json.encode_to_iodata!(term) end, n)
  jd = best.(fn -> Jason.decode!(json) end, n)
  rd = best.(fn -> Json.decode!(json, max_values: :infinity) end, n)

  IO.puts(
    Enum.join(
      [name, byte_size(json), f.(je), f.(re), f.(je / re), f.(jd), f.(rd), f.(jd / rd)],
      " | "
    )
  )
end
