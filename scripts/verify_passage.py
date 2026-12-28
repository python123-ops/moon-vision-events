"""Replay passage or width-filter changes on the same full-frame detections and queue regions."""

import argparse
import json
import shutil
import subprocess
import tempfile
from pathlib import Path
from zipfile import BadZipFile, ZipFile

import gram
import gram_live as live
import verify_crossings as crossings
import verify_holdout as holdout
import verify_night as ua
import verify_queue as queue


GROUPS = {"development": holdout.SEQUENCES | holdout.ADDITIONAL,
          "additional": holdout.VALIDATION, "night": ua.LABELS}
WIDTH_PAIRS = {"MVI_40863": "MVI_40864", "MVI_40742": "MVI_40743"}


def width_sources():
    return {name: source for source, target in WIDTH_PAIRS.items() for name in (source, target)}


def crossing_modes(parser, default):
    parser.set_defaults(base=default)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--opening", dest="base", action="store_const", const=15,
                       help="compare schemas 15 and 16")
    for flag, base in (("--settled", 16), ("--departure", 17)):
        modes.add_argument(flag, dest="base", action="store_const", const=base,
                           help=f"compare schemas {base} and {base + 1} against the archived schema {base} results")
    return modes


def read_baseline(path, detector, version, *, endpoints=False, **settings):
    reference = crossings.read_json(path)
    schema = {"schema": version} if endpoints else {"baseline_schema": version - 1, "candidate_schema": version}
    expected = {"detector": detector, "model_sha256": holdout.MODEL_DIGESTS[detector], "hold_ms": queue.HOLD_MS,
                "crossing_limits": holdout.LIMITS, "occupancy_limits": live.OCCUPANCY_LIMITS, **schema, **settings}
    if any(reference[k] != v for k, v in expected.items()):
        raise ValueError(f"unexpected schema {version} baseline in {path.name}")
    return reference


def load_reference(args, root, suffix):
    # At 80 ms between frames the high-rate path in schema 15 cannot run.
    version = 14 if args.base == 15 else args.base
    series = {13: "width", 14: "refine"}.get(version, "passage")
    reference = read_baseline(root / f"{series}-{suffix}-v{version}.json", args.detector, version, stride=holdout.STRIDE)
    scenes = {name for names in GROUPS.values() for name in names}
    if set(reference["scenes"]) != scenes:
        raise ValueError(f"unexpected schema {version} baseline")
    if args.base >= 13 and (reference["width_sources"] != width_sources()
                            or set(reference["width_fits"]) != set(WIDTH_PAIRS)):
        raise ValueError("unexpected width calibration sources")
    return reference


def validate_fit(fit, name, work):
    if (fit["kind"] != "camera.width_fit" or fit["camera_id"] != name.lower()
            or fit["source_sha256"] != live.sha256(work / ua.ANNOTATIONS_FILE)
            or fit["width_filter"]["horizon_y"] != 0 or not 0 < fit["width_filter"]["min_width_at_bottom"] <= 1):
        raise ValueError(f"invalid width profile for {name}")


def fit_widths(args, archive, work):
    fits = {}
    for name in WIDTH_PAIRS:
        if name in ua.LABELS:
            ua.reference_data(ua.read_labels(archive, name), name, args.exe, work, holdout.STRIDE)
        else:
            holdout.annotations(archive, name, holdout.VALIDATION[name], args.exe, work)
        proc = subprocess.run([args.exe, "fit-width", work / ua.ANNOTATIONS_FILE], capture_output=True)
        if proc.returncode:
            raise ValueError(proc.stderr.decode(errors="replace"))
        fits[name] = json.loads(proc.stdout)
        validate_fit(fits[name], name, work)
    return fits


def night_input(args, archive, work, name, source, *, stride=holdout.STRIDE):
    tree = ua.read_labels(archive, name)
    labels, _, ignored = ua.reference_data(tree, name, args.exe, work, stride)
    count = source["annotated_frames"]
    if (len(labels["occupancy"]) != count - 1 or len(labels["crossings"]) != source["reference_crossings"]
            or len(ignored) != source["ignored_regions"]):
        raise ValueError(f"night labels changed for {name}")
    digest = holdout.MODEL_DIGESTS[args.detector]
    raw = args.night_recordings / ua.recording_name(name, args.detector)
    metadata = {"images_sha256": source["images_sha256"],
                "detections_sha256": source["detections_sha256"][args.detector]}
    groups = ua.read_recording(raw, name, digest, count, metadata)
    recording = work / "night.ndjson"
    with recording.open("w", encoding="utf-8", newline="\n") as output:
        # Masks apply only to queue occupancy, never to line evidence.
        ua.resample(output, name, groups, digest, stride, [])
    return recording, labels["occupancy"], labels["crossings"], ignored


def replay(args, work, name, recording, occupancy, truth, ignored, *, width_filter=None, stride=holdout.STRIDE):
    bundle = gram.bundle_for(holdout.MODEL_DIGESTS[args.detector], 0.1, camera=name.lower())
    masks = [[l / ua.WIDTH, t / ua.HEIGHT, r / ua.WIDTH, b / ua.HEIGHT] for l, t, r, b in ignored]
    bundle["cameras"][0]["regions"][0]["queue"] = {"hold_ms": queue.HOLD_MS, "exclude_centers_xyxy": masks}
    candidate = work / f"{name}-bundle.json"
    for version, path in ((args.base, work / "base.json"), (args.base + 1, candidate)):
        if version >= 13 and width_filter is not None:
            bundle["cameras"][0]["width_filter"] = width_filter
        gram.write_json(path, bundle | {"schema_version": version})
    gram.write_json(work / "occupancy.json", occupancy)
    gram.write_json(work / "truth.json", truth)
    report = holdout.run_audit(args.exe, work / "base.json", candidate, recording,
                               work / "truth.json" if truth else "--no-crossings", work / "occupancy.json")
    area = report["occupancy"]
    region, = area["regions"]
    if (report["frames"] != len(occupancy) // stride + 1
            or report["baseline_gap_count"] or report["candidate_gap_count"]
            or report["baseline_bundle_id"] == report["candidate_bundle_id"]
            or report["negative_control"] != (not truth)
            or area["camera_id"] != name.lower() or area["session_id"] != name.lower()
            or ((args.base != 12 or width_filter is None) and region["baseline"] != region["candidate"])
            or any(report[k] != v for k, v in holdout.LIMITS.items())
            or any(area[k] != v for k, v in live.OCCUPANCY_LIMITS.items())):
        raise ValueError(f"timeline, limits or queue results changed for {name}")
    if args.base >= 12:
        baseline_filter = width_filter if args.base >= 13 else None
        if report.get("width_filters") != {"baseline": baseline_filter, "candidate": width_filter}:
            raise ValueError(f"camera width policy changed for {name}")
        rejected = report["width_rejected"]
        count = rejected["candidate"]
        if (rejected["baseline"] != (count if args.base >= 13 else "0")
                or not isinstance(count, str) or not count.isdecimal()
                or count != str(int(count)) or int(count) > 128 * report["frames"]):
            raise ValueError(f"invalid rejected counts for {name}")
        if width_filter is None and count != "0":
            raise ValueError(f"unfiltered control changed for {name}")
        if args.base == 12 and width_filter is None and (
                report["baseline"] != report["candidate"]
                or report["baseline_confirmation_delay_us"] != report["candidate_confirmation_delay_us"]):
            raise ValueError(f"unfiltered control changed for {name}")
    return report


def occupancy(region, side):
    sample = region[side]
    result = {"occupancy": sample}
    live.apply_occupancy_limits({"results": {side: result}})
    return {"passed": result["occupancy_limits_met"], "failed_checks": result["failed_occupancy_metrics"],
            **{k: int(sample[k]) for k in ("observed_us", "false_positive_us", "false_negative_us")}}


def score(report, side, area):
    values = report[side]["score"]
    absolute = (values["fp"] == 0 if report["negative_control"] else
                values["f1"] >= report["minimum_f1"] and values["count_wape"] <= report["maximum_count_wape"])
    p95 = report[f"{side}_confirmation_delay_us"]["p95"]
    return {"bundle_id": report[f"{side}_bundle_id"],
            **{k: values.get(k) for k in ("tp", "fp", "fn_count", "f1", "count_wape")},
            "confirmation_p95_us": int(p95) if p95 is not None else None,
            "crossings_absolute": absolute, "joint_absolute": absolute and area["passed"]}


def at_fixed_rate(pinned, bundle_id):
    """Keep the v14 measurements and compare v15 with its own configuration ID."""
    if holdout.STRIDE != 2 or ua.FPS != 25 or pinned["candidate"]["bundle_id"] == bundle_id:
        raise ValueError("expected a distinct bundle on the frozen 12.5 fps timeline")
    return pinned | {"candidate": pinned["candidate"] | {"bundle_id": bundle_id}}


def evaluate(args, work, group, name, inputs, expected, *, pinned_day=None, pinned=None, profile=None,
             stride=holdout.STRIDE):
    recording, _, _, ignored = inputs
    digest = live.sha256(recording)
    if pinned_day:
        full, frozen = pinned_day
        if digest != full["recording_sha256"] or digest != frozen["recording_sha256"]:
            raise ValueError(f"detection digest mismatch for {name}")
    report = replay(args, work, name, *inputs, width_filter=profile, stride=stride)
    if (args.base == 11 and report["baseline"]["score"] != expected) or live.sha256(recording) != digest:
        raise ValueError(f"crossing baseline or recording changed for {name}")
    region, = report["occupancy"]["regions"]
    old = region["baseline"]
    original, current = occupancy(region, "baseline"), occupancy(region, "candidate")
    before = score(report, "baseline", original)
    if pinned_day and args.base == 11:
        # The older audit measured regression against motion. Compare the absolute metrics here.
        queue_result = frozen["results"]["queue"]
        if (before["bundle_id"] != queue_result["bundle_id"] or len(ignored) != frozen["mask_count"]
                or any(old[k] != queue_result[k] for k in ("false_positive_us", "false_negative_us",
                                                           "error_fraction", "window_mae"))
                or before["crossings_absolute"] != frozen["crossings_passed"]
                or old["observed_us"] != frozen["observed_us"]
                or report["data_fingerprint"] != full["v10"]["data_fingerprint"]
                or report["baseline_confirmation_delay_us"] != full["v10"]["confirmation_delay_us"]):
            raise ValueError(f"queue baseline or timeline changed for {name}")
    row = {"group": group, "recording_sha256": digest, "mask_count": len(ignored),
           **{k: report[k] for k in ("frames", "data_fingerprint", "overall_regression", "crossings_passed", "passed")},
           "baseline": before, "candidate": score(report, "candidate", current),
           **{k: len(report["reference_changes"][k]) for k in ("recovered", "lost")},
           "occupancy": current | {"passed": region["passed"], "failed_checks": region["failed_checks"]}}
    if args.base >= 12:
        fields = ("group", "frames", "mask_count", "recording_sha256", "data_fingerprint")
        if args.base == 15 and stride == 2:
            pinned = at_fixed_rate(pinned, before["bundle_id"])
        if args.base == 14 and stride == 1:
            # The archived v14 metrics only apply to stride 2. Keep the exact same camera bundle at 25 fps.
            if before["bundle_id"] != pinned["candidate"]["bundle_id"] or len(ignored) != pinned["mask_count"]:
                raise ValueError(f"schema 14 camera changed for {name}")
        elif (before != pinned["candidate"] or original != pinned["occupancy"]
              or (args.base >= 16 and row["occupancy"] != original)
              or any(row[k] != pinned[k] for k in fields)
              or (args.base >= 13 and report["width_rejected"]["baseline"] != str(pinned["width_rejected"]))):
            raise ValueError(f"schema {args.base} baseline changed for {name}")
        row.update(baseline_occupancy=original, width_rejected=int(report["width_rejected"]["candidate"]))
    gram.write_json(work / f"{name}.json", report)
    return row


def summarize(exe, work, scenes, names):
    paths = [work / f"{name}.json" for name in names]
    proc = subprocess.run([exe, "summarize", *paths], capture_output=True)
    if proc.returncode not in (0, 3):
        raise ValueError(proc.stderr.decode(errors="replace"))
    totals = json.loads(proc.stdout)
    if totals["passed"] != (proc.returncode == 0) or totals["total"] != len(names):
        raise ValueError("native summary status mismatch")
    del totals["cameras"]
    rows = [scenes[name] for name in names]
    for side in ("baseline", "candidate"):
        for key in ("crossings_absolute", "joint_absolute"):
            if totals[side][key] != sum(row[side][key] for row in rows):
                raise ValueError(f"native summary disagrees with {side} {key}")
    for key in ("recovered", "lost"):
        if totals["transitions"][key] != sum(row[key] for row in rows):
            raise ValueError(f"native summary disagrees with {key} events")
    for key in ("false_positive_us", "false_negative_us"):
        totals[key] = sum(row["occupancy"][key] for row in rows)
    totals["regressed_scenes"] = [name for name in names if scenes[name]["overall_regression"]]
    return totals


def run(args):
    suffix = args.detector.split("-")[-1]
    root = crossings.ROOT / "verification"
    day = crossings.read_json(root / ("holdout-v10.json" if suffix == "tiny" else "holdout-s-v10.json"))
    prior = crossings.read_json(root / f"queue-{suffix}-v11.json")
    night = crossings.read_json(root / "night-v10.json")
    digest = holdout.MODEL_DIGESTS[args.detector]
    if (day["model_sha256"] != digest or prior["model_sha256"] != digest
            or night["model_sha256"][args.detector] != digest or prior["hold_ms"]["queue"] != queue.HOLD_MS
            or day["protocol_sha256"] != holdout.V10_PROTOCOLS[args.detector]
            or any(day[k] != list(GROUPS[k]) for k in ("development", "additional"))):
        raise ValueError("unexpected detector, scene list or queue protocol")
    selected, = [row for row in night["results"] if row["scope"] == "full" and row["stride"] == holdout.STRIDE]
    path = args.archive / "ua-test-xml.zip" if args.archive.is_dir() else args.archive
    with ZipFile(path) as archive, tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        ua.validate_split(archive)
        base = args.base
        scenes, options, profiles = {}, {}, {}
        if base >= 12:
            reference = load_reference(args, root, suffix)
            profiles = width_sources()
            # Keep schema 13's calibration fixed when only the crossing algorithm changes.
            fits = reference["width_fits"] if base >= 13 else fit_widths(args, archive, work)
            options = {"width_fits": fits, "width_sources": profiles}
        for group, names in GROUPS.items():
            for name, spec in names.items():
                pinned_day = None
                if group == "night":
                    inputs = night_input(args, archive, work, name, night["sources"][name])
                    expected = selected[args.detector]["cameras"][name.lower()]
                else:
                    full = day["scenes"][name]["full_frame"]
                    recording = args.review_dir / f"{name}-detections.ndjson"
                    labels, truth, _, ignored, _ = holdout.annotations(archive, name, spec, args.exe, work)
                    inputs = recording, labels, truth, ignored
                    pinned_day = full, prior["scenes"][name]
                    expected = full["v10"]["crossings"]
                if base >= 13 and name in WIDTH_PAIRS:
                    validate_fit(fits[name], name, work)
                scenes[name] = evaluate(args, work, group, name, inputs, expected, pinned_day=pinned_day,
                                        pinned=reference["scenes"][name] if base >= 12 else None,
                                        profile=fits[profiles[name]]["width_filter"] if name in profiles else None)
        summary = {group: summarize(args.exe, work, scenes, names) for group, names in GROUPS.items()}
        if args.audit_dir:
            args.audit_dir.mkdir(parents=True, exist_ok=True)
            for name in scenes:
                shutil.copyfile(work / f"{name}.json", args.audit_dir / f"{name}.json")
                if base >= 12:
                    shutil.copyfile(work / f"{name}-bundle.json", args.audit_dir / f"{name}-bundle.json")
    return {"detector": args.detector, "model_sha256": digest, "stride": holdout.STRIDE, "hold_ms": queue.HOLD_MS,
            "baseline_schema": base, "candidate_schema": base + 1, **options, "crossing_limits": holdout.LIMITS,
            "occupancy_limits": live.OCCUPANCY_LIMITS, "summary": summary, "scenes": scenes,
            "passed": all(row["passed"] for row in summary.values())}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = crossing_modes(parser, 11)
    modes.add_argument("--width", dest="base", action="store_const", const=12,
                       help="compare schemas 12 and 13 with two frozen camera pairs")
    modes.add_argument("--refine", dest="base", action="store_const", const=13,
                       help="compare schemas 13 and 14 without changing camera filters or occupancy")
    parser.add_argument("--archive", required=True, type=Path, help="UA-DETRAC original ZIP, test XML ZIP or directory")
    parser.add_argument("--review-dir", required=True, type=Path, help="schema 10 holdout review export")
    parser.add_argument("--night-recordings", required=True, type=Path, help="original verify_night recordings")
    parser.add_argument("--detector", required=True, choices=tuple(holdout.MODEL_DIGESTS))
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--audit-dir", type=Path, help="export native audits for the workbench")
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    try:
        result = run(args)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.output.parent) as temp:
            staged = Path(temp) / "report.json"
            gram.write_json(staged, result)
            staged.replace(args.output)
    except (OSError, RuntimeError, KeyError, TypeError, ValueError, BadZipFile, ua.ET.ParseError) as error:
        parser.error(str(error))
    print(json.dumps(result["summary"], indent=2))
    return 0 if result["passed"] else 3


if __name__ == "__main__":
    raise SystemExit(main())
