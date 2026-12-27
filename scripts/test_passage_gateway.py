"""Check slow line crossings against native replay before and after a gateway restart."""

from contextlib import ExitStack
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

import verify


EXE = Path("_build/native/release/build/cmd/cmd.exe").resolve()


@unittest.skipUnless(sys.platform.startswith("linux") and EXE.is_file(), "build the Linux native gateway first")
class PassageGatewayTest(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.root = Path(self.stack.enter_context(TemporaryDirectory()))
        self.config = self.root / "bundle.json"
        self.port = verify.free_port()
        self.base = verify.base_url(self.port)
        bundle = verify.read_bundle(12)
        positions = [45] * 14 + [46, 47, 48, 49, 51, 52, 53, 54, 55, 56, 57]
        self.rows = [verify.frame(bundle, "external", "slow", n, x, interval=80_000)
                     for n, x in enumerate(positions, 1)]
        verify.write_json(self.config, bundle)

    def replay(self, rows):
        data = "".join(json.dumps(row) + "\n" for row in rows)
        output = subprocess.check_output([EXE, "replay", self.config, "-"], input=data.encode())
        return [e for line in output.splitlines() if (e := json.loads(line))["kind"] == "line.crossed"]

    def restart_after(self, seq):
        proc = verify.gateway(self.stack, EXE, self.root, self.root, self.port)
        for row in self.rows[:seq]:
            self.assertEqual(verify.post(self.base, row)["status"], "accepted")
        verify.stop(proc, crash=True)
        verify.gateway(self.stack, EXE, self.root, self.root, self.port)
        self.assertEqual(verify.post(self.base, self.rows[seq - 1])["status"], "duplicate")
        for row in self.rows[seq:]:
            self.assertEqual(verify.post(self.base, row)["status"], "accepted")
        return verify.get(self.base, "/v1/events")["events"]

    def test_slow_crossing_survives_restart_and_retry(self):
        verify.write_json(self.config, verify.read_bundle(11))
        self.assertEqual(self.replay(self.rows), [])
        verify.write_json(self.config, verify.read_bundle(12))
        expected, = self.replay(self.rows)
        self.assertEqual(expected["direction"], "left_to_right")
        self.assertEqual(int(expected["pts_us"]), 1_400_000)
        self.assertEqual(expected["evidence_from_seq"], 18)
        self.assertEqual(expected["evidence_to_seq"], 24)
        self.assertEqual(int(expected["confirmed_pts_us"]), 1_840_000)
        self.assertEqual(self.restart_after(expected["evidence_to_seq"]), [expected])

    def test_restart_during_pending_crossing_discards_approach(self):
        gap = {"kind": "gap", "schema_version": 1, "camera_id": "external", "session_id": "slow",
               "reason": "gateway_restart"}
        self.assertEqual(self.replay([*self.rows[:20], gap, *self.rows[20:]]), [])
        self.assertEqual(self.restart_after(20), [])
