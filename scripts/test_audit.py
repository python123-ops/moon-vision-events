"""Exercise the native camera audit against the HTTP gateway and invalid inputs."""

from contextlib import ExitStack
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest

import acceptance
import verify
import verify_holdout


EXE = Path("_build/native/release/build/cmd/cmd.exe").resolve()


@unittest.skipUnless(sys.platform.startswith("linux") and EXE.is_file(), "build the Linux native gateway first")
class CameraAuditTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        root = TemporaryDirectory()
        cls.addClassCleanup(root.cleanup)
        cls.pilot = Path(root.name) / "pilot"
        cls.report = acceptance.prepare_audit(EXE, cls.pilot)

    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.labels = json.loads((self.pilot / "occupancy.json").read_bytes())
        self.truth = json.loads((self.pilot / "truth.json").read_bytes())
        self.candidate = json.loads((self.pilot / "v9.json").read_bytes())
        self.rows = [json.loads(line) for line in (self.pilot / "pilot.ndjson").read_bytes().splitlines()]

    def audit(self, expected, *, negative=False):
        verify.write_json(self.folder / "v9.json", self.candidate)
        verify.write_json(self.folder / "truth.json", self.truth)
        verify.write_json(self.folder / "occupancy.json", self.labels)
        recording = self.folder / "pilot.ndjson"
        recording.write_text("".join(json.dumps(row) + "\n" for row in self.rows), encoding="utf-8")
        run = subprocess.run([
            EXE, "audit", self.pilot / "v8.json", self.folder / "v9.json", recording,
            "--no-crossings" if negative else self.folder / "truth.json", self.folder / "occupancy.json",
        ], capture_output=True, text=True, timeout=10)
        self.assertEqual(run.returncode, expected, run.stderr or run.stdout[:300])
        if expected == 2:
            self.assertEqual(run.stdout, "")
            self.assertTrue(run.stderr)
            return
        report = json.loads(run.stdout)
        self.assertEqual(report["kind"], "camera.audit")
        self.assertEqual(report["negative_control"], negative)
        self.assertEqual(report["passed"], expected == 0)
        return report

    def test_binary_version_matches_module(self):
        version = re.search(r'^version = "([^"]+)"', Path("moon.mod").read_text(), re.MULTILINE)[1]
        self.assertEqual(subprocess.check_output([EXE, "--version"], text=True).strip(),
                         f"moon-vision-events {version}")

    def test_session_totals_match_replay_after_restart(self):
        for version, side in ((8, "baseline"), (9, "candidate")):
            with self.subTest(version=version), ExitStack() as stack:
                work = self.folder / side
                work.mkdir()
                shutil.copyfile(self.pilot / f"v{version}.json", work / "bundle.json")
                port = verify.free_port()
                base = verify.base_url(port)
                process = verify.gateway(stack, EXE, work, work, port)
                for row in self.rows:
                    self.assertEqual(verify.post(base, row)["status"], "accepted")
                verify.stop(process, crash=True)
                verify.gateway(stack, EXE, work, work, port)
                self.assertEqual(verify.post(base, self.rows[-1])["status"], "duplicate")
                session = verify.get(base, "/v1/session?camera=gate&session=pilot")
                self.assertEqual(int(session["retained_events"]), self.report[side]["score"]["tp"])
                regions = {row["region_id"]: row for row in session["regions"]}
                self.assertEqual(set(regions), {1, 2})
                for audited in self.report["occupancy"]["regions"]:
                    score = audited[side]
                    stored = regions[audited["region_id"]]
                    self.assertEqual(int(stored["observed_us"]), int(score["observed_us"]))
                    expected = (500_000 if audited["region_id"] == 1 else 0)
                    expected += int(score["false_positive_us"]) - int(score["false_negative_us"])
                    self.assertEqual(int(stored["occupied_us"]), expected)

    def test_single_failed_region_blocks_a_good_crossing_score(self):
        self.labels[1]["occupied"] = True
        report = self.audit(3)
        self.assertTrue(report["crossings_passed"])
        self.assertFalse(report["occupancy"]["passed"])
        left, right = report["occupancy"]["regions"]
        self.assertTrue(left["passed"])
        self.assertIn("missed_time_regression", right["failed_checks"])
        self.assertIn("error_fraction", right["failed_checks"])

    def test_negative_requires_explicit_flag_and_zero_predictions(self):
        self.truth = []
        self.audit(2)
        report = self.audit(3, negative=True)
        self.assertTrue(report["occupancy"]["passed"])
        self.assertFalse(report["crossings_passed"])
        self.assertEqual(report["candidate"]["score"]["fp"], 1)
        for row in self.rows:
            row["detections"] = []
        self.labels[0]["occupied"] = False
        self.audit(0, negative=True)
        del self.rows[2]
        report = self.audit(3, negative=True)
        self.assertTrue(report["crossings_passed"])
        for region in report["occupancy"]["regions"]:
            self.assertIn("coverage_fraction", region["failed_checks"])

    def test_holdout_exports_the_native_verdict_for_a_negative_control(self):
        args = SimpleNamespace(exe=EXE, audit_dir=self.folder / "audits")
        recording = self.folder / "empty.ndjson"
        empty = [row | {"detections": [], "session_id": "gate"} for row in self.rows]
        recording.write_text("".join(json.dumps(row) + "\n" for row in empty), encoding="utf-8")
        label = self.labels[0] | {"session_id": "gate", "occupied": False}
        for occupied in (False, True):
            verify.write_json(self.folder / "occupancy.json", [label | {"occupied": occupied}])
            result = verify_holdout.compare_audit(
                args, self.folder, "gate", recording, empty[0]["model_sha256"], None, len(empty),
                negative=True, save=True,
            )
            exported = json.loads((args.audit_dir / "gate.json").read_bytes())
            self.assertIs(result["passed"], not occupied)
            self.assertEqual(exported["passed"], result["passed"])
            self.assertEqual(result["v9"]["occupancy"], exported["occupancy"]["regions"][0]["candidate"])
            self.assertEqual("error_fraction" in result["failed_occupancy_checks"], occupied)

    def test_all_regions_require_continuous_labels(self):
        right = self.labels.pop()
        self.audit(2)
        self.labels.extend([right | {"end_us": 200_000}, right | {"start_us": 300_000}])
        self.audit(2)
        self.labels[-1]["start_us"] = 200_000
        self.audit(0)
        self.labels[-1]["end_us"] -= 1
        self.audit(2)

    def test_reject_mixed_session_or_bad_timeline(self):
        original = self.rows[-1]
        self.rows[-1] = original | {"session_id": "unrelated"}
        self.audit(2)
        self.rows[-1] = original | {"pts_us": self.rows[-2]["pts_us"]}
        self.audit(2)
        self.rows[-1] = original | {"pts_us": 500_001}
        self.audit(2)

    def test_reference_scope_and_geometry_must_match(self):
        truth, = self.truth
        for patch in ({"rule_id": 2}, {"session_id": "other"}, {"pts_us": 500_000}):
            with self.subTest(patch=patch):
                self.truth = [truth | patch]
                self.audit(2)
        self.truth = [truth]
        self.candidate["cameras"][0]["lines"][0]["start"][0] += 0.01
        self.audit(2)
