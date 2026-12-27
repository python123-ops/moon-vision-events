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
import verify_night


EXE = Path("_build/native/release/build/cmd/cmd.exe").resolve()


@unittest.skipUnless(sys.platform.startswith("linux") and EXE.is_file(), "build the Linux native gateway first")
class ReferenceReviewTest(unittest.TestCase):
    @staticmethod
    def derive(bottoms):
        with TemporaryDirectory() as scratch:
            frames = [{"frame_no": i, "targets": [] if y is None else
                       [{"track_id": 7, "xyxy": [100, y - 54, 120, y]}]}
                      for i, y in enumerate(bottoms, 1)]
            return verify_night.annotate(EXE, Path(scratch), "gate", frames)

    def test_repeated_near_line_contacts_keep_the_original_references(self):
        report = self.derive([339.2, 343.98, 334.8, 342.2])
        self.assertEqual([r["direction"] for r in report["crossings"]],
                         ["right_to_left", "left_to_right", "right_to_left"])
        found = report["near_line_reversals"]
        self.assertEqual([r["track_id"] for r in found], [7, 7])
        self.assertEqual([r["max_distance_px"] for r in found], [3.78, 5.4])
        self.assertEqual([r["occupied"] for r in report["occupancy"]], [False, True, False])

    def test_clear_turns_and_missing_evidence_are_not_flagged(self):
        for bottoms in ([339, 375, 339], [339, 342, None, 342, 339]):
            report = self.derive(bottoms)
            self.assertEqual(len(report["crossings"]), 2)
            self.assertEqual(report["near_line_reversals"], [])

    def test_invalid_target_is_rejected_by_the_native_cli(self):
        with self.assertRaisesRegex(ValueError, "invalid target"):
            self.derive([339, 541])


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

    def test_camera_summary_rejects_a_duplicate_and_keeps_failed_scenes(self):
        args = [EXE, "summarize", "verification/negative-v10.json"]
        self.assertEqual(json.loads(subprocess.check_output(args))["passed_count"], 1)
        result = subprocess.run([*args, "verification/cloudy-v10.json"], capture_output=True)
        self.assertEqual(result.returncode, 3, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual((summary["total"], summary["passed_count"], summary["candidate"]["tp"]), (2, 1, 20))
        self.assertEqual(summary["negative_controls"], 1)
        result = subprocess.run([*args, args[-1]], capture_output=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"overlapping audits", result.stderr)
        self.assertFalse(result.stdout)

    def test_calibration_checks_the_frozen_choice_on_a_different_session(self):
        config = self.candidate | {"schema_version": 10}
        verify.write_json(self.folder / "base.json", config)

        def recording(session, x, occupied):
            return acceptance.calibration_recording(self.folder, config, self.labels, session, x, occupied)

        train = recording("train", 30, True)
        args = [EXE, "calibrate", self.folder / "base.json", *train]
        report = json.loads(subprocess.check_output([*args, *recording("day", 31, True)]))
        self.assertEqual(report["decision"], "candidate")
        self.assertEqual(report["selected_regions"], [1])
        regions = report["candidate"]["cameras"][0]["regions"]
        self.assertIsNone(regions[0].get("motion"))
        self.assertEqual(regions[1], config["cameras"][0]["regions"][1])
        failure = subprocess.run([*args, *recording("rain", 32, False)], capture_output=True)
        self.assertEqual(failure.returncode, 3, failure.stderr)
        rejected = json.loads(failure.stdout)
        self.assertEqual(rejected["selected_regions"], [1])
        self.assertFalse(rejected["validation"]["passed"])
        self.assertIsNone(rejected["candidate"])
        for repeated in (train, recording("renamed", 30, True)):
            invalid = subprocess.run([*args, *repeated], capture_output=True)
            self.assertEqual(invalid.returncode, 2)
            self.assertEqual(invalid.stdout, b"")

    def test_queue_check_keeps_the_same_settings_on_both_sessions(self):
        cmd = [EXE, "check-queue", self.pilot / "v10.json", "examples/queue-v11.json"]
        def inputs(name):
            return [self.pilot / f"{name}.ndjson", self.pilot / f"{name}.json"]

        ok = json.loads(subprocess.check_output([*cmd, *inputs("train"), *inputs("day")]))
        self.assertEqual(ok["kind"], "camera.queue_check")
        self.assertEqual(ok["decision"], "candidate")
        self.assertEqual(ok["selected_regions"], [1])
        self.assertEqual(ok["candidate"]["cameras"][0]["regions"][0]["queue"]["hold_ms"], 240)
        for first, second in (("train", "rain"), ("rain", "day")):
            run = subprocess.run([*cmd, *inputs(first), *inputs(second)], capture_output=True)
            self.assertEqual(run.returncode, 3, run.stderr)
            result = json.loads(run.stdout)
            self.assertIsNone(result["candidate"])
            self.assertEqual(result["decision"], "review")
            self.assertEqual(result["tested_bundle_id"], ok["tested_bundle_id"])
            rejected = result["validation" if second == "rain" else "training"]
            self.assertIn("empty_time_regression", rejected["regions"][0]["failed_checks"])
        same = subprocess.run([*cmd, *inputs("train"), *inputs("train")], capture_output=True)
        self.assertEqual(same.returncode, 2)
        self.assertFalse(same.stdout)

    def test_queue_comparison_cannot_change_the_slow_departure_algorithm(self):
        original = json.loads((self.pilot / "v10.json").read_bytes())
        queued = json.loads(Path("examples/queue-v11.json").read_bytes())
        before, after = self.folder / "before.json", self.folder / "after.json"
        for start, end, expected in ((12, 12, 0), (11, 12, 2), (10, 12, 2), (12, 11, 2)):
            verify.write_json(before, original | {"schema_version": start})
            verify.write_json(after, queued | {"schema_version": end})
            run = subprocess.run([EXE, "check-queue", before, after,
                                  self.pilot / "train.ndjson", self.pilot / "train.json",
                                  self.pilot / "day.ndjson", self.pilot / "day.json"], capture_output=True)
            self.assertEqual(run.returncode, expected, (start, end, run.stderr))
            if expected:
                self.assertIn(b"matching schemas", run.stderr)
                self.assertFalse(run.stdout)
            else:
                self.assertEqual(json.loads(run.stdout)["candidate"]["schema_version"], 12)

    def test_queue_proposal_cannot_change_crossings_or_unrelated_settings(self):
        altered = self.folder / "candidate.json"
        args = [EXE, "check-queue", self.pilot / "v10.json", altered,
                self.pilot / "train.ndjson", self.pilot / "train.json",
                self.pilot / "day.ndjson", self.pilot / "day.json"]
        for change in ("line", "motion", "threshold", "camera"):
            bundle = json.loads(Path("examples/queue-v11.json").read_bytes())
            gate = bundle["cameras"][0]
            if change == "line":
                gate["lines"][0]["start"][0] = 0.12
            elif change == "motion":
                gate["regions"][1]["motion"]["hold_ms"] = 100
            elif change == "threshold":
                bundle["minimum_score"] = 0.4
            else:
                bundle["cameras"].append(gate | {"id": "unlabelled"})
            verify.write_json(altered, bundle)
            run = subprocess.run(args, capture_output=True)
            self.assertEqual(run.returncode, 2, change)
            self.assertIn(b"only queue settings", run.stderr)
            self.assertFalse(run.stdout)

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
        args = SimpleNamespace(exe=EXE, candidate_schema=9, audit_dir=self.folder / "audits")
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

    def test_dense_passage_agrees_with_gateway_replay_and_duplicate_receipts(self):
        cfg = self.candidate | {"schema_version": 10}
        cfg["cameras"][0]["lines"][0] = {"id": 1, "start": [0.5, 0.2], "end": [0.5, 0.8]}
        rows = [verify.frame(cfg, "gate", "pilot", i, x, interval=80_000)
                for i, x in enumerate((25, 34, 42, 51, 55), 1)]
        rows[-1]["detections"].append({"xyxy": [45, 25, 75, 55], "score": 0.15, "class_id": 1})
        recording = self.folder / "crowded.ndjson"
        recording.write_text("".join(json.dumps(r) + "\n" for r in rows), encoding="utf-8")
        truth = self.truth[0] | {"pts_us": 231111, "direction": "left_to_right"}
        verify.write_json(self.folder / "truth.json", [truth])
        verify.write_json(self.folder / "occupancy.json", [row | {"end_us": 320000} for row in self.labels])
        verify.write_json(self.folder / "bundle.json", cfg)
        verify.write_json(self.folder / "base.json", cfg | {"schema_version": 9})
        run = subprocess.run([EXE, "audit", self.folder / "base.json", self.folder / "bundle.json", recording,
                              self.folder / "truth.json", self.folder / "occupancy.json"],
                             capture_output=True, timeout=10)
        self.assertIn(run.returncode, (0, 3), run.stderr)
        report = json.loads(run.stdout)
        self.assertTrue(report["crossings_passed"])
        recovered, = report["reference_changes"]["recovered"]
        self.assertEqual(report["baseline"]["score"]["fn_count"], 1)
        for region in report["occupancy"]["regions"]:
            self.assertEqual(region["baseline"], region["candidate"])
        with ExitStack() as stack:
            port = verify.free_port()
            base = verify.base_url(port)
            process = verify.gateway(stack, EXE, self.folder, self.folder, port)
            for row in rows:
                self.assertEqual(verify.post(base, row)["status"], "accepted")
            verify.stop(process, crash=True)
            verify.gateway(stack, EXE, self.folder, self.folder, port)
            self.assertEqual(verify.post(base, rows[-1])["status"], "duplicate")
            event, = verify.session_page(base, "events", "camera=gate&session=pilot")
            for field in ("event_id", "track_id", "evidence_from_seq", "evidence_to_seq"):
                self.assertEqual(event[field], recovered["evidence"][field])
            self.assertEqual(event["pts_us"], recovered["observed"]["pts_us"])

    def test_presence_control_keeps_the_motion_verdict_and_uses_the_same_frames(self):
        args = SimpleNamespace(exe=EXE, candidate_schema=10, audit_dir=self.folder / "reports")
        motion = {"min_displacement": 0.03, "hold_ms": 2000}
        # A parked car remains inside the region for two seconds.
        rows = [verify.frame(self.candidate, "gate", "gate", i, 45, interval=100_000) for i in range(1, 22)]
        for row in rows:
            row["detections"][0]["xyxy"] = [30, 45, 60, 75]
        recording = self.folder / "parked.ndjson"
        recording.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
        verify.write_json(self.folder / "occupancy.json",
                          [self.labels[0] | {"session_id": "gate", "end_us": 2_000_000}])
        summary = verify_holdout.compare_audit(args, self.folder, "gate", recording, rows[0]["model_sha256"],
                                               motion, len(rows), negative=True, save=True)
        self.assertFalse(summary["passed"])
        self.assertTrue(summary["presence_control"]["passed"])
        self.assertEqual(summary["v10"]["occupancy"]["error_fraction"], 1)
        self.assertEqual(summary["presence_control"]["occupancy"]["error_fraction"], 0.05)
        first = json.loads((args.audit_dir / "gate.json").read_bytes())
        second = json.loads((args.audit_dir / "gate-presence.json").read_bytes())
        self.assertEqual(first["occupancy"]["recording_fingerprint"], second["occupancy"]["recording_fingerprint"])
        self.assertEqual(first["candidate_bundle_id"], second["baseline_bundle_id"])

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
