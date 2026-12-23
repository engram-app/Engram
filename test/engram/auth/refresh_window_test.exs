defmodule Engram.Auth.RefreshWindowTest do
  @moduledoc """
  Parallel refreshes of one sign-in that must not sign anyone out, and the
  counters that show how often they happen (#2211).
  """
  use Engram.DataCase, async: true

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Auth.{DeviceFlow, DeviceRefreshToken, RefreshLeeway, RefreshToken}

  @reuse [:engram, :auth, :refresh_window_reuse]
  @side_by_side [:engram, :auth, :refresh_side_by_side]

  setup do
    # Own process only: async siblings refresh tokens too.
    %{ref: Engram.OwnEvents.attach([@reuse, @side_by_side]), user: insert(:user)}
  end

  # An async sibling's refresh must not fail a `refute_received` below.
  test "another process's refreshes are not seen", %{ref: ref} do
    fn -> :telemetry.execute(@reuse, %{count: 1}, %{path: :local, successor: :used}) end
    |> Task.async()
    |> Task.await()

    refute_received {_, ^ref, _, _}
  end

  for path <- [:device, :local] do
    describe "#{path}" do
      setup %{user: user}, do: %{path: unquote(path), first: sign_in(unquote(path), user)}

      # Two devices sharing a synced settings file.
      test "two clients holding one token both stay signed in", ctx do
        a = refresh!(ctx.path, ctx.first)
        b = refresh!(ctx.path, ctx.first)
        age_past_window(ctx)
        a = refresh!(ctx.path, a)
        b = refresh!(ctx.path, b)
        age_past_window(ctx)
        refresh!(ctx.path, a)
        refresh!(ctx.path, b)
      end

      # Browser tabs share a cookie, and the last reply to ARRIVE sets it.
      test "the older of two replies being the one kept still refreshes", ctx do
        kept = refresh!(ctx.path, ctx.first)
        _overwritten = refresh!(ctx.path, ctx.first)
        age_past_window(ctx)
        refresh!(ctx.path, kept)
      end

      test "ten clients starting at once on one token all refresh", ctx do
        for _ <- 1..10, do: refresh!(ctx.path, ctx.first)
      end

      test "a reuse is counted by whether a successor was used", ctx do
        %{ref: ref, path: path} = ctx
        next = refresh!(path, ctx.first)
        refute_received {@reuse, ^ref, _, _}

        refresh!(path, ctx.first)
        assert_received {@reuse, ^ref, %{count: 1}, %{path: ^path, successor: :unused}}

        refresh!(path, next)
        refresh!(path, ctx.first)
        assert_received {@reuse, ^ref, %{count: 1}, %{path: ^path, successor: :used}}
      end

      test "a lost older reply is not counted as side by side", ctx do
        %{ref: ref, path: path} = ctx
        _lost = refresh!(path, ctx.first)
        current = refresh!(path, ctx.first)
        age_past_window(ctx)
        refresh!(path, refresh!(path, current))
        refute_received {@side_by_side, ^ref, _, _}
      end

      # The kept token is the older one, so the rule would end this too.
      test "a lost newer reply is counted as side by side once", ctx do
        %{ref: ref, path: path} = ctx
        kept = refresh!(path, ctx.first)
        _lost = refresh!(path, ctx.first)
        age_past_window(ctx)
        next = refresh!(path, kept)
        assert_received {@side_by_side, ^ref, %{count: 1}, %{path: ^path}}
        refresh!(path, refresh!(path, next))
        refute_received {@side_by_side, ^ref, _, _}
      end

      test "two clients in use are counted as side by side", ctx do
        %{ref: ref, path: path} = ctx
        a = refresh!(path, ctx.first)
        b = refresh!(path, ctx.first)
        age_past_window(ctx)
        refresh!(path, a)
        assert_received {@side_by_side, ^ref, %{count: 1}, %{path: ^path}}
        refresh!(path, b)
        assert_received {@side_by_side, ^ref, %{count: 1}, %{path: ^path}}
      end
    end
  end

  defp sign_in(:local, user) do
    {:ok, raw, _} = Accounts.create_refresh_token(user)
    raw
  end

  defp sign_in(:device, user) do
    raw = Engram.Crypto.OneTimeToken.raw(prefix: "engram_rt_")

    # No factory id: it is random, and the counters order rows by the `uuidv7()`
    # Postgres mints.
    insert(:device_refresh_token,
      id: nil,
      user: user,
      vault: insert(:vault, user: user),
      token_hash: Engram.Crypto.OneTimeToken.hash(raw)
    )

    raw
  end

  defp refresh!(:device, raw) do
    assert {:ok, %{refresh_token: next}} = DeviceFlow.refresh_access_token(raw)
    next
  end

  defp refresh!(:local, raw) do
    assert {:ok, _user, next, _} = Accounts.consume_refresh_token(raw)
    next
  end

  defp age_past_window(%{path: path, user: user}) do
    schema = %{device: DeviceRefreshToken, local: RefreshToken}[path]
    past = DateTime.add(DateTime.utc_now(:second), -(RefreshLeeway.seconds() + 1), :second)

    from(t in schema, where: t.user_id == ^user.id and not is_nil(t.revoked_at))
    |> Repo.update_all([set: [revoked_at: past]], skip_tenant_check: true)
  end
end
