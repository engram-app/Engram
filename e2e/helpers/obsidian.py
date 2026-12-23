"""Obsidian process manager — starts headless Obsidian with Xvfb and CDP.

Each instance gets its own --user-data-dir for full isolation (required for
running multiple Obsidian processes simultaneously). Community plugins are
enabled via CDP after startup since fresh installs have restricted mode on.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import re
import logging
import os
import shutil
import subprocess
import time
import warnings
from collections.abc import Awaitable, Callable
from pathlib import Path

import requests

from websockets.sync.client import connect as ws_connect

from .cdp import MAIN_WINDOW_PROBE, PLUGIN_ID, CdpClient

logger = logging.getLogger(__name__)

# Resolves 'ok' only in the main window, so stop() can try targets in order.
QUIT_EXPR = (
    f"({MAIN_WINDOW_PROBE}) ? (setTimeout(() => (window.electron || require('electron'))"
    ".remote.app.quit(), 0), 'ok') : 'not-main-window'"
)


class ObsidianQuitPath(UserWarning):
    """Which way stop(keep_config=True) ended Obsidian; shown in CI's warnings summary."""

DEFAULT_OBSIDIAN_BIN = Path.home() / "Applications" / "Obsidian.AppImage"
# Pre-extracted directory (created by setup-runner.sh) skips squashfs extraction
DEFAULT_OBSIDIAN_EXTRACTED = Path.home() / "Applications" / "obsidian-extracted"


DEVTOOLS_ACTIVE_PORT = "DevToolsActivePort"


class CdpPortHijacked(RuntimeError):
    """The CDP port answered, but not as Chromium DevTools."""


def read_devtools_active_port(user_data_dir: Path) -> int | None:
    """Port Chromium bound for `--remote-debugging-port=0`, or None if not yet.

    Chromium writes `<port>\n<browser ws path>` to DevToolsActivePort in the
    profile dir once the DevTools server listens. Electron passes its
    DIR_SESSION_DATA there, which defaults to DIR_USER_DATA, which
    `--user-data-dir` overrides; Obsidian never re-points sessionData.
    """
    try:
        first = (user_data_dir / DEVTOOLS_ACTIVE_PORT).read_text().split("\n", 1)[0].strip()
    except FileNotFoundError:
        return None
    # Not atomic on Chromium's side: an empty/partial read just means "poll again".
    return int(first) if first.isdigit() else None


def check_devtools_version(port: int, resp: requests.Response) -> None:
    """Raise unless `/json/version` came from a Chromium/Electron browser."""
    body = None
    if resp.status_code == 200:
        try:
            body = resp.json()
        except ValueError:
            pass
    if not isinstance(body, dict) or "Browser" not in body:
        raise CdpPortHijacked(
            f"port {port} is held by another process, not Obsidian's DevTools: "
            f"GET /json/version -> {resp.status_code} ({len(resp.content)} bytes): "
            f"{resp.text[:200]!r}"
        )


class ObsidianInstance:
    """Manages a single headless Obsidian instance on a virtual display."""

    def __init__(
        self,
        name: str,
        vault_path: Path,
        display: str,
        api_url: str,
        api_key: str,
        plugin_src: Path,
        obsidian_bin: Path = DEFAULT_OBSIDIAN_BIN,
        client_id: str | None = None,
        config_dir: Path | None = None,
    ):
        self.name = name
        self.vault_path = vault_path
        # Chromium picks the CDP port itself (`--remote-debugging-port=0`);
        # _wait_for_cdp reads it back. A pre-picked port was a TOCTOU race on
        # the shared runner: run 39520960336's resumed instance found its port
        # already taken by a foreign HTTP server minutes after CI allocated it.
        self.cdp_port: int | None = None
        # The instance's own CDP client; _wait_for_cdp retargets it whenever a
        # restart lands on a new port, so fixtures holding it stay valid.
        self.cdp: CdpClient | None = None
        self.display = display
        self.api_url = api_url
        self.api_key = api_key
        self.plugin_src = plugin_src
        self.obsidian_bin = obsidian_bin
        self.client_id = client_id
        # Isolated config dir per instance (overridable for parallel CI)
        self.config_dir = config_dir or Path(f"/tmp/e2e-obsidian-config-{name.lower()}")
        self.vault_id = hashlib.md5(str(vault_path).encode()).hexdigest()[:16]
        self._xvfb_proc: subprocess.Popen | None = None
        self._obsidian_proc: subprocess.Popen | None = None
        # Declared here, not just where they're opened: stop() reads them, and
        # stop() runs even when start() raised partway through.
        self._xvfb_stderr = None
        self._obsidian_stderr = None
        # Set by stop(keep_config=True); the next async_start(restart=True)
        # then reuses the profile instead of wiping it.
        self._config_kept = False

    def start(self) -> None:
        """Start Xvfb, configure vault, launch Obsidian, enable plugin via CDP."""
        logger.info("[%s] Starting on display %s", self.name, self.display)

        self._prepare_vault()
        self._prepare_config()
        self._start_xvfb()

        # The death report has to run on the FAILURE path here, not only in
        # stop(). Pytest fixtures call start() before their yield, and a
        # fixture that raises during setup never runs its teardown — so an
        # Obsidian OOM-killed during boot would raise out of _wait_for_cdp with
        # stop() never called, and produce exactly the bare `Errno 111` this
        # reporting exists to replace. That is also the likeliest moment to be
        # killed: boot is when the process is hungriest.
        try:
            self._start_obsidian()
            self._wait_for_cdp()
            self._enable_plugin_via_cdp()
        except Exception:
            self._report_premature_death()
            raise

        logger.info("[%s] Fully ready", self.name)

    def stop(self, *, keep_config: bool = False, kill: bool = False) -> None:
        """Kill Obsidian (including extracted child processes) and Xvfb.

        Args:
            keep_config: Keep the profile dir (--user-data-dir), like a real
                app restart. Obsidian SecretStorage lives there (encrypted in
                the profile's localStorage), so wiping it signs the device out.
            kill: With keep_config, skip the clean quit: a crash.
        """
        logger.info("[%s] Stopping", self.name)

        # Sample liveness BEFORE the pkill below, or every teardown looks like
        # a death. A non-None code here means the process was ALREADY gone when
        # teardown ran — nobody asked it to exit, it just went.
        #
        # This is the signal the "six unrelated CRDT tests failed at once"
        # investigations kept lacking: the tests only ever saw `Errno 111
        # Connection refused` from CDP, which cannot distinguish a crash from
        # an OOM kill from a stray pkill. See
        # docs/context/e2e-simultaneous-failures-obsidian-death.md.
        self._report_premature_death()

        # A kept profile must hold what the app wrote: SecretStorage lives in
        # localStorage, which Chromium flushes lazily, so a SIGKILL right after
        # sign-in restarts the device signed out. Quit cleanly first.
        if keep_config and not kill:
            self._graceful_quit()

        # Kill all processes using our user-data-dir (catches extracted binary children)
        # Must use SIGKILL — Obsidian ignores SIGTERM
        subprocess.run(
            ["pkill", "-9", "-f", f"user-data-dir={self.config_dir}"],
            capture_output=True,
        )
        time.sleep(0.5)

        for proc, label in [
            (self._obsidian_proc, "Obsidian"),
            (self._xvfb_proc, "Xvfb"),
        ]:
            if proc and proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)
                logger.info("[%s] %s stopped", self.name, label)

        if keep_config:
            # The old port would be read back before Chromium rewrites it.
            (self.config_dir / DEVTOOLS_ACTIVE_PORT).unlink(missing_ok=True)
            self._config_kept = True
            return

        self._config_kept = False
        # Clean up config dir
        if self.config_dir.exists():
            shutil.rmtree(self.config_dir, ignore_errors=True)

    def _graceful_quit(self, timeout: float = 10) -> bool:
        """Ask Obsidian to quit via CDP and wait for it to exit. True if it did.

        Same call as Obsidian's own Relaunch button (`electron.remote.app.quit()`),
        deferred with setTimeout so the evaluate reply goes out before the
        process does. Sync websocket on purpose: stop() is sync but is called
        from async tests, so the async CdpClient can't be driven from here.

        Tries each page target until the main window (MAIN_WINDOW_PROBE, same
        test `_resolve_ws_url` uses) answers 'ok': Obsidian 1.13+ can list the
        settings window first. A JS exception reply counts as not sent. A send
        whose reply is slow still waits the full `timeout` for exit, since the
        quit may already be flushing. On False the caller pkills.
        """
        sent = False
        try:
            targets = self.cdp._list_page_targets() if self.cdp else []
        except Exception as e:  # CDP gone: nothing to ask, pkill fallback runs
            targets = []
            logger.warning("[%s] Graceful quit: no CDP targets (%r)", self.name, e)
        for target in targets:
            try:
                with ws_connect(target["webSocketDebuggerUrl"], open_timeout=5) as ws:
                    ws.send(json.dumps({
                        "id": 1,
                        "method": "Runtime.evaluate",
                        "params": {"expression": QUIT_EXPR, "returnByValue": True},
                    }))
                    try:
                        resp = json.loads(ws.recv(timeout=5))
                    except TimeoutError:
                        sent = True  # evaluated or not, it may be quitting: wait it out
                        break
            except Exception as e:  # this target is unreachable; try the next
                logger.warning("[%s] Graceful quit: target failed (%r)", self.name, e)
                continue
            if resp.get("result", {}).get("result", {}).get("value") == "ok":
                sent = True
                break
            logger.warning("[%s] Graceful quit: target replied %s", self.name, resp)

        if sent:
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                if self._obsidian_exited():
                    self._report_quit_path(
                        f"graceful app.quit() in {timeout - (deadline - time.monotonic()):.1f}s"
                    )
                    return True
                time.sleep(0.25)
            self._report_quit_path(f"pkill -9 (still running {timeout:.0f}s after app.quit())")
        else:
            self._report_quit_path("pkill -9 (app.quit() not accepted by any CDP target)")
        return False

    def _obsidian_exited(self) -> bool:
        return subprocess.run(
            ["pgrep", "-f", f"user-data-dir={self.config_dir}"], capture_output=True
        ).returncode != 0

    def _report_quit_path(self, path: str) -> None:
        """Log AND warn: the clerk e2e step runs under xdist, where log_cli
        shows nothing, but the warnings summary prints even on a green run."""
        msg = f"[{self.name}] Obsidian quit path: {path}"
        logger.warning(msg)
        warnings.warn(msg, ObsidianQuitPath, stacklevel=2)

    # Signals worth naming rather than leaving as a bare negative number.
    # -9 is the one that matters: the OOM killer and a stray `pkill -9` both
    # land here, and those are the two known ways an e2e Obsidian dies on the
    # shared runner VM.
    _SIGNAL_NAMES = {
        -9: "SIGKILL — OOM killer, or another job's `pkill -9`",
        -11: "SIGSEGV — crash",
        -6: "SIGABRT — crash",
        -15: "SIGTERM — something asked it to exit",
    }

    def _report_premature_death(self) -> None:
        """Log loudly if a process exited on its own before teardown."""
        for proc, label in [
            (self._obsidian_proc, "Obsidian"),
            (self._xvfb_proc, "Xvfb"),
        ]:
            if proc is None:
                continue
            rc = proc.poll()
            if rc is None:
                continue

            # rc == 0 is a CLEAN exit, not a death. It is also expected on the
            # AppImage path: the launcher can exit 0 after handing off to the
            # extracted binary, which is why stop() kills by user-data-dir
            # rather than by this pid. Treating 0 as a death would put an ERROR
            # in every healthy teardown and make the signal worthless from the
            # first run.
            if rc == 0:
                logger.debug(
                    "[%s] %s had already exited cleanly (pid %d, rc=0)",
                    self.name, label, proc.pid,
                )
                continue

            reason = self._SIGNAL_NAMES.get(rc, f"exit code {rc}")
            logger.error(
                "[%s] %s DIED BEFORE TEARDOWN (pid %d, rc=%d: %s)%s",
                self.name, label, proc.pid, rc, reason,
                self._stderr_tail(label),
            )

    def _stderr_tail(self, label: str) -> str:
        """Last few stderr lines for a dead process, or '' if we have none.

        A SIGKILL leaves nothing behind — the process never gets to write — so
        an empty tail next to rc=-9 is itself informative rather than a gap.
        """
        f = self._obsidian_stderr if label == "Obsidian" else self._xvfb_stderr
        if f is None:
            return ""
        try:
            f.flush()
            f.seek(0)
            text = f.read().decode("utf-8", errors="replace").strip()
        except Exception as e:  # noqa: BLE001 - diagnostics must never mask the death
            return f"\n  <could not read stderr: {e}>"
        if not text:
            return "\n  (stderr empty — consistent with SIGKILL)"
        tail = "\n  ".join(text.splitlines()[-10:])
        return f"\n  stderr tail:\n  {tail}"

    def read_data_json(self) -> dict:
        """Read the plugin's persisted data.json without mutating it.

        Companion to mutate_data_json — used by tests that need to poll
        persisted state (e.g. waiting for syncCursor to appear) rather than
        rewrite it.
        """
        return self._read_data_json_resilient()[0]

    async def wait_for_saved_data(
        self,
        cdp: CdpClient,
        ready: Callable[[dict], object],
        what: str,
        *,
        before_each: Callable[[], Awaitable[object]] | None = None,
        timeout: float = 60,
        interval: float = 0.5,
    ) -> dict:
        """Save the plugin's state and read data.json until `ready(data)` holds.

        One save can race a write the plugin has not made yet, so poll.
        `before_each` runs ahead of every save. `what` names the wait in the
        error; note rows stay out of it, only the keys are listed.
        """
        deadline = time.monotonic() + timeout
        data: dict = {}
        while time.monotonic() < deadline:
            if before_each:
                await before_each()
            await cdp.persist_plugin_data()
            data = self.read_data_json()
            if ready(data):
                return data
            await asyncio.sleep(interval)
        raise TimeoutError(
            f"precondition: data.json never had {what} within {timeout}s; keys={sorted(data)}"
        )

    def _read_data_json_resilient(self) -> tuple[dict, Path]:
        """Read data.json the way the plugin does (plugin-data-io.ts): primary,
        then .bak, then .tmp. Its atomic write stages .tmp, demotes the live
        file to .bak, then renames .tmp over the primary; an instance stopped
        between the last two steps leaves NO primary, and a primary-only read
        raised FileNotFoundError on a perfectly recoverable state.
        """
        p = self.vault_path / ".obsidian" / "plugins" / "engram-vault-sync" / "data.json"
        for candidate in (p, p.with_name("data.json.bak"), p.with_name("data.json.tmp")):
            try:
                text = candidate.read_text(encoding="utf-8")
                if text.strip():
                    return json.loads(text), p
            except (FileNotFoundError, json.JSONDecodeError):
                continue
        raise FileNotFoundError(f"no readable data.json, .bak or .tmp under {p.parent}")

    def mutate_data_json(self, mutator) -> None:
        """Stop-state helper: rewrite the plugin's persisted data.json.

        Call only while the instance is stopped. `mutator` receives the parsed
        dict and mutates in place (e.g. wipe noteIds, keep syncCursor) so tests
        can construct RESUMED-device states no fresh boot produces.
        """
        data, p = self._read_data_json_resilient()
        mutator(data)
        # Writing the primary makes it authoritative again; the plugin reads it first.
        p.write_text(json.dumps(data), encoding="utf-8")

    def _prepare_vault(self) -> None:
        """Create vault directory with plugin files and pre-configured settings."""
        if self.vault_path.exists():
            shutil.rmtree(self.vault_path)

        plugin_dir = self.vault_path / ".obsidian" / "plugins" / "engram-vault-sync"
        plugin_dir.mkdir(parents=True)

        for fname in ("main.js", "manifest.json", "styles.css"):
            src = self.plugin_src / fname
            if src.exists():
                shutil.copy2(src, plugin_dir / fname)
            elif fname == "styles.css":
                (plugin_dir / fname).write_text("")
            else:
                raise FileNotFoundError(f"Plugin file not found: {src}")

        settings = {
            "apiUrl": re.sub(r"/api/?$", "", self.api_url),
            "apiKey": self.api_key,
            "ignorePatterns": "",
            "syncIntervalMinutes": 1,
            "debounceMs": 500,
            "liveSyncEnabled": True,
            "maxFileSizeMB": 5,
            # Ship client logs suite-wide (default is off). Every device's
            # receive/materialize lines (categories channel/ws/pull) then land
            # in client_logs, correlated to the #908 server breadcrumbs, so a
            # delivery flake's FIRST failing run carries client-side evidence
            # (non-deterministic flakes can't be reproduced on demand). Read by
            # helpers/log_oracle.py::wait_for_delivery. Remote logging is a facet
            # of the single diagnosticsEnabled toggle (plugin collapsed the three
            # legacy diagnostics flags into it).
            "diagnosticsEnabled": True,
            # The plugin ships warn+ by default and caps lines per 10 min
            # (Engram-obsidian client log diet). The oracle reads info lines
            # from a session-long device, so ask for info and lift the cap.
            "remoteLogLevel": "info",
            "remoteLogBudget": 0,
        }
        # No enableCrdt key: CRDT is the only sync path. The plugin retired the
        # setting (settings-migrate strips it) and the backend always
        # advertises the `crdt:` topic.
        if self.client_id:
            settings["clientId"] = self.client_id
        data = {
            "settings": settings,
            "lastSync": "2020-01-01T00:00:00Z",
            "offlineQueue": [],
        }
        (plugin_dir / "data.json").write_text(json.dumps(data), encoding="utf-8")

        obsidian_dir = self.vault_path / ".obsidian"
        (obsidian_dir / "community-plugins.json").write_text(
            '["engram-vault-sync"]', encoding="utf-8"
        )

        logger.info("[%s] Vault prepared at %s", self.name, self.vault_path)

    def _prepare_config(self) -> None:
        """Create isolated Obsidian config directory with our vault registered."""
        if self.config_dir.exists():
            shutil.rmtree(self.config_dir)
        self.config_dir.mkdir(parents=True)

        config = {
            "vaults": {
                self.vault_id: {
                    "path": str(self.vault_path),
                    "ts": int(time.time() * 1000),
                    "open": True,
                }
            }
        }
        (self.config_dir / "obsidian.json").write_text(json.dumps(config))
        logger.info("[%s] Config prepared at %s", self.name, self.config_dir)

    def _start_xvfb(self) -> None:
        """Start Xvfb virtual framebuffer.

        Pre-flight kills any orphan Xvfb on this display + clears its lock.
        A fixture whose setup raises after _start_xvfb (e.g., _start_obsidian
        fails) doesn't run inst.stop(), so Xvfb leaks; pytest-rerunfailures
        then recreates the fixture and the new Xvfb errors with "Server is
        already active for display N". Cleaning unconditionally is safe: only
        this test process should ever hold a display in this range: in CI the
        job holds the window's lock (ci/bin/claim-display-window).

        Records `<config_dir>.xvfb.pid` ("<pid> <display>"): the job's
        teardown (ci/bin/release-display-window) kills only the Xvfb pids
        recorded there, never every Xvfb in a display range.
        """
        display_num = self.display.lstrip(":")
        subprocess.run(
            ["pkill", "-9", "-f", f"Xvfb {self.display} "],
            capture_output=True,
        )
        # Wait for the killed process to release the lock, then clean.
        time.sleep(0.2)
        for path in (f"/tmp/.X{display_num}-lock", f"/tmp/.X11-unix/X{display_num}"):
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass

        stderr_path = f"/tmp/xvfb-stderr-{display_num}-{os.getpid()}.log"
        self._xvfb_stderr = open(stderr_path, "w+b")
        self._xvfb_proc = subprocess.Popen(
            ["Xvfb", self.display, "-screen", "0", "1024x768x24", "-ac"],
            stdout=subprocess.DEVNULL,
            stderr=self._xvfb_stderr,
        )
        Path(f"{self.config_dir}.xvfb.pid").write_text(
            f"{self._xvfb_proc.pid} {display_num}\n", encoding="utf-8"
        )
        time.sleep(0.5)
        if self._xvfb_proc.poll() is not None:
            rc = self._xvfb_proc.returncode
            try:
                self._xvfb_stderr.flush()
                self._xvfb_stderr.seek(0)
                err = self._xvfb_stderr.read().decode("utf-8", errors="replace")
            except Exception as e:
                err = f"<could not read stderr: {e}>"
            raise RuntimeError(
                f"Xvfb failed to start on display {self.display} "
                f"(rc={rc}, stderr_path={stderr_path}):\n{err}"
            )
        logger.info("[%s] Xvfb started on %s", self.name, self.display)

    @property
    def runtime_dir(self) -> Path:
        """This instance's own XDG_RUNTIME_DIR.

        Obsidian 1.12+ hands a second launch's argv (an "Open with" file, a CLI
        command) to the running app over a unix socket at
        `$XDG_RUNTIME_DIR/.obsidian-cli.sock`, else `~/.obsidian-cli.sock`, and
        every instance unlinks and re-binds that path at startup. All e2e
        instances share HOME, so without a per-instance dir the last Obsidian
        started owns the socket and a hand-off to any other one fails
        ("Unable to connect to main process"). Kept outside `config_dir`,
        which a restart wipes.
        """
        return Path(f"{self.config_dir}-xdg-run")

    def _launch_env(self) -> dict:
        self.runtime_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        return {
            "DISPLAY": self.display,
            "HOME": str(Path.home()),
            "PATH": "/usr/bin:/bin:/usr/local/bin",
            "XDG_RUNTIME_DIR": str(self.runtime_dir),
        }

    def _launch_cmd(self, *, debug_port: bool = True) -> list[str]:
        """The Obsidian command line for this instance's profile.

        Prefers the pre-extracted binary (setup-runner.sh creates it; skips
        squashfs extraction, saves ~15-30s), else the AppImage with
        --appimage-extract-and-run. `debug_port=False` is for a second process
        that only hands argv to the running one (`open_external_file`).
        """
        extracted_bin = DEFAULT_OBSIDIAN_EXTRACTED / "obsidian"
        if extracted_bin.exists():
            cmd = [str(extracted_bin)]
        else:
            cmd = [str(self.obsidian_bin), "--appimage-extract-and-run"]
        cmd += ["--no-sandbox"]
        if debug_port:
            cmd += ["--remote-debugging-port=0", "--remote-allow-origins=http://127.0.0.1"]
        return cmd + ["--disable-gpu", f"--user-data-dir={self.config_dir}"]

    def _start_obsidian(self) -> None:
        """Launch Obsidian with isolated config (`_launch_cmd`)."""
        env = self._launch_env()
        cmd = self._launch_cmd()
        logger.info(
            "[%s] Using %s",
            self.name,
            "AppImage" if "--appimage-extract-and-run" in cmd else "pre-extracted binary",
        )

        # stderr to a file, not DEVNULL — same treatment Xvfb already gets
        # above. Discarding it meant a crash left no record anywhere and every
        # death looked identical from the test side: `Errno 111`.
        stderr_path = f"/tmp/obsidian-stderr-{self.name.lower()}-{os.getpid()}.log"
        self._obsidian_stderr = open(stderr_path, "w+b")

        self._obsidian_proc = subprocess.Popen(
            cmd,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=self._obsidian_stderr,
        )
        logger.info(
            "[%s] Obsidian launched (PID %d, stderr=%s)",
            self.name, self._obsidian_proc.pid, stderr_path,
        )

    def open_external_file(self, path: Path, timeout: float = 60) -> None:
        """Open `path` the way the OS does for "Open with Obsidian".

        Finder, a file manager or `xdg-open` start a SECOND Obsidian process
        with the file in argv. Electron's single-instance lock (keyed by the
        profile, hence the same --user-data-dir) hands that argv to the running
        instance (`second-instance`) and the new process exits. Obsidian 1.14+
        then opens a file outside the vault in place, in the current window.
        """
        cmd = self._launch_cmd(debug_port=False) + [str(path)]
        proc = subprocess.run(
            cmd,
            env=self._launch_env(),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            timeout=timeout,
        )
        logger.info(
            "[%s] second-instance open of an outside file exited rc=%d stderr=%r",
            self.name,
            proc.returncode,
            proc.stderr.decode("utf-8", errors="replace")[-500:],
        )

    def _wait_for_cdp(self, timeout: float = 60) -> None:
        """Poll until Chromium reports its CDP port and that port answers."""
        deadline = time.monotonic() + timeout
        port = None
        while time.monotonic() < deadline:
            port = read_devtools_active_port(self.config_dir)
            if port is not None:
                try:
                    resp = requests.get(f"http://127.0.0.1:{port}/json/version", timeout=2)
                # Refused (not listening yet) or slow (Chromium accepted the
                # socket but is still booting; `ReadTimeout` is not a
                # `ConnectionError`): poll again until the deadline.
                except (requests.ConnectionError, requests.Timeout):
                    pass
                else:
                    check_devtools_version(port, resp)  # fail fast, don't poll a foreign server
                    self.cdp_port = port
                    if self.cdp is None:
                        self.cdp = CdpClient(port)
                    else:
                        self.cdp.retarget(port)
                    logger.info("[%s] CDP ready on port %d", self.name, port)
                    return
            time.sleep(0.5)
        if port is None:
            raise TimeoutError(
                f"[{self.name}] no {DEVTOOLS_ACTIVE_PORT} in {self.config_dir} after {timeout}s"
            )
        raise TimeoutError(f"[{self.name}] CDP not answering on port {port} after {timeout}s")

    async def _enable_plugin_async(
        self, before_plugin: Callable[[], Awaitable[None]] | None = None
    ) -> None:
        """Enable community plugins and load engram-vault-sync via CDP.

        Fresh Obsidian installs have restricted mode on. The gate is:
        localStorage.getItem("enable-plugin-" + app.appId) === "true"
        We set this flag, then load the plugin programmatically.

        A kept profile (stop(keep_config=True)) boots with the flag already
        set, so Obsidian loads the plugin itself. Loading it again races that
        load into two instances; the second throws on registerView before its
        onLayoutReady is wired, and if it is the one left in app.plugins the
        engine never turns ready. Load only when Obsidian won't.
        """
        cdp = CdpClient(self.cdp_port)

        # Wait for app object to be available
        for _ in range(30):
            try:
                app_type = await cdp.evaluate("typeof app")
                if app_type == "object":
                    break
            except Exception:
                pass
            await asyncio.sleep(1)
        else:
            raise TimeoutError("Obsidian app object not available")

        # Wait for vault adapter to be ready (manifests loaded)
        for _ in range(20):
            try:
                manifests = await cdp.evaluate(
                    "JSON.stringify(Object.keys(app.plugins.manifests))"
                )
                if "engram-vault-sync" in (manifests or ""):
                    break
            except Exception:
                pass
            await asyncio.sleep(1)
        else:
            raise TimeoutError("Plugin manifest not found")

        # Read before setting the flag: true means it was set when Obsidian
        # booted, so its own startup is already loading the plugin (manifests
        # are loaded above, which is when it starts).
        auto_loads = await cdp.evaluate(
            f'app.plugins.isEnabled() && app.plugins.enabledPlugins.has("{PLUGIN_ID}")'
        )
        if before_plugin:
            assert auto_loads is not True, "Obsidian loads the plugin itself: too late for the hook"
            await before_plugin()
        if auto_loads is True:
            logger.info("[%s] Obsidian loads the plugin itself (kept profile)", self.name)
        else:
            # Enable community plugins by setting the localStorage flag
            await cdp.evaluate(
                'localStorage.setItem("enable-plugin-" + app.appId, "true")'
            )
            logger.info("[%s] Community plugins enabled via localStorage", self.name)

            # Load the plugin (void return — don't try to serialize the result)
            await cdp.evaluate(
                f'app.plugins.loadPlugin("{PLUGIN_ID}").then(() => "ok")',
                await_promise=True,
            )

        # Wait for syncEngine.ready
        await cdp.wait_for_plugin_ready(timeout=30)

        # First launch fires SyncPreviewModal because the sync gate has no
        # accepted fingerprint yet. The modal is part of real onboarding
        # UX; tests don't drive it manually unless they explicitly target
        # the modal flow (those tests call cdp.reset_sync_gate() afterward).
        # Accept the gate now so the engine starts in production steady-state:
        # ready, unblocked, no modal.
        # An unlinked instance (no api_key) has no vault and no gate yet: its
        # user meets the first-sync modal after linking, which is the journey.
        if self.api_key:
            await cdp.accept_sync_gate()

    def _enable_plugin_via_cdp(self) -> None:
        """Sync wrapper — calls _enable_plugin_async via asyncio.run().

        Only works when no event loop is running (e.g. during initial setup).
        For restart inside async tests, use async_start() instead.
        """
        asyncio.run(self._enable_plugin_async())

    async def async_start(
        self,
        *,
        restart: bool = False,
        before_plugin: Callable[[], Awaitable[None]] | None = None,
    ) -> None:
        """Start Obsidian from an async context (e.g. inside a running test).

        Same as start() but awaits the CDP plugin enablement instead of
        using asyncio.run(), which fails inside an already-running event loop.

        Args:
            restart: If True, skip vault prep to preserve existing state
                     (e.g. persisted offline queue in data.json). The profile
                     is also kept if the last stop() used keep_config=True.
            before_plugin: Runs in the new window before the plugin loads. The
                     plugin leaves Obsidian's own enabled list for it, so the
                     harness loads it and not Obsidian's startup.
        """
        logger.info("[%s] Starting (async) on display %s", self.name, self.display)

        if not restart:
            self._prepare_vault()
        if not (restart and self._config_kept):
            self._prepare_config()
        self._config_kept = False
        if before_plugin:
            (self.vault_path / ".obsidian" / "community-plugins.json").write_text(
                "[]", encoding="utf-8"
            )
        self._start_xvfb()
        self._start_obsidian()
        self._wait_for_cdp()
        await self._enable_plugin_async(before_plugin)

        logger.info("[%s] Fully ready (async)", self.name)
