"""Compare queue occupancy against frozen full-frame replays, without running inference again."""

import argparse
import json
import tempfile
from pathlib import Path
from zipfile import BadZipFile, ZipFile

import gram
import gram_live as live
import verify_holdout as holdout


HOLD_MS = 480
HOLD_BY_MODE = {"hold_only": HOLD_MS, "masks_only": 0, "queue_240ms": 240, "queue": HOLD_MS}


def compare(exe, workspace, recording, expected, name, truth, masks, mode, audit_dir):
    config = json.loads((workspace / "presence.json").read_bytes())
    config["schema_version"] = 11
    config["cameras"][0]["regions"][0]["queue"] = {
        "hold_ms": HOLD_BY_MODE[mode],
        "exclude_centers_xyxy": [] if mode == "hold_only" else masks,
    }
    candidate = workspace / "queue.json"
    gram.write_json(candidate, config)
    report = holdout.run_audit(exe, workspace / "motion.json", candidate, recording, truth,
                               workspace / "occupancy.json")
    area = report["occupancy"]
    region, = area["regions"]
    old = expected["v10"]
    if (report["baseline_bundle_id"] != old["bundle_id"] or report["data_fingerprint"] != old["data_fingerprint"]
            or report["frames"] != old["frames"] or report["baseline_gap_count"] or report["candidate_gap_count"]
            or report["baseline"]["score"] != old["crossings"] or report["baseline"] != report["candidate"]
            or report["baseline_confirmation_delay_us"] != report["candidate_confirmation_delay_us"]
            or report["baseline_confirmation_delay_us"] != old["confirmation_delay_us"]
            or report["crossings_passed"] != expected["crossings_passed"]
            or region["baseline"] != old["occupancy"] or region["passed"] != area["passed"]
            or report["passed"] != (report["crossings_passed"] and area["passed"])
            or any(report[key] != value for key, value in holdout.LIMITS.items())
            or any(area[key] != value for key, value in live.OCCUPANCY_LIMITS.items())
            or any(region["baseline"][key] != region["candidate"][key]
                   for key in ("labelled_us", "observed_us", "observed_windows"))):
        raise ValueError(f"baseline, event evidence, timeline or thresholds changed for {name}")
    if audit_dir and mode == "queue":
        audit_dir.mkdir(parents=True, exist_ok=True)
        gram.write_json(audit_dir / f"{name}.json", report)
        gram.write_json(audit_dir / f"{name}-bundle.json", config)
    return compact(report["candidate_bundle_id"], region["candidate"], region["passed"],
                   report["passed"], region["failed_checks"])


def compact(bundle_id, metrics, occupancy_passed, passed, failures):
    return {"bundle_id": bundle_id, **{k: metrics[k] for k in
            ("false_positive_us", "false_negative_us", "error_fraction", "window_mae")},
            "failed_checks": failures, "occupancy_passed": occupancy_passed, "passed": passed}


def evaluate(args, archive, work, reference, name, spec):
    saved = reference["scenes"][name]["full_frame"]
    recording = args.review_dir / f"{name}-detections.ndjson"
    digest = live.sha256(recording)
    if digest != saved["recording_sha256"]:
        raise ValueError(f"detection digest mismatch for {name}")
    occupancy, truth, _, ignored, _ = holdout.annotations(archive, name, spec, args.exe, work)
    w, h = reference["width"], reference["height"]
    masks = [[l / w, t / h, r / w, b / h] for l, t, r, b in ignored]
    gram.write_json(work / "truth.json", truth)
    gram.write_json(work / "occupancy.json", occupancy)
    bundle = live.urban_bundle(reference["model_sha256"], reference["motion"], schema=10)
    bundle["cameras"][0]["id"] = name.lower()
    gram.write_json(work / "motion.json", bundle)
    gram.write_json(work / "presence.json", live.occupancy_controls(bundle)["presence"])
    original = saved["v10"]
    plain = saved["presence_control"]
    results = {
        "motion": compact(original["bundle_id"], original["occupancy"], saved["occupancy_passed"],
                          saved["passed"], saved["failed_occupancy_checks"]),
        "presence": compact(plain["bundle_id"], plain["occupancy"], plain["occupancy_passed"],
                            plain["passed"], plain["failed_checks"]),
    }
    for mode in HOLD_BY_MODE:
        results[mode] = compare(args.exe, work, recording, saved, name,
                                work / "truth.json" if truth else "--no-crossings", masks, mode, args.audit_dir)
    if live.sha256(recording) != digest:
        raise ValueError(f"recording changed during comparison for {name}")
    return {"recording_sha256": digest, "mask_count": len(masks),
            "observed_us": original["occupancy"]["observed_us"], "crossings_passed": saved["crossings_passed"],
            "results": results}


def summarize(scenes, names):
    summary = {}
    for mode in ("motion", "presence", *HOLD_BY_MODE):
        rows = [scenes[name]["results"][mode] for name in names]
        summary[mode] = {k: sum(int(row[k]) for row in rows) for k in
                         ("false_positive_us", "false_negative_us", "occupancy_passed", "passed")}
    return summary


def run(args):
    filename = "holdout-v10.json" if args.detector == "yolox-tiny" else "holdout-s-v10.json"
    reference = json.loads((Path("verification") / filename).read_bytes())
    if (reference["detector"] != args.detector or reference["model_sha256"] != holdout.MODEL_DIGESTS[args.detector]
            or reference["protocol_sha256"] != holdout.V10_PROTOCOLS[args.detector]):
        raise ValueError("unexpected reference model or evaluation protocol")
    if (reference["development"] != list(holdout.SEQUENCES | holdout.ADDITIONAL)
            or reference["additional"] != list(holdout.VALIDATION)
            or (reference["width"], reference["height"]) != (holdout.ua.WIDTH, holdout.ua.HEIGHT)):
        raise ValueError("reference scenes or image dimensions changed")
    collection = holdout.SEQUENCES | holdout.ADDITIONAL | holdout.VALIDATION
    xml = args.archive / "ua-test-xml.zip" if args.archive.is_dir() else args.archive
    with ZipFile(xml) as archive, tempfile.TemporaryDirectory() as workspace:
        scenes = {name: evaluate(args, archive, Path(workspace), reference, name, spec)
                  for name, spec in collection.items()}
    summary = {group: summarize(scenes, reference[group]) for group in ("development", "additional")}
    return {"reference": f"verification/{filename}", "detector": args.detector,
            "model_sha256": reference["model_sha256"], "hold_ms": HOLD_BY_MODE,
            "mask_source": "UA-DETRAC ignored_region rectangles, applied only to occupancy",
            "summary": summary, "scenes": scenes,
            "passed": all(row["results"]["queue"]["passed"] for row in scenes.values())}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, required=True, help="original ZIP, test XML ZIP or directory")
    parser.add_argument("--review-dir", type=Path, required=True, help="verify_holdout.py schema 10 export")
    parser.add_argument("--detector", choices=tuple(holdout.MODEL_DIGESTS), required=True)
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--audit-dir", type=Path, help="save queue candidate bundles and workbench audits")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        report = run(args)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.output.parent) as workspace:
            staged = Path(workspace) / "report.json"
            gram.write_json(staged, report)
            staged.replace(args.output)
    except (OSError, RuntimeError, KeyError, ValueError, BadZipFile) as error:
        parser.error(str(error))
    print(json.dumps(report["summary"], indent=2))
    return 0 if report["passed"] else 3


if __name__ == "__main__":
    raise SystemExit(main())
