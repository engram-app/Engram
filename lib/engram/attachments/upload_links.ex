defmodule Engram.Attachments.UploadLinks do
  @moduledoc """
  Upload links (spec `docs/superpowers/specs/2026-12-18-mcp-any-client-upload.md`
  section 4): the one scope primitive behind MCP attachment import on any
  client. An MCP tool mints a link for one vault and folder; the user opens
  `https://app.engram.page/upload#<link token>` and drops files.

  Two secrets, never the OAuth token:

    * the link token (`eup_`, in the URL fragment, so maybe in a chat
      transcript) is single use: `redeem/1` takes it once, within
      #{div(900, 60)} minutes of the mint;
    * redeeming returns a session token (`eul_`) that lives only in the
      page's memory and reaches exactly the three direct upload routes and
      the write-only `POST /api/logs` (`EngramWeb.Router`, surface
      `:upload_link`), for #{div(21_600, 3600)} h
      at most and #{div(1800, 60)} minutes idle.

  Both carry their owner's user id (22 URL-safe characters) before 32
  random bytes, so every lookup runs under that tenant (`upload_links` is
  FORCE RLS) and needs no tenant-less discovery read. A forged owner
  changes nothing: the hash must still match a row of that tenant. Only
  hashes are stored (`Engram.Crypto.OneTimeToken`).

  A link is write-only and never overwrites (`Engram.Attachments.Direct`
  enforces the folder, the no-overwrite rule and these counters on every
  file); the plan's own gates run first and the link only narrows them.
  A revoked issuing grant or API key kills the link and its session.

  Off unless the `mcp_upload_links` service flag is on and direct transfer
  is enabled (`enabled?/0`).
  """

  import Ecto.Query

  alias Engram.Accounts
  alias Engram.Accounts.User
  alias Engram.Attachments
  alias Engram.Attachments.Direct
  alias Engram.Attachments.UploadLink
  alias Engram.Attachments.Uploads
  alias Engram.Crypto
  alias Engram.Crypto.Envelope
  alias Engram.Crypto.OneTimeToken
  alias Engram.Notes.PathSanitizer
  alias Engram.Repo
  alias Engram.ServiceConfig

  @link_ttl_s 900
  @session_idle_s 1800
  @session_max_s 21_600
  @import_max_s 86_400
  @max_files Direct.max_files()
  @default_files @max_files
  @max_bytes_default 1024 * 1024 * 1024
  @max_bytes_ceiling 10 * 1024 * 1024 * 1024
  @max_unredeemed 10
  # An import's file the job still owns.
  @open_statuses ~w(pending waiting)
  # `last_used_at` is bumped at most this often (the idle cap's clock).
  @touch_every_s 60

  @link_prefix "eup_"
  @session_prefix "eul_"
  @owner_chars 22
  @random_chars 43

  @doc "Seconds a minted link may wait to be redeemed."
  def link_ttl_seconds, do: @link_ttl_s
  @doc "Seconds a redeemed session may sit idle."
  def session_idle_seconds, do: @session_idle_s
  @doc "Seconds a redeemed session lives at most."
  def session_max_seconds, do: @session_max_s
  @doc "Seconds an import link lives (the later ChatGPT import layer)."
  def import_max_seconds, do: @import_max_s
  @doc "The result statuses of an import's file that has not ended."
  def open_statuses, do: @open_statuses
  @doc "Most files one link may take."
  def max_files, do: @max_files
  @doc "Unredeemed live page links, and open imports, one user may hold."
  def max_unredeemed, do: @max_unredeemed

  @doc "The session token prefix (`TokenResolver` routes it here)."
  def session_prefix, do: @session_prefix

  @doc """
  Whether a layer of upload links is on. `:links` (the default): the
  `mcp_upload_links` flag (default off) and direct transfer
  (`Direct.enabled?/0`). `:widget`, the MCP Apps upload widget: `:links`
  plus the `mcp_upload_widget` flag (default off). `:file_params`, the
  ChatGPT file import: `:links` plus the `mcp_file_params` flag (default
  off; `Engram.Attachments.RemoteImport.enabled?/0` adds the staging
  bucket). Every later layer requires `:links` here, so that one flag
  turns them all off.
  """
  @spec enabled?(:links | :widget | :file_params) :: boolean()
  def enabled?(layer \\ :links)

  def enabled?(:links),
    do: ServiceConfig.get(:mcp_upload_links, false) == true and Direct.enabled?()

  def enabled?(:widget),
    do: enabled?(:links) and ServiceConfig.get(:mcp_upload_widget, false) == true

  def enabled?(:file_params),
    do: enabled?(:links) and ServiceConfig.get(:mcp_file_params, false) == true

  # ── Mint ───────────────────────────────────────────────────────────

  @doc """
  Mints a link into `vault`'s `folder` (cleaned like any folder target:
  `../x` lands in `x`, `..` alone is refused; empty means the vault root).
  `opts`: `max_files` (1 to #{@max_files}, default #{@default_files}),
  `max_total_bytes` (default 1 GiB, at most 10 GiB, and never past the
  plan's remaining attachment quota; advisory, every file re-checks the
  quota), `issuer` (`{:grant, gid}`, `{:api_key, id}` or nil for the
  user's own session).

  `{:ok, %{token: raw, link: link, folder: folder}}`, or `{:error,
  :disabled | :too_many_links | :invalid_path | {:invalid, field}}`.
  """
  @spec mint(User.t(), map(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def mint(%User{} = user, vault, folder, opts \\ []) do
    with :ok <- if(enabled?(), do: :ok, else: {:error, :disabled}),
         {:ok, folder} <- clean_folder(folder),
         {:ok, max_files} <- max_files_opt(opts[:max_files]),
         {:ok, max_bytes} <- max_bytes_opt(user, opts[:max_total_bytes]),
         {:ok, issuer} <- issuer_fields(opts[:issuer]),
         {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, dek} <- Crypto.get_dek(user) do
      id = Ecto.UUID.generate()
      token = OneTimeToken.raw(prefix: @link_prefix <> encode_owner(user.id))
      {folder_ct, folder_n} = Envelope.encrypt(folder, dek, folder_aad(id))
      now = DateTime.utc_now(:second)
      expires = DateTime.add(now, @link_ttl_s)

      row =
        Map.merge(issuer, %{
          id: id,
          user_id: user.id,
          vault_id: vault.id,
          kind: "page",
          token_hash: OneTimeToken.hash(token),
          folder_ciphertext: folder_ct,
          folder_nonce: folder_n,
          max_bytes: max_bytes,
          max_files: max_files,
          expires_at: expires,
          purge_after: expires
        })

      user.id
      |> Repo.with_tenant(fn ->
        # The per-user cap, under the user's start lock so two mints cannot
        # both take the last slot.
        :ok = Uploads.lock_starts!(user)

        if at_cap?(user, "page", now) do
          {:error, :too_many_links}
        else
          {1, [link]} = Repo.insert_all(UploadLink, [row], returning: true)
          {:ok, %{token: token, link: link, folder: folder}}
        end
      end)
      |> case do
        {:ok, result} -> result
        {:error, _} = err -> err
      end
    end
  end

  # The one per-user cap, for both kinds: at most `max_unredeemed/0` open
  # links of `kind`. Callers hold `Uploads.lock_starts!/1`, so two calls
  # cannot both take the last slot.
  defp at_cap?(user, kind, now), do: open_count(user, kind, now) >= @max_unredeemed

  # Open, per kind, through the `user_id` index: a page link not yet
  # redeemed and live; an import whose sources are not yet dropped (finished
  # imports drop them) and not past `purge_after` (a stuck one frees its slot
  # after `import_max_seconds/0`).
  defp open_count(user, "page", now) do
    Repo.one(
      from(l in UploadLink,
        where:
          l.user_id == ^user.id and l.kind == "page" and is_nil(l.redeemed_at) and
            l.expires_at > ^now,
        select: count()
      )
    )
  end

  defp open_count(user, "import", now) do
    Repo.one(
      from(l in UploadLink,
        where:
          l.user_id == ^user.id and l.kind == "import" and not is_nil(l.sources_ct) and
            l.purge_after > ^now,
        select: count()
      )
    )
  end

  @doc """
  A link's folder, cleaned: `{:ok, ""}` for the vault root, `{:error,
  :invalid_path}` for one that cleans to nothing or names a reserved
  directory.
  """
  @spec clean_folder(term()) :: {:ok, String.t()} | {:error, :invalid_path}
  def clean_folder(folder) when is_binary(folder), do: PathSanitizer.sanitize_target(folder)
  def clean_folder(nil), do: {:ok, ""}
  def clean_folder(_folder), do: {:error, :invalid_path}

  defp max_files_opt(nil), do: {:ok, @default_files}
  defp max_files_opt(n) when is_integer(n) and n >= 1 and n <= @max_files, do: {:ok, n}
  defp max_files_opt(_n), do: {:error, {:invalid, :max_files}}

  defp max_bytes_opt(user, requested)
       when is_nil(requested) or (is_integer(requested) and requested > 0) do
    {:ok,
     [requested || @max_bytes_default, @max_bytes_ceiling, remaining_quota(user)]
     |> Enum.reject(&is_nil/1)
     |> Enum.min()}
  end

  defp max_bytes_opt(_user, _requested), do: {:error, {:invalid, :max_total_bytes}}

  defp remaining_quota(user) do
    case Engram.Billing.effective_limit(user, :attachment_bytes_cap) do
      n when is_integer(n) and n >= 0 ->
        {:ok, %{used_bytes: used}} = Attachments.storage_usage(user)
        max(n - used, 0)

      _ ->
        nil
    end
  end

  defp issuer_fields({:grant, gid}) when is_binary(gid) do
    case Ecto.UUID.cast(gid) do
      {:ok, gid} -> {:ok, %{grant_id: gid}}
      :error -> {:error, {:invalid, :issuer}}
    end
  end

  defp issuer_fields({:api_key, id}) when is_binary(id), do: {:ok, %{api_key_id: id}}
  defp issuer_fields(nil), do: {:ok, %{}}
  defp issuer_fields(_issuer), do: {:error, {:invalid, :issuer}}

  # ── Redeem ─────────────────────────────────────────────────────────

  @doc """
  Redeems a link token once (spec section 4.3): in one transaction, by its
  hash under `FOR UPDATE`, a live unredeemed `page` link of a live account
  whose issuer is still live becomes a session. `{:ok, reply}` with the
  session token and what the page shows, or `{:error, :link_unavailable}`
  for every failure (used, expired, revoked, unknown, flag off): one
  answer, so they are indistinguishable.
  """
  @type redeem_reply :: %{
          session_token: String.t(),
          vault: map(),
          owner_hint: String.t(),
          folder: String.t(),
          max_files: pos_integer(),
          max_bytes: pos_integer(),
          used_files: non_neg_integer(),
          used_bytes: non_neg_integer(),
          formats: [pos_integer(), ...],
          part_size: pos_integer(),
          blocked_extensions: [String.t()],
          session_expires_at: DateTime.t()
        }

  @spec redeem(term()) :: {:ok, redeem_reply()} | {:error, :link_unavailable}
  def redeem(token) do
    with true <- enabled?(),
         {:ok, user} <- owner(@link_prefix, token),
         {:ok, link, session} <- redeem_txn(user, token),
         {:ok, vault} <- Engram.Vaults.get_vault(user, link.vault_id),
         {:ok, folder} <- folder(user, link) do
      {:ok,
       %{
         session_token: session,
         vault: %{id: vault.id, name: vault.name},
         owner_hint: mask_email(user.email),
         folder: folder,
         max_files: link.max_files,
         max_bytes: link.max_bytes,
         used_files: link.used_files,
         used_bytes: link.used_bytes,
         formats: Direct.formats(nil),
         part_size: Uploads.part_size(),
         blocked_extensions: Engram.Billing.advertised_blocked_extensions(),
         session_expires_at: link.session_expires_at
       }}
    else
      _ -> {:error, :link_unavailable}
    end
  end

  defp redeem_txn(user, token) do
    hash = OneTimeToken.hash(token)
    session = OneTimeToken.raw(prefix: @session_prefix <> encode_owner(user.id))
    now = DateTime.utc_now(:second)
    session_expires = DateTime.add(now, @session_max_s)

    Repo.with_tenant(user.id, fn ->
      link =
        Repo.one(
          from(l in UploadLink,
            where: l.user_id == ^user.id and l.token_hash == ^hash and l.kind == "page",
            lock: "FOR UPDATE"
          )
        )

      if link != nil and is_nil(link.redeemed_at) and
           DateTime.compare(link.expires_at, now) == :gt and
           issuer_live?(link) do
        {1, [link]} =
          Repo.update_all(
            from(l in UploadLink, where: l.id == ^link.id, select: l),
            set: [
              redeemed_at: now,
              session_hash: OneTimeToken.hash(session),
              session_expires_at: session_expires,
              last_used_at: now,
              purge_after: session_expires
            ]
          )

        {:ok, link, session}
      else
        {:error, :link_unavailable}
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, _} -> {:error, :link_unavailable}
    end
  end

  # ── Session ────────────────────────────────────────────────────────

  @doc """
  Resolves a session token (`TokenResolver`, surface `:upload_link` only):
  `{:ok, user, link}` while the session is within its absolute and idle
  caps, its issuer is live and the flag is on; `{:error, :invalid_token}`
  otherwise. Bumps `last_used_at` at most once a minute.
  """
  @spec resolve_session(term()) :: {:ok, User.t(), UploadLink.t()} | {:error, :invalid_token}
  def resolve_session(token) do
    with true <- enabled?(),
         {:ok, user} <- owner(@session_prefix, token),
         %UploadLink{} = link <- by_session(user, OneTimeToken.hash(token)),
         true <- live_session?(link, DateTime.utc_now()),
         true <- issuer_live?(link) do
      {:ok, user, touch(user, link)}
    else
      _ -> {:error, :invalid_token}
    end
  end

  defp by_session(user, hash) do
    {:ok, link} =
      Repo.with_tenant(user.id, fn ->
        Repo.one(from(l in UploadLink, where: l.user_id == ^user.id and l.session_hash == ^hash))
      end)

    link
  end

  defp live_session?(%UploadLink{session_expires_at: %DateTime{} = cap} = link, now) do
    idle_cap = DateTime.add(link.last_used_at || link.redeemed_at, @session_idle_s)
    DateTime.compare(cap, now) == :gt and DateTime.compare(idle_cap, now) == :gt
  end

  defp live_session?(_link, _now), do: false

  defp touch(user, %UploadLink{last_used_at: last} = link) do
    now = DateTime.utc_now(:second)

    if last && DateTime.diff(now, last) < @touch_every_s do
      link
    else
      {:ok, _} =
        Repo.with_tenant(user.id, fn ->
          Repo.update_all(from(l in UploadLink, where: l.id == ^link.id),
            set: [last_used_at: now]
          )
        end)

      %{link | last_used_at: now}
    end
  end

  @doc """
  Whether the credential that minted `link` is still live: a grant-minted
  link dies with the grant (the `:oauth_grant` cache every request reads);
  an API key's links are deleted with the key (foreign key cascade), so a
  row that exists has a live key.
  """
  @spec issuer_live?(UploadLink.t()) :: boolean()
  def issuer_live?(%UploadLink{grant_id: gid, user_id: user_id}) when is_binary(gid),
    do: Engram.OAuth.grant_live?(gid, user_id)

  def issuer_live?(%UploadLink{}), do: true

  # The token's owner, a live account (not deleted, not paused).
  defp owner(prefix, token) when is_binary(token) do
    with <<^prefix::binary-size(4), owner::binary-size(@owner_chars),
           _random::binary-size(@random_chars)>> <- token,
         {:ok, raw} <- Base.url_decode64(owner, padding: false),
         {:ok, user_id} <- Ecto.UUID.load(raw),
         %User{deleted_at: nil} = user <- Accounts.get_user(user_id),
         :ok <- Engram.ClientGate.paused(user) do
      {:ok, user}
    else
      _ -> :error
    end
  end

  defp owner(_prefix, _token), do: :error

  defp encode_owner(user_id), do: Base.url_encode64(Ecto.UUID.dump!(user_id), padding: false)

  # ── Scope ──────────────────────────────────────────────────────────

  @doc "The link's folder, decrypted (`\"\"` is the vault root)."
  @spec folder(User.t(), UploadLink.t()) :: {:ok, String.t()} | {:error, :link_unavailable}
  def folder(user, %UploadLink{} = link) do
    with {:ok, dek} <- Crypto.get_dek(user),
         {:ok, folder} <-
           Envelope.decrypt(link.folder_ciphertext, link.folder_nonce, dek, folder_aad(link.id)) do
      {:ok, folder}
    else
      # A DEK rotation since the mint: the folder is under the retired key,
      # and the link fails closed (it lives hours at most).
      _ -> {:error, :link_unavailable}
    end
  end

  @typedoc "One file's answer from `reserve/2`."
  @type reservation :: :ok | {:error, {:link_limit, :files | :bytes}}

  @doc """
  Reserves one file and its bytes on the link per entry of `sizes`, in
  order, inside the caller's transaction: the link row is locked once
  (`FOR UPDATE`, so concurrent starts cannot both take the last slot), the
  entries are admitted in memory and the counters move in one update. Two
  statements whatever the batch size. Each entry answers `:ok` or `{:error,
  {:link_limit, :files | :bytes}}` (files first when both would pass).
  Aborted sessions do not refund. A single size answers for itself.
  """
  @spec reserve(UploadLink.t(), non_neg_integer() | [non_neg_integer()]) ::
          reservation() | [reservation()]
  def reserve(%UploadLink{} = link, bytes) when is_integer(bytes),
    do: link |> reserve([bytes]) |> hd()

  def reserve(%UploadLink{}, []), do: []

  def reserve(%UploadLink{id: id}, sizes) when is_list(sizes) do
    case Repo.one(
           from(l in UploadLink,
             where: l.id == ^id,
             lock: "FOR UPDATE",
             select: {l.used_files, l.used_bytes, l.max_files, l.max_bytes}
           )
         ) do
      # Purged or cascaded away since the session resolved: nothing fits.
      nil ->
        Enum.map(sizes, fn _ -> {:error, {:link_limit, :files}} end)

      {files, bytes, max_files, max_bytes} ->
        {results, {files2, bytes2}} =
          Enum.map_reduce(sizes, {files, bytes}, fn size, {f, b} ->
            cond do
              f + 1 > max_files -> {{:error, {:link_limit, :files}}, {f, b}}
              b + size > max_bytes -> {{:error, {:link_limit, :bytes}}, {f, b}}
              true -> {:ok, {f + 1, b + size}}
            end
          end)

        if files2 != files do
          Repo.update_all(from(l in UploadLink, where: l.id == ^id),
            set: [used_files: files2, used_bytes: bytes2]
          )
        end

        results
    end
  end

  @doc """
  Gives back one file and `bytes` reserved by `reserve/2` on an `import`
  link, when the server itself abandons that file's attempt (a pull that
  failed before or after its session opened) and will retry it. Page links
  never refund (a browser could replay forever); an import link's client is
  the server, which retries a file at most once per attempt it abandoned.
  """
  @spec release(User.t(), UploadLink.t(), non_neg_integer()) :: :ok
  def release(%User{} = user, %UploadLink{id: id, kind: "import"}, bytes)
      when is_integer(bytes) do
    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.update_all(
          from(l in UploadLink,
            where: l.id == ^id and l.kind == "import",
            update: [
              set: [
                used_files: fragment("greatest(? - 1, 0)", l.used_files),
                used_bytes: fragment("greatest(? - ?::bigint, 0)", l.used_bytes, ^bytes)
              ]
            ]
          ),
          []
        )
      end)

    :ok
  end

  # ── Import links (ChatGPT `openai/fileParams`, spec section 7.2) ──

  @doc """
  The `import` link for `files` (each `%{"download_url", "file_id",
  "name", "mime_type"}`, already checked; no `download_url` when it was
  refused) into `vault`'s `folder`: the
  authorization envelope of a server-side pull. One row per user and set of
  file ids (`files_key`), so a repeat call within the row's life returns
  the same row instead of a second import.

  A new row: `max_files` = the file count, `max_bytes` as `mint/4`, the
  folder encrypted like a page link's, the sources sealed under the user's
  DEK, every file `pending` (`link_refused` without a URL), `purge_after` =
  now + #{div(@import_max_s, 3600)} h. With no URL at all no row is made.

  An existing row (a re-run, which also carries fresh `download_url`s):
  `plan` says, from the locked results, which files are `pending` again.
  Those take their new URL, and `purge_after` moves to now +
  #{div(@import_max_s, 3600)} h in the same update. A saved file that left
  the vault, and one refused at the seal, gives its slot back. The link gets a
  fresh byte allowance when a finished file is pulled again, never on a poll.

  At most #{@max_unredeemed} imports per user are open (sources not yet
  dropped) at once: a new row, or a re-run reopening a finished one, past
  that is `{:error, :too_many_links}`, so a looping agent cannot fill the
  table or the import queue. A re-run of an open import always answers.

  `{:ok, link, :new | :existing}` or `{:error, :invalid_path | :disabled |
  :links_refused | :too_many_links}`.
  `opts`: `issuer` (as `mint/4`), `plan` (`(results, held_ids -> {results,
  gone})`, where `held_ids` are the files whose URL the row still holds and
  `gone` counts the files that give their slot back; default: no change).
  """
  @spec import_link(User.t(), map(), term(), [map()], keyword()) ::
          {:ok, UploadLink.t(), :new | :existing} | {:error, term()}
  def import_link(%User{} = user, vault, folder, [_ | _] = files, opts \\ []) do
    with :ok <- if(enabled?(:file_params), do: :ok, else: {:error, :disabled}),
         {:ok, folder} <- clean_folder(folder),
         {:ok, issuer} <- issuer_fields(opts[:issuer]),
         {:ok, user} <- Crypto.ensure_user_dek(user),
         {:ok, dek} <- Crypto.get_dek(user) do
      key = files_key(vault, files)

      case existing_import(user, key) do
        %UploadLink{} = link ->
          refresh_import(user, dek, link, files, opts[:plan] || fn results, _ -> {results, 0} end)

        nil ->
          if Enum.any?(files, & &1["download_url"]),
            do: insert_import(user, vault, dek, {folder, key, issuer}, files),
            else: {:error, :links_refused}
      end
    end
  end

  @doc """
  The idempotency key of a set of files into a vault: SHA-256 (hex) of the
  vault id and the sorted file ids, so the same files into another vault
  are another import.
  """
  @spec files_key(map(), [map()]) :: String.t()
  def files_key(vault, files),
    do:
      [vault.id | files |> Enum.map(& &1["file_id"]) |> Enum.sort()]
      |> Enum.join("\n")
      |> OneTimeToken.hash()

  defp existing_import(user, key) do
    {:ok, link} =
      Repo.with_tenant(user.id, fn ->
        Repo.one(
          from(l in UploadLink,
            where: l.user_id == ^user.id and l.kind == "import" and l.files_key == ^key
          )
        )
      end)

    link
  end

  defp insert_import(user, vault, dek, {folder, key, issuer}, files) do
    id = Ecto.UUID.generate()
    {folder_ct, folder_n} = Envelope.encrypt(folder, dek, folder_aad(id))
    {sources_ct, sources_n} = seal_sources(files, dek, id)
    now = DateTime.utc_now(:second)
    purge = DateTime.add(now, @import_max_s)
    {:ok, max_bytes} = max_bytes_opt(user, nil)

    row =
      Map.merge(issuer, %{
        id: id,
        user_id: user.id,
        vault_id: vault.id,
        kind: "import",
        folder_ciphertext: folder_ct,
        folder_nonce: folder_n,
        max_bytes: max_bytes,
        max_files: length(files),
        expires_at: purge,
        purge_after: purge,
        sources_ct: sources_ct,
        sources_nonce: sources_n,
        results:
          Map.new(files, fn f ->
            status = if f["download_url"], do: "pending", else: "link_refused"
            {f["file_id"], %{"status" => status}}
          end),
        files_key: key
      })

    {:ok, inserted} =
      Repo.with_tenant(user.id, fn ->
        # The per-user cap, under the user's start lock so two calls cannot
        # both take the last slot.
        :ok = Uploads.lock_starts!(user)

        if at_cap?(user, "import", now) do
          # Over the cap, a concurrent call with the same files may still
          # have created this row: that is a re-run, not new work.
          existing_import(user, key) || :too_many_links
        else
          Repo.insert_all(UploadLink, [row],
            on_conflict: :nothing,
            conflict_target: {:unsafe_fragment, "(user_id, files_key) WHERE kind = 'import'"},
            returning: true
          )
        end
      end)

    case inserted do
      :too_many_links ->
        {:error, :too_many_links}

      %UploadLink{} = link ->
        {:ok, link, :existing}

      {1, [link]} ->
        {:ok, link, :new}

      # A concurrent call with the same files won the insert: answer its row.
      {0, []} ->
        case existing_import(user, key) do
          %UploadLink{} = link -> {:ok, link, :existing}
          nil -> {:error, :link_unavailable}
        end
    end
  end

  # A re-run: new URLs for every file the import may still pull, and a later
  # `purge_after`, in one update under the row lock.
  defp refresh_import(user, dek, link, files, plan) do
    now = DateTime.utc_now(:second)

    {:ok, result} =
      Repo.with_tenant(user.id, fn ->
        # A finished import (its sources dropped) that a re-run reopens is
        # new work: it counts against the open-import cap. Whether it is
        # finished is read from the locked row, not `link` (read before the
        # lock: the job may drop the sources in between), so the start lock
        # is always taken, before the row lock, the order `Direct.start/4`
        # takes them in.
        :ok = Uploads.lock_starts!(user)

        locked =
          Repo.one(from(l in UploadLink, where: l.id == ^link.id, lock: "FOR UPDATE"))

        results = locked.results || %{}
        held = held_sources(locked, dek)
        {next, gone} = plan.(results, Map.keys(held))

        open? = fn id -> get_in(next, [id, "status"]) in @open_statuses end

        # Only files still to pull keep a URL: this call's, else the held one.
        sources =
          for %{"file_id" => id} = file <- files,
              open?.(id),
              source = if(file["download_url"], do: file, else: held[id]),
              do: source

        # A finished file pulled again, not a poll of one still open.
        reopened? =
          Enum.any?(next, fn {id, r} ->
            r["status"] in @open_statuses and
              get_in(results, [id, "status"]) not in @open_statuses
          end)

        fresh? = Enum.any?(files, &(&1["download_url"] && open?.(&1["file_id"])))

        cond do
          not fresh? and next == results ->
            locked

          fresh? and is_nil(locked.sources_ct) and at_cap?(user, "import", now) ->
            :too_many_links

          true ->
            set =
              [results: next] ++
                if(reopened? or gone > 0, do: refund(user, locked, gone), else: []) ++
                if(fresh?, do: reopen(sources, dek, locked.id, now), else: [])

            {1, [updated]} =
              Repo.update_all(
                from(l in UploadLink, where: l.id == ^locked.id, select: l),
                set: set
              )

            updated
        end
      end)

    case result do
      :too_many_links -> {:error, :too_many_links}
      %UploadLink{} = link -> {:ok, link, :existing}
    end
  end

  defp held_sources(locked, dek) do
    case open_sources(locked, dek) do
      {:ok, sources} -> Map.new(sources, &{&1["file_id"], &1})
      # Sealed under a retired key: the job could not open them either.
      {:error, _} -> %{}
    end
  end

  defp reopen(sources, dek, id, now) do
    {ct, nonce} = seal_sources(sources, dek, id)
    until = DateTime.add(now, @import_max_s)
    [sources_ct: ct, sources_nonce: nonce, purge_after: until, expires_at: until]
  end

  # Saved files that left the vault are pulled again: their slots come back,
  # and the byte allowance is what a new import would get on top of what this
  # one used.
  defp refund(user, locked, gone) do
    {:ok, fresh} = max_bytes_opt(user, nil)
    [used_files: max(locked.used_files - gone, 0), max_bytes: locked.used_bytes + fresh]
  end

  @doc "An `import` link of `user` by id, or nil."
  @spec get_import(User.t(), term()) :: UploadLink.t() | nil
  def get_import(%User{} = user, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        {:ok, link} =
          Repo.with_tenant(user.id, fn ->
            Repo.one(
              from(l in UploadLink,
                where: l.id == ^id and l.user_id == ^user.id and l.kind == "import"
              )
            )
          end)

        link

      :error ->
        nil
    end
  end

  @doc """
  An `import` link's sources, opened under the user's DEK: `{:ok, files}`,
  `{:ok, []}` once every file ended (the column is nulled), or `{:error,
  :link_unavailable}` (a DEK rotation since the import started: it fails
  closed and the user re-runs the tool).
  """
  @spec sources(User.t(), UploadLink.t()) :: {:ok, [map()]} | {:error, :link_unavailable}
  def sources(user, %UploadLink{} = link) do
    with {:ok, dek} <- Crypto.get_dek(user), do: open_sources(link, dek)
  end

  defp open_sources(%UploadLink{sources_ct: nil}, _dek), do: {:ok, []}

  defp open_sources(%UploadLink{} = link, dek) do
    with {:ok, json} <-
           Envelope.decrypt(link.sources_ct, link.sources_nonce, dek, sources_aad(link.id)),
         {:ok, files} when is_list(files) <- Engram.Json.decode(json) do
      {:ok, files}
    else
      _ -> {:error, :link_unavailable}
    end
  end

  defp seal_sources(files, dek, id) do
    files
    |> Enum.filter(& &1["download_url"])
    |> Enum.map(&Map.take(&1, ~w(download_url file_id name mime_type)))
    |> Engram.Json.encode!()
    |> Envelope.encrypt(dek, sources_aad(id))
  end

  @doc """
  Records one file's result on an `import` link (codes and ids, never
  names or URLs), merged into `results` in one statement.
  """
  @spec put_result(User.t(), UploadLink.t(), String.t(), map()) :: :ok
  def put_result(user, %UploadLink{id: id}, file_id, %{"status" => _} = result) do
    {:ok, _} =
      Repo.with_tenant(user.id, fn ->
        Repo.update_all(
          from(l in UploadLink,
            where: l.id == ^id and l.kind == "import",
            update: [
              set: [
                results:
                  fragment(
                    "coalesce(?, '{}'::jsonb) || jsonb_build_object(?::text, ?::jsonb)",
                    l.results,
                    ^file_id,
                    ^result
                  )
              ]
            ]
          ),
          []
        )
      end)

    :ok
  end

  @doc """
  Rewrites an `import` link's results with `fun` under the row lock, so it
  cannot undo a result the job writes meanwhile.
  """
  @spec update_results(User.t(), UploadLink.t(), (map() -> map())) :: :ok
  def update_results(user, %UploadLink{id: id}, fun) do
    Repo.with_tenant!(user.id, fn ->
      mine = from(l in UploadLink, where: l.id == ^id and l.kind == "import")

      _ =
        with %UploadLink{} = locked <- Repo.one(lock(mine, "FOR UPDATE")),
             results = locked.results || %{},
             next when next != results <- fun.(results) do
          Repo.update_all(mine, set: [results: next])
        end

      :ok
    end)
  end

  @doc """
  Nulls an `import` link's sealed sources once every file ended. Decided on
  the row as it stands, in the one statement: a repeat call that reopened a
  file since the job last read the results keeps its fresh URL, and the
  answer is `:open`.
  """
  @spec drop_sources(User.t(), UploadLink.t()) :: :ok | :open
  def drop_sources(user, %UploadLink{id: id}) do
    {dropped, _} =
      Repo.with_tenant!(user.id, fn ->
        Repo.update_all(
          from(l in UploadLink,
            where:
              l.id == ^id and l.kind == "import" and
                fragment(
                  "NOT EXISTS (SELECT 1 FROM jsonb_each(coalesce(?, '{}'::jsonb)) AS r WHERE r.value->>'status' = ANY(?))",
                  l.results,
                  type(^@open_statuses, {:array, :string})
                )
          ),
          set: [sources_ct: nil, sources_nonce: nil]
        )
      end)

    if dropped == 1, do: :ok, else: :open
  end

  defp sources_aad(id), do: Crypto.aad_for_row(:upload_links, :sources, id)

  # ── Sweep ──────────────────────────────────────────────────────────

  @doc """
  Deletes links past `purge_after`, at most `limit` per call, with `repo`
  (the maintenance repo, cross-tenant). Never keyed on `expires_at`: that is
  the 15-minute redeem deadline, and a redeemed session lives on to its own
  cap. Returns how many rows went.
  """
  @spec purge_expired(module(), DateTime.t(), pos_integer()) :: non_neg_integer()
  def purge_expired(repo, now \\ DateTime.utc_now(), limit \\ 1_000) do
    ids = from(l in UploadLink, where: l.purge_after < ^now, select: l.id, limit: ^limit)

    {n, _} =
      Repo.cross_tenant(fn ->
        repo.delete_all(from(l in UploadLink, where: l.id in subquery(ids)))
      end)

    n
  end

  defp folder_aad(id), do: Crypto.aad_for_row(:upload_links, :folder, id)

  defp mask_email(email) when is_binary(email) do
    case String.split(email, "@", parts: 2) do
      [<<first::utf8, _::binary>>, domain] -> <<first::utf8>> <> "***@" <> domain
      _ -> "***"
    end
  end

  defp mask_email(_email), do: "***"
end
