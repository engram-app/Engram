# The frontmatter block render (`Frontmatter.emit/3`, every checkpoint and
# REST write): the Ymlr render it replaced (#3036, Ymlr is now test-only)
# against the canonical Rust emit (`frontmatter_emit` NIF).
#
#   MIX_ENV=test mise exec -- mix run --no-start bench/frontmatter_emit.exs
#
# Microseconds per block, min of 5 rounds of 2,000 calls.
{:ok, _} = Application.ensure_all_started(:telemetry)

alias Engram.Notes.Frontmatter

ymlr = fn order, values ->
  order
  |> Enum.uniq()
  |> Enum.map_join(fn k ->
    Ymlr.document!(%{k => Jason.decode!(values[k])}, sort_maps: false)
    |> String.replace_prefix("---\n", "")
  end)
end

shapes = [
  {"title, tags, date", 3},
  {"a typical note", 10},
  {"a property-heavy note", 50}
]

realistic = [
  {"title", ~s("My note: a test")},
  {"tags", ~s(["alpha","beta","gamma"])},
  {"created", ~s("2024-01-15")},
  {"published", "true"},
  {"rating", "4"},
  {"aliases", ~s(["one","two"])},
  {"source", ~s("https://example.com/a?b=c")},
  {"status", ~s("draft")},
  {"summary", ~s("line one\\nline two\\n")},
  {"meta", ~s({"b":[1,{"c":"d"}],"a":"x"})}
]

time = fn fun ->
  for(_ <- 1..5, do: :timer.tc(fn -> for _ <- 1..2_000, do: fun.() end) |> elem(0))
  |> Enum.min()
  |> Kernel./(2_000)
  |> Float.round(1)
end

for {name, n} <- shapes do
  pairs =
    for i <- 0..(n - 1) do
      {k, v} = Enum.at(realistic, rem(i, length(realistic)))
      {if(i < length(realistic), do: k, else: "#{k}_#{i}"), v}
    end

  order = Enum.map(pairs, &elem(&1, 0))
  values = Map.new(pairs)
  same = ymlr.(order, values) == Frontmatter.emit(order, values)

  IO.puts(
    "#{name} (#{n} keys): Ymlr #{time.(fn -> ymlr.(order, values) end)} us, " <>
      "Rust #{time.(fn -> Frontmatter.emit(order, values) end)} us, identical: #{same}"
  )
end
