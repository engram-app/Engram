defmodule Engram.Native.XmlRecordsTest do
  use ExUnit.Case, async: true

  import SweetXml, only: [sigil_x: 2]

  alias Engram.Native

  @fields ~w(Key VersionId IsLatest LastModified)

  # SweetXml is what read these pages before; ExAws still depends on it.
  test "reads an S3 version page exactly as SweetXml does" do
    xml = page(300)

    entry = [
      key: ~x"./Key/text()"s,
      version_id: ~x"./VersionId/text()"s,
      is_latest: ~x"./IsLatest/text()"s,
      last_modified: ~x"./LastModified/text()"s
    ]

    old =
      SweetXml.xpath(xml, ~x"//ListVersionsResult",
        truncated: ~x"./IsTruncated/text()"s,
        next_key: ~x"./NextKeyMarker/text()"s,
        versions: [~x"./Version"l | entry],
        markers: [~x"./DeleteMarker"l | entry]
      )

    row = &[&1.key, &1.version_id, &1.is_latest, &1.last_modified]

    # Over 16 KB, so this is the dirty variant.
    assert byte_size(xml) > 16_384

    assert Native.xml_records(
             xml,
             "ListVersionsResult",
             ~w(IsTruncated NextKeyMarker),
             ~w(Version DeleteMarker),
             @fields
           ) ==
             {[old.truncated, old.next_key],
              [Enum.map(old.versions, row), Enum.map(old.markers, row)]}

    assert length(old.versions) == 200 and length(old.markers) == 100
  end

  test "malformed XML, a DTD and a missing root raise" do
    for xml <- ["<R><A></R>", "<!DOCTYPE R [<!ENTITY e 'x'>]><R>&e;</R>", "<Other/>", ""] do
      assert_raise ArgumentError, fn -> Native.xml_records(xml, "R", [], [], []) end
    end
  end

  defp page(n) do
    entries =
      for i <- 1..n do
        tag = if rem(i, 3) == 0, do: "DeleteMarker", else: "Version"

        ~s(<#{tag}><Key>u/v/objects/a&amp;b é #{i}</Key><VersionId>v#{i}</VersionId>) <>
          ~s(<IsLatest>#{rem(i, 2) == 0}</IsLatest><LastModified>2026-10-23T18:00:00.000Z) <>
          ~s(</LastModified><ETag>&quot;e#{i}&quot;</ETag><Size>12</Size></#{tag}>)
      end

    ~s(<?xml version="1.0" encoding="UTF-8"?>\n) <>
      ~s(<ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">) <>
      ~s(<IsTruncated>true</IsTruncated><NextKeyMarker>k&amp;1</NextKeyMarker>) <>
      Enum.join(entries) <> "</ListVersionsResult>"
  end
end
