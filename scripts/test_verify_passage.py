import hashlib
import io
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from zipfile import ZipFile

import verify_passage as suite
from test_verify_night import NAME, scene


EXE = Path("_build/native/release/build/cmd/cmd.exe").resolve()


class PassageChecks(unittest.TestCase):
    def test_negative_controls_require_no_predictions(self):
        report = {"negative_control": True, "candidate_bundle_id": "a" * 64,
                  "candidate_confirmation_delay_us": {"p95": None}, "occupancy": {"passed": True}}
        for fp in (0, 1):
            report["candidate"] = {"score": {"tp": 0, "fp": fp, "fn_count": 0, "f1": 0}}
            score = suite.score(report, "candidate")
            self.assertIsNone(score["count_wape"])
            self.assertEqual(score["joint_absolute"], fp == 0)

    @unittest.skipUnless(EXE.is_file(), "requires a native release build")
    def test_night_queue_masks_preserve_line_evidence_and_failed_audits(self):
        ua = suite.ua
        tree = scene([[(1, 400, y)] for y in range(290, 391, 5)])
        detector = "yolox-tiny"
        raw = ET.tostring(tree)
        with tempfile.TemporaryDirectory() as temp, ZipFile(io.BytesIO(), "w") as archive, \
                patch.dict(ua.LABELS, {NAME: hashlib.sha256(raw).hexdigest()}):
            work = Path(temp)
            args = SimpleNamespace(exe=EXE, detector=detector, night_recordings=work)
            archive.writestr(f"{ua.TEST_XML}/{NAME}.xml", raw)
            _, groups, _ = ua.annotations(tree, NAME, EXE, work)
            source = work / ua.recording_name(NAME, detector)
            with source.open("w", encoding="utf-8") as stream:
                ua.resample(stream, NAME, groups, suite.holdout.MODEL_DIGESTS[detector], 1, [])
            meta = {"annotated_frames": len(groups), "reference_crossings": 1, "ignored_regions": 1,
                    "images_sha256": ua.IMAGE_DIGESTS[NAME], "detections_sha256": {detector: suite.live.sha256(source)}}
            inputs = suite.night_input(args, archive, work, NAME, meta)
            report = suite.replay(args, work, NAME, *inputs)
            self.assertEqual(report["frames"], 11)
            self.assertTrue(report["crossings_passed"])
            self.assertFalse(report["passed"])
            self.assertNotEqual(report["baseline_bundle_id"], report["candidate_bundle_id"])
            row = suite.evaluate(args, work, "night", NAME, inputs, report["baseline"]["score"])
            totals = suite.summarize(EXE, work, {NAME: row}, [NAME])
            self.assertFalse(totals["passed"])
            self.assertGreater(totals["false_negative_us"], 0)
            for side in ("baseline", "candidate"):
                self.assertEqual(totals[side]["tp"], 1)
                self.assertEqual(totals[side]["joint_absolute"], 0)
                self.assertEqual(totals[side]["crossings_absolute"], 1)

            with self.assertRaisesRegex(ValueError, "crossing baseline"):
                suite.evaluate(args, work, "night", NAME, inputs, {})
            with self.assertRaisesRegex(ValueError, "detection digest"):
                suite.evaluate(args, work, "development", NAME, inputs, {}, pinned_day=({"recording_sha256": ""}, {}))
            report["occupancy"]["regions"][0]["candidate"]["observed_us"] = "0"
            with patch.object(suite.holdout, "run_audit", return_value=report), self.assertRaisesRegex(
                    ValueError, "queue results changed"):
                suite.replay(args, work, NAME, *inputs)
            source.write_bytes(b"")
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                suite.night_input(args, archive, work, NAME, meta)


if __name__ == "__main__":
    unittest.main()
