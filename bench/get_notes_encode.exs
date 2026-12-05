# The JSON encode of a get_notes reply, Jason alone vs `Engram.JsonStrings`
# (large strings escaped by the `json_string` NIF), at three sizes. Each
# encode runs in a fresh process; "peak" is that process's heap high-water
# mark (GC trace), what the request process pays.
#
#   MIX_ENV=test mise exec -- mix run --no-start bench/get_notes_encode.exs
#
# The NIF is built in the profile of the MIX_ENV (debug outside prod), so
# read the ratio, not the absolute time; CI's Rust step prints the release
# throughput (`json_string_bench`).
Code.require_file("test/support/process_peak.ex")

block =
  "## Section\n\nA paragraph about \"quoted\" things, café, naïve, 日本語 and 🙂.\n" <>
    "- item with [[Link]] and #tag\n- path C:\\Users\\todd\\notes\t(tab)\n\n" <>
    "```elixir\ndef f(x), do: \"\#{x}\\n\"\n```\n\n> a quote line\n\n"

reply = fn count, bytes ->
  notes =
    for i <- 1..count do
      content = String.duplicate(block, div(bytes, byte_size(block)))

      %{
        "path" => "B/#{i}.md",
        "title" => "#{i}",
        "folder" => "B",
        "tags" => ["t"],
        "content" => content,
        "content_hash" => "h",
        "found" => true
      }
    end

  text =
    notes
    |> Enum.map(&["**Path:** ", &1["path"], "\n\n", &1["content"]])
    |> Enum.intersperse("\n\n---\n\n")
    |> IO.iodata_to_binary()

  %{
    "jsonrpc" => "2.0",
    "id" => 1,
    "result" => %{
      "content" => [%{"type" => "text", "text" => text}],
      "isError" => false,
      "structuredContent" => %{"notes" => notes}
    }
  }
end

measure = fn fun ->
  runs = for _ <- 1..9, do: Engram.ProcessPeak.run(fn -> IO.iodata_length(fun.()) end)
  runs = Enum.drop(runs, 2)

  med = fn key ->
    runs |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sort() |> Enum.at(div(length(runs), 2))
  end

  {med.(:peak_bytes), med.(:us)}
end

for {label, count, bytes} <- [
      {"5 x 40 KB", 5, 40_000},
      {"20 x 50 KB", 20, 50_000},
      {"20 x 200 KB", 20, 200_000}
    ] do
  term = reply.(count, bytes)
  same = Jason.encode!(term) == Jason.encode!(Engram.JsonStrings.prepare(term))
  {jp, jus} = measure.(fn -> Jason.encode_to_iodata!(term) end)
  {np, nus} = measure.(fn -> Jason.encode_to_iodata!(Engram.JsonStrings.prepare(term)) end)

  IO.puts(
    "#{label}: Jason #{Float.round(jp / 1_048_576, 2)} MB heap, #{Float.round(jus / 1000, 2)} ms | " <>
      "NIF #{Float.round(np / 1_048_576, 2)} MB heap, #{Float.round(nus / 1000, 2)} ms | identical: #{same}"
  )
end
