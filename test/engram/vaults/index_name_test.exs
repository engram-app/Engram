defmodule Engram.Vaults.IndexNameTest do
  use ExUnit.Case, async: true

  alias Engram.Vaults.IndexName

  # {language suggested, web app language, note titles}
  @vaults [
    {"en", nil,
     [
       "Meeting notes with the design team",
       "How to renew the passport",
       "Weekly review and planning",
       "Shopping list",
       "Ideas for the garden"
     ]},
    {"cs", nil,
     [
       "Poznámky ze schůzky s týmem",
       "Jak prodloužit cestovní pas",
       "Týdenní přehled a plánování",
       "Nákupní seznam",
       "Nápady na zahradu"
     ]},
    {"de", nil,
     [
       "Besprechung mit dem Team",
       "Wie man den Reisepass verlängert",
       "Wöchentliche Übersicht und Planung",
       "Einkaufsliste für Samstag",
       "Ideen für den Garten"
     ]},
    {"es", nil,
     [
       "Reunión con el equipo de diseño",
       "Cómo renovar el pasaporte",
       "Revisión semanal y planificación",
       "Lista de la compra",
       "Ideas para el jardín"
     ]},
    {"fr", nil,
     [
       "Réunion avec l'équipe de conception",
       "Comment renouveler le passeport",
       "Bilan de la semaine et prévisions",
       "Liste des courses",
       "Idées pour le jardin"
     ]},
    {"it", nil,
     [
       "Riunione con la squadra di progettazione",
       "Come rinnovare il passaporto",
       "Revisione settimanale e pianificazione",
       "Lista della spesa",
       "Idee per il giardino"
     ]},
    {"ja", nil, ["デザインチームとの会議メモ", "パスポートの更新方法", "週次レビューと計画"]},
    {"ko", nil, ["디자인 팀 회의록", "여권 갱신 방법", "주간 검토 및 계획"]},
    {"ms", "ms",
     [
       "Nota mesyuarat dengan pasukan reka bentuk",
       "Cara memperbaharui pasport",
       "Semakan mingguan dan perancangan",
       "Senarai membeli-belah",
       "Idea untuk taman"
     ]},
    {"pl", nil,
     [
       "Notatki ze spotkania z zespołem",
       "Jak przedłużyć paszport",
       "Tygodniowy przegląd i planowanie",
       "Lista zakupów",
       "Pomysły do ogrodu"
     ]},
    {"pt-BR", nil,
     [
       "Reunião com a equipe de design",
       "Como renovar o passaporte",
       "Revisão semanal e planejamento",
       "Lista de compras",
       "Ideias para o jardim"
     ]},
    {"ru", nil,
     [
       "Заметки со встречи с командой",
       "Как продлить паспорт",
       "Еженедельный обзор и планирование"
     ]},
    {"tr", nil,
     [
       "Tasarım ekibiyle toplantı notları",
       "Pasaport nasıl yenilenir",
       "Haftalık değerlendirme ve planlama",
       "Alışveriş listesi",
       "Bahçe için fikirler"
     ]},
    {"uk", nil,
     ["Нотатки із зустрічі з командою", "Як продовжити паспорт", "Щотижневий огляд і планування"]},
    {"vi", nil,
     [
       "Ghi chú cuộc họp với nhóm thiết kế",
       "Cách gia hạn hộ chiếu",
       "Đánh giá hàng tuần và lập kế hoạch"
     ]},
    {"zh-CN", nil, ["设计团队会议记录", "如何更新护照", "每周回顾与计划"]},
    {"zh-TW", nil, ["設計團隊會議記錄", "如何更新護照", "每週回顧與計劃"]}
  ]

  test "suggests the word of the notes' language" do
    for {want, locale, titles} <- @vaults do
      assert IndexName.suggest(titles, %{locale: locale}) == IndexName.for_locale(want), want
    end
  end

  test "without a clear language takes the web app's, else English" do
    assert IndexName.suggest([], %{locale: "de"}) == "_inhalt.md"
    assert IndexName.suggest(["2026-12-28", "A1"], %{locale: "id-ID"}) == "_daftar-isi.md"
    assert IndexName.suggest([], %{locale: nil}) == "_index.md"
    assert IndexName.suggest(["計画"], %{locale: "ja"}) == "_目次.md"
  end

  test "every language of the web app has a name of its own that is a valid one" do
    names = Enum.map(Engram.I18n.locales(), &IndexName.for_locale/1)
    assert length(Enum.uniq(names)) == 18
    for name <- names, do: assert(IndexName.cast(name) == {:ok, name})
  end

  test "looks for capitals and for both forms of an accent" do
    assert IndexName.spellings("_index.md") == ~w(_index.md _Index.md _INDEX.md)
    assert String.normalize("_Índice.md", :nfd) in IndexName.spellings("_índice.md")
  end

  test "cast adds .md, takes a blank one for the default and refuses what is no file name" do
    assert IndexName.cast(" Übersicht.MD ") == {:ok, "Übersicht.md"}
    assert IndexName.cast(String.normalize("_índice", :nfd)) == {:ok, "_índice.md"}
    assert IndexName.cast(" ") == {:ok, "_index.md"}
    assert IndexName.cast(nil) == {:ok, "_index.md"}

    for bad <- [
          "a/b",
          "..",
          ".hidden",
          ".md",
          "a:b",
          "%41",
          <<255>>,
          5,
          String.duplicate("x", 80),
          "a\nb",
          "a\tb",
          "a\u200Bb",
          "a#b",
          "a[b]",
          "a|b",
          "a\u2028b"
        ] do
      assert {:error, _} = IndexName.cast(bad), inspect(bad)
    end
  end

  test "a few titles do not outvote the user's language, but another script does" do
    for titles <- [["Recipes"], ["Journal"], ["Car insurance", "Tax 2026"]] do
      assert IndexName.suggest(titles, %{locale: "en"}) == "_index.md", inspect(titles)
      assert IndexName.suggest(titles, %{locale: "de"}) == "_inhalt.md", inspect(titles)
    end

    assert IndexName.suggest(["会議メモ"], %{locale: "en"}) == "_目次.md"
  end

  test "a suggested name counts in any capitals and either accent form" do
    for name <- ["_índice.md", "_Índice.md", "_ÍNDICE.md", String.normalize("_índice.md", :nfd)] do
      assert IndexName.suggested(name) == "_índice.md", name
    end

    refute IndexName.suggested("_index.md")
    refute IndexName.suggested("Índice.md")
    for name <- ["Índice.md", "_Inhalt.md", "INDEX.md"], do: assert(IndexName.like?(name), name)
    refute IndexName.like?("Notes.md")
  end
end
