"""Measure the cost and effect of observing each labelled interval's actual last JPEG."""

import argparse
import hashlib
import json
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from contextlib import nullcontext
from pathlib import Path
from zipfile import BadZipFile, ZipFile

import gram
import gram_live as live
import verify_holdout as holdout
import verify_night as ua
import verify_passage as passage
import verify_unseen as unseen
from verify_rate import rate_changes


def load_model(args):
    digest = holdout.MODEL_DIGESTS[args.detector]
    if live.sha256(args.model) != digest:
        raise ValueError(f"expected the pinned {args.detector} weights")
    try:
        from video import load_detector
    except ImportError as error:
        raise RuntimeError(f"install requirements.txt for endpoint inference ({error})") from error
    side = ua.INPUT_SIDES[args.detector]
    detector = load_detector(args.detector, str(args.model), threads=1, width=side)
    if detector.width != side or detector.digest != digest:
        raise ValueError("unexpected detector input or weights")
    return detector


def observe_end(path, images, name, last, detector):
    """Append at most one observation to the temporary span, never the full capture."""
    previous = json.loads(path.read_bytes().splitlines()[-1])
    sample, remainder = divmod(last - 1, holdout.STRIDE)
    if (previous["pts_us"] != gram.frame_time_us(sample * holdout.STRIDE, ua.FPS)
            or previous["seq"] != sample + 1 or previous["model_sha256"] != detector.digest
            or previous["camera_id"] != name.lower() or previous["session_id"] != name.lower()):
        raise ValueError(f"unexpected last sample for {name} through frame {last}")
    if not remainder:
        return None
    member = f"{ua.IMAGES}/{name}/img{last:05d}.jpg"
    data = images.read(member)
    detections, = gram.infer_jpegs(detector, [(member, data)], 1, ua.WIDTH, ua.HEIGHT)
    if len(detections) > 128 or not all(map(ua.valid_detection, detections)):
        raise ValueError(f"invalid endpoint detections for {name} frame {last}")
    row = {"kind": "frame", "schema_version": 1, "camera_id": name.lower(), "session_id": name.lower(),
           "seq": previous["seq"] + 1, "pts_us": gram.frame_time_us(last - 1, ua.FPS),
           "width": ua.WIDTH, "height": ua.HEIGHT, "model_sha256": detector.digest, "detections": detections}
    payload = (json.dumps(row, separators=(",", ":"), allow_nan=False) + "\n").encode()
    with path.open("ab") as stream:
        stream.write(payload)
    return {"frame": last, "seq": row["seq"], "pts_us": row["pts_us"], "boxes": len(detections),
            "image_sha256": hashlib.sha256(data).hexdigest(), "row_sha256": hashlib.sha256(payload).hexdigest()}


def metrics(report, recording_sha256, side):
    area = report["occupancy"]
    region, = area["regions"]
    sample = region[side]
    occupancy = {key: int(sample[key]) for key in ("labelled_us", "observed_us", "false_positive_us",
                                                   "false_negative_us")}
    occupancy.update({key: sample[key] for key in ("coverage_fraction", "error_fraction", "window_mae")})
    occupancy.update(passed=region["passed"], failed_checks=region["failed_checks"])
    crossings = passage.score(report, side, occupancy)
    # Regression flags belong to the candidate. Check the frozen baseline on its own thresholds.
    candidate = side == "candidate"
    return {"recording_sha256": recording_sha256, "frames": report["frames"],
            "passed": report["passed"] if candidate else crossings["joint_absolute"], "crossings": crossings,
            "crossings_passed": report["crossings_passed"] if candidate else crossings["crossings_absolute"],
            "occupancy": occupancy}


def interval(args, work, name, spec, images, root, rows, span, detector, pinned, fixed=None):
    first, last, count = span
    key = name if len(spec.spans) == 1 else f"{name}_{first}-{last}"
    inputs = unseen.interval_inputs(args.exe, work, root, name, rows, first, last, count)
    path, _, truth, _ = inputs
    original = unseen.evaluate(args, work, key, name, inputs, first, last)
    if fixed is not None:
        unseen.check_interval(args.base, key, original, fixed[key])
    if args.base < 16 and original != pinned[key]:
        raise ValueError(f"original audit differs from the frozen results for {key}")
    before = json.loads((work / f"{key}.json").read_bytes())
    save_inputs = args.audit_dir and "coverage_fraction" in original["occupancy"]["failed_checks"]
    if save_inputs:
        samples = work / "coverage"
        samples.mkdir(exist_ok=True)
        shutil.copyfile(path, samples / f"{key}-before.ndjson")
        shutil.copyfile(work / f"{name}-bundle.json", samples / f"{key}-bundle.json")
        shutil.copyfile(work / "occupancy.json", samples / f"{key}-occupancy.json")
    endpoint = observe_end(path, images, name, last, detector)
    if save_inputs:
        shutil.copyfile(path, samples / f"{key}-after.ndjson")
    # Reuse exactly the same bundles and labels written for the frozen replay.
    after = holdout.run_audit(args.exe, work / "base.json", work / f"{name}-bundle.json", path,
                              work / "truth.json" if truth else "--no-crossings", work / "occupancy.json")
    area = after["occupancy"]
    region, = area["regions"]
    if (after["frames"] != before["frames"] + int(endpoint is not None)
            or after["baseline_gap_count"] or after["candidate_gap_count"]
            or any(after[k] != before[k] for k in ("negative_control", "width_filters", "width_rejected"))
            or any(after[k] != v for k, v in holdout.LIMITS.items())
            or any(area[k] != v for k, v in live.OCCUPANCY_LIMITS.items())
            or any(area[k] != before["occupancy"][k] for k in ("camera_id", "session_id", "start_us", "end_us"))
            or region["baseline"] != region["candidate"] or region["candidate"]["coverage_fraction"] != 1
            or (endpoint is None and after != before)):
        raise ValueError(f"unexpected endpoint replay for {key}")
    gram.write_json(work / "with_endpoint" / f"{key}.json", after)
    changes = rate_changes(before, after)
    digest = live.sha256(path)

    def result(side):
        return {"source": name, "first_frame": first, "last_frame": last, "reference_crossings": count,
                "endpoint": endpoint, "before": metrics(before, original["recording_sha256"], side),
                "after": metrics(after, digest, side), **changes[side]}

    if args.base >= 16 and result("baseline") != pinned[key]:
        raise ValueError(f"schema {args.base} endpoint baseline changed for {key}")
    return key, result("candidate")


def summarize(exe, directory, scenes, phase):
    proc = subprocess.run([exe, "summarize", *(directory / f"{key}.json" for key in scenes)], capture_output=True)
    if proc.returncode not in (0, 3):
        raise RuntimeError(proc.stderr.decode(errors="replace"))
    summary = json.loads(proc.stdout)
    rows = [scene[phase] for scene in scenes.values()]
    if (summary["passed"] != (proc.returncode == 0) or summary["total"] != len(rows)
            or summary["passed_count"] != sum(row["passed"] for row in rows)):
        raise ValueError("inconsistent native summary")
    times = {key: sum(r["occupancy"][key] for r in rows)
             for key in ("observed_us", "labelled_us", "false_positive_us", "false_negative_us")}
    return {"audited_frames": sum(row["frames"] for row in rows), "crossings": summary["candidate"],
            **{k: summary[k] for k in ("total", "crossings_passed", "occupancy_passed", "passed_count", "passed")},
            "sources": len(summary["cameras"]), "sources_passed": sum(c["passed"] for c in summary["cameras"]),
            "occupancy": times | {"coverage_fraction": times["observed_us"] / times["labelled_us"]}}


def run(args):
    unseen.check_sampling(args)
    model = args.detector.split("-")[-1]
    root = passage.crossings.ROOT / "verification"
    fixed = None
    if args.base >= 16:
        # Endpoint archives store per-phase metrics. Bind the original audit to its labelled input as well.
        fixed = unseen.fixed_baseline(args)["scenes"]
        reference = root / f"endpoints-{model}-v{args.base}.json"
        frozen = passage.read_baseline(reference, args.detector, args.base, endpoints=True,
                                       stride=holdout.STRIDE, source_fps=ua.FPS,
                                       input_width=ua.INPUT_SIDES[args.detector])
        if fixed.keys() != frozen["scenes"].keys():
            raise ValueError("endpoint and fixed-rate recording sets differ")
    else:
        reference = root / f"unseen-{model}-v{args.base + 1}.json"
        frozen = json.loads(reference.read_bytes())
    detector = load_model(args)
    archive_path = args.archive / "ua-test-xml.zip" if args.archive.is_dir() else args.archive
    scenes = {}
    with ZipFile(archive_path) as archive, tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        enriched = work / "with_endpoint"
        enriched.mkdir()
        unseen.validate_split(archive)
        for name, spec in unseen.SEQUENCES.items():
            root = unseen.labels(archive, name, spec)
            image_path = args.archive / f"{name}.zip" if args.archive.is_dir() else args.archive
            source = ZipFile(image_path) if args.archive.is_dir() else nullcontext(archive)
            with source as images:
                # Read extra JPEGs from the same handle that verified the source image digest.
                capture = argparse.Namespace(**(vars(args) | {"archive": image_path}))
                rows, _ = unseen.recording(capture, work, images, name, spec, None)
                for span in spec.spans:
                    key, row = interval(args, work, name, spec, images, root, rows, span, detector,
                                        frozen["scenes"], fixed)
                    scenes[key] = row
        if set(scenes) != set(frozen["scenes"]):
            raise ValueError("changed recording set")
        before = summarize(args.exe, work, scenes, "before")
        after = summarize(args.exe, enriched, scenes, "after")
        if args.audit_dir:
            if (work / "coverage").is_dir():
                shutil.copytree(work / "coverage", args.audit_dir / "coverage", dirs_exist_ok=True)
            for directory, phase in ((work, "before"), (enriched, "after")):
                dest = args.audit_dir / phase
                dest.mkdir(parents=True, exist_ok=True)
                for key in scenes:
                    shutil.copyfile(directory / f"{key}.json", dest / f"{key}.json")
    summary = {"before": before, "after": after, "additional_frames": after["audited_frames"] - before["audited_frames"],
               "additional_observed_us": after["occupancy"]["observed_us"] - before["occupancy"]["observed_us"],
               "reference_crossings": sum(row["reference_crossings"] for row in scenes.values()),
               "recovered": sum(row["recovered"] for row in scenes.values()),
               "lost": sum(row["lost"] for row in scenes.values())}
    return {"detector": args.detector, "model_sha256": detector.digest, "input_width": detector.width,
            "source_fps": ua.FPS, "stride": holdout.STRIDE, "hold_ms": passage.queue.HOLD_MS, "schema": args.base + 1,
            "crossing_limits": holdout.LIMITS, "occupancy_limits": live.OCCUPANCY_LIMITS,
            "reference_sha256": live.sha256(reference), "summary": summary, "scenes": scenes, "passed": after["passed"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    passage.crossing_modes(parser, 13)
    parser.add_argument("--archive", type=Path, required=True, help="UA-DETRAC ZIP or split directory")
    parser.add_argument("--detector", choices=tuple(holdout.MODEL_DIGESTS), required=True)
    parser.add_argument("--model", type=Path, required=True, help="pinned ONNX model for the extra JPEGs")
    parser.add_argument("--recordings", type=Path, required=True, help="original verify_unseen detection cache")
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--audit-dir", type=Path, help="export audits and inputs for low-coverage spans")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.output.suffix.lower() != ".json":
        parser.error("--output must be a JSON file")
    try:
        result = run(args)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.output.parent) as temp:
            staged = Path(temp) / "report.json"
            gram.write_json(staged, result)
            staged.replace(args.output)
    except (OSError, RuntimeError, KeyError, TypeError, ValueError, BadZipFile, ET.ParseError) as error:
        parser.error(str(error))
    print(json.dumps(result["summary"], indent=2))
    return 0 if result["passed"] else 3


if __name__ == "__main__":
    raise SystemExit(main())
