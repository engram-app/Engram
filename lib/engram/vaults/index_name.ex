defmodule Engram.Vaults.IndexName do
  @moduledoc """
  What the index notes of a vault are called (`Engram.MCP.VaultIndex`): one name
  per vault, `_index.md` until somebody chooses another.

  A new vault in another language is suggested that language's word for a
  contents page. Only suggested: the user agrees to it with the first index, and
  from then on it is the vault's setting. It never follows the language by
  itself, or a few English notes would lose a Spanish vault its indexes.

  A folder's `index.md` can be a web page, so no name is ever accepted beside
  the vault's own.
  """

  alias Engram.I18n
  alias Engram.KeywordIndex.LangDetect
  alias Engram.Notes.PathSanitizer

  @default "_index.md"
  @max_chars 60
  # Measured on 40 common English titles: one title was taken for another
  # language 14% of the time, three 5%, five or more next to never.
  @few 5

  # The word a contents page has in each language of the web app, which in most
  # is not the word for the index at the back of a book.
  @by_locale %{
    "en" => @default,
    "cs" => "_obsah.md",
    "de" => "_inhalt.md",
    "es" => "_índice.md",
    "fr" => "_sommaire.md",
    "id" => "_daftar-isi.md",
    "it" => "_indice.md",
    "ja" => "_目次.md",
    "ko" => "_목차.md",
    "ms" => "_isi-kandungan.md",
    "pl" => "_spis-treści.md",
    "pt-BR" => "_sumário.md",
    "ru" => "_оглавление.md",
    "tr" => "_içindekiler.md",
    "uk" => "_зміст.md",
    "vi" => "_mục-lục.md",
    "zh-CN" => "_目录.md",
    "zh-TW" => "_目錄.md"
  }
  @suggested @by_locale |> Map.values() |> List.delete(@default)

  @doc "The name a vault has until one is chosen."
  @spec default() :: String.t()
  def default, do: @default

  @doc "The name of `vault`'s index notes."
  @spec of(map()) :: String.t()
  def of(%{index_name: name}) when is_binary(name), do: name
  def of(_vault), do: @default

  @doc "The name suggested for the web app language `locale`."
  @spec for_locale(String.t()) :: String.t()
  def for_locale(locale), do: Map.get(@by_locale, locale, @default)

  @doc """
  The suggested name (never the default) that the file name `name` is a spelling
  of, in any capitals `spellings/1` looks for, or nil.
  """
  @spec suggested(String.t()) :: String.t() | nil
  def suggested(name), do: Enum.find(@suggested, &(name in spellings(&1)))

  @doc """
  Whether a note called `name` looks meant as an index: a suggested name or
  `index.md`, with or without the underscore.
  """
  @spec like?(String.t()) :: boolean()
  def like?(name), do: bare(name) in Enum.map([@default | @suggested], &bare/1)

  @doc "`name` without its underscore, capitals and accent form."
  @spec bare(String.t()) :: String.t()
  def bare(name),
    do: name |> String.normalize(:nfc) |> String.downcase() |> String.trim_leading("_")

  @doc """
  The spellings of `name` to look for. Lookups by path are exact, people
  capitalize, and macOS can store an accented letter as two characters.
  """
  @spec spellings(String.t()) :: [String.t()]
  def spellings(name) do
    stem = String.replace_suffix(name, ".md", "")
    cases = [stem, title(stem), String.upcase(stem)]

    for(form <- [:nfc, :nfd], one <- cases, do: String.normalize(one, form) <> ".md")
    |> Enum.uniq()
  end

  defp title("_" <> rest), do: "_" <> String.capitalize(rest)
  defp title(stem), do: String.capitalize(stem)

  @doc """
  A name the user typed, as it is stored: `.md` added, accents in one form.
  A blank one is the default, stored as such: a vault with no name stored is one
  nobody chose for, and a later index may still name it.
  """
  @spec cast(term()) :: {:ok, String.t()} | {:error, String.t()}
  def cast(nil), do: {:ok, @default}

  def cast(name) when is_binary(name) do
    if String.valid?(name),
      do: name |> String.normalize(:nfc) |> String.trim() |> cast_trimmed(),
      else: {:error, "is invalid"}
  end

  def cast(_name), do: {:error, "is invalid"}

  defp cast_trimmed(""), do: {:ok, @default}

  defp cast_trimmed(name) do
    name = if name =~ ~r/\.md\z/i, do: String.slice(name, 0..-4//1) <> ".md", else: name <> ".md"

    cond do
      String.length(name) > @max_chars -> {:error, "should be at most #{@max_chars} characters"}
      # A line break would add a step to the ones an AI is given, and `#^[]|`
      # end an Obsidian link.
      name =~ ~r/[\p{C}\p{Zl}\p{Zp}#^\[\]|]/u -> {:error, "is not a file name"}
      # A name with a dot in front is hidden in Obsidian.
      name =~ ~r{^\.|/} -> {:error, "is not a file name"}
      PathSanitizer.sanitize(name) != name -> {:error, "is not a file name"}
      PathSanitizer.check(name) != :ok -> {:error, "is not a file name"}
      true -> {:ok, name}
    end
  end

  @doc """
  The name to suggest for a vault whose notes have these `titles`: by their
  language, else by `user`'s web app language, else English. A few titles tell
  the script but not the language: "Recipes" alone reads as Portuguese.
  """
  @spec suggest([String.t()], map()) :: String.t()
  def suggest(titles, user) do
    locale = I18n.locale_for(user)
    titles |> Enum.join(". ") |> language(locale, length(titles) < @few) |> for_locale()
  end

  # The script settles most of the others; a Latin one is `LangDetect`'s.
  defp language(text, locale, few?) do
    count = fn regex -> regex |> Regex.scan(text) |> length() end
    kana = count.(~r/[\p{Hiragana}\p{Katakana}]/u)
    han = count.(~r/\p{Han}/u)
    hangul = count.(~r/\p{Hangul}/u)
    cyrillic = count.(~r/\p{Cyrillic}/u)
    # A CJK character is about a word, a letter is not.
    latin = div(count.(~r/\p{Latin}/u), 4)

    case Enum.max_by([cjk: kana + han, ko: hangul, cyrillic: div(cyrillic, 4), latin: latin], fn
           {_script, n} -> n
         end) do
      {_script, 0} -> locale
      {:cjk, _} when kana > 0 or locale == "ja" -> "ja"
      {:cjk, _} -> chinese(text, locale)
      {:ko, _} -> "ko"
      {:cyrillic, _} -> if text =~ ~r/[іїєґ]/iu, do: "uk", else: "ru"
      {:latin, _} -> latin(text, locale, few?)
    end
  end

  # Characters that only one of the two writes, in words common in note titles.
  defp chinese(text, locale) do
    cond do
      text =~ ~r/[個們會這說時計記錄書學開關設劃項]/u -> "zh-TW"
      text =~ ~r/[个们会这说时计记录书学开关设划项]/u -> "zh-CN"
      locale == "zh-TW" -> "zh-TW"
      true -> "zh-CN"
    end
  end

  # Vietnamese has no stemmer, so LangDetect does not name it; no other Latin
  # script here writes these. Malay reads as Indonesian to it.
  defp latin(text, locale, few?) do
    if text =~ ~r/[ơưạảấầẩẫậắằẳẵặẹẻẽếềểễệỉịọỏốồổỗộớờởỡợụủứừửữựỳỵỷỹ]/iu do
      "vi"
    else
      case if(few?, do: nil, else: LangDetect.detect(text)) do
        nil -> locale
        :pt -> "pt-BR"
        :id when locale == "ms" -> "ms"
        language -> to_string(language)
      end
    end
  end
end
