defmodule Engram.Aws.TaskRole do
  @moduledoc """
  Fetches the ECS task-role credentials for ex_aws and keeps the last good set
  while the endpoint is failing.

  `ExAws.Config.AuthCache` starts refreshing `:auth_refresh_lead_time` (15 min)
  before the credentials expire, but it asks once and raises on any failure.
  That crash wipes the still-valid set it had cached, every later AWS call
  crashes it again, and the 4th crash within 5 s stops the `ex_aws`
  application and with it the node. `Engram.Aws.ReqClient` sends that one
  request here instead, so ex_aws needs no fork:

    * **A usable set is held:** one short try. If it fails, answer with the
      held set and try again in 30 s, until the set really expires.
    * **Nothing usable is held** (boot, or an outage longer than the set's
      life): 4 tries, 1/2/4 s apart. 19 s at worst, inside the 30 s ex_aws
      callers wait. If all fail, ex_aws raises as before, but at most once per
      7 s, too slowly to use up its supervisor's 3 restarts per 5 s.

  ex_aws decides when to ask again from the `Expiration` we return, so an
  answer from a set already inside the lead time carries a later one (next try
  plus lead time). Without that ex_aws would ask on every AWS call, one at a
  time. ex_aws uses the field for nothing else; the real expiry stays here.

  The set lives in `:persistent_term`: it must outlive an AuthCache crash, and
  it changes only on a refresh. Not the process dictionary, which crash
  reports print. Never log it.
  """

  alias Engram.Logger.Metadata

  require Logger

  @root "http://169.254.170.2/"
  @retry_ms 30_000
  @fields ~w(AccessKeyId SecretAccessKey Token Expiration)

  @doc "True for the request ex_aws makes to read the task-role credentials."
  @spec endpoint?(atom(), String.t()) :: boolean()
  def endpoint?(method, url), do: method == :get and String.starts_with?(url, @root)

  @doc "The endpoint's answer, or the held credentials when it has none."
  @spec request(String.t(), list(), keyword()) :: {:ok, map()} | {:error, map()}
  def request(url, headers, http_opts) do
    case held() do
      nil ->
        fetch(url, headers, http_opts, 3)

      # Callers that queued behind the refresh that just ran.
      %{retry_at: at} = held ->
        if at > now(), do: answer(held), else: refresh(held, url, headers, http_opts)
    end
  end

  defp refresh(held, url, headers, http_opts) do
    with {:error, %{reason: reason}} = error <- fetch(url, headers, http_opts, 0) do
      left_s = div(held.expires_at - now(), 1000)

      Logger.warning(
        "aws task-role refresh failed, held credentials valid for #{left_s}s " <>
          "reason=#{Metadata.safe_reason(reason)}",
        Metadata.with_category(:warning, :crypto)
      )

      if left_s > 0, do: held.creds |> hold(held.expires_at) |> answer(), else: error
    end
  end

  defp fetch(url, headers, http_opts, max_retries) do
    opts = Keyword.merge(limits(max_retries), http_opts)

    with {:ok, %{status_code: 200, body: body}} <-
           ExAws.Request.Req.request(:get, url, nil, headers, opts),
         {:ok, creds, expires_at} <- parse(body) do
      creds |> hold(expires_at) |> answer()
    else
      {:ok, %{status_code: status}} -> {:error, %{reason: {:http_error, status, nil}}}
      {:error, %{reason: _}} = error -> error
      :error -> {:error, %{reason: :bad_credentials_document}}
    end
  end

  defp limits(max_retries) do
    [
      connect_options: [timeout: 1_000],
      # `recv_timeout`, not `receive_timeout`: ExAws.Request.Req overwrites the
      # latter with 30 s.
      recv_timeout: 2_000,
      request_timeout: 2_000,
      # So `retry?/2` sees the plain body.
      compressed: false,
      retry: &retry?/2,
      # Set, so that Req ignores a Retry-After header that could overrun.
      retry_delay: &(Integer.pow(2, &1) * 1_000),
      max_retries: max_retries
    ]
  end

  # Every failure, not only Req's transient ones: failing at once is what lets
  # AuthCache crash fast enough to stop the node.
  defp retry?(_req, %Req.Response{status: 200, body: body}), do: parse(body) == :error
  defp retry?(_req, _response_or_error), do: true

  # An expired set is a failed answer too: AWS refuses it, it must not replace a
  # held set that still works, and ex_aws would ask again with no pause.
  defp parse(body) do
    with {:ok,
          %{
            "AccessKeyId" => id,
            "SecretAccessKey" => secret,
            "Token" => token,
            "Expiration" => expiration
          } = doc}
         when is_binary(id) and is_binary(secret) and is_binary(token) and is_binary(expiration) <-
           Engram.Json.decode(body),
         {:ok, at, _offset} <- DateTime.from_iso8601(expiration),
         expires_at = DateTime.to_unix(at, :millisecond),
         true <- expires_at > now() do
      {:ok, Map.take(doc, @fields), expires_at}
    else
      _ -> :error
    end
  end

  defp hold(creds, expires_at) do
    retry_ms = Application.get_env(:engram, :task_role_retry_ms, @retry_ms)
    retry_at = max(expires_at - lead_ms(), min(now() + retry_ms, expires_at))
    held = %{creds: creds, expires_at: expires_at, retry_at: retry_at}
    :persistent_term.put(__MODULE__, held)
    held
  end

  defp held do
    held = :persistent_term.get(__MODULE__, nil)
    if held && held.expires_at > now(), do: held
  end

  # `retry_at` plus the lead time is the real expiry outside the lead time.
  defp answer(%{creds: creds, retry_at: retry_at}) do
    expiration = DateTime.from_unix!(retry_at + lead_ms(), :millisecond)
    body = Engram.Json.encode!(%{creds | "Expiration" => DateTime.to_iso8601(expiration)})
    {:ok, %{status_code: 200, headers: [], body: body}}
  end

  defp lead_ms, do: Application.get_env(:ex_aws, :auth_refresh_lead_time, 300_000)
  defp now, do: System.system_time(:millisecond)
end
