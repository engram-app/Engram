defmodule Engram.Logger.RedactFilterTest do
  use ExUnit.Case, async: true

  alias Engram.Logger.RedactFilter

  # Per-module: `:logger` primary filters are a node-wide registry keyed by
  # name, and `RescueReasonSinkTest` installs one too. Sharing the literal
  # meant either module's `on_exit` unregistered the other's filter mid-test.
  @primary_filter :"engram_redact_#{__MODULE__}"

  @sentinel "user-content-XYZZYZ-LOGTEST-SECRET"

  describe "filter/2" do
    test "redacts sensitive metadata keys, replacing with [REDACTED]" do
      event = build_event("blob delete failed", storage_key: @sentinel, reason: :enoent)
      result = RedactFilter.filter(event, [])

      assert result.meta.storage_key == "[REDACTED]"
      assert result.meta.reason == :enoent
    end

    test "redacts every key in the canonical sensitive list" do
      sensitive = [
        :content,
        :title,
        :tags,
        :path,
        :source_path,
        :note_path,
        :file_path,
        :attachment_path,
        :storage_key,
        :key,
        :folder,
        :folder_name,
        :query,
        :search_query,
        :request_path,
        :request_query,
        :email,
        :customer_email,
        :attachment_name,
        :filename,
        :name,
        :code_challenge,
        :code_verifier,
        :access_token,
        :refresh_token,
        :device_code,
        :authorization_header,
        :client_secret,
        :client_secret_hash
      ]

      meta = Map.new(sensitive, fn k -> {k, @sentinel} end)
      event = %{level: :info, msg: {:string, "x"}, meta: meta}
      result = RedactFilter.filter(event, [])

      for k <- sensitive do
        assert Map.fetch!(result.meta, k) == "[REDACTED]",
               "expected #{inspect(k)} to be redacted"
      end
    end

    test "passes through safe metadata keys untouched" do
      event =
        build_event("vault op",
          user_id: 42,
          vault_id: 7,
          note_id: 99,
          count: 5,
          reason: :timeout,
          status: :ok
        )

      result = RedactFilter.filter(event, [])

      assert result.meta.user_id == 42
      assert result.meta.vault_id == 7
      assert result.meta.note_id == 99
      assert result.meta.count == 5
      assert result.meta.reason == :timeout
      assert result.meta.status == :ok
    end

    test "does not modify the message body — call sites must use metadata, not interpolation" do
      event = build_event("blob failed key=#{@sentinel}", reason: :enoent)
      result = RedactFilter.filter(event, [])

      # Filter explicitly does not touch :msg — leak by interpolation is a call-site bug.
      # This test pins that contract so future maintainers understand the design.
      assert result.msg == {:string, "blob failed key=#{@sentinel}"}
    end

    # Spec 2026-12-09 section 7 (#2896): a presigned URL is a bearer
    # credential, and per-file key material never reaches a log.
    test "cuts a presigned URL's signature from the message and metadata strings" do
      url =
        "https://b.s3.amazonaws.com/k?partNumber=1&X-Amz-Signature=#{@sentinel}&X-Amz-Expires=900"

      event = build_event("upload part failed #{url}", reason: "GET #{url}")
      result = RedactFilter.filter(event, [])

      {:string, msg} = result.msg
      refute IO.iodata_to_binary(msg) =~ @sentinel
      assert IO.iodata_to_binary(msg) =~ "X-Amz-Signature=[REDACTED]&X-Amz-Expires=900"
      refute result.meta.reason =~ @sentinel
    end

    # #2902 review (c): the quick check matched only two spellings, so
    # `X-AMZ-SIGNATURE=` (a proxy or a hand-built URL) skipped the regex.
    test "cuts the signature whatever its case" do
      for name <- ["X-AMZ-SIGNATURE", "x-Amz-signature", "X-Amz-Signature"] do
        result = RedactFilter.filter(build_event("u?#{name}=#{@sentinel}&a=1", []), [])
        {:string, msg} = result.msg
        refute IO.iodata_to_binary(msg) =~ @sentinel, name
      end
    end

    # #2902 review: an Erlang-format log (`{format, args}`, as `:logger` and
    # OTP libraries emit) carried the URL in its args, past the scrub.
    test "cuts the signature from an Erlang-format message's args" do
      url = "https://b/k?X-Amz-Signature=#{@sentinel}&X-Amz-Expires=600"

      for arg <- [url, String.to_charlist(url), {:get, url}, [url: url]] do
        event = %{build_event("", []) | msg: {~c"request ~p failed", [arg]}}
        result = RedactFilter.filter(event, [])
        refute inspect(result.msg, limit: :infinity, printable_limit: :infinity) =~ @sentinel
      end
    end

    # A crash report (`{:report, map}`, proc_lib and gen_server) can hold the
    # URL anywhere in its terms: a crashed request's state or its reason.
    test "cuts the signature from a report, at any depth" do
      url = "https://b/k?x-amz-signature=#{@sentinel}"

      report = %{
        label: {:proc_lib, :crash},
        report: [[error_info: {:error, %RuntimeError{message: "GET " <> url}, []}, state: {url}]]
      }

      event = %{build_event("", []) | msg: {:report, report}}
      result = RedactFilter.filter(event, [])
      refute inspect(result.msg, limit: :infinity, printable_limit: :infinity) =~ @sentinel
      # The report stays a report: the handler's report_cb still renders it.
      assert {:report, %{label: {:proc_lib, :crash}}} = result.msg
    end

    test "leaves a report without a signature untouched" do
      report = %{label: :x, report: [state: {1, "two", ~c"three"}]}
      event = %{build_event("", []) | msg: {:report, report}}
      assert RedactFilter.filter(event, []).msg == {:report, report}
    end

    test "redacts file_key and plaintext_digest metadata" do
      event = build_event("verify", file_key: @sentinel, plaintext_digest: @sentinel)
      result = RedactFilter.filter(event, [])
      assert result.meta.file_key == "[REDACTED]"
      assert result.meta.plaintext_digest == "[REDACTED]"
    end

    test "redacts attachments v3 sealed_lens, segment_index and sealed_size metadata" do
      event =
        build_event("start",
          sealed_lens: [123_456, 7_890],
          segment_index: @sentinel,
          sealed_size: 131_346
        )

      result = RedactFilter.filter(event, [])
      assert result.meta.sealed_lens == "[REDACTED]"
      assert result.meta.segment_index == "[REDACTED]"
      assert result.meta.sealed_size == "[REDACTED]"
    end

    test "tolerates missing metadata keys (only redacts what's present)" do
      event = build_event("safe message", user_id: 1)
      result = RedactFilter.filter(event, [])

      assert result.meta == %{user_id: 1}
    end

    test "handles binary values" do
      event = build_event("op", path: @sentinel)
      result = RedactFilter.filter(event, [])

      assert result.meta.path == "[REDACTED]"
    end

    test "handles non-binary values (lists, maps, atoms) by replacing wholesale" do
      event =
        build_event("op",
          tags: ["secret-tag", "other-secret"],
          content: %{nested: "secret"},
          title: :some_atom
        )

      result = RedactFilter.filter(event, [])

      assert result.meta.tags == "[REDACTED]"
      assert result.meta.content == "[REDACTED]"
      assert result.meta.title == "[REDACTED]"
    end

    test "returns event unchanged when meta has no sensitive keys" do
      event = build_event("safe", user_id: 1, vault_id: 2)
      original_meta = event.meta

      result = RedactFilter.filter(event, [])

      assert result.meta == original_meta
    end
  end

  describe "integration with :logger primary filter" do
    setup do
      :logger.add_primary_filter(@primary_filter, {&RedactFilter.filter/2, []})
      on_exit(fn -> :logger.remove_primary_filter(@primary_filter) end)
      :ok
    end

    test "scrubs metadata before any handler sees the event" do
      test_pid = self()

      handler_id = :test_capture

      handler_config = %{
        config: %{},
        formatter: {:logger_formatter, %{}}
      }

      :logger.add_handler(handler_id, :logger_std_h, handler_config)

      :logger.add_handler_filter(handler_id, :capture, {
        fn event, _ ->
          send(test_pid, {:log_event, event})
          :stop
        end,
        []
      })

      try do
        require Logger
        Logger.warning("blob failed", storage_key: @sentinel, reason: :enoent)

        # Filter on `:storage_key` — `async: true` with a global :logger
        # primary filter means concurrent tests' Logger calls also reach
        # this handler. Pre-T3.4 the test asserted on the FIRST event
        # received, which flaked under CI parallelism.
        event = wait_for_event_with_storage_key(500)

        assert event.meta.storage_key == "[REDACTED]"
        assert event.meta.reason == :enoent
      after
        :logger.remove_handler(handler_id)
      end
    end
  end

  defp wait_for_event_with_storage_key(timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait(deadline)
  end

  defp do_wait(deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:log_event, %{meta: %{storage_key: _}} = event} -> event
      {:log_event, _other} -> do_wait(deadline)
    after
      remaining -> flunk("no log event with :storage_key arrived within budget")
    end
  end

  defp build_event(msg, meta_kw) do
    %{
      level: :info,
      msg: {:string, msg},
      meta: Map.new(meta_kw)
    }
  end
end
