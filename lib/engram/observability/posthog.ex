defmodule Engram.Observability.PostHog do
  @moduledoc """
  The PostHog adapter: the ONLY module that knows PostHog's wire format
  (`/capture/`, `/batch/`, `$set`, the persons API). Application code never
  calls this; it calls `Engram.Analytics`, so swapping vendors is a rewrite of
  this one file.

  No Hex dep — Req is already in the tree. No-op when `:engram, :posthog_key`
  is unset (self-host, dev, test). `capture/3` is fire-and-forget: failures are
  logged at `:warning` and never reach the caller.
  """

  alias Engram.Logger.Metadata

  require Logger

  @capture_path "/capture/"

  # Every event here is sent FROM the server, so PostHog's GeoIP would place
  # every user at the AWS region and overwrite their real country.
  @server_props %{"$geoip_disable" => true}

  @doc """
  Send an event to PostHog. `distinct_id` should match the
  frontend's `posthog.identify(...)` value — the keyed analytics id
  (see `analytics_id/1`); for anonymous flows pass `:anon` and PostHog
  buckets the event under a fallback id.
  """
  @spec capture(String.t() | :anon | nil, String.t(), map()) :: :ok
  def capture(distinct_id, event, properties \\ %{})

  # nil = opted out or no email (see `distinct_id/1`): send nothing.
  def capture(nil, _event, _properties), do: :ok

  def capture(distinct_id, event, properties) when is_binary(event) do
    properties = Map.merge(properties, @server_props)

    case config() do
      {key, host} ->
        # Task.start/1 — detached, no supervisor wiring needed.
        # Failure here must not propagate to the caller (a webhook
        # handler, a request pipeline, an Oban worker), so we don't
        # link the spawn. The `{:ok, pid}` is intentionally ignored;
        # explicit underscore so Dialyzer's `unmatched_returns` is
        # satisfied (the value is never useful to a fire-and-forget
        # caller).
        _ = Task.start(fn -> do_capture(key, host, distinct_id, event, properties) end)
        :ok

      :disabled ->
        :ok
    end
  end

  @doc """
  Send an event no person is attached to (`$process_person_profile: false`),
  under a throwaway distinct id.
  """
  @spec capture_anonymous(String.t(), map()) :: :ok
  def capture_anonymous(event, properties) do
    capture(Ecto.UUID.generate(), event, Map.put(properties, "$process_person_profile", false))
  end

  @batch_size 1_000

  @doc """
  Set person properties for many people in as few requests as possible.

  `people` is `[{distinct_id, props}]`. Unlike `capture/3` this is synchronous
  and returns the failure, because its caller is an Oban job that should retry.
  """
  @spec set_people([{String.t(), map()}], pos_integer()) :: :ok | {:error, term()}
  def set_people(people, batch_size \\ @batch_size) do
    case config() do
      :disabled ->
        :ok

      {key, host} ->
        # Every chunk is sent even after one fails, so a bad chunk cannot
        # starve the ones behind it; the first error is returned for a retry.
        people
        |> Enum.chunk_every(batch_size)
        |> Enum.map(&post_batch(key, host, &1))
        |> Enum.find(:ok, &(&1 != :ok))
    end
  end

  defp post_batch(key, host, chunk) do
    batch =
      Enum.map(chunk, fn {distinct_id, props} ->
        %{
          event: "$set",
          distinct_id: distinct_id,
          properties: Map.put(@server_props, "$set", props)
        }
      end)

    case Req.post(host <> "/batch/",
           json: Engram.Json.fragment(%{api_key: key, batch: batch}),
           receive_timeout: 15_000,
           retry: false
         ) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status}} -> {:error, {:posthog_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Whether capture is configured (false on self-host, dev and test by default)."
  @spec enabled?() :: boolean()
  def enabled?, do: config() != :disabled

  defp config do
    case Application.get_env(:engram, :posthog_key) do
      key when is_binary(key) and byte_size(key) > 0 ->
        host = Application.get_env(:engram, :posthog_host, "https://us.i.posthog.com")
        {key, host}

      _ ->
        :disabled
    end
  end

  defp do_capture(key, host, distinct_id, event, properties) do
    body = %{
      api_key: key,
      event: event,
      distinct_id: to_distinct_id(distinct_id),
      properties: properties,
      timestamp: DateTime.utc_now()
    }

    case Req.post(host <> @capture_path, json: body, receive_timeout: 5_000) do
      {:ok, %{status: status}} when status in 200..299 ->
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "posthog capture rejected: status=#{status} body=#{inspect(body)}",
          Metadata.with_category(:warning, :boot, [])
        )

      {:error, reason} ->
        Logger.warning(
          "posthog capture failed: #{inspect(reason)}",
          Metadata.with_category(:warning, :boot, [])
        )
    end
  end

  defp to_distinct_id(:anon), do: "anonymous"
  defp to_distinct_id(id) when is_binary(id), do: id

  @doc """
  Delete a PostHog person and their events by distinct_id.

  Called from account erasure. A person that does not exist is SUCCESS, not an
  error — same tolerance as the Clerk delete, which already treats 404 as done.
  Requires a personal API key with person:write scope; the capture key cannot
  delete.

  A failed lookup or delete (as opposed to a lookup that legitimately finds no
  person) logs at `:warning` and returns `{:error, _}`, so the
  `Engram.Workers.PostHogErasure` job that calls this retries. Silence here
  means an operator believes a person was erased when they were not.
  """
  @spec delete_person(String.t()) :: :ok | {:error, {:posthog_erasure_failed, String.t()}}
  def delete_person(distinct_id) when is_binary(distinct_id) do
    case admin_config() do
      :disabled -> :ok
      {key, host, project} -> lookup_and_delete(host, project, key, distinct_id)
    end
  end

  @doc """
  A person's current properties (`$browser_language`, `$initial_device_type`,
  our own `country_source`...), for `Engram.Analytics.PersonProperties.resolve/2`.
  `{:ok, %{}}` when the person does not exist; `{:error, _}` when the read is
  not configured or failed. The caller must NOT resolve against an empty map on
  an error: the stored `<field>_source` is what stops a lower source winning.
  Needs the personal API key with person:read scope.
  """
  @type read_error :: :not_configured | :transport | {:http_error, non_neg_integer()}

  @spec person_properties(String.t()) :: {:ok, map()} | {:error, read_error()}
  def person_properties(distinct_id) when is_binary(distinct_id) do
    # retry: false: a backfill must not sit in backoff once per user; the job retries.
    case fetch_person(distinct_id, retry: false) do
      {:ok, %{"properties" => %{} = props}} -> {:ok, props}
      {:ok, _none} -> {:ok, %{}}
      # Status only: this lands in Oban job errors, which must not hold bodies.
      {:error, {:http_error, status, _body}} -> {:error, {:http_error, status}}
      {:error, :not_configured} -> {:error, :not_configured}
      {:error, _transport} -> {:error, :transport}
    end
  end

  # The one persons lookup (read and erasure share it). `{:ok, nil}` when the
  # person does not exist.
  defp fetch_person(distinct_id, req_opts \\ []) do
    case admin_config() do
      :disabled ->
        {:error, :not_configured}

      {key, host, project} ->
        case Req.get(
               "#{host}/api/projects/#{project}/persons/",
               [params: [distinct_id: distinct_id], auth: {:bearer, key}, receive_timeout: 5_000] ++
                 req_opts
             ) do
          {:ok, %{status: 200, body: %{"results" => [%{} = person | _]}}} -> {:ok, person}
          {:ok, %{status: 200, body: %{"results" => []}}} -> {:ok, nil}
          {:ok, %{status: status, body: body}} -> {:error, {:http_error, status, body}}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp lookup_and_delete(host, project, key, distinct_id) do
    case fetch_person(distinct_id) do
      {:ok, %{"id" => id}} ->
        delete_by_id(host, project, key, id, distinct_id)

      {:ok, nil} ->
        # Not found: SUCCESS, not a failure. Same tolerance as the Clerk
        # delete, which treats 404 as done.
        :ok

      {:error, {:http_error, status, body}} ->
        warn_erasure_failed("lookup", distinct_id, status: status, body: body)

      {:error, reason} ->
        warn_erasure_failed("lookup", distinct_id, reason: reason)
    end
  end

  defp delete_by_id(host, project, key, id, distinct_id) do
    case Req.delete("#{host}/api/projects/#{project}/persons/#{id}/",
           params: [delete_events: true],
           auth: {:bearer, key},
           receive_timeout: 5_000
         ) do
      {:ok, %{status: status}} when status in 200..299 ->
        :ok

      {:ok, %{status: status, body: body}} ->
        warn_erasure_failed("delete", distinct_id, id: id, status: status, body: body)

      {:error, reason} ->
        warn_erasure_failed("delete", distinct_id, id: id, reason: reason)
    end
  end

  defp warn_erasure_failed(step, distinct_id, details) do
    Logger.warning(
      "posthog person #{step} failed during erasure: distinct_id=#{distinct_id} " <>
        Enum.map_join(details, " ", fn {k, v} -> "#{k}=#{inspect(v)}" end),
      Metadata.with_category(:warning, :boot, [])
    )

    {:error, {:posthog_erasure_failed, step}}
  end

  @doc "Whether person erasure is configured (needs the admin key and project id)."
  @spec erasure_enabled?() :: boolean()
  def erasure_enabled?, do: admin_config() != :disabled

  defp admin_config do
    key = Application.get_env(:engram, :posthog_erasure_api_key)
    project = Application.get_env(:engram, :posthog_project_id)

    if is_binary(key) and byte_size(key) > 0 and is_binary(project) and byte_size(project) > 0 do
      host = Application.get_env(:engram, :posthog_host, "https://us.i.posthog.com")
      {key, host, project}
    else
      :disabled
    end
  end

  @doc """
  The PostHog distinct id for a user, or nil when nothing may be sent: the user
  objected to analytics (`analytics_opt_out_at`) or has no email. `capture/3`
  treats nil as "send nothing", so callers pass this straight through.
  """
  @spec distinct_id(map()) :: String.t() | nil
  def distinct_id(%{email: email} = user) when is_binary(email) do
    if Map.get(user, :analytics_opt_out_at), do: nil, else: analytics_id(email)
  end

  def distinct_id(_user), do: nil

  @doc """
  Pseudonymous analytics identifier for an email address.

  Keyed, not a bare digest: an email is a low-entropy enumerable input, so an
  unsalted SHA-256 of one is reversible with a wordlist and would not be
  pseudonymisation in any meaningful sense.

  Normalisation and output format are pinned by a test vector. They were once a
  cross-repo contract with `engram-marketing`; that repo's waitlist and its
  email hashing were deleted in #189, so nothing external depends on this
  format today. If a second producer ever appears, it must match this exactly.

  The key is deliberately NON-ROTATING: rotating it re-identifies every person
  in PostHog and orphans all history.
  """
  @spec analytics_id(String.t()) :: String.t()
  def analytics_id(email) when is_binary(email) do
    key = Application.fetch_env!(:engram, :hmac_key_analytics_id)

    :crypto.mac(:hmac, :sha256, key, email |> String.trim() |> Engram.Casefold.downcase())
    |> Base.encode16(case: :lower)
  end
end
