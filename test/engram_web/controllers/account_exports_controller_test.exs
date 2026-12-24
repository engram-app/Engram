defmodule EngramWeb.AccountExportsControllerTest do
  use EngramWeb.ConnCase, async: false
  use Oban.Testing, repo: Engram.Repo

  import Engram.Fixtures

  alias Engram.Accounts
  alias Engram.Accounts.Export.Schema
  alias Engram.Repo
  alias Engram.Test.HookedStorage
  alias Engram.Workers.AccountExport

  setup do
    Engram.Test.ExportZip.reset_storage()
    # The first user of an instance is its admin; the others are plain members.
    {:ok, _} = Accounts.create_user_with_password("bootstrap-admin@example.com", "password123")
    {:ok, user} = Accounts.create_user_with_password("export@example.com", "password123")
    {:ok, other} = Accounts.create_user_with_password("other@example.com", "password123")
    %{user: user, other: other}
  end

  defp as(user) do
    build_conn() |> put_req_header("authorization", "Bearer " <> Accounts.generate_jwt(user))
  end

  defp ready_export!(user) do
    vault = insert_vault!(user, "My vault")
    insert_note!(user, vault, %{path: "Hidden.md", content: "hello"})

    assert %{"exports" => [%{"id" => id}]} =
             user |> as() |> post("/api/account/exports") |> json_response(202)

    :ok = perform_job(AccountExport, %{"export_id" => id, "user_id" => user.id})
    id
  end

  defp change!(id, fields) do
    Schema
    |> Repo.get!(id, skip_tenant_check: true)
    |> Ecto.Changeset.change(fields)
    |> Repo.update!(skip_tenant_check: true)
  end

  defp presigning_storage do
    HookedStorage.install()
    HookedStorage.hook({:selfhost?, 0}, fn _ -> false end)
    parent = self()

    HookedStorage.hook({:sign_url, 2}, fn [key, opts] ->
      send(parent, {:signed, key, opts})
      "https://exports.example/signed"
    end)
  end

  test "a failed export says so when it was too large, and gives no other detail", %{user: user} do
    id = ready_export!(user)
    shown = fn -> user |> as() |> get("/api/account/exports") |> json_response(200) end

    change!(id, status: :failed, error_reason: "too_large")
    assert %{"exports" => [%{"status" => "failed", "error" => "too_large"}]} = shown.()

    change!(id, error_reason: "http_error 503 SlowDown")
    assert %{"exports" => [%{"status" => "failed", "error" => nil}]} = shown.()
  end

  test "request, wait, download through the server", %{user: user} do
    assert %{"enabled" => true, "exports" => [], "blocked" => nil} =
             user |> as() |> get("/api/account/exports") |> json_response(200)

    id = ready_export!(user)

    assert %{"exports" => [export], "blocked" => "lifetime_exceeded"} =
             user |> as() |> get("/api/account/exports") |> json_response(200)

    assert %{"id" => ^id, "status" => "ready", "expires_at" => expires} = export
    assert is_binary(expires)
    assert [%{"part" => 1, "vault_name" => "My vault", "warnings" => 0}] = export["archives"]

    base = "/api/account/exports/#{id}/parts/1"
    assert %{"url" => nil} = user |> as() |> post(base <> "/download") |> json_response(200)

    conn = user |> as() |> get(base <> "/file")
    assert response(conn, 200)
    assert get_resp_header(conn, "content-type") == ["application/zip"]

    assert [~s(attachment; filename="engram-export-) <> _] =
             get_resp_header(conn, "content-disposition")

    assert {:ok, [{~c"Hidden.md", "hello"}]} = :zip.unzip(conn.resp_body, [:memory])
    assert Repo.get!(Schema, id, skip_tenant_check: true).downloaded_at
  end

  test "the link is short-lived and shows no name", %{user: user} do
    id = ready_export!(user)
    presigning_storage()

    conn = user |> as() |> post("/api/account/exports/#{id}/parts/1/download")
    assert %{"url" => "https://exports.example/signed"} = json_response(conn, 200)
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]

    assert_received {:signed, key, opts}
    assert key =~ id
    assert opts[:ttl] == 300

    assert {_, "attachment; " <> _} =
             List.keyfind(opts[:query], "response-content-disposition", 0)

    refute inspect({key, opts}) =~ "My vault"
    assert Repo.get!(Schema, id, skip_tenant_check: true).downloaded_at
  end

  test "someone else's export does not exist", %{user: user, other: other} do
    id = ready_export!(user)
    presigning_storage()

    for {method, path} <- [post: "download", get: "file"] do
      conn = dispatch(as(other), @endpoint, method, "/api/account/exports/#{id}/parts/1/#{path}")
      assert json_response(conn, 404) == %{"error" => "not_found"}
    end

    assert %{"exports" => []} = other |> as() |> get("/api/account/exports") |> json_response(200)
    refute_received {:signed, _, _}
    refute Repo.get!(Schema, id, skip_tenant_check: true).downloaded_at
  end

  test "past its date: no link and no file, before the sweep has run too", %{user: user} do
    id = ready_export!(user)
    change!(id, expires_at: DateTime.add(DateTime.utc_now(), -1, :second))
    presigning_storage()

    for {method, path} <- [post: "download", get: "file"] do
      conn = dispatch(as(user), @endpoint, method, "/api/account/exports/#{id}/parts/1/#{path}")
      assert json_response(conn, 409) == %{"error" => "not_ready"}
    end

    refute_received {:signed, _, _}

    assert %{"exports" => [%{"status" => "expired", "archives" => []}], "blocked" => nil} =
             user |> as() |> get("/api/account/exports") |> json_response(200)
  end

  test "bad ids and part numbers are a 404", %{user: user} do
    id = ready_export!(user)

    for path <- ["#{id}/parts/2", "#{id}/parts/0", "#{id}/parts/x", "nope/parts/1"] do
      assert user |> as() |> post("/api/account/exports/#{path}/download") |> json_response(404)
      assert user |> as() |> get("/api/account/exports/#{path}/file") |> json_response(404)
    end
  end

  test "caps answer with their reason", %{user: user} do
    ready_export!(user)

    assert %{"error" => "lifetime_exceeded"} =
             user |> as() |> post("/api/account/exports") |> json_response(403)

    {:ok, second} = Accounts.create_user_with_password("second@example.com", "password123")
    assert second |> as() |> post("/api/account/exports") |> json_response(202)

    assert %{"error" => "already_running"} =
             second |> as() |> post("/api/account/exports") |> json_response(409)
  end

  test "switched off: the list says so, the rest is a 404", %{user: user} do
    id = ready_export!(user)
    Application.put_env(:engram, :account_export, false)
    on_exit(fn -> Application.put_env(:engram, :account_export, true) end)

    assert %{"enabled" => false, "exports" => []} =
             user |> as() |> get("/api/account/exports") |> json_response(200)

    assert user |> as() |> post("/api/account/exports") |> json_response(404)

    assert user
           |> as()
           |> post("/api/account/exports/#{id}/parts/1/download")
           |> json_response(404)

    assert user |> as() |> get("/api/account/exports/#{id}/parts/1/file") |> json_response(404)
  end

  test "an API key cannot take the account with it", %{user: user} do
    {:ok, key, _} = Accounts.create_api_key(user, "k")
    conn = build_conn() |> put_req_header("authorization", "Bearer " <> key)
    assert conn |> get("/api/account/exports") |> json_response(403)
    assert conn |> post("/api/account/exports") |> json_response(403)
    assert build_conn() |> get("/api/account/exports") |> json_response(401)
  end

  test "a deleted account is refused", %{user: user} do
    id = ready_export!(user)
    conn = as(user)

    user
    |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
    |> Repo.update!(skip_tenant_check: true)

    assert conn |> post("/api/account/exports/#{id}/parts/1/download") |> json_response(410)
  end
end
