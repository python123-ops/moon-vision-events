import json
import tempfile
import unittest
from pathlib import Path

from gram import FRAME_US, cached_detections, write_detection_frames


class DetectionCacheTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.source = self.directory / "source.ndjson"
        self.output = self.directory / "resampled.ndjson"
        self.model = "a" * 64

    def write_source(self, ids):
        images = [{"id": index} for index in ids]
        groups = [[{"xyxy": [10, 9, 25, 20], "score": index / 10, "class_id": 1}] for index in ids]
        write_detection_frames(images, groups, self.model, self.source)

    def test_reuse_keeps_pts_and_resequences_selected_frames(self):
        self.write_source([1, 2, 3, 4])
        wanted = [{"id": 1}, {"id": 3}]
        groups = cached_detections(self.source, wanted, self.model)
        predictions = write_detection_frames(wanted, groups, self.model, self.output)
        records = [json.loads(line) for line in self.output.read_text().splitlines()]
        self.assertEqual([row["seq"] for row in records], [1, 2])
        self.assertEqual([row["pts_us"] for row in records], [0, 2 * FRAME_US])
        self.assertEqual([row["image_id"] for row in predictions], [1, 3])
        self.assertEqual([row["score"] for row in predictions], [0.1, 0.3])

    def test_missing_frame_preserves_preceding_output(self):
        self.write_source([1, 3])
        self.output.write_text("existing recording\n")
        wanted = [{"id": 1}, {"id": 2}]
        groups = cached_detections(self.source, wanted, self.model)
        with self.assertRaisesRegex(ValueError, "cache lacks sampled Urban1 frame 2"):
            write_detection_frames(wanted, groups, self.model, self.output)
        self.assertEqual(self.output.read_text(), "existing recording\n")
        self.assertFalse(list(self.directory.glob("*.part")))

    def test_model_digest_is_checked(self):
        self.write_source([1, 2])
        with self.assertRaisesRegex(ValueError, "invalid cached Urban1 frame on line 1"):
            list(cached_detections(self.source, [{"id": 1}], "b" * 64))
