defmodule Engram.OAuthRefreshGraceTest do
  @moduledoc """
  Refresh-token reuse grace window (#1974).

  A client whose rotation response is lost retries with the token it still
  holds. Without a grace window that retry is indistinguishable from theft, so
  RFC 6749 §10.4 revoked the whole family and the connection died; access
  tokens last 15 min, so the risk recurred every 15 min (the 2026-10-12 churn).

  Within the window, and only while the successor has never been used, the
  replay re-issues: the unused successor is revoked and a new one minted, so
  the family never has two live tokens. Anything else is still reuse.
  """
  use Engram.DataCase, async: true

  import Ecto.Query
  import Engram.OAuthHelpers, only: [code_from_redirect: 1, pkce_pair: 0]
  import ExUnit.CaptureLog

  alias Engram.OAuth
  alias Engram.OAuth.RefreshToken
  alias Engram.Repo

  setup do
    {:ok, client} =
      OAuth.register_client(%{
        "redirect_uris" => ["https://claude.ai/api/mcp/auth_callback"],
        "client_name" => "Claude"
      })

    redirect_uri = hd(client.redirect_uris)
    {verifier, challenge} = pkce_pair()

    {:ok, validated} =
      OAuth.validate_authorization_request(%{
        "client_id" => client.client_id,
        "redirect_uri" => redirect_uri,
        "response_type" => "code",
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "scope" => "mcp"
      })

    {:ok, url} = OAuth.mint_authorization_code(insert(:user), validated, :all, nil)

    {:ok, %{refresh_token: rt1}} =
      OAuth.exchange_authorization_code(%{
        "code" => code_from_redirect(url),
        "redirect_uri" => redirect_uri,
        "client_id" => client.client_id,
        "code_verifier" => verifier
      })

    %{client_id: client.client_id, rt1: rt1}
  end

  defp row(raw) do
    hash = Engram.Crypto.sha256_hex(raw)
    Repo.one!(from(r in RefreshToken, where: r.token_hash == ^hash), skip_tenant_check: true)
  end

  defp live_in_family(family_id) do
    Repo.aggregate(
      from(r in RefreshToken,
        where: r.family_id == ^family_id and is_nil(r.consumed_at) and is_nil(r.revoked_at)
      ),
      :count,
      skip_tenant_check: true
    )
  end

  defp age_consumed(raw, seconds) do
    at = DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.truncate(:second)

    raw
    |> row()
    |> Ecto.Changeset.change(consumed_at: at)
    |> Repo.update!(skip_tenant_check: true)
  end

  test "a replay inside the window re-issues and revokes the unused successor", ctx do
    {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    log =
      capture_log(fn ->
        assert {:ok, %{refresh_token: rt3}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
        send(self(), {:rt3, rt3})
      end)

    assert_received {:rt3, rt3}
    assert log =~ "oauth_refresh_grace_reissue"
    assert log =~ "within_grace=true"

    assert row(rt2).revoked_at
    refute row(rt3).revoked_at
    assert live_in_family(row(rt3).family_id) == 1
    assert {:ok, _} = OAuth.rotate_refresh_token(rt3, ctx.client_id)
  end

  test "a replay after the window is reuse and revokes the family", ctx do
    {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    age_consumed(ctx.rt1, 61)

    log =
      capture_log(fn ->
        assert {:error, {:invalid_grant, :refresh_token_reuse}} =
                 OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
      end)

    assert log =~ "within_grace=false"
    assert live_in_family(row(rt2).family_id) == 0
  end

  # The client provably received the successor, so the old token in anyone
  # else's hands is theft, however soon it arrives.
  test "a replay after the successor was used is reuse, even inside the window", ctx do
    {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    {:ok, %{refresh_token: rt3}} = OAuth.rotate_refresh_token(rt2, ctx.client_id)

    assert {:error, {:invalid_grant, :refresh_token_reuse}} =
             OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    assert live_in_family(row(rt3).family_id) == 0
  end

  # Fifth review #4: successors are found by lineage, not by `inserted_at >=
  # consumed_at`. `inserted_at` is the minting node's clock, so a re-issue
  # minted on a lagging node used to be invisible to the next replay, and the
  # client's later use of it went unseen: theft re-issued instead of revoking.
  test "a used re-issue minted on a lagging clock still makes a replay reuse", ctx do
    {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    {:ok, %{refresh_token: rt3}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    rt3
    |> row()
    |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -300, :second))
    |> Repo.update!(skip_tenant_check: true)

    {:ok, %{refresh_token: rt4}} = OAuth.rotate_refresh_token(rt3, ctx.client_id)

    assert {:error, {:invalid_grant, :refresh_token_reuse}} =
             OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    assert live_in_family(row(rt4).family_id) == 0
  end

  test "a re-issue minted on a lagging clock is still superseded by the next replay", ctx do
    {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    {:ok, %{refresh_token: rt3}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    rt3
    |> row()
    |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -300, :second))
    |> Repo.update!(skip_tenant_check: true)

    assert {:ok, %{refresh_token: rt5}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    assert row(rt3).superseded_at
    assert live_in_family(row(rt5).family_id) == 1
  end

  # Second review of #1974: three or more duplicates of one retry are still
  # the lost-response case. Each re-issues; only one token is ever live.
  test "every replay inside the window re-issues, leaving one live token", ctx do
    {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    {:ok, %{refresh_token: rt4}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    assert live_in_family(row(rt4).family_id) == 1
    refute row(rt4).revoked_at
  end

  # Approved follow-up #1: the re-issues per presented token are capped, and
  # the window is anchored at the token's first use (its consumed_at, set
  # once), so a stream of replays can neither mint forever nor slide the
  # window. Hydra caps the same way (persister_oauth2.go, used_times < N).
  test "re-issues are capped at 5 per token; the 6th replay is reuse", ctx do
    {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    first_use = row(ctx.rt1).consumed_at

    for _ <- 1..5, do: assert({:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id))

    assert row(ctx.rt1).consumed_at == first_use

    log =
      capture_log(fn ->
        assert {:error, {:invalid_grant, :refresh_token_reuse}} =
                 OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
      end)

    assert log =~ "oauth_refresh_reuse"
    assert live_in_family(row(ctx.rt1).family_id) == 0
  end

  # A successor revoked any other way (RFC 7009) must stay revoked: a replay
  # of its parent is not a way back in. The revoke marked the parent too, so
  # the replay is refused as revoked (not reuse: see the Disconnect case).
  test "a replay never resurrects a successor revoked by the client", ctx do
    {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    :ok = OAuth.revoke_token(rt2, ctx.client_id, nil)

    assert {:error, {:invalid_grant, :refresh_token_revoked}} =
             OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    assert live_in_family(row(rt2).family_id) == 0
  end

  # Disconnect revokes every row of the family, the consumed ones too. The
  # family is already dead, so a client presenting its old token later is
  # answered revoked and raises no theft alert.
  test "a consumed token presented after Disconnect is revoked, not logged as reuse", ctx do
    {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    old = row(ctx.rt1)
    :ok = Engram.Connections.revoke_oauth_grant(old.user_id, old.family_id)

    log =
      capture_log(fn ->
        for raw <- [ctx.rt1, rt2] do
          assert {:error, {:invalid_grant, :refresh_token_revoked}} =
                   OAuth.rotate_refresh_token(raw, ctx.client_id)
        end
      end)

    refute reuse_logged?(log, ctx)
  end

  # A used token that is revoked while its family still has a live row (one
  # row revoked alone, as an older release did): presenting it revokes the
  # family, which is the theft signal, logged once. Answered revoked.
  test "a used token that first revokes its family is logged as reuse, once", ctx do
    {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    ctx.rt1
    |> row()
    |> Ecto.Changeset.change(revoked_at: DateTime.utc_now(:second))
    |> Repo.update!(skip_tenant_check: true)

    log =
      capture_log(fn ->
        assert {:error, {:invalid_grant, :refresh_token_revoked}} =
                 OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
      end)

    assert reuse_logged?(log, ctx)
    assert log =~ "reason=family_revoked"
    assert row(rt2).revoked_at

    log =
      capture_log(fn ->
        assert {:error, {:invalid_grant, :refresh_token_revoked}} =
                 OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
      end)

    refute reuse_logged?(log, ctx)
  end

  # Review of #1974: every re-issue is visible, with whether it came from the
  # address that received the successor. A thief replaying from elsewhere
  # inside the window still gets a token, so this is the trail.
  test "a re-issue logs the client and whether the IP matched the rotation", ctx do
    {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id, ip: "203.0.113.7")

    log =
      capture_log(fn ->
        assert {:ok, _} =
                 OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id, ip: "198.51.100.9")
      end)

    assert log =~ "oauth_refresh_grace_reissue"
    assert log =~ "client_id=#{row(ctx.rt1).client_id}"
    assert log =~ "ip_matched=false"
  end

  test "a re-issue from the rotation's own IP logs ip_matched=true", ctx do
    {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id, ip: "203.0.113.7")

    log =
      capture_log(fn ->
        assert {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id, ip: "203.0.113.7")
      end)

    assert log =~ "oauth_refresh_grace_reissue"
    assert log =~ "ip_matched=true"
  end

  # Only one of the two holders can be the client. If the successor the grace
  # revoked turns up later, someone else had a copy: the family dies.
  test "the revoked successor used after a re-issue revokes the family", ctx do
    {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    {:ok, %{refresh_token: rt3}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    # Every family kill is logged (2026-10-24 triage): this one used to revoke
    # silently, so it was missing from every count of killed connections.
    log =
      capture_log(fn ->
        assert {:error, {:invalid_grant, :refresh_token_revoked}} =
                 OAuth.rotate_refresh_token(rt2, ctx.client_id)
      end)

    assert log =~ "oauth_refresh_reuse"
    assert log =~ "reason=superseded_reuse"
    assert live_in_family(row(rt3).family_id) == 0

    # The family is dead now: presenting the token again kills nothing new.
    log =
      capture_log(fn ->
        assert {:error, {:invalid_grant, :refresh_token_revoked}} =
                 OAuth.rotate_refresh_token(rt2, ctx.client_id)
      end)

    refute reuse_logged?(log, ctx)
  end

  test "a replay from another client never re-issues", ctx do
    {:ok, other} =
      OAuth.register_client(%{
        "redirect_uris" => ["https://example.com/cb"],
        "client_name" => "Other"
      })

    {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    assert {:error, {:invalid_grant, :client_mismatch}} =
             OAuth.rotate_refresh_token(ctx.rt1, other.client_id)

    refute row(rt2).revoked_at
  end

  # Reuse detection needs the used rows: a replay of a token whose row was
  # pruned reads as unknown, not as reuse, and revokes nothing. The hourly
  # cleanup keeps a consumed row for 24h after its use (revoked rows 7 days),
  # well past the 60s grace window. Past 24h a replay is no longer caught as
  # reuse: an accepted tradeoff (2026-10-20 audit), since every rotation left
  # a row behind until the family expired.
  test "cleanup keeps a used refresh token for 24h, and a replay then is reuse", ctx do
    {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    age_consumed(ctx.rt1, 23 * 3600)
    {:ok, %{refresh_token: rt3}} = OAuth.rotate_refresh_token(rt2, ctx.client_id)

    OAuth.cleanup_expired()
    assert row(ctx.rt1).consumed_at

    # The family is live (rt3), so the replay is reuse and revokes it.
    log =
      capture_log(fn ->
        assert {:error, {:invalid_grant, :refresh_token_reuse}} =
                 OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
      end)

    assert log =~ "oauth_refresh_reuse"
    assert live_in_family(row(rt3).family_id) == 0

    # Revoked rows are kept for the 7-day reap, consumed or not, even past
    # the consumed-row grace: they are what marks the family revoked.
    age_consumed(ctx.rt1, 25 * 3600)

    rt3
    |> row()
    |> Ecto.Changeset.change(revoked_at: DateTime.add(DateTime.utc_now(:second), -31 * 60))
    |> Repo.update!(skip_tenant_check: true)

    OAuth.cleanup_expired()

    assert row(ctx.rt1).consumed_at
    assert row(rt3).revoked_at
  end

  test "cleanup deletes a used refresh token 24h after its use, leaving the family live",
       ctx do
    {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
    age_consumed(ctx.rt1, 24 * 3600 + 60)
    family_id = row(rt2).family_id
    user_id = row(rt2).user_id

    OAuth.cleanup_expired()

    hash = Engram.Crypto.sha256_hex(ctx.rt1)

    refute Repo.exists?(from(r in RefreshToken, where: r.token_hash == ^hash),
             skip_tenant_check: true
           )

    assert live_in_family(family_id) == 1

    # The replay now reads as an unknown token and revokes nothing.
    assert {:error, {:invalid_grant, :refresh_token_unknown}} =
             OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

    assert live_in_family(family_id) == 1

    # The live leaf still proves the connection to the announcer.
    internal = row(rt2).client_id
    assert OAuth.prior_connection?(user_id, internal, Ecto.UUID.generate())

    assert {:ok, _} = OAuth.rotate_refresh_token(rt2, ctx.client_id)
  end

  # #2299: the kill line says what tells a lost reply from two processes or a
  # copy. Read from the formatted text, so an unregistered metadata key fails.
  describe "a family kill logs what the rows say" do
    @codex "codex-mcp-client/0.165.2 (linux)"

    test "successor never used, replay from the same IP", ctx do
      {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id, ip: "203.0.113.7")
      age_consumed(ctx.rt1, 300)

      line = kill_line(ctx.rt1, ctx, ip: "203.0.113.7", user_agent: @codex)

      assert [_, seconds] = Regex.run(~r/used_seconds_ago=(\d+)/, line)
      assert String.to_integer(seconds) in 300..360
      assert line =~ "successor=unused"
      assert line =~ "ip_matched=true"
      assert line =~ "client_agent=codex"
      assert line =~ "client_version=0.165"
      refute line =~ "203.0.113.7"
    end

    test "successor used, replay from another IP", ctx do
      {:ok, %{refresh_token: rt2}} =
        OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id, ip: "203.0.113.7")

      {:ok, _} = OAuth.rotate_refresh_token(rt2, ctx.client_id, ip: "203.0.113.7")

      line = kill_line(ctx.rt1, ctx, ip: "198.51.100.9")

      assert line =~ "successor=used"
      assert line =~ "ip_matched=false"
      refute line =~ "198.51.100.9"
    end

    # The IP of the first successor counts, as for a grace re-issue, and one
    # used re-issue is enough for "used".
    test "several successors", ctx do
      {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id, ip: "203.0.113.7")

      {:ok, %{refresh_token: rt3}} =
        OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id, ip: "198.51.100.9")

      {:ok, _} = OAuth.rotate_refresh_token(rt3, ctx.client_id, ip: "198.51.100.9")

      line = kill_line(ctx.rt1, ctx, ip: "198.51.100.9")
      assert line =~ "successor=used"
      assert line =~ "ip_matched=false"
    end

    test "an IP missing on either side is unknown", ctx do
      {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id, ip: "203.0.113.7")
      age_consumed(ctx.rt1, 300)
      assert kill_line(ctx.rt1, ctx, []) =~ "ip_matched=unknown"
    end

    test "no IP recorded for the successor is unknown", ctx do
      {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
      age_consumed(ctx.rt1, 300)
      assert kill_line(ctx.rt1, ctx, ip: "203.0.113.7") =~ "ip_matched=unknown"
    end

    test "a superseded token was never used and has no successor", ctx do
      {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
      {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)

      line = kill_line(rt2, ctx, user_agent: @codex)
      assert line =~ "reason=superseded_reuse"
      assert line =~ "successor=none"
      assert line =~ "ip_matched=unknown"
      refute line =~ "used_seconds_ago"
    end

    test "a used token of a family that was already partly revoked", ctx do
      {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id, ip: "203.0.113.7")

      ctx.rt1
      |> row()
      |> Ecto.Changeset.change(revoked_at: DateTime.utc_now(:second))
      |> Repo.update!(skip_tenant_check: true)

      line = kill_line(ctx.rt1, ctx, ip: "203.0.113.7")
      assert line =~ "reason=family_revoked"
      assert line =~ "successor=unused"
      assert line =~ "ip_matched=true"
    end

    test "a User-Agent never reaches the line as text", ctx do
      {:ok, _} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
      age_consumed(ctx.rt1, 300)

      line = kill_line(ctx.rt1, ctx, user_agent: "codex-mcp-client/9evil\nsuccessor=used")
      assert line =~ "client_agent=codex"
      assert line =~ "client_version=unknown"
      refute line =~ "evil"
    end

    # A NUL byte makes Postgres refuse the query itself, which aborts a
    # transaction that has no savepoint: the revoke would then fail too.
    test "a failed read still refuses, revokes and logs", ctx do
      {:ok, %{refresh_token: rt2}} = OAuth.rotate_refresh_token(ctx.rt1, ctx.client_id)
      age_consumed(ctx.rt1, 300)

      line = kill_line(ctx.rt1, ctx, ip: "\0")

      assert line =~ "successor=unknown"
      assert line =~ "ip_matched=unknown"
      assert line =~ "used_seconds_ago=30"
      assert row(rt2).revoked_at
      assert live_in_family(row(rt2).family_id) == 0
    end

    test "one query, on a kill only", ctx do
      {{:ok, %{refresh_token: rt2}}, 0} = fact_reads(ctx.rt1, ctx)
      {{:ok, _}, 0} = fact_reads(ctx.rt1, ctx)
      {{:error, _}, 0} = fact_reads(rt2, ctx)
      {{:error, _}, 0} = fact_reads(ctx.rt1, ctx)
    end

    test "one query for a replayed token, none for its retries", ctx do
      {{:ok, _}, 0} = fact_reads(ctx.rt1, ctx)
      age_consumed(ctx.rt1, 300)
      {{:error, _}, 1} = fact_reads(ctx.rt1, ctx)
      {{:error, _}, 0} = fact_reads(ctx.rt1, ctx)
    end
  end

  # The kill's own log line, naming this test's client.
  defp kill_line(raw, ctx, opts) do
    log =
      capture_log(fn ->
        assert {:error, {:invalid_grant, _}} =
                 OAuth.rotate_refresh_token(raw, ctx.client_id, opts)
      end)

    client_id = row(ctx.rt1).client_id

    assert [line] =
             log
             |> String.split("\n")
             |> Enum.filter(&(&1 =~ "oauth_refresh_reuse" and &1 =~ "client_id=#{client_id}"))

    line
  end

  # The rotation's result and how many times it read the successors' facts.
  # Query telemetry runs in the calling process, so other tests never count.
  defp fact_reads(raw, ctx) do
    me = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:engram, :repo, :query],
      fn _event, _measurements, %{query: sql}, _config ->
        if self() == me and sql =~ ~r/"last_used_ip" = \$/, do: send(me, ref)
      end,
      nil
    )

    result = OAuth.rotate_refresh_token(raw, ctx.client_id, ip: "203.0.113.7")
    :telemetry.detach(ref)
    {result, received(ref, 0)}
  end

  defp received(ref, n) do
    receive do
      ^ref -> received(ref, n + 1)
    after
      0 -> n
    end
  end

  # `capture_log/1` sees every process's logs and this module is async, so a
  # concurrent test's reuse line (e.g. `OAuthTokenRejectionLogTest`) lands
  # here too. Only a line naming this test's client (the row's internal id) counts.
  defp reuse_logged?(log, ctx) do
    client_id = row(ctx.rt1).client_id

    log
    |> String.split("\n")
    |> Enum.any?(&(&1 =~ "oauth_refresh_reuse" and &1 =~ "client_id=#{client_id}"))
  end
end
