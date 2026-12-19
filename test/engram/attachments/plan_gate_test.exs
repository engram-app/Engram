defmodule Engram.Attachments.PlanGateTest do
  @moduledoc """
  The text-only and attachments-enabled plan gates live in the shared domain
  functions every caller goes through (spec 2026-12-18 section 8.6), not in
  the controllers: a worker or MCP caller of `Direct.start/4`,
  `Uploads.start/3` or `Attachments.upsert_attachment/3` meets them too.
  """
  use Engram.DataCase, async: false

  alias Engram.Attachments
  alias Engram.Attachments.Direct
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Uploads
  alias Engram.ServiceConfig

  setup do
    ServiceConfig.put_override(:direct_attachments, true)
    {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
    insert(:subscription, user: user, tier: "pro", status: "active")
    vault = Engram.Fixtures.insert_vault!(user, "Gate")
    %{user: user, vault: vault}
  end

  defp text_only!(user) do
    insert(:user_limit_override,
      user: user,
      key: "attachments_all_types",
      value: %{"v" => false},
      reason: "text-only for test",
      set_by: "test"
    )

    Engram.Billing.with_subscription(Engram.Repo.reload!(user))
  end

  defp attachments_off!(user) do
    insert(:user_limit_override,
      user: user,
      key: "attachments_enabled",
      value: %{"v" => false},
      reason: "off for test",
      set_by: "test"
    )

    Engram.Billing.with_subscription(Engram.Repo.reload!(user))
  end

  defp direct_item(path, size) do
    {:ok, ps, count} = SegmentedCipher.layout(size)
    _ = ps

    %{
      "client_upload_id" => Ecto.UUID.generate(),
      "path" => path,
      "size_bytes" => size,
      "file_key" => Base.encode64(SegmentedCipher.new_file_key()),
      "part_sha256" => for(_ <- 1..count, do: Base.encode64(:crypto.hash(:sha256, "x")))
    }
  end

  describe "Direct.start/4" do
    test "a free text-only user sending an MP4 directly is refused", %{user: user, vault: vault} do
      user = text_only!(user)

      assert {:ok, [{:error, :attachment_must_be_text}]} =
               Direct.start(user, vault, [direct_item("clip.mp4", 1_000)])
    end

    test "a caller cannot widen the gate with its own allow_mime (fails closed)",
         %{user: user, vault: vault} do
      user = text_only!(user)

      assert {:ok, [{:error, :attachment_must_be_text}]} =
               Direct.start(user, vault, [direct_item("clip.mp4", 1_000)],
                 allow_mime: fn _ -> true end
               )
    end

    test "a text-only user sending .exe gets the upgrade answer, not the blocklist one",
         %{user: user, vault: vault} do
      user = text_only!(user)

      assert {:ok, [{:error, :attachment_must_be_text}]} =
               Direct.start(user, vault, [direct_item("tool.exe", 1_000)])
    end

    test "text still passes for a text-only user", %{user: user, vault: vault} do
      user = text_only!(user)

      assert {:ok, [{:ok, %{upload_id: _}}]} =
               Direct.start(user, vault, [direct_item("notes.txt", 1_000)])
    end

    test "attachments off refuses the whole call", %{user: user, vault: vault} do
      user = attachments_off!(user)

      assert {:error, :attachments_disabled} =
               Direct.start(user, vault, [direct_item("notes.txt", 1_000)])
    end
  end

  describe "Uploads.start/3" do
    test "a text-only user cannot start a PDF", %{user: user, vault: vault} do
      user = text_only!(user)

      assert {:error, :attachment_must_be_text} =
               Uploads.start(user, vault, %{"path" => "doc.pdf", "size_bytes" => 10})
    end

    test "attachments off is refused", %{user: user, vault: vault} do
      user = attachments_off!(user)

      assert {:error, :attachments_disabled} =
               Uploads.start(user, vault, %{"path" => "notes.txt", "size_bytes" => 10})
    end
  end

  describe "Attachments.upsert_attachment/3" do
    test "a text-only user cannot store a PDF through the domain call",
         %{user: user, vault: vault} do
      user = text_only!(user)

      assert {:error, :attachment_must_be_text} =
               Attachments.upsert_attachment(user, vault, %{path: "doc.pdf", content: "%PDF-1.7"})
    end

    test "a text-only user sending .exe gets the upgrade answer", %{user: user, vault: vault} do
      user = text_only!(user)

      assert {:error, :attachment_must_be_text} =
               Attachments.upsert_attachment(user, vault, %{path: "tool.exe", content: "MZ"})
    end

    test "a text-only user may store text", %{user: user, vault: vault} do
      user = text_only!(user)

      assert {:ok, _att} =
               Attachments.upsert_attachment(user, vault, %{path: "a.txt", content: "hello"})
    end

    test "attachments off is refused", %{user: user, vault: vault} do
      user = attachments_off!(user)

      assert {:error, :attachments_disabled} =
               Attachments.upsert_attachment(user, vault, %{path: "a.txt", content: "hello"})
    end
  end
end
