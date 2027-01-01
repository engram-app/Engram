defmodule EngramWeb.UserChannel do
  @moduledoc """
  Per-user notification channel. Topic: `"user:{user_id}"`.

  Read-only from the client's perspective — used by the FTUX vault page to
  wait for `vault_created` and `vault_populated` events when an Obsidian
  user is mid-plugin-install. Server broadcasts via
  `EngramWeb.Endpoint.broadcast("user:{id}", "vault_created", payload)`.

  Auth: socket.assigns.current_user.id must match the topic's user_id.
  """

  use Phoenix.Channel

  alias Engram.Attachments.Direct
  alias Engram.Permissions
  alias EngramWeb.ChannelGate

  # `vault_created` carries the DECRYPTED vault name and `vault_populated`
  # carries a vault id, so both are vault-scoped facts and a credential
  # restricted away from that vault must not see them. Intercepting is what
  # gives each subscriber its own decision point; a bare broadcast fans out to
  # every joined socket on the topic, scoped or not.
  #
  # The join itself is NOT refused for a scoped credential, even though that
  # would be a smaller change: the Obsidian plugin joins `user:{id}` on every
  # socket open purely to read `plan` off the join reply
  # (`plugin/src/channel.ts`), and an OAuth-linked install holds a vault-scoped
  # grant. Refusing the join would strip plan state from exactly those
  # first-party users. `subscription_activated` is deliberately not intercepted
  # for the same reason — it names no vault, and it is the plugin's live plan
  # feed.
  intercept ["vault_created", "vault_populated"]

  # Server features the plugin checks before using them, because a self-hosted
  # backend can be older than the plugin talking to it. Add a key when a new
  # wire shape ships; drop it with its compat shim
  # (docs/context/plugin-compat-shims.md).
  # `crdt_diff_refusal`: a diff whose deps the server lacks is refused
  # without opening a room. Read from the join reply, which comes from the
  # task holding this socket (/health can hit another task mid-deploy).
  #
  # A function, not a module attribute: the multipart answer depends on the
  # configured storage adapter, which is runtime config.
  @doc "Server features, also sent on the sync join reply (the web app never joins `user:`)."
  # No @spec: literal map body (dialyzer contract_supertype; same as Uploads.part_size/0).
  def features do
    base = %{
      # What the plugin is refused below, and what to install. Read from the
      # one function every gate uses, so a client can self-pause before a write.
      plugin_floor: plugin_floor(nil),
      raw_attachment_upload: true,
      raw_attachment_download: true,
      crdt_diff_refusal: true,
      # The `folder_op` frame and `folder_changed` events (#2523 S4): always
      # on since release Q2 (`Engram.Folders.Wire`).
      folder_ops: true,
      # `POST /api/attachments/hash-match`: a syncing client skips downloading
      # files it already holds byte-identical.
      attachment_hash_match: true,
      # Every attachment upload route takes `base_hash` and refuses a stale one
      # (`version_conflict`), and a retry of a landed upload is not stale
      # (Engram-obsidian#662).
      attachment_base_hash: true,
      # `POST /api/attachments/batch-delete` stamps the caller's `X-Device-Id`
      # on every delete broadcast, so the plugin can batch its deletes without
      # applying its own echo (since #2360, engram 0.70.0).
      attachment_batch_delete_origin: true,
      # The web app has no plan feed (it never joins `user:`), so it gets the
      # executable list here to refuse those files before the upload dialog.
      blocked_extensions: Engram.Billing.advertised_blocked_extensions(),
      # Direct-to-S3 client-sealed transfer (#2896): the service flag and a
      # store that presigns. `features/1` withholds it from an OAuth grant.
      direct_attachments: Direct.enabled?(),
      # The web app reads the vault tree in pages (`Engram.VaultTree`).
      paged_vault_tree: Engram.VaultTree.enabled?(),
      # The attachment formats a client may seal for direct upload (spec
      # 2026-12-16 section 8). `features/1` adds 3 for a credential the
      # direct routes accept, with the `attachments_v3` write flag on.
      attachment_formats: [2]
    }

    if Engram.Storage.adapter().multipart?() do
      Map.merge(base, %{
        chunked_attachment_upload: true,
        attachment_part_size: Engram.Attachments.Uploads.part_size()
      })
    else
      Map.put(base, :chunked_attachment_upload, false)
    end
  end

  @doc """
  `features/0` for the socket whose `assigns` asked: `direct_attachments`
  only where the direct routes accept its credential (not an OAuth grant),
  `attachment_formats` `[2, 3]` only there with the v3 write flag on, and
  `plugin_floor` with the user's own minimum.
  """
  def features(assigns) do
    claims = assigns[:oauth_claims]

    Map.merge(features(), %{
      direct_attachments: Direct.advertised?(claims),
      attachment_formats: Direct.formats(claims),
      plugin_floor: plugin_floor(assigns[:current_user])
    })
  end

  defp plugin_floor(user) do
    nil
    |> Engram.PluginVersion.recovery_fields(Engram.ClientGate.minimum(user))
    |> Map.take([:min_version, :update_to])
  end

  @impl true
  def join("user:" <> user_id_str, _params, socket) do
    user = socket.assigns.current_user

    if to_string(user.id) == user_id_str do
      # Deletion only. Suspension and onboarding are deliberately NOT gated
      # here — a suspended user needs `subscription_activated` to pay their
      # way out, and the FTUX vault screen blocks on `vault_created` /
      # `vault_populated` before onboarding is complete. Deletion has no such
      # exemption on the HTTP side and gets none here. (#1435)
      # A revoked grant is refused even if its disconnect broadcast never
      # reached this socket (`ChannelGate.vault_scope/1`).
      # A quarantined account holds no `user:` socket either. This channel
      # carries no note content, but it is the plan/vault event feed and a
      # dropped abuser would otherwise just reconnect here. A lift drops the
      # paused sockets (`ClientLocks.lift_quarantine/2`), so the client rejoins
      # and is admitted at once.
      with :ok <- ChannelGate.check_not_deleted(user),
           :ok <- Engram.ClientGate.paused(user),
           scope when scope != :revoked <- ChannelGate.vault_scope(socket.assigns) do
        # Every client idles on this topic, so it is where a runtime floor
        # change reaches live sockets (`Engram.Admin.ClientLocks`).
        :ok = Phoenix.PubSub.subscribe(Engram.PubSub, Engram.Admin.ClientLocks.topic())

        {:ok, %{plan: Engram.Billing.plan_state(user), features: features(socket.assigns)},
         socket}
      else
        :revoked -> {:error, %{reason: "unauthorized"}}
        {:error, payload} -> {:error, payload}
      end
    else
      {:error, %{reason: "unauthorized"}}
    end
  end

  # Server-push-only is a CLIENT convention; Phoenix does not enforce it.
  # `Phoenix.Channel.Server.handle_info/2` dispatches inbound events straight
  # to `socket.channel.handle_in/3`, so with no clause here any frame a client
  # sends raises UndefinedFunctionError and kills the channel process. This
  # topic is deliberately reachable before onboarding completes (the FTUX vault
  # screen needs it), which means it is reachable by accounts that have
  # accepted nothing and paid nothing — so it has to tolerate being talked to.
  # Ignore rather than reply: there is no client request shape to answer.
  @impl true
  def handle_in(_event, _payload, socket), do: {:noreply, socket}

  # A runtime plugin-floor set or lift: drop this socket if its plugin is
  # below the affected version, so it rejoins and is judged (set) or admitted
  # (lift). Other sockets are untouched, which bounds the reconnect herd to the
  # clients the change is about. One comparison per user channel per change.
  @impl true
  def handle_info({:client_gate_recheck, min_version}, socket) do
    if Engram.PluginVersion.below?(socket.assigns[:plugin_version], min_version),
      do:
        send(socket.transport_pid, %Phoenix.Socket.Broadcast{
          event: "disconnect",
          topic: socket.topic,
          payload: %{}
        })

    {:noreply, socket}
  end

  # Both intercepted events always carry `vault_id`; there is deliberately no
  # catch-all clause, so adding a third event to `intercept` above without
  # deciding its scope rule fails loudly rather than fanning out unfiltered.
  @impl true
  def handle_out(event, %{vault_id: vault_id} = payload, socket) do
    # The grant as it stands now: a vault narrowed away after join stops
    # receiving events at once, and a revoked grant receives none.
    if Permissions.decide(ChannelGate.vault_scope(socket.assigns), %{id: vault_id}, :read) == :ok,
      do: push(socket, event, payload)

    {:noreply, socket}
  end
end
