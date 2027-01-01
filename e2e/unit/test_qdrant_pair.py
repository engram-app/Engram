"""The two-server proof's own logic (e2e/load/qdrant_pair.py), without a Qdrant."""

import json
import math
import random
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from load import qdrant_pair as qp


@pytest.fixture
def server():
    """Start fake servers: `server(200, 503)` answers in that order, then repeats the last."""
    running = []

    def start(*statuses):
        seen = []

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def _answer(self):
                self.rfile.read(int(self.headers.get("content-length", 0)))
                seen.append(self.path)
                status = statuses[min(len(seen), len(statuses)) - 1]
                body = b'{"result":{}}'
                self.send_response(status)
                self.send_header("content-type", "application/json")
                self.send_header("content-length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            do_GET = do_PUT = do_POST = _answer

            def log_message(self, *_):
                pass

        http = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        http.daemon_threads = True
        threading.Thread(target=http.serve_forever, daemon=True).start()
        running.append(http)
        return qp.Node("qdrant-pair-1-up", http.server_port), seen

    yield start
    for http in running:
        http.shutdown()
        http.server_close()


@pytest.fixture
def down(server):
    """A server that refuses connections."""
    node = qp.Node("qdrant-pair-1-down", 0)
    import socket

    with socket.socket() as held:
        held.bind(("127.0.0.1", 0))  # bound, never listening: every connect is refused
        node.port = held.getsockname()[1]
        yield node


def test_search_moves_to_the_other_server_when_one_refuses(server, down):
    up, seen = server(200)
    client = qp.Client([down, up])
    assert [client.search("{}") for _ in range(4)] == [None] * 4
    assert len(seen) == 4


def test_search_fails_when_no_server_answers(down):
    assert "refused" in qp.Client([down]).search("{}")


def test_search_is_not_sent_again_after_an_answer(server):
    up, seen = server(503, 200)
    assert qp.Client([up]).search("{}").startswith("up: 503")
    assert len(seen) == 1


def test_write_retries_a_server_error_and_says_so(server):
    up, _ = server(500, 200)
    assert qp.Client([up]).write("PUT", "/x", "{}", pause=0) == (None, 2)


def test_searches_between_retries_do_not_take_the_running_servers_turn(
    server, down, monkeypatch
):
    up, _ = server(200)
    client = qp.Client([down, up])
    monkeypatch.setattr(qp.time, "sleep", lambda _: client.search("{}"))
    assert client.write("PUT", "/x", "{}") == (None, 2)


def test_a_starting_server_gets_no_traffic(server):
    up, _ = server(200)
    starting, seen = server(500)
    starting.starting = True
    client = qp.Client([starting, up])
    assert [client.search("{}") for _ in range(4)] == [None] * 4
    assert seen == []


def test_tally_counts_every_kind_of_failure():
    answers = ["500 {'time': 0.01}", "refused", "500 {'time': 2e-05}"]
    assert qp.tally(answers) == "2x 500 {}; 1x refused"
    assert qp.tally([]) == "none"


def test_write_gives_up_at_once_on_a_refusal(server):
    up, seen = server(400)
    failure, attempts = qp.Client([up]).write("PUT", "/x", "{}", pause=0)
    assert failure.startswith("400") and attempts == 1 and len(seen) == 1


def test_points_fit_the_collection_and_repeat():
    points = json.loads(qp.points_body(256, 20))["points"]
    assert [p["id"] for p in points] == [qp.point_id(n) for n in range(256, 276)]
    assert {len(p["vector"][qp.VECTOR]) for p in points} == {qp.DIMS}
    assert set(points[0]["payload"]) == set(qp.LAYOUT["indexes"])
    # One note, one owner: eight points share the payload.
    assert len({json.dumps(p["payload"]) for p in points[:8]}) == 1


def test_search_has_a_vector_and_a_loaded_user():
    body = json.loads(qp.search_body(random.Random(3)))
    assert len(body["query"]) == qp.DIMS
    users = {qp.hex_id("u", n) for n in range(qp.TENANTS)}
    assert body["filter"]["must"][0]["match"]["value"] in users
    assert qp.LAYOUT["search"]["query"] == []


def test_percentile_is_nearest_rank():
    values = [float(n) for n in range(1, 101)]
    assert (qp.percentile(values, 50), qp.percentile(values, 95)) == (50, 95)
    assert qp.percentile([7.0], 95) == 7
    assert math.isnan(qp.percentile([], 50))


@pytest.mark.parametrize(
    ("copies", "want"),
    [
        ([(0, 1, "Active"), (0, 2, "Active")], True),
        ([(0, 1, "Active"), (0, 2, "Dead")], False),
        ([(0, 1, "Active")], False),
    ],
)
def test_two_active(monkeypatch, copies, want):
    monkeypatch.setattr(qp, "replicas", lambda node, name: copies)
    assert qp.two_active([None, None]) is want


def test_a_report_without_checks_or_with_a_failed_one_fails():
    report = qp.Report()
    assert report.failed()
    report.check(True, "a")
    assert not report.failed()
    report.check(False, "b", "x|y")
    assert report.failed()
    assert "| b | **FAIL** | x\\|y |" in report.markdown()
