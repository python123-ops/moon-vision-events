"""Endpoint sampling must preserve identities and never manufacture evidence."""

import hashlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from zipfile import ZipFile

import gram
import verify_endpoints as suite
from test_verify_night import EXE, NAME, scene


class EndpointChecks(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)
        self.detector = SimpleNamespace(digest=suite.holdout.MODEL_DIGESTS["yolox-tiny"])
        self.recording = self.work / "capture.ndjson"
        images = [{"id": n, "width": 960, "height": 540} for n in (1, 3, 5)]
        gram.write_detection_frames(images, [[]] * 3, self.detector.digest, self.recording, camera=NAME.lower(), fps=25)
        self.original = self.recording.read_bytes()
        self.archive = ZipFile(io.BytesIO(), "w")
        self.addCleanup(self.archive.close)
        self.member = f"{suite.ua.IMAGES}/{NAME}/img00006.jpg"
        self.archive.writestr(self.member, b"source frame 6")
        self.args = SimpleNamespace(base=13, exe=EXE, detector="yolox-tiny", audit_dir=self.work / "audits")

    def test_end_uses_new_pixels_and_media_time_with_contiguous_sequence(self):
        detection = {"xyxy": [100, 200, 120, 260], "class_id": 1, "score": 0.8}
        with patch.object(gram, "infer_jpegs", return_value=[[detection]]) as infer:
            endpoint = suite.observe_end(self.recording, self.archive, NAME, 6, self.detector)
        infer.assert_called_once_with(self.detector, [(self.member, b"source frame 6")], 1, 960, 540)
        enriched = self.recording.read_bytes()
        self.assertTrue(enriched.startswith(self.original))
        payload = enriched[len(self.original):]
        last = json.loads(payload)
        self.assertEqual((last["seq"], last["pts_us"], last["detections"]), (4, 200_000, [detection]))
        self.assertEqual(endpoint["frame"], 6)
        self.assertEqual(endpoint["row_sha256"], hashlib.sha256(payload).hexdigest())
        self.assertEqual(endpoint["image_sha256"], hashlib.sha256(b"source frame 6").hexdigest())

    def test_aligned_tail_does_not_decode_or_duplicate_an_observation(self):
        with patch.object(gram, "infer_jpegs") as infer:
            self.assertIsNone(suite.observe_end(self.recording, self.archive, NAME, 5, self.detector))
        infer.assert_not_called()
        self.assertEqual(self.original, self.recording.read_bytes())

    def test_reject_misalignment_missing_image_and_bad_inference_without_appending(self):
        with self.assertRaisesRegex(ValueError, "last sample"):
            suite.observe_end(self.recording, self.archive, NAME, 8, self.detector)
        with ZipFile(io.BytesIO(), "w") as empty, self.assertRaises(KeyError):
            suite.observe_end(self.recording, empty, NAME, 6, self.detector)
        with patch.object(gram, "infer_jpegs", return_value=[[{}]]), self.assertRaisesRegex(ValueError, "endpoint"):
            suite.observe_end(self.recording, self.archive, NAME, 6, self.detector)
        self.assertEqual(self.original, self.recording.read_bytes())

    def test_reject_wrong_weights_before_inference(self):
        self.args.model = self.recording
        with self.assertRaisesRegex(ValueError, "weights"):
            suite.load_model(self.args)

    @unittest.skipUnless(EXE.is_file(), "requires the native CLI")
    def test_native_replay_measures_the_last_40_ms_without_changing_the_label_interval(self):
        root = scene([[]] * 6)
        rows = self.original.splitlines(keepends=True)
        span = (1, 6, 0)
        inputs = suite.unseen.interval_inputs(EXE, self.work, root, NAME, rows, *span)
        previous = suite.unseen.evaluate(self.args, self.work, NAME, NAME, inputs, 1, 6)
        spec = SimpleNamespace(spans=(span,))
        enriched = self.work / "with_endpoint"
        enriched.mkdir()
        args = (self.args, self.work, NAME, spec, self.archive, root, rows, span, self.detector)
        with self.assertRaisesRegex(ValueError, "frozen results"):
            suite.interval(*args, {NAME: previous | {"frames": 4}})
        with patch.object(gram, "infer_jpegs", return_value=[[]]):
            key, result = suite.interval(*args, {NAME: previous})
        saved = self.work / "coverage"
        self.assertEqual((saved / f"{key}-before.ndjson").read_bytes(), self.original)
        self.assertEqual((saved / f"{key}-after.ndjson").read_bytes(), (self.work / "span.ndjson").read_bytes())
        self.assertEqual(json.loads((saved / f"{key}-bundle.json").read_bytes())["schema_version"], 14)
        self.assertEqual(json.loads((saved / f"{key}-occupancy.json").read_bytes())[-1]["end_us"], 200000)
        old = suite.summarize(EXE, self.work, {key: result}, "before")
        new = suite.summarize(EXE, enriched, {key: result}, "after")
        self.assertEqual((old["audited_frames"], new["audited_frames"]), (3, 4))
        self.assertEqual((old["sources_passed"], new["sources_passed"]), (0, 1))
        self.assertEqual((old["occupancy"]["observed_us"], new["occupancy"]["observed_us"]), (160_000, 200_000))
        self.assertEqual((old["occupancy"]["coverage_fraction"], new["occupancy"]["coverage_fraction"]), (0.8, 1))
        self.assertEqual((result["recovered"], result["lost"]), (0, 0))
        self.assertEqual(self.original, self.recording.read_bytes())


if __name__ == "__main__":
    unittest.main()
