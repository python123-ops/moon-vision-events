import hashlib
import io
import json
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from zipfile import ZipFile

import gram_live
import verify_holdout as holdout
import verify_night as suite
import verify_queue


EXE = suite.crossings.ROOT / "_build/native/release/build/cmd/cmd.exe"
NAME = "MVI_40742"


def scene(frames):
    root = ET.Element("sequence", name=NAME)
    ET.SubElement(root, "sequence_attribute", camera_state="stable", sence_weather="night")
    ignored = ET.SubElement(root, "ignored_region")
    ET.SubElement(ignored, "box", left="375", width="50", top="200", height="200")
    for n, targets in enumerate(frames, 1):
        group = ET.SubElement(ET.SubElement(root, "frame", num=str(n)), "target_list")
        for ident, x, y in targets:
            target = ET.SubElement(group, "target", id=str(ident))
            ET.SubElement(target, "box", left=str(x - 15), top=str(y - 40), width="30", height="40")
    return root


class NightChecks(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)

    def test_all_and_only_stable_night_sequences_are_selected(self):
        names = [*suite.LABELS, *(f"extra{i}" for i in range(32))]
        for weather, count, valid in (("sunny", 40, True), ("night", 40, False), ("sunny", 39, False)):
            with self.subTest(weather=weather, count=count), ZipFile(io.BytesIO(), "w") as archive:
                for name in names[:count]:
                    tree = scene([])
                    tree.set("name", name)
                    if name not in suite.LABELS:
                        tree.find("sequence_attribute").set("sence_weather", weather)
                    archive.writestr(f"{suite.TEST_XML}/{name}.xml", ET.tostring(tree))
                if valid:
                    suite.validate_split(archive)
                else:
                    with self.assertRaises(ValueError):
                        suite.validate_split(archive)

    def test_reference_interpolates_by_id_and_excludes_line_extension_and_long_gaps(self):
        tree = scene([[(1, 400, 320.2), (2, 300, 360.2), (3, 900, 320.2), (4, 500, 320.2)],
                      [(2, 300, 320.2), (1, 400, 360.2), (3, 900, 360.2)], [], [(4, 500, 360.2)]])
        truth, manual, ignored = suite.annotations(tree, NAME, EXE, self.directory)
        self.assertEqual([(e["direction"], e["pts_us"]) for e in truth],
                         [("left_to_right", 20_000), ("right_to_left", 20_000)])
        self.assertEqual(len(manual), 4)
        self.assertTrue(all(set(box) == {"xyxy", "score", "class_id"} for group in manual for box in group))
        self.assertFalse(suite.included(manual[0][0]["xyxy"], ignored))
        self.assertTrue(suite.included(manual[0][1]["xyxy"], ignored))

    def test_subsampling_manual_boxes_never_subsamples_crossing_references(self):
        tree = scene([[(1, 400, 320.2)], [(1, 400, 360.2)], [(1, 400, 320.2)]])
        full, groups, ignored = suite.reference_data(tree, NAME, EXE, self.directory, 1)
        sampled, subset, same = suite.reference_data(tree, NAME, EXE, self.directory, 2)
        self.assertEqual([event["pts_us"] for event in full["crossings"]], [20_000, 60_000])
        self.assertEqual(sampled, full)
        self.assertEqual(subset, groups[::2])
        self.assertEqual(same, ignored)

    def test_review_export_keeps_full_detections_and_unsampled_labels(self):
        name = "MVI_39371"
        tree = scene([[(7, 400, 320)], [(7, 400, 360)], [(7, 400, 380)]])
        tree.set("name", name)
        tree.find("sequence_attribute").set("sence_weather", "sunny")
        data = ET.tostring(tree)
        spec = holdout.Sequence("sunny", 3, 1, hashlib.sha256(data).hexdigest(), "0" * 64)
        dest = self.directory / "review"
        args = SimpleNamespace(exe=EXE, review_dir=dest, audit_dir=None, workers=1,
                               candidate_schema=10, archive=self.directory / "data.zip")
        groups = [[{"xyxy": [380, 280, 420, 330], "class_id": 1, "score": 0.75}], []]
        with ZipFile(io.BytesIO(), "w") as archive, patch.object(suite.gram, "infer_jpegs", return_value=groups):
            archive.writestr(f"{suite.TEST_XML}/{name}.xml", data)
            result = holdout.evaluate(args, self.directory, archive, SimpleNamespace(digest="a" * 64),
                                      None, name, spec)
        frames = json.loads((dest / f"{name}-labels.json").read_bytes())["frames"]
        self.assertEqual([f["targets"][0]["track_id"] for f in frames], [7, 7, 7])
        recording = dest / f"{name}-detections.ndjson"
        self.assertEqual(gram_live.sha256(recording), result["full_frame"]["recording_sha256"])
        self.assertEqual([json.loads(line)["detections"] for line in recording.read_bytes().splitlines()], groups)
        self.assertEqual(result["removed_detections"], 1)
        report = dict(dataset="test", source="fixture", detector="mock", model_sha256="a" * 64,
                      source_fps=suite.FPS, stride=2, line=suite.gram.LINE, region=suite.gram.REGION,
                      scenes={name: result})
        holdout.write_diagnostics(EXE, dest, report)
        summary = json.loads((dest / "diagnostics.json").read_bytes())
        self.assertEqual(summary["totals"]["sampled_frames"], 2)
        self.assertEqual(summary["scenes"][name]["source_frames"], 3)
        self.assertEqual(summary["totals"]["interruptions"], 0)
        recording.write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "recording changed"):
            holdout.write_diagnostics(EXE, dest, report)

    def test_queue_replay_reuses_frozen_recording_and_rejects_later_edits(self):
        name = "MVI_39371"
        tree = scene([[(7, 400, y)] for y in [320, 360, 380]])
        tree.set("name", name)
        tree.find("sequence_attribute").set("sence_weather", "sunny")
        data = ET.tostring(tree)
        spec = holdout.Sequence("sunny", 3, 1, hashlib.sha256(data).hexdigest(), "0" * 64)
        args = SimpleNamespace(exe=EXE, review_dir=self.directory / "review", audit_dir=None, workers=1,
                               candidate_schema=10, archive=self.directory / "data.zip")
        groups = [[{"xyxy": [380, 280, 420, 330], "class_id": 1, "score": 0.75}], []]
        motion = gram_live.read_motion_rule(Path("examples/urban1-motion.json"))
        with ZipFile(io.BytesIO(), "w") as archive, patch.object(suite.gram, "infer_jpegs", return_value=groups):
            archive.writestr(f"{suite.TEST_XML}/{name}.xml", data)
            result = holdout.evaluate(args, self.directory, archive, SimpleNamespace(digest="a" * 64),
                                      motion, name, spec)
            reference = dict(scenes={name: result}, model_sha256="a" * 64, motion=motion, width=960, height=540)
            args.audit_dir = self.directory / "audits"
            row = verify_queue.evaluate(args, archive, self.directory, reference, name, spec)
            self.assertEqual(row["mask_count"], 1)
            self.assertEqual(set(row["results"]), {"presence", "motion", *verify_queue.HOLD_BY_MODE})
            exported = json.loads((args.audit_dir / f"{name}-bundle.json").read_bytes())
            queue = exported["cameras"][0]["regions"][0]["queue"]
            self.assertEqual(queue["exclude_centers_xyxy"], [[375/960, 200/540, 425/960, 400/540]])
            self.assertEqual(queue["hold_ms"], verify_queue.HOLD_MS)
            (args.review_dir / f"{name}-detections.ndjson").write_bytes(b"")
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                verify_queue.evaluate(args, archive, self.directory, reference, name, spec)

    def test_invalid_annotations_are_rejected(self):
        for tag, field, value in (("sequence_attribute", "camera_state", "unstable"), ("frame", "num", "2"),
                                  (".//target", "id", "2"), (".//target/box", "left", "nan")):
            tree = scene([[(1, 400, 320), (2, 300, 360)], [(1, 400, 360), (2, 300, 320)]])
            tree.find(tag).set(field, value)
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                suite.annotations(tree, NAME, EXE, self.directory)
        with self.assertRaisesRegex(ValueError, "no rectangle"):
            suite.rectangle(None)

    def test_masking_keeps_sample_times_and_empty_frames(self):
        tree = scene([[(1, 400, 320)], [(1, 400, 360)], [], [], [(2, 300, 320)]])
        _, groups, ignored = suite.annotations(tree, NAME, EXE, self.directory)
        stream = io.StringIO()
        self.assertEqual(suite.resample(stream, NAME, groups, "a" * 64, 2, ignored), 1)
        rows = [json.loads(line) for line in stream.getvalue().splitlines()]
        self.assertEqual([(row["seq"], row["pts_us"], len(row["detections"])) for row in rows],
                         [(1, 0, 0), (2, 80_000, 0), (3, 160_000, 1)])

    def test_reuse_validates_digests_timeline_and_detections_before_filtering(self):
        path = self.directory / "capture.ndjson"
        model = "a" * 64
        with path.open("w", encoding="utf-8") as stream:
            suite.resample(stream, NAME, [[], []], model, 1, [])
        rows = [json.loads(line) for line in path.read_text().splitlines()]
        meta = {"images_sha256": suite.IMAGE_DIGESTS[NAME], "detections_sha256": gram_live.sha256(path)}

        def read(data):
            return list(suite.read_recording(path, NAME, model, 2, data))

        self.assertEqual(read(meta), [[], []])
        for key in meta:
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                read(meta | {key: "b" * 64})
        for bad in (rows[:1], rows + rows[:1], [rows[0], rows[1] | {"seq": True}],
                    [rows[0] | {"model_sha256": "b" * 64}, rows[1]], [rows[0], rows[1] | {"pts_us": 40_001}],
                    [rows[0], rows[1] | {"detections": [{"xyxy": [5, 6, 2, 9], "class_id": 1, "score": 0.9}]}]):
            path.write_text("".join(json.dumps(row) + "\n" for row in bad), encoding="utf-8")
            with self.assertRaises(ValueError):
                read(meta | {"detections_sha256": gram_live.sha256(path)})

    def test_rule_and_detector_decisions_are_independent_and_both_required(self):
        for detector, tiny, large in [(True, True, False), (False, True, True), (True, True, True)]:
            row = {"scope": "full", "stride": 1, "upgrade_passed": detector,
                   "rule_upgrades": {"yolox-tiny": {"passed": tiny}, "yolox-s": {"passed": large}}}
            gates = suite.gate_summary([row], 7)
            self.assertEqual(suite.gate_summary([row], 8), gates | {"baseline_bundle_schema": 7})
            self.assertEqual(gates["passed"], detector and tiny and large)
            self.assertEqual(gates["rule_upgrade_passed"], tiny and large)
            self.assertEqual(gates["rule_upgrades_by_model"]["yolox-s"]["failed_cases"],
                             [] if large else ["full-stride1"])
            self.assertEqual(suite.gate_summary([row], 6), {"passed": detector})
        with self.assertRaises(ValueError):
            suite.gate_summary([], 7)

    @unittest.skipUnless(EXE.exists(), "requires a native release build")
    @patch("builtins.print", lambda *args, **kwargs: None)
    @patch.object(suite, "STRIDES", (1,))
    def test_native_replay_keeps_reference_when_mask_hides_a_crossing(self):
        tree = scene([[(1, 400, y)] for y in range(290, 391, 5)])
        raw = ET.tostring(tree)
        archive = self.directory / "data.zip"
        with ZipFile(archive, "w") as output:
            output.writestr(f"{suite.TEST_XML}/{NAME}.xml", raw)
        _, groups, _ = suite.annotations(tree, NAME, EXE, self.directory)
        models = dict(zip(suite.MODELS, ["a" * 64, "b" * 64]))
        meta = {}
        for model, digest in models.items():
            path = self.directory / suite.recording_name(NAME, model)
            with path.open("w", encoding="utf-8") as stream:
                suite.resample(stream, NAME, groups, digest, 1, [])
            meta[model] = {NAME: {"images_sha256": suite.IMAGE_DIGESTS[NAME],
                                  "detections_sha256": gram_live.sha256(path)}}
        args = SimpleNamespace(archive=archive, exe=EXE, bundle_schema=7)
        with patch.object(suite, "LABELS", {NAME: hashlib.sha256(raw).hexdigest()}):
            result = suite.evaluate(args, self.directory, self.directory, self.directory, meta, models)
        full, masked = result["results"]
        self.assertTrue(full["upgrade_passed"])
        self.assertFalse(masked["upgrade_passed"])
        self.assertFalse(result["passed"])
        self.assertFalse(result["detector_upgrade_passed"])
        self.assertFalse(result["rule_upgrade_passed"])
        self.assertEqual((result["passed_rule_cases"], result["total_rule_cases"]), (2, 4))
        for model in suite.MODELS:
            self.assertTrue(full["rule_upgrades"][model]["passed"])
            self.assertEqual(masked["rule_upgrades"][model]["missed_by_both"], 1)
        self.assertEqual(full["timeline_sha256"], masked["timeline_sha256"])
        self.assertEqual(masked["references"], 1)
        self.assertEqual(masked["removed_boxes"]["manual"], len(groups))
        for model in (*suite.MODELS, "manual_diagnostic_only"):
            self.assertEqual(full[model]["score"]["tp"], 1)
            self.assertEqual(masked[model]["score"]["fn_count"], 1)


if __name__ == "__main__":
    unittest.main()
