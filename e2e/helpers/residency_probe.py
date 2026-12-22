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

from helpers.backend_rpc import backend_rpc

SAMPLE_MS = 250
# The two calls still start a VM each, on a runner that may be saturated.
RPC_TIMEOUT_S = 90
# Longest stretch allowed without a sample: CI's idle drain (CRDT_IDLE_EXIT_MS).
# A tolerance for runner stalls, not proof that nothing came and went inside it:
# the LRU sweep (CRDT_LRU_SWEEP_MS, 3 s in CI) can evict rooms sooner.
MAX_GAP_MS = 5_000
# The sampler exits by itself after this, so a lost abort (killed job, rpc
# timeout) cannot leave it running on staging. Above test_77's own timeout.
MAX_LIFE_MS = 30 * 60_000

# ONE logical Elixir line each: `bin/engram rpc` takes the expression as a
# single argv (same constraint room_probe.py documents).
_KILL = (
    "if p = Process.whereis(:e2e_room_peak), "
    "do: (Process.unregister(:e2e_room_peak); Process.exit(p, :kill)); "
)
# `gap` is the longest time between two finished samples, measured by the sampler
# itself: a sample COUNT would also credit the ones taken while a slow stop rpc
# boots, after the window it is meant to vouch for.
_START = (
    _KILL + "now = fn -> System.monotonic_time(:millisecond) end; t0 = now.(); "
    "sample = fn {peak, last, gap} -> "
    "n = length(DynamicSupervisor.which_children(Engram.Notes.CrdtDocSupervisor)); "
    "t = now.(); {max(peak, n), t, max(gap, t - last)} end; "
    "loop = fn loop, acc -> "
    "receive do {:stop, from, ref} -> "
    "{peak, _, gap} = sample.(acc); send(from, {ref, peak, gap}) "
    f"after {SAMPLE_MS} -> "
    f"if now.() - t0 < {MAX_LIFE_MS}, do: loop.(loop, sample.(acc)) end end; "
    "pid = spawn(fn -> loop.(loop, sample.({0, t0, 0})) end); "
    "Process.register(pid, :e2e_room_peak); IO.puts(:started)"
)
_STOP = (
    "ref = make_ref(); send(:e2e_room_peak, {:stop, self(), ref}); "
    "receive do {^ref, peak, gap} -> IO.puts([to_string(peak), 32, to_string(gap)]) "
    "after 30_000 -> raise(to_string(:sampler_silent)) end"
)


class PeakRoomSampler:
    """Peak concurrent rooms between `start()` and `stop()`."""

    def start(self) -> PeakRoomSampler:
        out = backend_rpc(_START, timeout=RPC_TIMEOUT_S)
        assert out.splitlines()[-1:] == ["started"], f"room sampler: {out!r}"
        return self

    def abort(self) -> None:
        """Best effort, for a test that already failed."""
        with contextlib.suppress(Exception):
            backend_rpc(_KILL + "IO.puts(:killed)", timeout=RPC_TIMEOUT_S)

    def stop(self) -> int:
        """Final sample, then the peak. Raises if the sampler died or stalled."""
        out = backend_rpc(_STOP, timeout=RPC_TIMEOUT_S)
        peak, gap_ms = map(int, out.splitlines()[-1].split())
        assert gap_ms <= MAX_GAP_MS, (
            f"no room sample for {gap_ms} ms: the peak is not trustworthy"
        )
        return peak
