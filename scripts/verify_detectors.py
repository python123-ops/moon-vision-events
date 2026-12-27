"""Compare GRAM road detections with YOLOX on the same source frames and crossing rules."""

import argparse
import collections
import csv
import hashlib
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from zipfile import BadZipFile, ZipFile

import gram
import gram_live
import verify_crossings as crossings
from roi import DetectionMask


ARCHIVES = {
    "M-30": "58b0c0a817b002138a6a22608f78e3701e0228c307a8f6bcc957e59290df3fb0",
    "M-30-HD": "7819e26b5342c43fdf7a5ced1e01b099b859d5bd0cc01f204e4ab16528dbe547",
}
DETECTORS = ("yolox-tiny", "yolox-s")
STRIDES = (6, 3, 1)
DEFAULT_SCHEMA = 6


def check_digest(path, expected):
    if gram_live.sha256(path) != expected:
        raise ValueError(f"unexpected checksum for {path.name}")


def check_evidence(changes, images, fps):
    """Validate frame numbers against the exact timeline replayed by the two detectors."""
    for category in ("lost", "recovered", "candidate_unmatched", "baseline_unmatched"):
        for change in changes[category]:
            evidence = change.get("evidence")
            if evidence is None:
                continue
            start, end = evidence["evidence_from_seq"], evidence["evidence_to_seq"]
            if not 1 <= evidence["segment_first_seq"] <= start < end <= len(images):
                raise ValueError("invalid evidence sequence")
            begin_us = gram.frame_time_us(images[start - 1]["id"] - 1, fps)
            end_us = gram.frame_time_us(images[end - 1]["id"] - 1, fps)
            if not begin_us <= int(change["observed"]["pts_us"]) <= end_us:
                raise ValueError("observed crossing outside its evidence interval")


def intersection_over_union(a, b):
    width = max(0, min(a[2], b[2]) - max(a[0], b[0]))
    height = max(0, min(a[3], b[3]) - max(a[1], b[1]))
    intersection = width * height
    area = (a[2] - a[0]) * (a[3] - a[1]) + (b[2] - b[0]) * (b[3] - b[1])
    return intersection / (area - intersection)


REVIEW_FIELDS = (
    "case", "category", "direction", "reference_us", "observed_us", "nearest_image",
    "first_evidence_image", "confirmation_image", "event_id", "track_id", "confirmation_best_iou",
    "confirmation_inside_roi",
)


def review_rows(name, report, sampled, fps, manual, mask=None):
    """Map one-based sample sequences back to the original JPEG indices."""
    changes = report["reference_changes"]
    lost = collections.Counter((c["reference"]["direction"], c["reference"]["pts_us"]) for c in changes["lost"])
    for category in ("lost", "recovered", "candidate_unmatched", "baseline_unmatched", "missed_by_both"):
        if category == "missed_by_both":
            items = ({"reference": label} for label in report["candidate"]["missing"])
        else:
            items = changes[category]
        for item in items:
            ref, observed = item.get("reference", {}), item.get("observed", {})
            event = ref or observed
            if category == "missed_by_both":
                key = (ref["direction"], ref["pts_us"])
                if lost[key]:
                    lost[key] -= 1
                    continue
            row = {"case": name, "category": category, "direction": event["direction"],
                   "reference_us": ref.get("pts_us"), "observed_us": observed.get("pts_us"),
                   "nearest_image": round(int(event["pts_us"]) * fps / 1_000_000) + 1}
            evidence = item.get("evidence")
            if evidence is not None:
                first = sampled[evidence["evidence_from_seq"] - 1]["id"]
                last = sampled[evidence["evidence_to_seq"] - 1]["id"]
                box = evidence["confirmation_xyxy"]
                if mask is not None:
                    row["confirmation_inside_roi"] = mask.contains(box)
                iou = max((intersection_over_union(box, label["xyxy"]) for label in manual.get(last, [])), default=0)
                row.update(first_evidence_image=first, confirmation_image=last, event_id=evidence["event_id"],
                           track_id=evidence["track_id"], confirmation_best_iou=iou)
            yield row


@dataclass
class RoadSource:
    scene: str
    images: list
    truth: list
    supplied: dict
    digest: str
    manual: dict
    mask: DetectionMask

    @classmethod
    def load(cls, archive, scene):
        truth, images, annotations, _ = gram.ground_truth(archive, 1, scene=scene)
        mask = DetectionMask.decode(archive.read(f"GRAM-RTMv4/ROI/{scene}-map.jpg"))
        mask.check_size(images[0]["width"], images[0]["height"])
        data = archive.read(f"GRAM-RTMv4/Results/Detection/{scene}/detection_results.txt")
        return cls(scene, images, truth, crossings.supplied_boxes(data, scene),
                   hashlib.sha256(data).hexdigest(), gram_live.manual_boxes(annotations), mask)


def compare_sample(exe, dest, scratch, source, recording, review, *, detector, model, stride, restrict,
                   schema=DEFAULT_SCHEMA):
    sampled = source.images[::stride]
    scene, mask = source.scene, source.mask
    camera = scene.lower()
    scope = "roi" if restrict else "full"
    name = f"{camera}-{detector}-{scope}-stride{stride}"
    before, after = scratch / "supplied.ndjson", scratch / "candidate.ndjson"
    settings = {"camera": camera, "collect_predictions": False, "fps": gram.SOURCE_FPS[scene]}
    baseline = (source.supplied[item["id"]] for item in sampled)
    candidate = gram.cached_detections(recording, sampled, model, scene=scene)
    if restrict:
        baseline = map(mask.select, baseline)
        candidate = map(mask.select, candidate)
    gram.write_detection_frames(sampled, baseline, source.digest, before, **settings)
    gram.write_detection_frames(sampled, candidate, model, after, **settings)
    config = gram.bundle_for(source.digest, 0.1, camera=camera) | {"schema_version": schema}
    report = crossings.run_comparison(exe, scratch, name, config, config | {"model_sha256": model},
                                      before, after, source.truth, len(sampled))
    if report["candidate_gap_count"]:
        raise ValueError(f"unexpected gap in {name}")
    changes = report["reference_changes"]
    check_evidence(changes, sampled, gram.SOURCE_FPS[scene])
    gram.write_json(dest / f"{name}-compare.json", report)
    unmatched = {"iou_at_least_half": 0, "iou_below_half": 0, "ambiguous": 0, "outside_roi": 0}
    for item in review_rows(name, report, sampled, gram.SOURCE_FPS[scene], source.manual, mask):
        review.writerow(item)
        if item["category"] == "candidate_unmatched":
            if item.get("confirmation_inside_roi") is False:
                unmatched["outside_roi"] += 1
            overlap = item.get("confirmation_best_iou")
            if overlap is None:
                unmatched["ambiguous"] += 1
            elif overlap >= 0.5:
                unmatched["iou_at_least_half"] += 1
            else:
                unmatched["iou_below_half"] += 1
    return {
        "case": name, "scope": scope, "frames": len(sampled), "fps": gram.SOURCE_FPS[scene] // stride,
        "references": len(source.truth),
        "timeline_sha256": report["data_fingerprint"],
        "baseline_bundle_id": report["baseline_bundle_id"], "candidate_bundle_id": report["candidate_bundle_id"],
        "supplied_sha256": gram_live.sha256(before), "candidate_sha256": gram_live.sha256(after),
        "supplied": crossings.score_summary(report, "baseline"),
        "candidate": crossings.score_summary(report, "candidate"),
        "recovered": len(changes["recovered"]), "lost": len(changes["lost"]),
        "matched_by_both": changes["matched_by_both"], "missed_by_both": changes["missed_by_both"],
        "unmatched_confirmation_boxes": unmatched,
        "absolute_limits_met": report["absolute_limits_met"],
        "regression": bool(report["overall_regression"] or report["regressed_scenes"]), "passed": report["passed"],
    }


def evaluate(args, dest, scratch):
    labels = args.data / "gram-labels.zip"
    check_digest(labels, gram.DATASET_SHA256)
    pinned = crossings.read_json(crossings.ROOT / "verification/high-rate.json")["offline_urban1"]
    models = {key: pinned[key]["model_sha256"] for key in args.detectors}
    protocol = {
        "dataset": "https://gram.web.uah.es/data/datasets/rtm/index.html",
        "labels_sha256": gram.DATASET_SHA256, "bundle_schema": args.bundle_schema, "model_sha256": models,
        "minimum_score": 0.1, "stable_frames": 2, "limits": crossings.LIMITS,
        "line": gram.bundle_for(gram.DATASET_SHA256, 0.1)["cameras"][0]["lines"][0],
        "strides": STRIDES, "scenes": {},
        "roi": "Before tracking, keep only boxes centred on nonblack pixels in the supplied scene map.",
    }
    results = []
    with ZipFile(labels) as archive, (dest / "review.csv").open("w", encoding="utf-8", newline="") as stream:
        review = csv.DictWriter(stream, fieldnames=REVIEW_FIELDS)
        review.writeheader()
        for scene in args.scenes:
            camera = scene.lower()
            images_zip = args.data / f"{camera}.zip"
            if not args.reuse_recordings:
                check_digest(images_zip, ARCHIVES[scene])
            source = RoadSource.load(archive, scene)
            protocol["scenes"][scene] = {
                "source_fps": gram.SOURCE_FPS[scene], "source_frames": len(source.images),
                "roi_sha256": source.mask.digest,
                "expected_image_zip_sha256": ARCHIVES[scene], "supplied_file_sha256": source.digest,
            }
            for detector, model in models.items():
                name = f"{camera}-{detector}.ndjson"
                if args.reuse_recordings:
                    recording = args.reuse_recordings / name
                else:
                    recording = dest / name
                    weights = args.data / (detector.replace("-", "_") + ".onnx")
                    check_digest(weights, model)
                    actual, _ = gram.infer_images(images_zip, weights, source.images, recording, detector,
                                                  args.workers, args.threads, scene=scene, collect_predictions=False)
                    if actual != model:
                        raise ValueError(f"model changed during inference for {name}")
                for stride in STRIDES:
                    for restrict in (False, True):
                        row = compare_sample(args.exe, dest, scratch, source, recording, review, detector=detector,
                                             model=model, stride=stride, restrict=restrict,
                                             schema=args.bundle_schema)
                        if restrict and row["timeline_sha256"] != results[-1]["timeline_sha256"]:
                            raise ValueError("mask changed the source timeline")
                        results.append(row)
                        print(row["case"], "pass" if row["passed"] else "fail", row["candidate"], flush=True)
    by_scope = {}
    for scope in ("full", "roi"):
        subset = [row for row in results if row["scope"] == scope]
        by_scope[scope] = {"passed_cases": sum(row["passed"] for row in subset), "total_cases": len(subset)}
    return {
        "schema_version": 1, "protocol": protocol,
        "mode": "replay" if args.reuse_recordings else "inference",
        "review_sha256": gram_live.sha256(dest / "review.csv"),
        "passed": all(row["passed"] for row in results), "by_scope": by_scope,
        "passed_cases": sum(row["passed"] for row in results), "total_cases": len(results), "results": results,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("_build/data"))
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--reuse-recordings", type=Path, help="replay full frame-rate detector output")
    parser.add_argument("--bundle-schema", type=int, choices=(6, 7, 8, 9, 10), default=DEFAULT_SCHEMA)
    parser.add_argument("--scenes", nargs="+", choices=ARCHIVES, default=list(ARCHIVES))
    parser.add_argument("--detectors", nargs="+", choices=DETECTORS, default=DETECTORS)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--threads", type=int, default=1)
    args = parser.parse_args()
    if any(len(options) != len(set(options)) for options in (args.scenes, args.detectors)):
        parser.error("do not repeat a scene or detector")
    if not (1 <= args.workers <= 16 and 1 <= args.threads <= 16):
        parser.error("--workers and --threads must be between 1 and 16")
    try:
        args.output.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.output) as staging, tempfile.TemporaryDirectory() as scratch:
            dest = Path(staging)
            report = evaluate(args, dest, Path(scratch))
            gram.write_json(dest / "results.json", report)
            for path in list(dest.iterdir()):
                if path.name != "results.json":
                    path.replace(args.output / path.name)
            (dest / "results.json").replace(args.output / "results.json")
        return 0 if report["passed"] else 3
    except (BadZipFile, KeyError, OSError, TypeError, ValueError, ImportError) as error:
        print(f"detector verification error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
