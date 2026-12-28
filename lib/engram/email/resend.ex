defmodule Engram.Email.Resend do
  @moduledoc """
  Resend.com transactional email provider. Requires `RESEND_API_KEY` env var.

  POST https://api.resend.com/emails
    Authorization: Bearer <key>
    {"from": "...", "to": ["..."], "subject": "...", "html": "..."}

  Opts: `:from`, and `:idempotency_key` (sent as `Idempotency-Key`: Resend
  delivers one email per key within 24 h, so a retried send is not doubled).
  """

  @behaviour Engram.Email.Provider

  alias Engram.Logger.Metadata

  require Logger

  @endpoint "https://api.resend.com/emails"

  @impl true
  def send(to, subject, html, opts \\ []) do
    case Application.get_env(:engram, :resend_api_key) do
      nil ->
        {:error, :missing_api_key}

      "" ->
        {:error, :missing_api_key}

      key ->
        from =
          Keyword.get(opts, :from) ||
            Application.get_env(:engram, :email_from, "Engram <hello@engram.page>")

        body = %{from: from, to: [to], subject: subject, html: html}

        result =
          Req.post(
            @endpoint,
            [
              json: Engram.Json.fragment(body),
              headers: [{"authorization", "Bearer #{key}"} | idempotency_header(opts)],
              receive_timeout: 10_000,
              retry: &retry?/2,
              max_retries: 2
            ] ++ Application.get_env(:engram, :resend_req_options, [])
          )

        case result do
          {:ok, %{status: status}} when status in 200..299 ->
            :ok

          {:ok, %{status: status, body: body} = response} ->
            log_failure(status, body)
            error(status, body, response)

          {:error, reason} ->
            Logger.error(
              "Resend transport error",
              Metadata.with_category(:error, :lifecycle, reason: inspect(reason))
            )

            {:error, reason}
        end
    end
  end

  defp idempotency_header(opts) do
    case Keyword.get(opts, :idempotency_key) do
      key when is_binary(key) and key != "" -> [{"idempotency-key", key}]
      _ -> []
    end
  end

  # Req's `:transient` set minus 429. A 429 goes back to the caller at once:
  # retried here, Req slept on Retry-After inside one Oban attempt (past the
  # legal-notice worker's 30 s timeout) and the job could not snooze.
  defp retry?(_request, %Req.Response{status: status}),
    do: status in [408, 500, 502, 503, 504]

  defp retry?(_request, %Req.TransportError{reason: reason}),
    do: reason in [:timeout, :econnrefused, :closed]

  defp retry?(_request, _other), do: false

  # Resend's documented 429 names (resend.com/docs/api-reference/errors):
  # `rate_limit_exceeded`, `daily_quota_exceeded`, `monthly_quota_exceeded`.
  # Any other 429 is treated as a rate limit, the shorter wait.
  defp error(429, %{"name" => "daily_quota_exceeded"}, _response),
    do: {:error, {:quota_exceeded, :daily}}

  defp error(429, %{"name" => "monthly_quota_exceeded"}, _response),
    do: {:error, {:quota_exceeded, :monthly}}

  defp error(429, _body, response), do: {:error, {:rate_limited, retry_after(response)}}
  defp error(status, _body, _response), do: {:error, {:http_error, status}}

  # Whole seconds only. Not `Req.Response.get_retry_after/1`: it raises on a
  # value that is neither an integer nor an HTTP date, and Resend sends seconds.
  defp retry_after(response) do
    with [value] <- Req.Response.get_header(response, "retry-after"),
         {seconds, ""} when seconds >= 0 <- Integer.parse(String.trim(value)) do
      seconds
    else
      _ -> nil
    end
  end

  # Resend's own error name and message, never the request: the recipient is
  # in it. `upstream_error/1` drops any message that carries an `@` (or other
  # shapes user data takes) rather than truncating it; the name must be a bare
  # snake_case identifier. Not under `:name`: RedactFilter scrubs that key.
  #
  # A rate-limit 429 is backpressure the caller retries or snoozes, so it logs
  # at warning: at error, one burst paged the error-rate alert (#3117). A quota
  # 429 stays an error: mail stops until it resets.
  defp log_failure(status, body) do
    error_name = error_name(body)
    error_message = Metadata.upstream_error(body)
    level = log_level(status, error_name)

    Logger.log(
      level,
      "Resend send failed: status=#{status} error_name=#{error_name} error=#{error_message}",
      Metadata.with_category(level, :lifecycle,
        status: status,
        error_name: error_name,
        error_message: error_message,
        body_size: byte_size(inspect(body))
      )
    )
  end

  defp log_level(429, name) when name in ["daily_quota_exceeded", "monthly_quota_exceeded"],
    do: :error

  defp log_level(429, _name), do: :warning
  defp log_level(_status, _name), do: :error

  defp error_name(%{"name" => name}) when is_binary(name) do
    if Regex.match?(~r/\A[a-z_]{3,60}\z/, name), do: name
  end

  defp error_name(_body), do: nil
end
