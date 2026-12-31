defmodule Engram.SecurityEvents do
  @moduledoc """
  What got access to an account, and what lost it (#855): the list a user can
  read to spot something they do not recognize.

  Each place that grants or ends access calls one function here, which writes
  the event and, for new access, queues the email about it. Both run after the
  access change has committed (`Repo.after_commit/1`), and each on its own: a
  failure is logged and never undoes, blocks or fails the change, nor the other
  of the two. So an event can be missing (a node that dies in between), but
  none describes a change that did not happen.

  An event holds a kind, the time and the name of the app, device or key. The
  name is the user's own text, stored like the columns it comes from and never
  logged. No token, key, code, id or IP address is stored.

  Not here: sign-ins (Clerk keeps those), accepted terms (`user_agreements`),
  and edits to what a connection may reach.

  Kept 90 days: `prune/0`, run hourly by `Engram.Workers.AnalyticsEventsPrune`.
  """
  import Ecto.Query

  alias Engram.Accounts.ApiKey
  alias Engram.Connections.LogoAllowlist
  alias Engram.Jobs
  alias Engram.Maintenance.Prune
  alias Engram.OAuth.Client
  alias Engram.Pager
  alias Engram.Repo
  alias Engram.SecurityEvents.Event
  alias Engram.Text
  alias Engram.Workers.ConnectionCreated
  alias Engram.Workers.NewAccessEmail

  require Pager

  @retention_days 90
  @prune_batch 5_000
  @page_default 20
  @max_name 200

  @kinds ~w(app_connected device_linked api_key_created api_key_revoked connection_revoked)

  @doc "Every kind this release writes."
  def kinds, do: @kinds

  @doc "Rows per page when the caller asks for none."
  def page_default, do: @page_default

  # ── What happened ──────────────────────────────────────────────────

  @doc """
  An app was connected: `connection_id` is its token family, `label` the name
  the user gave it, if any, and `redirect_uri` the grant's own.
  """
  @spec app_connected(
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          Ecto.UUID.t(),
          String.t() | nil,
          String.t() | nil
        ) :: :ok
  def app_connected(user_id, client_id, connection_id, label, redirect_uri) do
    announce(
      user_id,
      "app_connected",
      fn -> [%{name: app_name(label, clients([client_id])[client_id], redirect_uri)}] end,
      fn ->
        Jobs.never_fail("oauth_connection_announce_failed", fn ->
          announcer().enqueue(user_id, client_id, connection_id)
        end)
      end
    )
  end

  @doc "A device was linked; `label` is the name it was given, if any."
  @spec device_linked(Ecto.UUID.t(), Ecto.UUID.t(), String.t() | nil) :: :ok
  def device_linked(user_id, family_id, label) do
    announce(
      user_id,
      "device_linked",
      fn -> [%{name: LogoAllowlist.device_name(label)}] end,
      fn ->
        NewAccessEmail.announce(user_id, :device, family_id)
      end
    )
  end

  @spec api_key_created(Ecto.UUID.t(), ApiKey.t()) :: :ok
  def api_key_created(user_id, %ApiKey{} = key) do
    announce(user_id, "api_key_created", fn -> [%{name: key.name}] end, fn ->
      NewAccessEmail.announce(user_id, :api_key, key.id)
    end)
  end

  @doc "API keys were deleted, given by name."
  @spec api_keys_revoked(Ecto.UUID.t(), [String.t() | nil]) :: :ok
  def api_keys_revoked(_user_id, []), do: :ok

  def api_keys_revoked(user_id, names),
    do: announce(user_id, "api_key_revoked", fn -> Enum.map(names, &%{name: &1}) end)

  @doc "App connections ended, one `{family_id, user_id, client_id, label, redirect_uri}` each."
  @spec apps_revoked([
          {Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t(), String.t() | nil, String.t() | nil}
        ]) :: :ok
  def apps_revoked(connections) do
    each_user(connections, fn ended ->
      clients = clients(for {_, _, client_id, _, _} <- ended, uniq: true, do: client_id)

      for {_, _, client_id, label, redirect_uri} <- ended,
          do: %{name: app_name(label, clients[client_id], redirect_uri), type: "app"}
    end)
  end

  @doc "Device links ended, one `{family_id, user_id, label}` each."
  @spec devices_revoked([{Ecto.UUID.t(), Ecto.UUID.t(), String.t() | nil}]) :: :ok
  def devices_revoked(families) do
    each_user(families, fn ended ->
      for {_, _, label} <- ended, do: %{name: LogoAllowlist.device_name(label), type: "device"}
    end)
  end

  defp each_user(connections, metadata) do
    connections
    |> Enum.group_by(&elem(&1, 1))
    |> Enum.each(fn {user_id, ended} ->
      announce(user_id, "connection_revoked", fn -> metadata.(ended) end)
    end)
  end

  # The one path: every event is written here. `metadata` is called after the
  # commit too, so what it looks up cannot fail the change either.
  defp announce(user_id, kind, metadata, email \\ fn -> :ok end) when kind in @kinds do
    Repo.after_commit(fn ->
      _ = email.()
      Jobs.never_fail("security_event_write_failed", fn -> write(user_id, kind, metadata.()) end)
    end)
  end

  defp write(user_id, kind, metadata) do
    rows =
      for m <- metadata,
          do: %{
            user_id: user_id,
            kind: kind,
            metadata: Map.update!(m, :name, &Text.truncate(&1, @max_name))
          }

    Repo.with_tenant!(user_id, fn -> Repo.insert_all(Event, rows) end)
  end

  # The name the connections list shows for it. A client that is gone leaves the label.
  defp app_name(label, nil, _redirect_uri), do: label

  defp app_name(label, client, redirect_uri) do
    identity =
      LogoAllowlist.resolve(
        client.software_id,
        redirect_uri,
        client.client_name,
        client.cimd_url
      )

    LogoAllowlist.app_name(label, identity, client.client_name)
  end

  defp clients(client_ids) do
    from(c in Client,
      where: c.client_id in ^client_ids,
      select: {c.client_id, map(c, [:software_id, :client_name, :cimd_url])}
    )
    |> Repo.all()
    |> Map.new()
  end

  # Test seam: a raising announcer proves the exchange survives one.
  defp announcer, do: Application.get_env(:engram, :connection_announcer, ConnectionCreated)

  # ── Reading ────────────────────────────────────────────────────────

  @type item :: %{
          id: Ecto.UUID.t(),
          kind: String.t(),
          name: String.t() | nil,
          connection: String.t() | nil,
          inserted_at: DateTime.t()
        }

  @doc "One page of the user's events, newest first (`opts`: `Pager.opts/2`)."
  @spec list(map(), keyword()) ::
          {:ok, %{events: [item()], next_cursor: String.t() | nil}} | {:error, :invalid_cursor}
  def list(user, opts \\ []) do
    limit = Pager.limit(opts[:limit], @page_default)
    # An account-wide list: no vault.
    scope = {:security_events, user.id, nil}

    with {:ok, after_key} <- Pager.decode(scope, opts[:cursor]) do
      rows =
        Repo.with_tenant!(user.id, fn ->
          from(e in Event,
            where: e.user_id == ^user.id,
            order_by: [desc: e.inserted_at, desc: e.id],
            limit: ^(limit + 1)
          )
          |> before(after_key)
          |> Repo.all()
        end)

      {page, next} =
        Pager.paginate(
          rows,
          limit,
          scope,
          &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id}
        )

      {:ok, %{events: Enum.map(page, &item/1), next_cursor: next}}
    end
  end

  defp before(query, nil), do: query

  defp before(query, {unix, id}) do
    at = DateTime.from_unix!(unix, :microsecond)

    where(
      query,
      [e],
      Pager.row_gt(type(^at, :utc_datetime_usec), type(^id, Ecto.UUID), e.inserted_at, e.id)
    )
  end

  defp item(%Event{} = e) do
    %{
      id: e.id,
      kind: e.kind,
      name: e.metadata["name"],
      connection: e.metadata["type"],
      inserted_at: e.inserted_at
    }
  end

  # ── Retention ──────────────────────────────────────────────────────

  @doc """
  Deletes events past #{@retention_days} days, for every user, in the shared
  bounded batches. Returns how many. Spans tenants, so it runs on
  `Repo.maintenance/0`; where that pool is missing and RLS is enforced it could
  see no row, and does nothing.
  """
  @spec prune() :: non_neg_integer()
  def prune do
    if Repo.tenancy_unsafe?() do
      0
    else
      cutoff = DateTime.add(DateTime.utc_now(), -@retention_days, :day)
      Repo.cross_tenant(fn -> Prune.batched(fn _ -> delete_batch(cutoff) end, @prune_batch) end)
    end
  end

  # The LIMIT is a literal and the ids an InitPlan: see `Prune` and
  # `AnalyticsEventsPrune`.
  defp delete_batch(cutoff) do
    ids =
      from(e in Event,
        where: e.inserted_at < ^cutoff,
        order_by: e.inserted_at,
        select: e.id,
        limit: @prune_batch
      )

    {n, _} =
      Repo.maintenance().delete_all(
        from(e in Event, where: fragment("? = ANY(ARRAY(?))", e.id, subquery(ids)))
      )

    n
  end
end
