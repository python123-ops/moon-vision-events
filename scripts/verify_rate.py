"""Compare crossing schemas on the same night detections at 12.5 and 25 fps."""

import argparse
import json
import shutil
import tempfile
from collections import Counter
from pathlib import Path
from zipfile import BadZipFile, ZipFile

import gram
import gram_live as live
import verify_crossings as crossings
import verify_holdout as holdout
import verify_night as ua
import verify_passage as passage
import verify_queue as queue


STRIDES = (2, 1)


def occupancy_stats(area, labels, frames, stride):
    sample = area["regions"][0]["candidate"]
    observed = int(sample["observed_us"])
    if (int(area["start_us"]) != 0 or int(area["end_us"]) != labels[-1]["end_us"]
            or observed != gram.frame_time_us((frames - 1) * stride, ua.FPS) or not observed):
        raise ValueError("unexpected observation interval")
    # With an even frame count the final 40 ms have no closing sample at stride 2.
    reference = sum(max(0, min(row["end_us"], observed) - row["start_us"])
                    for row in labels if row["occupied"])
    occupied = reference - int(sample["false_negative_us"]) + int(sample["false_positive_us"])
    if not 0 <= occupied <= observed:
        raise ValueError("inconsistent occupied duration")
    return {"occupied_us": occupied, "occupied_fraction": occupied / observed,
            "reference_occupied_us": reference, "reference_occupied_fraction": reference / observed,
            **{k: sample[k] for k in ("coverage_fraction", "error_fraction", "window_mae")}}


def rate_changes(slow, fast):
    """Compare the same labelled events across rates, retaining simultaneous crossings."""
    changes = {}
    references = None
    for side in ("baseline", "candidate"):
        if slow[f"{side}_bundle_id"] != fast[f"{side}_bundle_id"]:
            raise ValueError("camera bundle changed between rates")
        missing = []
        for audit in (slow, fast):
            row = audit[side]
            missed = Counter(tuple(sorted(event.items())) for event in row["missing"])
            matched = Counter(tuple(sorted(pair["reference"].items())) for pair in row["matched"])
            if references is None:
                references = missed + matched
            elif missed + matched != references:
                raise ValueError("reference crossings changed between rates")
            missing.append(missed)
        old, new = missing
        recovered, lost = sum((old - new).values()), sum((new - old).values())
        if recovered - lost != fast[side]["score"]["tp"] - slow[side]["score"]["tp"]:
            raise ValueError("reference crossings changed between rates")
        changes[side] = {"recovered": recovered, "lost": lost}
    return changes


def run(args):
    root = crossings.ROOT / "verification"
    suffix = args.detector.split("-")[-1]
    reference = passage.load_reference(args, root, suffix)
    night = crossings.read_json(root / "night-v10.json")
    digest = holdout.MODEL_DIGESTS[args.detector]
    if (night["model_sha256"][args.detector] != digest or set(night["sources"]) != set(ua.LABELS)
            or holdout.STRIDE != 2 or ua.FPS != 25):
        raise ValueError("unexpected night detector, scene list or frame rate")
    profiles = {k: v for k, v in reference["width_sources"].items() if k in ua.LABELS}
    fits = {k: v for k, v in reference["width_fits"].items() if k in profiles.values()}
    if args.base >= 15:
        frozen = passage.read_baseline(root / f"rate-{suffix}-v{args.base}.json", args.detector, args.base,
                                       source_fps=ua.FPS, width_sources=profiles, width_fits=fits)
    sources, changes, scenes, summary = {}, {}, {}, {}
    path = args.archive / "ua-test-xml.zip" if args.archive.is_dir() else args.archive
    with ZipFile(path) as archive, tempfile.TemporaryDirectory() as temp:
        ua.validate_split(archive)
        for stride in STRIDES:
            key = f"stride_{stride}"
            work = Path(temp) / key
            work.mkdir()
            scenes[key] = {}
            if args.base >= 15:
                archived = frozen["scenes"][key]
                if archived.keys() != ua.LABELS.keys():
                    raise ValueError("changed night recording set")
            for name, xml_digest in ua.LABELS.items():
                source = night["sources"][name]
                if source["xml_sha256"] != xml_digest:
                    raise ValueError(f"unexpected XML digest for {name}")
                inputs = passage.night_input(args, archive, work, name, source, stride=stride)
                if name in fits:
                    passage.validate_fit(fits[name], name, work)
                profile = fits[profiles[name]]["width_filter"] if name in profiles else None
                pinned = reference["scenes"][name]
                if args.base >= 15 and stride == 1:
                    previous = archived[name]
                    pinned = previous | {"occupancy": {k: previous["occupancy"][k] for k in pinned["occupancy"]}}
                row = passage.evaluate(args, work, "night", name, inputs, None, pinned=pinned,
                                       profile=profile, stride=stride)
                audit = work / f"{name}.json"
                report = crossings.read_json(audit)
                # replay() requires identical baseline and candidate occupancy at each rate.
                stats = occupancy_stats(report["occupancy"], inputs[1], row["frames"], stride)
                for field in ("occupancy", "baseline_occupancy"):
                    row[field].update(stats)
                row["audit_sha256"] = live.sha256(audit)
                row["recording_fingerprint"] = report["occupancy"]["recording_fingerprint"]
                if args.base >= 15:
                    previous = archived[name]
                    if (row["baseline"] != previous["candidate"] or row["baseline_occupancy"] != previous["occupancy"]
                            or any(row[k] != previous[k] for k in
                                   ("recording_sha256", "recording_fingerprint", "data_fingerprint", "width_rejected"))):
                        raise ValueError(f"schema {args.base} {key} baseline changed for {name}")
                scenes[key][name] = row
                metadata = source | {"detections_sha256": source["detections_sha256"][args.detector],
                                     "annotations_sha256": live.sha256(work / ua.ANNOTATIONS_FILE),
                                     "truth_sha256": live.sha256(work / "truth.json"),
                                     "occupancy_sha256": live.sha256(work / "occupancy.json")}
                if args.base >= 15 and metadata != frozen["sources"][name]:
                    raise ValueError(f"schema {args.base} reference data changed for {name}")
                if stride == 2:
                    sources[name] = metadata
                else:
                    if sources[name] != metadata:
                        raise ValueError(f"reference data changed between rates for {name}")
                    slow = crossings.read_json(Path(temp) / "stride_2" / f"{name}.json")
                    changes[name] = rate_changes(slow, report)
            totals = passage.summarize(args.exe, work, scenes[key], ua.LABELS)
            if stride == 2 and totals["baseline"] != reference["summary"]["night"]["candidate"]:
                raise ValueError(f"schema {args.base} night summary changed")
            summary[key] = {"stride": stride, "fps": ua.FPS / stride, **totals}

        for key in scenes:
            dest = args.audit_dir / key
            dest.mkdir(parents=True, exist_ok=True)
            for name in ua.LABELS:
                shutil.copyfile(Path(temp) / key / f"{name}.json", dest / f"{name}.json")
    return {"detector": args.detector, "model_sha256": digest, "source_fps": ua.FPS, "hold_ms": queue.HOLD_MS,
            "baseline_schema": args.base, "candidate_schema": args.base + 1, "crossing_limits": holdout.LIMITS,
            "occupancy_limits": live.OCCUPANCY_LIMITS, "width_sources": profiles, "width_fits": fits,
            "sources": sources, "summary": summary, "scenes": scenes, "rate_changes": changes,
            "passed": all(row["passed"] for row in summary.values())}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    passage.crossing_modes(parser, 14)
    parser.add_argument("--archive", type=Path, required=True, help="UA-DETRAC ZIP, test XML ZIP or directory")
    parser.add_argument("--night-recordings", type=Path, required=True, help="original 25 fps verify_night recordings")
    parser.add_argument("--detector", required=True, choices=tuple(holdout.MODEL_DIGESTS))
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--audit-dir", type=Path, required=True, help="export one native audit per scene and stride")
    parser.add_argument("--output", type=Path, required=True)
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
