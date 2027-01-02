defmodule Engram.Mailer do
  @moduledoc """
  Engram-specific email templates. Wraps the configured `Engram.Email.Provider`.

  Bodies are authored as MJML via `Engram.Email.Template` and compiled to
  responsive HTML before sending.

  Templates today:
  - `send_welcome/2`
  - `send_inactivity_warning_60/1`
  - `send_inactivity_warning_80/1`
  - `send_account_deleted_notice/2`
  - `send_vault_deletion_notice/4`
  - `send_legal_notice/3`
  - `send_connected/4`
  - `send_new_access/5`
  - `send_more_access/2`
  - `send_plugin_update/3`
  - `send_plan_ended/2`
  - `send_export_ready/3`
  """

  alias Engram.Accounts.User
  alias Engram.Email.SendRate
  alias Engram.Email.Suppression
  alias Engram.Email.Template
  alias Engram.Email.Tokens
  alias Engram.Email.UntrustedName
  alias Engram.I18n
  alias Engram.Legal

  require Logger

  # The longest a provider rate limit snoozes one email job.
  @rate_limit_cap_s 3600

  @install_url "https://community.obsidian.md/plugins/engram-vault-sync"

  # Every email is written in the recipient's language (`Engram.I18n`, keyed
  # on `users.locale`). Each sentence is one `t(l, "...")` call on one line:
  # the translate script finds keys by scanning for that shape. Keys hold no
  # HTML; markup stays here.

  # `Engram.Workers.WelcomeEmail` passes `:idempotency_key`.
  def send_welcome(%User{email: email} = user, opts \\ []) do
    l = I18n.locale_for(user)

    heading =
      case display_name(user) do
        nil -> t(l, "Welcome to Engram.")
        name -> t(l, "Welcome to Engram, {name}.", name: name)
      end

    body = """
    <mj-text font-size="18px" font-weight="600">#{heading}</mj-text>
    <mj-text>#{t(l, "Your account is ready. Engram keeps your Obsidian vault synced across every device, and turns those notes into searchable, structured memory you can hand to any AI tool you use.")}</mj-text>
    <mj-text>#{t(l, "To get started, install the Engram plugin in Obsidian and connect it to your account. Your notes start syncing immediately.")}</mj-text>
    #{button(@install_url, t(l, "Install the Engram plugin"))}
    <mj-text>#{t(l, "The Engram team")}</mj-text>
    """

    render_and_deliver(email, I18n.t(l, "Welcome to Engram"), body, l, opts)
  end

  defp display_name(%User{display_name: name}) when is_binary(name) and name != "", do: name
  defp display_name(_), do: nil

  defp greeting(l, user) do
    case display_name(user) do
      nil -> t(l, "Hi,")
      name -> t(l, "Hi {name},", name: name)
    end
  end

  # `opts` reach the provider: the sweep and the delete-notice jobs pass
  # `:idempotency_key`.
  def send_inactivity_warning_60(%User{email: email} = user, opts \\ []) do
    l = I18n.locale_for(user)

    deliver(
      email,
      I18n.t(l, "Engram: you haven't synced in 60 days"),
      """
      <p>#{t(l, "Hi,")}</p>
      <p>#{t(l, "You haven't synced any notes to Engram in 60 days. To keep free accounts sustainable, we auto-delete vaults that have been inactive for 90 days. You have about 30 days to come back before anything is removed.")}</p>
      <p>#{t(l, "Just open Obsidian with the Engram plugin enabled and we'll reset the clock.")}</p>
      <p>Engram</p>
      """,
      opts
    )
  end

  def send_inactivity_warning_80(%User{email: email} = user, opts \\ []) do
    l = I18n.locale_for(user)

    deliver(
      email,
      I18n.t(l, "Engram: final notice, 10 days until auto-delete"),
      """
      <p>#{t(l, "Hi,")}</p>
      <p>#{t(l, "This is your final notice. Your Engram vault will be auto-deleted in about 10 days unless you sync at least once before then.")}</p>
      <p>#{t(l, "Open Obsidian with the Engram plugin enabled to keep your vault. Not using Engram anymore? No action needed, your data will be removed automatically.")}</p>
      <p>Engram</p>
      """,
      opts
    )
  end

  @doc """
  Sends the account-deleted notice. Copy branches on `reason` so the wording
  matches what actually happened:

    * `:inactivity` — 90-day auto-sweep wording
    * `:user`       — user-initiated delete
    * `:clerk`      — Clerk-side delete (auth provider)
  """
  def send_account_deleted_notice(%User{email: email} = user, reason, opts \\ [])
      when reason in [:inactivity, :user, :clerk] do
    l = I18n.locale_for(user)
    {subject, text} = account_deleted_copy(l, reason)
    deliver(email, subject, "<p>#{t(l, "Hi,")}</p>\n<p>#{text}</p>\n<p>Engram</p>\n", opts)
  end

  defp account_deleted_copy(l, :inactivity) do
    {I18n.t(l, "Engram: your vault was auto-deleted"),
     t(
       l,
       "Your Engram vault has been auto-deleted after 90 days of inactivity. Your Clerk login is still active, you can sign back in and start fresh whenever you want."
     )}
  end

  defp account_deleted_copy(l, :user) do
    {I18n.t(l, "Your Engram account has been deleted"),
     t(l, "You requested account deletion. Your data is being removed.")}
  end

  defp account_deleted_copy(l, :clerk) do
    {I18n.t(l, "Your Engram account has been deleted"),
     t(
       l,
       "Your account was deleted via your authentication provider. Your data is being removed."
     )}
  end

  @doc """
  Notifies a user that a vault was soft-deleted and will be purged on
  `purge_date`. `manage_url` deep-links to the vault settings page where they
  can restore or purge immediately.
  """
  def send_vault_deletion_notice(
        %User{email: email} = user,
        vault_name,
        %Date{} = purge_date,
        manage_url,
        opts \\ []
      ) do
    l = I18n.locale_for(user)

    body = """
    <mj-text>#{t(l, "Your Engram vault \"{vault}\" has been deleted.", vault: vault_name)}</mj-text>
    <mj-text>#{t(l, "It will be permanently removed on {date}.", date: I18n.date(l, purge_date))} #{t(l, "Until then you can restore it from your vault settings, or remove it permanently now if you meant to delete it.")}</mj-text>
    #{button(manage_url, t(l, "Manage vault"))}
    <mj-text>#{t(l, "No action is needed if you want it gone; it will be cleaned up automatically.")}</mj-text>
    """

    render_and_deliver(email, I18n.t(l, "Your Engram vault was deleted"), body, l, opts)
  end

  @doc """
  Tells a user about a legal change (`kind` "notice" when it is published,
  "reminder" before a material change takes effect). `version` is the
  `Engram.Legal.TermsVersion` row; its changelog is the "what changed" line,
  translated like every other string (the seeder's changelogs are scanned).
  Voice per the workspace `docs/context/customer-email-voice.md`: "we", signed
  by the Engram team, plain branded subject. Points at privacy@ because hello@ is not routed. The
  linked documents themselves are English only.
  """
  def send_legal_notice(%User{email: email} = user, version, kind)
      when kind in ["notice", "reminder"] do
    l = I18n.locale_for(user)
    doc = version.document
    date = I18n.date(l, version.effective_date)
    page = Legal.url(doc)

    action =
      if version.material,
        do: """
        <mj-text>#{t(l, "Starting {date}, you need to accept the new version to keep using Engram. Please review it in the app before then.", date: date)}</mj-text>
        #{button(Legal.accept_url(), t(l, "Review and accept"))}
        <mj-text><a href="#{page}">#{legal_text(l, doc, :read_full)}</a></mj-text>
        """,
        else: """
        <mj-text>#{t(l, "You do not need to do anything.")}</mj-text>
        #{button(page, legal_text(l, doc, :read))}
        """

    body = """
    <mj-text>#{greeting(l, user)}</mj-text>
    <mj-text>#{legal_text(l, doc, kind, date: date)}</mj-text>
    <mj-text>#{t(l, "Summary of the changes: {changelog}", changelog: I18n.t(l, version.changelog || ""))}</mj-text>
    #{action}
    <mj-text>#{t(l, "If you have any questions or concerns, write to us at {email}.", email: "privacy@engram.page")}</mj-text>
    <mj-text>#{t(l, "The Engram team")}</mj-text>
    """

    render_and_deliver(email, legal_subject(l, doc, kind), body, l)
  end

  # Stands in for `{link}` while a sentence is escaped (see `with_link/2`).
  @link_marker "\uE000link\uE000"

  @doc """
  Tells a user an MCP client just connected, with a link into their vault.
  The consent tab hands straight back to the client, so this (and the
  `connection_created` notice in any open tab) is how they find the vault.
  `client_name` is the client's registered name, which is optional and chosen
  by the client. `at:` adds when it connected.
  """
  def send_connected(%User{email: email} = user, client_name, app_url, opts \\ []) do
    l = I18n.locale_for(user)
    client_name = UntrustedName.clean(client_name)
    app_url = String.trim_trailing(app_url, "/")

    link =
      &~s(<a href="#{app_url}/#settings/connections" style="color:#{Tokens.brand_purple()};">#{&1}</a>)

    disconnect = link.(t(l, "disconnect it in your connections"))

    {subject, heading, can, ask, footer} =
      if client_name do
        vars = [client: client_name]

        {I18n.t(l, "{client} is connected to Engram", vars), t(l, "{client} is connected", vars),
         t(l, "{client} can now use the vaults you chose in your Engram account.", vars),
         t(l, "Ask {client} to save a note, and it shows up in your vault.", vars),
         with_link(
           I18n.t(l, "If you didn't connect {client}, {link}.", [{:link, @link_marker} | vars]),
           disconnect
         )}
      else
        {I18n.t(l, "Your AI tool is connected to Engram"), t(l, "Your AI tool is connected"),
         t(l, "Your AI tool can now use the vaults you chose in your Engram account."),
         t(l, "Ask your AI tool to save a note, and it shows up in your vault."),
         with_link(
           I18n.t(l, "If you didn't connect this tool, {link}.", link: @link_marker),
           disconnect
         )}
      end

    body = """
    <mj-text font-size="22px" font-weight="700" line-height="1.3" padding-bottom="4px">#{heading}</mj-text>
    <mj-text>#{greeting(l, user)}</mj-text>
    <mj-text>#{can}</mj-text>
    #{connected_at(l, opts[:at])}
    <mj-text>#{ask}</mj-text>
    #{button(app_url <> "/", t(l, "Open your vault"), ~s( font-size="16px" font-weight="600" inner-padding="14px 28px" border-radius="6px" padding="16px 25px 20px"))}
    <mj-text>#{t(l, "The Engram team")}</mj-text>
    """

    case Template.render(body, l, footer: footer) do
      {:ok, html} -> deliver(email, subject, html, [])
      {:error, reason} -> {:error, {:render_failed, reason}}
    end
  end

  defp connected_at(_l, nil), do: ""

  defp connected_at(l, at),
    do: "<mj-text>#{t(l, "Connected on {time}.", time: utc_time(l, at))}</mj-text>"

  @doc """
  Tells a user a device was linked (`"device"`) or an API key was created
  (`"api_key"`) at `at`, with the page where it can be removed. `name` was typed
  by whoever did it, so it stays out of the subject.
  """
  def send_new_access(%User{email: email} = user, kind, name, %DateTime{} = at, opts \\ [])
      when kind in ["device", "api_key"] do
    l = I18n.locale_for(user)
    {subject, what} = new_access_copy(l, kind, UntrustedName.clean(name), utc_time(l, at))

    ask =
      t(
        l,
        "If this was you, you do not need to do anything. If it was not, remove it in your connections now."
      )

    render_and_deliver(email, subject, access_body(l, user, what, ask), l, opts)
  end

  @doc """
  Tells a user that more devices or API keys were added than get an email each
  (`Engram.Workers.NewAccessEmail`), with the page that lists them.
  """
  def send_more_access(%User{email: email} = user, opts \\ []) do
    l = I18n.locale_for(user)

    what =
      t(
        l,
        "More devices or API keys were added to your Engram account. This one email covers several, because there were many."
      )

    ask =
      t(
        l,
        "If this was you, you do not need to do anything. If it was not, remove them in your connections now."
      )

    subject = I18n.t(l, "More devices or API keys were added to your Engram account")
    render_and_deliver(email, subject, access_body(l, user, what, ask), l, opts)
  end

  defp access_body(l, user, what, ask) do
    """
    <mj-text>#{greeting(l, user)}</mj-text>
    <mj-text>#{what}</mj-text>
    <mj-text>#{ask}</mj-text>
    #{button(EngramWeb.FrontendUrl.url("/#settings/connections"), t(l, "Review your connections"))}
    <mj-text>#{t(l, "The Engram team")}</mj-text>
    """
  end

  defp new_access_copy(l, "device", nil, time) do
    {I18n.t(l, "A new device was linked to your Engram account"),
     t(l, "A new device was linked to your Engram account on {time}.", time: time)}
  end

  defp new_access_copy(l, "device", name, time) do
    {I18n.t(l, "A new device was linked to your Engram account"),
     t(l, "A new device named “{name}” was linked to your Engram account on {time}.",
       time: time,
       name: name
     )}
  end

  defp new_access_copy(l, "api_key", nil, time) do
    {I18n.t(l, "A new API key was created in your Engram account"),
     t(l, "A new API key was created in your Engram account on {time}.", time: time)}
  end

  defp new_access_copy(l, "api_key", name, time) do
    {I18n.t(l, "A new API key was created in your Engram account"),
     t(l, "A new API key named “{name}” was created in your Engram account on {time}.",
       time: time,
       name: name
     )}
  end

  defp utc_time(l, at) do
    at = DateTime.shift_zone!(at, "Etc/UTC")
    I18n.date(l, DateTime.to_date(at)) <> Calendar.strftime(at, ", %H:%M UTC")
  end

  @paid_tiers Engram.Billing.LimitKeys.paid_tier_names()

  @doc """
  Tells a user their paid plan ended because payment recovery ran out (the
  subscription went from past_due to paused or canceled). `tier` is the plan
  they had (a `LimitKeys.paid_tier_names/0`). Voice per the workspace
  `docs/context/customer-email-voice.md`: plain, "we", no dates or error names.
  Paddle's own recovery emails came first; this one says what changed.
  """
  def send_plan_ended(%User{email: email} = user, tier) when tier in @paid_tiers do
    l = I18n.locale_for(user)
    plan = String.capitalize(tier)

    body = """
    <mj-text>#{greeting(l, user)}</mj-text>
    <mj-text>#{t(l, "Thank you for using Engram. We were not able to collect your last payment, so your {plan} plan has ended and your account is now on the Free plan.", plan: plan)}</mj-text>
    <mj-text>#{t(l, "If you would like to pick up where you left off, you can restart your plan from your billing page.")}</mj-text>
    #{button(billing_url(), t(l, "Go to billing"))}
    <mj-text>#{t(l, "If this does not look right, or something else went wrong, reply to this email or write to {email} and we will help.", email: "support@engram.page")}</mj-text>
    <mj-text>#{t(l, "The Engram team")}</mj-text>
    """

    render_and_deliver(email, I18n.t(l, "Your Engram {plan} plan has ended", plan: plan), body, l)
  end

  @doc """
  Tells a user their account export can be downloaded until `expires` (UTC).
  Links to Settings, never to the archive: an email is forwarded and scanned,
  so the download needs a signed-in session.
  """
  def send_export_ready(%User{email: email} = user, %Date{} = expires, opts \\ []) do
    l = I18n.locale_for(user)
    settings_url = EngramWeb.FrontendUrl.url("/#settings/account")

    body = """
    <mj-text>#{greeting(l, user)}</mj-text>
    <mj-text>#{t(l, "The export of your notes and files is ready. You can download it from your account settings until {date}.", date: I18n.date(l, expires))}</mj-text>
    #{button(settings_url, t(l, "Go to your export"))}
    <mj-text>#{t(l, "After that date we delete it. If you did not ask for this export, write to us at {email}.", email: "support@engram.page")}</mj-text>
    <mj-text>#{t(l, "The Engram team")}</mj-text>
    """

    render_and_deliver(email, I18n.t(l, "Your Engram export is ready"), body, l, opts)
  end

  @doc """
  Tells a user one device runs a plugin too old to sync, and how to update to
  `version`. Says "one of your devices": others may be fine, and nothing here
  knows of lost data.
  """
  def send_plugin_update(%User{email: email} = user, version, opts \\ []) do
    l = I18n.locale_for(user)

    body = """
    <mj-text>#{greeting(l, user)}</mj-text>
    <mj-text>#{t(l, "Thank you for using Engram. It looks like one of your devices has an older version of the Engram plugin for Obsidian, which can no longer sync. We are sorry for the trouble.")}</mj-text>
    <mj-text>#{t(l, "Changes you make on that device will not reach Engram until the plugin there is updated to version {version} or newer.", version: version)}</mj-text>
    <mj-text>#{t(l, "To update, open Obsidian on that device, go to Settings, then Community plugins, and choose Check for updates. Then update {plugin}.", plugin: "Engram Vault Sync")}</mj-text>
    <mj-text>#{t(l, "If you have already updated, or something else went wrong, reply to this email or write to {email} and we will help.", email: "support@engram.page")}</mj-text>
    <mj-text>#{t(l, "The Engram team")}</mj-text>
    """

    render_and_deliver(email, I18n.t(l, "Update your Engram plugin for Obsidian"), body, l, opts)
  end

  defp billing_url, do: EngramWeb.Endpoint.url() <> "/settings/billing"

  # Whole sentences per document, never "{document}" spliced into one: the
  # article, case and gender around the name differ per language and per
  # document, and the model cannot fix grammar it does not see.
  defp legal_subject(l, "privacy_policy", "notice"), do: I18n.t(l, "Engram Privacy Policy Update")

  defp legal_subject(l, "privacy_policy", "reminder"),
    do: I18n.t(l, "Engram Privacy Policy Reminder")

  defp legal_subject(l, "terms_of_service", "notice"),
    do: I18n.t(l, "Engram Terms of Service Update")

  defp legal_subject(l, "terms_of_service", "reminder"),
    do: I18n.t(l, "Engram Terms of Service Reminder")

  defp legal_text(l, doc, line, vars \\ [])

  defp legal_text(l, "privacy_policy", "notice", vars),
    do:
      t(
        l,
        "Thank you for using Engram. We have updated our Privacy Policy. The new version takes effect on {date}.",
        vars
      )

  defp legal_text(l, "terms_of_service", "notice", vars),
    do:
      t(
        l,
        "Thank you for using Engram. We have updated our Terms of Service. The new version takes effect on {date}.",
        vars
      )

  defp legal_text(l, "privacy_policy", "reminder", vars),
    do:
      t(
        l,
        "A quick reminder that our updated Privacy Policy takes effect on {date}.",
        vars
      )

  defp legal_text(l, "terms_of_service", "reminder", vars),
    do:
      t(
        l,
        "A quick reminder that our updated Terms of Service take effect on {date}.",
        vars
      )

  defp legal_text(l, "privacy_policy", :read, _), do: t(l, "Read the Privacy Policy")
  defp legal_text(l, "terms_of_service", :read, _), do: t(l, "Read the Terms of Service")
  defp legal_text(l, "privacy_policy", :read_full, _), do: t(l, "Read the full Privacy Policy")

  defp legal_text(l, "terms_of_service", :read_full, _),
    do: t(l, "Read the full Terms of Service")

  # Plain-text values (names, dates) go into `vars`; the result is escaped
  # once, here, so translated text and user input both reach HTML safely.
  defp t(l, key, vars \\ []), do: Template.esc(I18n.t(l, key, vars))

  # One sentence with a link inside it: `{link}` is a placeholder in the key,
  # so translators see the whole sentence. The caller translates with
  # `link: @link_marker` (a literal `I18n.t(l, "...")`, which the translate
  # script scans); everything is escaped, then the marker becomes the
  # already-escaped link HTML, so translated text can never inject markup.
  defp with_link(translated, link_html),
    do: translated |> Template.esc() |> String.replace(@link_marker, link_html)

  # `attrs`: extra mj-button attributes (a leading space included), for an
  # email that sizes its button differently.
  defp button(href, label, attrs \\ ""),
    do:
      ~s(<mj-button href="#{href}" background-color="#{Tokens.brand_purple()}" color="#{Tokens.brand_purple_fg()}"#{attrs}>#{label}</mj-button>)

  @doc """
  The Oban result for a send from an email worker, given the running job.

  A suppressed address is a final skip. A provider 429 is backpressure, not a
  failure: the job snoozes, which spends no attempt (Oban 2.24 `snooze_job`
  decrements `attempt`). A rate limit waits Retry-After, or 30-60 s with no
  hint, growing with the job's `meta["snoozed"]` (oban-scheduling-model rule
  5) and capped at an hour so a bogus Retry-After cannot park a job for
  years; a quota waits until it resets (Resend: daily at 00:00 UTC, monthly
  on the 1st), plus up to 15 min of jitter so the held jobs do not wake
  together. Any other error is returned so Oban retries it.

  2026-12-09: 2082 legal notices hit 429 and, returned as errors, burned their
  10 attempts in about 20 minutes.
  """
  @spec job_result(term(), Oban.Job.t()) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def job_result({:error, :suppressed}, _job), do: :ok

  def job_result({:error, {:rate_limited, nil}}, job),
    do: {:snooze, job |> snoozed() |> rate_limit_backoff()}

  def job_result({:error, {:rate_limited, seconds}}, job) do
    floor = Engram.Jobs.capped_backoff(1, snoozed(job), @rate_limit_cap_s)
    {:snooze, seconds |> max(floor) |> min(@rate_limit_cap_s)}
  end

  def job_result({:error, {:quota_exceeded, period}}, _job) do
    seconds = seconds_until_quota_reset(period, DateTime.utc_now())

    Logger.error(
      "Email held: Resend #{period} quota exceeded, snoozed #{seconds} s until it resets",
      Engram.Logger.Metadata.with_category(:error, :lifecycle,
        reason_label: :email_quota_exceeded,
        quota: period,
        snooze_seconds: seconds
      )
    )

    {:snooze, seconds + :rand.uniform(900) - 1}
  end

  def job_result({:error, _reason} = error, _job), do: error
  def job_result(_sent, _job), do: :ok

  # 30 s doubling per snooze, plus up to as much again, never past the cap.
  defp rate_limit_backoff(snoozed),
    do: Engram.Jobs.capped_backoff(30, snoozed, div(@rate_limit_cap_s, 2), 1.0)

  defp snoozed(%Oban.Job{meta: %{"snoozed" => n}}) when is_integer(n) and n > 0, do: n
  defp snoozed(_job), do: 0

  defp seconds_until_quota_reset(period, now) do
    today = DateTime.to_date(now)

    reset =
      case period do
        :daily -> Date.add(today, 1)
        :monthly -> today |> Date.end_of_month() |> Date.add(1)
      end

    max(DateTime.diff(DateTime.new!(reset, ~T[00:00:00], "Etc/UTC"), now), 1)
  end

  # Render an MJML body to HTML, then deliver. A render failure becomes a
  # {:error, {:render_failed, reason}} return rather than a raise.
  defp render_and_deliver(email, subject, body, locale, opts \\ []) do
    case Template.render(body, locale) do
      {:ok, html} -> deliver(email, subject, html, opts)
      {:error, reason} -> {:error, {:render_failed, reason}}
    end
  end

  # Single send funnel: skip addresses on the suppression list (bounced /
  # complained) before handing off to the provider. Returns {:error, :suppressed}
  # so callers can surface skips without sending. Every send waits its turn
  # under the provider's rate limit (`SendRate`, #3117).
  defp deliver(email, subject, html, opts) do
    if Suppression.suppressed?(email) do
      Logger.warning(
        "Email skipped: address on suppression list",
        Engram.Logger.Metadata.with_category(:warning, :lifecycle, reason_label: :suppressed)
      )

      {:error, :suppressed}
    else
      with :ok <- SendRate.await(), do: provider().send(email, subject, html, opts)
    end
  end

  defp provider do
    Application.get_env(:engram, :email_provider, Engram.Email.NoOp)
  end
end
