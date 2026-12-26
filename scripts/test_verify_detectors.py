import csv
import io
import json
import tempfile
import unittest
from pathlib import Path

import gram
import verify_crossings
import verify_detectors as suite


EXE = verify_crossings.ROOT / "_build/native/release/build/cmd/cmd.exe"


class DetectorComparison(unittest.TestCase):
    def test_review_counts_identical_labels_and_maps_sample_numbers_to_images(self):
        label = {"direction": "right_to_left", "pts_us": "200000"}
        evidence = {"event_id": "sample", "track_id": 4, "segment_first_seq": 1, "evidence_from_seq": 1,
                    "evidence_to_seq": 3, "confirmation_xyxy": [30, 10, 50, 30]}
        lost = {"observed": label, "reference": label, "evidence": evidence}
        changes = {"lost": [lost], "recovered": [], "baseline_unmatched": [],
                   "candidate_unmatched": [{"observed": label, "evidence": None}]}
        report = {"candidate": {"missing": [label, label]}, "reference_changes": changes}
        samples = [{"id": number} for number in (1, 7, 13)]
        manual = {13: [{"xyxy": [30, 10, 50, 30]}]}
        suite.check_evidence(changes, samples, 30)
        rows = list(suite.review_rows("trial", report, samples, 30, manual))
        self.assertEqual([r["category"] for r in rows], ["lost", "candidate_unmatched", "missed_by_both"])
        self.assertEqual(rows[0]["nearest_image"], 7)
        self.assertEqual(rows[0]["confirmation_image"], 13)
        self.assertEqual(rows[0]["confirmation_best_iou"], 1.0)
        self.assertNotIn("track_id", rows[1])
        self.assertNotIn("confirmation_image", rows[2])
        evidence["evidence_to_seq"] = 4
        with self.assertRaisesRegex(ValueError, "sequence"):
            suite.check_evidence(changes, samples, 30)
        evidence["evidence_to_seq"] = 2
        lost["observed"] = label | {"pts_us": "200001"}
        with self.assertRaisesRegex(ValueError, "outside"):
            suite.check_evidence(changes, samples, 30)

    @unittest.skipUnless(EXE.exists(), "requires a native release build")
    def test_compare_detector_on_the_same_frames_with_no_schema_change(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            images = [{"id": i, "width": 800, "height": 480} for i in range(1, 14)]
            truth = [{"camera_id": "m-30", "session_id": "m-30", "rule_id": 1,
                      "direction": "left_to_right", "pts_us": 219000}]
            supplied = {image["id"]: [] for image in images}
            positions = [390 - index * 160 / 12 for index in range(len(images))]
            groups = [[{"xyxy": [300, bottom - 100, 400, bottom], "score": 0.9, "class_id": 1}]
                      for bottom in positions]
            recording = root / "detections.ndjson"
            gram.write_detection_frames(images, groups, "b" * 64, recording, camera="m-30")
            output = io.StringIO()
            writer = csv.DictWriter(output, fieldnames=suite.REVIEW_FIELDS)
            writer.writeheader()
            mask = suite.DetectionMask(800, 480, bytes([1]) * (800 * 480), "test")
            source = suite.RoadSource("M-30", images, truth, supplied, "a" * 64, {}, mask)
            result = suite.compare_sample(EXE, root, root, source, recording, writer, detector="trial",
                                          model="b" * 64, stride=6, restrict=True)
            self.assertTrue(result["passed"])
            self.assertEqual((result["recovered"], result["lost"], result["frames"]), (1, 0, 3))
            row, = csv.DictReader(io.StringIO(output.getvalue()))
            self.assertEqual(row["category"], "recovered")
            self.assertEqual(row["confirmation_image"], "13")
            self.assertEqual(len(row["event_id"]), 64)
            base, candidate = (json.loads((root / name).read_text()) for name in ("baseline.json", "candidate.json"))
            self.assertEqual(base | {"model_sha256": "b" * 64}, candidate)
            self.assertEqual(candidate["schema_version"], 6)

            # The new mask must also apply to the baseline, before association.
            source.supplied = {i + 1: boxes for i, boxes in enumerate(groups)}
            source.mask = suite.DetectionMask(800, 480, bytes([1]) + bytes(800 * 480 - 1), "smaller")
            blocked = suite.compare_sample(EXE, root, root, source, recording, writer, detector="trial",
                                           model="b" * 64, stride=6, restrict=True, schema=7)
            self.assertEqual(json.loads((root / "candidate.json").read_text())["schema_version"], 7)
            self.assertEqual((blocked["supplied"]["tp"], blocked["candidate"]["tp"]), (0, 0))
            self.assertFalse(blocked["passed"])
            self.assertEqual(blocked["timeline_sha256"], result["timeline_sha256"])
