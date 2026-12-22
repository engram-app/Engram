"""Sample CRDT room RESIDENCY — how many rooms are alive at one instant.

The companion to `room_probe`, which counts rooms ALLOCATED. Those two answer
different questions, and since the idle drain shipped they can differ by orders
of magnitude:

  * ALLOCATION is the #1409 acceptance claim ("an import must not open a room
    per note"). It is cumulative and cannot be missed by sampling.
  * RESIDENCY is what actually costs memory. `CrdtCheckpointTimer`'s idle drain
    defaults ON (300s) in every environment as of 2026-08-18, and `ci/compose.yml`
    shortens it further, so an allocated room is released long before a test ends.

`room_probe`'s docstring rightly warns that a SINGLE residency sample taken
after the fact proves nothing — a room-per-note burst comes and goes between two
samples. So the peak is sampled CONTINUOUSLY across the window, by a process
inside the backend. Sampling from here started an Erlang VM per sample, which
took over 20 s on a loaded runner and failed a release gate (#3171).

Counts children of `Engram.Notes.CrdtDocSupervisor` (the same enumeration
`DataCase.stop_crdt_rooms/0` uses). Node-local: rooms are `:global`, so on a
multi-node cluster this undercounts. CI is single-node, which is the only place
this runs.
"""

from __future__ import annotations

import contextlib
import time

from helpers.backend_rpc import backend_rpc

SAMPLE_MS = 250
# The two calls still start a VM each, on a runner that may be saturated.
RPC_TIMEOUT_S = 90

# ONE logical Elixir line each: `bin/engram rpc` takes the expression as a
# single argv (same constraint room_probe.py documents).
_KILL = (
    "if p = Process.whereis(:e2e_room_peak), "
    "do: (Process.unregister(:e2e_room_peak); Process.exit(p, :kill)); "
)
_START = (
    _KILL + "count = fn -> length(DynamicSupervisor.which_children("
    "Engram.Notes.CrdtDocSupervisor)) end; "
    "loop = fn loop, peak, n -> "
    "receive do {:stop, from, ref} -> send(from, {ref, max(peak, count.()), n + 1}) "
    f"after {SAMPLE_MS} -> loop.(loop, max(peak, count.()), n + 1) end end; "
    "pid = spawn(fn -> loop.(loop, count.(), 1) end); "
    "Process.register(pid, :e2e_room_peak); IO.puts(:started)"
)
_STOP = (
    "ref = make_ref(); send(:e2e_room_peak, {:stop, self(), ref}); "
    "receive do {^ref, peak, n} -> IO.puts([to_string(peak), 32, to_string(n)]) "
    "after 30_000 -> raise(to_string(:sampler_silent)) end"
)


class PeakRoomSampler:
    """Peak concurrent rooms between `start()` and `stop()`."""

    def start(self) -> PeakRoomSampler:
        out = backend_rpc(_START, timeout=RPC_TIMEOUT_S)
        assert out.splitlines()[-1:] == ["started"], f"room sampler: {out!r}"
        self._started = time.monotonic()
        return self

    def abort(self) -> None:
        """Best effort, for a test that already failed."""
        with contextlib.suppress(Exception):
            backend_rpc(_KILL + "IO.puts(:killed)", timeout=RPC_TIMEOUT_S)

    def stop(self) -> int:
        """Final sample, then the peak. Raises if the sampler died or stalled."""
        elapsed = time.monotonic() - self._started
        out = backend_rpc(_STOP, timeout=RPC_TIMEOUT_S)
        peak, samples = map(int, out.splitlines()[-1].split())
        # A peak from a handful of samples proves nothing. One every 2 s is an
        # eighth of the intended rate, so load alone does not fail this.
        assert samples >= elapsed / 2, (
            f"only {samples} room samples in {elapsed:.0f}s: the peak is not trustworthy"
        )
        return peak
