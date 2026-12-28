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

    def test_raw_contact_and_departure_survive_gateway_restart(self):
        bundle = verify.read_bundle(14)
        positions = [45] * 14 + [49.75] + [50.25] * 6 + [51.2, 52, 52.4, 52.8, 53.2, 53.6, 54, 55, 56]
        self.rows = [verify.frame(bundle, "external", "slow", n, x, interval=100_000)
                     for n, x in enumerate(positions, 1)]
        verify.write_json(self.config, bundle)
        expected, = self.replay(self.rows)
        self.assertEqual(expected["raw_contact_us"], "1450000")
        self.assertLessEqual(abs(int(expected["pts_us"]) - 1_731_250), 2)
        self.assertEqual(expected["confirmed_pts_us"], "2800000")
        self.assertEqual(self.restart_after(expected["evidence_to_seq"]), [expected])

    def test_width_filter_is_local_to_the_camera_and_preserves_observed_time(self):
        bundle = verify.read_bundle(13)
        verify.write_json(self.config, bundle)
        verify.gateway(self.stack, EXE, self.root, self.root, self.port)
        # The 10-pixel box fails at y=55 (minimum 11), but passes at y=45 (minimum 9).
        for camera, width, bottom, count in (("queue", 10, 55, 0), ("queue", 12, 55, 1),
                                            ("queue", 10, 45, 1), ("external", 10, 55, 1)):
            session = f"width-{width}-{bottom}"
            rows = []
            for n, x in enumerate(verify.ROUTE, 1):
                row = verify.frame(bundle, camera, session, n, x)
                row["detections"][0]["xyxy"] = [x - width // 2, bottom - 30, x + width // 2, bottom]
                self.assertEqual(verify.post(self.base, row)["status"], "accepted")
                rows.append(row)
            query = f"camera={camera}&session={session}"
            expected = self.replay(rows)
            self.assertEqual(len(expected), count)
            self.assertEqual(verify.session_page(self.base, "events", query), expected)
            window, = verify.get(self.base, f"/v1/occupancy?{query}")["windows"]
            self.assertEqual(int(window["observed_us"]), 1_200_000)
            self.assertEqual(int(window["peak"]), count)
            self.assertEqual(int(window["occupied_us"]) > 0, bool(count))

    def test_restart_during_pending_crossing_discards_approach(self):
        gap = {"kind": "gap", "schema_version": 1, "camera_id": "external", "session_id": "slow",
               "reason": "gateway_restart"}
        self.assertEqual(self.replay([*self.rows[:20], gap, *self.rows[20:]]), [])
        self.assertEqual(self.restart_after(20), [])
