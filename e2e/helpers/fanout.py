"""Wait until the server has sent a note's live updates.

A new note's first live update (`note_yjs_update`) does not go out with the
create: `Engram.Notes.FanoutPacer` queues it and sends it up to a drain tick
later. A device that connects in between gets the note live, not from catch-up.
"""

from __future__ import annotations

import asyncio
import time

from helpers.backend_rpc import backend_rpc
from helpers.quiescence import await_quiescent


async def wait_fanout_sent(cdp_writer, api, note_id: str, *, deadline_s: float = 60.0) -> None:
    """Return once every live update for `note_id` from `cdp_writer` is out.

    The server puts the update in the pacer before it answers the create. So the
    writer must owe nothing first: only then does "not queued" mean "sent" and
    not "not queued yet".
    """
    await await_quiescent(
        cdp_writer, api, deadline_s=deadline_s, kick=False, caught_up=False
    )
    end = time.monotonic() + deadline_s
    while True:
        # The pacer drops the note's row only after the broadcast itself.
        out = backend_rpc(f'IO.puts("queued=#{{:ets.member(:fanout_queued, "{note_id}")}}")')
        state = out.strip().splitlines()[-1] if out.strip() else ""
        if state == "queued=false":
            return
        assert state == "queued=true", f"could not read the pacer's queue: {out!r}"
        assert time.monotonic() < end, f"live update for {note_id} not sent in {deadline_s}s"
        await asyncio.sleep(0.2)
