# CPU and bytes to gzip an MCP-shaped JSON reply: OTP's `:zlib.gzip/1` (what
# #2020 turned off) against the `gzip` NIF behind `EngramWeb.Plugs.GzipLarge`.
#
#   MIX_ENV=test mise exec -- mix run --no-start bench/gzip_reply.exs
#
# zlib-rs is built optimised in dev and test too (native/Cargo.toml).
{:ok, _} = Application.ensure_all_started(:telemetry)

# Real prose and code from this repo, each file used once: repeating one
# block would flatter every ratio.
corpus = Path.wildcard("docs/**/*.md") |> Enum.sort() |> Enum.map_join(&File.read!/1)

for kib <- [1, 4, 8, 16, 32, 170, 370, 2048] do
  # get_notes sends the text twice: a text block and structuredContent.
  text = corpus |> binary_part(0, min(kib * 512, byte_size(corpus))) |> String.replace_invalid()
  body = Jason.encode!(%{content: [%{type: "text", text: text}], structuredContent: %{t: text}})

  for {name, fun} <- [{"otp", &:zlib.gzip/1}, {"nif", &Engram.Native.gzip/1}] do
    runs = 200
    {us, out} = :timer.tc(fn -> Enum.reduce(1..runs, nil, fn _, _ -> fun.(body) end) end)

    IO.puts(
      "#{div(byte_size(body), 1024)} KiB #{name}: #{Float.round(us / runs / 1000, 2)} ms, " <>
        "#{byte_size(out)} bytes (#{Float.round(100 * (1 - byte_size(out) / byte_size(body)), 1)}% saved)"
    )
  end
end
