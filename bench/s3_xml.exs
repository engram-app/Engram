# One S3 version-listing page: SweetXml (xmerl), as Engram.Storage.S3 read it
# before, against Engram.Native.xml_records/5. Best of 7.
#
#     MIX_ENV=test mix run --no-start bench/s3_xml.exs
import SweetXml, only: [sigil_x: 2]

page = fn n ->
  uuid = "0b9f5a52-6c1e-4d0c-9a6e-3f1f0c2d7e11"

  entries =
    for i <- 1..n do
      tag = if rem(i, 5) == 0, do: "DeleteMarker", else: "Version"

      "<#{tag}><Key>#{uuid}/#{uuid}/objects/#{uuid}</Key><VersionId>3sL4kqtJlcpXroDTDmJ+rmSpXd3dIbrHY#{i}</VersionId>" <>
        "<IsLatest>true</IsLatest><LastModified>2026-10-23T18:00:00.000Z</LastModified>" <>
        "<ETag>&quot;fba9dede5f27731c9771645a39863328&quot;</ETag><Size>434234</Size>" <>
        "<StorageClass>STANDARD</StorageClass></#{tag}>"
    end

  ~s(<?xml version="1.0" encoding="UTF-8"?>\n<ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">) <>
    "<IsTruncated>false</IsTruncated>" <> Enum.join(entries) <> "</ListVersionsResult>"
end

entry = [
  key: ~x"./Key/text()"s,
  version_id: ~x"./VersionId/text()"s,
  is_latest: ~x"./IsLatest/text()"s,
  last_modified: ~x"./LastModified/text()"s
]

old = fn xml ->
  SweetXml.xpath(xml, ~x"//ListVersionsResult",
    truncated: ~x"./IsTruncated/text()"s,
    versions: [~x"./Version"l | entry],
    markers: [~x"./DeleteMarker"l | entry]
  )
end

new = fn xml ->
  Engram.Native.xml_records(
    xml,
    "ListVersionsResult",
    ~w(IsTruncated),
    ~w(Version DeleteMarker),
    ~w(Key VersionId IsLatest LastModified)
  )
end

best = fn fun, xml ->
  Enum.min(for _ <- 1..7, do: xml |> then(&:timer.tc(fn -> fun.(&1) end)) |> elem(0)) / 1000
end

for n <- [1, 20, 1_000] do
  xml = page.(n)
  {o, r} = {best.(old, xml), best.(new, xml)}

  IO.puts(
    "#{n} entries, #{div(byte_size(xml), 1024)} KB: SweetXml #{Float.round(o, 3)} ms, " <>
      "Rust #{Float.round(r, 3)} ms (#{round(o / r)}x)"
  )
end
