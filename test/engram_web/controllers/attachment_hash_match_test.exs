defmodule EngramWeb.AttachmentHashMatchTest do
  @moduledoc """
  `POST /api/attachments/hash-match`: a syncing client sends the unkeyed
  plaintext digest of files it already holds and learns which ones the server
  holds byte-identical, so it can skip downloading them. Read-only, scoped to
  the caller's vault, bounded per request.
  """
  use EngramWeb.ConnCase, async: false

  import Ecto.Query

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Repo

  setup %{conn: conn} do
    user = insert(:user)
    {:ok, user} = Engram.Crypto.ensure_user_dek(user)
    vault = insert(:vault, user: user, is_default: true)
    {:ok, api_key, _} = Engram.Accounts.create_api_key(user, "test-key")
    lift_api_rps_cap!(user)

    conn = put_req_header(conn, "authorization", "Bearer #{api_key}")
    %{conn: conn, user: user, vault: vault}
  end

  defp upload!(user, vault, path, bytes) do
    {:ok, att} =
      Attachments.upsert_attachment(user, vault, %{
        "path" => path,
        "content_base64" => Base.encode64(bytes)
      })

    att
  end

  defp digest_hex(bytes),
    do: SegmentedCipher.plaintext_digest([bytes]) |> Base.encode16(case: :lower)

  defp item(path, bytes), do: %{path: path, plaintext_digest: digest_hex(bytes)}

  defp set_row!(att, set) do
    {1, _} =
      Repo.update_all(from(a in Attachment, where: a.id == ^att.id), [set: set],
        skip_tenant_check: true
      )
  end

  defp match(conn, items) do
    conn
    |> post("/api/attachments/hash-match", %{items: items})
    |> json_response(200)
    |> Map.fetch!("matches")
  end

  test "returns the paths whose stored bytes equal the client's, with the server hash", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    same = upload!(user, vault, "img/same.png", "same bytes")
    _diff = upload!(user, vault, "img/diff.png", "server bytes")

    matches =
      match(conn, [
        item("img/same.png", "same bytes"),
        item("img/diff.png", "local edit"),
        item("img/absent.png", "anything")
      ])

    assert matches == [%{"path" => "img/same.png", "content_hash" => same.content_hash}]

    # The hash is the one every other read reports, so the client can record it.
    %{"content_hash" => served} =
      conn |> get("/api/attachments/img/same.png") |> json_response(200)

    assert served == same.content_hash
  end

  test "an empty file matches by the zero-chunk digest", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    att = upload!(user, vault, "empty.txt", "")

    assert match(conn, [item("empty.txt", "")]) == [
             %{"path" => "empty.txt", "content_hash" => att.content_hash}
           ]
  end

  test "a v1-hash row never matches (its hash is over the plaintext, not the digest)", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    att = upload!(user, vault, "old.png", "old bytes")
    {:ok, key} = Engram.Crypto.dek_content_hash_key(user)

    set_row!(att,
      content_hash_version: 1,
      content_hash: Engram.Crypto.hmac_content_hash(key, "old bytes")
    )

    assert match(conn, [item("old.png", "old bytes")]) == []
  end

  test "a pending or failed (unservable) row never matches", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    pending = upload!(user, vault, "pending.png", "p")
    failed = upload!(user, vault, "failed.png", "f")
    set_row!(pending, verified: nil)
    set_row!(failed, verified: false)

    assert match(conn, [item("pending.png", "p"), item("failed.png", "f")]) == []
  end

  test "a deleted row never matches", ctx do
    %{conn: conn, user: user, vault: vault} = ctx
    upload!(user, vault, "gone.png", "g")
    :ok = Attachments.delete_attachment(user, vault, "gone.png")

    assert match(conn, [item("gone.png", "g")]) == []
  end

  test "scoped to the request's vault", ctx do
    %{conn: conn, user: user} = ctx
    other = insert(:vault, user: user, is_default: false)
    upload!(user, other, "elsewhere.png", "e")

    assert match(conn, [item("elsewhere.png", "e")]) == []

    assert [%{"path" => "elsewhere.png"}] =
             conn
             |> put_req_header("x-vault-id", other.id)
             |> match([item("elsewhere.png", "e")])
  end

  test "another user's identical file never matches", ctx do
    %{conn: conn} = ctx
    stranger = insert(:user)
    {:ok, stranger} = Engram.Crypto.ensure_user_dek(stranger)
    their_vault = insert(:vault, user: stranger, is_default: true)
    upload!(stranger, their_vault, "shared.png", "s")

    assert match(conn, [item("shared.png", "s")]) == []
  end

  test "over the batch cap is refused before any read", ctx do
    max = Engram.Batch.batch_request_max()
    items = for i <- 0..max, do: item("f#{i}.png", "x")

    assert %{"error" => "batch_too_large", "max" => ^max} =
             ctx.conn
             |> post("/api/attachments/hash-match", %{items: items})
             |> json_response(422)
  end

  test "a malformed body or digest is a 400", ctx do
    %{conn: conn} = ctx
    assert conn |> post("/api/attachments/hash-match", %{}) |> json_response(400)

    for bad <- ["abc", String.duplicate("z", 64), 42, nil] do
      assert conn
             |> post("/api/attachments/hash-match", %{
               items: [%{path: "a.png", plaintext_digest: bad}]
             })
             |> json_response(400)
    end

    assert conn
           |> post("/api/attachments/hash-match", %{items: [%{plaintext_digest: digest_hex("")}]})
           |> json_response(400)
  end

  test "an empty batch answers no matches", ctx do
    assert match(ctx.conn, []) == []
  end

  test "advertised to sync clients" do
    assert EngramWeb.UserChannel.features().attachment_hash_match == true
  end
end
