defmodule Engram.Attachments.RemoteImport do
  @moduledoc """
  The ChatGPT file import (layer 3 of spec
  `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md`, sections 7
  and 8): ChatGPT hands the `import_chat_files` tool a `download_url` per
  file (`_meta["openai/fileParams"]`), and the server pulls each file
  itself into the vault.

  Request side (`start/5`, `status/3`): cheap checks only (flag, count,
  each URL's shape and host, the folder), then an `import` upload link
  (`UploadLinks.import_link/5`, the authorization envelope: vault, folder,
  file and byte limits, sources sealed under the user's DEK) and one
  `Engram.Workers.ImportRemoteAttachments` job whose args are the link id
  and the user id only. No URL ever goes into job args, logs or telemetry.

  A file whose URL the rules refuse (not a ChatGPT file host) is refused on
  its own, `link_refused`: its URL is dropped at once (never stored, never
  fetched) and the other files import. With no file left there is no row and
  no job.

  A repeat call is how ChatGPT polls, so what it does depends on each file's
  result (`plan/5`):

    * still open: it takes the fresh URL;
    * saved: nothing, while the attachment is still live in the vault. Once
      it was deleted (trash included) the file is imported again;
    * ended by the source or the transport (`@retryable`): pulled again;
    * refused for a reason that can change (`@changeable`, e.g. `exists` or
      full storage): pulled again only once a finished reply told the client
      about it (`mark_reported/3`), so a poll never restarts it, and at most
      #{5} times per import;
    * any other refusal: final for the import's life.

  Job side (`run/2`), one file at a time, re-reading the link's results
  before each:

    1. The pull (`Engram.Attachments.RemoteFetch`): guard, host rule (with
       the blob account's owner, asked here and never in the request),
       pinned connection, redirects re-checked, absolute deadline, streamed
       size cap on actual bytes, identity encoding only.
    2. The first bytes are sniffed (`Engram.Attachments.Sniff`) before
       anything is stored: executables are refused whatever the name, and
       the shared plan gate (`Attachments.plan_gate/2`) sees the sniffed
       type, never the claimed `mime_type`.
    3. Up to `BodyLimits.max_bytes` (the staged spec's own small-file rule):
       buffered, then `Attachments.upsert_attachment/3` with `no_replace`
       (the server route; server-sealed v2, every gate). Larger: a staged
       session (`Direct.start/4` with `seal: :server` and the link), parts
       uploaded by the server with their SHA-256 pin, then
       `Direct.complete_staged/3`, which reads ListParts and enqueues
       `Engram.Workers.SealAttachment`. The per-part sums come from S3's
       ListParts and only `Engram.Attachments.Seal` opens them; this
       module has no seal code of its own.

  A staged start refused for the open-session cap, the v3 hourly budget or
  a busy lane is not terminal: the file waits and the job snoozes
  #{30} s, bounded by the source URL's expiry and `purge_after - 1 h`.
  A file starts only while `now + its deadline < purge_after - 60 s`, so
  the row always outlives its job.

  Off as a whole (`enabled?/0`) without the `mcp_file_params` flag (which
  requires `mcp_upload_links`) or without a staging bucket; files over the
  single request additionally need `mcp_staged_uploads`.
  """

  alias Engram.Accounts
  alias Engram.Accounts.User
  alias Engram.Attachments
  alias Engram.Attachments.Direct
  alias Engram.Attachments.RemoteFetch
  alias Engram.Attachments.Sniff
  alias Engram.Attachments.Upload
  alias Engram.Attachments.UploadLink
  alias Engram.Attachments.UploadLinks
  alias Engram.Attachments.Uploads
  alias Engram.Crypto
  alias Engram.Logger.Metadata
  alias Engram.Notes.PathSanitizer
  alias Engram.Repo
  alias Engram.Storage
  alias Engram.Storage.MimeWhitelist
  alias Engram.Workers.ImportRemoteAttachments

  require Logger

  @max_files 20
  # Most field names `shape/1` records.
  @max_shape_names 40
  @max_file_id_bytes 256
  @max_name_bytes 255
  @snooze_s 30
  # A file starts only if its deadline ends this long before `purge_after`.
  @purge_margin_s 60
  # A waiting file stops waiting this long before `purge_after`.
  @wait_margin_s 3600

  # Not terminal: the job still owns these files.
  @open UploadLinks.open_statuses()
  # Terminal, but a re-run with fresh URLs pulls the file again. `gone` is a
  # committed file no longer in the vault (`settle/3`; never stored).
  @retryable ~w(source_expired source_error transport_error timeout disabled link_unavailable
                link_refused owner_unchecked gone)
  # Refusals whose cause can go away: retried on a new call, not on a poll,
  # at most `@max_retries` times.
  @changeable ~w(exists encoding_refused redirect_refused ssrf_refused owner_refused
                 storage_cap_reached folders_cap_reached)
  @max_retries 5
  # Done, or handed to the seal lane.
  @success ~w(committed sealing)

  @doc "Most files one call imports."
  def max_files, do: @max_files

  @doc """
  Whether the import is on: the `mcp_file_params` flag with upload links on
  (`UploadLinks.enabled?(:file_params)`) and a configured staging bucket.
  One predicate for the listing, the handler and the job.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: UploadLinks.enabled?(:file_params) and Storage.staging_bucket() != nil

  # ── The argument's shape ──────────────────────────────────────────

  @doc """
  The shape of a `files` argument, with no value in it: per item its field
  names and JSON types, a `download_url` replaced by its scheme and host
  (`RemoteFetch.host_label/1`) plus its query parameter NAMES and a length
  bucket. ChatGPT fills the argument itself, so this is our only evidence of
  what it sent when a call is refused.
  """
  @spec shape(term()) :: %{items: non_neg_integer(), fields: [String.t()], hosts: [String.t()]}
  def shape(files) when is_list(files) do
    items = Enum.take(files, @max_files)

    %{
      items: length(files),
      fields:
        items
        |> Enum.flat_map(&field_shapes/1)
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.take(@max_shape_names),
      hosts:
        items
        |> Enum.flat_map(fn
          %{"download_url" => url} when is_binary(url) -> [RemoteFetch.host_label(url)]
          _ -> []
        end)
        |> Enum.uniq()
        |> Enum.sort()
    }
  end

  def shape(files),
    do: %{items: 0, fields: ["files:#{json_type(files)}"], hosts: []}

  defp field_shapes(%{} = item) do
    item
    |> Enum.take(@max_shape_names)
    |> Enum.map(fn
      {"download_url", url} when is_binary(url) ->
        uri = URI.parse(url)

        params =
          (uri.query || "")
          |> String.split("&", parts: 13)
          |> Enum.take(12)
          |> Enum.map_join(",", &param_name/1)

        scheme = if uri.scheme in ~w(http https), do: uri.scheme, else: "<other>"

        "download_url:#{scheme}://#{RemoteFetch.host_label(url)} params=[#{params}] len=#{bucket(byte_size(url))}"

      {key, value} ->
        "#{safe_name(key)}:#{json_type(value)}"
    end)
  end

  defp field_shapes(other), do: ["item:#{json_type(other)}"]

  defp json_type(v) when is_binary(v), do: "string"
  defp json_type(v) when is_integer(v) or is_float(v), do: "number"
  defp json_type(v) when is_boolean(v), do: "boolean"
  defp json_type(nil), do: "null"
  defp json_type(v) when is_list(v), do: "array"
  defp json_type(v) when is_map(v), do: "object"
  defp json_type(_v), do: "other"

  defp bucket(n) when n <= 256, do: "<=256"
  defp bucket(n) when n <= 1024, do: "<=1024"
  defp bucket(n) when n <= 2048, do: "<=2048"
  defp bucket(_n), do: ">2048"

  # Names and hosts come from the caller, so only a plain, short one is
  # recorded; anything else (a URL or a token used as a name) is "<other>".
  defp safe_name(name),
    do: if(name =~ ~r/\A[A-Za-z_][A-Za-z0-9_-]{0,31}\z/, do: name, else: "<other>")

  # `?TOKEN` has no `=`: it is a value, not a name.
  defp param_name(""), do: ""

  defp param_name(pair) do
    case String.split(pair, "=", parts: 2) do
      [name, _value] -> safe_name(name)
      _ -> "<other>"
    end
  end

  @doc """
  Records a `files` argument's shape (`shape/1`) to telemetry
  (`[:engram, :mcp, :file_params]`) and one info line: names, types and
  hosts only, never a URL, name or byte.
  """
  @spec record_shape(term()) :: :ok
  def record_shape(files) do
    shape = shape(files)

    :telemetry.execute([:engram, :mcp, :file_params], %{items: shape.items}, %{
      hosts: shape.hosts,
      fields: shape.fields
    })

    Logger.info(
      "mcp_file_params_shape",
      Metadata.with_category(:info, :lifecycle,
        file_params_hosts: Enum.join(shape.hosts, ","),
        file_params_shape: Enum.join(shape.fields, ";")
      )
    )
  end

  # ── Request side ──────────────────────────────────────────────────

  @doc """
  The `files` argument, checked: 1 to #{@max_files} objects, each with a
  `download_url` and a unique non-empty `file_id`; `file_name` (returned as
  `name`) and `mime_type` are kept as optional strings (the name is sanitized
  at import, the type is never trusted). `{:ok, files}` or `{:error,
  {:invalid, field}}`.

  A file whose URL `RemoteFetch.validate/1` refuses (shape and host, no DNS)
  comes back without `download_url`, so nothing past here can store or fetch
  it; for its host it carries `refused_host`, the loggable label.
  """
  @spec cast_files(term()) :: {:ok, [map()]} | {:error, term()}
  def cast_files(files) when is_list(files) and files != [] and length(files) <= @max_files do
    files
    |> Enum.reduce_while({:ok, []}, fn file, {:ok, acc} ->
      case cast_file(file) do
        {:ok, f} -> {:cont, {:ok, [f | acc]}}
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, cast} ->
        cast = Enum.reverse(cast)
        ids = Enum.map(cast, & &1["file_id"])

        if length(Enum.uniq(ids)) == length(ids),
          do: {:ok, cast},
          else: {:error, {:invalid, :file_id}}

      err ->
        err
    end
  end

  def cast_files(_files), do: {:error, {:invalid, :files}}

  defp cast_file(%{"download_url" => url, "file_id" => id} = file)
       when is_binary(url) and is_binary(id) and id != "" and
              byte_size(id) <= @max_file_id_bytes do
    # Postgres cannot store a NUL in the results jsonb.
    with :ok <- if(String.contains?(id, <<0>>), do: {:error, {:invalid, :file_id}}, else: :ok),
         {:ok, name} <- optional_string(file["file_name"], :file_name),
         {:ok, mime} <- optional_string(file["mime_type"], :mime_type) do
      {:ok, Map.merge(link(url), %{"file_id" => id, "name" => name, "mime_type" => mime})}
    end
  end

  defp cast_file(%{"download_url" => url}) when not is_binary(url),
    do: {:error, {:invalid, :download_url}}

  defp cast_file(%{"download_url" => _}), do: {:error, {:invalid, :file_id}}
  defp cast_file(_file), do: {:error, {:invalid, :download_url}}

  defp link(url) do
    case RemoteFetch.validate(url) do
      :ok -> %{"download_url" => url}
      {:error, :host_not_allowed} -> %{"refused_host" => RemoteFetch.host_label(url)}
      {:error, _} -> %{}
    end
  end

  defp optional_string(nil, _field), do: {:ok, nil}
  defp optional_string(v, _field) when is_binary(v) and byte_size(v) <= 1024, do: {:ok, v}
  defp optional_string(_v, field), do: {:error, {:invalid, field}}

  @doc """
  Starts (or, for the same file ids, re-runs) an import of `files` into
  `vault`'s `folder` and enqueues its job. `{:ok, link}` or `{:error,
  reason}` (`:disabled`, `:invalid_path`, `:links_refused` when no file has
  a usable URL and there is no import to report, ...). `opts[:issuer]` ties
  the import to the calling credential.
  """
  @spec start(User.t(), map(), term(), [map()], keyword()) ::
          {:ok, UploadLink.t()} | {:error, term()}
  def start(user, vault, folder, files, opts \\ []) do
    # The DEK first: a KMS call must not run inside the transaction.
    with :ok <- if(enabled?(), do: :ok, else: {:error, :disabled}),
         {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, _dek} <- Crypto.get_dek(user) do
      refused = for %{"refused_host" => host} <- files, do: host
      :ok = RemoteFetch.report_refused_hosts(refused, :host_not_allowed)

      # The row and its job commit together: a row with no job would hold one
      # of the user's import slots until it is purged.
      Repo.with_tenant!(user.id, fn ->
        with {:ok, link, _} <-
               UploadLinks.import_link(user, vault, folder, files,
                 issuer: opts[:issuer],
                 plan: &plan(user, vault, files, &1, &2)
               ) do
          :ok = enqueue(link)
          {:ok, link}
        end
      end)
    end
  end

  # What this call does to each file's result (see the moduledoc), given the
  # locked row's `results` and the ids whose URL the row still `held`:
  # `{results, gone}`, `gone` being how many saved files left the vault.
  defp plan(user, vault, files, results, held) do
    settled = settle(user, vault, results)
    busy? = Enum.any?(settled, fn {_id, r} -> r["status"] in @open end)

    next =
      Map.new(files, fn %{"file_id" => id} = file ->
        {id, rerun(settled[id] || %{"status" => "link_refused"}, file, busy?, id in held)}
      end)

    # A file refused at the seal kept its slot; reopened, it gives it back.
    back? = fn {id, r} ->
      r["status"] == "gone" or
        (r["status"] in @changeable and is_binary(r["upload_id"]) and
           next[id]["status"] == "pending")
    end

    {Map.merge(settled, next), Enum.count(settled, back?)}
  end

  defp rerun(%{"status" => status} = r, file, busy?, held?) do
    url? = is_binary(file["download_url"])

    cond do
      status in @open and url? -> Map.put(r, "status", "pending")
      status in @open and held? -> r
      status not in @open and not again?(r, busy?) -> r
      url? -> reopened(r)
      true -> r |> Map.take(["retries"]) |> Map.put("status", "link_refused")
    end
  end

  # A fresh start for the file, keeping only how often it was retried.
  defp reopened(%{"status" => status} = r) do
    retries = (r["retries"] || 0) + if(status in @changeable, do: 1, else: 0)

    if retries > 0,
      do: %{"status" => "pending", "retries" => retries},
      else: %{"status" => "pending"}
  end

  defp again?(%{"status" => status}, _busy?) when status in @retryable, do: true

  defp again?(%{"status" => status} = r, busy?) when status in @changeable,
    do: not busy? and r["reported"] == true and (r["retries"] || 0) < @max_retries

  defp again?(_r, _busy?), do: false

  @doc """
  Notes that `statuses` (`status/3`) was the finished answer the client got.
  Only then does another call count as a new attempt at the refusals whose
  cause can change; before it, the call is a poll that has yet to hear them.
  """
  @spec mark_reported(User.t(), UploadLink.t(), [map()]) :: :ok
  def mark_reported(user, link, statuses) do
    told = for s <- statuses, unreported?(s), into: MapSet.new(), do: s["file_id"]

    if Enum.all?(statuses, &terminal?(&1["status"])) and MapSet.size(told) > 0 do
      UploadLinks.update_results(user, link, fn results ->
        if Enum.any?(results, fn {_id, r} -> r["status"] in @open end),
          do: results,
          else:
            Map.new(results, fn {id, r} ->
              {id, if(id in told, do: Map.put(r, "reported", true), else: r)}
            end)
      end)
    else
      :ok
    end
  end

  defp unreported?(r), do: r["status"] in @changeable and r["reported"] != true

  @doc """
  Enqueues the link's job when it still has open files (unique on the link,
  so a re-run while it is queued or running adds nothing: that job re-reads
  the results before every file).
  """
  @spec enqueue(UploadLink.t()) :: :ok
  def enqueue(%UploadLink{} = link) do
    if Enum.any?(link.results || %{}, fn {_id, r} -> r["status"] in @open end) do
      {:ok, _job} =
        Oban.insert(
          ImportRemoteAttachments.new(%{"link_id" => link.id, "user_id" => link.user_id})
        )

      :ok
    else
      :ok
    end
  end

  @doc """
  Every file's result, in `files` order: `%{"file_id", "status"}` plus
  `"attachment_id"` or `"upload_id"` when known. A `sealing` file is
  refreshed from its staged session (`committed`, `failed`, ...), and a
  saved file no longer in the vault is `gone`.
  """
  @spec status(User.t(), map(), UploadLink.t()) :: [map()]
  def status(user, vault, %UploadLink{} = link) do
    link = UploadLinks.get_import(user, link.id) || link

    for {file_id, r} <- settle(user, vault, link.results || %{}),
        do: Map.put(r, "file_id", file_id)
  end

  # The results as they stand now: a staged file by its session, and a saved
  # file by its attachment, which must still be live (one query for all).
  defp settle(user, vault, results) do
    results = Map.new(results, fn {id, r} -> {id, refresh_sealing(user, vault, r)} end)

    live =
      Attachments.live_ids(
        user,
        vault,
        for({_id, %{"status" => "committed", "attachment_id" => a}} <- results, do: a)
      )

    Map.new(results, fn
      {id, %{"status" => "committed"} = r} ->
        {id, if(r["attachment_id"] in live, do: r, else: Map.put(r, "status", "gone"))}

      other ->
        other
    end)
  end

  defp refresh_sealing(_user, _vault, %{"status" => "committed", "attachment_id" => _} = r), do: r

  defp refresh_sealing(user, vault, %{"status" => status, "upload_id" => id} = r)
       when status in @success do
    case Uploads.fetch(user, vault, id, true) do
      {:ok, %Upload{} = up} ->
        case Uploads.staged_status(up) do
          %{status: "committed"} ->
            Map.merge(r, %{"status" => "committed", "attachment_id" => up.attachment_id})

          %{status: "failed"} = s ->
            Map.put(r, "status", seal_code(s))

          %{status: "superseded"} ->
            Map.put(r, "status", "superseded")

          _ ->
            r
        end

      # No session: aborted or swept, so nothing says the file was stored.
      _ ->
        Map.put(r, "status", "gone")
    end
  end

  defp refresh_sealing(_user, _vault, r), do: r

  @doc "Whether a result status is final for the import job."
  @spec terminal?(String.t()) :: boolean()
  def terminal?(status), do: status not in @open

  @doc "Whether a result status is a success (stored, or sealing)."
  @spec success?(String.t()) :: boolean()
  def success?(status), do: status in @success

  # ── Job side ──────────────────────────────────────────────────────

  @doc """
  One run of the import job for `args` (`link_id`, `user_id`): `:ok` when
  every file ended (its sources nulled), or `{:snooze, seconds}`.

  `opts` (tests): `fetch` (`RemoteFetch.stream/4` options, e.g. a
  `resolve`), `now` (a `DateTime` function), `run_budget_ms`.
  """
  @spec run(map(), keyword()) :: :ok | {:snooze, 1 | 30}
  def run(%{"link_id" => link_id, "user_id" => user_id}, opts \\ []) do
    ctx = %{
      started: System.monotonic_time(:millisecond),
      done: 0,
      # Files start only while their deadline ends inside this, so the last
      # one still has the store margin before the job's timeout.
      budget: Keyword.get(opts, :run_budget_ms, RemoteFetch.max_deadline_ms()),
      fetch: Keyword.get(opts, :fetch, []),
      now: Keyword.get(opts, :now, fn -> DateTime.utc_now(:second) end)
    }

    with %User{} = user <- Accounts.get_user(user_id),
         user = Engram.Billing.with_subscription(user),
         %UploadLink{} = link <- UploadLinks.get_import(user, link_id) do
      prepare(user, link, ctx)
    else
      # The account or the link is gone (purged, deleted): nothing to do.
      _ -> :ok
    end
  end

  defp prepare(user, link, ctx) do
    with :ok <- check(enabled?(), "disabled"),
         :ok <- check(UploadLinks.issuer_live?(link), "link_unavailable"),
         {:ok, vault} <- vault(user, link),
         {:ok, folder} <- UploadLinks.folder(user, link),
         {:ok, sources} <- UploadLinks.sources(user, link) do
      loop(user, Map.merge(ctx, %{vault: vault, folder: folder, sources: sources}), link)
    else
      {:end, code} -> end_open(user, link, code)
      {:error, _} -> end_open(user, link, "link_unavailable")
    end
  end

  defp check(true, _code), do: :ok
  defp check(false, code), do: {:end, code}

  defp vault(user, link) do
    case Engram.Vaults.get_vault(user, link.vault_id) do
      {:ok, vault} -> {:ok, vault}
      _ -> {:end, "vault_gone"}
    end
  end

  # Re-reads the link before each file: a re-run may have reset files (and
  # sealed fresh URLs) while this job was queued or running.
  defp loop(user, ctx, link) do
    link = UploadLinks.get_import(user, link.id)

    cond do
      link == nil ->
        :ok

      not enabled?() ->
        end_open(user, link, "disabled")

      true ->
        {:ok, sources} = sources_for(user, link, ctx)
        results = link.results || %{}

        case Enum.find(sources, &((results[&1["file_id"]] || %{})["status"] in @open)) do
          nil -> finish(user, ctx, link)
          file -> next(user, ctx, link, file, results[file["file_id"]] || %{})
        end
    end
  end

  defp sources_for(user, link, ctx) do
    case UploadLinks.sources(user, link) do
      {:ok, [_ | _]} = ok -> ok
      _ -> {:ok, ctx.sources}
    end
  end

  # `:open`: a repeat call reopened a file after this run read the results,
  # and its enqueue added nothing (this job is still executing), so this run
  # takes it.
  defp finish(user, ctx, link) do
    with true <- Enum.all?(link.results || %{}, fn {_id, r} -> terminal?(r["status"]) end),
         :open <- UploadLinks.drop_sources(user, link) do
      loop(user, ctx, link)
    else
      _ -> :ok
    end
  end

  defp next(user, ctx, link, file, result) do
    now = ctx.now.()
    cap = file_cap(user, link, result)
    deadline_ms = RemoteFetch.deadline_ms(max(cap, 0))
    ends = DateTime.add(now, div(deadline_ms, 1000) + 1)
    url_expiry = url_expiry(file["download_url"])
    elapsed = System.monotonic_time(:millisecond) - ctx.started

    cond do
      # The row must outlive the fetch: a file whose deadline crosses
      # `purge_after - 60 s` is not started (the sweep would delete the
      # row under it), and neither is anything after it.
      DateTime.compare(ends, DateTime.add(link.purge_after, -@purge_margin_s)) != :lt ->
        end_open(user, link, "source_expired")

      # A signed URL is checked when the request arrives, so its expiry
      # gates only the start; a body already flowing finishes after it.
      url_expiry != nil and DateTime.compare(now, url_expiry) != :lt ->
        record(user, link, file, result, %{"status" => "source_expired"}, ctx)

      # This run would end inside the file: let a fresh run take it (the
      # first file of a run always starts; its deadline is at most
      # `RemoteFetch.max_deadline_ms/0`).
      ctx.done > 0 and elapsed + deadline_ms > ctx.budget ->
        {:snooze, 1}

      cap <= 0 ->
        record(
          user,
          link,
          file,
          result,
          %{"status" => size_code(user, ctx.vault, link, cap)},
          ctx
        )

      true ->
        case import_file(user, ctx, link, file, result, cap) do
          :waiting -> wait(user, ctx, link, file, result, url_expiry)
          outcome -> record(user, link, file, result, outcome, ctx)
        end
    end
  end

  defp record(user, link, file, result, outcome, ctx) do
    :ok =
      UploadLinks.put_result(
        user,
        link,
        file["file_id"],
        Map.merge(drop_attempt(result), outcome)
      )

    loop(user, %{ctx | done: ctx.done + 1}, link)
  end

  # A file the open-session cap, the v3 budget or a busy lane refused waits
  # #{@snooze_s} s, while its URL can still start and the row has an hour
  # left; past that it ends `source_expired` (a re-run recovers it).
  defp wait(user, ctx, link, file, result, url_expiry) do
    retry_at = DateTime.add(ctx.now.(), @snooze_s)
    bound = DateTime.add(link.purge_after, -@wait_margin_s)

    bound =
      if url_expiry && DateTime.compare(url_expiry, bound) == :lt, do: url_expiry, else: bound

    if DateTime.compare(retry_at, bound) == :lt do
      :ok =
        UploadLinks.put_result(
          user,
          link,
          file["file_id"],
          Map.put(drop_attempt(result), "status", "waiting")
        )

      {:snooze, @snooze_s}
    else
      record(user, link, file, result, %{"status" => "source_expired"}, ctx)
    end
  end

  defp drop_attempt(result), do: Map.drop(result, ["reserved_bytes", "attempt_upload_id"])

  defp end_open(user, link, code) do
    for {file_id, r} <- link.results || %{}, r["status"] in @open do
      :ok = UploadLinks.put_result(user, link, file_id, Map.put(drop_attempt(r), "status", code))
    end

    _ = UploadLinks.drop_sources(user, link)
    :ok
  end

  # The most this file may stream: the plan's file cap (or the staged
  # ceiling), and the link's bytes left, counting back what an abandoned
  # attempt of this same file reserved.
  defp file_cap(user, link, result) do
    reserved = result["reserved_bytes"] || 0
    min(Direct.staged_max_bytes(user), link.max_bytes - link.used_bytes + reserved)
  end

  # Which limit a file past `cap` (`file_cap/3`) met: the plan's file size, the
  # storage left, or this import's own allowance. A file still sealing holds
  # storage that no attachment row counts yet.
  defp size_code(user, vault, link, cap) do
    cond do
      cap >= Direct.staged_max_bytes(user) ->
        "too_large"

      storage_full?(user, max(cap, 0) + 1 + sealing_bytes(user, vault, link)) ->
        "storage_cap_reached"

      true ->
        "link_limit"
    end
  end

  defp storage_full?(user, bytes),
    do: match?({:error, _}, Attachments.validate_storage_cap(user, nil, bytes))

  defp sealing_bytes(user, vault, link) do
    link = UploadLinks.get_import(user, link.id) || link

    for {_id, %{"status" => "sealing", "upload_id" => id}} <- link.results || %{},
        {:ok, %Upload{} = up} <- [Uploads.fetch(user, vault, id, true)],
        Uploads.staged_status(up).status == "sealing",
        reduce: 0,
        do: (sum -> sum + up.size_bytes)
  end

  # Common signed-URL expiry parameters, when present: Azure SAS `se`,
  # S3 `X-Amz-Date` + `X-Amz-Expires`, CloudFront `Expires`. Unknown: nil
  # (the purge bound still holds).
  @doc false
  def url_expiry(url) when is_binary(url) do
    q = url |> URI.parse() |> Map.get(:query) |> to_string() |> URI.decode_query()

    cond do
      se = q["se"] ->
        case DateTime.from_iso8601(se) do
          {:ok, dt, _} -> DateTime.truncate(dt, :second)
          _ -> nil
        end

      (date = q["X-Amz-Date"]) && q["X-Amz-Expires"] ->
        amz_expiry(date, q["X-Amz-Expires"])

      exp = q["Expires"] ->
        case Integer.parse(exp) do
          {unix, ""} -> DateTime.from_unix!(unix)
          _ -> nil
        end

      true ->
        nil
    end
  rescue
    _ in [ArgumentError, URI.Error] -> nil
  end

  defp amz_expiry(
         <<y::binary-4, m::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2,
           "Z">>,
         expires
       ) do
    with {secs, ""} <- Integer.parse(expires),
         {:ok, dt, _} <- DateTime.from_iso8601("#{y}-#{m}-#{d}T#{h}:#{mi}:#{s}Z") do
      DateTime.add(dt, secs)
    else
      _ -> nil
    end
  end

  defp amz_expiry(_date, _expires), do: nil

  # ── One file ──────────────────────────────────────────────────────

  # Pulls one file and stores it: an outcome map, or `:waiting`.
  defp import_file(user, ctx, link, file, result, cap) do
    started = System.monotonic_time(:millisecond)
    :ok = settle_attempt(user, ctx.vault, link, result)
    upload_id = Ecto.UUID.generate()

    # Recorded before anything opens, so a run killed mid-file finds and
    # settles this attempt's session on its next run.
    :ok =
      UploadLinks.put_result(
        user,
        link,
        file["file_id"],
        result
        |> drop_attempt()
        |> Map.merge(%{"status" => "pending", "attempt_upload_id" => upload_id})
      )

    state = %{
      user: user,
      vault: ctx.vault,
      link: link,
      folder: ctx.folder,
      file: file,
      upload_id: upload_id,
      mode: nil,
      path: nil,
      mime: nil,
      length: nil,
      head: "",
      admitted?: false,
      buf: [],
      buf_bytes: 0,
      part: 1,
      session: nil
    }

    outcome =
      state
      |> pull(Keyword.merge([cap: cap, by: user.id], ctx.fetch))
      |> store(%{
        user: user,
        vault: ctx.vault,
        link: link,
        id: upload_id,
        file: file,
        result: result,
        cap: cap
      })

    telemetry(outcome, started)
    outcome
  end

  # A staged session needs the size up front. A host that sends no
  # Content-Length for a file over the single request is therefore read twice
  # inside the same deadline: once to the end only to count the bytes (the cap
  # holds on each, none is kept), then again with that count as the length,
  # which the second body must match.
  defp pull(state, opts) do
    url = state.file["download_url"]
    budget = Keyword.get(opts, :deadline_ms, RemoteFetch.deadline_ms(opts[:cap]))
    ends = System.monotonic_time(:millisecond) + budget

    with {:ok, {:measured, bytes}} <- RemoteFetch.stream(url, opts, state, &consume/2) do
      case ends - System.monotonic_time(:millisecond) do
        left when left > 0 ->
          opts = Keyword.merge(opts, cap: bytes, deadline_ms: left)

          case RemoteFetch.stream(url, opts, %{state | length: bytes}, &consume/2) do
            {:error, :too_large} -> {:error, :truncated}
            other -> other
          end

        _ ->
          {:error, :timeout}
      end
    end
  end

  # A previous attempt of this file left a reservation or a session (a run
  # killed mid-file): give the link back its file and bytes, and abort the
  # session unless it already went on to seal or commit.
  defp settle_attempt(user, vault, link, result) do
    if n = result["reserved_bytes"], do: :ok = UploadLinks.release(user, link, n)

    with id when is_binary(id) <- result["attempt_upload_id"],
         {:ok,
          %Upload{completed_at: nil, sealing_at: nil, seal_error: nil, superseded_at: nil} = up} <-
           Uploads.fetch(user, vault, id, true) do
      :ok = Uploads.abort(user, vault, id)
      :ok = UploadLinks.release(user, link, up.size_bytes)
    end

    :ok
  end

  # The stream consumer, run in the fetch's own process.
  defp consume({:headers, meta}, state) do
    small = EngramWeb.BodyLimits.max_bytes()
    staged? = Direct.staged_offered?()

    length = meta.content_length || state.length

    case target_path(state, meta.filename) do
      {:error, code} ->
        {:halt, {:error, code}}

      {:ok, _path} when length != nil and length > small and not staged? ->
        {:halt, {:error, "too_large_for_import"}}

      {:ok, path} when length != nil and length > small ->
        {:cont, %{state | mode: :staged, path: path, length: length}}

      {:ok, path} ->
        {:cont, %{state | mode: :buffer, path: path, length: length}}
    end
  end

  defp consume({:data, data}, %{mode: :buffer} = state) do
    bytes = state.buf_bytes + byte_size(data)

    cond do
      bytes <= EngramWeb.BodyLimits.max_bytes() ->
        state
        |> Map.merge(%{buf: [state.buf, data], buf_bytes: bytes})
        |> admit_when_ready(false)

      # Past the single request with no length declared: count the rest
      # (`pull/2` reads it again).
      Direct.staged_offered?() ->
        {:cont, %{state | mode: :count, buf: [], buf_bytes: 0}}

      true ->
        {:halt, {:error, "too_large_for_import"}}
    end
  end

  defp consume({:data, _data}, %{mode: :count} = state), do: {:cont, state}
  defp consume({:done, bytes}, %{mode: :count}), do: {:halt, {:measured, bytes}}

  defp consume({:data, data}, %{mode: :staged} = state) do
    state = %{state | buf: [state.buf, data], buf_bytes: state.buf_bytes + byte_size(data)}

    with {:cont, state} <- admit_when_ready(state, false) do
      # The session opens only once the sniffed type is known.
      if state.admitted? do
        with {:cont, state} <- open_session(state), do: flush_parts(state, false)
      else
        {:cont, state}
      end
    end
  end

  defp consume({:done, _bytes}, %{mode: :buffer} = state) do
    case admit_when_ready(state, true) do
      {:cont, state} ->
        {:halt, {:small, IO.iodata_to_binary(state.buf), state.path, state.mime}}

      halt ->
        halt
    end
  end

  # Not the length it was opened with (a counted one: the fetch checks a
  # declared one itself).
  defp consume({:done, bytes}, %{mode: :staged, length: length}) when bytes != length,
    do: {:halt, {:error, "source_error"}}

  defp consume({:done, _bytes}, %{mode: :staged} = state) do
    with {:cont, state} <- admit_when_ready(state, true),
         {:cont, state} <- open_session(state),
         {:cont, _state} <- flush_parts(state, true) do
      {:halt, {:staged, state.upload_id}}
    end
  end

  defp consume(_event, _state), do: {:halt, {:error, "source_error"}}

  # Sniffs the first bytes once they are in (or the file ended): refuses an
  # executable, derives the type to store from the bytes, and runs the plan
  # gate and the blocklist on it before anything is stored.
  defp admit_when_ready(%{admitted?: true} = state, _done?), do: {:cont, state}

  defp admit_when_ready(state, done?) do
    if done? or state.buf_bytes >= Sniff.head_bytes() do
      head =
        state.buf
        |> IO.iodata_to_binary()
        |> binary_part(0, min(state.buf_bytes, Sniff.head_bytes()))

      case admit(state.user, head, state.path) do
        {:ok, mime} -> {:cont, %{state | admitted?: true, mime: mime}}
        {:error, code} -> {:halt, {:error, code}}
      end
    else
      {:cont, state}
    end
  end

  @doc false
  # Public for its test: the sniff-then-gate decision on a file's first bytes.
  def admit(user, head, path) do
    mime = Sniff.effective_mime(head, MimeWhitelist.detect_mime(path))

    with false <- Sniff.executable?(head),
         :ok <- Attachments.plan_gate(user, mime),
         :ok <- MimeWhitelist.check(mime, path) do
      {:ok, mime}
    else
      true -> {:error, "executable_refused"}
      {:error, reason} -> {:error, code(reason)}
    end
  end

  # The staged session, opened once the type is known: on the staged spec's
  # interface (`seal: :server`, the link as the scope), in the staging
  # bucket. Refusals that clear with time (open-session cap, v3 budget or
  # lane) wait; the rest end the file.
  defp open_session(%{session: nil} = state) do
    item = %{
      "client_upload_id" => state.upload_id,
      "path" => state.path,
      "size_bytes" => state.length,
      "mime_type" => state.mime,
      "mtime" => System.os_time(:second) * 1.0
    }

    case Direct.start(state.user, state.vault, [item], seal: :server, link: state.link) do
      {:ok, [{:ok, %{upload_id: id}}]} ->
        case Uploads.fetch(state.user, state.vault, id, true) do
          {:ok, up} -> {:cont, %{state | session: up}}
          _ -> {:halt, {:error, "transport_error"}}
        end

      {:ok, [{:committed, att}]} ->
        {:halt, {:committed, att}}

      {:ok, [{:staged, status}]} ->
        {:halt, {:staged_status, status}}

      {:ok, [{:error, reason}]} ->
        {:halt, start_refusal(reason)}

      {:error, reason} ->
        {:halt, start_refusal(reason)}
    end
  end

  defp open_session(state), do: {:cont, state}

  defp start_refusal(reason) when reason in [:too_many_uploads, :sealing_busy], do: :waiting
  defp start_refusal({:format_unsupported, _why}), do: :waiting
  defp start_refusal({:staged_unavailable, why}) when why in [:busy, :budget], do: :waiting
  defp start_refusal({:staged_unavailable, _why}), do: {:error, "too_large_for_import"}

  defp start_refusal(reason) when reason in [:rotation_in_progress, :rotation_draining],
    do: :waiting

  defp start_refusal({:rotation_in_progress, _}), do: :waiting
  defp start_refusal(reason), do: {:error, code(reason)}

  # Uploads every full part held (all of it at the end), each with its
  # SHA-256 pin, the one S3 checks: at most one part in memory.
  defp flush_parts(%{session: %Upload{} = up} = state, done?) do
    size = up.part_size

    if state.buf_bytes >= size or (done? and state.buf_bytes > 0) do
      bin = IO.iodata_to_binary(state.buf)
      take = min(size, byte_size(bin))
      <<part::binary-size(^take), rest::binary>> = bin

      case upload_part(up, state.part, part) do
        :ok ->
          flush_parts(
            %{state | buf: rest, buf_bytes: byte_size(rest), part: state.part + 1},
            done?
          )

        {:error, _} ->
          {:halt, {:error, "transport_error"}}
      end
    else
      {:cont, state}
    end
  end

  defp upload_part(%Upload{} = up, n, chunk) do
    sum = Base.encode64(:crypto.hash(:sha256, chunk))
    opts = [checksum_sha256: sum] ++ Storage.staging_opts()

    case Storage.adapter().upload_part(up.storage_key, up.s3_upload_id, n, chunk, opts) do
      {:ok, _etag} -> :ok
      {:error, _} = err -> err
    end
  end

  # The vault path: the folder plus a sanitized basename of the `name`
  # argument, else the response's `Content-Disposition`, else the file id.
  defp target_path(state, disposition) do
    name =
      [state.file["name"], disposition, state.file["file_id"]]
      |> Enum.map(&basename/1)
      |> Enum.find(&(&1 != ""))

    path =
      if state.folder == "", do: name, else: state.folder <> "/" <> to_string(name)

    path = PathSanitizer.sanitize(path || "")

    with :ok <- PathSanitizer.check(path),
         true <- path != "" and (state.folder == "" or PathSanitizer.under?(path, state.folder)) do
      {:ok, path}
    else
      _ -> {:error, "invalid_name"}
    end
  end

  defp basename(nil), do: ""

  defp basename(name) when is_binary(name) do
    base =
      name
      |> String.replace("\\", "/")
      |> String.split("/")
      |> List.last()
      |> to_string()
      |> String.trim()

    if base in [".", ".."], do: "", else: truncate(base)
  end

  defp truncate(base) when byte_size(base) <= @max_name_bytes, do: base
  defp truncate(base), do: base |> String.slice(0, 200)

  # After the pull: store a small file through the server route, complete a
  # staged one, or settle a failure (abort its session, give back what it
  # reserved). The small file's reservation is recorded before the write,
  # so a run killed between the two gives it back on the next run.
  defp store({:ok, {:small, body, path, mime}}, %{user: user, link: link} = c) do
    size = byte_size(body)

    {:ok, reservation} =
      Engram.Repo.with_tenant(user.id, fn -> UploadLinks.reserve(link, size) end)

    case reservation do
      :ok ->
        :ok =
          UploadLinks.put_result(
            user,
            link,
            c.file["file_id"],
            c.result
            |> drop_attempt()
            |> Map.merge(%{"status" => "pending", "reserved_bytes" => size})
          )

        case Attachments.upsert_attachment(user, c.vault, %{
               content: body,
               path: path,
               mime_type: mime,
               mtime: System.os_time(:second),
               no_replace: true
             }) do
          {:ok, att} ->
            %{"status" => "committed", "attachment_id" => att.id, "route" => "server"}

          {:error, reason} ->
            :ok = UploadLinks.release(user, link, size)
            %{"status" => code(reason)}
        end

      {:error, reason} ->
        %{"status" => code(reason)}
    end
  end

  defp store({:ok, {:staged, id}}, c) do
    case Direct.complete_staged(c.user, c.vault, id) do
      {:ok, {:sealing, _}} ->
        %{"status" => "sealing", "upload_id" => id, "route" => "staged"}

      {:ok, {:committed, att}} ->
        %{"status" => "committed", "attachment_id" => att.id, "route" => "staged"}

      {:ok, {:staged, status}} ->
        staged_outcome(status, id)

      {:error, reason} ->
        abandon(c, code(reason))
    end
  end

  defp store({:ok, {:committed, att}}, _c),
    do: %{"status" => "committed", "attachment_id" => att.id}

  defp store({:ok, {:staged_status, status}}, c), do: staged_outcome(status, c.id)

  defp store({:ok, :waiting}, c) do
    _ = abandon(c, "waiting")
    :waiting
  end

  defp store({:ok, {:error, code}}, c), do: abandon(c, code)

  defp store({:error, :too_large}, c),
    do: abandon(c, size_code(c.user, c.vault, c.link, c.cap))

  defp store({:error, refusal}, c), do: abandon(c, fetch_code(refusal))

  defp staged_outcome(%{status: "committed"}, id),
    do: %{"status" => "committed", "upload_id" => id}

  defp staged_outcome(%{status: "sealing"}, id), do: %{"status" => "sealing", "upload_id" => id}
  defp staged_outcome(%{status: "failed"} = s, _id), do: %{"status" => seal_code(s)}
  defp staged_outcome(%{status: other}, _id), do: %{"status" => other}

  # A refusal the user can act on keeps its own code.
  defp seal_code(%{seal_error: "note_path"}), do: "note_path"
  defp seal_code(%{seal_error: "folder_limit"}), do: "folders_cap_reached"
  defp seal_code(%{seal_error: "quota"}), do: "storage_cap_reached"
  defp seal_code(_status), do: "seal_failed"

  # A failed attempt's staged session (if it opened) is aborted through the
  # staged session's own abort path, and its link reservation given back.
  defp abandon(%{user: user, vault: vault, link: link, id: id}, code) do
    case Uploads.fetch(user, vault, id, true) do
      {:ok, %Upload{completed_at: nil, sealing_at: nil, seal_error: nil, superseded_at: nil} = up} ->
        :ok = Uploads.abort(user, vault, id)
        :ok = UploadLinks.release(user, link, up.size_bytes)

      _ ->
        :ok
    end

    %{"status" => code}
  end

  @doc false
  # Public for its test: the result code for a transport refusal.
  def fetch_code({:http_status, s}) when s in [401, 403, 404, 410], do: "source_expired"
  def fetch_code({:http_status, _s}), do: "source_error"
  def fetch_code(:redirect_refused), do: "redirect_refused"
  def fetch_code(:too_large), do: "too_large"
  def fetch_code(:truncated), do: "source_error"
  def fetch_code(:encoding_refused), do: "encoding_refused"
  def fetch_code(:timeout), do: "timeout"
  def fetch_code(:transport_error), do: "transport_error"
  def fetch_code(:dns_failure), do: "transport_error"
  def fetch_code(:owner_refused), do: "owner_refused"
  def fetch_code(:owner_unchecked), do: "owner_unchecked"
  # Everything else the guard or the host rule refuses.
  def fetch_code(_reason), do: "ssrf_refused"

  defp code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp code({reason, _}) when is_atom(reason), do: Atom.to_string(reason)
  defp code({reason, _, _}) when is_atom(reason), do: Atom.to_string(reason)
  defp code(reason) when is_binary(reason), do: reason
  defp code(_reason), do: "refused"

  defp telemetry(outcome, started) do
    {result, route} =
      case outcome do
        :waiting -> {"waiting", nil}
        %{"status" => s} = o -> {s, o["route"]}
      end

    :telemetry.execute(
      [:engram, :attachments, :remote_import],
      %{count: 1, duration_ms: System.monotonic_time(:millisecond) - started},
      %{result: result, route: route}
    )
  end
end
