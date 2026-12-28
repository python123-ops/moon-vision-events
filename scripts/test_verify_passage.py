import argparse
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

import verify_passage as suite
from test_verify_night import NAME, scene


EXE = Path("_build/native/release/build/cmd/cmd.exe").resolve()


class PassageChecks(unittest.TestCase):
    def test_crossing_modes_are_exclusive_and_require_their_own_baseline(self):
        parser = argparse.ArgumentParser(exit_on_error=False)
        suite.crossing_modes(parser, 11)
        self.assertEqual(parser.parse_args([]).base, 11)
        self.assertEqual(parser.parse_args(["--opening"]).base, 15)
        with self.assertRaises(argparse.ArgumentError):
            parser.parse_args(["--settled", "--departure"])
        root = suite.crossings.ROOT / "verification"
        for flag, version in (("--settled", 16), ("--departure", 17)):
            with self.assertRaises(argparse.ArgumentError):
                parser.parse_args(["--opening", flag])
            args = parser.parse_args([flag])
            self.assertEqual(args.base, version)
            for suffix in ("tiny", "s"):
                args.detector = f"yolox-{suffix}"
                pinned = suite.load_reference(args, root, suffix)
                self.assertEqual(pinned, json.loads((root / f"passage-{suffix}-v{version}.json").read_bytes()))
                wrong = pinned | {"candidate_schema": version - 1}
                with patch.object(suite.crossings, "read_json", return_value=wrong):
                    with self.assertRaisesRegex(ValueError, f"schema {version} baseline"):
                        suite.load_reference(args, root, suffix)

    def test_refine_requires_the_original_sources_and_scoring_protocol(self):
        args = SimpleNamespace(base=13, detector="yolox-tiny")
        root = suite.crossings.ROOT / "verification"
        reference = suite.load_reference(args, root, "tiny")
        self.assertEqual(len(reference["scenes"]), 22)
        self.assertEqual(len(reference["width_sources"]), 4)
        for change in ({"width_sources": {}}, {"width_fits": {}}, {"scenes": {}},
                       {"crossing_limits": suite.holdout.LIMITS | {"minimum_f1": 0.8}}):
            with self.subTest(change=change), patch.object(suite.crossings, "read_json", return_value=reference | change):
                with self.assertRaisesRegex(ValueError, "unexpected"):
                    suite.load_reference(args, root, "tiny")

    @unittest.skipUnless(EXE.is_file(), "requires a native release build")
    def test_width_example_proposes_an_auditable_camera_or_no_candidate(self):
        tracks = "examples/width-tracks.json"
        base = Path("examples/width-base.json")
        proposal = json.loads(subprocess.check_output([EXE, "fit-width", tracks]))
        self.assertEqual(proposal["eligible_tracks"], 3)
        self.assertAlmostEqual(proposal["min_width_at_line_px"], 12)
        candidate = json.loads(subprocess.check_output([EXE, "fit-width", tracks, base]))
        self.assertEqual(candidate["schema_version"], 13)
        camera = candidate["cameras"][0]
        self.assertEqual(camera["width_filter"], proposal["width_filter"])
        self.assertAlmostEqual(camera["width_filter"]["min_width_at_bottom"], 0.24)
        self.assertEqual(camera["regions"], json.loads(base.read_bytes())["cameras"][0]["regions"])
        missing = subprocess.run([EXE, "fit-width", "examples/annotation.json", base], capture_output=True)
        self.assertEqual(missing.returncode, 3)
        self.assertEqual(missing.stdout, b"")

    def test_negative_controls_require_no_predictions(self):
        report = {"negative_control": True, "candidate_bundle_id": "a" * 64,
                  "candidate_confirmation_delay_us": {"p95": None}, "occupancy": {"passed": True}}
        for fp in (0, 1):
            report["candidate"] = {"score": {"tp": 0, "fp": fp, "fn_count": 0, "f1": 0}}
            score = suite.score(report, "candidate", report["occupancy"])
            self.assertIsNone(score["count_wape"])
            self.assertEqual(score["joint_absolute"], fp == 0)

    @unittest.skipUnless(EXE.is_file(), "requires a native release build")
    def test_fit_uses_only_training_labels(self):
        ua = suite.ua
        raw = ET.tostring(scene([[(1, 200, y), (2, 300, y), (3, 400, y)] for y in range(330, 345, 5)]))
        with tempfile.TemporaryDirectory() as temp, ZipFile(io.BytesIO(), "w") as archive, \
                patch.dict(ua.LABELS, {NAME: hashlib.sha256(raw).hexdigest()}), \
                patch.dict(suite.WIDTH_PAIRS, {NAME: "unavailable"}, clear=True):
            archive.writestr(f"{ua.TEST_XML}/{NAME}.xml", raw)
            fit = suite.fit_widths(SimpleNamespace(exe=EXE), archive, Path(temp))[NAME]
            self.assertEqual(fit["eligible_tracks"], 3)
            self.assertEqual(fit["source_sha256"], suite.live.sha256(Path(temp) / ua.ANNOTATIONS_FILE))
            with self.assertRaisesRegex(ValueError, "invalid width profile"):
                suite.validate_fit(fit | {"source_sha256": "a" * 64}, NAME, Path(temp))

    def check_refinement(self, args, work, inputs, control, filtered, profile):
        args = SimpleNamespace(exe=args.exe, detector=args.detector, base=13)
        for pinned, rule in ((control, None), (filtered, profile)):
            refined = suite.evaluate(args, work, "night", NAME, inputs, None, pinned=pinned, profile=rule)
            self.assertEqual(refined["width_rejected"], pinned["width_rejected"])
            self.assertEqual(refined["occupancy"], pinned["occupancy"])
            before = json.loads((work / "base.json").read_bytes())
            after = json.loads((work / f"{NAME}-bundle.json").read_bytes())
            self.assertEqual(before["schema_version"], 13)
            self.assertEqual(before["cameras"][0].get("width_filter"), rule)
            self.assertEqual(after, before | {"schema_version": 14})
        audit = json.loads((work / f"{NAME}.json").read_bytes())
        with self.assertRaisesRegex(ValueError, "schema 13 baseline"):
            suite.evaluate(args, work, "night", NAME, inputs, None, pinned=filtered | {"width_rejected": 10},
                           profile=profile)
        with patch.object(suite.holdout, "run_audit", return_value=audit):
            audit["width_rejected"]["candidate"] = "10"
            with self.assertRaisesRegex(ValueError, "invalid rejected counts"):
                suite.replay(args, work, NAME, *inputs, width_filter=profile)
            audit["width_rejected"]["candidate"] = "11"
            audit["occupancy"]["regions"][0]["candidate"]["observed_us"] = "0"
            with self.assertRaisesRegex(ValueError, "queue results changed"):
                suite.replay(args, work, NAME, *inputs, width_filter=profile)

    @unittest.skipUnless(EXE.is_file(), "requires a native release build")
    def test_night_queue_masks_preserve_line_evidence_and_failed_audits(self):
        ua = suite.ua
        tree = scene([[(1, 400, y)] for y in range(290, 391, 5)])
        detector = "yolox-tiny"
        raw = ET.tostring(tree)
        with tempfile.TemporaryDirectory() as temp, ZipFile(io.BytesIO(), "w") as archive, \
                patch.dict(ua.LABELS, {NAME: hashlib.sha256(raw).hexdigest()}):
            work = Path(temp)
            args = SimpleNamespace(exe=EXE, detector=detector, night_recordings=work, base=11)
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

            args.base = 12
            control = suite.evaluate(args, work, "night", NAME, inputs, None, pinned=row)
            self.assertEqual(control["width_rejected"], 0)
            self.assertEqual(control["baseline_occupancy"], control["occupancy"])
            profile = {"horizon_y": 0, "min_width_at_bottom": 0.5}
            filtered = suite.evaluate(args, work, "night", NAME, inputs, None, pinned=row, profile=profile)
            self.assertEqual(filtered["width_rejected"], 11)
            self.assertEqual(filtered["lost"], 1)
            self.check_refinement(args, work, inputs, control, filtered, profile)
            with self.assertRaisesRegex(ValueError, "schema 12 baseline"):
                suite.evaluate(args, work, "night", NAME, inputs, None, pinned=row | {"mask_count": 0})
            bad = suite.replay(args, work, NAME, *inputs)
            with patch.object(suite.holdout, "run_audit", return_value=bad), self.assertRaisesRegex(
                    ValueError, "camera width policy changed"):
                suite.replay(args, work, NAME, *inputs, width_filter={"horizon_y": 0, "min_width_at_bottom": 0.5})
            bad["width_rejected"]["candidate"] = "1"
            with patch.object(suite.holdout, "run_audit", return_value=bad), self.assertRaisesRegex(
                    ValueError, "unfiltered control changed"):
                suite.replay(args, work, NAME, *inputs)
            args.base = 11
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
