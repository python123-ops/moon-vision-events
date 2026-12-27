import copy
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from zipfile import ZipFile

import gram
import verify_occupancy
from gram_live import (apply_occupancy_limits, checked_occupancy, empty_region_detections, manual_boxes,
                       occupancy_controls, read_motion_rule, recording_frames, replay_status, urban_bundle,
                       write_manual)


class LabelledReplayTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.frames = self.directory / "fixed.ndjson"
        self.args = SimpleNamespace(fps=12.5, threads=1)
        self.summary = {
            "camera": "urban1", "model_sha256": "a" * 64, "fps_requested": self.args.fps,
            "cpu_threads": 1, "connections": 1, "failed_posts": 0, "live_replay": True,
            "sampled_frames": 2, "acknowledged_frames": 2, "adaptive_fps": False,
            "decoder_queue_drops": 1, "policy_skipped_frames": 2,
        }
        self.rows = [{
            "kind": "frame", "schema_version": 1, "camera_id": "urban1", "session_id": "urban1",
            "seq": seq, "pts_us": pts, "width": gram.WIDTH, "height": gram.HEIGHT,
            "model_sha256": self.summary["model_sha256"], "detections": [],
        } for seq, pts in [(1, 0), (3, 160_000)]]

    def recording(self, adaptive=False):
        self.frames.write_text("".join(json.dumps(row) + "\n" for row in self.rows), encoding="utf-8")
        with patch.object(gram, "URBAN1_FRAMES", 5):
            return list(recording_frames(self.frames, self.summary, adaptive, self.args, "a" * 64))

    def test_queue_replay_audits_both_kinds_of_skips_and_original_sequence(self):
        self.summary.update(queue_aware=True, decoder_queue_drops=0, pressure_skipped_frames=2,
                            policy_skipped_frames=3)
        self.rows[1].update(seq=2, pts_us=120_000)

        def read():
            self.frames.write_text("".join(json.dumps(row) + "\n" for row in self.rows), encoding="utf-8")
            with patch.object(gram, "URBAN1_FRAMES", 5):
                return list(recording_frames(self.frames, self.summary, False, self.args, "a" * 64, queue_aware=True))

        self.assertEqual(read(), self.rows)
        with self.assertRaisesRegex(ValueError, "metadata mismatch"):
            self.recording()
        self.summary.update(pressure_skipped_frames=1)
        with self.assertRaisesRegex(ValueError, "pressure skips"):
            read()
        self.rows[1].update(seq=4)
        with self.assertRaisesRegex(ValueError, "cadence"):
            read()
        self.rows[1].update(seq=2, pts_us=40_000)
        with self.assertRaisesRegex(ValueError, "cadence"):
            read()

    def test_motion_produces_independent_presence_and_whole_region_controls(self):
        motion = {"min_displacement": 0.03, "hold_ms": 2000}
        selected = motion | {"zones_xyxy": [[0.1, 0.3, 0.4, 0.6]]}
        model = self.summary["model_sha256"]
        bundle = urban_bundle(model, selected)
        controls = occupancy_controls(bundle)
        self.assertEqual(bundle["schema_version"], 4)
        self.assertEqual(bundle["cameras"][0]["regions"][0]["motion"], selected)
        self.assertEqual(controls["presence"], urban_bundle(model))
        self.assertEqual(controls["whole_region"], urban_bundle(model, motion))
        self.assertEqual(occupancy_controls(controls["whole_region"]), {"presence": urban_bundle(model)})
        self.assertEqual(occupancy_controls(controls["presence"]), {})

    def test_motion_controls_never_switch_the_crossing_algorithm(self):
        model = self.summary["model_sha256"]
        motion = {"min_displacement": 0.03, "hold_ms": 2000}
        selected = motion | {"zones_xyxy": [[0.1, 0.3, 0.4, 0.6]]}
        for schema in (5, 6, 7, 8, 9, 10):
            bundle = urban_bundle(model, selected, schema=schema)
            controls = occupancy_controls(bundle)
            self.assertEqual(controls["presence"], urban_bundle(model, schema=schema))
            self.assertEqual(controls["whole_region"], urban_bundle(model, motion, schema=schema))
        with self.assertRaisesRegex(ValueError, "motion requires"):
            urban_bundle(model, motion, schema=3)

    def test_occupancy_limits_are_inclusive_and_independent_of_crossings(self):
        metrics = {"coverage_fraction": 0.99, "error_fraction": 0.10, "window_mae": 0.10}
        report = {"results": {
            "adaptive": {"crossing_limits_met": True, "occupancy": metrics},
            "queue": {"crossing_limits_met": True, "occupancy": metrics | {"coverage_fraction": 0.98}},
            "fixed": {"crossing_limits_met": False, "occupancy": metrics | {"error_fraction": 0.11}},
        }}
        self.assertEqual(replay_status(report, True), 0)
        apply_occupancy_limits(report)
        self.assertEqual(report["occupancy_limits"], {
            "minimum_coverage_fraction": 0.99, "maximum_error_fraction": 0.10, "maximum_window_mae": 0.10,
        })
        self.assertTrue(report["results"]["adaptive"]["occupancy_limits_met"])
        self.assertEqual(report["results"]["queue"]["failed_occupancy_metrics"], ["coverage_fraction"])
        self.assertEqual(report["results"]["fixed"]["failed_occupancy_metrics"], ["error_fraction"])
        self.assertEqual(replay_status(report, False), 0)
        self.assertEqual(replay_status(report, True), 3)
        report["results"]["adaptive"]["crossing_limits_met"] = False
        self.assertEqual(replay_status(report, False), 3)

    def test_schema_comparison_requires_same_inputs_coverage_and_crossings(self):
        sample = {key: 0 for key in verify_occupancy.SHARED}
        sample.update(occupancy={"labelled_us": "1200", "observed_us": "1000"},
                      manual_boxes={"occupancy": {"error_fraction": 0.1}},
                      occupancy_limits_met=False, failed_occupancy_metrics=["coverage_fraction"])
        baseline = {"bundle_schema": 7, "results": {mode: copy.deepcopy(sample)
                                                    for mode in ("fixed", "adaptive", "queue")}}
        candidate = copy.deepcopy(baseline) | {"bundle_schema": 8}
        candidate["results"]["queue"]["occupancy"]["error_fraction"] = 0.02
        result = verify_occupancy.compare(baseline, candidate)
        self.assertEqual(result["queue"]["v8"]["occupancy"]["error_fraction"], 0.02)
        for field in ("recording_sha256", "crossings", "confirmation_delay_us", "observed_us"):
            modified = copy.deepcopy(candidate)
            target = modified["results"]["queue"]
            if field == "observed_us":
                target = target["occupancy"]
            target[field] = "changed"
            with self.subTest(field=field), self.assertRaises(ValueError):
                verify_occupancy.compare(baseline, modified)

    def test_occupancy_check_rejects_missing_or_invalid_window_values(self):
        for mae in (None, 0.10001, -0.01, float("nan"), "0.01", False):
            result = {"crossing_limits_met": True, "occupancy": {
                "coverage_fraction": 1, "error_fraction": 0, "window_mae": mae,
            }}
            report = {"results": {"adaptive": result}}
            apply_occupancy_limits(report)
            self.assertEqual(result["failed_occupancy_metrics"], ["window_mae"])
            self.assertEqual(replay_status(report, False), 3)
        report = {"results": {"adaptive": {"crossing_limits_met": True, "occupancy": {}}}}
        apply_occupancy_limits(report)
        self.assertEqual(report["results"]["adaptive"]["failed_occupancy_metrics"],
                         ["coverage_fraction", "error_fraction", "window_mae"])

    def test_misspelled_zones_cannot_silently_filter_the_entire_region(self):
        motion = {"min_displacement": 0.03, "hold_ms": 2000}
        for invalid in [{}, motion | {"zone_xyxy": []}, motion | {"zones_xyxy": None}]:
            with self.assertRaisesRegex(ValueError, "zones_xyxy"):
                urban_bundle(self.summary["model_sha256"], invalid)

    def test_motion_file_cannot_replace_settings_with_duplicate_keys_or_null(self):
        path = self.directory / "motion.json"
        path.write_text('{"hold_ms":200,"hold_ms":400}', encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "duplicate field"):
            read_motion_rule(path)
        path.write_text("null", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "JSON object"):
            read_motion_rule(path)

    def test_controls_must_preserve_coverage_and_individual_crossing_matches(self):
        occupancy = {"labelled_us": "300", "observed_us": "250", "observed_windows": 1}
        report = {"data_fingerprint": "abc", "frames": 3, "gap_count": 0, "confirmation_delay_us": {},
                  "crossings": {"score": {"f1": 1}, "matched": [100]}, "occupancy": occupancy}
        changed = occupancy | {"false_positive_us": "100"}
        self.assertEqual(checked_occupancy(report, report | {"occupancy": changed}), changed)
        for key, value in [("data_fingerprint", "def"), ("gap_count", 1),
                           ("crossings", report["crossings"] | {"matched": [101]}),
                           ("occupancy", occupancy | {"observed_us": "240"})]:
            with self.assertRaisesRegex(ValueError, "motion changed"):
                checked_occupancy(report, report | {key: value})

    def test_manual_boxes_follow_media_time_and_preserve_queue_losses(self):
        boxes = manual_boxes([{"image_id": 5, "bbox": [10, 15, 25, 30]}])
        output = self.directory / "manual.ndjson"
        write_manual(self.recording(), boxes, output)
        first, last = [json.loads(row) for row in output.read_text(encoding="utf-8").splitlines()]
        self.assertEqual(first["detections"], [])
        self.assertEqual((last["seq"], last["pts_us"]), (3, 160_000))
        self.assertEqual(last["detections"][0]["xyxy"], [10, 15, 35, 45])

    def test_recordings_with_shifted_pts_or_missing_source_frames_are_rejected(self):
        self.rows[-1]["pts_us"] = 120_000
        with self.assertRaisesRegex(ValueError, "fixed sampling time mismatch"):
            self.recording()
        self.summary.update(adaptive_fps=True, policy_skipped_frames=1)
        with self.assertRaisesRegex(ValueError, "incomplete Urban1"):
            self.recording(adaptive=True)
        self.summary["policy_skipped_frames"] = 2
        self.assertEqual(self.recording(adaptive=True), self.rows)
        self.summary["decoder_queue_drops"] = 0
        with self.assertRaisesRegex(ValueError, "inconsistent recording counts"):
            self.recording(adaptive=True)

    def test_empty_region_counts_each_cell_once_and_skips_unlabelled_time(self):
        inside = {"xyxy": [20, 80, 70, 235], "score": 0.9}
        outside = {"xyxy": [0, 0, 10, 280], "score": 0.9}
        faint = {"xyxy": [120, 180, 140, 270], "score": 0.05}
        for row in self.rows:
            row["detections"] = [inside, inside, outside, faint]
        self.recording()
        labels = [{"start_us": 0, "end_us": 160_000, "occupied": False}]
        result = empty_region_detections(self.frames, labels, 0.1)
        self.assertEqual(result["labelled_empty_frames"], 1)
        self.assertEqual(result["frames_with_detections"], 1)
        self.assertEqual(result["most_frequent_cells"], [
            {"left": 30, "top": 210, "frames": 1, "first_pts_us": 0},
        ])

    def test_dense_occupancy_labels_merge_adjacent_states_to_the_last_timestamp(self):
        box = ("<object><class>car</class><ID>1</ID><bndbox><xmin>60</xmin><ymin>150</ymin>"
               "<xmax>120</xmax><ymax>260</ymax></bndbox></object>")
        labels = []
        with ZipFile(self.directory / "labels.zip", mode="w") as archive:
            for index, objects in enumerate(["", box, box, "", box]):
                archive.writestr(f"GRAM-RTMv4/Annotations/Urban1/xml/{index}.xml",
                                 f"<annotation>{objects}</annotation>")
        with ZipFile(self.directory / "labels.zip") as archive, patch.object(gram, "URBAN1_FRAMES", 5):
            _, _, _, windows = gram.ground_truth(archive, 1, occupancy_labels=labels)
        self.assertEqual(windows[0], [160_000, 80_000])
        self.assertEqual([(row["start_us"], row["end_us"], row["occupied"]) for row in labels],
                         [(0, 40_000, False), (40_000, 120_000, True), (120_000, 160_000, False)])
