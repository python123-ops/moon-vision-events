import hashlib
import io
import json
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from zipfile import ZipFile

import verify_rate as suite
from test_verify_night import EXE, NAME, scene


class RateChecks(unittest.TestCase):
    def test_reference_is_the_frozen_refinement_for_each_detector(self):
        root = suite.crossings.ROOT / "verification"
        for detector in suite.holdout.MODEL_DIGESTS:
            args = SimpleNamespace(base=14, detector=detector)
            reference = suite.passage.load_reference(args, root, detector.split("-")[-1])
            self.assertEqual(reference["candidate_schema"], 14)
            self.assertEqual(reference["summary"]["night"]["total"], len(suite.ua.LABELS))
            self.assertEqual(reference["width_sources"]["MVI_40743"], "MVI_40742")
            with patch.object(suite.crossings, "read_json", return_value=reference | {"stride": 1}):
                with self.assertRaisesRegex(ValueError, "schema 14 baseline"):
                    suite.passage.load_reference(args, root, detector.split("-")[-1])

    def test_reference_occupancy_uses_only_observed_intervals(self):
        labels = [{"start_us": n * 40000, "end_us": (n + 1) * 40000, "occupied": n != 1} for n in range(3)]
        sample = {"observed_us": "80000", "false_positive_us": "4000", "false_negative_us": "8000",
                  "coverage_fraction": 2 / 3, "error_fraction": 0.15, "window_mae": 0.05}
        area = {"start_us": "0", "end_us": "120000", "regions": [{"candidate": sample}]}
        stats = suite.occupancy_stats(area, labels, 2, 2)
        self.assertEqual(stats["reference_occupied_fraction"], 0.5)
        self.assertEqual(stats["occupied_fraction"], 0.45)
        with self.assertRaisesRegex(ValueError, "observation interval"):
            suite.occupancy_stats(area, labels, 4, 1)

    def test_changes_keep_multiplicity_and_distinguish_loss_from_recovery(self):
        def report(times):
            matched = [100, 100, 120, 150]
            for time in times:
                matched.remove(time)
            row = {"missing": [{"pts_us": t, "direction": "left_to_right"} for t in times],
                   "matched": [{"reference": {"pts_us": t, "direction": "left_to_right"}} for t in matched],
                   "score": {"tp": len(matched)}}
            return {"baseline": row, "candidate": row, "baseline_bundle_id": "a", "candidate_bundle_id": "b"}

        slow, fast = report([100, 100, 120]), report([100, 150])
        self.assertEqual(suite.rate_changes(slow, fast)["candidate"], {"recovered": 2, "lost": 1})
        with self.assertRaisesRegex(ValueError, "bundle changed"):
            suite.rate_changes(slow, fast | {"candidate_bundle_id": "c"})
        with patch.dict(fast["candidate"]["matched"][0]["reference"], {"direction": "right_to_left"}):
            with self.assertRaisesRegex(ValueError, "reference crossings changed"):
                suite.rate_changes(slow, fast)
        fast["baseline"]["score"]["tp"] = 1
        with self.assertRaisesRegex(ValueError, "reference crossings changed"):
            suite.rate_changes(slow, fast)

    @unittest.skipUnless(EXE.is_file(), "requires a native release build")
    def test_two_native_rates_preserve_failing_audits_and_reject_drift(self):
        ua, passage = suite.ua, suite.passage
        tree = scene([[(1, 400, y)] for y in range(290, 400, 5)])
        xml = ET.tostring(tree)
        digest = hashlib.sha256(xml).hexdigest()
        detector = "yolox-tiny"
        model = suite.holdout.MODEL_DIGESTS[detector]
        with tempfile.TemporaryDirectory() as temp, patch.dict(ua.LABELS, {NAME: digest}, clear=True):
            work = Path(temp)
            args = SimpleNamespace(exe=EXE, detector=detector, archive=work / "test.zip", night_recordings=work,
                                   audit_dir=work / "audits", output=work / "result.json", base=11)
            _, groups, _ = ua.annotations(tree, NAME, EXE, work)
            recording = work / ua.recording_name(NAME, detector)
            with recording.open("w", encoding="utf-8") as stream:
                ua.resample(stream, NAME, groups, model, 1, [])
            source = {"annotated_frames": len(groups), "reference_crossings": 1, "ignored_regions": 1,
                      "xml_sha256": digest, "images_sha256": ua.IMAGE_DIGESTS[NAME],
                      "detections_sha256": {detector: suite.live.sha256(recording)}}
            with ZipFile(args.archive, "w") as archive:
                archive.writestr(f"{ua.TEST_XML}/{NAME}.xml", xml)
                inputs = passage.night_input(args, archive, work, NAME, source)
            report = passage.replay(args, work, NAME, *inputs)
            row = passage.evaluate(args, work, "night", NAME, inputs, report["baseline"]["score"])
            profile = {"horizon_y": 0, "min_width_at_bottom": 0.5}
            for base in (12, 13):
                args.base = base
                row = passage.evaluate(args, work, "night", NAME, inputs, None, pinned=row, profile=profile)
            fit = {"kind": "camera.width_fit", "camera_id": NAME.lower(), "width_filter": profile,
                   "source_sha256": suite.live.sha256(work / ua.ANNOTATIONS_FILE)}
            reference = {"scenes": {NAME: row}, "width_sources": {NAME: NAME}, "width_fits": {NAME: fit},
                         "summary": {"night": passage.summarize(EXE, work, {NAME: row}, [NAME])}}
            (work / "verification").mkdir()
            suite.gram.write_json(work / "verification/night-v10.json",
                                  {"model_sha256": {detector: model}, "sources": {NAME: source}})
            argv = ["verify_rate.py", "--archive", str(args.archive), "--night-recordings", str(work),
                    "--detector", detector, "--exe", str(EXE), "--audit-dir", str(args.audit_dir),
                    "--output", str(args.output)]
            args.base = 14
            with patch.object(suite.crossings, "ROOT", work), patch.object(ua, "validate_split"), \
                    patch.object(passage, "load_reference", return_value=reference), patch("sys.argv", argv), \
                    patch("sys.stdout", new_callable=io.StringIO):
                self.assertEqual(suite.main(), 3)
                result = suite.crossings.read_json(args.output)
                self.assertFalse(result["passed"])
                self.assertEqual(result["sources"][NAME]["detections_sha256"], suite.live.sha256(recording))
                self.assertEqual(result["scenes"]["stride_2"][NAME]["baseline"], row["candidate"])
                for key, frames in (("stride_2", 11), ("stride_1", 22)):
                    item = result["scenes"][key][NAME]
                    self.assertEqual(item["frames"], frames)
                    self.assertEqual(item["width_rejected"], frames)
                    self.assertEqual(item["occupancy"], item["baseline_occupancy"])
                    audit = args.audit_dir / key / f"{NAME}.json"
                    self.assertEqual(item["audit_sha256"], suite.live.sha256(audit))
                    proc = subprocess.run([EXE, "summarize", audit], capture_output=True)
                    self.assertEqual(proc.returncode, 3)
                    self.assertEqual(json.loads(proc.stdout)["candidate"], result["summary"][key]["candidate"])

                for change in ({"data_fingerprint": "0" * 64}, {"width_rejected": 0},
                               {"occupancy": row["occupancy"] | {"observed_us": 0}}):
                    with self.subTest(change=change), patch.dict(row, change), self.assertRaisesRegex(
                            ValueError, "schema 14 baseline"):
                        suite.run(args)
                with patch.dict(fit, {"source_sha256": "0" * 64}), self.assertRaisesRegex(
                        ValueError, "invalid width profile"):
                    suite.run(args)
                recording.write_bytes(b"")
                with patch("sys.stderr", new_callable=io.StringIO) as errors, self.assertRaises(SystemExit) as failure:
                    suite.main()
                self.assertEqual(failure.exception.code, 2)
                self.assertIn("input digest mismatch", errors.getvalue())
                self.assertEqual(suite.crossings.read_json(args.output), result)


if __name__ == "__main__":
    unittest.main()
