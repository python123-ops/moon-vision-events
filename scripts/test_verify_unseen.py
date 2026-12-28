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

import gram
import verify_unseen as suite
from test_verify_night import EXE, scene


NAME = "MVI_39051"
MODEL = suite.holdout.MODEL_DIGESTS["yolox-tiny"]
PREVIOUS = {name for names in suite.passage.GROUPS.values() for name in names}


def headers(archive, stable):
    for name in [*stable, *(f"extra{i}" for i in range(40 - len(stable)))]:
        tree = scene([])
        tree.set("name", name)
        if name not in stable:
            tree.find("sequence_attribute").set("camera_state", "unstable")
        archive.writestr(f"{suite.ua.TEST_XML}/{name}.xml", ET.tostring(tree))


class UnseenChecks(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)
        # A vehicle is present on either side of the gap. These observations cannot be paired.
        self.tree = scene([[]] * 5 + [[(1, 400, 360.2)], [(1, 400, 320.2)], [(1, 400, 360.2)]] + [[]] * 4)
        self.tree.set("name", NAME)
        for n, frame in enumerate(self.tree.findall("frame")[6:], 9):
            frame.set("num", str(n))
        self.xml = ET.tostring(self.tree)
        self.images = [bytes([n]) for n in range(1, 15)]
        self.recording = self.work / f"{NAME}.ndjson"
        frames = [{"id": n, "width": 960, "height": 540} for n in range(1, 15, 2)]
        gram.write_detection_frames(frames, [[]] * 7, MODEL, self.recording, camera=NAME.lower(), fps=25)
        self.rows = self.recording.read_bytes().splitlines(keepends=True)
        hashes = b"".join(hashlib.sha256(data).digest() for data in self.images)
        self.spec = suite.Sequence("night", 14, ((1, 6, 0), (9, 14, 1)), hashlib.sha256(self.xml).hexdigest(),
                                   hashlib.sha256(hashes).hexdigest(), suite.live.sha256(self.recording), "0" * 64)
        self.args = SimpleNamespace(archive=self.work / "test.zip", exe=EXE, detector="yolox-tiny", base=13,
                                    recordings=self.work, model=None, workers=1, save_recordings=None,
                                    audit_dir=self.work / "audits")

    def write_images(self, archive):
        for i, data in enumerate(self.images, 1):
            archive.writestr(f"{suite.ua.IMAGES}/{NAME}/img{i:05d}.jpg", data)

    def test_split_must_complement_all_previous_stable_cameras(self):
        stable = PREVIOUS.union(suite.SEQUENCES)
        self.assertEqual((len(PREVIOUS), len(suite.SEQUENCES), len(stable)), (22, 9, 31))
        with ZipFile(io.BytesIO(), "w") as archive:
            headers(archive, stable)
            suite.validate_split(archive)
        for changed in (stable - {NAME}, stable - {next(iter(PREVIOUS))}, stable | {"new"}):
            with ZipFile(io.BytesIO(), "w") as archive:
                headers(archive, changed)
                with self.assertRaisesRegex(ValueError, "stable camera split"):
                    suite.validate_split(archive)

    def test_label_ranges_distinguish_an_empty_frame_from_a_missing_frame(self):
        with ZipFile(io.BytesIO(), "w") as archive:
            archive.writestr(f"{suite.ua.TEST_XML}/{NAME}.xml", self.xml)
            root = suite.labels(archive, NAME, self.spec)
            self.assertEqual([int(f.get("num")) for f in root.findall("frame")], [*range(1, 7), *range(9, 15)])
            with self.assertRaisesRegex(ValueError, "labelled frame ranges"):
                suite.labels(archive, NAME, self.spec._replace(spans=((1, 14, 1),)))
            with self.assertRaisesRegex(ValueError, "changed XML"):
                suite.labels(archive, NAME, self.spec._replace(xml_sha256="0" * 64))

    def test_multifile_cache_still_checks_unsampled_jpegs_and_all_detections(self):
        self.args.archive = self.work
        with ZipFile(self.work / f"{NAME}.zip", "w") as archive:
            self.write_images(archive)
        inputs = (self.args, self.work, None, NAME, self.spec, None)
        self.assertEqual(suite.recording(*inputs), (self.rows, self.spec.tiny))
        self.rows[3] = b"{}\n"  # Frame 7 has no annotation but still belongs to the original capture.
        self.recording.write_bytes(b"".join(self.rows))
        with self.assertRaisesRegex(ValueError, "recording digest"):
            suite.recording(*inputs)
        self.images[1] = b"modified"
        with ZipFile(self.work / f"{NAME}.zip", "w") as archive:
            self.write_images(archive)
        with self.assertRaisesRegex(ValueError, "image sequence digest"):
            suite.recording(*inputs)

    def test_recording_requires_the_original_camera_model_and_cadence(self):
        with ZipFile(io.BytesIO(), "w") as archive:
            self.write_images(archive)
            for change in ({"seq": True}, {"pts_us": 40_000}, {"camera_id": "other"}, {"width": 1920},
                           {"model_sha256": "a" * 64}, {"detections": [{}]}):
                first = json.dumps(json.loads(self.rows[0]) | change).encode() + b"\n"
                self.recording.write_bytes(first + b"".join(self.rows[1:]))
                spec = self.spec._replace(tiny=suite.live.sha256(self.recording))
                with self.subTest(change=change), self.assertRaisesRegex(ValueError, "invalid .* detection"):
                    suite.recording(self.args, self.work, archive, NAME, spec, None)

    def test_replay_uses_fixed_acceptance_thresholds_and_queue(self):
        self.assertEqual(suite.holdout.LIMITS, {"minimum_f1": 0.9, "maximum_count_wape": 0.1,
                                               "event_tolerance_us": 500_000, "max_metric_regression": 0.02})
        self.assertEqual(suite.live.OCCUPANCY_LIMITS, {"minimum_coverage_fraction": 0.99,
                                                      "maximum_error_fraction": 0.1, "maximum_window_mae": 0.1})
        with patch.object(suite.passage.queue, "HOLD_MS", 320), self.assertRaisesRegex(ValueError, "queue settings"):
            suite.run(self.args)

    def test_departure_pins_original_input_and_confirmation_time(self):
        self.args.base = 17
        for detector in suite.holdout.MODEL_DIGESTS:
            self.args.detector = detector
            frozen = suite.fixed_baseline(self.args)
            self.assertEqual(frozen["candidate_schema"], 17)
            self.assertEqual(len(frozen["scenes"]), 12)
            key = "MVI_40714"
            old = frozen["scenes"][key]
            before = old["candidate"]
            row = old | {"baseline": before}
            suite.check_interval(17, key, row, old)
            for change in ({"data_fingerprint": "0" * 64}, {"recording_sha256": "0" * 64},
                           {"baseline": before | {"confirmation_p95_us": before["confirmation_p95_us"] + 1}}):
                with self.subTest(change=change), self.assertRaisesRegex(ValueError, "fixed-rate baseline"):
                    suite.check_interval(17, key, row | change, old)

    def test_inference_uses_original_media_times_for_sampled_frames(self):
        self.args.recordings = None
        detector = SimpleNamespace(digest=MODEL)

        def infer(_, encoded, workers, width, height):
            self.assertEqual([data for _, data in encoded], self.images[::2])
            return [[]] * 7

        with ZipFile(io.BytesIO(), "w") as archive, patch.object(gram, "infer_jpegs", side_effect=infer):
            self.write_images(archive)
            rows, digest = suite.recording(self.args, self.work, archive, NAME, self.spec, detector)
        self.assertEqual((rows, digest), (self.rows, self.spec.tiny))

    @unittest.skipUnless(EXE.is_file(), "requires the native CLI")
    def test_interval_preserves_crossing_time_and_checks_both_sample_bounds(self):
        inputs = (EXE, self.work, self.tree, NAME)
        path, occupancy, truth, _ = suite.interval_inputs(*inputs, self.rows, 9, 14, 1)
        self.assertEqual(truth[0]["pts_us"], 340_000)
        self.assertEqual((occupancy[0]["start_us"], occupancy[-1]["end_us"]), (320_000, 520_000))
        frames = [json.loads(line) for line in path.read_bytes().splitlines()]
        self.assertEqual([(f["seq"], f["pts_us"]) for f in frames], [(5, 320_000), (6, 400_000), (7, 480_000)])
        for index, pts in ((4, 280_000), (6, 560_000), (6, 400_000)):
            rows = self.rows.copy()
            rows[index] = json.dumps(json.loads(rows[index]) | {"pts_us": pts}).encode()
            with self.assertRaisesRegex(ValueError, "misaligned audit window"):
                suite.interval_inputs(*inputs, rows, 9, 14, 1)

    @unittest.skipUnless(EXE.is_file(), "requires the native CLI")
    def test_gap_creates_independent_audits_with_one_source(self):
        with ZipFile(self.args.archive, "w") as archive:
            self.write_images(archive)
            archive.writestr(f"{suite.ua.TEST_XML}/{NAME}.xml", self.xml)
        with patch.object(suite, "SEQUENCES", {NAME: self.spec}), patch.object(suite, "validate_split"):
            result = suite.run(self.args)
        self.assertEqual(result["sources"][NAME]["unlabelled_ranges"], [[7, 8]])
        summary = result["summary"]
        self.assertEqual([summary[k] for k in ("frames", "labelled_frames", "sampled_frames", "audited_frames")],
                         [14, 12, 7, 6])
        self.assertEqual([summary[k] for k in ("sources", "total", "negative_controls", "reference_crossings")],
                         [1, 2, 1, 1])
        self.assertFalse(result["passed"])
        for key, start in ((f"{NAME}_1-6", 0), (f"{NAME}_9-14", 320_000)):
            audit = json.loads((self.args.audit_dir / f"{key}.json").read_bytes())
            bundle = json.loads((self.args.audit_dir / f"{key}-bundle.json").read_bytes())
            self.assertEqual(int(audit["occupancy"]["start_us"]), start)
            self.assertEqual(bundle["schema_version"], 14)
            self.assertNotIn("width_filter", bundle["cameras"][0])
            self.assertEqual(bundle["cameras"][0]["regions"][0]["queue"]["hold_ms"], 480)


if __name__ == "__main__":
    unittest.main()
