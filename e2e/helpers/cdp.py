"""CDP (Chrome DevTools Protocol) client for interacting with Obsidian runtime."""

from __future__ import annotations

import asyncio
import json
import logging
import time
from collections.abc import Awaitable, Callable
from typing import Any

import requests
import websockets

from helpers.latency import DELIVERY_TIMEOUT

logger = logging.getLogger(__name__)

PLUGIN_ID = "engram-vault-sync"
PLUGIN_PATH = f"app.plugins.plugins['{PLUGIN_ID}']"
ENGINE_PATH = f"{PLUGIN_PATH}.syncEngine"

# Identifies Obsidian's MAIN window among the CDP page targets. Obsidian 1.13
# opens Settings in its own Electron window, which is a second target with no
# `app` global. Probing for the global beats matching a title or URL: both
# windows are `app://obsidian.md/...`, and titles are localised.
MAIN_WINDOW_PROBE = "typeof app !== 'undefined' && !!app.workspace"

# Identifies whichever window currently renders OUR settings tab. On 1.12 that
# is the main window (Settings is a modal); on 1.13+ it is the separate
# settings window. Callers that query settings DOM must use this, not
# MAIN_WINDOW_PROBE.
#
# `.engram-tab-content` is the container `settings.ts` creates for the plugin's
# tab. Deliberately NOT `.engram-sync-center`: that class is added by
# `sync-center-render.ts` to the SHARED tab container and never removed —
# `contentEl.empty()` clears children, not classes — so it stays true after the
# user switches to Advanced or Connection, and would answer "is the Sync Center
# showing" with "has it ever shown".
SETTINGS_WINDOW_PROBE = "!!document.querySelector('.engram-tab-content')"


# Fake vault id tests may set to provoke the vault-switch gate; must never outlive a test.
SIMULATED_SWITCH_VAULT_ID = "__e2e_simulated_switch__"


class CdpError(Exception):
    pass


class CdpClient:
    def __init__(self, port: int = 9222, host: str = "127.0.0.1"):
        self.port = port
        self.host = host
        self._base_url = f"http://{host}:{port}"
        self._ws = None
        self._msg_id = 0
        # Resolved lazily by `_settings_ws_url`; dropped on any read failure.
        self._settings_ws = None
        self._logged_targets = False

    def retarget(self, port: int) -> None:
        """Point at a restarted Obsidian's new CDP port.

        The old socket belongs to a dead process (and maybe a closed event
        loop), so it is dropped, not closed.
        """
        self.__init__(port, self.host)

    def _list_page_targets(self) -> list[dict]:
        resp = requests.get(f"{self._base_url}/json", timeout=5)
        resp.raise_for_status()
        return [
            t
            for t in resp.json()
            if t.get("type") == "page" and t.get("webSocketDebuggerUrl")
        ]

    @staticmethod
    async def _probe_target(ws_url: str, expr: str) -> bool:
        """True if `expr` evaluates truthy in the target at `ws_url`.

        Short-lived connection on purpose: this runs before we have chosen a
        target, so it must not disturb `self._ws`.
        """
        try:
            async with websockets.connect(ws_url, open_timeout=5) as ws:
                await ws.send(
                    json.dumps(
                        {
                            "id": 1,
                            "method": "Runtime.evaluate",
                            "params": {"expression": expr, "returnByValue": True},
                        }
                    )
                )
                resp = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
                return bool(resp.get("result", {}).get("result", {}).get("value"))
        except Exception:
            return False

    async def _resolve_ws_url(self) -> str:
        """The debugger URL of the Obsidian window that owns `app`.

        Obsidian 1.13 moved Settings into a SEPARATE Electron window, so from
        the first `app.setting.open()` onward `/json` lists two page targets.
        This used to return `pages[0]` unfiltered, and the settings window
        sorts ahead of the app window — so every later `evaluate` landed in a
        window where `app` does not exist. That surfaced as
        `ReferenceError: app is not defined` across ~15 tests, which reads like
        a crashed renderer and is not one.

        Probing for the global rather than matching on a URL or title keeps
        this correct across Obsidian versions: on 1.12 there is one target and
        it matches; on 1.13+ the extra windows simply do not.
        """
        targets = self._list_page_targets()
        if not targets:
            raise CdpError("No CDP page targets available")

        # Log the target set ONCE per client, at the first resolve. The whole
        # 1.13 diagnosis rested on one inferred fact — that the extra target is
        # the settings window — and nobody had a `/json` dump to confirm it,
        # because nothing ever logged one. One line per Obsidian instance is
        # cheap; re-deriving this from 15 red tests is not.
        if not self._logged_targets:
            self._logged_targets = True
            # warning, not info: pytest's default capture shows warnings in
            # the report and swallows info, and the whole point of this line is
            # to be readable from a CI log after the fact.
            logger.warning(
                "[cdp:%s] %d page target(s): %s",
                self.port,
                len(targets),
                ", ".join(f"{t.get('title')!r} <{t.get('url')}>" for t in targets),
            )

        for target in targets:
            if await self._probe_target(target["webSocketDebuggerUrl"], MAIN_WINDOW_PROBE):
                return target["webSocketDebuggerUrl"]

        # Never silently fall back to targets[0]. That fallback is what turned
        # one environment change into 15 red tests with a misleading message.
        raise CdpError(
            f"No Obsidian app window among {len(targets)} CDP target(s) on port "
            f"{self.port}. Titles/URLs: "
            + ", ".join(f"{t.get('title')!r} <{t.get('url')}>" for t in targets)
        )

    async def _ensure_connected(self) -> None:
        """Ensure WebSocket is connected, reconnect if stale."""
        if self._ws is not None:
            try:
                pong = await self._ws.ping()
                await asyncio.wait_for(pong, timeout=2)
                return
            except Exception:
                await self._close()

        ws_url = await self._resolve_ws_url()
        self._ws = await websockets.connect(ws_url)

    async def _settings_ws_url(self) -> str:
        """Debugger URL of the window rendering the plugin's settings tab.

        On Obsidian 1.12 Settings is a modal in the main window, so this is the
        same target as `evaluate`. On 1.13+ Settings is its own Electron window
        and the settings DOM lives there — querying the main window returns
        empty forever, which is how `test_56` failed with "Issue ... did not
        appear in Sync Center within 30s" on a perfectly healthy plugin.

        RAISES when no window has it. It must NOT fall back to the main window:
        on 1.13 that answers every settings query with empty, so
        `assert groups_after == []` and `assert after == []` — the "the issue
        is gone" and "Clear emptied the log" assertions — would pass having
        proven nothing. Conflating "not open" with "empty" is the exact bug
        this whole change exists to remove; callers that need to wait should
        poll `wait_for_settings_window`.

        The resolved URL is CACHED. `_settings_evaluate` is called from 0.5s
        polling loops, and re-probing every target on every call costs an HTTP
        round trip plus a websocket handshake each — up to 10s per iteration
        against a slow window, which can eat a 30s budget before one real read
        happens and reproduce the very timeout being fixed. The cache is
        dropped whenever a read fails, so a closed or replaced window
        self-heals on the next call.
        """
        if self._settings_ws is not None:
            return self._settings_ws

        targets = self._list_page_targets()
        for target in targets:
            ws_url = target["webSocketDebuggerUrl"]
            if await self._probe_target(ws_url, SETTINGS_WINDOW_PROBE):
                self._settings_ws = ws_url
                return ws_url

        raise CdpError(
            f"No window is rendering the plugin settings tab, among {len(targets)} "
            f"CDP target(s) on port {self.port}. Open it first (open_sync_center / "
            f"open_settings_tab). Titles/URLs: "
            + ", ".join(f"{t.get('title')!r} <{t.get('url')}>" for t in targets)
        )

    async def wait_for_settings_window(self, timeout: float = 10) -> None:
        """Block until a window renders the settings tab.

        `open_sync_center` runs `executeCommandById` and awaits nothing, so on
        1.13 the new Electron window is still being created and listed on
        `/json` when the first read fires. Polling readers used to self-heal on
        the next iteration; one-shot writes (`click_issue_action`) did not.
        """
        deadline = time.monotonic() + timeout
        while True:
            try:
                await self._settings_ws_url()
                return
            except CdpError:
                if time.monotonic() >= deadline:
                    raise
                await asyncio.sleep(0.25)

    async def settings_evaluate(self, expr: str, timeout: float = 30) -> Any:
        """Public alias — for tests that query settings DOM directly.

        Anything reading `.modal.mod-settings`, `[data-tab=...]` or a row the
        plugin renders inside its settings tab must go through here, not
        `evaluate`. On Obsidian 1.13 that DOM is in a different window, and
        `evaluate` is now correctly pinned to the main one — so a plain
        `evaluate` returns empty forever and the test blames the plugin.
        """
        return await self._settings_evaluate(expr, timeout)

    async def _settings_evaluate(self, expr: str, timeout: float = 30) -> Any:
        """Evaluate `expr` in the window rendering the settings tab."""
        ws_url = await self._settings_ws_url()
        try:
            return await self._eval_once(ws_url, expr, timeout)
        except CdpError:
            raise
        except Exception:
            # Connection-level failure: the window we cached is gone or was
            # replaced. Drop the cache and re-resolve once, mirroring
            # `evaluate`'s reconnect-and-retry rather than surfacing a raw
            # websockets traceback.
            self._settings_ws = None
            return await self._eval_once(await self._settings_ws_url(), expr, timeout)

    async def _eval_once(self, ws_url: str, expr: str, timeout: float) -> Any:
        """One-shot Runtime.evaluate against an explicit target."""
        try:
            async with websockets.connect(ws_url, open_timeout=5) as ws:
                await ws.send(
                    json.dumps(
                        {
                            "id": 1,
                            "method": "Runtime.evaluate",
                            "params": {"expression": expr, "returnByValue": True},
                        }
                    )
                )
                resp = json.loads(await asyncio.wait_for(ws.recv(), timeout=timeout))
        except asyncio.TimeoutError:
            raise CdpError(f"CDP settings evaluate timed out after {timeout}s") from None

        if "error" in resp:
            raise CdpError(f"CDP error: {resp['error']}")
        result = resp.get("result", {}).get("result", {})
        if result.get("type") == "undefined":
            return None
        if "value" in result:
            return result["value"]
        if result.get("subtype") == "error":
            raise CdpError(f"JS error: {result.get('description', result)}")
        return result

    async def _close(self) -> None:
        """Close WebSocket if open."""
        if self._ws:
            try:
                await self._ws.close()
            except Exception:
                pass
            self._ws = None

    async def evaluate(
        self, expr: str, await_promise: bool = False, timeout: float = 120
    ) -> Any:
        """Evaluate JS expression in Obsidian's renderer process.

        Uses a persistent WebSocket connection, reconnecting on failure.

        Bounded: an awaited promise that never settles (e.g. a plugin
        fullSync wedged on a stalled requestUrl — the test_57 300s
        pytest-timeout hangs) raises CdpError after `timeout` instead of
        holding the xdist worker hostage until pytest-timeout's SIGALRM.
        120s sits above every legitimate long promise (bulk first sync,
        plugin reload) and well under the 300s cap, so the worker is freed
        with a NAMED failure. On timeout the socket is dropped so a late
        reply for this msg id cannot be consumed by the next evaluate.
        """
        self._msg_id += 1
        msg_id = self._msg_id

        async def _send_recv() -> Any:
            msg = {
                "id": msg_id,
                "method": "Runtime.evaluate",
                "params": {
                    "expression": expr,
                    "returnByValue": True,
                    "awaitPromise": await_promise,
                },
            }
            await self._ws.send(json.dumps(msg))
            resp = json.loads(await self._ws.recv())

            if "error" in resp:
                raise CdpError(f"CDP error: {resp['error']}")

            result = resp.get("result", {}).get("result", {})
            if result.get("type") == "undefined":
                return None
            if "value" in result:
                return result["value"]
            if result.get("subtype") == "error":
                raise CdpError(f"JS error: {result.get('description', result)}")
            return result

        # `timeout` is a TOTAL budget across the initial attempt and the one
        # connection-level retry: a late first-attempt failure must not double
        # the ceiling to 2x and eat the margin under pytest-timeout's 300s
        # (review: 240s worst case left only 60s).
        deadline = time.monotonic() + timeout
        await self._ensure_connected()
        try:
            return await asyncio.wait_for(_send_recv(), timeout)
        except asyncio.TimeoutError:
            await self._close()
            raise CdpError(
                f"CDP evaluate timed out after {timeout}s "
                f"(awaitPromise={await_promise}) on port {self.port}: {expr[:200]}"
            ) from None
        except CdpError:
            raise
        except Exception:
            # Reconnect once and retry on connection-level failures
            await self._close()
            await self._ensure_connected()
            remaining = max(1.0, deadline - time.monotonic())
            try:
                return await asyncio.wait_for(_send_recv(), remaining)
            except asyncio.TimeoutError:
                await self._close()
                raise CdpError(
                    f"CDP evaluate timed out after {timeout}s total (retry window "
                    f"{remaining:.0f}s, awaitPromise={await_promise}) on port "
                    f"{self.port}: {expr[:200]}"
                ) from None

    async def wait_for_plugin_ready(self, timeout: float = 30) -> None:
        """Poll until the engram-vault-sync plugin's SyncEngine reports ready."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                ready = await self.evaluate(f"{ENGINE_PATH}.ready")
                if ready is True:
                    logger.info("Plugin ready on CDP port %d", self.port)
                    return
            except Exception:
                pass
            await asyncio.sleep(1)
        raise TimeoutError(
            f"Plugin not ready after {timeout}s on CDP port {self.port}"
        )

    async def wait_for_vault_registered(self, timeout: float = 15) -> None:
        """Ensure plugin.settings.vaultId is populated, triggering re-register if not.

        After plugin.onload registers the vault via /vaults/register the engine
        has a vaultId — required for computeSyncFingerprint, which
        markSyncGateAccepted depends on. Mid-suite the vaultId can be cleared
        by the channel's ``onVaultDeleted`` handler (src/main.ts ~line 680),
        and nothing in the plugin actively re-registers until the next
        ``saveSettings`` fires. Passive polling never recovers from that
        state, so this helper actively calls ``plugin.registerVault()``
        (private at compile time, public at runtime) when vaultId is null,
        then polls for the result. Idempotent — the plugin's own guard at
        registerVault() line 497 short-circuits when vaultId is already set.

        Captures the registerVault result (true/false/error reason) into the
        TimeoutError so a failed registration surfaces the *cause* (402,
        network failure, etc.) instead of just "Vault not registered after
        15s" — silent registerVault failures used to repro as a passive
        timeout with no signal of what went wrong.
        """
        deadline = time.monotonic() + timeout
        triggered = False
        diag: dict = {}
        while time.monotonic() < deadline:
            try:
                vault_id = await self.evaluate(
                    f"{PLUGIN_PATH}.settings && {PLUGIN_PATH}.settings.vaultId"
                )
                if vault_id:
                    logger.info(
                        "Vault registered on CDP port %d: %s", self.port, vault_id
                    )
                    return
                if not triggered:
                    triggered = True
                    # ── Snapshot plugin auth state ──────────────────────────
                    # apiKey/refreshToken length + prefix tells us if the
                    # field is empty (cleared by a failed restore) vs present
                    # but rejected by backend.
                    diag["plugin_state"] = await self.evaluate(
                        f"""
                        (() => {{
                            const s = {PLUGIN_PATH}.settings || {{}};
                            const p = {PLUGIN_PATH};
                            const k = s.apiKey || '';
                            const r = s.refreshToken || '';
                            return {{
                                apiKeyLen: k.length,
                                apiKeyPrefix: k.slice(0, 8),
                                refreshTokenLen: r.length,
                                refreshTokenPrefix: r.slice(0, 12),
                                authMethod: s.authMethod || null,
                                clientId: s.clientId || null,
                                vaultId: s.vaultId || null,
                                authProviderType:
                                    p.authProvider?.constructor?.name || null,
                            }};
                        }})()
                        """
                    )
                    # ── On-disk state ──────────────────────────────────────
                    # If memory says apiKeyLen=0 but disk says apiKey is
                    # present, a stale plugin instance is reading wiped
                    # state. If both empty, something actively wiped disk.
                    # Distinguishes "plugin reload lost it" from "state
                    # actively cleared" — critical for tracing apiKey-wipe
                    # flakes across the test sequence.
                    diag["disk_state"] = await self.evaluate(
                        f"""
                        (async () => {{
                            try {{
                                const data = await {PLUGIN_PATH}.loadData() || {{}};
                                const ds = data.settings || {{}};
                                const k = ds.apiKey || '';
                                const r = ds.refreshToken || '';
                                return {{
                                    diskApiKeyLen: k.length,
                                    diskApiKeyPrefix: k.slice(0, 8),
                                    diskRefreshTokenLen: r.length,
                                    diskAuthMethod: ds.authMethod || null,
                                    diskVaultId: ds.vaultId || null,
                                    diskClientId: ds.clientId || null,
                                    diskKeysPresent: Object.keys(ds).sort(),
                                    syncGateAcceptedFor:
                                        data.syncGateAcceptedFor || null,
                                }};
                            }} catch (e) {{
                                return {{ error: String(e?.message || e) }};
                            }}
                        }})()
                        """,
                        await_promise=True,
                    )
                    # ── Backend reachability (no-auth) ──────────────────────
                    diag["health"] = await self.evaluate(
                        f"{PLUGIN_PATH}.api.health()"
                        f".then(r => ['ok', r])"
                        f".catch(e => ['err', String(e?.message || e), e?.status ?? null])",
                        await_promise=True,
                    )
                    # ── /me with current auth (identifies user_id + scope) ──
                    diag["me"] = await self.evaluate(
                        f"{PLUGIN_PATH}.api.getMe()"
                        f".then(u => ['ok', u])"
                        f".catch(e => ['err', String(e?.message || e), e?.status ?? null])",
                        await_promise=True,
                    )
                    # ── plugin.registerVault (production wrapper) ──────────
                    diag["plugin_registerVault"] = await self.evaluate(
                        f"{PLUGIN_PATH}.registerVault()"
                        f".then(r => ['ok', r])"
                        f".catch(e => ['err', String(e?.message || e), e?.status ?? null])",
                        await_promise=True,
                    )
                    # ── api.registerVault DIRECT (HTTP status preserved) ───
                    diag["api_registerVault"] = await self.evaluate(
                        f"{PLUGIN_PATH}.api.registerVault("
                        f"app.vault.getName(), {PLUGIN_PATH}.settings.clientId)"
                        f".then(r => ['ok', r])"
                        f".catch(e => ['err', String(e?.message || e), e?.status ?? null])",
                        await_promise=True,
                    )
                    # ── listVaults inventory ───────────────────────────────
                    diag["listVaults"] = await self.evaluate(
                        f"{PLUGIN_PATH}.api.listVaults()"
                        f".then(vs => ['ok', vs.length, vs.map(v => "
                        f"({{id: v.id, client_id: v.client_id, name: v.name}}))])"
                        f".catch(e => ['err', String(e?.message || e), e?.status ?? null])",
                        await_promise=True,
                    )
                    logger.info("vault-registration diagnostic on port %d: %r",
                                self.port, diag)
                    continue
            except Exception:
                pass
            await asyncio.sleep(0.5)
        lines = [
            f"Vault not registered after {timeout}s on CDP port {self.port}",
        ]
        for k in (
            "plugin_state",
            "disk_state",
            "health",
            "me",
            "plugin_registerVault",
            "api_registerVault",
            "listVaults",
        ):
            lines.append(f"  {k:22s} → {diag.get(k)!r}")
        raise TimeoutError("\n".join(lines))

    async def has_sync_gate(self) -> bool:
        """True when the loaded plugin exposes the SyncPreviewModal gate API.

        Older plugin builds (pre-SyncPreviewModal) lack markSyncGateAccepted /
        setSyncBlocked entirely. The harness must stay backwards-compatible
        with whatever plugin SHA the cross-repo trigger ships, so every
        gate helper short-circuits when this returns False.
        """
        result = await self.evaluate(
            f"typeof {PLUGIN_PATH}.markSyncGateAccepted === 'function'"
        )
        return result is True

    async def accept_sync_gate(self) -> None:
        """Simulate the user accepting the sync-preview modal.

        Drives the same code path as a real click in SyncPreviewModal:
        markSyncGateAccepted() persists the fingerprint and flips
        syncBlocked=false; the open modal is then dismissed via Escape so
        the awaiting startup flow resolves with "cancel" (a no-op now that
        the gate has been accepted out-of-band).

        Idempotent — safe to call when no modal is open. No-op against
        plugin builds that predate the sync gate.
        """
        if not await self.has_sync_gate():
            logger.info("Sync gate not present on plugin; skipping accept")
            return
        # markSyncGateAccepted requires a vault to be registered (it hashes
        # apiKey + vaultId). Wait briefly so first-launch tests don't race
        # the plugin's startup register call.
        await self.wait_for_vault_registered()
        await self.evaluate(
            f"{PLUGIN_PATH}.markSyncGateAccepted().then(() => 'ok')",
            await_promise=True,
        )
        # Resolve any open modal — modals listen for Escape and resolve
        # their awaitChoice() promise with "cancel". With the gate already
        # accepted, runSyncFromChoice("cancel") is a no-op.
        await self.evaluate(
            """
            (() => {
                const modals = document.querySelectorAll('.modal-container .modal');
                for (const m of modals) {
                    m.dispatchEvent(new KeyboardEvent('keydown', {
                        key: 'Escape', bubbles: true,
                    }));
                }
                return modals.length;
            })()
            """
        )
        logger.info("Sync gate accepted on CDP port %d", self.port)

    async def reset_sync_gate(self) -> None:
        """Put the engine back into gate-closed state (for modal-flow tests).

        Clears the saved fingerprint and re-blocks the engine so the next
        startup or saveSettings will reopen SyncPreviewModal. Mirrors the
        production "change vault" path which resets the gate to force a
        new direction choice. No-op against gate-less plugin builds.
        """
        if not await self.has_sync_gate():
            return
        await self.evaluate(
            f"""
            (() => {{
                const p = {PLUGIN_PATH};
                p.syncGateAcceptedFor = null;
                p.syncEngine.setSyncBlocked(true);
                return 'reset';
            }})()
            """
        )
        logger.info("Sync gate reset on CDP port %d", self.port)

    async def restore_vault_identity(
        self, vault_id: str | None, accepted_for: str | None, timeout: float = 30
    ) -> None:
        """Put the plugin back on a real vault after a test faked a vault id.

        Writing settings.vaultId alone is not enough: any saveSettings() while
        the fake id was set (modal paths call it) rebinds the WebSocket channel
        to ``sync:{user}:{fake}``, and nothing rebinds it back, so the gate-open
        flag is true but the channel pushes to a vault that does not exist.
        Re-run saveSettings (rebuilds the channel from settings), reopen the
        gate, then poll the REAL signals: channel vault id, connection, gate.
        """
        await self.evaluate(
            f"{PLUGIN_PATH}.settings.vaultId = {json.dumps(vault_id)};"
            f"{PLUGIN_PATH}.syncGateAcceptedFor = {json.dumps(accepted_for)};"
            f"{PLUGIN_PATH}.saveSettings().then(() => 'ok')",
            await_promise=True,
        )
        await self.accept_sync_gate()
        deadline = time.monotonic() + timeout
        state: object = None
        while time.monotonic() < deadline:
            state = await self.vault_binding_state()
            if (
                state.get("channel") == vault_id
                and state.get("connected")
                and not state.get("blocked")
            ):
                return
            await asyncio.sleep(0.5)
        raise TimeoutError(
            f"Plugin not back on vault {vault_id!r} after {timeout}s "
            f"on CDP port {self.port}: {state}"
        )

    async def vault_binding_state(self) -> dict:
        """settings.vaultId vs the vault the live channel is actually bound to."""
        raw = await self.evaluate(
            f"""
            (() => {{
                const p = {PLUGIN_PATH};
                const ns = p && p.noteStream;
                return {{
                    settings: (p && p.settings && p.settings.vaultId) || null,
                    channel: ns && ns.getVaultId ? ns.getVaultId() : null,
                    connected: typeof p.isLiveConnected === 'function' ? p.isLiveConnected() === true : false,
                    blocked: {ENGINE_PATH}.isSyncBlocked() === true,
                }};
            }})()
            """
        )
        return raw if isinstance(raw, dict) else {}

    async def set_sync_blocked(self, blocked: bool) -> None:
        """Close (True) or open (False) the engine's sync gate. Closed holds the
        catch-up feed and every pull/push until it reopens (test_89)."""
        await self.evaluate(
            f"{ENGINE_PATH}.setSyncBlocked({'true' if blocked else 'false'})"
        )

    async def open_in_editor(self, path: str) -> None:
        """Open `path` in Obsidian's editor, which LIVE-BINDS its Y.Doc: edits
        then route through the CM binding instead of the disk-save path."""
        opened = await self.evaluate(
            f"""
            (async () => {{
              const f = app.vault.getAbstractFileByPath({json.dumps(path)});
              if (!f) return "no-file";
              await app.workspace.getLeaf(false).openFile(f);
              return app.workspace.activeEditor?.file?.path ?? "no-active";
            }})()
            """,
            await_promise=True,
        )
        assert opened == path, f"failed to live-bind {path} in Obsidian: {opened!r}"

    async def close_all_editors(self) -> None:
        """Detach every markdown leaf, the user's "close the file". `detach()`
        is what Obsidian's own close button calls, so it fires the same
        teardown (the live binding's release and the final unload save)."""
        left = await self.evaluate(
            """
            (async () => {
              app.workspace.getLeavesOfType("markdown").forEach((l) => l.detach());
              return app.workspace.getLeavesOfType("markdown").length;
            })()
            """,
            await_promise=True,
        )
        assert left == 0, f"markdown leaves still open after detach: {left!r}"

    async def editor_text(self) -> str | None:
        """The active editor's text, or None when no editor is open."""
        return await self.evaluate("app.workspace.activeEditor?.editor?.getValue() ?? null")

    async def arm_change_spy(self) -> None:
        """Record every server change the sync engine takes in from now on.

        Wraps the two inbound doors, the live event (`handleStreamEvent`) and
        the catch-up feed row (`applySyncChange`), and records each one AFTER
        the plugin has finished with it. Read with `wait_for_change`. This
        proves a device received an announcement it then chose to ignore, which
        nothing on disk can show. Full paths stay in the renderer; the plugin's
        own log lines carry only per-session labels. Re-arm after a plugin
        reload, which builds a new engine. Pair with `disarm_change_spy`.
        """
        await self.evaluate(
            f"(() => {{ const e = {ENGINE_PATH};"
            " window.__e2eChanges = [];"
            " for (const via of ['handleStreamEvent', 'applySyncChange']) {"
            "  delete e[via]; const orig = e[via];"
            "  e[via] = async function (c) {"
            "   try { return await orig.call(this, c); }"
            "   finally { window.__e2eChanges.push({via, path: c.path,"
            "    kind: c.kind ?? c.type ?? 'note', seq: c.seq ?? null,"
            "    deleted: c.deleted ?? c.event_type === 'delete'}); }"
            "  };"
            " }"
            " return true; })()"
        )

    async def disarm_change_spy(self) -> None:
        """Take the wrappers of `arm_change_spy` off the engine and drop the
        recording. Safe when it was never armed."""
        await self.evaluate(
            f"(() => {{ const e = {ENGINE_PATH};"
            " delete e.handleStreamEvent; delete e.applySyncChange;"
            " window.__e2eChanges = null; return true; })()"
        )

    async def wait_for_change(
        self, via: str, timeout: float = DELIVERY_TIMEOUT, **match
    ) -> dict:
        """The first change `arm_change_spy` recorded through `via` whose
        fields equal `match` (path, kind, deleted, seq)."""
        deadline = time.monotonic() + timeout
        seen: list[dict] = []
        while time.monotonic() < deadline:
            raw = await self.evaluate("JSON.stringify(window.__e2eChanges || [])")
            seen = json.loads(raw or "[]")
            for change in seen:
                if change["via"] == via and all(change[k] == v for k, v in match.items()):
                    return change
            await asyncio.sleep(0.3)
        raise TimeoutError(
            f"No {via} change matching {match} on CDP port {self.port} after "
            f"{timeout}s. Recorded: {seen[-20:]}"
        )

    async def arm_vault_spy(self) -> None:
        """Record every vault create, delete and rename from now on, until disarmed.

        A conflict copy cannot be found by scanning disk afterwards: the copy is
        stamped as synced but never pushed, so the next manifest reconcile reads
        it as server-deleted and trashes it within a second (Engram#1931). A
        trash-then-redownload is invisible on disk for the same reason. Only
        live `vault.on(...)` listeners see them (`fileManager.trashFile`
        dispatches `delete`). The expression ends in `true` because CDP cannot
        serialize the returned EventRefs.
        """
        await self.evaluate(
            "(window.__e2eVaultRefs || []).forEach(r => app.vault.offref(r));"
            "window.__e2eVaultEvents = [];"
            "window.__e2eVaultRefs = ['create', 'delete', 'rename'].map(ev => app.vault.on(ev,"
            " (f, old) => window.__e2eVaultEvents.push({event: ev, path: f.path, old: old ?? null})));"
            " true"
        )

    async def disarm_vault_spy(self) -> list[dict]:
        """Stop recording; every `{event, path, old}` since `arm_vault_spy`."""
        raw = await self.evaluate(
            "(window.__e2eVaultRefs || []).forEach(r => app.vault.offref(r));"
            "window.__e2eVaultRefs = null;"
            "JSON.stringify(window.__e2eVaultEvents || [])"
        )
        return json.loads(raw or "[]")

    async def arm_create_spy(self) -> None:
        """`arm_vault_spy`, for callers that only need the created paths."""
        await self.arm_vault_spy()

    async def disarm_create_spy(self) -> list[str]:
        """Stop recording and return every path created since `arm_create_spy`."""
        return [e["path"] for e in await self.disarm_vault_spy() if e["event"] == "create"]

    async def is_sync_blocked(self) -> bool:
        """Read the engine's syncBlocked flag. False when plugin lacks gate."""
        if not await self.has_sync_gate():
            return False
        return await self.evaluate(f"{ENGINE_PATH}.isSyncBlocked()") is True

    async def open_sync_preview_modal(self) -> None:
        """Fire SyncPreviewModal in the background (does not await user choice).

        Mirrors production calls into plugin.doSyncWithFirstSyncCheck.
        Returns immediately — the modal stays open until a button is
        clicked or the modal is dismissed.
        """
        # Note: NOT await_promise. The promise from doSyncWithFirstSyncCheck
        # only resolves once the user picks (or cancels). Returning early
        # lets the test poll DOM presence and then drive the interaction.
        await self.evaluate(
            f"void {PLUGIN_PATH}.doSyncWithFirstSyncCheck()"
        )

    async def wait_for_sync_preview_modal(self, timeout: float = 5) -> None:
        """Poll until SyncPreviewModal is mounted AND settled in the DOM.

        Mounted-only was racy: `Modal.onOpen()` resolves before the open CSS
        transition finishes, so a header read / option click could fire against
        an un-painted modal (issue #161). "Settled" means: present, the
        animating `.modal-container` ancestor has reached full opacity, and the
        element has layout boxes (actually rendered). Degrades to mounted-only
        when there's no transition (opacity is 1 immediately), so it never
        waits longer than necessary.
        """
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            settled = await self.evaluate(
                "(() => {"
                "  const el = document.querySelector('.engram-sync-preview-modal');"
                "  if (!el) return false;"
                "  const anim = el.closest('.modal-container') || el;"
                "  const op = parseFloat(getComputedStyle(anim).opacity || '1');"
                "  return op >= 0.99 && el.getClientRects().length > 0;"
                "})()"
            )
            if settled is True:
                return
            await asyncio.sleep(0.1)
        raise TimeoutError(
            f"SyncPreviewModal not settled after {timeout}s on CDP port {self.port}"
        )

    async def dismiss_modals(
        self, max_attempts: int = 20, poll: float = 0.1
    ) -> None:
        """Dispatch Escape repeatedly until no modal remains in the DOM.

        Obsidian's stacked-modal views (e.g. SyncPreviewModal's destructive
        confirm view layered on top of the option-pick view) consume one
        Escape per layer — a single Escape collapses the confirm view back to
        the option-pick view but the outer modal stays mounted. Looping
        Escape-and-check is the deterministic dismiss: it bounds in
        ``max_attempts × poll`` wall time and exits the moment the DOM is
        actually empty, no animation guesswork needed.
        """
        for _ in range(max_attempts):
            present = await self.evaluate(
                "Boolean(document.querySelector('.modal-container .modal'))"
            )
            if present is False:
                return
            await self.evaluate(
                "document.querySelectorAll('.modal-container .modal').forEach("
                "m => m.dispatchEvent(new KeyboardEvent('keydown', "
                "{key: 'Escape', bubbles: true})))"
            )
            await asyncio.sleep(poll)
        raise TimeoutError(
            f"Modal still mounted after {max_attempts} Escape attempts "
            f"on CDP port {self.port}"
        )

    async def wait_for_modal_closed(self, timeout: float = 5) -> None:
        """Poll until SyncPreviewModal is gone from the DOM."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            present = await self.evaluate(
                "Boolean(document.querySelector('.engram-sync-preview-modal'))"
            )
            if present is False:
                return
            await asyncio.sleep(0.1)
        raise TimeoutError(
            f"SyncPreviewModal still mounted after {timeout}s on CDP port {self.port}"
        )

    async def get_modal_header_text(self) -> str:
        """Read the first .engram-sync-preview-header text in the open modal."""
        result = await self.evaluate(
            """
            (() => {
                const h = document.querySelector(
                    '.engram-sync-preview-modal .engram-sync-preview-header'
                );
                return h ? h.textContent : '';
            })()
            """
        )
        return result or ""

    async def pick_modal_option(self, label: str, timeout: float = 10) -> None:
        """Click a SyncPreviewModal option button by its visible label.

        The option buttons render asynchronously (plugin #145): the modal
        opens in a loading view while computeSyncPlan runs in the background,
        and the merge/push/pull options only appear once the plan resolves
        (SyncPreviewModal.setPlan → render). Poll until the labelled option
        is present before clicking, rather than assuming it exists the instant
        the modal container mounts.

        For destructive choices the modal switches to the confirm view —
        call click_modal_confirm() afterward to resolve.
        """
        escaped = json.dumps(label)
        deadline = time.monotonic() + timeout
        while True:
            clicked = await self.evaluate(
                f"""
                (() => {{
                    const labels = document.querySelectorAll(
                        '.engram-sync-preview-modal .engram-sync-preview-option-label'
                    );
                    for (const span of labels) {{
                        if (span.textContent.trim() === {escaped}) {{
                            const btn = span.closest('button');
                            if (btn) {{
                                // The push/pull options moved behind an
                                // "Advanced sync options" <details> accordion
                                // (plugin #145). Open any ancestor <details>
                                // so the option is interactable before click.
                                const det = btn.closest('details');
                                if (det) det.open = true;
                                btn.click();
                                return true;
                            }}
                        }}
                    }}
                    return false;
                }})()
                """
            )
            if clicked is True:
                return
            if time.monotonic() >= deadline:
                # Dump what actually rendered: "option not found" alone can't
                # distinguish a missing card from a loading view, an empty-plan
                # view, or plugin #415's one-click screen.
                state = await self.evaluate(
                    """
                    (() => {
                        const m = document.querySelector('.engram-sync-preview-modal');
                        if (!m) return '<no .engram-sync-preview-modal in DOM>';
                        return m.innerText.slice(0, 600);
                    })()
                    """
                )
                raise CdpError(
                    f"Modal option '{label}' not found; modal shows: {state!r}"
                )
            await asyncio.sleep(0.2)

    async def click_modal_confirm(self) -> None:
        """Type "delete" and click the confirm button for a destructive choice.

        SyncPreviewModal's confirm view requires the user to type "delete"
        before the confirm button enables (sync-preview-modal.ts
        renderConfirm). Drive both steps here so callers stay
        UX-independent.
        """
        clicked = await self.evaluate(
            """
            (() => {
                const input = document.querySelector(
                    '.engram-sync-preview-modal .engram-sync-preview-confirm-input'
                );
                const btn = document.querySelector(
                    '.engram-sync-preview-modal .engram-sync-preview-confirm-btn'
                );
                if (!input || !btn) return false;
                input.value = 'delete';
                input.dispatchEvent(new Event('input', { bubbles: true }));
                if (btn.disabled) return false;
                btn.click();
                return true;
            })()
            """
        )
        if clicked is not True:
            raise CdpError("Modal confirm button not present or still disabled")

    async def install_choice_spy(self, swallow: bool = False) -> None:
        """Wrap plugin.runSyncFromChoice so tests can read the resolved choice.

        When swallow=False the original method still runs (the spy is purely
        an observer). When swallow=True the spy records the choice and
        substitutes a no-op — useful for tests that want to verify modal
        dispatch without performing the underlying sync (which would push,
        pull, or delete real files).
        """
        swallow_js = "true" if swallow else "false"
        await self.evaluate(
            f"""
            (() => {{
                const p = {PLUGIN_PATH};
                if (p.__origRunSyncFromChoice) return 'already-installed';
                p.__origRunSyncFromChoice = p.runSyncFromChoice.bind(p);
                // runSyncWithProgress wraps runSyncFromChoice with a live
                // progress modal. Bypass it under the spy so the dispatch test
                // doesn't leave a (never-completing, swallowed) progress modal
                // mounted across parametrized runs.
                p.__origRunSyncWithProgress = p.runSyncWithProgress.bind(p);
                p.runSyncWithProgress = async (choice) => p.runSyncFromChoice(choice);
                p.__lastSyncChoice = null;
                const swallow = {swallow_js};
                p.runSyncFromChoice = async (choice) => {{
                    p.__lastSyncChoice = choice;
                    if (swallow) {{
                        // Mirror markSyncGateAccepted's side effect so the
                        // post-choice gate-state assertion remains valid.
                        if (choice !== 'cancel' && choice !== 'change-vault') {{
                            await p.markSyncGateAccepted();
                        }}
                        return choice !== 'cancel' && choice !== 'change-vault';
                    }}
                    return p.__origRunSyncFromChoice(choice);
                }};
                return 'installed';
            }})()
            """
        )

    async def uninstall_choice_spy(self) -> None:
        """Remove the spy installed by install_choice_spy()."""
        await self.evaluate(
            f"""
            (() => {{
                const p = {PLUGIN_PATH};
                if (!p.__origRunSyncFromChoice) return 'not-installed';
                p.runSyncFromChoice = p.__origRunSyncFromChoice;
                if (p.__origRunSyncWithProgress) {{
                    p.runSyncWithProgress = p.__origRunSyncWithProgress;
                    delete p.__origRunSyncWithProgress;
                }}
                delete p.__origRunSyncFromChoice;
                delete p.__lastSyncChoice;
                return 'removed';
            }})()
            """
        )

    async def get_last_sync_choice(self) -> str | None:
        """Read the choice recorded by install_choice_spy(), if any."""
        return await self.evaluate(f"{PLUGIN_PATH}.__lastSyncChoice")

    async def reload_plugin(
        self, before_load: Callable[[], Awaitable[None]] | None = None
    ) -> None:
        """Disable and re-enable engram-vault-sync to simulate plugin reload.
        `before_load` runs in between, with no plugin instance around."""
        await self.evaluate(
            'app.plugins.disablePlugin("engram-vault-sync").then(() => "off")',
            await_promise=True,
        )
        if before_load:
            await before_load()
        await self.evaluate(
            'app.plugins.enablePlugin("engram-vault-sync").then(() => "on")',
            await_promise=True,
        )
        await self.wait_for_plugin_ready(timeout=15)

    async def trigger_full_sync(self) -> dict:
        """Call syncEngine.fullSync() and return {pulled, pushed}."""
        result = await self.evaluate(
            f"{ENGINE_PATH}.fullSync().then(r => JSON.stringify(r))",
            await_promise=True,
        )
        if isinstance(result, str):
            return json.loads(result)
        return result or {}

    async def push_file_now(self, path: str, content: str) -> bool:
        """Deterministically seed a note: write via vault API, then await pushFile.

        Replaces the racy ``write_note + sleep + trigger_full_sync`` pattern.
        Steps performed inside the renderer (atomically from the test's POV):

          1. Accept the sync gate if it's closed — required for handleModify /
             pushFile to do real work.
          2. Use ``app.vault.create()`` so Obsidian's index sees the file
             immediately (raw filesystem writes don't show in ``getFiles()``
             until the watcher fires). If the file already exists, fall back
             to ``app.vault.modify()`` so the helper is idempotent.
          3. Call ``syncEngine.pushFile(file, true)`` directly — bypasses the
             handleModify debounce timer and returns a real promise we can
             await. The ``true`` argument forces the push (skips echo
             suppression for fresh files).

        Returns the resolved push result. Raises CdpError on push failure.
        """
        # Step 1: accept the gate so pushFile isn't short-circuited.
        await self.accept_sync_gate()

        escaped_path = json.dumps(path)
        escaped_content = json.dumps(content)
        result = await self.evaluate(
            f"""
            (async () => {{
                const p = {PLUGIN_PATH};
                const se = p.syncEngine;
                let file = app.vault.getFileByPath({escaped_path});
                if (file) {{
                    await app.vault.modify(file, {escaped_content});
                }} else {{
                    // Ensure parent folders exist (vault.create won't auto-mkdir).
                    const slash = {escaped_path}.lastIndexOf('/');
                    if (slash > 0) {{
                        const dir = {escaped_path}.slice(0, slash);
                        if (!app.vault.getAbstractFileByPath(dir)) {{
                            try {{ await app.vault.createFolder(dir); }} catch (_) {{}}
                        }}
                    }}
                    file = await app.vault.create({escaped_path}, {escaped_content});
                }}
                // Cancel any pending debounce so we own the push deterministically.
                const pending = se.debounceTimers.get(file.path);
                if (pending) {{
                    clearTimeout(pending);
                    se.debounceTimers.delete(file.path);
                }}
                const ok = await se.pushFile(file, true);
                // pushFile() itself doesn't log success entries — pushAll does
                // (see sync.ts:2033). Mirror that here so tests that inspect
                // syncLog / activity log can find a 'push' entry for this path.
                try {{
                    p.syncLog?.append({{
                        timestamp: new Date(),
                        action: 'push',
                        path: file.path,
                        result: ok ? 'ok' : 'skipped',
                    }});
                }} catch (_) {{}}
                return ok;
            }})()
            """,
            await_promise=True,
        )
        return bool(result)

    async def trigger_catch_up(self) -> int:
        """Call syncEngine.catchUp() (socket seq-replay + manifest reconcile) and
        return the count of applied ops. Replaces the deleted REST pull()."""
        result = await self.evaluate(
            f"{ENGINE_PATH}.catchUp().then(r => r)", await_promise=True
        )
        return result if isinstance(result, int) else 0

    async def get_sync_status(self) -> dict:
        """Read syncEngine.getStatus()."""
        result = await self.evaluate(
            f"JSON.stringify({ENGINE_PATH}.getStatus())"
        )
        if isinstance(result, str):
            return json.loads(result)
        return result or {}

    async def get_last_sync(self) -> str | None:
        """Read the lastSync timestamp string."""
        return await self.evaluate(f"{ENGINE_PATH}.lastSync")

    async def get_catchup_seq(self) -> int:
        """Read the socket op-log catch-up watermark (seq)."""
        result = await self.evaluate(f"{ENGINE_PATH}.getCatchupSeq()")
        return result if isinstance(result, int) else 0

    async def check_stream_connected(self) -> bool:
        """Check if the plugin's real-time stream (WebSocket channel) is connected."""
        result = await self.evaluate(f"{PLUGIN_PATH}.isLiveConnected()")
        return result is True

    async def _stream_diag(self) -> str:
        """Best-effort snapshot of the live channel's internal state.

        CI does not capture plugin-runtime logs, so a bare "Stream not
        connected" timeout gives no clue WHICH stuck state the channel was in.
        Read the observable channel fields (ws readyState, connected,
        crdtJoined, crdtJoinFailedReason, pending reconnect) so a recurrence is
        diagnosable from the assertion message alone.
        """
        try:
            raw = await self.evaluate(
                f"""
                (() => {{
                    const p = {PLUGIN_PATH};
                    const ns = p && p.noteStream;
                    if (!ns) return JSON.stringify({{error: 'no noteStream'}});
                    return JSON.stringify({{
                        isLiveConnected: typeof p.isLiveConnected === 'function' ? p.isLiveConnected() : null,
                        wsReadyState: ns.ws ? ns.ws.readyState : null,
                        connected: typeof ns.isConnected === 'function' ? ns.isConnected() : null,
                        crdtJoined: typeof ns.isCrdtConnected === 'function' ? ns.isCrdtConnected() : null,
                        crdtJoinFailedReason: ns.crdtJoinFailedReason ?? null,
                        reconnectPending: ns.reconnectTimer != null,
                        connId: typeof ns.getConnId === 'function' ? ns.getConnId() : null
                    }});
                }})()
                """
            )
            return raw if isinstance(raw, str) else json.dumps(raw)
        except Exception as e:  # noqa: BLE001
            # Instrumentation must never mask the TimeoutError it annotates: a
            # CDP evaluate can itself fail mid-teardown. Degrade to a reason
            # string; the real timeout is still raised by the caller.
            return f"<stream diag unavailable: {e!r}>"

    async def wait_for_stream_connected(self, timeout: float = DELIVERY_TIMEOUT) -> None:
        """Poll until the WebSocket channel reports connected.

        Use at the top of tests that rely on live propagation — the channel
        can take a beat to (re)connect after fixture setup or after a
        preceding test reset state.
        """
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if await self.check_stream_connected():
                return
            await asyncio.sleep(0.5)
        diag = await self._stream_diag()
        raise TimeoutError(
            f"Stream not connected after {timeout}s on CDP port {self.port} — channel={diag}"
        )


    async def pause_outgoing_sync(self) -> None:
        """Block plugin from pushing changes by replacing handlers with no-ops.

        Saves originals so resume_outgoing_sync() can restore them.
        Also clears any pending debounce timers to prevent in-flight pushes.
        """
        js = f"""
        (function() {{
            const se = {ENGINE_PATH};
            se._origHandleModify = se.handleModify.bind(se);
            se._origHandleDelete = se.handleDelete.bind(se);
            se._origHandleRename = se.handleRename.bind(se);
            se.handleModify = () => {{}};
            se.handleDelete = () => {{}};
            se.handleRename = () => {{}};
            // Clear pending debounce timers
            for (const [, timer] of se.debounceTimers) clearTimeout(timer);
            se.debounceTimers.clear();
            return 'paused';
        }})()
        """
        result = await self.evaluate(js)
        logger.info("Outgoing sync paused on CDP port %d: %s", self.port, result)

    async def resume_outgoing_sync(self) -> None:
        """Restore original push handlers saved by pause_outgoing_sync()."""
        js = f"""
        (function() {{
            const se = {ENGINE_PATH};
            if (se._origHandleModify) se.handleModify = se._origHandleModify;
            if (se._origHandleDelete) se.handleDelete = se._origHandleDelete;
            if (se._origHandleRename) se.handleRename = se._origHandleRename;
            delete se._origHandleModify;
            delete se._origHandleDelete;
            delete se._origHandleRename;
            return 'resumed';
        }})()
        """
        result = await self.evaluate(js)
        logger.info("Outgoing sync resumed on CDP port %d: %s", self.port, result)

    async def vault_write(self, path: str, content: str) -> None:
        """Write a file via Obsidian's vault API so the index sees it synchronously.

        Plain filesystem writes (helpers.vault.write_note) are picked up only
        when Obsidian's file watcher fires — async, racy. Code paths that need
        the file to be in ``app.vault.getFiles()`` immediately (e.g. a seed
        step followed by trigger_full_sync) must use this helper instead.

        Creates parent folders as needed. Idempotent: modifies if the file
        already exists, otherwise creates.
        """
        escaped_path = json.dumps(path)
        escaped_content = json.dumps(content)
        await self.evaluate(
            f"""
            (async () => {{
                const existing = app.vault.getFileByPath({escaped_path});
                if (existing) {{
                    await app.vault.modify(existing, {escaped_content});
                    return;
                }}
                const slash = {escaped_path}.lastIndexOf('/');
                if (slash > 0) {{
                    const dir = {escaped_path}.slice(0, slash);
                    if (!app.vault.getAbstractFileByPath(dir)) {{
                        try {{ await app.vault.createFolder(dir); }} catch (_) {{}}
                    }}
                }}
                await app.vault.create({escaped_path}, {escaped_content});
            }})()
            """,
            await_promise=True,
        )

    # pause_incoming_sync/resume_incoming_sync lived here. Deleted with #1503:
    # zero callers repo-wide, and they stubbed handleStreamEvent — the same trap
    # that broke test_cold_send_over_fanout_opens_no_room. A device with that
    # handler dead stops committing noteIdMap and can no longer PUSH, so the
    # helper was only ever safe on a pure receiver. Don't reintroduce it without
    # that caveat in the docstring.

    # ------------------------------------------------------------------
    # Vault-channel fan-out isolation (crdt/test_crdt_sync.py)
    # ------------------------------------------------------------------

    async def arm_fanout_counter(self) -> str:
        """Count vault-channel fan-out applies on this device, disabling NOTHING.

        Proving a cold note converged over the fan-out (``note_yjs_update`` ->
        ``applyPushedNoteUpdate``) rather than over a checkpoint backstop used to
        be done by stubbing every backstop to a no-op. That approach failed three
        ways and never once produced a true answer:

          * Every name it stubbed (``pull``, ``coldReceive``,
            ``catchupViaSocket``) had been retired from the plugin, and its
            ``typeof`` guard skips what is gone — so it stubbed NOTHING and the
            four "TRUE fan-out proof" tests passed with the fan-out dead.
          * Adding ``handleStreamEvent`` to the list broke the SENDER: that
            handler commits ``noteIdMap``, so a suppressed device read a null id,
            ``shouldDeferMint`` refused its push, and the edit never left the
            device — a 120s timeout that read as a receive-side bug (#1503).
          * Stubbing ``catchupViaSeqReplay`` removes the device's only noteIdMap
            repair, so a transient unmapping inside the test window can never
            heal and burns the full timeout (#1526).

        Counting is strictly stronger and costs nothing. The wrapper calls
        through, so no delivery path is disabled and no map upkeep is lost. A
        dead fan-out leaves the counter at zero and the assertion fails — which
        is the entire point of the old helper — and a RENAME fails loudly right
        here instead of silently making four tests prove nothing.

        What this does NOT claim: that the fan-out produced the final bytes on
        disk. It proves the fan-out ran for this note. That is the regression
        worth catching; a backstop healing the content afterwards does not make
        a dead fan-out look alive.

        Idempotent. Instances are session-scoped, so pair with
        ``disarm_fanout_counter`` in a ``finally``.
        """
        js = f"""
        (function() {{
            const se = {ENGINE_PATH};
            if (typeof se.applyPushedNoteUpdate !== 'function') return 'MISSING';
            if (se.__fanoutCounts) return 'already-armed';
            se.__fanoutCounts = {{}};
            const orig = se.applyPushedNoteUpdate.bind(se);
            se.__origFanoutApply = orig;
            se.applyPushedNoteUpdate = function(noteId) {{
                se.__fanoutCounts[noteId] = (se.__fanoutCounts[noteId] || 0) + 1;
                return orig.apply(se, arguments);
            }};
            return 'armed';
        }})()
        """
        result = str(await self.evaluate(js))
        if result == "MISSING":
            raise AssertionError(
                f"applyPushedNoteUpdate does not exist on the syncEngine at CDP port "
                f"{self.port}. The vault-channel fan-out apply was renamed; these tests "
                f"cannot prove the fan-out until this helper names the new method."
            )
        logger.info("Fan-out counter armed on CDP port %d: %s", self.port, result)
        return result

    async def fanout_apply_count(self, note_id: str) -> int:
        """How many fan-out applies this device has seen for `note_id` since arming."""
        return await self.evaluate(
            f"(function() {{ const se = {ENGINE_PATH}; "
            f"return (se.__fanoutCounts && se.__fanoutCounts[{json.dumps(note_id)}]) || 0; }})()"
        )

    async def disarm_fanout_counter(self) -> None:
        """Unwrap applyPushedNoteUpdate and drop the counts."""
        js = f"""
        (function() {{
            const se = {ENGINE_PATH};
            if (!se.__origFanoutApply) return 'not-armed';
            se.applyPushedNoteUpdate = se.__origFanoutApply;
            delete se.__origFanoutApply;
            delete se.__fanoutCounts;
            return 'disarmed';
        }})()
        """
        result = await self.evaluate(js)
        logger.info("Fan-out counter disarmed on CDP port %d: %s", self.port, result)

    async def get_note_id_for_path(self, path: str) -> str | None:
        """Resolve the CRDT note_id the plugin has mapped for a vault path."""
        return await self.evaluate(
            f"{ENGINE_PATH}.noteIdMap "
            f"? ({ENGINE_PATH}.noteIdMap.get({json.dumps(path)}) ?? null) : null"
        )

    async def wait_for_note_id_for_path(self, path: str, timeout: float = 30) -> str:
        """Poll until the plugin has mapped `path` to a note_id, and return it.

        Same race as `wait_for_room_free` one method down, one step earlier in
        the same sequence: `trigger_full_sync()` returning means the sync CALL
        finished, not that every mapping it discovered has been committed to
        `noteIdMap`. A single immediate `get_note_id_for_path()` therefore
        samples a map that may still be a beat behind, and reads `None` for a
        note that maps fine a few hundred ms later (engram-app/Engram#1489).

        Poll instead. A note the device genuinely never maps still fails, via
        timeout — so this weakens nothing, it only stops reporting a slow
        mapping as a missing one.
        """
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            note_id = await self.get_note_id_for_path(path)
            if note_id:
                return note_id
            await asyncio.sleep(0.2)
        raise TimeoutError(
            f"device never mapped a note_id for {path} within {timeout}s "
            f"on CDP port {self.port}. {await self._why_unmapped(path)}"
        )

    async def _why_unmapped(self, path: str) -> str:
        """Report WHICH layer is hiding `path`, for a mapping-poll timeout.

        `SyncStore.getMeta` (sync-store.ts:193-197) returns null for three
        reasons that are NOT "the entry is absent" — a staged rename, a staged
        delete, or a `forget()` bridge. Instrumenting the plugin's six unmap
        sites proved nothing removes the entry (engram-app/Engram#1526), so the
        interesting question is which of these gates is closed, or whether the
        entry simply never arrived.

        Reads the store's fields directly. They are `private` in TypeScript,
        which is compile-time only — at runtime they are ordinary properties, so
        this needs no plugin change and ships nothing to production.
        """
        js = f"""
        (function() {{
            const se = {ENGINE_PATH};
            const st = se.noteIdMap && se.noteIdMap.store;
            if (!st) return 'no store';
            const p = {json.dumps(path)};
            const has = (c) => {{
                try {{ return c && typeof c.has === 'function' ? c.has(p) : null; }}
                catch (e) {{ return 'err'; }}
            }};
            const size = (c) => {{
                try {{
                    if (!c) return null;
                    if (typeof c.size === 'number') return c.size;
                    if (typeof c.length === 'number') return c.length;
                    return null;
                }} catch (e) {{ return 'err'; }}
            }};
            return JSON.stringify({{
                renames: has(st.renames),
                deleteSet: has(st.deleteSet),
                forgotten: has(st.forgotten),
                renamedAway: has(st.renamedAway),
                overlay: has(st.overlay),
                committed: has(st.map),
                cache: has(st.cache),
                // Totals separate "this ONE path is missing" from "the whole
                // identity store is empty". All-zero means the store was
                // replaced with a fresh Y.Doc (see SyncStore.clear's note that
                // identity is dropped by REPLACING the room) and has not
                // re-synced -- which reads exactly like a per-path loss.
                committedTotal: size(st.map),
                overlayTotal: size(st.overlay),
                cacheTotal: size(st.cache),
                entriesTotal: (() => {{
                    try {{ return se.noteIdMap.entries ? se.noteIdMap.entries().length : null; }}
                    catch (e) {{ return 'err'; }}
                }})(),
                // The committed keys, so a near-miss (leading slash, different
                // normalisation, stale rename target) is visible directly
                // instead of inferred. `committedTotal` proved the store is
                // healthy and holds OTHER notes, so what matters now is whether
                // THIS note is present under a key the read does not derive.
                committedKeys: (() => {{
                    try {{
                        const out = [];
                        st.map.forEach((_v, k) => out.push(k));
                        return out.sort();
                    }} catch (e) {{ return 'err'; }}
                }})(),
                lookingFor: p,
            }});
        }})()
        """
        try:
            return f"store state for the path: {await self.evaluate(js)}"
        except Exception as e:  # diagnostics must never mask the real failure
            return f"(store probe failed: {e})"

    async def get_enrolled_note_ids(self) -> list[str]:
        """Snapshot CrdtEnrollment.enrolled — the note_ids this device has
        STEP1-enrolled (opened a CRDT room for) this session."""
        result = await self.evaluate(
            f"{ENGINE_PATH}.crdtEnrollment "
            f"? Array.from({ENGINE_PATH}.crdtEnrollment.enrolled) : []"
        )
        return result if isinstance(result, list) else []

    async def is_crdt_doc_resident(self, note_id: str) -> bool:
        """True when a Y.Doc for note_id is currently open in the CrdtManager.

        The manager keys ``docs`` by the bare note_id (docId(noteId) === noteId,
        manager.ts:198). ``closeDoc`` deletes the entry — so this going False is
        the observable signal that ``hibernateIfIdle`` freed the doc.
        """
        return await self.evaluate(
            f"Boolean({ENGINE_PATH}.crdt && {ENGINE_PATH}.crdt.docs && "
            f"{ENGINE_PATH}.crdt.docs.has({json.dumps(note_id)}))"
        ) is True

    async def wait_for_crdt_doc_freed(self, note_id: str, timeout: float = 5) -> None:
        """Poll until the CrdtManager no longer holds an open doc for note_id."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if not await self.is_crdt_doc_resident(note_id):
                return
            await asyncio.sleep(0.2)
        raise TimeoutError(
            f"CRDT doc {note_id} still resident after {timeout}s on CDP port {self.port}"
        )

    async def wait_for_room_free(self, note_id: str, timeout: float = 30) -> None:
        """Poll until note_id is absent from CrdtEnrollment.enrolled.

        A checkpoint-driven catch-up can open a TRANSIENT heal room for an idle
        cold note (the diverged-cold-note re-handshake, sync.ts:5578, which is
        NOT isLiveBound-gated by design). The plugin releases it asynchronously
        once convergence commits (commitCrdtConvergence -> releaseHealRoom). A
        single immediate get_enrolled_note_ids() sample right after
        trigger_full_sync races that release; poll for it instead. A genuinely
        stuck room still fails via timeout, so the invariant stays enforced.
        """
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if note_id not in await self.get_enrolled_note_ids():
                return
            await asyncio.sleep(0.2)
        raise TimeoutError(
            f"CRDT heal room for {note_id} not released after {timeout}s "
            f"on CDP port {self.port}"
        )

    async def rename_file(self, old_path: str, new_path: str) -> None:
        """Rename a file through Obsidian's vault API (triggers handleRename)."""
        escaped_old = json.dumps(old_path)
        escaped_new = json.dumps(new_path)
        js = f"""
        (async function() {{
            const file = app.vault.getAbstractFileByPath({escaped_old});
            if (!file) throw new Error('File not found: ' + {escaped_old});
            await app.vault.rename(file, {escaped_new});
            return 'renamed';
        }})()
        """
        result = await self.evaluate(js, await_promise=True)
        logger.info("Renamed %s → %s: %s", old_path, new_path, result)

    # ------------------------------------------------------------------
    # Resilience testing helpers
    # ------------------------------------------------------------------

    async def disconnect_stream(self) -> None:
        """Disconnect the real-time stream (simulates network drop)."""
        await self.evaluate(f"{PLUGIN_PATH}.noteStream.disconnect()")
        logger.info("Stream disconnected on CDP port %d", self.port)


    async def reconnect_stream(self) -> None:
        """Reconnect the real-time stream after a disconnect.

        For WebSocket channels, connect() opens a new WebSocket and re-joins.
        """
        await self.evaluate(f"{PLUGIN_PATH}.noteStream.connect()")
        logger.info("Stream reconnect initiated on CDP port %d", self.port)
        # Wait for the connection to establish and trigger onStatusChange
        for _ in range(10):
            await asyncio.sleep(1)
            if await self.check_stream_connected():
                logger.info("Stream reconnected on CDP port %d", self.port)
                return
        logger.warning("Stream did not reconnect within 10s on CDP port %d", self.port)


    async def refuse_socket(self) -> None:
        """Every new WebSocket of this window is refused until allow_socket().

        disconnect_stream() ends with the plugin instance: a reloaded plugin
        connects by itself. This outlives a plugin reload, so its startup runs
        offline. REST stays up. Gone after an app restart (a new window): pass
        it to `ObsidianInstance.async_start(before_plugin=...)` there.
        """
        await self.evaluate(
            """
            (() => {
                if (window.__e2eRealWebSocket) return true;
                const Real = window.WebSocket;
                window.__e2eRealWebSocket = Real;
                // A real, refused connection. Above the ephemeral range, so
                // nothing on the runner gets this port by chance.
                window.WebSocket = class extends Real {
                    constructor(_url, protocols) {
                        super('ws://127.0.0.1:65500', protocols);
                    }
                };
                return true;
            })()
            """
        )
        logger.info("Sockets refused on CDP port %d", self.port)

    async def allow_socket(self) -> None:
        """Undo refuse_socket(). Does not reconnect: see reconnect_stream()."""
        await self.evaluate(
            """
            (() => {
                if (window.__e2eRealWebSocket) {
                    window.WebSocket = window.__e2eRealWebSocket;
                    delete window.__e2eRealWebSocket;
                }
                return true;
            })()
            """
        )
        logger.info("Sockets allowed on CDP port %d", self.port)

    async def simulate_offline(self) -> None:
        """Override API methods to throw, simulating network failure.

        Saves originals so restore_online() can bring the plugin back.
        Also overrides health() to prevent auto-recovery via health checks.
        """
        js = f"""
        (function() {{
            const se = {ENGINE_PATH};
            const fail = async () => {{ throw new Error('simulated offline'); }};
            // Every REST write the plugin has. Each is stubbed only if this
            // build has it: `pushNotesBatch` (POST /notes/batch, #557) is gone
            // from the plugin, and `.bind` on it threw, so this helper failed
            // on every build. While it exists it must be stubbed too, or a
            // coalesced batch push bypasses the simulation and flips the
            // engine back online (#635). `renameAttachment` is Engram-obsidian#689.
            se._origApi = {{}};
            for (const m of ['pushNote', 'pushNotesBatch', 'deleteNote', 'pushAttachment',
                             'deleteAttachment', 'renameAttachment']) {{
                if (typeof se.api[m] !== 'function') continue;
                se._origApi[m] = se.api[m].bind(se.api);
                se.api[m] = fail;
            }}
            se._origHealth = se.api.health.bind(se.api);
            se.api.health = async () => false;
            // Drive the REAL offline transition deterministically instead of
            // waiting for the engine to react to a failed push. The engine
            // only flips `offline` on its health/error path (a push must fire,
            // fail, and categorize as network) — under e2e-clerk load that
            // reaction lags past the test's poll window, so `assert offline`
            // and the restore-time queue flush raced and failed (#635).
            // goOffline() sets offline + starts the health-check loop; with
            // health() stubbed to false above, nothing flips it back until
            // restore_online() calls goOnline(). Using the engine's own
            // transition (vs. poking the flag) keeps the health-check timer
            // state consistent so restore is symmetric.
            se.goOffline();
            return 'offline simulated';
        }})()
        """
        result = await self.evaluate(js)
        logger.info("Offline simulated on CDP port %d: %s", self.port, result)

    async def restore_online(self) -> None:
        """Restore original API methods after simulate_offline().

        Calls goOnline() if the engine is in offline state, which triggers
        queue flush automatically.
        """
        js = f"""
        (function() {{
            const se = {ENGINE_PATH};
            for (const [m, f] of Object.entries(se._origApi || {{}})) se.api[m] = f;
            if (se._origHealth) se.api.health = se._origHealth;
            delete se._origApi;
            delete se._origHealth;
            // Drive the REAL online transition: clears `offline` (so file
            // events stop being re-enqueued mid-flush), stops the health-check
            // timer, and kicks off a flush. Symmetric with goOffline() in
            // simulate_offline(); the awaited flushQueue() below then makes the
            // drain deterministic. Without going online the engine stays in
            // offline-enqueue mode and the queue oscillates instead of draining.
            if (se.offline) se.goOnline();
            return 'online restored';
        }})()
        """
        result = await self.evaluate(js)
        logger.info("Online restored on CDP port %d: %s", self.port, result)
        # Always drain the queue explicitly, awaited. Previously this was gated
        # on `get_offline_status()` being true — but the engine's health check
        # can auto-recover (flip online) before this check, which skipped the
        # explicit flush and left the queue to drain via the slow auto-retry
        # loop, intermittently blowing the drain timeout (#635). flushQueue is a
        # no-op on an empty queue and idempotent on the server, so calling it
        # unconditionally is safe and makes the drain deterministic.
        await self.evaluate(f"{ENGINE_PATH}.flushQueue()", await_promise=True)

    async def get_crdt_queue_size(self) -> int:
        """Read the CRDT outbound op-queue depth (`CrdtOpQueue`).

        NOT `get_queue_size()`. That one reads `syncEngine.queue`, the REST
        offline queue, which the CRDT path does not use. The two are separate
        mechanisms and simulate_offline()/restore_online() only drive the REST
        one (they stub api.* methods; CRDT traffic is on the WebSocket).

        `crdtOpQueue` is TypeScript-`private`, which is erased at runtime, so
        it is reachable here without a plugin-side test seam.
        """
        # `size()`, with parens. `OfflineQueue.size` is a property but
        # `CrdtOpQueue.size` is a method, and reading it without calling
        # yields a function, which this coerces to -1 rather than a depth.
        result = await self.evaluate(f"{PLUGIN_PATH}.crdtOpQueue?.size() ?? -1")
        return result if isinstance(result, int) else -1

    async def get_crdt_queue_ops(self, timeout: float = 120) -> list:
        """Flat snapshot of pending CRDT ops:
        `[{id, kind, docId, vaultId, attempts, enqueuedAt, path}, ...]`.

        Plain fields only: the op `payload` body is never copied, just its path.

        `path` is included deliberately. Without it no assertion can pin an op
        to the note that produced it, which forces tests into weak shapes like
        "at least 2 distinct docIds" — satisfied by one leftover op from an
        earlier test plus one of the two the test just made, while the other was
        silently dropped. e2e paths are synthetic `E2E/...` fixtures, and other
        helpers here already take a note path, so there is nothing to protect.
        """
        js = (
            f"({PLUGIN_PATH}.crdtOpQueue?.all() ?? [])"
            ".map(o => ({id: o.id, kind: o.kind, docId: o.docId, vaultId: o.vaultId ?? null,"
            " attempts: o.attempts, enqueuedAt: o.enqueuedAt, path: o.payload?.path ?? null}))"
        )
        result = await self.evaluate(js, timeout=timeout)
        return result if isinstance(result, list) else []

    async def wait_for_crdt_queue_drain(self, timeout: float = 30, poll: float = 0.5) -> None:
        """Poll until the CRDT op queue is empty.

        Generous default: the queue retries on a 5s tick with exponential
        backoff, so a drain can legitimately wait one tick past reconnect.
        """
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if await self.get_crdt_queue_size() == 0:
                return
            await asyncio.sleep(poll)
        raise TimeoutError(
            f"CRDT op queue not drained after {timeout}s, "
            f"size={await self.get_crdt_queue_size()}"
        )

    async def get_queue_size(self) -> int:
        """Read the offline queue size."""
        result = await self.evaluate(f"{ENGINE_PATH}.queue.size")
        return result if isinstance(result, int) else 0

    async def wait_for_queue_drain(self, timeout: float = 10, poll: float = 0.5) -> None:
        """Poll until the offline queue is empty."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            size = await self.get_queue_size()
            if size == 0:
                return
            await asyncio.sleep(poll)
        raise TimeoutError(
            f"Queue not drained after {timeout}s, size={await self.get_queue_size()}"
        )

    async def get_queue_entries(self, timeout: float = 120) -> list[dict]:
        """Offline-queue entries for diagnostics, plain metadata only.

        Never copies `content`/`contentBase64`. `evidenced` and `priority` are
        kept so a held delete (which the plugin's `queued` count skips) can be
        told apart from a live entry.
        """
        result = await self.evaluate(
            f"JSON.stringify({ENGINE_PATH}.queue.all().map(e => ({{"
            "path: e.path, action: e.action, kind: e.kind, noteId: e.noteId, crdt: e.crdt,"
            " vaultId: e.vaultId, evidenced: e.evidenced, priority: e.priority,"
            " attempts: e.attempts, timestamp: e.timestamp, nextAttemptAt: e.nextAttemptAt})))",
            timeout=timeout,
        )
        return json.loads(result) if isinstance(result, str) else []

    async def clear_queue(self) -> None:
        """Clear the offline queue (for test isolation)."""
        await self.evaluate(f"{ENGINE_PATH}.queue.entries.clear()")
        logger.info("Queue cleared on CDP port %d", self.port)

    async def reset_sync_state(self) -> None:
        """Clear the offline queue AND sync issues for per-test isolation.

        Quiet, best-effort sibling of clear_queue() used by the per-test
        autouse fixture. The Obsidian instances are session-scoped but
        settings.vaultId churns per test (each test re-registers its vault).
        The offline queue keys entries by `{vaultId}:{path}` and flushQueue
        dequeues by the CURRENT settings.vaultId, so an entry enqueued under
        an earlier test's vaultId can never be dequeued and lingers forever
        (`queue.size` counts entries across ALL vaultIds). Clearing both
        stores between tests stops that cross-test leakage. See engram#635.
        """
        await self.evaluate(
            f"""
            (function() {{
                const se = {ENGINE_PATH};
                if (se && se.queue && se.queue.entries) se.queue.entries.clear();
                if (se && se.issues && typeof se.issues.clearAll === 'function') {{
                    se.issues.clearAll();
                }}
                return 'reset';
            }})()
            """
        )

    async def persist_plugin_data(self) -> None:
        """Synchronously flush settings + queue + sync state to data.json.

        The plugin debounces writes by default; tests that hard-kill the
        Obsidian process (test_31 restart) need to force a flush so all
        on-disk state survives the crash. Drives the plugin's own
        savePluginData so the payload never drifts from what the plugin
        actually persists (private in TS, accessible at runtime).
        """
        await self.evaluate(
            """
            (async () => {
                const p = app.plugins.plugins['engram-vault-sync'];
                await p.savePluginData(p.syncEngine.getLastSync());
                return 'saved';
            })()
            """,
            await_promise=True,
        )

    async def get_offline_status(self) -> bool:
        """Read whether the engine is in offline mode."""
        result = await self.evaluate(f"{ENGINE_PATH}.offline")
        return result is True

    async def get_last_error(self) -> str:
        """Read the engine's last error message."""
        result = await self.evaluate(f"{ENGINE_PATH}.lastError")
        return result if isinstance(result, str) else ""

    async def enable_remote_logging(self) -> None:
        """Enable remote logging via plugin settings and trigger save.

        Remote logging is one facet of the single ``diagnosticsEnabled`` toggle
        (plugin collapsed remoteLoggingEnabled/diagnosticMode/tracingEnabled into
        it); saveSettings() gates rlog().setEnabled on it.
        """
        js = f"""
        (async function() {{
            const plugin = {PLUGIN_PATH};
            plugin.settings.diagnosticsEnabled = true;
            // Default detail is warn; the e2e oracles read info lines.
            plugin.settings.remoteLogLevel = 'info';
            await plugin.saveSettings();
            return 'enabled';
        }})()
        """
        result = await self.evaluate(js, await_promise=True)
        logger.info("Remote logging enabled on CDP port %d: %s", self.port, result)

    async def flush_remote_logs(self, wait_ms: int = 600) -> None:
        """Force-flush remote logs by simulating document hidden state.

        The plugin flushes rlog on visibilitychange→hidden. We temporarily
        override visibilityState on the document instance, dispatch the
        event, then delete the override to restore the prototype getter.

        ``wait_ms`` controls how long to wait inside the renderer for the
        POST /logs request to complete. Default 600 ms covers a typical
        local round-trip; bump it on slow CI shapes. The previous default
        of 3000 ms was overkill — most flushes complete in well under
        500 ms.
        """
        js = f"""
        (async function() {{
            Object.defineProperty(document, 'visibilityState', {{
                value: 'hidden', configurable: true
            }});
            document.dispatchEvent(new Event('visibilitychange'));
            // Remove instance override to restore prototype getter
            delete document.visibilityState;
            // Wait for the async flush HTTP request to complete
            await new Promise(r => setTimeout(r, {int(wait_ms)}));
            return 'flushed';
        }})()
        """
        result = await self.evaluate(js, await_promise=True)
        logger.info("Remote logs flushed on CDP port %d: %s", self.port, result)

    # ------------------------------------------------------------------
    # Step 1: SearchModal helpers
    # ------------------------------------------------------------------

    async def open_search_modal(self) -> None:
        """Run the `search` command — opens SearchModal."""
        await self.evaluate(
            "app.commands.executeCommandById('engram-vault-sync:search')"
        )

    async def wait_for_search_modal(self, timeout: float = 5) -> None:
        """Block until the search modal mounts."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            present = await self.evaluate(
                "Boolean(document.querySelector('.engram-search-modal "
                "input.engram-search-input'))"
            )
            if present:
                return
            await asyncio.sleep(0.1)
        raise TimeoutError("SearchModal did not mount")

    async def type_search_query(self, query: str) -> None:
        """Fill the SearchModal input and dispatch input event."""
        await self.evaluate(
            f"(() => {{const i = document.querySelector("
            f"'.engram-search-modal input.engram-search-input'); "
            f"i.value = {json.dumps(query)}; "
            f"i.dispatchEvent(new Event('input', {{bubbles: true}})); }})()"
        )

    async def get_search_results(self) -> list[dict]:
        """Snapshot rendered results as [{title, folder, snippet}].

        NOTE: source classes are .engram-search-result-title,
        .engram-search-result-path, .engram-search-result-snippet
        on .engram-search-result-item elements.
        Plan used .engram-search-result / .title / .folder / .snippet
        which do not exist in the source — corrected here.
        """
        return await self.evaluate(
            "Array.from(document.querySelectorAll("
            "'.engram-search-modal .engram-search-result-item')).map("
            "el => ({title: el.querySelector('.engram-search-result-title')?.textContent, "
            "folder: el.querySelector('.engram-search-result-path')?.textContent, "
            "snippet: el.querySelector('.engram-search-result-snippet')?.textContent}))"
        )

    # ------------------------------------------------------------------
    # Step 2: SearchView (sidebar) helpers
    # ------------------------------------------------------------------

    async def open_search_sidebar(self) -> None:
        """Run the open-search-sidebar command."""
        await self.evaluate(
            "app.commands.executeCommandById("
            "'engram-vault-sync:open-search-sidebar')"
        )

    async def wait_for_search_view(self, timeout: float = 5) -> None:
        """Block until the SearchView leaf is mounted."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            present = await self.evaluate(
                "Boolean(document.querySelector('.workspace-leaf-content"
                "[data-type=\"engram-search-view\"]'))"
            )
            if present:
                return
            await asyncio.sleep(0.1)
        raise TimeoutError("SearchView did not mount")

    # ------------------------------------------------------------------
    # Step 4: SyncPreviewModal destructive confirm helpers
    # ------------------------------------------------------------------
    #
    # SELECTOR CONCERNS (see report):
    #   - Plan used input.engram-destructive-confirm and
    #     .engram-destructive-submit — neither exists in source.
    #     Source uses .engram-sync-preview-confirm-input and
    #     .engram-sync-preview-confirm-btn — corrected here.

    async def type_destructive_confirm(self, text: str = "delete") -> None:
        """Type into the destructive-confirm input and fire input event."""
        await self.evaluate(
            f"(() => {{const i = document.querySelector("
            f"'.engram-sync-preview-modal .engram-sync-preview-confirm-input'); "
            f"i.value = {json.dumps(text)}; "
            f"i.dispatchEvent(new Event('input', {{bubbles: true}})); }})()"
        )

    async def destructive_submit_enabled(self) -> bool:
        """Return True when the destructive confirm button is enabled."""
        return await self.evaluate(
            "(() => {const b = document.querySelector("
            "'.engram-sync-preview-modal .engram-sync-preview-confirm-btn'); "
            "return Boolean(b) && !b.disabled; })()"
        )

    # ------------------------------------------------------------------
    # Step 5: Sync Center DOM helpers
    # ------------------------------------------------------------------
    #
    # SELECTOR CONCERNS (see report):
    #   - Plan used many selectors (.engram-issue-group, .engram-issue,
    #     data-category, data-count, data-path, data-action, data-status,
    #     .engram-ignored-item, .engram-restore, .engram-activity-entry,
    #     .engram-clear-activity) that do not exist in source.
    #   - Source uses: .engram-sync-center-card (needs-attention, title in
    #     .engram-sync-center-card-title), .engram-sync-center-issue-row,
    #     .engram-sync-center-activity-row (text contains category label +
    #     count), button text "Open"/"Ignore"/"Restore",
    #     .engram-sync-center-activity-action, etc.
    #   - Data attributes (data-category, data-count, data-path, data-action,
    #     data-status) are ABSENT from the plugin source — helpers below use
    #     structural/text queries instead. Tests that depend on .dataset will
    #     need the plugin to add these attributes.

    async def open_sync_center(self) -> None:
        """Run the open-sync-center command and wait for the pane to exist.

        `executeCommandById` returns immediately. On Obsidian 1.13 that leaves
        a new Electron window mid-creation and not yet listed on `/json`, so
        the first settings read raced it. Polling readers self-healed; one-shot
        writes like `click_issue_action` did not.
        """
        await self.evaluate(
            "app.commands.executeCommandById("
            "'engram-vault-sync:open-sync-center')"
        )
        await self.wait_for_settings_window()

    async def get_issue_groups(self) -> list[dict]:
        """Return [{category, count, items: [{path, actions:[...]}]}].

        The Sync Center "Needs attention" area renders one card per failure
        reason (.engram-sync-center-card): category from the card title, file
        rows from .engram-sync-center-issue-row inside (in a collapsed "Show
        files" expander — still in the DOM). Source has no data-* attributes,
        so we parse structurally.
        """
        return await self._settings_evaluate(
            "Array.from(document.querySelectorAll("
            "'.engram-sync-center .engram-sync-center-card')).map(c => ({"
            "category: c.querySelector('.engram-sync-center-card-title')"
            "?.textContent?.trim() || '',"
            "count: c.querySelectorAll('.engram-sync-center-issue-row').length,"
            "items: Array.from(c.querySelectorAll('.engram-sync-center-issue-row')).map(i => ({"
            "path: i.querySelector('.engram-sync-center-issue-path')?.textContent?.trim() || '',"
            "actions: Array.from(i.querySelectorAll('.engram-sync-center-issue-actions button'))"
            ".map(b => b.textContent.trim())}))"
            "}))"
        )

    async def click_issue_action(self, path: str, action: str) -> None:
        """Click an action button ('Open' or 'Ignore') for an issue row by path.

        Matches rows by .engram-sync-center-issue-path text content since
        data-path attribute is absent from source.
        """
        await self._settings_evaluate(
            f"(() => {{"
            f"const rows = document.querySelectorAll("
            f"'.engram-sync-center .engram-sync-center-issue-row');"
            f"for (const row of rows) {{"
            f"const pathEl = row.querySelector('.engram-sync-center-issue-path');"
            f"if (pathEl?.textContent?.trim() !== {json.dumps(path)}) continue;"
            f"const btn = Array.from(row.querySelectorAll("
            f"'.engram-sync-center-issue-actions button'))"
            f".find(b => b.textContent.trim() === {json.dumps(action)});"
            f"if (btn) {{ btn.click(); return; }}"
            f"}}"
            f"}})()"
        )

    async def get_ignored_files(self) -> list[str]:
        """Return paths of all ignored files from the Ignored section.

        Reads .engram-sync-center-issue-path text from the Ignored section's
        issue rows. Source has no .engram-ignored-item class.
        """
        return await self._settings_evaluate(
            "(() => {"
            "const sections = document.querySelectorAll("
            "'.engram-sync-center .engram-sync-center-section');"
            "for (const s of sections) {"
            "const h = s.querySelector('.setting-item-name');"
            "if (!h || !h.textContent.includes('Ignored')) continue;"
            "return Array.from(s.querySelectorAll('.engram-sync-center-issue-path'))"
            ".map(el => el.textContent.trim());"
            "}"
            "return [];"
            "})()"
        )

    async def click_restore_ignored(self, path: str) -> None:
        """Click 'Restore' for an ignored file row matching path."""
        await self._settings_evaluate(
            f"(() => {{"
            f"const rows = document.querySelectorAll("
            f"'.engram-sync-center .engram-sync-center-issue-row');"
            f"for (const row of rows) {{"
            f"const pathEl = row.querySelector('.engram-sync-center-issue-path');"
            f"if (pathEl?.textContent?.trim() !== {json.dumps(path)}) continue;"
            f"const btn = Array.from(row.querySelectorAll("
            f"'.engram-sync-center-issue-actions button'))"
            f".find(b => b.textContent.trim() === 'Restore');"
            f"if (btn) {{ btn.click(); return; }}"
            f"}}"
            f"}})()"
        )

    async def get_activity_entries(self) -> list[dict]:
        """Return [{action, path, status}] from the activity list.

        Reads the row's data-action (the visible label is translated), else
        the .engram-sync-center-activity-action text; -path text content and
        infers status from the row's CSS class (is-ok, is-error, is-skipped).
        """
        return await self._settings_evaluate(
            "Array.from(document.querySelectorAll("
            "'.engram-sync-center .engram-sync-center-activity-row')).map(el => ({"
            # data-action is the raw action; the visible label is translated.
            "action: el.dataset.action || el.querySelector('.engram-sync-center-activity-action')"
            "?.textContent?.trim() || '',"
            "path: el.querySelector('.engram-sync-center-activity-path')"
            "?.textContent?.trim() || '',"
            "status: el.classList.contains('is-ok') ? 'ok' "
            ": el.classList.contains('is-error') ? 'error' "
            ": el.classList.contains('is-skipped') ? 'skipped' : ''}))"
        )

    async def click_clear_activity(self) -> None:
        """Click the 'Clear' button in the Activity section heading.

        The button is injected by Obsidian's Setting.addButton API — no
        stable custom class. We find it by looking for a button with text
        'Clear' inside the Activity section's setting-item container.
        """
        await self._settings_evaluate(
            "(() => {"
            "const sections = document.querySelectorAll("
            "'.engram-sync-center .engram-sync-center-section');"
            "for (const s of sections) {"
            "const h = s.querySelector('.setting-item-name');"
            "if (!h || !h.textContent.includes('Activity')) continue;"
            "const btn = Array.from(s.querySelectorAll('.setting-item-control button'))"
            ".find(b => b.textContent.trim() === 'Clear');"
            "if (btn) { btn.click(); return; }"
            "}"
            "})()"
        )

    # ------------------------------------------------------------------
    # Step 6: Settings / command / status-bar / ribbon helpers
    # ------------------------------------------------------------------
    #
    # SELECTOR CONCERNS (see report):
    #   - Plan used .engram-status-bar-item — source uses
    #     .engram-status-bar-clickable — corrected here.

    async def close_settings(self) -> None:
        """Close Settings, in whichever form this Obsidian uses.

        Nothing in the harness did this. On 1.13 Settings is a separate window,
        so `dismiss_modals` (which dispatches Escape at `.modal-container` in
        the MAIN window) cannot reach it — the first test to open the Sync
        Center leaked it open for the rest of the session, and later reads saw
        a previous test's rendered rows instead of a fresh pane.
        """
        await self.evaluate("app.setting?.close?.()")
        self._settings_ws = None

    async def open_settings_tab(self, tab: str) -> None:
        """Open plugin settings and navigate to a sub-tab.

        tab ∈ {'about','connection','sync-center','advanced'}
        """
        await self.evaluate(
            "app.commands.executeCommandById("
            "'app:open-settings'); app.setting.openTabById("
            f"'engram-vault-sync'); app.setting.activeTab.selectSubtab("
            f"{json.dumps(tab)})"
        )

    async def run_command(self, command_id: str) -> None:
        """Execute a plugin command. Prepends plugin prefix if bare id given."""
        full = (
            command_id
            if ":" in command_id
            else f"engram-vault-sync:{command_id}"
        )
        await self.evaluate(
            f"app.commands.executeCommandById({json.dumps(full)})"
        )

    # ------------------------------------------------------------------
    # Live Preview table-cell editor (Engram-obsidian#487)
    # ------------------------------------------------------------------

    async def open_note_in_live_preview(self, path: str) -> str:
        """Open `path` in the active leaf and force Live Preview.

        Live Preview (mode=source, source=False) is what renders a table as the
        `.cm-table-widget` whose cells are NESTED EditorViews. Source mode shows
        raw pipe markdown and creates no cell editor at all, so a test that does
        not force this is not exercising the widget.
        """
        return await self.evaluate(
            """
            (async () => {
              const f = app.vault.getAbstractFileByPath(%s);
              if (!f) return "no-file";
              const leaf = app.workspace.getLeaf(false);
              await leaf.openFile(f);
              const view = leaf.view;
              await view.setState(
                { ...view.getState(), mode: "source", source: false },
                { history: false },
              );
              return app.workspace.activeEditor?.file?.path ?? "no-active";
            })()
            """
            % json.dumps(path),
            await_promise=True,
        )

    async def enter_table_cell(self, cell_text: str, timeout: float = 10) -> dict:
        """Put the cursor in the table cell containing `cell_text`, as a click does.

        Returns `{"cellEditor": bool, "cellText": str, ...}`. Callers MUST assert
        `cellEditor` — if Obsidian never built the nested editor then nothing was
        staged and every downstream assertion would pass vacuously.

        Drives a CM6 selection into the cell's source range rather than
        dispatching synthetic pointer events. That IS the click path: CodeMirror
        turns a click into a selection, and Obsidian's table widget builds the
        cell editor from `getSelectedCell(selection)`. Synthetic PointerEvents
        with correct coordinates do NOT produce a cell editor under Xvfb, so a
        pointer-based helper would fail the staging gate and prove nothing.

        `editorComponent` is the internal editor that owns `tableCell`;
        `activeEditor.editor` is the public Editor wrapper and has no such field.
        """
        return await self.evaluate(
            """
            (async () => {
              const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
              const deadline = Date.now() + %d;
              const ec = app.workspace.activeEditor?.editor?.editorComponent;
              if (!ec?.cm) return { error: "no-editor-component" };
              if (!document.querySelector(".cm-table-widget")) {
                return { error: "table-not-rendered-as-widget" };
              }
              const cm = ec.cm;
              const needle = %s;
              const at = cm.state.doc.toString().indexOf(needle);
              if (at < 0) return { error: "cell-text-not-in-document" };
              const pos = at + Math.floor(needle.length / 2);

              cm.focus();
              cm.dispatch({ selection: { anchor: pos, head: pos }, scrollIntoView: true });

              while (Date.now() < deadline) {
                const cell = ec.tableCell?.cm;
                if (cell) {
                  return {
                    cellEditor: true,
                    cellText: cell.state.doc.toString(),
                    cellLen: cell.state.doc.length,
                  };
                }
                await sleep(100);
              }
              return { cellEditor: false, tableCell: String(ec.tableCell) };
            })()
            """
            % (int(timeout * 1000), json.dumps(cell_text)),
            await_promise=True,
        )

    async def table_cell_text(self) -> str:
        """Text currently inside the active table-cell editor ("" when none)."""
        return await self.evaluate(
            "app.workspace.activeEditor?.editor?.editorComponent"
            "?.tableCell?.cm?.state.doc.toString() ?? ''"
        )

    async def live_viewer_count(self, path: str) -> int:
        """How many EditorViews the CRDT layer has bound to `path`.

        One open note is exactly one viewer. Obsidian's nested table-cell editor
        inherits the parent's `editorInfoField` (same MarkdownView, same file),
        so before the fix it bound as a SECOND viewer of the same path — and its
        reconcile then adopted the whole note body into the cell.
        """
        return await self.evaluate(
            """
            (() => {
              const p = app.plugins.plugins["engram-vault-sync"];
              const viewers = p?.crdtLiveViews?.refcount?.viewers;
              if (!viewers) return -1;
              return viewers.get(%s)?.size ?? 0;
            })()
            """
            % json.dumps(path)
        )

    async def click_status_bar(self) -> None:
        """Click the Engram status bar item."""
        await self.evaluate(
            "document.querySelector('.status-bar "
            ".engram-status-bar-clickable').click()"
        )

    async def get_status_bar_text(self) -> str:
        """Read the Engram status bar item text."""
        return await self.evaluate(
            "document.querySelector('.status-bar "
            ".engram-status-bar-clickable')?.textContent || ''"
        )

    async def click_ribbon(self) -> None:
        """Click the Engram ribbon icon (aria-label contains 'Engram')."""
        await self.evaluate(
            "Array.from(document.querySelectorAll('.side-dock-ribbon-action'))"
            ".find(el => el.getAttribute('aria-label')?.includes('Engram'))"
            ".click()"
        )

    # ------------------------------------------------------------------
    # Step 7: has_* skip-gate helpers
    # ------------------------------------------------------------------

    async def has_search_modal(self) -> bool:
        """True when the plugin exposes the 'search' command."""
        return await self.evaluate(
            "Boolean(app.commands.findCommand("
            "'engram-vault-sync:search'))"
        )

    async def has_sync_center(self) -> bool:
        """True when the plugin exposes the 'open-sync-center' command."""
        return await self.evaluate(
            "Boolean(app.commands.findCommand("
            "'engram-vault-sync:open-sync-center'))"
        )

    async def has_command(self, command_id: str) -> bool:
        """True when the plugin exposes the given command id."""
        return await self.evaluate(
            f"Boolean(app.commands.findCommand("
            f"'engram-vault-sync:{command_id}'))"
        )

    async def has_ribbon(self) -> bool:
        """True when an Engram ribbon icon is present in the sidebar."""
        return await self.evaluate(
            "Array.from(document.querySelectorAll('.side-dock-ribbon-action'))"
            ".some(el => el.getAttribute('aria-label')?.includes('Engram'))"
        )

    # ------------------------------------------------------------------
    # Step 11: SyncProgressModal helpers
    # ------------------------------------------------------------------
    #
    # SELECTOR CORRECTIONS vs plan draft:
    #   - Plan used `.engram-phase`; source uses `.engram-progress-phase`
    #     (sync-progress-modal.ts line 50: cls: "engram-progress-phase").
    #   - Plan used `progress` element; source has no <progress> tag.
    #     The bar is a div.engram-progress-bar-inner with inline style.width.
    #     get_progress_percent() parses the width percentage from that style.
    #   - Plan used `.engram-bg-btn`; the button has no CSS class in source.
    #     click_progress_background() matches by text "Run in background"
    #     inside .engram-progress-buttons.

    async def get_progress_phase(self) -> str | None:
        """Read the phase label text from the SyncProgressModal.

        Returns None when the modal is not mounted.  Source class is
        .engram-progress-phase (plan draft used .engram-phase — corrected).
        """
        return await self.evaluate(
            "document.querySelector("
            "'.engram-sync-progress-modal .engram-progress-phase')?.textContent"
        )

    async def get_progress_percent(self) -> int | None:
        """Return the progress bar fill as an integer percentage (0–100).

        Reads the inline style.width from div.engram-progress-bar-inner.
        The modal uses a CSS-width div, not a <progress> element — plan draft
        used ``progress[value]`` which does not exist in source.
        Returns None when the modal is not mounted or width is not set.
        """
        return await self.evaluate(
            "(() => {"
            "const bar = document.querySelector("
            "'.engram-sync-progress-modal .engram-progress-bar-inner');"
            "if (!bar) return null;"
            "const w = bar.style.width;"
            "if (!w || !w.endsWith('%')) return null;"
            "return Math.round(parseFloat(w));"
            "})()"
        )

    async def click_progress_background(self) -> None:
        """Click the 'Run in background' button to dismiss the progress modal.

        The button has no CSS class in source; we locate it by text content
        inside .engram-progress-buttons.  The plan draft used .engram-bg-btn
        which does not exist — corrected to text-match.
        """
        await self.evaluate(
            "(() => {"
            "const btns = document.querySelectorAll("
            "'.engram-sync-progress-modal .engram-progress-buttons button');"
            "const btn = Array.from(btns)"
            ".find(b => b.textContent.trim() === 'Run in background');"
            "if (btn) btn.click();"
            "})()"
        )

    async def wait_for_progress_modal_closed(self, timeout: float = 10) -> None:
        """Poll until .engram-sync-progress-modal is gone from the DOM."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            present = await self.evaluate(
                "Boolean(document.querySelector('.engram-sync-progress-modal'))"
            )
            if not present:
                return
            await asyncio.sleep(0.1)
        raise TimeoutError(
            f"SyncProgressModal still mounted after {timeout}s on CDP port {self.port}"
        )
