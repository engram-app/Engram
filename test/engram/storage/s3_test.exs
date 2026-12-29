defmodule Engram.Storage.S3Test do
  use ExUnit.Case, async: false

  alias Engram.Storage.S3
  alias Engram.Test.LogCapture

  @bucket "test-bucket"
  @key "user123/photos/test.png"
  @binary <<137, 80, 78, 71, 13, 10, 26, 10>>

  setup do
    bypass = Bypass.open()

    # Save previous config
    prev_s3 = Application.get_env(:ex_aws, :s3, [])
    prev_retries = Application.get_env(:ex_aws, :retries, [])
    prev_access = Application.get_env(:ex_aws, :access_key_id, nil)
    prev_secret = Application.get_env(:ex_aws, :secret_access_key, nil)
    prev_bucket = Application.get_env(:engram, :storage_bucket, nil)

    # Configure ExAws to point at bypass with no retries
    Application.put_env(:ex_aws, :s3,
      scheme: "http://",
      host: "localhost",
      port: bypass.port,
      region: "us-east-1"
    )

    Application.put_env(:ex_aws, :retries, max_attempts: 0)
    Application.put_env(:ex_aws, :access_key_id, "test-key")
    Application.put_env(:ex_aws, :secret_access_key, "test-secret")
    Application.put_env(:engram, :storage_bucket, @bucket)

    on_exit(fn ->
      Application.put_env(:ex_aws, :s3, prev_s3)
      Application.put_env(:ex_aws, :retries, prev_retries)

      if prev_access,
        do: Application.put_env(:ex_aws, :access_key_id, prev_access),
        else: Application.delete_env(:ex_aws, :access_key_id)

      if prev_secret,
        do: Application.put_env(:ex_aws, :secret_access_key, prev_secret),
        else: Application.delete_env(:ex_aws, :secret_access_key)

      if prev_bucket,
        do: Application.put_env(:engram, :storage_bucket, prev_bucket),
        else: Application.delete_env(:engram, :storage_bucket)
    end)

    %{bypass: bypass}
  end

  describe "put/3" do
    test "uploads object to S3", %{bypass: bypass} do
      Bypass.expect_once(bypass, "PUT", "/#{@bucket}/#{@key}", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert body == @binary
        Plug.Conn.resp(conn, 200, "")
      end)

      assert {:ok, nil} = S3.put(@key, @binary)
    end

    # #2896: the object version the PUT wrote, what a pinned read uses.
    test "returns the version id a versioned bucket assigns", %{bypass: bypass} do
      Bypass.expect_once(bypass, "PUT", "/#{@bucket}/#{@key}", fn conn ->
        conn
        |> Plug.Conn.put_resp_header("x-amz-version-id", "v-123")
        |> Plug.Conn.resp(200, "")
      end)

      assert {:ok, "v-123"} = S3.put(@key, @binary)
    end

    test "passes content_type option", %{bypass: bypass} do
      Bypass.expect_once(bypass, "PUT", "/#{@bucket}/#{@key}", fn conn ->
        content_type =
          Enum.find_value(conn.req_headers, fn
            {"content-type", val} -> val
            _ -> nil
          end)

        assert content_type =~ "image/png"
        Plug.Conn.resp(conn, 200, "")
      end)

      assert {:ok, nil} = S3.put(@key, @binary, content_type: "image/png")
    end

    test "returns error on failure", %{bypass: bypass} do
      Bypass.expect(bypass, "PUT", "/#{@bucket}/#{@key}", fn conn ->
        Plug.Conn.resp(conn, 500, "Internal Server Error")
      end)

      assert {:error, _} = S3.put(@key, @binary)
    end
  end

  describe "get/1" do
    test "returns binary on success", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/#{@bucket}/#{@key}", fn conn ->
        Plug.Conn.resp(conn, 200, @binary)
      end)

      assert {:ok, @binary} = S3.get(@key)
    end

    test "returns :not_found on 404", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/#{@bucket}/#{@key}", fn conn ->
        Plug.Conn.resp(conn, 404, "<Error><Code>NoSuchKey</Code></Error>")
      end)

      assert {:error, :not_found} = S3.get(@key)
    end

    test "returns error on other failures", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/#{@bucket}/#{@key}", fn conn ->
        Plug.Conn.resp(conn, 500, "Internal Server Error")
      end)

      assert {:error, _} = S3.get(@key)
    end
  end

  describe "delete/1" do
    test "deletes object from S3", %{bypass: bypass} do
      Bypass.expect_once(bypass, "DELETE", "/#{@bucket}/#{@key}", fn conn ->
        Plug.Conn.resp(conn, 204, "")
      end)

      assert :ok = S3.delete(@key)
    end

    test "returns error on failure", %{bypass: bypass} do
      Bypass.expect(bypass, "DELETE", "/#{@bucket}/#{@key}", fn conn ->
        Plug.Conn.resp(conn, 500, "Internal Server Error")
      end)

      assert {:error, _} = S3.delete(@key)
    end
  end

  describe "delete_many/1" do
    test "sends DeleteObjects as POST /bucket/?delete, not as an object key", %{bypass: bypass} do
      # ex_aws >= 2.8.0 percent-encodes the request path. ex_aws_s3 2.6.0 still
      # put "?delete" in the path, so it went out as the object key
      # "/bucket/%3Fdelete" and S3 deleted nothing. Pin the request shape so a
      # dep bump cannot silently break blob deletion again.
      Bypass.expect_once(bypass, "POST", "/#{@bucket}/", fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        assert Map.has_key?(conn.query_params, "delete")

        conn
        |> Plug.Conn.put_resp_content_type("application/xml")
        |> Plug.Conn.resp(200, ~s(<?xml version="1.0"?><DeleteResult></DeleteResult>))
      end)

      assert {:ok, 1} = S3.delete_many(["a"])
    end

    test "returns the key count when the DeleteResult carries no errors", %{bypass: bypass} do
      xml =
        ~s(<?xml version="1.0"?><DeleteResult>) <>
          ~s(<Deleted><Key>a</Key></Deleted><Deleted><Key>b</Key></Deleted>) <>
          ~s(</DeleteResult>)

      Bypass.expect(bypass, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/xml")
        |> Plug.Conn.resp(200, xml)
      end)

      assert {:ok, 2} = S3.delete_many(["a", "b"])
    end

    test "surfaces per-key errors hidden in a 200 DeleteResult", %{bypass: bypass} do
      # S3 DeleteObjects returns HTTP 200 even when individual keys fail —
      # per-key failures ride the body as <Error> entries. Returning
      # length(keys) unconditionally hides leaked blobs.
      xml =
        ~s(<?xml version="1.0"?><DeleteResult>) <>
          ~s(<Deleted><Key>a</Key></Deleted>) <>
          ~s(<Error><Key>b</Key><Code>InternalError</Code><Message>boom</Message></Error>) <>
          ~s(</DeleteResult>)

      Bypass.expect(bypass, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/xml")
        |> Plug.Conn.resp(200, xml)
      end)

      {result, events} = LogCapture.with_events(fn -> S3.delete_many(["a", "b"]) end)

      assert result == {:ok, 1}

      event = Enum.find(events, fn e -> render_msg(e.msg) =~ "S3.delete_many partial failure" end)

      assert event, "expected an S3.delete_many partial-failure log event"
      assert event.level == :error
      assert event.meta[:category] == :sync
      assert event.meta[:key_count] == 2
      assert event.meta[:error_count] == 1
    end
  end

  describe "delete_prefix/1" do
    # ListObjects returns at most 1000 keys per page. A user with more blobs
    # than that (note versions add up fast) must still be wiped in full.
    test "follows truncated listings until every page is deleted", %{bypass: bypass} do
      {:ok, deleted} = Agent.start_link(fn -> [] end)

      Bypass.expect(bypass, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        case conn.method do
          "GET" ->
            assert conn.query_params["prefix"] == "revisions/u/"

            body =
              case conn.query_params["marker"] do
                nil ->
                  "<ListBucketResult><IsTruncated>true</IsTruncated>" <>
                    "<Contents><Key>revisions/u/a</Key></Contents>" <>
                    "<Contents><Key>revisions/u/b</Key></Contents></ListBucketResult>"

                "revisions/u/b" ->
                  "<ListBucketResult><IsTruncated>false</IsTruncated>" <>
                    "<Contents><Key>revisions/u/c</Key></Contents></ListBucketResult>"
              end

            Plug.Conn.resp(conn, 200, body)

          "POST" ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            keys = Regex.scan(~r{<Key>([^<]+)</Key>}, body, capture: :all_but_first)
            Agent.update(deleted, &(&1 ++ List.flatten(keys)))
            Plug.Conn.resp(conn, 200, "<DeleteResult></DeleteResult>")
        end
      end)

      assert {:ok, 3} = S3.delete_prefix("revisions/u/")
      assert Agent.get(deleted, & &1) == ["revisions/u/a", "revisions/u/b", "revisions/u/c"]
    end

    # DeleteObjects answers 200 with the failures in its body. The caller of a
    # prefix delete promises the data is gone, so it must hear about them.
    test "a key that could not be deleted is an error, the other pages still go", %{
      bypass: bypass
    } do
      {:ok, posts} = Agent.start_link(fn -> 0 end)

      Bypass.expect(bypass, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        case {conn.method, conn.query_params["marker"]} do
          {"GET", nil} ->
            Plug.Conn.resp(
              conn,
              200,
              "<ListBucketResult><IsTruncated>true</IsTruncated>" <>
                "<Contents><Key>p/a</Key></Contents></ListBucketResult>"
            )

          {"GET", "p/a"} ->
            Plug.Conn.resp(
              conn,
              200,
              "<ListBucketResult><IsTruncated>false</IsTruncated>" <>
                "<Contents><Key>p/b</Key></Contents></ListBucketResult>"
            )

          {"POST", _} ->
            {:ok, _, conn} = Plug.Conn.read_body(conn)

            errors =
              if Agent.get_and_update(posts, &{&1, &1 + 1}) == 0,
                do: "<Error><Key>p/a</Key><Code>InternalError</Code></Error>",
                else: ""

            Plug.Conn.resp(conn, 200, "<DeleteResult>" <> errors <> "</DeleteResult>")
        end
      end)

      assert {:error, {:delete_incomplete, 1}} = S3.delete_prefix("p/")
      assert Agent.get(posts, & &1) == 2
    end

    test "stops on a list failure instead of reporting success", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/#{@bucket}/", fn conn ->
        Plug.Conn.resp(conn, 500, "boom")
      end)

      assert {:error, _} = S3.delete_prefix("revisions/u/")
    end
  end

  describe "list_user_prefixes/0" do
    @u1 "00000000-0000-0000-0000-000000000001"
    @u2 "00000000-0000-0000-0000-000000000002"
    @u3 "00000000-0000-0000-0000-000000000003"
    @u4 "00000000-0000-0000-0000-000000000004"

    # `next` is the page's NextMarker: nil on the last page, "" when a store
    # says there is more but not where.
    defp prefix_page(conn, prefixes, next \\ nil) do
      Plug.Conn.resp(
        conn,
        200,
        "<ListBucketResult><IsTruncated>#{next != nil}</IsTruncated>" <>
          "<NextMarker>#{next}</NextMarker>" <>
          Enum.map_join(prefixes, &"<CommonPrefixes><Prefix>#{&1}</Prefix></CommonPrefixes>") <>
          "</ListBucketResult>"
      )
    end

    defp expect_listings(bypass, answer) do
      Bypass.expect(bypass, "GET", "/#{@bucket}/", fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        assert conn.query_params["delimiter"] == "/"
        answer.(conn, conn.query_params["prefix"] || "", conn.query_params["marker"])
      end)
    end

    # #2119: a listing page holds at most 1,000 prefixes.
    test "follows truncated listings to the last page", %{bypass: bypass} do
      expect_listings(bypass, fn
        conn, "", nil -> prefix_page(conn, ["#{@u1}/", "#{@u2}/"], "#{@u2}/")
        conn, "", @u2 <> "/" -> prefix_page(conn, ["#{@u3}/", "exports/", "revisions/"])
        conn, _root, nil -> prefix_page(conn, [])
      end)

      assert {:ok, ids} = S3.list_user_prefixes()
      assert Enum.sort(ids) == [@u1, @u2, @u3]
    end

    # #2808: a text-only user has note versions (or an export) and no
    # `<user_id>/` prefix at all. Those roots page like the bucket root.
    test "finds users under exports/ and revisions/, each id once", %{bypass: bypass} do
      expect_listings(bypass, fn
        conn, "", nil ->
          prefix_page(conn, ["#{@u1}/", "exports/", "revisions/", "mcp-widget/"])

        conn, "exports/", nil ->
          prefix_page(conn, ["exports/#{@u2}/"])

        conn, "revisions/", nil ->
          prefix_page(conn, ["revisions/#{@u1}/", "revisions/#{@u3}/"], "revisions/#{@u3}/")

        conn, "revisions/", "revisions/" <> @u3 <> "/" ->
          prefix_page(conn, ["revisions/#{@u4}/", "revisions/notauuid/"])
      end)

      assert {:ok, ids} = S3.list_user_prefixes()
      assert Enum.sort(ids) == [@u1, @u2, @u3, @u4]
    end

    # The orphan sweep deletes by this list, so half a list is an error.
    test "a later page that fails is an error, not a shorter list", %{bypass: bypass} do
      expect_listings(bypass, fn
        conn, "", nil -> prefix_page(conn, ["#{@u1}/"], "#{@u1}/")
        conn, "", _marker -> Plug.Conn.resp(conn, 500, "boom")
        conn, _root, nil -> prefix_page(conn, [])
      end)

      assert {:error, _} = S3.list_user_prefixes()
    end

    test "a root that fails is an error, not a shorter list", %{bypass: bypass} do
      expect_listings(bypass, fn
        conn, "revisions/", nil -> Plug.Conn.resp(conn, 500, "boom")
        conn, _root, nil -> prefix_page(conn, ["#{@u1}/"])
      end)

      assert {:error, _} = S3.list_user_prefixes()
    end

    test "a truncated page that does not advance is an error, not a loop", %{bypass: bypass} do
      for marker <- ["", "#{@u1}/"] do
        expect_listings(bypass, fn conn, _root, _marker ->
          prefix_page(conn, ["#{@u1}/"], marker)
        end)

        assert {:error, :listing_did_not_advance} = S3.list_user_prefixes()
      end
    end
  end

  describe "list_versions/2" do
    test "a page is in key order, delete markers included", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/#{@bucket}/", fn conn ->
        Plug.Conn.resp(conn, 200, """
        <ListVersionsResult><IsTruncated>true</IsTruncated>
          <NextKeyMarker>u/v/objects/b</NextKeyMarker><NextVersionIdMarker>b3</NextVersionIdMarker>
          <DeleteMarker><Key>u/v/objects/a</Key><VersionId>m1</VersionId><IsLatest>true</IsLatest>
            <LastModified>2026-10-24T00:38:00.000Z</LastModified></DeleteMarker>
          <Version><Key>u/v/objects/a</Key><VersionId>a1</VersionId><IsLatest>false</IsLatest>
            <LastModified>2026-10-23T18:00:00.000Z</LastModified></Version>
          <Version><Key>u/v/objects/b</Key><VersionId>b3</VersionId><IsLatest>true</IsLatest>
            <LastModified>2026-10-24T01:00:00.000Z</LastModified></Version>
        </ListVersionsResult>
        """)
      end)

      assert {:ok, entries, _next} = S3.list_versions("u/v/objects/", [])
      assert List.last(entries).key == "u/v/objects/b"
    end

    test "keeps versions and delete markers apart, across pages", %{bypass: bypass} do
      page = fn conn, body -> Plug.Conn.resp(conn, 200, body) end

      Bypass.expect(bypass, "GET", "/#{@bucket}/", fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        assert Map.has_key?(conn.query_params, "versions")
        assert conn.query_params["prefix"] == "u/v/objects/"

        if conn.query_params["key-marker"] == "u/v/objects/a" do
          page.(conn, """
          <ListVersionsResult><IsTruncated>false</IsTruncated>
            <Version><Key>u/v/objects/b</Key><VersionId>b1</VersionId><IsLatest>true</IsLatest>
              <LastModified>2026-10-23T18:00:00.000Z</LastModified></Version>
          </ListVersionsResult>
          """)
        else
          page.(conn, """
          <ListVersionsResult><IsTruncated>true</IsTruncated>
            <NextKeyMarker>u/v/objects/a</NextKeyMarker><NextVersionIdMarker>a1</NextVersionIdMarker>
            <DeleteMarker><Key>u/v/objects/a</Key><VersionId>m1</VersionId><IsLatest>true</IsLatest>
              <LastModified>2026-10-24T00:38:00.000Z</LastModified></DeleteMarker>
            <Version><Key>u/v/objects/a</Key><VersionId>a1</VersionId><IsLatest>false</IsLatest>
              <LastModified>2026-10-23T18:00:00.000Z</LastModified></Version>
          </ListVersionsResult>
          """)
        end
      end)

      assert {:ok, first, next} = S3.list_versions("u/v/objects/", [])
      assert next == [key_marker: "u/v/objects/a", version_id_marker: "a1"]
      assert {:ok, second, nil} = S3.list_versions("u/v/objects/", marker: next)
      versions = first ++ second

      assert Enum.sort_by(versions, & &1.version_id) == [
               %{
                 key: "u/v/objects/a",
                 version_id: "a1",
                 last_modified: "2026-10-23T18:00:00.000Z",
                 latest?: false,
                 delete_marker?: false
               },
               %{
                 key: "u/v/objects/b",
                 version_id: "b1",
                 last_modified: "2026-10-23T18:00:00.000Z",
                 latest?: true,
                 delete_marker?: false
               },
               %{
                 key: "u/v/objects/a",
                 version_id: "m1",
                 last_modified: "2026-10-24T00:38:00.000Z",
                 latest?: true,
                 delete_marker?: true
               }
             ]
    end
  end

  test "list_versions/2 maps a backend without versioning (501) to {:unsupported, :not_implemented}",
       %{
         bypass: bypass
       } do
    Bypass.expect_once(bypass, "GET", "/#{@bucket}/", fn conn ->
      Plug.Conn.resp(conn, 501, "<Error><Code>NotImplemented</Code></Error>")
    end)

    assert {:error, {:unsupported, :not_implemented}} = S3.list_versions("u/v/objects/", [])
  end

  test "list_versions/2 maps AccessDenied (403) to {:unsupported, :access_denied}", %{
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "GET", "/#{@bucket}/", fn conn ->
      Plug.Conn.resp(conn, 403, "<Error><Code>AccessDenied</Code><Message>no</Message></Error>")
    end)

    assert {:error, {:unsupported, :access_denied}} = S3.list_versions("u/v/objects/", [])
  end

  test "list_versions/2 keeps any other 403 an error", %{bypass: bypass} do
    Bypass.expect_once(bypass, "GET", "/#{@bucket}/", fn conn ->
      Plug.Conn.resp(conn, 403, "<Error><Code>SignatureDoesNotMatch</Code></Error>")
    end)

    assert {:error, {:http_error, 403, _}} = S3.list_versions("u/v/objects/", [])
  end

  describe "restore_version/2" do
    test "copies the version onto its own key with versionId in the source", %{bypass: bypass} do
      Bypass.expect_once(bypass, "PUT", "/#{@bucket}/u/v/objects/a", fn conn ->
        assert Plug.Conn.get_req_header(conn, "x-amz-copy-source") ==
                 ["/#{@bucket}/u/v/objects/a?versionId=v%2B1"]

        conn
        |> Plug.Conn.put_resp_header("x-amz-version-id", "v2")
        |> Plug.Conn.resp(200, "<CopyObjectResult/>")
      end)

      assert {:ok, "v2"} = S3.restore_version("u/v/objects/a", "v+1")
    end

    # CopyObject can answer 200 and put the failure in the body.
    test "an error inside a 200 is an error, not a restore", %{bypass: bypass} do
      Bypass.expect_once(bypass, "PUT", "/#{@bucket}/u/v/objects/a", fn conn ->
        Plug.Conn.resp(conn, 200, "<Error><Code>InternalError</Code></Error>")
      end)

      assert {:error, {:copy_failed, "InternalError"}} = S3.restore_version("u/v/objects/a", "v1")
    end
  end

  describe "start_multipart/1" do
    test "returns the upload id parsed from the XML body", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/#{@bucket}/#{@key}", fn conn ->
        assert conn.query_string =~ "uploads"

        xml =
          ~s(<?xml version="1.0"?><InitiateMultipartUploadResult>) <>
            ~s(<Bucket>#{@bucket}</Bucket><Key>#{@key}</Key><UploadId>UP123</UploadId>) <>
            ~s(</InitiateMultipartUploadResult>)

        conn
        |> Plug.Conn.put_resp_content_type("application/xml")
        |> Plug.Conn.resp(200, xml)
      end)

      assert {:ok, "UP123"} = S3.start_multipart(@key)
    end
  end

  describe "upload_part/4" do
    test "returns the etag from the response headers", %{bypass: bypass} do
      Bypass.expect_once(bypass, "PUT", "/#{@bucket}/#{@key}", fn conn ->
        assert conn.query_string =~ "partNumber=1"
        assert conn.query_string =~ "uploadId=UP123"

        conn
        |> Plug.Conn.put_resp_header("etag", ~s("etag-1"))
        |> Plug.Conn.resp(200, "")
      end)

      assert {:ok, ~s("etag-1")} = S3.upload_part(@key, "UP123", 1, <<1, 2, 3>>)
    end
  end

  describe "complete_multipart_upload/3" do
    test "returns {:ok, version} on success", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/#{@bucket}/#{@key}", fn conn ->
        assert conn.query_string =~ "uploadId=UP123"

        xml =
          ~s(<?xml version="1.0"?><CompleteMultipartUploadResult>) <>
            ~s(<Location>loc</Location><Bucket>#{@bucket}</Bucket><Key>#{@key}</Key>) <>
            ~s(<ETag>"final"</ETag></CompleteMultipartUploadResult>)

        conn
        |> Plug.Conn.put_resp_content_type("application/xml")
        |> Plug.Conn.resp(200, xml)
      end)

      assert {:ok, nil} =
               S3.complete_multipart_upload(@key, "UP123", [
                 %{part_number: 1, etag: ~s("etag-1")}
               ])
    end
  end

  describe "abort_multipart_upload/2" do
    test "returns :ok on success", %{bypass: bypass} do
      Bypass.expect_once(bypass, "DELETE", "/#{@bucket}/#{@key}", fn conn ->
        assert conn.query_string =~ "uploadId=UP123"
        Plug.Conn.resp(conn, 204, "")
      end)

      assert :ok = S3.abort_multipart_upload(@key, "UP123")
    end
  end

  # Direct-to-S3 attachments (Engram #2896, spec section 5): the multipart
  # checksum flow ExAws 2.6.1 cannot do itself (F10), and presigning.
  describe "direct transfer" do
    test "start_multipart/2 opens a SHA-256 checksummed upload", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/#{@bucket}/#{@key}", fn conn ->
        assert conn.query_string =~ "uploads"
        assert Plug.Conn.get_req_header(conn, "x-amz-checksum-algorithm") == ["SHA256"]

        xml =
          ~s(<InitiateMultipartUploadResult><UploadId>UP9</UploadId></InitiateMultipartUploadResult>)

        Plug.Conn.resp(conn, 200, xml)
      end)

      assert {:ok, "UP9"} = S3.start_multipart(@key, checksum: :sha256)
    end

    test "list_parts/3 parses sizes and checksums, and pages", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/#{@bucket}/#{@key}", fn conn ->
        query = URI.decode_query(conn.query_string)
        assert query["uploadId"] == "UP9"

        xml =
          case query["part-number-marker"] do
            nil ->
              ~s(<ListPartsResult><IsTruncated>true</IsTruncated>) <>
                ~s(<NextPartNumberMarker>1</NextPartNumberMarker>) <>
                ~s(<Part><PartNumber>1</PartNumber><ETag>"e1"</ETag><Size>28</Size>) <>
                ~s(<ChecksumSHA256>c3VtMQ==</ChecksumSHA256></Part></ListPartsResult>)

            "1" ->
              ~s(<ListPartsResult><IsTruncated>false</IsTruncated>) <>
                ~s(<Part><PartNumber>2</PartNumber><ETag>"e2"</ETag><Size>30</Size>) <>
                ~s(</Part></ListPartsResult>)
          end

        Plug.Conn.resp(conn, 200, xml)
      end)

      assert {:ok, [%{part_number: 1, etag: ~s("e1"), size: 28, checksum_sha256: "c3VtMQ=="}], 1} =
               S3.list_parts(@key, "UP9", [])

      assert {:ok, [%{part_number: 2, size: 30, checksum_sha256: nil}], nil} =
               S3.list_parts(@key, "UP9", marker: 1)
    end

    test "list_parts/3 maps NoSuchUpload to :no_such_upload", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/#{@bucket}/#{@key}", fn conn ->
        Plug.Conn.resp(conn, 404, "<Error><Code>NoSuchUpload</Code></Error>")
      end)

      assert {:error, :no_such_upload} = S3.list_parts(@key, "UP9", [])
    end

    test "complete_multipart_upload/3 sends each part's ChecksumSHA256", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/#{@bucket}/#{@key}", fn conn ->
        assert conn.query_string =~ "uploadId=UP9"
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert body =~
                 ~s(<Part><PartNumber>1</PartNumber><ETag>"e1"</ETag>) <>
                   ~s(<ChecksumSHA256>c3VtMQ==</ChecksumSHA256></Part>)

        conn
        |> Plug.Conn.put_resp_header("x-amz-version-id", "v-7")
        |> Plug.Conn.resp(200, "<CompleteMultipartUploadResult></CompleteMultipartUploadResult>")
      end)

      assert {:ok, "v-7"} =
               S3.complete_multipart_upload(@key, "UP9", [
                 %{part_number: 1, etag: ~s("e1"), checksum_sha256: "c3VtMQ=="}
               ])
    end

    test "complete_multipart_upload/3 reads an error inside a 200", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/#{@bucket}/#{@key}", fn conn ->
        Plug.Conn.resp(conn, 200, "<Error><Code>InternalError</Code></Error>")
      end)

      assert {:error, {:complete_failed, "InternalError"}} =
               S3.complete_multipart_upload(@key, "UP9", [
                 %{part_number: 1, etag: ~s("e1"), checksum_sha256: "c3VtMQ=="}
               ])
    end

    test "head/1 returns size and version, or :not_found", %{bypass: bypass} do
      Bypass.expect_once(bypass, "HEAD", "/#{@bucket}/#{@key}", fn conn ->
        # The server sets content-length from the (unsent) HEAD body.
        conn
        |> Plug.Conn.put_resp_header("x-amz-version-id", "v-8")
        |> Plug.Conn.resp(200, String.duplicate("x", 56))
      end)

      assert {:ok, %{size_bytes: 56, version_id: "v-8"}} = S3.head(@key)

      Bypass.expect_once(bypass, "HEAD", "/#{@bucket}/#{@key}", fn conn ->
        Plug.Conn.resp(conn, 404, "")
      end)

      assert {:error, :not_found} = S3.head(@key)
    end

    test "sign_url/2 signs an UploadPart's checksum and exact length" do
      url =
        S3.sign_url(@key,
          ttl: 600,
          method: :put,
          query: [{"partNumber", "1"}, {"uploadId", "UP9"}],
          headers: [{"content-length", "28"}, {"x-amz-checksum-sha256", "c3VtMQ=="}]
        )

      query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert query["partNumber"] == "1"
      assert query["uploadId"] == "UP9"
      assert query["X-Amz-Expires"] == "600"
      assert query["X-Amz-SignedHeaders"] == "content-length;host;x-amz-checksum-sha256"
      assert is_binary(query["X-Amz-Signature"])
    end

    test "sign_url/2 pins a GET to one object version" do
      query =
        @key
        |> S3.sign_url(ttl: 600, version_id: "v-8")
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()

      assert query["versionId"] == "v-8"
      assert query["X-Amz-SignedHeaders"] == "host"
    end
  end

  defp render_msg({:string, s}), do: IO.iodata_to_binary(s)
  defp render_msg({:report, _}), do: ""
  defp render_msg(other), do: to_string(other)
end
