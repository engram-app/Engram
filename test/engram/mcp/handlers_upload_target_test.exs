defmodule Engram.MCP.HandlersUploadTargetTest do
  use Engram.DataCase, async: false

  alias Engram.MCP.Handlers
  alias Engram.MCP.Tools

  setup do
    user = insert(:user)
    vault = insert(:vault, user: user)

    prev = Application.get_env(:engram, :host_rewrite)

    # Restore by DELETING when it was unset. `HostRewrite.call/2` reads
    # `get_env(:engram, :host_rewrite, [])`, and that `[]` default only applies
    # when the key is absent — writing a literal `nil` back makes the plug's
    # `case` blow up (CaseClauseError) for every later request in the run.
    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:engram, :host_rewrite),
        else: Application.put_env(:engram, :host_rewrite, prev)
    end)

    %{user: user, vault: vault}
  end

  describe "get_attachment_upload_target" do
    # The whole point of this tool. MCP is served on mcp.engram.page, which
    # routes to the MCP endpoint and does NOT serve REST (host_rewrite.ex).
    # Deriving the upload URL from the connection would advertise
    # https://mcp.engram.page/api/attachments — a URL that cannot accept an
    # upload. It must name the configured API host instead.
    test "advertises the configured API host, not the MCP host", ctx do
      Application.put_env(:engram, :host_rewrite,
        api_host: "api.engram.page",
        mcp_host: "mcp.engram.page"
      )

      {:ok, text, _} = Handlers.handle("get_attachment_upload_target", ctx.user, ctx.vault, %{})

      scheme = URI.parse(EngramWeb.Endpoint.url()).scheme
      assert text =~ "#{scheme}://api.engram.page/api/attachments"
      refute text =~ "mcp.engram.page"
    end

    # Self-host runs one canonical host with no rewrite, so the endpoint URL
    # is the only correct answer there. Guards the SaaS-only-capability trap:
    # this tool must work identically on every deployment shape.
    test "falls back to the endpoint URL when no host split is configured", ctx do
      # Unset means ABSENT, which is what a self-host release actually has.
      Application.delete_env(:engram, :host_rewrite)

      {:ok, text, _} = Handlers.handle("get_attachment_upload_target", ctx.user, ctx.vault, %{})

      assert text =~ EngramWeb.Endpoint.url() <> "/api/attachments"
    end

    # The model needs the caller's real limits to decide whether a file can go
    # up at all, and those are per-plan. Free is text-only with a 10MB cap.
    # Two protocols, one token. Small files go up raw in a single request; a
    # file over the request ceiling must use the parts protocol, which lives
    # under its own prefix (not /api/attachments/uploads, which would shadow
    # vault files in an `uploads/` folder).
    test "describes the raw upload and the parts protocol", ctx do
      {:ok, text, _} = Handlers.handle("get_attachment_upload_target", ctx.user, ctx.vault, %{})

      assert text =~ "application/octet-stream"
      assert text =~ "/api/attachment-uploads"
      assert text =~ "11000000"
      assert text =~ "part_size"
      refute text =~ "whitelisted"
      refute text =~ "\u2014"
    end

    # Self-host database storage has no multipart (the routes answer 501), so
    # the tool must not send an agent to a protocol that cannot work.
    test "omits the parts protocol when the storage adapter has no multipart", ctx do
      prev = Application.get_env(:engram, :storage)
      Application.put_env(:engram, :storage, Engram.Storage.Database)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:engram, :storage),
          else: Application.put_env(:engram, :storage, prev)
      end)

      {:ok, text, payload} =
        Handlers.handle("get_attachment_upload_target", ctx.user, ctx.vault, %{})

      refute text =~ "/api/attachment-uploads"
      assert text =~ "cannot be uploaded on this server"
      assert text =~ "application/octet-stream"
      refute Map.has_key?(payload, "uploads_url")
    end

    test "advertises uploads_url when multipart is supported", ctx do
      {:ok, _text, payload} =
        Handlers.handle("get_attachment_upload_target", ctx.user, ctx.vault, %{})

      assert payload["uploads_url"] =~ "/api/attachment-uploads"
    end

    # Staged (MCP) direct uploads (spec 2026-12-18 section 4) are offered
    # only with the flag on, a staging bucket and the direct + v3 flags.
    test "offers the staged route only when staged uploads are on", ctx do
      {:ok, text, payload} =
        Handlers.handle("get_attachment_upload_target", ctx.user, ctx.vault, %{})

      refute text =~ "/api/attachment-uploads/staged"
      refute Map.has_key?(payload, "staged_uploads_url")

      for flag <- [:direct_attachments, :attachments_v3, :mcp_staged_uploads],
          do: Engram.ServiceConfig.put_override(flag, true)

      prev = Application.get_env(:engram, :storage_staging_bucket)
      Application.put_env(:engram, :storage_staging_bucket, "engram-test-upload-staging")
      on_exit(fn -> Application.put_env(:engram, :storage_staging_bucket, prev) end)

      {:ok, text, payload} =
        Handlers.handle("get_attachment_upload_target", ctx.user, ctx.vault, %{})

      assert text =~ "/api/attachment-uploads/staged"
      assert text =~ "x-amz-checksum-sha256"
      assert payload["staged_uploads_url"] =~ "/api/attachment-uploads/staged"
      assert payload["staged_part_size"] == 8 * 1024 * 1024
      # Every size goes direct, and both forms of the answer say so first.
      assert payload["staged_min_bytes"] == 1
      {staged_at, _} = :binary.match(text, "/api/attachment-uploads/staged")
      {raw_at, _} = :binary.match(text, "/api/attachments?path=")
      {parts_at, _} = :binary.match(text, "/parts/<n>")
      assert staged_at < raw_at and raw_at < parts_at
      assert text =~ "after two 429s in a row use the fallback"
      assert text =~ "503 sealing_busy: nothing was stored"
      assert text =~ "do not use the fallback"

      assert text =~
               "FALLBACK only, for the cases above that name it (never for 503 sealing_busy)"

      assert text =~ "any size"
      assert is_integer(payload["staged_max_bytes"])
      # The parts protocol stays as the fallback.
      assert payload["uploads_url"] =~ "/api/attachment-uploads"
    end

    test "reports the caller's resolved plan limits", ctx do
      {:ok, text, _} = Handlers.handle("get_attachment_upload_target", ctx.user, ctx.vault, %{})

      # Asserting the literal free-tier cap rather than `to_string(effective_limit(...))`:
      # that comparison is vacuous when the limit is nil (`text =~ ""` is always
      # true) and otherwise just restates the implementation back to itself.
      assert text =~ "max_bytes: 10485760"
    end

    # The vault is selected by the `x-vault-id` REQUEST HEADER (VaultPlug), not
    # by a body field. Advertising it as a body field sends the caller to the
    # user's default vault silently, which is the wrong vault whenever the
    # account has more than one.
    test "names the vault as a header, not a body field", ctx do
      {:ok, text, _} = Handlers.handle("get_attachment_upload_target", ctx.user, ctx.vault, %{})

      assert text =~ "x-vault-id: #{ctx.vault.id}"
      # Whitespace-insensitive: a heredoc reformat must not silently disarm this.
      refute text =~ ~r/vault_id\s+required/
    end

    # `-1` is a documented "unlimited" sentinel (billing.ex:156), and
    # `effective_limit/2` returns override values RAW — it does not normalize.
    # Rendering it literally tells the model the cap is negative, which is
    # either nonsense or reads as "uploads disabled".
    test "renders the -1 unlimited sentinel as unlimited, not a negative cap", ctx do
      insert(:user_limit_override,
        user: ctx.user,
        key: "max_file_bytes",
        value: %{"v" => -1}
      )

      Engram.Billing.OverrideCache.evict(ctx.user.id)

      {:ok, text, _} = Handlers.handle("get_attachment_upload_target", ctx.user, ctx.vault, %{})

      assert text =~ "max_bytes: unlimited"

      # Scoped to the limit line on purpose. A bare `refute text =~ "-1"`
      # also matches the vault UUID (e.g. 707cb1f9-1fb6-4b14-...), so it
      # passed or failed depending on which UUID the factory happened to
      # generate — green locally, red in CI, for no reason connected to
      # the behaviour under test.
      refute text =~ "max_bytes: -1"
    end
  end

  describe "tool registration" do
    test "stays callable under its retired name, vault-scoped" do
      {:ok, tool} = Tools.get("get_attachment_upload_target")

      assert tool.deprecated_for
      assert is_function(tool.handler, 3)
      # `with_vault_id/1` injects this for every vault-scoped tool; without it a
      # multi-vault account cannot say which vault the upload targets.
      assert tool.inputSchema["properties"]["vault_id"]
    end
  end
end
