defmodule Engram.Attachments.Direct do
  @moduledoc """
  Direct-to-S3 client-sealed attachments (Engram #2896, spec
  `docs/superpowers/specs/2026-12-09-direct-s3-attachments.md` sections 5
  and 6): the client seals format v2 segments itself and moves the bytes to
  and from S3 with presigned URLs. Phoenix keeps every decision (auth, plan,
  quota, executable blocklist, rotation gate, tenancy, path encryption, the
  row commit); S3 carries only ciphertext.

  Upload: `start/4` opens client-sealed sessions (`Upload.direct = true`) in
  one pass for up to #{50} files, `part_urls/4` presigns more parts, and
  `complete/3` checks what S3 holds, runs every commit gate before S3
  assembles anything, then commits each row pending its read-back
  (`Engram.Attachments.Verify`). Every upload is multipart, 0-byte and
  one-part files included, so a replayed part URL only replaces its part and
  an abandoned session leaves no object version.

  Download: `download_targets/4` answers each v2 row with a GET presigned
  for its pinned object version and the row's file key.

  Format 3 (spec `docs/superpowers/specs/2026-12-16-attachments-v3-compression.md`
  sections 5 and 6): the client sends each segment's sealed length at
  start, and the server alone packs them into parts (`Native.segment_plan_v3`),
  seals the list under the file key (the segment index) and answers the
  plan with no URLs; `part_urls/4` signs each part for its planned length.
  A new v3 file is admitted only with the `attachments_v3` flag on, the v3
  verify lane not behind (`Engram.Attachments.VerifyLane`) and the user
  under 20 GiB of v3 plaintext started in the last hour; otherwise
  it answers `format_unsupported` and the client seals it v2. A v3 row is
  a direct download target for a client that lists format 3 while the
  `attachments_v3_direct_read` flag is on, else it goes via the server.

  The `direct_attachments` service flag is the kill switch (`enabled?/0`):
  off, start refuses every file and download-targets every row with
  `via: "server"`, while sessions already started still get part URLs and
  complete. It stays off until every node runs this module: an older node
  running a DEK rotation would not see direct sessions' pending rows.

  Presigned URLs and file keys are bearer secrets: they leave only in the
  success bodies (sent `Cache-Control: no-store` by the controller), never
  in an error, a log line or telemetry.
  """

  import Ecto.Query

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Format
  alias Engram.Attachments.Location
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Upload
  alias Engram.Attachments.Uploads
  alias Engram.Attachments.VerifyLane
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Crypto.RotationGate
  alias Engram.Crypto.RotationLock
  alias Engram.Native
  alias Engram.Notes.PathSanitizer
  alias Engram.Repo
  alias Engram.ServiceConfig
  alias Engram.Storage
  alias Engram.Storage.MimeWhitelist

  # Files per start or complete call (spec section 5).
  @max_files 50
  # Sealed part bytes one start or part-urls call may presign: the client
  # holds them in memory until they are PUT (a re-seal draws a new nonce and
  # would not match the signed checksum).
  @max_sealed_bytes 64 * 1024 * 1024
  # Parts one complete call may list: at most 10 ListParts pages.
  @max_complete_parts 10_000
  # Paths or ids per download-targets call.
  @max_targets 100
  # Lifetime of every presigned URL. The bucket policy denies older
  # signatures on attachment keys (spec section 7).
  @url_ttl_s 600
  # Open client-sealed sessions one user may hold (a product number).
  @max_open 200
  # The bucket aborts any multipart upload 7 days after it started, however
  # active (F6): a session this old gets no more part URLs.
  @max_session_age_s 6 * 86_400
  # Concurrent S3 calls (CreateMultipartUpload, HeadObject) per request, and
  # uploads completed at once per complete call (each takes its own commit).
  @s3_concurrency 8
  @complete_concurrency 4
  @list_page 1_000
  # Format 3 (spec 2026-12-16 sections 5 and 6). Plaintext one start call
  # may carry in v3 files (a file over it starts alone): bounds the
  # client's first pass per call.
  @max_v3_plain_bytes 256 * 1024 * 1024
  # V3_HOURLY_PLAINTEXT_BYTES: v3 plaintext one user may start per rolling
  # hour, cluster-wide (a term in start's capacity query, under the start
  # lock). Past it a file answers `format_unsupported` and goes v2.
  @v3_hourly_plaintext_bytes 20 * 1024 * 1024 * 1024
  # Sealed segment index bytes (as served, base64) per download-targets
  # response; v3 items past it answer `retry`.
  @max_index_bytes 1024 * 1024
  # A part plan entry: the part's last segment and its sealed length, u32 each.
  @plan_entry 8

  @doc "Files per start or complete call."
  def max_files, do: @max_files

  @doc "Paths or ids per download-targets call."
  def max_targets, do: @max_targets

  @doc "Seconds every presigned URL lives."
  def url_ttl_seconds, do: @url_ttl_s

  @doc "Open client-sealed sessions per user."
  def max_open_sessions, do: @max_open

  @doc "V3_HOURLY_PLAINTEXT_BYTES: v3 plaintext one user may start per rolling hour."
  def v3_hourly_plaintext_bytes, do: @v3_hourly_plaintext_bytes

  @doc "Plaintext one start call may carry in v3 files (a larger file starts alone)."
  def max_v3_plain_bytes, do: @max_v3_plain_bytes

  @doc "Sealed segment index bytes (base64) per download-targets response."
  def max_index_bytes, do: @max_index_bytes

  @doc """
  Whether new direct sessions may be format 3: the `attachments_v3` write
  flag (default off). Off, open v3 sessions still finish and v3 rows are
  still served and verified.
  """
  @spec v3_enabled?() :: boolean()
  def v3_enabled?, do: ServiceConfig.get(:attachments_v3, false) == true

  @doc """
  Whether a v3 row may be a direct download target: the
  `attachments_v3_direct_read` read kill switch (default on). Off, every v3
  row answers `via: "server"`.
  """
  @spec direct_read?() :: boolean()
  def direct_read?, do: ServiceConfig.get(:attachments_v3_direct_read, true) == true

  @doc """
  The attachment formats a socket whose credential carries `claims` is told
  it may seal (`attachment_formats`): `[2, 3]` only with the write flag on
  and a credential the direct routes accept, else `[2]`.
  """
  @spec formats(map() | nil | term()) :: [2 | 3, ...]
  def formats(claims), do: if(advertised?(claims) and v3_enabled?(), do: [2, 3], else: [2])

  @doc """
  Whether direct transfer is on: the `direct_attachments` service flag
  (default off) and a store that can presign multipart parts.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: ServiceConfig.get(:direct_attachments, false) == true and supported?()

  @doc "Whether the storage adapter can serve direct transfer at all."
  @spec supported?() :: boolean()
  def supported? do
    adapter = Storage.adapter()
    adapter.multipart?() and adapter.presign?()
  end

  @doc """
  Whether a socket whose credential carries `claims` is told
  `direct_attachments`: only when the routes would accept it. A third-party
  OAuth grant (an MCP agent) cannot run the client crypto and is refused
  them (spec section 6), so it is never advertised.
  """
  @spec advertised?(map() | nil | term()) :: boolean()
  def advertised?(claims), do: enabled?() and not oauth_grant?(claims)

  defp oauth_grant?(%{} = claims), do: claims["scope"] != nil or claims["gid"] != nil
  defp oauth_grant?(_claims), do: false

  # ── Start ──────────────────────────────────────────────────────────

  @start_types %{
    client_upload_id: Ecto.UUID,
    path: :string,
    size_bytes: :integer,
    mtime: :float,
    mime_type: :string,
    file_key: :string,
    part_sha256: {:array, :string},
    format: :integer,
    sealed_lens: {:array, :integer}
  }

  @doc """
  Opens a client-sealed session per item of `items` (spec section 5 step
  1), at most #{@max_files} per call and #{div(@max_sealed_bytes, 1_048_576)}
  MiB of sealed parts (`part_sha256`) to presign.

  An item may ask for `format: 3` with `sealed_lens` (each segment's
  sealed length, from the client's first pass) instead of `part_sha256`
  (spec 2026-12-16 section 5); a call carries at most
  #{div(@max_v3_plain_bytes, 1_048_576)} MiB of v3 plaintext (one larger file
  starts alone) and 10,000 `sealed_lens` entries. `format` omitted is 2.

  Returns `{:ok, results}`, one per item in order:

    * `{:ok, session}`: `upload_id`, `part_size`, `part_count`,
      `expires_at` and `urls` (`%{n, url}` per digest sent); for format 3,
      `upload_id`, `format`, `part_count` and the plan, `parts`
      (`%{n, first_seg, last_seg, len}`), with no URLs;
    * `{:assembled, upload_id}`: a retried start whose parts S3 already
      assembled; complete it;
    * `{:committed, att}`: a retried start of a completed session;
    * `{:error, reason}`: this file refused (`:via_server` with the flag
      off, `:direct_refused_unverified`, a plan or quota refusal,
      `:bad_segment_plan`, `{:format_unsupported, why}` for a new v3 file
      the write flag, the verify lane or the hourly budget refuses, ...).

  `{:error, reason}` refuses the whole call (`:too_many_files`,
  `:batch_too_large`, `:rotation_in_progress`, `:rotation_draining`,
  `:multipart_unsupported`). `opts[:allow_mime]` is a predicate a file's
  mime type must pass (the text-only plan gate).

  `client_upload_id` (a client UUIDv4) becomes the session id, because the
  segments' AAD binds it and the client seals before it can PUT; the
  storage key is always a fresh server UUID. A retry with the same id, path,
  size, key, format and (v3) `sealed_lens` returns the same session, never
  charged against or refused by the v3 budget; any other reuse is
  `:upload_id_conflict`.
  """
  @spec start(map(), map(), [map()], keyword()) :: {:ok, [term()]} | {:error, term()}
  def start(user, vault, items, opts \\ []) when is_list(items) do
    with :ok <- batch_size(items, @max_files),
         :ok <- sealed_lens_bound(items) do
      parsed = mark_duplicates(Enum.map(items, &cast_start/1))

      with :ok <- sealed_bound(for {:ok, r} <- parsed, do: {r, Enum.with_index(r.sums, 1)}),
           :ok <- v3_plain_bound(parsed) do
        if enabled?(),
          do: start_enabled(user, vault, parsed, opts),
          else: {:ok, Enum.map(parsed, &refused(&1, :via_server))}
      end
    end
  end

  # At most `max_sealed_lens` (10,000) entries per call, counted on the raw
  # request before anything is cast.
  defp sealed_lens_bound(items) do
    total =
      Enum.reduce(items, 0, fn
        %{"sealed_lens" => lens}, acc when is_list(lens) -> acc + length(lens)
        _item, acc -> acc
      end)

    if total > Native.segment_limits_v3().max_sealed_lens,
      do: {:error, :batch_too_large},
      else: :ok
  end

  # The v3 plaintext one call carries: #{div(@max_v3_plain_bytes, 1_048_576)} MiB, or one file alone.
  defp v3_plain_bound(parsed) do
    v3 = for {:ok, %{format: 3} = r} <- parsed, do: r.size_bytes

    if length(parsed) > 1 and Enum.sum(v3) > @max_v3_plain_bytes,
      do: {:error, :batch_too_large},
      else: :ok
  end

  defp refused({:ok, _r}, reason), do: {:error, reason}
  defp refused(err, _reason), do: err

  defp start_enabled(user, vault, parsed, opts) do
    with :ok <- Attachments.rotation_gate(user),
         :ok <- not_draining(user),
         {:ok, user} <- Crypto.ensure_user_dek(user),
         # Before any key is derived; re-checked at the insert.
         dek_version = RotationGate.dek_version(user.id),
         {:ok, filter_key} <- Crypto.dek_filter_key(user),
         {:ok, dek} <- Crypto.get_dek(user) do
      checked = Enum.map(parsed, &precheck(&1, user, filter_key, opts))
      valid = for {:ok, r} <- checked, do: r

      with :ok <- Attachments.settle(user, vault, valid |> Enum.map(& &1.path) |> Enum.uniq()) do
        existing =
          Attachments.fetch_existing_many(user, vault.id, Enum.map(valid, & &1.path_hmac))

        sessions = sessions_by_id(user, vault, Enum.map(valid, & &1.id))

        classified =
          checked
          |> Enum.map(fn
            {:ok, r} -> classify(user, vault, dek, r, sessions[r.id], existing[r.path_hmac])
            err -> err
          end)
          |> admit_v3()

        with {:ok, results} <- open_new(user, vault, {dek, dek_version}, classified) do
          :ok = start_telemetry(checked, results)
          {:ok, results}
        end
      end
    end
  end

  # A new v3 file needs the write flag on and the v3 verify lane not behind
  # (spec 2026-12-16 section 6); otherwise it answers `format_unsupported`
  # and the client seals it v2. Retries of existing sessions were matched
  # first (`classify/6`) and are never refused here: open sessions finish.
  # The lane is read (from this node's cache) only when a new v3 file asks.
  defp admit_v3(classified) do
    if Enum.any?(classified, &match?({:new, %{format: 3}}, &1)) do
      why =
        cond do
          not v3_enabled?() -> :flag
          VerifyLane.behind?() -> :backpressure
          true -> nil
        end

      Enum.map(classified, fn
        {:new, %{format: 3}} when why != nil -> {:error, {:format_unsupported, why}}
        other -> other
      end)
    else
      classified
    end
  end

  # Section 11's start counter: one event per file whose request cast, by
  # format and mime class only (no user, no path).
  defp start_telemetry(checked, results) do
    _ =
      Enum.zip_with(checked, results, fn
        {:ok, r}, result ->
          :telemetry.execute(
            [:engram, :attachments, :direct_start],
            %{count: 1, plaintext_bytes: r.size_bytes},
            %{
              format: r.format,
              mime_class: MimeWhitelist.mime_class(r.mime_type),
              result: start_result(result)
            }
          )

        _err, _result ->
          :ok
      end)

    :ok
  end

  defp start_result({:error, {:format_unsupported, why}}), do: why
  defp start_result({:error, _}), do: :refused
  defp start_result(_ok), do: :ok

  # One item's request fields, cast and decoded; nothing touches the DB.
  defp cast_start(%{} = item) do
    keys = Map.keys(@start_types)

    with :ok <- mtime_in_range(item),
         {:ok, req} <-
           {%{}, @start_types}
           |> Ecto.Changeset.cast(item, keys)
           |> Ecto.Changeset.validate_required([:client_upload_id, :path, :size_bytes, :file_key])
           |> Ecto.Changeset.validate_number(:size_bytes, greater_than_or_equal_to: 0)
           |> Engram.FileTime.validate(:mtime)
           |> Ecto.Changeset.apply_action(:insert),
         path = PathSanitizer.sanitize(req.path),
         :ok <- PathSanitizer.check(path),
         :ok <- uuid_v4(req.client_upload_id),
         {:ok, key} <- decode32(req.file_key, :file_key),
         {:ok, sums} <- decode_sums(req[:part_sha256] || []),
         {:ok, part_size, count} <- layout(req.size_bytes),
         {:ok, shape} <- format_shape(req, sums, part_size, count) do
      {:ok,
       Map.merge(
         %{
           id: req.client_upload_id,
           path: path,
           size_bytes: req.size_bytes,
           mime_type: req[:mime_type],
           mtime: req[:mtime],
           file_key: key,
           sums: sums
         },
         shape
       )}
    else
      {:error, %Ecto.Changeset{errors: [{field, _} | _]}} -> {:error, {:invalid, field}}
      {:error, _} = err -> err
    end
  end

  defp cast_start(_item), do: {:error, {:invalid, :upload}}

  # The format's part shape. 2 (or omitted): fixed parts of `part_size`,
  # digests for at most `count` of them. 3: no digests at start, and the
  # server's plan over `sealed_lens`, checked by `Native.segment_plan_v3`
  # (count equal to the layout's, every entry in `[floor(i), plain_len(i) +
  # 29]`) before any S3 call: `:bad_segment_plan` otherwise.
  defp format_shape(req, sums, part_size, count),
    do: format_shape(req[:format] || 2, req, sums, part_size, count)

  defp format_shape(3, req, sums, part_size, _count) do
    lens = req[:sealed_lens]

    cond do
      sums != [] ->
        {:error, {:invalid, :part_sha256}}

      not is_list(lens) or not Enum.all?(lens, &(&1 in 0..0xFFFF_FFFF)) ->
        {:error, {:invalid, :sealed_lens}}

      true ->
        case Native.segment_plan_v3(req.size_bytes, lens) do
          {:ok, %{parts: [_ | _] = parts, sealed_size: sealed_size}} ->
            {:ok,
             %{
               format: 3,
               sealed_lens: lens,
               plan: parts,
               sealed_size: sealed_size,
               # The plaintext segment size (NOT NULL column); never a
               # sealed stride, the plan is.
               part_size: part_size,
               part_count: length(parts)
             }}

          :error ->
            {:error, :bad_segment_plan}
        end
    end
  end

  defp format_shape(2, req, sums, part_size, count) do
    cond do
      req[:sealed_lens] != nil -> {:error, {:invalid, :sealed_lens}}
      length(sums) > count -> {:error, {:invalid, :part_sha256}}
      true -> {:ok, %{format: 2, part_size: part_size, part_count: count}}
    end
  end

  defp format_shape(_format, _req, _sums, _part_size, _count), do: {:error, {:invalid, :format}}

  # The client boundary's file-time check (`Engram.FileTime`), before the
  # cast (which raises on an integer past the largest double).
  defp mtime_in_range(item) do
    case Engram.FileTime.check(item, ~w(mtime)) do
      :ok -> :ok
      {:error, _} -> {:error, {:invalid, :mtime}}
    end
  end

  # A client UUIDv4, as the spec asks: the version nibble is 4.
  defp uuid_v4(<<_::binary-size(14), "4", _::binary>>), do: :ok
  defp uuid_v4(_id), do: {:error, {:invalid, :client_upload_id}}

  defp decode32(value, field) do
    case Base.decode64(value) do
      {:ok, <<_::256>> = bytes} -> {:ok, bytes}
      _ -> {:error, {:invalid, field}}
    end
  end

  defp decode_sums(list) do
    Enum.reduce_while(list, {:ok, []}, fn sum, {:ok, acc} ->
      case decode32(sum, :part_sha256) do
        {:ok, bytes} -> {:cont, {:ok, [bytes | acc]}}
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, sums} -> {:ok, Enum.reverse(sums)}
      err -> err
    end
  end

  defp layout(size) do
    with :error <- SegmentedCipher.layout(size),
         do: {:error, {:too_large, SegmentedCipher.max_size()}}
  end

  # A second item with an id already in the call conflicts with the first.
  defp mark_duplicates(parsed) do
    {out, _seen} =
      Enum.map_reduce(parsed, MapSet.new(), fn
        {:ok, r} = ok, seen ->
          if MapSet.member?(seen, r.id),
            do: {{:error, :upload_id_conflict}, seen},
            else: {ok, MapSet.put(seen, r.id)}

        err, seen ->
          {err, seen}
      end)

    out
  end

  # The plan gates that need no DB: mime, blocklist, size.
  defp precheck({:ok, r}, user, filter_key, opts) do
    mime = r.mime_type || MimeWhitelist.detect_mime(r.path)
    allow? = Keyword.get(opts, :allow_mime, fn _ -> true end)

    with :ok <- MimeWhitelist.check(mime, r.path),
         :ok <- if(allow?.(mime), do: :ok, else: {:error, :attachment_must_be_text}),
         :ok <- Attachments.validate_size(r.size_bytes, user) do
      {:ok, Map.merge(r, %{mime_type: mime, path_hmac: Crypto.hmac_field(filter_key, r.path)})}
    end
  end

  defp precheck(err, _user, _filter_key, _opts), do: err

  defp sessions_by_id(_user, _vault, []), do: %{}

  defp sessions_by_id(user, vault, ids) do
    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(from(u in Uploads.scoped(user, vault), where: u.id in ^Enum.uniq(ids)))
      end)

    Map.new(rows, &{&1.id, &1})
  end

  # A retried id answers from its session; a path whose live row failed its
  # read-back is refused (spec section 4: it heals through the server route
  # only); anything else is a new session.
  defp classify(user, vault, dek, r, %Upload{} = up, _existing),
    do: replay(user, vault, dek, up, r)

  defp classify(_user, _vault, _dek, r, nil, existing) do
    if existing && Attachments.verified_state(existing) == false,
      do: {:error, :direct_refused_unverified},
      else: {:new, Map.put(r, :existing, existing)}
  end

  # Same id, path, size, format, key (compared after unwrapping, in
  # constant time) and, for v3, sealed lengths (read back from the sealed
  # index under that key; never stored in clear): the same session. Never a
  # URL once S3 assembled or the session committed: its key may now be the
  # live row's object. A v3 retry answers its stored plan; like every
  # retry it is never charged against, or refused by, the v3 budget.
  defp replay(user, vault, dek, %Upload{} = up, r) do
    if up.direct and up.path_hmac == r.path_hmac and up.size_bytes == r.size_bytes and
         up.format == r.format and same_key?(dek, up, r) do
      cond do
        up.completed_at ->
          case Uploads.committed(user, vault, up) do
            {:ok, att} -> {:committed, att}
            {:error, _} = err -> err
          end

        up.assembled_at ->
          {:assembled, up.id}

        true ->
          # The part-urls gate too: the bucket aborts the upload at 7 days.
          with :ok <- young?(up),
               :ok <- touch(user, vault, up),
               do: {:ok, session(up, r.sums)}
      end
    else
      {:error, :upload_id_conflict}
    end
  end

  defp same_key?(dek, up, r) do
    case SegmentedCipher.unwrap_key(up.wrapped_file_key, up.file_key_nonce, dek, up.attachment_id) do
      {:ok, key} -> Plug.Crypto.secure_compare(key, r.file_key) and same_lens?(up, key, r)
      :error -> false
    end
  end

  defp same_lens?(%Upload{format: 3} = up, key, r) do
    case Native.segment_index_open(
           up.segment_index,
           key,
           SegmentedCipher.upload_id_bytes(up.id),
           up.size_bytes
         ) do
      {:ok, entries} -> Enum.map(entries, &elem(&1, 1)) == r.sealed_lens
      :error -> false
    end
  end

  defp same_lens?(%Upload{}, _key, _r), do: true

  # New sessions: capacity first (advisory, from one read), then their
  # multipart uploads concurrently, then one insert under the per-user start
  # lock with the capacity checked again. A refused or conflicting item's
  # multipart upload is aborted; no URL was handed out for it.
  defp open_new(user, vault, keys, classified) do
    {fit, refusals} = capacity(user, for({:new, r} <- classified, do: r))

    created =
      fit
      |> Task.async_stream(&create_multipart(user, vault, &1),
        max_concurrency: @s3_concurrency,
        ordered: true,
        timeout: 60_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    ready = for {:ok, r} <- created, do: r
    failed = for {:error, r, err} <- created, into: %{}, do: {r.id, err}

    case insert_sessions(user, vault, keys, ready) do
      {:ok, inserted} ->
        abort_unless(ready, &match?({:ok, _}, inserted[&1.id]))

        {:ok,
         Enum.map(classified, fn
           {:new, r} -> refusals[r.id] || failed[r.id] || inserted[r.id]
           other -> other
         end)}

      {:error, _} = err ->
        abort_unless(ready, fn _ -> false end)
        err
    end
  end

  # Greedy, in request order: each file fits if the user's open direct
  # sessions stay under the cap and the quota holds every open session's
  # declared size (both kinds) plus the files accepted before it, net of the
  # live file each replaces. A v3 file also needs the user's v3 plaintext
  # started in the last hour (from the same statement, SQL, so cluster-wide)
  # plus the v3 files accepted before it to stay within the hourly budget,
  # else `format_unsupported` (spec 2026-12-16 section 6).
  # `{fit, %{id => {:error, reason}}}`.
  defp capacity(user, candidates) do
    %{direct: open, pending_bytes: pending, v3_hour_bytes: v3_hour} =
      Uploads.open_sessions(user, v3_hour: true)

    quota = quota_state(user)

    {fit, refusals, _acc} =
      Enum.reduce(candidates, {[], %{}, {open, pending, v3_hour}}, fn r,
                                                                      {fit, refusals,
                                                                       {n, bytes, v3} = acc} ->
        delta = r.size_bytes - if(r.existing, do: r.existing.size_bytes, else: 0)
        v3_delta = if r.format == 3, do: r.size_bytes, else: 0

        cond do
          n >= @max_open ->
            {fit, Map.put(refusals, r.id, {:error, :too_many_uploads}), acc}

          over_quota?(quota, bytes + delta) ->
            {fit, Map.put(refusals, r.id, {:error, quota_refusal(quota)}), acc}

          v3 + v3_delta > @v3_hourly_plaintext_bytes ->
            {fit, Map.put(refusals, r.id, {:error, {:format_unsupported, :budget}}), acc}

          true ->
            {[r | fit], refusals, {n + 1, bytes + delta, v3 + v3_delta}}
        end
      end)

    {Enum.reverse(fit), refusals}
  end

  defp quota_state(user) do
    case Engram.Billing.effective_limit(user, :attachment_bytes_cap) do
      n when is_integer(n) and n >= 0 ->
        {:ok, %{used_bytes: used}} = Attachments.storage_usage(user)
        {used, n}

      _ ->
        :unlimited
    end
  end

  defp over_quota?(:unlimited, _bytes), do: false
  defp over_quota?({used, limit}, bytes), do: used + bytes > limit

  defp quota_refusal({used, limit}), do: {:storage_cap_reached, used, limit}

  # `{:ok, r}` with its storage key and multipart id, or `{:error, r, err}`.
  defp create_multipart(user, vault, r) do
    key = Storage.object_key(user.id, vault.id, Ecto.UUID.generate())
    r = Map.put(r, :storage_key, key)

    case Storage.adapter().start_multipart(key, checksum: :sha256) do
      {:ok, s3_id} -> {:ok, Map.put(r, :s3_upload_id, s3_id)}
      {:error, reason} -> {:error, r, Uploads.storage_error("direct start", key, reason)}
    end
  end

  # One transaction: the start lock (the chunked route's, so the two kinds
  # cannot both pass the shared quota), the rotation gate under the users
  # row share lock, the drain, the capacity again, one multi-row insert.
  # `ON CONFLICT DO NOTHING`: an id another session holds (any tenant's) is
  # not inserted, and answers `:upload_id_conflict`.
  defp insert_sessions(_user, _vault, _keys, []), do: {:ok, %{}}

  defp insert_sessions(user, vault, {dek, dek_version}, rs) do
    Repo.with_tenant(user.id, fn ->
      :ok = Uploads.lock_starts!(user)

      with :ok <- Attachments.rotation_gate(user, dek_version),
           :ok <- not_draining(user) do
        {fit, refusals} = capacity(user, rs)
        rows = Enum.map(fit, &session_row(user, vault, dek, dek_version, &1))
        {_n, inserted} = Repo.insert_all(Upload, rows, on_conflict: :nothing, returning: true)
        by_id = Map.new(inserted, &{&1.id, &1})

        {:ok,
         Map.new(rs, fn r ->
           result =
             case by_id[r.id] do
               %Upload{} = up -> {:ok, session(up, r.sums)}
               nil -> refusals[r.id] || {:error, :upload_id_conflict}
             end

           {r.id, result}
         end)}
      end
    end)
    |> case do
      {:ok, {:ok, map}} -> {:ok, map}
      {:ok, {:error, _} = err} -> err
      {:error, _} = err -> err
    end
  end

  defp session_row(user, vault, dek, dek_version, req) do
    att_id = if req.existing, do: req.existing.id, else: Ecto.UUID.generate()
    {wrapped, key_nonce} = SegmentedCipher.wrap_key(req.file_key, dek, att_id)
    format_fields = format_fields(req)
    {path_ct, path_n} = Envelope.encrypt(req.path, dek, Uploads.path_aad(req.id))
    now = DateTime.utc_now(:second)

    attrs = %{
      user_id: user.id,
      vault_id: vault.id,
      attachment_id: att_id,
      path_hmac: req.path_hmac,
      path_ciphertext: path_ct,
      path_nonce: path_n,
      mime_type: req.mime_type,
      size_bytes: req.size_bytes,
      mtime: req.mtime,
      part_count: req.part_count,
      storage_key: req.storage_key,
      s3_upload_id: req.s3_upload_id,
      wrapped_file_key: wrapped,
      file_key_nonce: key_nonce,
      dek_version: dek_version,
      direct: true
    }

    %Upload{id: req.id}
    |> Upload.changeset(Map.merge(attrs, format_fields))
    |> Ecto.Changeset.apply_action!(:insert)
    |> Map.take(Upload.__schema__(:fields))
    |> Map.merge(%{inserted_at: now, updated_at: now})
  end

  # The session's format fields. v3: the plan (`encode_plan/1`), the sealed
  # size and the segment index, sealed here, right after the file key was
  # wrapped, while the server holds the plaintext key (spec 2026-12-16
  # section 5). `sealed_lens` were validated by the same NIF's plan, so a
  # seal error is a bug, not a client input.
  defp format_fields(%{format: 3} = req) do
    index =
      Native.segment_index_seal(
        req.sealed_lens,
        req.file_key,
        SegmentedCipher.upload_id_bytes(req.id),
        req.size_bytes
      )

    if index == :error, do: raise(ArgumentError, "segment index seal refused a planned session")

    %{
      format: 3,
      part_size: req.part_size,
      part_plan: encode_plan(req.plan),
      sealed_size: req.sealed_size,
      segment_index: index
    }
  end

  defp format_fields(req), do: %{format: 2, part_size: req.part_size}

  # The plan as stored: per part, its last segment and sealed length (u32
  # each). The first segment is the previous part's last + 1.
  defp encode_plan(parts),
    do: for({_n, _first, last, len} <- parts, into: <<>>, do: <<last::32, len::32>>)

  defp plan_parts(%Upload{part_plan: plan}) do
    {parts, _next} =
      for(<<last::32, len::32 <- plan>>, do: {last, len})
      |> Enum.with_index(1)
      |> Enum.map_reduce(0, fn {{last, len}, n}, first ->
        {%{n: n, first_seg: first, last_seg: last, len: len}, last + 1}
      end)

    parts
  end

  defp abort_unless(rs, keep?) do
    # Best-effort; abort_storage logs its own failure.
    for r <- rs, not keep?.(r), do: _ = Uploads.abort_storage(r.storage_key, r.s3_upload_id)
    :ok
  end

  defp not_draining(user) do
    if RotationLock.draining?(user.id), do: {:error, :rotation_draining}, else: :ok
  end

  # ── Part URLs ──────────────────────────────────────────────────────

  @doc """
  Presigns more parts of an open session (spec section 5 step 1):
  `parts` is `[%{"n" => n, "sha256" => base64}]`, the same
  #{div(@max_sealed_bytes, 1_048_576)} MiB bound as start. Bumps the
  session's `updated_at`, which is what keeps a long upload from the 24 h
  sweep (its PUTs go to S3). A v3 part is signed for its planned length
  (spec 2026-12-16 section 5), so `n` must be in the plan. Refused for a session that is not open
  (`{:not_open, assembled?}`), or older than 6 days (`:upload_too_old`: the
  bucket aborts it at 7).

  Open with the flag off and during a rotation drain: a session already
  started may finish (spec M-2).
  """
  @spec part_urls(map(), map(), term(), term()) :: {:ok, map()} | {:error, term()}
  def part_urls(user, vault, upload_id, parts) do
    with {:ok, up} <- Uploads.fetch(user, vault, upload_id, true),
         :ok <- open?(up),
         :ok <- young?(up),
         {:ok, numbered} <- cast_parts(parts, up),
         :ok <- sealed_bound([{up, numbered}]),
         :ok <- touch(user, vault, up) do
      {:ok, presigned(up, numbered)}
    end
  end

  defp open?(%Upload{completed_at: nil, assembled_at: nil}), do: :ok
  defp open?(%Upload{} = up), do: {:error, {:not_open, up.assembled_at != nil}}

  defp young?(%Upload{inserted_at: at}) do
    if DateTime.diff(DateTime.utc_now(), at, :second) > @max_session_age_s,
      do: {:error, :upload_too_old},
      else: :ok
  end

  defp cast_parts(parts, %Upload{part_count: count}) when is_list(parts) and parts != [] do
    Enum.reduce_while(parts, {:ok, []}, fn
      %{"n" => n, "sha256" => sum}, {:ok, acc} when is_integer(n) and n >= 1 and n <= count ->
        case decode32(sum, :sha256) do
          {:ok, bytes} -> {:cont, {:ok, [{bytes, n} | acc]}}
          err -> {:halt, err}
        end

      %{"n" => n}, _acc when is_integer(n) ->
        {:halt, {:error, :bad_part_number}}

      _part, _acc ->
        {:halt, {:error, {:invalid, :parts}}}
    end)
    |> case do
      {:ok, numbered} -> {:ok, Enum.reverse(numbered)}
      err -> err
    end
  end

  defp cast_parts(_parts, _up), do: {:error, {:invalid, :parts}}

  defp touch(user, vault, %Upload{id: id}) do
    now = DateTime.utc_now(:second)

    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.update_all(from(u in Uploads.scoped(user, vault), where: u.id == ^id),
          set: [updated_at: now]
        )
      end)

    :ok
  end

  # A start's answer for its session: v2, the URLs for the digests sent; v3,
  # the plan and no URL (the client seals a part, then asks `part_urls/4`).
  defp session(%Upload{format: 3} = up, _sums),
    do: %{upload_id: up.id, format: 3, part_count: up.part_count, parts: plan_parts(up)}

  defp session(%Upload{} = up, sums), do: presigned(up, Enum.with_index(sums, 1))

  # One UploadPart URL per `{sha256, n}`, with that part's ciphertext SHA-256
  # and its exact sealed length signed in: S3 refuses any other body, so a
  # client cannot declare 1 KB and store 5 GiB (spec section 5 step 2).
  defp presigned(%Upload{format: 3} = up, numbered) do
    %{
      upload_id: up.id,
      format: 3,
      part_count: up.part_count,
      expires_at: DateTime.add(DateTime.utc_now(:second), @url_ttl_s),
      urls: Enum.map(numbered, fn {sum, n} -> %{n: n, url: part_url(up, n, sum)} end)
    }
  end

  defp presigned(%Upload{} = up, numbered) do
    %{
      upload_id: up.id,
      part_size: up.part_size,
      part_count: up.part_count,
      expires_at: DateTime.add(DateTime.utc_now(:second), @url_ttl_s),
      urls: Enum.map(numbered, fn {sum, n} -> %{n: n, url: part_url(up, n, sum)} end)
    }
  end

  defp part_url(%Upload{} = up, n, sum) do
    Storage.adapter().sign_url(up.storage_key,
      ttl: @url_ttl_s,
      method: :put,
      query: [{"partNumber", Integer.to_string(n)}, {"uploadId", up.s3_upload_id}],
      headers: [
        {"content-length", Integer.to_string(sealed_len(up, n))},
        {"x-amz-checksum-sha256", Base.encode64(sum)}
      ]
    )
  end

  # Part n's exact sealed length: v3 from the plan, v2 from the stride.
  defp sealed_len(%{format: 3, part_plan: plan}, n) do
    skip = (n - 1) * @plan_entry
    <<_::binary-size(^skip), _last::32, len::32, _::binary>> = plan
    len
  end

  defp sealed_len(%{size_bytes: size, part_size: ps}, n),
    do: size |> Format.v2_stride_range(ps, n - 1) |> elem(1)

  defp sealed_total(%Upload{format: 3, sealed_size: sealed_size}), do: sealed_size

  defp sealed_total(%Upload{part_count: count} = up) do
    {offset, len, _plain} = Format.v2_stride_range(up.size_bytes, up.part_size, count - 1)
    offset + len
  end

  # `[{item, [{sha256, n}]}]`: the sealed bytes those parts hold.
  defp sealed_bound(entries) do
    total =
      Enum.reduce(entries, 0, fn {item, numbered}, acc ->
        Enum.reduce(numbered, acc, fn {_sum, n}, acc -> acc + sealed_len(item, n) end)
      end)

    if total > @max_sealed_bytes, do: {:error, :batch_too_large}, else: :ok
  end

  defp batch_size(items, max) when is_list(items) and items != [] and length(items) <= max,
    do: :ok

  defp batch_size(items, _max) when is_list(items) and items != [], do: {:error, :too_many_files}
  defp batch_size(_items, _max), do: {:error, {:invalid, :uploads}}

  # ── Complete ───────────────────────────────────────────────────────

  @doc """
  Completes client-sealed sessions (spec section 5 step 3): `items` is
  `[%{"upload_id" => id, "plaintext_digest" => base64}]`, at most
  #{@max_files} per call and #{@max_complete_parts} parts in total
  (`:too_many_parts`, before any S3 call).

  Per upload, in order: `ListParts` (every part present and exactly its
  sealed length; for v3 the plan's P parts and lengths, spec 2026-12-16
  section 5), every commit gate before S3 assembles (quota, the
  rotation gate, a live row whose read-back failed, then the identical
  check, which completes the session onto a live row already holding these
  bytes and aborts the multipart upload), `CompleteMultipartUpload` with
  each part's checksum, the `assembled_at` marker, and the shared row
  commit, pending its read-back. A session S3 already assembled goes
  straight to the commit.

  `{:ok, results}`, one per item: `{:ok, att}` (`att.verified` nil while
  its read-back runs) or `{:error, reason}`. Terminal refusals drop the
  session (`{:storage_cap_reached, _, _}`, `:direct_refused_unverified`,
  `:bad_part_size`, `:upload_gone`); retryable ones keep it
  (`{:missing_parts, ns}`, `{:rotation_in_progress, assembled?}`,
  `{:storage, _}`). A replayed complete of a committed session returns its
  row, or `:upload_superseded` once a later write replaced it: unlike
  `:not_found` (no session, e.g. one a terminal refusal dropped), that one
  proves these bytes were committed.
  """
  @spec complete(map(), map(), term()) :: {:ok, [term()]} | {:error, term()}
  def complete(user, vault, items) do
    with :ok <- batch_size(items, @max_files) do
      reqs = Enum.map(items, &cast_complete/1)
      sessions = sessions_by_id(user, vault, for({:ok, {id, _}} <- reqs, do: id))
      direct = Map.filter(sessions, fn {_id, up} -> up.direct end)

      with :ok <- parts_bound(direct) do
        user = Crypto.fresh_user(user)

        results =
          reqs
          |> Task.async_stream(
            fn
              {:ok, {id, digest}} ->
                case direct[id] do
                  %Upload{} = up -> complete_one(user, vault, up, digest)
                  nil -> {:error, :not_found}
                end

              err ->
                err
            end,
            max_concurrency: @complete_concurrency,
            ordered: true,
            timeout: :infinity
          )
          |> Enum.map(fn {:ok, result} -> result end)

        {:ok, results}
      end
    end
  end

  defp cast_complete(%{"upload_id" => id, "plaintext_digest" => digest})
       when is_binary(id) and is_binary(digest) do
    with {:ok, id} <- cast_uuid(id),
         {:ok, digest} <- decode32(digest, :plaintext_digest),
         do: {:ok, {id, digest}}
  end

  defp cast_complete(_item), do: {:error, {:invalid, :upload}}

  defp cast_uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :not_found}
    end
  end

  defp parts_bound(sessions) do
    parts = sessions |> Map.values() |> Enum.map(& &1.part_count) |> Enum.sum()
    if parts > @max_complete_parts, do: {:error, :too_many_parts}, else: :ok
  end

  defp complete_one(user, vault, %Upload{completed_at: %DateTime{}} = up, _digest),
    do: Uploads.replayed(user, vault, up)

  defp complete_one(user, vault, %Upload{} = up, digest) do
    with :ok <- rotation_gate(user, up),
         {:ok, up, parts} <- stored_parts(user, vault, up),
         {:ok, file_key} <- Uploads.file_key(user, up, up.attachment_id),
         {:ok, hash} <- claimed_hash(user, digest),
         :changed <- before_assembly(user, vault, up, parts, hash),
         {:ok, up} <- assemble(user, vault, up, parts) do
      commit(user, vault, up, file_key, hash)
    end
  end

  defp rotation_gate(user, %Upload{} = up) do
    case Attachments.rotation_gate(user, up.dek_version) do
      :ok -> :ok
      {:error, :rotation_in_progress} -> {:error, {:rotation_in_progress, up.assembled_at != nil}}
    end
  end

  # H = HMAC(content-hash key, claimed digest): the client's claim, checked
  # by the read-back.
  defp claimed_hash(user, digest) do
    with {:ok, content_key} <- Crypto.dek_content_hash_key(user),
         do: {:ok, Attachments.content_hash(content_key, digest)}
  end

  # What S3 holds for the session: `:assembled` (marked, or found assembled
  # after a crash between S3's complete and the marker), or its parts, each
  # present and exactly its sealed length.
  defp stored_parts(_user, _vault, %Upload{assembled_at: %DateTime{}} = up),
    do: {:ok, up, :assembled}

  defp stored_parts(user, vault, %Upload{} = up) do
    case list_parts(up, nil, [], div(up.part_count - 1, @list_page) + 1) do
      {:ok, parts} -> check_parts(user, vault, up, parts)
      {:error, :no_such_upload} -> found_assembled(user, vault, up)
      {:error, reason} -> Uploads.storage_error("direct list parts", up.storage_key, reason)
    end
  end

  defp list_parts(up, marker, acc, pages_left) do
    case Storage.adapter().list_parts(up.storage_key, up.s3_upload_id, marker: marker) do
      {:ok, parts, next} when is_integer(next) and pages_left > 1 ->
        list_parts(up, next, [parts | acc], pages_left - 1)

      {:ok, parts, _next} ->
        {:ok, [parts | acc] |> Enum.reverse() |> List.flatten()}

      {:error, _} = err ->
        err
    end
  end

  defp check_parts(user, vault, up, parts) do
    by_n = Map.new(parts, &{&1.part_number, &1})
    missing = Enum.reject(1..up.part_count, &Map.has_key?(by_n, &1))

    cond do
      # A client bug: the signed length makes it unreachable for an honest
      # one. Terminal: the multipart upload is aborted, no version written.
      Enum.any?(
        parts,
        &(&1.part_number > up.part_count or &1.size != sealed_len(up, &1.part_number))
      ) ->
        terminal(user, vault, up, {:error, :bad_part_size})

      missing != [] ->
        {:error, {:missing_parts, missing}}

      true ->
        {:ok, up, Enum.sort_by(parts, & &1.part_number)}
    end
  end

  # `NoSuchUpload` with no marker: S3 completed it before a crash kept the
  # marker from being written, or it was aborted. The storage key is this
  # session's alone, so an object of the expected size there is ours.
  defp found_assembled(user, vault, up) do
    case Storage.adapter().head(up.storage_key) do
      {:ok, %{size_bytes: size, version_id: version}} ->
        if size == sealed_total(up) do
          {:ok, up} = Uploads.mark_assembled(user, vault, up, version)
          {:ok, up, :assembled}
        else
          terminal(user, vault, up, {:error, :bad_part_size})
        end

      {:error, :not_found} ->
        terminal(user, vault, up, {:error, :upload_gone})

      {:error, reason} ->
        Uploads.storage_error("direct head", up.storage_key, reason)
    end
  end

  # Every gate before S3 assembles anything (spec section 5 step 3, step
  # 2). An assembled session skips them: its bytes are already in S3, and
  # the commit's own gates decide.
  defp before_assembly(_user, _vault, _up, :assembled, _hash), do: :changed

  defp before_assembly(user, vault, up, _parts, hash) do
    with :ok <- terminal(user, vault, up, Uploads.quota(user, vault, up)),
         {:ok, dek} <- Crypto.get_dek(user),
         {:ok, path} <- Uploads.decrypt_path(up, dek),
         :ok <- Attachments.settle(user, vault, [path]) do
      existing = Attachments.fetch_existing(user, vault.id, up.path_hmac)

      if existing && Attachments.verified_state(existing) == false do
        terminal(user, vault, up, {:error, :direct_refused_unverified})
      else
        # The live row (pending or verified) already holds H: the session
        # completes onto it before S3 assembles a duplicate, so no version
        # is written and no job enqueued (its own job decides for both).
        case Attachments.identical_or_changed(existing, hash, path, up.mime_type) do
          {:ok, att} -> Uploads.adopt(user, vault, up, att)
          :changed -> :changed
        end
      end
    end
  end

  defp assemble(_user, _vault, up, :assembled), do: {:ok, up}

  defp assemble(user, vault, up, parts) do
    case up.storage_key
         |> Storage.adapter().complete_multipart_upload(up.s3_upload_id, parts)
         |> Storage.written_version() do
      {:ok, version} ->
        Uploads.mark_assembled(user, vault, up, version)

      # A concurrent complete of the same session got there first.
      {:error, :no_such_upload} ->
        with {:ok, up, :assembled} <- found_assembled(user, vault, up), do: {:ok, up}

      {:error, reason} ->
        Uploads.storage_error("direct complete", up.storage_key, reason)
    end
  end

  # The shared commit (`Uploads.commit/6` -> `Attachments.commit_row/8`),
  # as a client-sealed write: pending, its job in the same transaction, no
  # broadcast, and the read-back-failed refusal after `lock_seq!`.
  defp commit(user, vault, up, file_key, hash) do
    case Uploads.commit(user, vault, up, file_key, hash, []) do
      {:ok, att} ->
        :ok = complete_telemetry(up)
        {:ok, att}

      {:unchanged, att} ->
        Uploads.adopt(user, vault, up, att)

      {:error, {:storage_cap_reached, _, _}} = err ->
        terminal(user, vault, up, err)

      {:error, :direct_refused_unverified} = err ->
        terminal(user, vault, up, err)

      {:error, :rotation_in_progress} ->
        {:error, {:rotation_in_progress, true}}

      # Another complete of this session committed first.
      {:error, :not_found} = err ->
        case Uploads.fetch(user, vault, up.id, true) do
          {:ok, %Upload{completed_at: %DateTime{}} = done} -> Uploads.replayed(user, vault, done)
          _ -> err
        end

      {:error, _} = err ->
        err
    end
  end

  # Section 11's complete counter: plaintext and sealed bytes of each
  # committed session, by format and mime class only (no user, no path,
  # nothing per file).
  defp complete_telemetry(%Upload{} = up) do
    :telemetry.execute(
      [:engram, :attachments, :direct_complete],
      %{count: 1, plaintext_bytes: up.size_bytes, sealed_bytes: sealed_total(up)},
      %{format: up.format, mime_class: MimeWhitelist.mime_class(up.mime_type)}
    )
  end

  # A refusal no retry can change: the session and its storage go
  # (`Uploads.drop/3` aborts an unassembled multipart upload, so no object
  # version is written).
  defp terminal(_user, _vault, _up, :ok), do: :ok

  defp terminal(user, vault, up, {:error, _} = err) do
    :ok = Uploads.drop(user, vault, up)
    err
  end

  # ── Download targets ───────────────────────────────────────────────

  @doc """
  Where to download each of `paths` (or `ids`), at most #{@max_targets}
  (spec section 6). `opts[:formats]` lists the formats the client opens
  (default `[2]`). Per item, in order:

    * `{:ok, target}`: a v2 row, or a v3 row for a client listing 3 while
      `attachments_v3_direct_read` is on: `url` (a GET presigned for
      #{@url_ttl_s} s, pinned to the row's object version), `expires_at`,
      `file_key` (raw 32 bytes), the row (`att`) for its segment layout and
      metadata, and `fields`, the format's own target fields
      (`Format.target_fields/1` for v3: its sealed segment index, never its
      sealed size; none for v2);
    * `:via_server`: a v1 row, a v3 row the client cannot or may not open
      directly, or every item with the flag off;
    * `:retry`: a v3 row past this response's #{div(@max_index_bytes, 1024)} KiB of segment
      index; ask again;
    * `{:error, :not_found}`: no live row (deleted, foreign, unknown);
    * `{:error, {:unverified, att}}`: its read-back failed (410
      `blob_missing`, carrying H);
    * `{:error, :verify_pending}`: its read-back is still running;
    * `{:error, :blob_missing}` / `{:error, {:storage, _}}`.

  The version id comes from the row; a row whose version is not known to
  belong to its key (written before the column, or rewritten by an older
  release) gets one HEAD, and the answer is saved.
  """
  @spec download_targets(map(), map(), {:paths | :ids, [term()]} | term(), keyword()) ::
          {:ok, [term()]} | {:error, term()}
  def download_targets(user, vault, request, opts \\ [])

  def download_targets(user, vault, {kind, list}, opts) when kind in [:paths, :ids] do
    with :ok <- batch_size(list, @max_targets),
         :ok <- if(Enum.all?(list, &is_binary/1), do: :ok, else: {:error, {:invalid, kind}}),
         {:ok, formats} <- cast_formats(Keyword.get(opts, :formats)) do
      if enabled?() do
        user = Crypto.fresh_user(user)
        targets(user, vault, kind, list, 3 in formats and direct_read?())
      else
        {:ok, Enum.map(list, fn _ -> :via_server end)}
      end
    end
  end

  def download_targets(_user, _vault, _request, _opts), do: {:error, {:invalid, :paths}}

  # The formats a client opens: omitted is `[2]` (every shipped build).
  defp cast_formats(nil), do: {:ok, [2]}

  defp cast_formats(formats) when is_list(formats) do
    if Enum.all?(formats, &is_integer/1),
      do: {:ok, formats},
      else: {:error, {:invalid, :formats}}
  end

  defp cast_formats(_formats), do: {:error, {:invalid, :formats}}

  defp targets(user, vault, kind, list, v3?) do
    rows = live_rows(user, vault, kind, list)
    {routes, _index_bytes} = Enum.map_reduce(list, 0, &route(rows[key(kind, &1)], v3?, &2))

    # A user with no DEK has no rows: every item is a 404, not a 500.
    with {:ok, dek} <- if(rows == %{}, do: {:ok, nil}, else: Crypto.get_dek(user)) do
      results =
        routes
        |> Task.async_stream(&target(user, dek, &1),
          max_concurrency: @s3_concurrency,
          ordered: true,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      {:ok, results}
    end
  end

  # How an item is answered, before any S3 call or key unwrap. The format
  # comes from `Format` (an unknown one raises: fail closed). A v3 row is a
  # direct target only for a client that opens v3 with the read flag on,
  # and only while this response's segment index stays within
  # #{div(@max_index_bytes, 1024)} KiB as served; a later one answers `:retry`. Rows that will
  # not be served (pending, failed) carry no index and cost nothing.
  defp route(nil, _v3?, used), do: {{:error, :not_found}, used}

  defp route(%Attachment{} = att, v3?, used) do
    case Format.version!(att) do
      2 -> {{:direct, att}, used}
      3 when v3? -> index_budget(att, used)
      _other -> {:via_server, used}
    end
  end

  defp index_budget(att, used) do
    n =
      if Attachments.verified_state(att) == true,
        do: att.segment_index |> byte_size() |> base64_len(),
        else: 0

    if used + n > @max_index_bytes, do: {:retry, used}, else: {{:direct, att}, used + n}
  end

  defp base64_len(n), do: div(n + 2, 3) * 4

  defp key(:paths, path), do: PathSanitizer.sanitize(path)

  defp key(:ids, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  # The live rows the items name, keyed by path (as shown, after a folder
  # moved without a cascade) or by id. One query.
  defp live_rows(user, vault, :paths, paths) do
    paths = paths |> Enum.map(&PathSanitizer.sanitize/1) |> Enum.uniq()

    # No filter key: a user with no DEK, so no rows.
    case Crypto.dek_filter_key(user) do
      {:ok, filter_key} ->
        named? = Location.named?(user.id, vault.id)
        where = Location.at_any(filter_key, vault.id, paths, named?)
        user |> fetch_rows(vault, where) |> Map.new(&{&1.path, &1})

      _ ->
        %{}
    end
  end

  defp live_rows(user, vault, :ids, ids) do
    case for id <- ids, {:ok, id} <- [Ecto.UUID.cast(id)], uniq: true, do: id do
      [] -> %{}
      ids -> user |> fetch_rows(vault, dynamic([a], a.id in ^ids)) |> Map.new(&{&1.id, &1})
    end
  end

  defp fetch_rows(user, vault, where) do
    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(from(a in Attachments.scoped_live(user, vault), where: ^where))
      end)

    shown = Location.shown_paths(user, rows)

    for row <- rows, {:ok, att} <- [Crypto.maybe_decrypt_attachment_fields(row, user)] do
      %{att | path: Map.get(shown, att.id, att.path)}
    end
  end

  defp target(user, dek, {:direct, %Attachment{} = att}) do
    case Attachments.verified_state(att) do
      false ->
        {:error, {:unverified, att}}

      nil ->
        {:error, :verify_pending}

      true ->
        with {:ok, file_key} <- unwrap(att, dek),
             {:ok, version} <- version(user, att) do
          {:ok,
           %{
             att: %{att | storage_version_id: version},
             fields: Format.target_fields(att),
             file_key: file_key,
             url:
               Storage.adapter().sign_url(att.storage_key, ttl: @url_ttl_s, version_id: version),
             expires_at: DateTime.add(DateTime.utc_now(:second), @url_ttl_s)
           }}
        end
    end
  end

  defp target(_user, _dek, answer), do: answer

  defp unwrap(att, dek) do
    case SegmentedCipher.unwrap_key(att.wrapped_file_key, att.file_key_nonce, dek, att.id) do
      {:ok, key} -> {:ok, key}
      :error -> {:error, :decrypt_failed}
    end
  end

  # The pinned version: the row's own when it is known to be this key's,
  # else one HEAD, saved fenced on the key (no seq: nothing a client sees
  # changed). A store without versions answers nil: an unpinned GET.
  defp version(user, att) do
    case Attachments.pinned_version(att) do
      v when is_binary(v) ->
        {:ok, v}

      nil ->
        case Storage.adapter().head(att.storage_key) do
          {:ok, %{version_id: v}} ->
            :ok = save_version(user, att, v)
            {:ok, v}

          {:error, :not_found} ->
            {:error, :blob_missing}

          {:error, reason} ->
            Uploads.storage_error("direct download head", att.storage_key, reason)
        end
    end
  end

  defp save_version(user, att, version) do
    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.update_all(
          from(a in Attachments.scoped(user, att.vault_id),
            where: a.id == ^att.id and a.storage_key == ^att.storage_key
          ),
          set: [storage_version_id: version, storage_key_fp: Attachments.key_fp(att.storage_key)]
        )
      end)

    :ok
  end
end
