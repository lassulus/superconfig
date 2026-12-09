"""Tests of ci-trigger.py against a fake knot and api.tangled.org over HTTP.
Usage: python3 ci-trigger-test.py PATH-TO-ci-trigger.py"""

import importlib.util
import json
import sys
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

spec = importlib.util.spec_from_file_location("ci_trigger", sys.argv.pop(1))
ci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ci)


class Fake:
    """The knot's repo (rev, rounds) and api.tangled.org's latest round per PR."""

    def __init__(self):
        self.rev = 0
        self.rounds = []  # (uri, pr, sha, createdAt)
        self.appview = {}  # PR -> head commit
        self.lists = 0

    def add(self, pr, sha, created="2026-12-09T12:00:00Z", indexed=True):
        self.rounds.append((f"at://{ci.REPO}/org.tangled.review.patch/r{len(self.rounds)}", pr, sha, created))
        self.rev += 1
        if indexed:
            self.appview[pr] = sha

    def handle(self, path, q):
        if path == "/xrpc/com.atproto.sync.getLatestCommit":
            return {"cid": "x", "rev": str(self.rev)}
        if path == "/xrpc/com.atproto.repo.listRecords":
            assert q["collection"] == "org.tangled.review.patch"
            self.lists += 1
            # pages by index, as cursor
            start = int(q.get("cursor", 0))
            limit = int(q["limit"])
            page = self.rounds[start:start + limit]
            records = [
                {"uri": u, "value": {"ticket": pr, "head": {"oid": sha}, "createdAt": c}}
                for u, pr, sha, c in page
            ]
            return {"records": records, "cursor": str(start + len(page))}
        if path == "/xrpc/org.tangled.temp.review.listPatches":
            pr = q["ticket"].rsplit("/", 1)[1]
            sha = self.appview.get(pr)
            return {"items": [{"value": {"head": {"oid": sha}}}] if sha else []}
        raise KeyError(path)


def serve(fake):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            u = urllib.parse.urlsplit(self.path)
            body = json.dumps(fake.handle(u.path, dict(urllib.parse.parse_qsl(u.query)))).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


class TriggerTest(unittest.TestCase):
    def setUp(self):
        self.fake = Fake()
        self.server = serve(self.fake)
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"
        self.dispatches = 0
        self.fail_dispatch = False

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def dispatch(self):
        if self.fail_dispatch:
            raise OSError("401")
        self.dispatches += 1

    def trigger(self, **kw):
        return ci.Trigger(self.base, self.base, self.dispatch, wait=180, give_up=600, **kw)

    def test_rounds_at_start_are_seen(self):
        for i in range(250):  # three pages
            self.fake.add("1", f"{i:040x}")
        t = self.trigger()
        self.assertFalse(t.step(0))
        self.assertEqual(len(t.seen), 250)
        self.assertEqual(self.dispatches, 0)

    def test_new_round_dispatches_once(self):
        self.fake.add("1", "a" * 40)
        t = self.trigger()
        t.step(0)
        self.fake.add("2", "b" * 40)
        self.assertTrue(t.step(10))
        self.assertEqual(self.dispatches, 1)
        # nothing changed: no listing, no dispatch
        lists = self.fake.lists
        self.assertFalse(t.step(20))
        self.assertEqual(self.fake.lists, lists)
        self.assertEqual(self.dispatches, 1)

    def test_rounds_of_one_poll_share_a_dispatch(self):
        t = self.trigger()
        t.step(0)
        self.fake.add("1", "a" * 40)
        self.fake.add("2", "b" * 40)
        t.step(10)
        self.assertEqual(self.dispatches, 1)

    def test_waits_for_the_appview(self):
        t = self.trigger()
        t.step(0)
        self.fake.add("3", "c" * 40, indexed=False)
        self.assertFalse(t.step(10))
        self.fake.appview["3"] = "c" * 40
        self.assertTrue(t.step(20))
        self.assertEqual(self.dispatches, 1)

    def test_dispatches_anyway_when_the_appview_lags(self):
        t = self.trigger()
        t.step(0)
        self.fake.add("3", "c" * 40, indexed=False)
        self.assertFalse(t.step(10))
        self.assertFalse(t.step(100))
        self.assertTrue(t.step(190))
        self.assertEqual(self.dispatches, 1)

    def test_only_the_newest_round_of_a_pr_waits(self):
        t = self.trigger()
        t.step(0)
        # the appview shows the newer round already, the older one would
        # otherwise wait for it until the timeout
        self.fake.add("9", "3" * 40, created="2026-12-09T13:00:00Z")
        self.fake.add("9", "4" * 40, created="2026-12-09T13:05:00Z")
        self.assertTrue(t.step(10))
        self.assertEqual(t.pending, {})

    def test_failed_dispatch_is_retried_then_given_up(self):
        t = self.trigger()
        t.step(0)
        self.fake.add("4", "d" * 40)
        self.fail_dispatch = True
        with self.assertRaises(OSError):
            t.step(10)
        self.fail_dispatch = False
        self.assertTrue(t.step(20))
        self.assertEqual(self.dispatches, 1)
        self.fake.add("5", "e" * 40)
        self.fail_dispatch = True
        with self.assertRaises(OSError):
            t.step(30)
        self.assertFalse(t.step(30 + 600))
        self.assertEqual(t.pending, {})

    def test_since_counts_recent_rounds_as_new(self):
        self.fake.add("6", "f" * 40, created="2026-12-09T10:00:00Z")
        self.fake.add("7", "1" * 40, created="2026-12-09T13:52:00Z")
        t = self.trigger(since="2026-12-09T13:00:00Z")
        self.assertTrue(t.step(0))
        self.assertEqual(self.dispatches, 1)

    def test_records_without_a_commit_are_skipped(self):
        t = self.trigger()
        t.step(0)
        self.fake.add("8", "")
        self.fake.add("not-a-number", "2" * 40)
        self.assertFalse(t.step(10))
        self.assertEqual(t.pending, {})


if __name__ == "__main__":
    unittest.main()
