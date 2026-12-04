# Generated lang_detect_golden.json: what the hex `lingua` NIF (0.3.6,
# lingua-rs 1.7.2, models 1.2.0) answered for each text, with the options
# LangDetect used before it moved into Engram.Native (#lang-detect-once).
# The in-house detector must answer the same (test/engram/keyword_index/
# lang_detect_test.exs), because the language picks the keyword stemmer.
#
# FROZEN: the hex package is gone, so this cannot be rerun on main. It ran on
# the parent commit with:
#
#   B=_build/dev/lib
#   elixir -pa $B/lingua/ebin -pa $B/rustler_precompiled/ebin -pa $B/jason/ebin \
#     test/support/fixtures/lang_detect_golden.gen.exs
#
# Each case: `text` (at most 2,000 chars, what LangDetect classifies), `top`
# ([language, confidence] or null), `code` (LangDetect.detect/1).
Code.require_file("lib/engram/keyword_index/lang_detect.ex")
:rand.seed(:exsss, {12, 4, 2026})

opts = [
  builder_option: :all_languages_with_latin_script,
  low_accuracy_mode: true,
  compute_language_confidence_values: true,
  preload_language_models: false
]

sentences = [
  "the deployment process was tested today and nothing broke",
  "die Bereitstellung wurde heute getestet und nichts ist kaputt gegangen",
  "le déploiement a été testé aujourd'hui et rien n'a cassé",
  "el despliegue se probó hoy y no se rompió nada",
  "la distribuzione è stata testata oggi e non si è rotto niente",
  "a implantação foi testada hoje e nada quebrou",
  "de uitrol is vandaag getest en er is niets kapotgegaan",
  "udrulningen blev testet i dag, og intet gik i stykker",
  "käyttöönotto testattiin tänään eikä mikään mennyt rikki",
  "a telepítést ma tesztelték, és semmi sem romlott el",
  "implementarea a fost testată astăzi și nimic nu s-a stricat",
  "driftsättningen testades idag och ingenting gick sönder",
  "dağıtım bugün test edildi ve hiçbir şey bozulmadı",
  "el desplegament es va provar avui i no es va trencar res",
  "nasazení bylo dnes otestováno a nic se nerozbilo",
  "la deplojo estis testita hodiaŭ kaj nenio rompiĝis",
  "juurutust testiti täna ja midagi ei läinud katki",
  "penerapan diuji hari ini dan tidak ada yang rusak",
  "rinneadh tástáil ar an imscaradh inniu agus níor bhris aon rud",
  "diegimas buvo išbandytas šiandien ir niekas nesugedo",
  "wdrożenie zostało dziś przetestowane i nic się nie zepsuło",
  "hedapena gaur probatu da eta ez da ezer hautsi",
  "utrullingen ble testet i dag og ingenting gikk i stykker",
  "utrullinga vart testa i dag og ingenting gjekk i stykke",
  "die ontplooiing is vandag getoets en niks het gebreek nie",
  "vendosja u testua sot dhe asgjë nuk u prish",
  "yerləşdirmə bu gün sınaqdan keçirildi və heç nə pozulmadı",
  "implementacija je danas testirana i ništa se nije pokvarilo",
  "uvedenie bolo dnes otestované a nič sa nepokazilo",
  "uvedba je bila danes preizkušena in nič se ni pokvarilo",
  "izvietošana šodien tika pārbaudīta un nekas nesalūza",
  "uppsetningin var prófuð í dag og ekkert bilaði",
  "gallia est omnis divisa in partes tres quarum unam incolunt belgae",
  "pelaksanaan telah diuji hari ini dan tiada apa yang rosak",
  "i whakamātauria te tukunga i tēnei rā, kāore he mea i pakaru",
  "ang paglalagay ay sinubukan ngayon at walang nasira",
  "việc triển khai đã được kiểm tra hôm nay và không có gì bị hỏng",
  "a ṣe idanwo imuṣiṣẹ loni ko si si ohun ti o bajẹ",
  "uhambiso luvavanywe namhlanje kwaye akukho nto yaphukileyo",
  "ukufakwa kuhlolwe namuhla futhi akukho okwephukile",
  "uwekaji ulijaribiwa leo na hakuna kilichoharibika",
  "cafodd y defnydd ei brofi heddiw ac ni thorrodd dim",
  "kugadzirisa kwakaedzwa nhasi uye hapana chakaputsika",
  "dhaqangelinta maanta waa la tijaabiyay oo waxba ma jabin",
  "ho kenngoa ho ile ha lekoa kajeno mme ha ho letho le robehileng",
  "ku tirhisiwa ka ringetiwa namuntlha naswona a ku na nchumu lowu tshoviweke",
  "go tsenngwa go ne ga lekwa gompieno mme ga go sepe se se robegileng",
  "okuteekebwa kwagezesebbwa leero era tewali kyamenyese"
]

queries = ~w(deploy café Straße naïve über résumé el la der qdrant hello api a é ok no si ja oui
  bonjour danke gracias grazie obrigado tack kiitos köszönöm mulțumesc teşekkürler)

multi = [
  "search notes",
  "vault sync conflict",
  "wie geht es dir",
  "où est la gare",
  "dónde está la biblioteca",
  "API key rotation",
  "mix test path",
  "Rust NIF port",
  "qué tal",
  "ça va",
  "über alles",
  "x y z",
  "lorem ipsum dolor sit amet",
  "asdfghjkl qwerty zxcvbnm",
  "die Bereitstellung wurde getestet",
  "the deployment process was tested today"
]

edge = [
  "",
  " ",
  "\n\n",
  "123 456 789",
  "a",
  "é",
  "...",
  "!!! ???",
  "🎉 party",
  "東京都 tokyo",
  "Москва moscow",
  "https://example.com/path?q=1",
  "foo_bar(baz) -> qux",
  "```elixir\ndef f(x), do: x + 1\n```",
  "## Heading\n\n- [ ] task one\n- [x] task two",
  "#tag #another-tag [[Wiki Link]]",
  "ΣΑΣ σας Σ but also some English words",
  "mixing English and Deutsch in einem Satz together",
  String.duplicate("na", 1000),
  String.duplicate("the quick brown fox ", 120)
]

pool =
  sentences
  |> Enum.flat_map(&String.split/1)
  |> Enum.concat(queries)

random_mixes =
  for _ <- 1..250 do
    n = Enum.random([1, 2, 3, 4, 6, 10, 20])
    Enum.map_join(1..n, " ", fn _ -> Enum.random(pool) end)
  end

docs =
  Path.wildcard("docs/context/*.md")
  |> Enum.sort()
  |> Enum.flat_map(fn p ->
    t = File.read!(p)
    [String.slice(t, 0, 60), String.slice(t, 0, 300), String.slice(t, 0, 2_000)]
  end)

keyword =
  "test/support/fixtures/keyword_tokens_golden.json"
  |> File.read!()
  |> Jason.decode!()
  |> Enum.map(& &1["text"])

texts =
  (sentences ++ queries ++ multi ++ edge ++ random_mixes ++ docs ++ keyword)
  |> Enum.map(&String.slice(&1, 0, 2_000))
  |> Enum.uniq()

top = fn text ->
  case Lingua.detect(text, opts) do
    {:ok, [{lang, conf} | _]} -> [Atom.to_string(lang), conf]
    _ -> nil
  end
end

cases =
  Enum.map(texts, fn text ->
    %{
      text: text,
      top: top.(text),
      code: Engram.KeywordIndex.LangDetect.detect(text)
    }
  end)

# Today's answers are not bit-stable across calls (each call builds a fresh
# HashSet, so the per-language sums run in a different order): count how many
# texts change their top confidence on a second call, to size the test's
# tolerance.
unstable =
  Enum.count(cases, fn %{text: t, top: a} ->
    b = top.(t)
    a != nil and b != nil and hd(a) == hd(b) and Enum.at(a, 1) != Enum.at(b, 1)
  end)

File.write!(
  "test/support/fixtures/lang_detect_golden.json",
  Jason.encode!(cases, pretty: true)
)

IO.puts("#{length(cases)} cases, #{unstable} with a last-bit confidence change between two calls")
