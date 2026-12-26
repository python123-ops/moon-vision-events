import io
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from zipfile import ZipFile

import gram
import gram_live
import verify
import verify_crossings as suite


EXE = suite.ROOT / "_build/native/release/build/cmd/cmd.exe"


class CrossingChecks(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)

    def test_example_matches_live_config_and_pinned_model(self):
        benchmark = suite.read_json(suite.ROOT / "verification/high-rate.json")
        digest = benchmark["offline_urban1"]["yolox-tiny"]["model_sha256"]
        motion = suite.read_json(suite.ROOT / "examples/urban1-motion.json")
        config = suite.read_json(suite.ROOT / "examples/urban1-v5.json")
        self.assertEqual(config, gram_live.urban_bundle(digest, motion, schema=5))

    def test_shared_segment_uses_camera_size_and_zero_based_annotation_numbers(self):
        data = io.BytesIO()
        with ZipFile(data, "w") as archive:
            for index, bottom in enumerate((288, 336)):
                archive.writestr(f"GRAM-RTMv4/Annotations/M-30/xml/{index}.xml",
                                 "<annotation><size><width>800</width><height>480</height></size>"
                                 "<object><class>car</class><ID>7</ID><bndbox><xmin>600</xmin><ymin>215</ymin>"
                                 f"<xmax>640</xmax><ymax>{bottom}</ymax></bndbox></object></annotation>")
        with ZipFile(data) as archive, patch.object(gram, "scene_dimensions", return_value=(800, 480, 2)):
            intervals = []
            truth, images, boxes, windows = gram.ground_truth(archive, 1, scene="M-30", collect_boxes=False,
                                                              occupancy_labels=intervals)
            legacy = gram.ground_truth(archive, 1, scene="M-30", fps=25)[0]
        self.assertEqual(legacy[0]["pts_us"], 12_000)
        self.assertEqual(windows[0][0], 33_333)
        self.assertEqual(intervals[-1]["end_us"], 33_333)
        self.assertEqual(boxes, [])
        self.assertEqual(images[-1], {"id": 2, "width": 800, "height": 480})
        self.assertEqual(truth, [{"camera_id": "m-30", "session_id": "m-30", "rule_id": 1,
                                  "direction": "right_to_left", "pts_us": 10_000}])

    def test_road_scores_preserve_low_confidence_and_clip_only_at_one(self):
        data = b"1 600 100 700 300 2.3\n2 608 101 710 302 0.09\n"
        groups = suite.supplied_boxes(data, "M-30")
        self.assertEqual(groups[1][0]["xyxy"], [600, 100, 700, 300])
        self.assertEqual(groups[1][0]["score"], 1.0)
        self.assertEqual(groups[2][0]["score"], 0.09)
        self.assertEqual(groups[3], [])
        for invalid in (b"0 0 1 10 20 1", b"7521 0 1 10 20 1", b"1 0 1 10 20 nan",
                        b"1 0 1 10 20 -1", b"1 0 1 inf 20 0.4", b"1 100 1 10 20 0.4"):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                suite.supplied_boxes(invalid, "M-30")

    def test_night_clip_pins_the_timebase_model_and_length(self):
        source = self.directory / "recording.ndjson"
        dest = self.directory / "clip.ndjson"
        digest = "d" * 64
        rows = [verify.frame({"model_sha256": digest}, "night", "night", n, 35)
                | {"width": 1920, "height": 1080} for n in range(1, 4)]
        source.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
        suite.night_clip(source, dest, digest, 2)
        self.assertEqual([json.loads(line) for line in dest.read_text().splitlines()], rows[:2])
        with self.assertRaises(ValueError):
            suite.night_clip(source, dest, digest, 4)
        with self.assertRaises(ValueError):
            suite.night_clip(source, dest, "b" * 64, 2)
        rows[1]["pts_us"] += 1
        source.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
        with self.assertRaises(ValueError):
            suite.night_clip(source, dest, digest, 2)

    def test_absolute_limits_do_not_override_a_regression_or_a_missing_reference(self):
        score = {"score": {"tp": 90, "fn_count": 10, "f1": 0.90, "count_wape": 0.10}}
        report = suite.LIMITS | {
            "baseline": score, "candidate": score, "frames": 200, "absolute_limits_met": True,
            "passed": False, "overall_regression": False, "regressed_scenes": ["a/b"],
            "candidate_gap_count": 0, "baseline_gap_count": 0, "baseline_bundle_id": "a", "candidate_bundle_id": "b",
        }
        suite.check_comparison(report, 3, 200, 100)
        for changed in ({"passed": True}, {"candidate_gap_count": 1}, {"minimum_f1": 0.89}, {"frames": 199}):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                suite.check_comparison(report | changed, 0 if changed.get("passed") else 3, 200, 100)
        with self.assertRaises(ValueError):
            suite.check_comparison(report, 3, 200, 101)

    @unittest.skipUnless(EXE.exists(), "requires a native release build")
    @patch("builtins.print", lambda *args, **kwargs: None)
    def test_native_candidate_passes_a_sparse_crossing_and_rejects_the_wrong_direction(self):
        args = SimpleNamespace(exe=EXE, output=self.directory, baseline_schema=4, candidate_schema=5)
        bundle = suite.read_json(suite.ROOT / "examples/bundle.json")
        path = self.directory / "detections.ndjson"
        rows = [verify.frame(bundle, "external", "demo", n, x) for n, x in enumerate((22, 40, 58), 1)]
        path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
        truth = [{"camera_id": "external", "session_id": "demo", "rule_id": 1, "direction": "left_to_right",
                  "pts_us": 311_111}]
        result = suite.compare(args, self.directory, "sparse", bundle, path, truth, 3)
        self.assertTrue(result["passed"])
        self.assertEqual(result["v4"]["fn_count"], 1)
        self.assertEqual(result["v5"]["tp"], 1)
        truth[0]["direction"] = "right_to_left"
        failed = suite.compare(args, self.directory, "reverse", bundle, path, truth, 3)
        self.assertFalse(failed["passed"])
        self.assertEqual(failed["v5"]["fp"], 1)
        self.assertEqual(failed["v5"]["fn_count"], 1)
        self.assertTrue((self.directory / "reverse-compare.json").is_file())


    @unittest.skipUnless(EXE.exists(), "requires a native release build")
    @patch("builtins.print", lambda *args, **kwargs: None)
    def test_v6_comparison_names_both_algorithms_and_recovers_fast_motion(self):
        args = SimpleNamespace(exe=EXE, output=self.directory, baseline_schema=5, candidate_schema=6)
        bundle = suite.read_json(suite.ROOT / "examples/bundle.json")
        frames = [verify.frame(bundle, "external", "fast", n, x) for n, x in enumerate((17, 54, 82), 1)]
        stream = self.directory / "fast.ndjson"
        stream.write_text("".join(json.dumps(row) + "\n" for row in frames), encoding="utf-8")
        truth = [{"camera_id": "external", "session_id": "fast", "rule_id": 1, "direction": "left_to_right",
                  "pts_us": 178_378}]
        row = suite.compare(args, self.directory, "fast", bundle, stream, truth, 3)
        self.assertTrue(row["passed"])
        self.assertEqual((row["v5"]["tp"], row["v6"]["tp"]), (0, 1))
        self.assertNotEqual(row["v5_bundle_id"], row["v6_bundle_id"])
        report = suite.read_json(self.directory / "fast-compare.json")
        changes = report["reference_changes"]
        self.assertEqual((changes["matched_by_both"], changes["missed_by_both"]), (0, 0))
        self.assertEqual(changes["lost"], [])
        restored, = changes["recovered"]
        self.assertEqual(int(restored["reference"]["pts_us"]), 178_378)
        self.assertEqual(restored["evidence"]["evidence_from_seq"], 1)
        self.assertEqual(restored["evidence"]["evidence_to_seq"], 3)
        changes["recovered"].append(restored)
        with self.assertRaisesRegex(ValueError, "reference changes"):
            suite.check_reference_changes(report)


if __name__ == "__main__":
    unittest.main()
