defmodule Engram.AuditIndexPlansTest do
  @moduledoc """
  Scale audit F12: two reads scanned their whole table on every call. The
  embed-ceiling poll (`UsageMeters.day_stats/2`, ~182 a hour) filters on
  `embed_day`; a token request's JWKS lookup (`JwksCache`) on `jwks_uri`.
  Neither table has RLS, and both are equalities on a plain column, so
  `generic_plan/2` (seq scans off) shows whether an index can serve them.

  Also F9: the retired duplicate and unused indexes stay gone.
  """
  use Engram.DataCase, async: false

  alias Engram.OAuth.Cimd.JwksCache
  alias Engram.OAuth.Client
  alias Engram.QueryPlan
  alias Engram.QueryRecorder

  test "UsageMeters.day_stats/2 reads usage_meters_embed_day" do
    {_, queries} = QueryRecorder.record(fn -> Engram.UsageMeters.day_stats(1_000) end)
    [sql | _] = QueryPlan.reading(queries, "usage_meters")

    assert QueryPlan.generic_plan(sql, analyze: ["usage_meters"]) =~ "usage_meters_embed_day"
  end

  test "the persisted JWKS lookup reads oauth_clients_jwks_uri" do
    uri = "https://vendor.example/jwks.json"
    Engram.Cache.clear_local(:jwks)

    Repo.insert!(
      %Client{
        cimd_url: "https://vendor.example/client.json",
        cimd_fetched_at: DateTime.utc_now(),
        client_name: "Vendor",
        redirect_uris: ["https://vendor.example/cb"],
        token_endpoint_auth_method: "private_key_jwt",
        token_endpoint_auth_signing_alg: "RS256",
        jwks_uri: uri,
        jwks_cached: %{"keys" => [%{"kid" => "k"}]},
        jwks_fetched_at: DateTime.utc_now(:second),
        kind: "mcp"
      },
      skip_tenant_check: true
    )

    {_, queries} = QueryRecorder.record(fn -> JwksCache.keys(uri) end)
    [sql | _] = QueryPlan.reading(queries, "oauth_clients")

    assert QueryPlan.generic_plan(sql, analyze: ["oauth_clients"]) =~ "oauth_clients_jwks_uri"
  end

  test "the duplicate and superseded indexes are dropped" do
    %{rows: rows} =
      Repo.query!(
        "SELECT relname FROM pg_class WHERE relname = ANY($1)",
        [~w(notes_folder_ref_live notes_reconcile_due)]
      )

    assert rows == []
  end
end
