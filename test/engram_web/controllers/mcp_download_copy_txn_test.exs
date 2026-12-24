defmodule EngramWeb.McpDownloadCopyTxnTest do
  @moduledoc """
  #3331 review: an MCP download may wait for its copy job only once the copy
  row and the job are committed. Inside the MCP request transaction the
  worker cannot see them, so the wait can never succeed and holds a pool
  connection and the user's lock until it runs out.

  Through the real controller dispatch and with real commits, so this runs
  outside the sandbox (cleanup on exit): a second connection plays the worker.
  """
  use Engram.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Engram.Attachments
  alias Engram.Attachments.DownloadCopies
  alias Engram.Attachments.DownloadCopy
  alias Engram.MCP.Tools
  alias Engram.ServiceConfig
  alias Engram.Storage.InMemory
  alias EngramWeb.McpController

  @wait_ms 4_000

  setup do
    ServiceConfig.put_override(:mcp_direct_downloads, true)
    put_env!(:storage_staging_bucket, "engram-test-upload-staging")
    put_env!(:download_copy_wait_ms, @wait_ms)

    {user, vault} =
      unboxed(fn ->
        {:ok, user} = Engram.Fixtures.user_with_dek_fixture()
        vault = Engram.Fixtures.insert_vault!(user, "Downloads")
        file = %{path: "a.pdf", content: "bytes", mime_type: "application/pdf"}
        {:ok, _} = Attachments.upsert_attachment(user, vault, file)
        {user, vault}
      end)

    on_exit(fn ->
      unboxed(fn ->
        uid = Ecto.UUID.dump!(user.id)
        Repo.query!("DELETE FROM oban_jobs WHERE args->>'user_id' = $1", [user.id])
        Repo.query!("DELETE FROM attachment_download_copies WHERE user_id = $1", [uid])
        Repo.query!("DELETE FROM attachments WHERE user_id = $1", [uid])
        Repo.query!("DELETE FROM vaults WHERE user_id = $1", [uid])
        Repo.query!("DELETE FROM users WHERE id = $1", [uid])
      end)
    end)

    %{user: user, vault: vault}
  end

  defp put_env!(key, value) do
    prev = Application.get_env(:engram, key)
    Application.put_env(:engram, key, value)
    on_exit(fn -> Application.put_env(:engram, key, prev) end)
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp call(name, ctx, args) do
    {:ok, tool} = Tools.get(name)

    Task.async(fn ->
      started = System.monotonic_time(:millisecond)

      {result, status, _} =
        unboxed(fn -> McpController.run_tool_handler(tool, ctx.user, ctx.vault, args) end)

      {status, result, System.monotonic_time(:millisecond) - started}
    end)
  end

  # What another connection sees: the copy and how many jobs it has.
  defp committed(user) do
    unboxed(fn ->
      copy =
        Repo.one(from(c in DownloadCopy, where: c.user_id == ^user.id), skip_tenant_check: true)

      jobs =
        Repo.aggregate(
          from(j in Oban.Job,
            where:
              j.worker == "Engram.Workers.CopyAttachment" and
                fragment("?->>'user_id'", j.args) == ^user.id
          ),
          :count
        )

      {copy, jobs}
    end)
  end

  defp await_committed(user, tries \\ 30) do
    case committed(user) do
      {%DownloadCopy{} = copy, 1} ->
        copy

      _ when tries > 0 ->
        Process.sleep(50)
        await_committed(user, tries - 1)

      other ->
        flunk("not visible to another connection during the wait: #{inspect(other)}")
    end
  end

  test "the download tool's copy is made while it waits, in one call", ctx do
    task = call("get_attachment_download_target", ctx, %{"path" => "a.pdf"})
    copy = await_committed(ctx.user)
    refute Task.yield(task, 0)

    args = %{"copy_id" => copy.id, "user_id" => copy.user_id}
    assert :ok = unboxed(fn -> DownloadCopies.run(args) end)

    assert {:ok, {:ok, %{"structuredContent" => %{"url" => url}}}, ms} = Task.await(task, 10_000)
    assert {:ok, "bytes"} = InMemory.get_presigned(url)
    assert ms < @wait_ms
  end

  test "read_notes queues the copy and does not wait in its transaction", ctx do
    task = call("read_notes", ctx, %{"paths" => ["a.pdf"]})
    assert {:ok, {:ok, result}, ms} = Task.await(task, 10_000)

    assert ms < @wait_ms
    assert inspect(result, limit: :infinity) =~ "is being prepared"
    assert {%DownloadCopy{ready_at: nil}, 1} = committed(ctx.user)
  end

  test "a request inside a transaction never sleeps", ctx do
    unboxed(fn ->
      {:ok, att} = Attachments.get_attachment_meta(ctx.user, ctx.vault, "a.pdf")
      started = System.monotonic_time(:millisecond)

      Repo.with_tenant!(ctx.user.id, fn ->
        assert {:preparing, _} = DownloadCopies.request(ctx.user, ctx.vault, att)
      end)

      assert System.monotonic_time(:millisecond) - started < @wait_ms
    end)
  end
end
