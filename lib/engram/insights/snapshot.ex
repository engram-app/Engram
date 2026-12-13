defmodule Engram.Insights.Snapshot do
  @moduledoc """
  Daily account and vault snapshots for the operator insights
  (`user_daily_metrics`, `vault_daily_metrics`), run by
  `Engram.Workers.DailySnapshot`. Lives outside `lib/engram/workers/` because
  it names a `tags` column, which the plaintext-args lint bans in worker
  source; none of this is ever an Oban arg.

  `run/1` writes YESTERDAY by default: each live,
  non-opted-out user's state as of the run (the facts
  `Engram.Analytics.PersonProperties` builds) plus their activity that day
  from `analytics_events`, and each live vault's size.

  Idempotent: every row is an upsert keyed on (user or vault, date), so a
  rerun rewrites the same rows. Self-healing for activity: each run also
  rebuilds the event rollups of the 7 days before yesterday, so a missed
  run loses no activity. Account state cannot be recovered after the fact,
  so a healed day keeps `captured_at` NULL (and its state columns empty)
  unless an earlier run captured it. Never rerun a day older than 90 days
  (`AnalyticsEventsPrune.raw_retention_days/0`): its raw `mcp_tool_called`
  is gone, so `mcp_tool_calls` would be rewritten from rollup remainders.

  Cross-tenant by design: reads every tenant through `Repo.maintenance()`.
  Set-based: a fixed number of queries whatever the user count. Never stores
  note content, titles, paths or vault names.
  """
  import Ecto.Query

  alias Engram.Accounts.User
  alias Engram.Analytics.Event
  alias Engram.Analytics.PersonProperties
  alias Engram.Attachments.Attachment
  alias Engram.Billing
  alias Engram.Billing.UserLimitOverride
  alias Engram.DataMigrations.NoteSizes
  alias Engram.Folders.Folder
  alias Engram.Insights.UserDailyMetric
  alias Engram.Insights.VaultDailyMetric
  alias Engram.Links.NoteLink
  alias Engram.Notes.Note
  alias Engram.Repo
  alias Engram.Repo.Utc
  alias Engram.Vaults.Vault

  @heal_days 7
  # Postgres caps a statement at 65,535 parameters; ~25 columns a row.
  @chunk 1_000
  @rollup_fields [:searches, :mcp_tool_calls, :web_edited, :updated_at]
  # Vaults per snapshot query; each chunk is its own statement and commit.
  @vault_chunk 500
  @chunk_timeout :timer.minutes(2)

  @doc """
  Write one day's snapshots (default yesterday). Returns the day and the rows
  written.

  Vaults go in chunks of `:chunk` vault ids, each chunk its own query and
  upsert, so no single statement scans every note. `:since` makes a retry
  resume: a vault whose row for the day was written at or after `:since` (by
  an earlier attempt of the same job) is skipped. A new run (no `:since`)
  rewrites every vault.
  """
  @spec run(keyword()) :: %{
          date: Date.t(),
          users: non_neg_integer(),
          healed: non_neg_integer(),
          vaults: non_neg_integer()
        }
  def run(opts \\ []) do
    day = Keyword.get_lazy(opts, :day, fn -> Date.add(Date.utc_today(), -1) end)
    today = Date.add(day, 1)
    now = DateTime.utc_now()
    repo = Repo.maintenance()

    {users, healed} =
      Repo.cross_tenant(fn ->
        facts = PersonProperties.by_user()
        live = MapSet.new(facts, &elem(&1, 0))
        rollups = rollups(repo, Date.add(day, -@heal_days), today, live)

        users = state_rows(repo, facts, day, now, rollups)
        upsert(repo, UserDailyMetric, users, {:replace_all_except, [:inserted_at]})

        healed =
          for {{user_id, date}, r} <- rollups, date != day do
            Map.merge(r, %{user_id: user_id, date: date, inserted_at: now, updated_at: now})
          end

        upsert(repo, UserDailyMetric, healed, {:replace, @rollup_fields})
        {length(users), length(healed)}
      end)

    vaults = snapshot_vaults(repo, day, now, opts)
    %{date: day, users: users, healed: healed, vaults: vaults}
  end

  # Each chunk commits on its own, so a timeout keeps every chunk before it.
  defp snapshot_vaults(repo, day, now, opts) do
    chunk = Keyword.get(opts, :chunk, @vault_chunk)

    Repo.cross_tenant(fn -> vault_ids(repo, day, opts[:since]) end)
    |> Enum.chunk_every(chunk)
    |> Enum.reduce(0, fn ids, n ->
      rows = Repo.cross_tenant(fn -> vault_rows(repo, ids, day, now) end)
      upsert(repo, VaultDailyMetric, rows, {:replace_all_except, [:inserted_at]})
      n + length(rows)
    end)
  end

  # Live vaults of live, non-opted-out users, minus those this job already
  # wrote for the day.
  defp vault_ids(repo, day, since) do
    query =
      from(v in Vault,
        as: :vault,
        join: u in User,
        on: u.id == v.user_id,
        # The users `PersonProperties.by_user/0` snapshots.
        where: is_nil(v.deleted_at) and is_nil(u.deleted_at),
        where: is_nil(u.analytics_opt_out_at) and not is_nil(u.email),
        order_by: v.id,
        select: v.id
      )

    query =
      if since do
        from(v in query,
          where:
            not exists(
              from(m in VaultDailyMetric,
                where:
                  m.vault_id == parent_as(:vault).id and m.date == ^day and
                    m.updated_at >= ^since,
                select: 1
              )
            )
        )
      else
        query
      end

    repo.all(query, timeout: @chunk_timeout)
  end

  defp upsert(repo, schema, rows, on_conflict) do
    target = if schema == UserDailyMetric, do: [:user_id, :date], else: [:vault_id, :date]

    rows
    |> Enum.chunk_every(@chunk)
    |> Enum.each(&repo.insert_all(schema, &1, on_conflict: on_conflict, conflict_target: target))
  end

  defp state_rows(repo, facts, day, now, rollups) do
    ids = Enum.map(facts, &elem(&1, 0))
    created = keys_created(repo, ids)
    overrides = embed_cap_overrides(repo, ids, now)
    buckets = embed_buckets(repo, ids)

    for {user_id, t} <- facts do
      rollup = Map.get(rollups, {user_id, day}, empty_rollup())

      Map.merge(rollup, %{
        user_id: user_id,
        date: day,
        captured_at: now,
        plan: t.plan,
        subscription_status: t.subscription_status,
        vault_count: t.vault_count,
        notes: t.total_notes,
        note_bytes: t.total_note_bytes,
        attachments: t.total_attachments,
        attachment_bytes: t.total_attachment_bytes,
        obsidian_devices: t.obsidian_devices,
        obsidian_last_seen_at: usec(t.obsidian_last_seen_at),
        mcp_clients: t.mcp_clients,
        mcp_client_count: t.mcp_client_count,
        api_keys_live: t.api_keys_count,
        api_keys_created: Map.get(created, user_id, 0),
        embed_tokens_used: t.embed_tokens_used,
        embed_budget_pct:
          budget_pct(t, Map.fetch(overrides, user_id), Map.get(buckets, user_id), now),
        last_active_at: usec(t.last_active_at),
        inserted_at: now,
        updated_at: now
      })
    end
  end

  defp empty_rollup, do: %{searches: 0, mcp_tool_calls: %{}, web_edited: false}

  # `usage_meters.last_active_at` reads as NaiveDateTime from a `timestamp`
  # column and DateTime from a `timestamptz` one.
  defp usec(nil), do: nil
  defp usec(dt), do: dt |> Utc.to_utc() |> DateTime.add(0, :microsecond)

  # Share of the refilling embed bucket currently spent (0 = full, 100 =
  # empty). A per-user override wins (-1 / nil: no bucket); else the tier's.
  defp budget_pct(t, override, bucket, now) do
    cap =
      case override do
        {:ok, v} when is_integer(v) and v >= 0 -> v
        {:ok, _no_ceiling} -> nil
        :error -> Billing.tier_cap(String.to_existing_atom(t.plan), :embed_token_bucket)
      end

    if is_integer(cap) and cap > 0 do
      {tokens, at} = bucket || {nil, nil}
      left = Engram.UsageMeters.bucket_level(tokens, at, cap, now)
      Float.round((cap - left) * 100 / cap, 2)
    end
  end

  defp embed_buckets(repo, ids) do
    from(m in Engram.UsageMeters.Meter,
      where: m.user_id in ^ids and not is_nil(m.embed_bucket_tokens),
      select: {m.user_id, {m.embed_bucket_tokens, m.embed_bucket_at}}
    )
    |> repo.all()
    |> Map.new()
  end

  defp keys_created(repo, ids) do
    from(e in Event,
      where: e.event == "api_key_created" and e.user_id in ^ids,
      group_by: e.user_id,
      select: {e.user_id, count()}
    )
    |> repo.all()
    |> Map.new()
  end

  defp embed_cap_overrides(repo, ids, now) do
    from(o in UserLimitOverride,
      where: o.key in ["embed_token_bucket", "lifetime_embed_token_cap"] and o.user_id in ^ids,
      # New key last, so `Map.new/1` keeps it over a legacy row
      # (`LimitKeys.legacy_key/1`).
      order_by: [asc: o.key == "embed_token_bucket"],
      where: is_nil(o.expires_at) or o.expires_at > ^now,
      select: {o.user_id, fragment("?->'v'", o.value)}
    )
    |> repo.all()
    |> Map.new()
  end

  # `%{{user_id, date} => rollup}` for every day in [from, to) with activity.
  defp rollups(repo, from, to, live) do
    {from_at, to_at} = {midnight(from), midnight(to)}

    base =
      from(e in Event,
        where: e.inserted_at >= ^from_at and e.inserted_at < ^to_at and not is_nil(e.user_id)
      )

    days =
      from(e in base,
        group_by: [e.user_id, fragment("(? AT TIME ZONE 'UTC')::date", e.inserted_at)],
        select: {
          {e.user_id, fragment("(? AT TIME ZONE 'UTC')::date", e.inserted_at)},
          %{
            searches: filter(count(), e.event == "search_performed"),
            web_edited:
              fragment(
                "coalesce(bool_or(? = 'surface_active' AND ?->>'surface' = 'web' AND ?->>'client_type' = 'web'), false)",
                e.event,
                e.props,
                e.props
              )
          }
        }
      )
      |> repo.all()

    # A throttled mcp_tool_called carries every call since the last one; a
    # rollup carries the calls no later event picked up (Analytics.Folds).
    tools =
      from(e in base,
        where: e.event in ["mcp_tool_called", "mcp_tool_called_rollup"],
        group_by: [
          e.user_id,
          fragment("(? AT TIME ZONE 'UTC')::date", e.inserted_at),
          fragment("?->>'tool'", e.props)
        ],
        select: {
          {e.user_id, fragment("(? AT TIME ZONE 'UTC')::date", e.inserted_at)},
          fragment("?->>'tool'", e.props),
          type(sum(fragment("coalesce((?->>'calls')::bigint, 1)", e.props)), :integer)
        }
      )
      |> repo.all()
      |> Enum.group_by(&elem(&1, 0), &{elem(&1, 1), elem(&1, 2)})

    for {key, r} <- days, MapSet.member?(live, elem(key, 0)), into: %{} do
      {key, Map.put(r, :mcp_tool_calls, Map.new(Map.get(tools, key, [])))}
    end
  end

  defp midnight(date), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

  # A vault whose change_seq has not moved since the day before holds the
  # same notes, folders, tags and attachments: every write to one of those
  # rows takes a seq (Vaults.next_seq!/1). Its row is copied instead of
  # reading every note again, which is most vaults on most days. Two things
  # move without a seq and are handled here: links are written after their
  # note's commit (ExtractNoteLinks), so they are always recounted, and a
  # re-encode (DEK rotation, envelope format) changes stored bytes, so a
  # vault is read again once its last real read is a week old.
  @rescan_days 7
  @copied_fields [:vault_id, :user_id, :vault_created_at, :change_seq, :scanned_on] ++
                   [:notes, :note_bytes, :attachments, :attachment_bytes, :folders, :tags]

  defp vault_rows(repo, ids, day, now) do
    # Read BEFORE the sizes, so a write landing mid-scan leaves a seq older
    # than the sizes: the next day reads the vault again.
    seqs = Map.new(repo.all(from(v in Vault, where: v.id in ^ids, select: {v.id, v.change_seq})))
    # With kept sizes (seeded on create, refreshed by the hourly
    # CrdtBloatSweep) the weekly byte rescan is not needed.
    since =
      if NoteSizes.done?(),
        do: ~D[1970-01-01],
        else: Date.add(day, -@rescan_days)

    copies =
      from(m in VaultDailyMetric,
        where: m.vault_id in ^ids and m.date == ^Date.add(day, -1) and m.scanned_on > ^since
      )
      |> repo.all()
      |> Enum.filter(&(&1.change_seq == Map.get(seqs, &1.vault_id)))

    copied = Enum.map(copies, & &1.vault_id)
    links = link_counts(repo, copied)

    copied_rows =
      for m <- copies do
        m
        |> Map.take(@copied_fields)
        |> Map.put(:links, Map.get(links, m.vault_id, 0))
      end
      |> refresh_sizes(repo, copied)

    scanned_rows =
      case ids -- copied do
        [] -> []
        scan -> scan_vaults(repo, scan, seqs, day)
      end

    Enum.map(
      copied_rows ++ scanned_rows,
      &Map.merge(&1, %{date: day, inserted_at: now, updated_at: now})
    )
  end

  defp notes_in(ids) do
    from(x in NoteSizes.live_totals_by_vault(), where: x.vault_id in ^ids)
  end

  # Once `NoteSizes` is done the stored sizes are kept (seeded on create,
  # refreshed by the hourly CrdtBloatSweep), so a copied vault takes its
  # note count and bytes fresh from the narrow state rows (a re-encode moves
  # bytes without a seq) and is never rescanned for them.
  defp refresh_sizes(rows, _repo, []), do: rows

  defp refresh_sizes(rows, repo, ids) do
    if NoteSizes.done?() do
      totals =
        ids |> notes_in() |> repo.all(timeout: @chunk_timeout) |> Map.new(&{&1.vault_id, &1})

      Enum.map(rows, fn r ->
        t = Map.get(totals, r.vault_id, %{n: 0, bytes: 0})
        %{r | notes: t.n, note_bytes: t.bytes || 0}
      end)
    else
      rows
    end
  end

  # Every count here is `count()` (`count(*)`), never `count(x.id)`: the id
  # is a NOT NULL primary key, so the result is the same, and only the bare
  # form lets the per-vault index answer it as an Index Only Scan
  # (note_links, prod EXPLAIN 2026-12-12: cost 1,760 with the id, 408
  # without; the links count alone ran 4.5 s).
  defp link_counts(_repo, []), do: %{}

  defp link_counts(repo, ids) do
    from(l in NoteLink,
      where: l.vault_id in ^ids,
      group_by: l.vault_id,
      select: {l.vault_id, count()}
    )
    |> repo.all(timeout: @chunk_timeout)
    |> Map.new()
  end

  defp scan_vaults(repo, ids, seqs, day) do
    notes = notes_in(ids)

    # Folders (derived and empty-folder markers alike) and tags (notes only)
    # in ONE pass over the live rows: `notes` is the widest heap here, and one
    # subquery for each read it twice per chunk. The lateral unnest keeps an
    # untagged row (tag NULL), so its folder still counts.
    #
    # A note's folder is its folder ROW (R9: notes stop carrying
    # `folder_hmac`): the distinct `folder_ref_id`s of live notes, plus one
    # for the root when a live note has no reference or names the root row
    # (S6 step 1; a drift note, rare and healed by the drain, counts there
    # too). An empty folder counts by its explicit row (`empty_explicit`
    # below): a marker keeps one (`Rows.ensure_markers/3`), so markers are
    # not counted themselves and never twice. No `folders` read per note (S6
    # step 3: there is no path hash to dedupe a marker by).
    folders_tags =
      from(n in Note,
        where: n.kind == "note" or n.kind == "folder",
        left_lateral_join: t in fragment("SELECT unnest(?) AS tag", n.tags_hmac),
        on: true,
        where: n.vault_id in ^ids and is_nil(n.deleted_at),
        group_by: n.vault_id,
        select: %{
          vault_id: n.vault_id,
          folders:
            fragment(
              "count(DISTINCT NULLIF(?, ?)) FILTER (WHERE ? = 'note') + (bool_or(? = 'note' AND NULLIF(?, ?) IS NULL))::int",
              n.folder_ref_id,
              n.vault_id,
              n.kind,
              n.kind,
              n.folder_ref_id,
              n.vault_id
            ),
          tags: filter(count(t.tag, :distinct), n.kind == "note")
        }
      )

    # Explicit folder rows no live note is in. Per row, one probe of
    # `notes_folder_ref_live_id`; O(the chunk's folders).
    holder =
      from(h in Note,
        where:
          h.vault_id == parent_as(:f).vault_id and h.folder_ref_id == parent_as(:f).id and
            h.kind == "note" and is_nil(h.deleted_at),
        select: 1
      )

    # Its own statement, so the vault scan stays one pass over `notes`.
    empty_explicit =
      from(f in Folder,
        as: :f,
        where: f.vault_id in ^ids and is_nil(f.deleted_at) and f.explicit,
        where: not exists(holder),
        group_by: f.vault_id,
        select: {f.vault_id, count()}
      )
      |> repo.all(timeout: @chunk_timeout)
      |> Map.new()

    links =
      from(l in NoteLink,
        where: l.vault_id in ^ids,
        group_by: l.vault_id,
        select: %{vault_id: l.vault_id, n: count()}
      )

    attachments =
      from(a in Attachment,
        where: a.vault_id in ^ids and is_nil(a.deleted_at),
        group_by: a.vault_id,
        select: %{vault_id: a.vault_id, n: count(), bytes: sum(a.size_bytes)}
      )

    from(v in Vault,
      left_join: nv in subquery(notes),
      on: nv.vault_id == v.id,
      left_join: ft in subquery(folders_tags),
      on: ft.vault_id == v.id,
      left_join: lv in subquery(links),
      on: lv.vault_id == v.id,
      left_join: av in subquery(attachments),
      on: av.vault_id == v.id,
      where: v.id in ^ids,
      select: %{
        vault_id: v.id,
        user_id: v.user_id,
        vault_created_at: v.created_at,
        notes: type(coalesce(nv.n, 0), :integer),
        note_bytes: type(coalesce(nv.bytes, 0), :integer),
        attachments: type(coalesce(av.n, 0), :integer),
        attachment_bytes: type(coalesce(av.bytes, 0), :integer),
        folders: type(coalesce(ft.folders, 0), :integer),
        links: type(coalesce(lv.n, 0), :integer),
        tags: type(coalesce(ft.tags, 0), :integer)
      }
    )
    |> repo.all(timeout: @chunk_timeout)
    |> Enum.map(
      &Map.merge(&1, %{
        folders: &1.folders + Map.get(empty_explicit, &1.vault_id, 0),
        vault_created_at: usec(&1.vault_created_at),
        change_seq: Map.fetch!(seqs, &1.vault_id),
        scanned_on: day
      })
    )
  end
end
