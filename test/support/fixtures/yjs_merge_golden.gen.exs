# MIX_ENV=test mix run test/support/fixtures/yjs_merge_golden.gen.exs
# Writes test/support/fixtures/yjs_merge_golden.json (generated on x86).
path = Path.join(__DIR__, "yjs_merge_golden.json")
File.write!(path, Jason.encode!(Engram.YjsMergeGolden.build(), pretty: true) <> "\n")
IO.puts("wrote #{path}")
