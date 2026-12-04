# Rewrites the `new` field of lang_detect_golden.json (what LangDetect.detect/1
# answers today) and leaves the hex-era `code` and `top` fields alone. Run it
# only for a deliberate detection change (candidates, sample, floor, models),
# and say in the PR how many answers moved: the language picks the keyword
# stemmer.
#
#   MIX_ENV=test mix run --no-start test/support/fixtures/lang_detect_golden.new.exs
path = "test/support/fixtures/lang_detect_golden.json"

cases =
  path
  |> File.read!()
  |> Jason.decode!()
  |> Enum.map(fn c ->
    new = Engram.KeywordIndex.LangDetect.detect(c["text"])
    Map.put(c, "new", new && Atom.to_string(new))
  end)

File.write!(path, Jason.encode!(cases, pretty: true))

moved = Enum.count(cases, &(&1["code"] != &1["new"]))
IO.puts("#{length(cases)} cases, #{moved} differ from the hex lingua answer")
