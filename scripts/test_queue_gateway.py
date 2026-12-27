"""Compare queue windows with replay across process restarts and a rollback."""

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
class QueueGatewayTest(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.root = Path(self.stack.enter_context(TemporaryDirectory()))
        self.config = self.root / "bundle.json"
        self.port = verify.free_port()
        self.base = verify.base_url(self.port)
        self.bundle = verify.read_bundle(11)
        cameras = {c["id"]: c for c in self.bundle["cameras"]}
        # Observe the same polygon under independent motion and queue rules.
        cameras["external"]["regions"].append(cameras["queue"]["regions"][0] | {"id": 2})

    def start(self, bundle):
        verify.write_json(self.config, bundle)
        self.process = verify.gateway(self.stack, EXE, self.root, self.root, self.port)
        return verify.get(self.base, "/healthz")["bundle_id"]

    def replay(self, rows):
        source = "".join(json.dumps(row) + "\n" for row in rows)
        result = subprocess.check_output([EXE, "replay", self.config, "-"], input=source.encode())
        return [json.loads(line) for line in result.splitlines()]

    def test_held_occupancy_ends_at_restart_and_history_survives_rollback(self):
        bundle_id = self.start(self.bundle)
        query = "?camera=external&session=wait"
        frames = [verify.frame(self.bundle, "external", "wait", n, 40, interval=100_000) for n in range(1, 11)]
        for row in frames[6:]:
            row["detections"] = []
        gap = {"kind": "gap", "schema_version": 1, "camera_id": "external",
               "session_id": "wait", "reason": "gateway_restart"}
        # Restart with 140 ms of hold remaining. Sequence 7 has already been committed.
        replay = self.replay([*frames[:7], gap, *frames[7:]])
        for row in frames[:7]:
            self.assertEqual(verify.post(self.base, row)["status"], "accepted")
        verify.stop(self.process, crash=True)
        self.assertEqual(self.start(self.bundle), bundle_id)
        self.assertEqual(verify.post(self.base, frames[6])["status"], "duplicate")
        for row in frames[7:]:
            self.assertEqual(verify.post(self.base, row)["status"], "accepted")
        windows = verify.get(self.base, "/v1/occupancy" + query)["windows"]
        stored = {(int(w["segment_first_seq"]), int(w["region_id"])): w for w in windows}
        self.assertEqual(len(windows), 4)
        self.assertEqual(set(stored), {(1, 1), (1, 2), (8, 1), (8, 2)})
        for (segment, region), window in stored.items():
            slices = [r["data"] for r in replay if r["kind"] == "occupancy"
                      and (r["data"]["segment_first_seq"], r["data"]["region_id"]) == (segment, region)]
            self.assertEqual(window["bundle_id"], bundle_id)
            self.assertEqual(int(window["observed_us"]), 600_000 if segment == 1 else 200_000)
            for key in ("observed_us", "occupied_us", "vehicle_us"):
                self.assertEqual(int(window[key]), sum(int(s[key]) for s in slices))
            self.assertEqual(int(window["peak"]), max(s["peak"] for s in slices))
            self.assertEqual(int(window["occupied_us"]) > 0, (segment, region) == (1, 2))
        verify.stop(self.process)
        previous_id = self.start(verify.read_bundle(10))
        self.assertNotEqual(bundle_id, previous_id)
        self.assertEqual(verify.get(self.base, "/v1/occupancy" + query)["windows"], windows)
        for seq in (11, 12):
            row = frames[-1] | {"seq": seq, "pts_us": (seq - 1) * 100_000}
            self.assertEqual(verify.post(self.base, row)["status"], "accepted")
        summary = verify.get(self.base, "/v1/session" + query)
        regions = {(r["bundle_id"], r["region_id"]): r for r in summary["regions"]}
        self.assertEqual(set(regions), {(bundle_id, 1), (bundle_id, 2), (previous_id, 1)})
        self.assertEqual(int(regions[previous_id, 1]["occupied_us"]), 0)
        self.assertEqual(int(regions[bundle_id, 2]["observed_segments"]), 2)

    def test_queue_mask_does_not_remove_crossings_or_change_motion_intervals(self):
        rows = [verify.frame(self.bundle, "external", "move", n, x) for n, x in enumerate(verify.ROUTE, 1)]
        verify.write_json(self.config, verify.read_bundle(10))
        before = self.replay(rows)
        self.start(self.bundle)
        after = self.replay(rows)
        for row in rows:
            self.assertEqual(verify.post(self.base, row)["status"], "accepted")
        expected, = [r for r in before if r["kind"] == "line.crossed"]
        actual, = [r for r in after if r["kind"] == "line.crossed"]
        self.assertEqual(verify.get(self.base, "/v1/events")["events"], [actual])
        self.assertEqual(actual, expected | {"bundle_id": actual["bundle_id"], "event_id": actual["event_id"]})

        def motion(replay):
            return [r["data"] | {"bundle_id": None} for r in replay
                    if r["kind"] == "occupancy" and r["data"]["region_id"] == 1]

        self.assertEqual(motion(after), motion(before))
