defmodule Engram.Sentry.ScrubberTest do
  use ExUnit.Case, async: true

  alias Engram.Sentry.Scrubber

  defp event(fields) do
    fields
    |> Map.new()
    |> Map.put_new(:event_id, "00000000000000000000000000000000")
    |> Map.put_new(:timestamp, "2026-01-01T00:00:00Z")
    |> then(&struct!(Sentry.Event, &1))
  end

  defp request(fields), do: struct!(Sentry.Interfaces.Request, fields)
  defp breadcrumb(fields), do: struct!(Sentry.Interfaces.Breadcrumb, fields)

  describe "scrub/1 — request" do
    test "drops event.request entirely (headers, cookies, query_string, data all gone)" do
      e =
        event(%{
          request:
            request(
              data: %{"customer_email" => "u@example.com"},
              headers: %{"authorization" => "Bearer secret-token"},
              cookies: "session=abc123",
              query_string: "email=u@example.com"
            )
        })

      assert %Sentry.Event{request: nil} = Scrubber.scrub(e)
    end

    test "tolerates nil request" do
      e = event(%{request: nil, extra: %{ok: "kept"}})
      assert %Sentry.Event{request: nil, extra: %{ok: "kept"}} = Scrubber.scrub(e)
    end
  end

  describe "scrub/1 — extra" do
    test "redacts email/phone/address fields in extra map" do
      e =
        event(%{
          extra: %{
            customer_email: "u@example.com",
            billing_phone: "+15551234",
            address_line1: "1 Main St",
            unrelated: "keep"
          }
        })

      scrubbed = Scrubber.scrub(e)
      assert scrubbed.extra.customer_email == "[redacted]"
      assert scrubbed.extra.billing_phone == "[redacted]"
      assert scrubbed.extra.address_line1 == "[redacted]"
      assert scrubbed.extra.unrelated == "keep"
    end

    test "redacts nested maps recursively" do
      e = event(%{extra: %{customer: %{email: "u@example.com", id: "cus_1"}}})
      scrubbed = Scrubber.scrub(e)
      assert scrubbed.extra.customer.email == "[redacted]"
      assert scrubbed.extra.customer.id == "cus_1"
    end

    test "redacts string-keyed PII fields" do
      e = event(%{extra: %{"customer" => %{"email" => "u@example.com", "id" => "cus_1"}}})
      scrubbed = Scrubber.scrub(e)
      assert scrubbed.extra["customer"]["email"] == "[redacted]"
      assert scrubbed.extra["customer"]["id"] == "cus_1"
    end

    test "recurses into lists" do
      e = event(%{extra: %{recipients: [%{email: "a@b.com"}, %{email: "c@d.com"}]}})
      scrubbed = Scrubber.scrub(e)
      assert Enum.map(scrubbed.extra.recipients, & &1.email) == ["[redacted]", "[redacted]"]
    end

    test "redacts card/iban/pan/ssn variants" do
      e =
        event(%{
          extra: %{
            card_last4: "1234",
            iban_partial: "DE00",
            pan_token: "abc",
            ssn_hint: "XXX"
          }
        })

      scrubbed = Scrubber.scrub(e)
      assert scrubbed.extra.card_last4 == "[redacted]"
      assert scrubbed.extra.iban_partial == "[redacted]"
      assert scrubbed.extra.pan_token == "[redacted]"
      assert scrubbed.extra.ssn_hint == "[redacted]"
    end
  end

  describe "scrub/1 — direct-to-S3 secrets (#2896)" do
    test "drops file_key and plaintext_digest and cuts presigned signatures" do
      sig = "abcdef0123456789SECRETSIG"
      url = "https://b.s3.amazonaws.com/k?X-Amz-Signature=#{sig}&X-Amz-Date=1"

      e =
        event(%{
          extra: %{"file_key" => "k", plaintext_digest: "d", url: url, list: [url]},
          breadcrumbs: [breadcrumb(message: "PUT #{url}")]
        })
        |> Scrubber.scrub()

      dump = inspect(e, limit: :infinity, printable_limit: :infinity)
      refute dump =~ sig
      refute e.extra["file_key"] == "k"
      refute e.extra[:plaintext_digest] == "d"
      assert e.extra.url =~ "X-Amz-Signature=[REDACTED]&X-Amz-Date=1"
    end
  end

  describe "scrub/1: the ChatGPT file import's source URL" do
    test "drops download_url wherever it sits" do
      url = "https://files.oaiusercontent.com/file-abc?se=2026&sig=SIGNEDSECRET"

      e =
        event(%{
          extra: %{"download_url" => url, files: [%{"download_url" => url}]},
          breadcrumbs: [breadcrumb(data: %{"download_url" => url})]
        })
        |> Scrubber.scrub()

      refute inspect(e, limit: :infinity, printable_limit: :infinity) =~ "SIGNEDSECRET"
    end
  end

  describe "scrub/1: attachments v3 lengths" do
    test "drops sealed_lens, segment_index and sealed_size wherever they sit" do
      e =
        event(%{
          extra: %{
            "sealed_lens" => [123_456, 7_890],
            segment_index: "c2VhbGVk",
            nested: %{sealed_size: 131_346}
          },
          breadcrumbs: [breadcrumb(data: %{"sealed_lens" => [123_456]})]
        })
        |> Scrubber.scrub()

      dump = inspect(e, limit: :infinity, printable_limit: :infinity)
      refute dump =~ "123456"
      refute dump =~ "c2VhbGVk"
      refute dump =~ "131346"
    end
  end

  describe "scrub/1 — user/tags/contexts" do
    test "redacts PII in event.user" do
      e = event(%{user: %{email: "u@example.com", id: "user_1"}})
      scrubbed = Scrubber.scrub(e)
      assert scrubbed.user.email == "[redacted]"
      assert scrubbed.user.id == "user_1"
    end

    test "redacts PII in event.tags" do
      e = event(%{tags: %{customer_email: "u@example.com", env: "prod"}})
      scrubbed = Scrubber.scrub(e)
      assert scrubbed.tags.customer_email == "[redacted]"
      assert scrubbed.tags.env == "prod"
    end

    test "redacts PII in event.contexts (nested)" do
      e = event(%{contexts: %{runtime: %{name: "elixir"}, customer: %{email: "u@x.com"}}})
      scrubbed = Scrubber.scrub(e)
      assert scrubbed.contexts.customer.email == "[redacted]"
      assert scrubbed.contexts.runtime.name == "elixir"
    end
  end

  describe "scrub/1 — breadcrumbs" do
    test "redacts PII in breadcrumb data" do
      e =
        event(%{
          breadcrumbs: [
            breadcrumb(category: "auth", data: %{user_email: "u@x.com", id: "u_1"}),
            breadcrumb(category: "http", data: %{url: "/api/notes"})
          ]
        })

      scrubbed = Scrubber.scrub(e)
      [auth, http] = scrubbed.breadcrumbs
      assert auth.data.user_email == "[redacted]"
      assert auth.data.id == "u_1"
      assert http.data.url == "/api/notes"
    end

    test "tolerates breadcrumbs as plain maps (defensive)" do
      e = event(%{breadcrumbs: [%{category: "x", data: %{email: "u@x.com"}}]})
      scrubbed = Scrubber.scrub(e)
      [crumb] = scrubbed.breadcrumbs
      assert crumb.data.email == "[redacted]"
    end

    test "tolerates empty breadcrumbs list" do
      e = event(%{breadcrumbs: []})
      assert Scrubber.scrub(e).breadcrumbs == []
    end
  end

  test "leaves event unchanged when nothing PII-bearing is present" do
    e = event(%{extra: %{just_ids: "ok"}, user: %{id: "u_1"}, tags: %{env: "prod"}})
    scrubbed = Scrubber.scrub(e)
    assert scrubbed.extra == e.extra
    assert scrubbed.user == e.user
    assert scrubbed.tags == e.tags
  end

  describe "scrub/1 — exception values and frame args" do
    @secret "Dear diary, the biopsy came back positive."

    # MatchError/CaseClauseError/KeyError/FunctionClauseError messages inspect
    # the whole term. PlugCapture and capture_exception reach Sentry without
    # passing through the logger, so RedactFilter never sees them.
    defp crash_event(fun) do
      {e, st} =
        try do
          fun.()
        rescue
          e -> {e, __STACKTRACE__}
        end

      Sentry.Event.create_event(exception: e, stacktrace: st)
    end

    test "a term-inspecting exception keeps its type but not its message" do
      payload = %{"content" => @secret}

      scrubbed =
        crash_event(fn -> {:ok, _} = Function.identity({:error, payload}) end)
        |> Scrubber.scrub()

      assert [%{type: "MatchError"}] = scrubbed.exception
      # The wire payload; `original_exception` is never serialized.
      refute inspect(Sentry.Client.render_event(scrubbed)) =~ "biopsy"
    end

    test "stack frame arguments are dropped" do
      scrubbed =
        crash_event(fn -> @secret |> Function.identity() |> String.to_integer() end)
        |> Scrubber.scrub()

      frames = for ex <- scrubbed.exception, ex.stacktrace, f <- ex.stacktrace.frames, do: f
      assert frames != []
      assert Enum.all?(frames, &is_nil(&1.vars))
      refute inspect(Sentry.Client.render_event(scrubbed)) =~ "biopsy"
    end

    test "an allowlisted exception keeps its message" do
      e = %DBConnection.ConnectionError{message: "tcp recv: closed"}
      scrubbed = Sentry.Event.create_event(exception: e) |> Scrubber.scrub()

      assert [%{value: "tcp recv: closed"}] = scrubbed.exception
    end
  end
end
