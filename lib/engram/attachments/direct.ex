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

  Staged (MCP) uploads (spec `docs/superpowers/specs/2026-12-18-mcp-direct-uploads.md`):
  `start/4` with `seal: :server` opens one session whose agent PUTs
  plaintext parts (8 MiB, each pinned to its length and SHA-256) into the
  private staging bucket (`Storage.staging_opts/0`), `part_urls/5` with
  `:staged` signs more, and `complete_staged/3` reads ListParts, seals the
  per-part SHA-256 values under a server file key, captures the
  compare-and-set base under the path lock and enqueues
  `Engram.Workers.SealAttachment`, which seals v3 (`Engram.Attachments.Seal`).
  Off with the `mcp_staged_uploads` flag, the v3 or direct flag, or no
  staging bucket (`staged_enabled?/0`).

  Presigned URLs and file keys are bearer secrets: they leave only in the
  success bodies (sent `Cache-Control: no-store` by the controller), never
  in an error, a log line or telemetry.
  """

  import Ecto.Query
  import Engram.Attachments.Uploads, only: [is_plan_cap: 1]

  alias Engram.Attachments
  alias Engram.Attachments.Attachment
  alias Engram.Attachments.Format
  alias Engram.Attachments.Location
  alias Engram.Attachments.Seal
  alias Engram.Attachments.SegmentedCipher
  alias Engram.Attachments.Upload
  alias Engram.Attachments.UploadLinks
  alias Engram.Attachments.Uploads
  alias Engram.Attachments.VerifyLane
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Crypto.RotationGate
  alias Engram.Crypto.RotationLock
  alias Engram.Native
  alias Engram.Notes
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
  # Staged (MCP) uploads (spec 2026-12-18 section 4). Part URLs per start or
  # part-urls call (256 MiB of plaintext: an agent reads parts from disk, so
  # the bound is only URL lifetime), and the session's age limit: the
  # staging bucket's 1-day lifecycle counts from start, so 12 h leaves the
  # seal at least 12 h.
  @max_staged_urls 32
  @staged_max_age_s 12 * 3600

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

  @doc "Part URLs per staged start or part-urls call."
  def max_staged_urls, do: @max_staged_urls

  @doc "Seconds a staged session may stay open (part URLs and complete refused after)."
  def staged_max_age_seconds, do: @staged_max_age_s

  @doc """
  Whether staged (MCP) uploads may start: the `mcp_staged_uploads` flag
  (default off), a store that presigns multipart parts, and a configured
  staging bucket (`STORAGE_STAGING_BUCKET`; unset on self-host). Off, open
  staged sessions still complete and seal.
  """
  @spec staged_enabled?() :: boolean()
  def staged_enabled? do
    ServiceConfig.get(:mcp_staged_uploads, false) == true and Storage.staging_bucket() != nil and
      supported?()
  end

  @doc """
  Whether the MCP upload tool offers staged uploads: `staged_enabled?/0`
  plus the direct and v3 write flags a staged start also needs, so the tool
  never offers a route that would answer `staged_unavailable/disabled`.
  """
  @spec staged_offered?() :: boolean()
  def staged_offered?, do: staged_enabled?() and enabled?() and v3_enabled?()

  @doc """
  The largest file a staged start accepts for `user`: the hourly v3 budget
  (one file can never exceed it), or the plan's file cap when lower.
  """
  @spec staged_max_bytes(map()) :: pos_integer()
  def staged_max_bytes(user) do
    case Engram.Billing.cap(user, :max_file_bytes) do
      n when is_integer(n) and n < @v3_hourly_plaintext_bytes -> n
      _ -> @v3_hourly_plaintext_bytes
    end
  end

  @doc """
  The smallest file a staged start accepts: 1 byte, so agent bytes of every
  size skip the web server (owner decision 2026-12-24, over spec decision
  E5). An empty file has no bytes to upload and takes the single request.
  """
  # No @spec: literal body (dialyzer overspecs), as `Envelope.tag_bytes/0`.
  def staged_min_bytes, do: 1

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
      off, `:direct_refused_unverified`, `:note_path` (a file at a
      note's path), a plan or quota refusal,
      `:bad_segment_plan`, `{:format_unsupported, why}` for a new v3 file
      the write flag, the verify lane or the hourly budget refuses, ...).

  `{:error, reason}` refuses the whole call (`:too_many_files`,
  `:batch_too_large`, `:rotation_in_progress`, `:rotation_draining`,
  `:multipart_unsupported`, `:attachments_disabled`). Every file passes
  the shared plan gate (`Attachments.plan_gate/2`), derived from `user`.

  `client_upload_id` (a client UUIDv4) becomes the session id, because the
  segments' AAD binds it and the client seals before it can PUT; the
  storage key is always a fresh server UUID. A retry with the same id, path,
  size, key, format and (v3) `sealed_lens` returns the same session, never
  charged against or refused by the v3 budget; any other reuse is
  `:upload_id_conflict`.
  """
  @spec start(map(), map(), [map()], keyword()) :: {:ok, [term()]} | {:error, term()}
  def start(user, vault, items, opts \\ []) when is_list(items) do
    staged? = opts[:seal] == :server

    with :ok <- Attachments.attachments_feature(user),
         :ok <- batch_size(items, if(staged?, do: 1, else: @max_files)),
         :ok <- sealed_lens_bound(items) do
      parsed = mark_duplicates(Enum.map(items, &cast_start(&1, staged?)))

      with :ok <- sealed_bound(for {:ok, r} <- parsed, do: {r, Enum.with_index(r.sums, 1)}),
           :ok <- v3_plain_bound(parsed) do
        cond do
          staged? and not (staged_enabled?() and enabled?()) ->
            {:ok, Enum.map(parsed, &refused(&1, {:staged_unavailable, :disabled}))}

          enabled?() ->
            start_enabled(user, vault, parsed, opts)

          true ->
            {:ok, Enum.map(parsed, &refused(&1, :via_server))}
        end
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
    link = opts[:link]

    with :ok <- Attachments.rotation_gate(user),
         :ok <- not_draining(user),
         {:ok, user} <- Crypto.ensure_user_dek(user),
         # Before any key is derived; re-checked at the insert.
         dek_version = RotationGate.dek_version(user.id),
         {:ok, filter_key} <- Crypto.dek_filter_key(user),
         {:ok, dek} <- Crypto.get_dek(user),
         {:ok, scope} <- link_scope(user, link) do
      checked = Enum.map(parsed, &precheck(&1, user, filter_key, scope))
      valid = for {:ok, r} <- checked, do: r

      with :ok <- Attachments.settle(user, vault, valid |> Enum.map(& &1.path) |> Enum.uniq()) do
        existing =
          Attachments.fetch_existing_many(user, vault.id, Enum.map(valid, & &1.path_hmac))

        sessions = sessions_by_id(user, vault, Enum.map(valid, & &1.id), link)

        classified =
          checked
          |> Enum.map(fn
            {:ok, r} ->
              classify(user, vault, dek, r, sessions[r.id], existing[r.path_hmac], link)

            err ->
              err
          end)
          |> admit_v3()

        with {:ok, results} <- open_new(user, vault, {dek, dek_version, link}, classified) do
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
  # The lane is read (from this node's cache) only when a new v3 file asks. A
  # small staged file never enters it (`Seal.job/1`): its own queue answers,
  # and not draining it is `:sealing_busy`, retry later. It is not sent to the
  # server route: that would carry the bytes.
  defp admit_v3(classified) do
    if Enum.any?(classified, &match?({:new, %{format: 3}}, &1)) do
      enabled? = v3_enabled?()
      behind? = VerifyLane.behind?()
      small_behind? = VerifyLane.small_behind?()

      Enum.map(classified, fn
        {:new, %{format: 3} = r} = new ->
          cond do
            not enabled? -> {:error, {:format_unsupported, :flag}}
            own_lane?(r) and small_behind? -> {:error, :sealing_busy}
            behind? and not own_lane?(r) -> {:error, {:format_unsupported, :backpressure}}
            true -> new
          end

        other ->
          other
      end)
    else
      classified
    end
  end

  defp own_lane?(%{server_seal: true, size_bytes: size}), do: Uploads.small_staged?(size)
  defp own_lane?(_r), do: false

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
              result: start_result(result),
              kind: if(r[:server_seal], do: :staged, else: :client)
            }
          )

        _err, _result ->
          :ok
      end)

    :ok
  end

  defp start_result({:error, {:format_unsupported, why}}), do: why
  defp start_result({:error, :sealing_busy}), do: :backpressure
  defp start_result({:error, _}), do: :refused
  defp start_result(_ok), do: :ok

  # One item's request fields, cast and decoded; nothing touches the DB.
  # A staged item (`staged?`) sends no file key (the server generates it),
  # no format and an optional `client_upload_id` (the replay key).
  defp cast_start(%{} = item, true) do
    keys = Map.keys(@start_types)

    with :ok <- mtime_in_range(item),
         {:ok, req} <-
           {%{}, @start_types}
           |> Ecto.Changeset.cast(item, keys)
           |> Ecto.Changeset.validate_required([:path, :size_bytes])
           |> Ecto.Changeset.validate_number(:size_bytes, greater_than_or_equal_to: 0)
           |> Engram.FileTime.validate(:mtime)
           |> Ecto.Changeset.apply_action(:insert),
         path = PathSanitizer.sanitize(req.path),
         :ok <- PathSanitizer.check(path),
         :ok <- if(req[:file_key], do: {:error, {:invalid, :file_key}}, else: :ok),
         :ok <- if(id = req[:client_upload_id], do: uuid_v4(id), else: :ok),
         {:ok, sums} <- decode_sums(req[:part_sha256] || []),
         {:ok, part_size, count} <- layout(req.size_bytes),
         {:ok, shape} <- staged_shape(req, sums, part_size, count) do
      {:ok,
       Map.merge(
         %{
           id: req[:client_upload_id] || Ecto.UUID.generate(),
           path: path,
           size_bytes: req.size_bytes,
           mime_type: req[:mime_type],
           mtime: req[:mtime],
           file_key: SegmentedCipher.new_file_key(),
           sums: sums
         },
         shape
       )}
    else
      {:error, %Ecto.Changeset{errors: [{field, _} | _]}} -> {:error, {:invalid, field}}
      {:error, _} = err -> err
    end
  end

  defp cast_start(%{} = item, false) do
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

  defp cast_start(_item, _staged?), do: {:error, {:invalid, :upload}}

  # A staged file: format 3 sealed by the server, plaintext parts of
  # `part_size` (the digest chunks), digests for at most #{@max_staged_urls}
  # of them. An empty file is refused (`staged_min_bytes/0`), and so is one
  # past the hourly v3 budget, which it could never fit.
  defp staged_shape(req, sums, part_size, count) do
    cond do
      req[:sealed_lens] != nil -> {:error, {:invalid, :sealed_lens}}
      req[:format] not in [nil, 3] -> {:error, {:invalid, :format}}
      length(sums) > count -> {:error, {:invalid, :part_sha256}}
      req.size_bytes < staged_min_bytes() -> {:error, :use_single_request}
      req.size_bytes > @v3_hourly_plaintext_bytes -> {:error, {:staged_unavailable, :too_large}}
      true -> {:ok, %{format: 3, server_seal: true, part_size: part_size, part_count: count}}
    end
  end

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

  # The per-file plan gates: the shared plan gate (derived from `user`,
  # never from the caller, so it fails closed), blocklist, size; then an
  # upload link's folder, which only narrows them.
  defp precheck({:ok, r}, user, filter_key, scope) do
    mime = r.mime_type || MimeWhitelist.detect_mime(r.path)

    with :ok <- Attachments.plan_gate(user, mime),
         :ok <- MimeWhitelist.check(mime, r.path),
         :ok <- Attachments.note_path_gate(r.path),
         :ok <- Attachments.validate_size(r.size_bytes, user),
         :ok <- in_link_folder(scope, r.path) do
      {:ok, Map.merge(r, %{mime_type: mime, path_hmac: Crypto.hmac_field(filter_key, r.path)})}
    end
  end

  defp precheck(err, _user, _filter_key, _scope), do: err

  # An upload link's decrypted folder, or none (`:all`).
  defp link_scope(_user, nil), do: {:ok, :all}

  defp link_scope(user, link) do
    with {:ok, folder} <- UploadLinks.folder(user, link), do: {:ok, {:folder, folder}}
  end

  defp in_link_folder(:all, _path), do: :ok

  defp in_link_folder({:folder, folder}, path) do
    if PathSanitizer.under?(path, folder), do: :ok, else: {:error, :outside_link_folder}
  end

  defp sessions_by_id(_user, _vault, [], _link), do: %{}

  defp sessions_by_id(user, vault, ids, link) do
    {:ok, rows} =
      Repo.with_tenant(user.id, fn ->
        Repo.all(from(u in owned(user, vault, link), where: u.id in ^Enum.uniq(ids)))
      end)

    Map.new(rows, &{&1.id, &1})
  end

  # Sessions a credential may see (spec 2026-12-18 section 4.5): an upload
  # link only its own; any other credential only those no link opened. A
  # link session cannot finish one the web app opened, or the reverse.
  defp owned(user, vault, nil),
    do: from(u in Uploads.scoped(user, vault), where: is_nil(u.upload_link_id))

  defp owned(user, vault, %{id: link_id}),
    do: from(u in Uploads.scoped(user, vault), where: u.upload_link_id == ^link_id)

  # A retried id answers from its session; a path whose live row failed its
  # read-back is refused (spec section 4: it heals through the server route
  # only); with an upload link, a path holding a live file is refused
  # `:exists` (a link never overwrites); anything else is a new session.
  defp classify(user, vault, dek, r, %Upload{} = up, _existing, _link),
    do: replay(user, vault, dek, up, r)

  defp classify(_user, _vault, _dek, r, nil, existing, link) do
    cond do
      existing && Attachments.verified_state(existing) == false ->
        {:error, :direct_refused_unverified}

      existing && link ->
        {:error, :exists}

      true ->
        {:new, Map.put(r, :existing, existing)}
    end
  end

  # Same id, path, size, format, key (compared after unwrapping, in
  # constant time) and, for v3, sealed lengths (read back from the sealed
  # index under that key; never stored in clear): the same session. Never a
  # URL once S3 assembled or the session committed: its key may now be the
  # live row's object. A v3 retry answers its stored plan; like every
  # retry it is never charged against, or refused by, the v3 budget.
  # A staged retry (spec 2026-12-18 section 4): the server made the key, so
  # same id, path, size and part count on a staged session is the same
  # session, never a new key. Open: fresh URLs for the digests sent; past
  # complete: its status; committed: its row.
  defp replay(user, vault, _dek, %Upload{} = up, %{server_seal: true} = r) do
    if up.server_seal and up.path_hmac == r.path_hmac and up.size_bytes == r.size_bytes and
         up.part_count == r.part_count do
      cond do
        up.completed_at ->
          case Uploads.committed(user, vault, up) do
            {:ok, att} -> {:committed, att}
            {:error, _} = err -> err
          end

        up.sealing_at || up.superseded_at || up.seal_error ->
          {:staged, Uploads.staged_status(up)}

        true ->
          with :ok <- young?(up),
               :ok <- touch(user, vault, up),
               do: {:ok, session(up, r.sums)}
      end
    else
      {:error, :upload_id_conflict}
    end
  end

  defp replay(user, vault, dek, %Upload{} = up, r) do
    if up.direct and not up.server_seal and up.path_hmac == r.path_hmac and
         up.size_bytes == r.size_bytes and up.format == r.format and same_key?(dek, up, r) do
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
    new = for {:new, r} <- classified, do: r
    no_folder = Attachments.past_folder_cap(user, vault, Enum.map(new, & &1.path))
    {past, new} = Enum.split_with(new, &Map.has_key?(no_folder, &1.path))
    {fit, refusals} = capacity(user, new)
    refusals = Enum.into(past, refusals, &{&1.id, {:error, no_folder[&1.path]}})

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
      {:ok, results, opened} ->
        abort_unless(ready, &MapSet.member?(opened, &1.id))

        {:ok,
         Enum.map(classified, fn
           {:new, r} -> refusals[r.id] || failed[r.id] || results[r.id]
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
  # A staged file counts under the server route's cap (4, `Uploads`), not
  # the client-sealed one (spec 2026-12-18 section 7); one the single
  # request could carry has its own, larger cap.
  defp capacity(user, candidates) do
    %{pending_bytes: pending, v3_hour_bytes: v3_hour} =
      open = Uploads.open_sessions(user, v3_hour: true)

    counts = %{client: open.direct, staged: open.server, staged_small: open.staged_small}

    quota = quota_state(user)

    {fit, refusals, _acc} =
      Enum.reduce(
        candidates,
        {[], %{}, {counts, pending, v3_hour}},
        fn r,
           {fit, refusals,
            {counts, bytes, v3} =
              acc} ->
          delta = r.size_bytes - if(r.existing, do: r.existing.size_bytes, else: 0)
          v3_delta = if r.format == 3, do: r.size_bytes, else: 0
          {kind, cap} = open_cap(r)

          cond do
            counts[kind] >= cap ->
              {fit, Map.put(refusals, r.id, {:error, :too_many_uploads}), acc}

            over_quota?(quota, bytes + delta) ->
              {fit, Map.put(refusals, r.id, {:error, quota_refusal(quota)}), acc}

            v3 + v3_delta > @v3_hourly_plaintext_bytes ->
              {fit, Map.put(refusals, r.id, {:error, {:format_unsupported, :budget}}), acc}

            true ->
              {[r | fit], refusals,
               {Map.update!(counts, kind, &(&1 + 1)), bytes + delta, v3 + v3_delta}}
          end
        end
      )

    {Enum.reverse(fit), refusals}
  end

  defp open_cap(%{server_seal: true, size_bytes: size}) do
    if Uploads.small_staged?(size),
      do: {:staged_small, Uploads.max_small_staged_sessions()},
      else: {:staged, Uploads.max_open_sessions()}
  end

  defp open_cap(_r), do: {:client, @max_open}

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
  # A staged file's multipart upload is in the staging bucket, on
  # `<user_id>/<upload_id>`.
  defp create_multipart(user, _vault, %{server_seal: true} = r) do
    key = Storage.staging_key(user.id, r.id)
    r = Map.merge(r, %{storage_key: key, staging_key: key})

    case Storage.adapter().start_multipart(key, [checksum: :sha256] ++ Storage.staging_opts()) do
      {:ok, s3_id} -> {:ok, Map.put(r, :s3_upload_id, s3_id)}
      {:error, reason} -> {:error, r, Uploads.storage_error("staged start", key, reason)}
    end
  end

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
  # not inserted, and answers `:upload_id_conflict`. An id this user already
  # has a session for (a retry that overtook its own first start) is answered
  # from that session before anything is charged.
  # `{:ok, results by id, ids of the sessions opened here}`.
  defp insert_sessions(_user, _vault, _keys, []), do: {:ok, %{}, MapSet.new()}

  defp insert_sessions(user, vault, {dek, dek_version, link}, rs) do
    Repo.with_tenant(user.id, fn ->
      :ok = Uploads.lock_starts!(user)

      with :ok <- Attachments.rotation_gate(user, dek_version),
           :ok <- not_draining(user) do
        replayed = replay_opened(user, vault, dek, link, rs)
        {fit, refusals} = capacity(user, Enum.reject(rs, &is_map_key(replayed, &1.id)))
        {fit, refusals} = reserve_link(link, fit, refusals)
        rows = Enum.map(fit, &session_row(user, vault, {dek, dek_version, link}, &1))
        {_n, inserted} = Repo.insert_all(Upload, rows, on_conflict: :nothing, returning: true)
        by_id = Map.new(inserted, &{&1.id, &1})

        results =
          Map.new(rs, fn r ->
            result =
              case by_id[r.id] do
                %Upload{} = up -> {:ok, session(up, r.sums)}
                nil -> replayed[r.id] || refusals[r.id] || {:error, :upload_id_conflict}
              end

            {r.id, result}
          end)

        {:ok, {results, MapSet.new(Map.keys(by_id))}}
      end
    end)
    |> case do
      {:ok, {:ok, {results, opened}}} -> {:ok, results, opened}
      {:ok, {:error, _} = err} -> err
      {:error, _} = err -> err
    end
  end

  # Under the start lock: what the ids opened since `classify/7` read them
  # answer. Another vault's or credential's session is a conflict.
  defp replay_opened(user, vault, dek, link, rs) do
    by_id = Map.new(rs, &{&1.id, &1})

    from(u in Upload, where: u.user_id == ^user.id and u.id in ^Map.keys(by_id))
    |> Repo.all()
    |> Map.new(fn up ->
      if up.vault_id == vault.id and owns?(up, link) == :ok,
        do: {up.id, replay(user, vault, dek, up, by_id[up.id])},
        else: {up.id, {:error, :upload_id_conflict}}
    end)
  end

  # An upload link's counters, per file in request order, under the same
  # transaction as the insert: one row lock and one update for the whole
  # batch (`UploadLinks.reserve/2`).
  defp reserve_link(nil, fit, refusals), do: {fit, refusals}

  defp reserve_link(link, fit, refusals) do
    {kept, refusals} =
      fit
      |> Enum.zip(UploadLinks.reserve(link, Enum.map(fit, & &1.size_bytes)))
      |> Enum.reduce({[], refusals}, fn
        {r, :ok}, {kept, refusals} -> {[r | kept], refusals}
        {r, {:error, _} = err}, {kept, refusals} -> {kept, Map.put(refusals, r.id, err)}
      end)

    {Enum.reverse(kept), refusals}
  end

  defp session_row(user, vault, {dek, dek_version, link}, req) do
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
      direct: true,
      upload_link_id: link && link.id,
      no_replace: link != nil
    }

    %Upload{id: req.id}
    |> Upload.changeset(Map.merge(attrs, format_fields))
    |> Ecto.Changeset.apply_action!(:insert)
    |> Map.take(Upload.__schema__(:fields))
    |> Map.merge(%{inserted_at: now, updated_at: now})
  end

  # A staged session: format 3 with no plan, index or sealed size until the
  # seal job writes the sealed object; `staging_key` marks its plaintext.
  defp format_fields(%{server_seal: true} = req),
    do: %{format: 3, part_size: req.part_size, server_seal: true, staging_key: req.staging_key}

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

  @doc false
  # The plan as stored: per part, its last segment and sealed length (u32
  # each). The first segment is the previous part's last + 1. The seal job
  # (`Seal`) stores its streamed plan through this too: one encoding.
  def encode_plan(parts),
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
    for r <- rs,
        not keep?.(r),
        do: _ = Uploads.abort_storage(r.storage_key, r.s3_upload_id, staging_opts_for(r))

    :ok
  end

  # The staging bucket for a staged session's storage calls, else the
  # attachments bucket.
  defp staging_opts_for(%{server_seal: true}), do: Storage.staging_opts()
  defp staging_opts_for(_r), do: []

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
  @spec part_urls(map(), map(), term(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def part_urls(user, vault, upload_id, parts, opts \\ []) do
    staged? = Keyword.get(opts, :kind, :client) == :staged

    with {:ok, up} <- Uploads.fetch(user, vault, upload_id, true),
         :ok <- if(up.server_seal == staged?, do: :ok, else: {:error, :not_found}),
         :ok <- owns?(up, opts[:link]),
         :ok <- open?(up),
         :ok <- young?(up),
         {:ok, numbered} <- cast_parts(parts, up),
         :ok <- sealed_bound([{up, numbered}]),
         :ok <- touch(user, vault, up) do
      {:ok, presigned(up, numbered)}
    end
  end

  # The `owned/3` rule for one fetched session: another credential's session
  # is not found.
  defp owns?(%Upload{upload_link_id: nil}, nil), do: :ok
  defp owns?(%Upload{upload_link_id: id}, %{id: id}), do: :ok
  defp owns?(%Upload{}, _link), do: {:error, :not_found}

  defp open?(%Upload{
         completed_at: nil,
         assembled_at: nil,
         sealing_at: nil,
         superseded_at: nil,
         seal_error: nil
       }),
       do: :ok

  defp open?(%Upload{} = up),
    do: {:error, {:not_open, up.assembled_at != nil or up.sealing_at != nil}}

  defp young?(%Upload{inserted_at: at} = up) do
    max = if up.server_seal, do: @staged_max_age_s, else: @max_session_age_s

    if DateTime.diff(DateTime.utc_now(), at, :second) > max,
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
  defp session(%Upload{server_seal: true} = up, sums),
    do: presigned(up, Enum.with_index(sums, 1))

  defp session(%Upload{format: 3} = up, _sums),
    do: %{upload_id: up.id, format: 3, part_count: up.part_count, parts: plan_parts(up)}

  defp session(%Upload{} = up, sums), do: presigned(up, Enum.with_index(sums, 1))

  # One UploadPart URL per `{sha256, n}`, with that part's ciphertext SHA-256
  # and its exact sealed length signed in: S3 refuses any other body, so a
  # client cannot declare 1 KB and store 5 GiB (spec section 5 step 2).
  # A staged session's parts are plaintext of `part_size` (v2's stride with
  # no overhead), so it answers the v2 shape. Before the v3 clause, which
  # would match it (format 3) with no plan.
  defp presigned(%Upload{server_seal: true} = up, numbered) do
    %{
      upload_id: up.id,
      part_size: up.part_size,
      part_count: up.part_count,
      expires_at: DateTime.add(DateTime.utc_now(:second), @url_ttl_s),
      urls: Enum.map(numbered, fn {sum, n} -> %{n: n, url: part_url(up, n, sum)} end)
    }
  end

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

  # One part's UploadPart PUT, pinned to its key, number, MPU id, stored
  # length and SHA-256. A staged session's goes to the staging bucket (the
  # only presign the app ever makes there; `test/lint` holds it to that).
  defp part_url(%Upload{} = up, n, sum) do
    Storage.adapter().sign_url(
      up.storage_key,
      [
        ttl: @url_ttl_s,
        method: :put,
        query: [{"partNumber", Integer.to_string(n)}, {"uploadId", up.s3_upload_id}],
        headers: [
          {"content-length", Integer.to_string(sealed_len(up, n))},
          {"x-amz-checksum-sha256", Base.encode64(sum)}
        ]
      ] ++ staging_opts_for(up)
    )
  end

  # Part n's exact stored length: staged, plaintext from the stride (v2's
  # with no overhead; before the v3 clause, which would match a staged
  # session with no plan and raise); v3 from the plan; v2 from the stride.
  defp sealed_len(%{server_seal: true, size_bytes: size, part_size: ps}, n),
    do: size |> Format.v2_stride_range(ps, n - 1) |> elem(2)

  defp sealed_len(%{format: 3, part_plan: plan}, n) do
    skip = (n - 1) * @plan_entry
    <<_::binary-size(^skip), _last::32, len::32, _::binary>> = plan
    len
  end

  defp sealed_len(%{size_bytes: size, part_size: ps}, n),
    do: size |> Format.v2_stride_range(ps, n - 1) |> elem(1)

  defp sealed_total(%Upload{server_seal: true, size_bytes: size}), do: size
  defp sealed_total(%Upload{format: 3, sealed_size: sealed_size}), do: sealed_size

  defp sealed_total(%Upload{part_count: count} = up) do
    {offset, len, _plain} = Format.v2_stride_range(up.size_bytes, up.part_size, count - 1)
    offset + len
  end

  # `[{item, [{sha256, n}]}]`: the sealed bytes those parts hold.
  # A staged item is bounded by URL count instead (#{@max_staged_urls} per call).
  defp sealed_bound(entries) do
    {staged, client} =
      Enum.split_with(entries, fn {item, _} -> Map.get(item, :server_seal) == true end)

    total =
      Enum.reduce(client, 0, fn {item, numbered}, acc ->
        Enum.reduce(numbered, acc, fn {_sum, n}, acc -> acc + sealed_len(item, n) end)
      end)

    urls = Enum.reduce(staged, 0, fn {_item, numbered}, acc -> acc + length(numbered) end)

    if total > @max_sealed_bytes or urls > @max_staged_urls,
      do: {:error, :batch_too_large},
      else: :ok
  end

  defp batch_size(items, max) when is_list(items) and items != [] and length(items) <= max,
    do: :ok

  defp batch_size(items, _max) when is_list(items) and items != [], do: {:error, :too_many_files}
  defp batch_size(_items, _max), do: {:error, {:invalid, :uploads}}

  # ── Complete ───────────────────────────────────────────────────────

  @doc """
  Completes client-sealed sessions (spec section 5 step 3): `items` is
  `[%{"upload_id" => id, "plaintext_digest" => base64}]`, each with an
  optional `"base_hash"`, at most #{@max_files} per call and #{@max_complete_parts} parts in total
  (`:too_many_parts`, before any S3 call).

  Per upload, in order: `ListParts` (every part present and exactly its
  sealed length; for v3 the plan's P parts and lengths, spec 2026-12-16
  section 5), every commit gate before S3 assembles (quota, the
  rotation gate, a live row whose read-back failed, then the identical
  check, which completes the session onto a live row already holding these
  bytes and aborts the multipart upload, then a stale `base_hash`),
  `CompleteMultipartUpload` with
  each part's checksum, the `assembled_at` marker, and the shared row
  commit, pending its read-back. A session S3 already assembled goes
  straight to the commit.

  `{:ok, results}`, one per item: `{:ok, att}` (`att.verified` nil while
  its read-back runs) or `{:error, reason}`. Terminal refusals drop the
  session (`{:storage_cap_reached, _, _}`, `:direct_refused_unverified`,
  `:bad_part_size`, `:upload_gone`); retryable ones keep it
  (`{:missing_parts, ns}`, `{:rotation_in_progress, assembled?}`,
  `{:storage, _}`, `{:stale_base, live}`). A replayed complete of a committed session returns its
  row, or `:upload_superseded` once a later write replaced it: unlike
  `:not_found` (no session, e.g. one a terminal refusal dropped), that one
  proves these bytes were committed.

  `"base_hash"` is the compare-and-swap guard of `Attachments.commit_row/8`
  (Engram-obsidian#662): the `content_hash` the upload was made from. It is
  checked before S3 assembles, and again under the path lock, which decides.
  A live row on another hash refuses `{:stale_base, live}`, unless it holds
  the uploaded bytes: that is this upload's own earlier attempt. Absent, null
  or empty, the last write wins.
  """
  @spec complete(map(), map(), term(), keyword()) :: {:ok, [term()]} | {:error, term()}
  def complete(user, vault, items, opts \\ []) do
    with :ok <- batch_size(items, @max_files) do
      reqs = Enum.map(items, &cast_complete/1)
      sessions = sessions_by_id(user, vault, for({:ok, {id, _, _}} <- reqs, do: id), opts[:link])
      direct = Map.filter(sessions, fn {_id, up} -> up.direct and not up.server_seal end)

      with :ok <- parts_bound(direct) do
        user = Crypto.fresh_user(user)

        results =
          reqs
          |> Task.async_stream(
            fn
              {:ok, {id, digest, base}} ->
                case direct[id] do
                  %Upload{} = up -> complete_one(user, vault, up, digest, base)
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

  defp cast_complete(%{"upload_id" => id, "plaintext_digest" => digest} = item)
       when is_binary(id) and is_binary(digest) do
    with {:ok, id} <- cast_uuid(id),
         {:ok, digest} <- decode32(digest, :plaintext_digest),
         do: {:ok, {id, digest, Notes.put_base_hash_opt([], item)}}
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

  defp complete_one(user, vault, %Upload{completed_at: %DateTime{}} = up, _digest, _base),
    do: Uploads.replayed(user, vault, up)

  # `base`: `[]` or `[base_hash: hash]` (`Notes.put_base_hash_opt/2`).
  defp complete_one(user, vault, %Upload{} = up, digest, base) do
    # A no-replace session has no base: a taken path is `:exists`, never a conflict.
    base = if up.no_replace, do: [], else: base

    result =
      with :ok <- rotation_gate(user, up),
           {:ok, up, parts} <- stored_parts(user, vault, up),
           {:ok, file_key} <- Uploads.file_key(user, up, up.attachment_id),
           {:ok, hash} <- claimed_hash(user, digest),
           :changed <- before_assembly(user, vault, up, parts, hash, base),
           {:ok, up} <- assemble(user, vault, up, parts) do
        commit(user, vault, up, file_key, hash, base)
      end

    # The first attempt of a retried complete may commit while this one runs:
    # this upload is then done, whatever this attempt met. Only for a client
    # that sends a base: the others keep the answers they were built for.
    case result do
      {:error, _} = err when base != [] -> Uploads.lost_race(user, vault, up.id, err, true)
      result -> result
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
    case list_parts(up, nil, [], div(up.part_count - 1, @list_page) + 1, []) do
      {:ok, parts} -> check_parts(user, vault, up, parts)
      {:error, :no_such_upload} -> found_assembled(user, vault, up)
      {:error, reason} -> Uploads.storage_error("direct list parts", up.storage_key, reason)
    end
  end

  defp list_parts(up, marker, acc, pages_left, opts) do
    case Storage.adapter().list_parts(up.storage_key, up.s3_upload_id, [marker: marker] ++ opts) do
      {:ok, parts, next} when is_integer(next) and pages_left > 1 ->
        list_parts(up, next, [parts | acc], pages_left - 1, opts)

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
  defp before_assembly(user, vault, up, parts, hash, base \\ [])

  defp before_assembly(_user, _vault, _up, :assembled, _hash, _base), do: :changed

  defp before_assembly(user, vault, up, _parts, hash, base) do
    with :ok <- plan_room(user, vault, up),
         {:ok, dek} <- Crypto.get_dek(user),
         {:ok, path} <- Uploads.decrypt_path(up, dek),
         :ok <- terminal(user, vault, up, Attachments.note_path_gate(path)),
         :ok <- Attachments.settle(user, vault, [path]) do
      existing = Attachments.fetch_existing(user, vault.id, up.path_hmac)

      if existing && Attachments.verified_state(existing) == false do
        terminal(user, vault, up, {:error, :direct_refused_unverified})
      else
        # The live row (pending or verified) already holds H: the session
        # completes onto it before S3 assembles a duplicate, so no version
        # is written and no job enqueued (its own job decides for both).
        # An upload link's session over a different file written since its
        # start is refused `:exists` here, before S3 assembles; the commit
        # checks again under the path lock (`commit_row/8`).
        case Attachments.identical_or_changed(existing, hash, path, up.mime_type) do
          {:ok, att} ->
            Uploads.adopt(user, vault, up, att)

          :changed ->
            with :ok <- stale_gate(user, up, existing, path, hash, base[:base_hash]) do
              if existing != nil and up.no_replace,
                do: terminal(user, vault, up, {:error, :exists}),
                else: :changed
            end
        end
      end
    end
  end

  # The early `base_hash` check: saves S3 the assembly, the commit's decides.
  # Refused as a rotation first, as in `commit_row/8`: across one, `hash` is
  # under the old content key and could not match the upload's own row.
  defp stale_gate(_user, _up, _existing, _path, _hash, nil), do: :ok

  defp stale_gate(user, up, existing, path, hash, base) do
    with :ok <- rotation_gate(user, up),
         do: Attachments.base_hash_gate(existing, path, base, hash)
  end

  # A key that would not load says nothing about the plan: the session stays
  # for the retry.
  defp plan_room(user, vault, up) do
    case Uploads.plan_room(user, vault, up) do
      {:error, {cap, _, _}} = err when is_plan_cap(cap) -> terminal(user, vault, up, err)
      other -> other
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
  defp commit(user, vault, up, file_key, hash, base) do
    case Uploads.commit(user, vault, up, file_key, hash, base) do
      {:ok, att} ->
        :ok = complete_telemetry(up)
        {:ok, att}

      {:unchanged, att} ->
        Uploads.adopt(user, vault, up, att)

      {:error, {cap, _, _}} = err when is_plan_cap(cap) ->
        terminal(user, vault, up, err)

      {:error, :direct_refused_unverified} = err ->
        terminal(user, vault, up, err)

      # An upload link's session over a file written since start.
      {:error, :exists} = err ->
        terminal(user, vault, up, err)

      # A session opened at a note's path before that was refused.
      {:error, :note_path} = err ->
        terminal(user, vault, up, err)

      {:error, :rotation_in_progress} ->
        {:error, {:rotation_in_progress, true}}

      # Another complete of this session committed first.
      {:error, :not_found} = err ->
        Uploads.lost_race(user, vault, up.id, err, true)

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

  # ── Staged complete (spec 2026-12-18 sections 4 to 6) ──────────────

  @doc """
  Completes a staged session: ListParts on the staging bucket (every part
  present, exactly its plaintext length, with the SHA-256 S3 checked), the
  per-part SHA-256 values sealed onto the session under its file key
  (`Seal.seal_part_sums/3`), the file's digest derived from them, every
  commit gate before assembly (quota, a live row whose read-back failed,
  the identical-content adopt), the staging CompleteMultipartUpload with
  ListParts' own ETags and checksums, then, in one transaction under the
  per-path commit lock, the compare-and-set base, the supersede of older
  staged sessions at the path and the `SealAttachment` job.

    * `{:ok, {:sealing, status}}`: staged; poll the status route;
    * `{:ok, {:committed, att}}`: the live row already held these bytes,
      or a retry of a committed session;
    * `{:ok, {:staged, status}}`: a retry of a session already past
      complete (sealing, superseded, failed): its status, nothing redone;
    * `{:error, reason}`: as `complete/3` (`{:missing_parts, ns}`,
      `:upload_too_old` past 12 h, `{:rotation_in_progress, _}`, ...).
  """
  @spec complete_staged(map(), map(), term()) :: {:ok, tuple()} | {:error, term()}
  def complete_staged(user, vault, upload_id) do
    user = Crypto.fresh_user(user)

    case Uploads.fetch(user, vault, upload_id, true) do
      {:ok, %Upload{server_seal: true, completed_at: %DateTime{}} = up} ->
        with {:ok, att} <- Uploads.replayed(user, vault, up), do: {:ok, {:committed, att}}

      {:ok, %Upload{server_seal: true} = up} ->
        if up.sealing_at || up.superseded_at || up.seal_error,
          do: {:ok, {:staged, Uploads.staged_status(up)}},
          else: complete_staged_open(user, vault, up)

      _ ->
        {:error, :not_found}
    end
  end

  defp complete_staged_open(user, vault, up) do
    with :ok <- young?(up),
         :ok <- rotation_gate(user, up),
         {:ok, file_key} <- Uploads.file_key(user, up, up.attachment_id),
         {:ok, up, parts, sums} <- staged_parts(user, vault, up, file_key),
         digest when is_binary(digest) <- Native.segment_digest_of_chunk_hashes(sums),
         {:ok, hash} <- claimed_hash(user, digest),
         :changed <- before_assembly(user, vault, up, parts, hash),
         :ok <- assemble_staged(up, parts) do
      stage(user, vault, up)
    else
      {:ok, %Attachment{} = att} -> {:ok, {:committed, att}}
      :error -> {:error, {:storage, :bad_checksum}}
      other -> other
    end
  end

  # What the staging bucket holds: its parts (each present, exactly its
  # plaintext length, carrying the SHA-256 S3 checked) with their sums,
  # which are written sealed onto the session before anything else, so a
  # retry after a crash past the staging CompleteMultipartUpload (ListParts
  # then answers NoSuchUpload) still has them. `{:ok, up, parts |
  # :assembled, sums}`.
  defp staged_parts(user, vault, up, file_key) do
    opts = Storage.staging_opts()

    case list_parts(up, nil, [], div(up.part_count - 1, @list_page) + 1, opts) do
      {:ok, parts} ->
        with {:ok, up, parts} <- check_parts(user, vault, up, parts),
             {:ok, sums} <- part_sums(parts) do
          :ok = Seal.store_part_sums(user, vault, up, sums, file_key)
          {:ok, up, parts, sums}
        end

      {:error, :no_such_upload} ->
        staged_assembled(user, vault, up, file_key)

      {:error, reason} ->
        Uploads.storage_error("staged list parts", up.storage_key, reason)
    end
  end

  defp part_sums(parts) do
    Enum.reduce_while(parts, {:ok, []}, fn p, {:ok, acc} ->
      case p.checksum_sha256 && Base.decode64(p.checksum_sha256) do
        {:ok, <<_::256>> = sum} -> {:cont, {:ok, [sum | acc]}}
        _ -> {:halt, {:error, {:storage, :no_checksum}}}
      end
    end)
    |> case do
      {:ok, sums} -> {:ok, Enum.reverse(sums)}
      err -> err
    end
  end

  # NoSuchUpload with no `sealing_at`: S3 completed the staging upload
  # before a crash kept the session from being staged (or it was aborted).
  # The sums were stored first; the staging object's last byte proves the
  # assembled object is there (the seal checks every segment and the digest
  # anyway). Anything else is gone.
  defp staged_assembled(user, vault, up, file_key) do
    with {:ok, sums} <- Seal.part_sums(up, file_key),
         {:ok, _} <-
           Storage.adapter().get_range(
             up.storage_key,
             up.size_bytes - 1,
             1,
             Storage.staging_opts()
           ) do
      {:ok, up, :assembled, sums}
    else
      {:error, reason} when reason not in [:not_found, :no_part_sums] ->
        Uploads.storage_error("staged head", up.storage_key, reason)

      _ ->
        terminal(user, vault, up, {:error, :upload_gone})
    end
  end

  # The staging CompleteMultipartUpload names each part's ETag and SHA-256
  # exactly as ListParts reported them (never the agent's), so a part
  # re-PUT since then fails the complete instead of assembling bytes the
  # digest does not describe.
  defp assemble_staged(_up, :assembled), do: :ok

  defp assemble_staged(up, parts) do
    case Storage.adapter().complete_multipart_upload(
           up.storage_key,
           up.s3_upload_id,
           parts,
           Storage.staging_opts()
         )
         |> Storage.written_version() do
      {:ok, _version} -> :ok
      # A concurrent complete of the same session assembled it first.
      {:error, :no_such_upload} -> :ok
      {:error, reason} -> Uploads.storage_error("staged complete", up.storage_key, reason)
    end
  end

  # One transaction under the per-path commit lock (the seal commit's): the
  # live row at the path becomes the base (`{id, storage_key}`, none for no
  # live row), this session is staged (claimed only while open, so a retry
  # stages it once), older staged sessions at the path are superseded, and
  # the seal job is inserted. A retry that lost answers the session's
  # status and enqueues nothing.
  defp stage(user, vault, up) do
    now = DateTime.utc_now(:second)

    {:ok, staged?} =
      Repo.with_tenant(user.id, fn ->
        :ok = Attachments.acquire_path_lock(user.id, up.path_hmac)
        base = Attachments.fetch_existing(user, vault.id, up.path_hmac)

        {n, _} =
          Repo.update_all(
            from(u in Uploads.scoped(user, vault),
              where:
                u.id == ^up.id and u.server_seal and is_nil(u.completed_at) and
                  is_nil(u.sealing_at) and is_nil(u.superseded_at) and is_nil(u.seal_error)
            ),
            set: [
              sealing_at: now,
              seal_base_id: base && base.id,
              seal_base_storage_key: base && base.storage_key,
              updated_at: now
            ]
          )

        if n == 1 do
          {_n, _} =
            Repo.update_all(
              from(u in Uploads.scoped(user, vault),
                where:
                  u.path_hmac == ^up.path_hmac and u.server_seal and u.id != ^up.id and
                    is_nil(u.completed_at) and is_nil(u.superseded_at) and
                    is_nil(u.seal_error) and not is_nil(u.sealing_at)
              ),
              set: [superseded_at: now, updated_at: now]
            )

          {:ok, _job} = Oban.insert(Seal.job(up))
          :ok
        end

        n == 1
      end)

    if staged? do
      {:ok, {:sealing, %{upload_id: up.id, status: "sealing", retry_after: 5}}}
    else
      case Uploads.fetch(user, vault, up.id, true) do
        {:ok, up} -> {:ok, {:staged, Uploads.staged_status(up)}}
        err -> err
      end
    end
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
        where = Location.at_any(user, filter_key, vault.id, paths, named?)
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
