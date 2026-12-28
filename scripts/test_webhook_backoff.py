"""Verify receiver throttling against a live HTTP server and persisted gateway state."""

from collections import Counter
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from threading import Thread
import time
import unittest

import verify


EXE = Path("_build/native/release/build/cmd/cmd.exe").resolve()


@unittest.skipUnless(sys.platform.startswith("linux") and EXE.is_file(), "build the Linux native gateway first")
class WebhookBackoffTest(unittest.TestCase):
    def test_retry_after_survives_restart_and_only_blocks_the_same_destination(self):
        requests = []
        delays = iter(((429, "4"), (503, "1")))

        class Receiver(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_POST(self):
                payload = self.rfile.read(int(self.headers["Content-Length"]))
                status, delay = next(delays, (204, None)) if self.path == "/slow" else (204, None)
                requests.append((self.path, status, time.monotonic(), self.headers.get("Idempotency-Key"), payload))
                self.send_response(status)
                if delay:
                    self.send_header("retry-after", delay)
                self.send_header("Content-Length", "0")
                self.end_headers()

        with ExitStack() as stack:
            root = Path(stack.enter_context(TemporaryDirectory()))
            server = stack.enter_context(HTTPServer(("127.0.0.1", 0), Receiver))
            thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
            thread.start()
            stack.callback(thread.join)
            stack.callback(server.shutdown)
            receiver = verify.base_url(server.server_port)
            port = verify.free_port()
            base = verify.base_url(port)
            bundle = verify.read_bundle(14)
            verify.write_json(root / "bundle.json", bundle)

            def submit(session):
                for seq, x in enumerate(verify.ROUTE, 1):
                    row = verify.frame(bundle, "external", session, seq, x)
                    self.assertEqual(verify.post(base, row)["status"], "accepted")

            gateway = verify.gateway(stack, EXE, root, root, port, receiver + "/slow")
            submit("first")
            verify.wait_for(lambda: int(verify.get(base, "/healthz")["outbox_throttled"]) == 1)
            submit("second")
            self.assertEqual(int(verify.get(base, "/healthz")["outbox_throttled"]), 2)
            verify.stop(gateway, crash=True)

            # Existing rows keep their destination even if the webhook changes on restart.
            verify.gateway(stack, EXE, root, root, port, receiver + "/other")
            submit("third")
            verify.wait_for(lambda: int(verify.get(base, "/healthz")["outbox_pending"]) == 2)
            metrics = verify.request(base, "/metrics")
            self.assertIn(b"vision_outbox_throttled 2\n", metrics)
            self.assertNotIn(receiver.encode(), metrics)
            self.assertEqual([r[0] for r in requests], ["/slow", "/other"])

            verify.wait_for(lambda: int(verify.get(base, "/healthz")["outbox_pending"]) == 0, seconds=15)
            self.assertEqual(int(verify.get(base, "/healthz")["outbox_throttled"]), 0)
            metrics = verify.request(base, "/metrics")
            self.assertIn(b"vision_outbox_deliveries_total 3\n", metrics)
            self.assertIn(b"vision_outbox_failures_total 2\n", metrics)
            slow = [r for r in requests if r[0] == "/slow"]
            self.assertEqual([r[1] for r in slow], [429, 503, 204, 204])
            self.assertGreaterEqual(slow[1][2] - slow[0][2], 3.99)
            self.assertGreaterEqual(slow[2][2] - slow[1][2], 0.99)

            events = verify.get(base, "/v1/events")["events"]
            expected = {event["event_id"]: event for event in events}
            receipts = Counter()
            for _, status, _, key, body in requests:
                self.assertEqual(json.loads(body), expected[key])
                if status == 204:
                    receipts[key] += 1
            self.assertEqual(receipts, Counter(expected.keys()))
            self.assertEqual(len(receipts), 3)
