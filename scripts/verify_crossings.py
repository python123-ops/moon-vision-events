"""Compare line schemas on identical observations, without changing release limits."""

import argparse
import collections
import hashlib
import json
import math
import subprocess
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace
from zipfile import BadZipFile, ZipFile

import gram
import gram_live


LIMITS = {"minimum_f1": 0.90, "maximum_count_wape": 0.10,
          "event_tolerance_us": 500_000, "max_metric_regression": 0.02}
ROOT = Path(__file__).resolve().parents[1]


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def urban_config(digest):
    return read_json(ROOT / "examples/urban1-v5.json") | {"model_sha256": digest}


def supplied_boxes(data, scene):
    """GRAM's road detectors use uncalibrated positive scores, sometimes above one."""
    width, height, count = gram.scene_dimensions(scene)
    groups = collections.defaultdict(list)
    for raw in data.decode("ascii").splitlines():
        index, *values = raw.split()
        frame = int(index)
        x1, y1, x2, y2, score = map(float, values)
        if (not 1 <= frame <= count or score < 0 or
                not all(map(math.isfinite, (x1, y1, x2, y2, score)))):
            raise ValueError(f"invalid {scene} detection at frame {frame}")
        box = gram.box_clip((x1, y1, x2, y2), width, height)
        if box is None:
            raise ValueError(f"empty {scene} detection at frame {frame}")
        groups[frame].append({"xyxy": box, "score": min(1.0, score), "class_id": 1})
    return groups


def night_clip(recording, dest, model, frame_count):
    expected = {"kind": "frame", "schema_version": 1, "camera_id": "night", "session_id": "night",
                "width": 1920, "height": 1080, "model_sha256": model}
    with recording.open(encoding="utf-8") as source, dest.open("w", encoding="utf-8", newline="\n") as output:
        for index in range(frame_count):
            row = json.loads(source.readline())
            if (any(row.get(key) != value for key, value in expected.items())
                    or row.get("seq") != index + 1 or row.get("pts_us") != index * 200_000):
                raise ValueError(f"unexpected night frame at sample {index + 1}")
            output.write(json.dumps(row, separators=(",", ":"), allow_nan=False) + "\n")


def check_comparison(report, code, frames, references):
    metrics = report["candidate"]["score"]
    meets_limits = (metrics["f1"] >= LIMITS["minimum_f1"] and metrics["count_wape"] is not None
                    and metrics["count_wape"] <= LIMITS["maximum_count_wape"])
    regression = report["overall_regression"] or bool(report["regressed_scenes"])
    if (code not in (0, 3) or report["passed"] != (code == 0)
            or report["absolute_limits_met"] != meets_limits or report["passed"] != (meets_limits and not regression)
            or any(report[key] != value for key, value in LIMITS.items())
            or report["frames"] != frames
            or report["baseline_gap_count"] != report["candidate_gap_count"]
            or report["baseline_bundle_id"] == report["candidate_bundle_id"]):
        raise ValueError("unexpected comparison status, limits, frame count or bundle identity")
    for side in ("baseline", "candidate"):
        score = report[side]["score"]
        if score["tp"] + score["fn_count"] != references:
            raise ValueError("reference count changed during replay")


def score_summary(report, side):
    score = report[side]["score"]
    delay = report[f"{side}_confirmation_delay_us"]["p95"]
    return {key: score[key] for key in ("tp", "fp", "fn_count", "f1", "count_wape")} | {
        "confirmation_p95_us": None if delay is None else int(delay)}


def check_reference_changes(report):
    def key(item):
        event = item["reference"]
        return (event["camera_id"], event["session_id"], event["rule_id"], event["direction"], int(event["pts_us"]))

    before, after = (collections.Counter(map(key, report[side]["matched"])) for side in ("baseline", "candidate"))
    changes = report["reference_changes"]
    for side in ("baseline", "candidate"):
        observed = [row["observed"] for row in changes[f"{side}_unmatched"]]
        if observed != report[side]["added"]:
            raise ValueError("unmatched evidence disagrees with the predictions")
    if (collections.Counter(map(key, changes["lost"])) != before - after
            or collections.Counter(map(key, changes["recovered"])) != after - before
            or changes["matched_by_both"] != sum((before & after).values())
            or changes["missed_by_both"] + len(changes["recovered"]) != report["baseline"]["score"]["fn_count"]):
        raise ValueError("reference changes disagree with the two independent match lists")


def run_comparison(exe, scratch, name, baseline_config, candidate_config, before, after, truth, frames):
    baseline, candidate, labels = (scratch / path for path in ("baseline.json", "candidate.json", "truth.json"))
    gram.write_json(baseline, baseline_config)
    gram.write_json(candidate, candidate_config)
    gram.write_json(labels, truth)
    command = [exe, "compare", baseline, candidate, before, after, labels]
    run = subprocess.run(command, check=False, capture_output=True, text=True)
    if run.returncode not in (0, 3):
        raise ValueError(f"{name} failed with code {run.returncode}: {run.stderr}")
    report = json.loads(run.stdout)
    check_comparison(report, run.returncode, frames, len(truth))
    check_reference_changes(report)
    return report


def compare(args, scratch, name, bundle, recording, truth, frames, *, diagnostic=False):
    before, after = f"v{args.baseline_schema}", f"v{args.candidate_schema}"
    report = run_comparison(args.exe, scratch, name, bundle | {"schema_version": args.baseline_schema},
                            bundle | {"schema_version": args.candidate_schema}, recording, recording, truth, frames)
    if diagnostic:
        report["diagnostic_only"] = True
    gram.write_json(args.output / f"{name}-compare.json", report)
    result = {"case": name, "frames": frames, "references": len(truth),
              "gaps": report["candidate_gap_count"], "timeline_sha256": report["data_fingerprint"],
              f"{before}_bundle_id": report["baseline_bundle_id"], f"{after}_bundle_id": report["candidate_bundle_id"],
              "detections_sha256": gram_live.sha256(recording),
              before: score_summary(report, "baseline"), after: score_summary(report, "candidate")}
    if not diagnostic:
        result.update(absolute_limits_met=report["absolute_limits_met"],
                      regression=bool(report["overall_regression"] or report["regressed_scenes"]),
                      passed=report["passed"])
    status = "diagnostic" if diagnostic else "pass" if report["passed"] else "fail"
    print(name, status, result[after], flush=True)
    return result


def night_reviews(args, scratch, models):
    notes = read_json(ROOT / "examples/night-review.json")
    bundle = read_json(ROOT / "examples/bundle.json")
    camera = next(c for c in bundle["cameras"] if c["id"] == notes["camera"])
    times = notes["crossing_times_deciseconds"]
    if (gram_live.sha256(args.night_video) != notes["source_sha256"] or camera["lines"] != [notes["line"]]
            or notes["interval_us"] != [0, 60_000_000] or times != sorted(times)
            or not all(type(t) is int and 0 <= t < 600 for t in times)):
        raise ValueError("night source, line or review interval mismatch")
    truth = [{"camera_id": camera["id"], "session_id": camera["id"], "rule_id": notes["line"]["id"],
              "direction": notes["direction"], "pts_us": t * 100_000} for t in times]
    recording = scratch / "night.ndjson"
    for model, digest in models.items():
        night_clip(args.night / f"{model.removeprefix('yolox-')}.ndjson", recording, digest, 300)
        config = bundle | {"model_sha256": digest, "cameras": [camera]}
        yield compare(args, scratch, f"night-{model}", config, recording, truth, 300, diagnostic=True)


def live_replays(args, scratch, truth, models):
    # Preserve the measured queue losses and sequence numbers from the labelled live trials.
    settings = SimpleNamespace(fps=12.5, threads=1)
    for index, source in enumerate(args.live, 1):
        for model, digest in models.items():
            for mode in gram_live.sampling_modes(args.queue_aware):
                recording = source / model / f"{mode}.ndjson"
                summary = read_json(recording.with_suffix(".json"))
                rows = gram_live.recording_frames(recording, summary, mode == "adaptive", settings, digest,
                                                  queue_aware=mode == "queue")
                count = longest = 0
                previous = None
                for row in rows:
                    count += 1
                    if previous is not None:
                        longest = max(longest, row["pts_us"] - previous)
                    previous = row["pts_us"]
                name = f"urban1-live{index}-{model}-{mode}"
                result = compare(args, scratch, name, urban_config(digest), recording, truth, count)
                if args.queue_aware:
                    if summary.get("longest_sample_interval_us", longest) != longest:
                        raise ValueError("sample interval disagrees with the live recording")
                    result["capture"] = {key: summary[key] for key in (
                        "fps_requested", "cpu_threads", "policy_skipped_frames", "decoder_queue_drops",
                        "acknowledged_frames", "failed_posts", "latency_samples", "decode_to_ack_p95_ms")}
                    result["capture"].update(longest_sample_interval_us=longest,
                                             pressure_skipped_frames=summary.get("pressure_skipped_frames", 0))
                yield result


def road_replays(args, scratch, scene, archive, protocol):
    fps = gram.FPS if args.legacy_road_clock else gram.SOURCE_FPS[scene]
    truth, images, annotations, _ = gram.ground_truth(archive, 1, scene=scene, fps=fps)
    data = archive.read(f"GRAM-RTMv4/Results/Detection/{scene}/detection_results.txt")
    digest = hashlib.sha256(data).hexdigest()
    protocol["supplied_detections_sha256"][scene] = digest
    supplied = supplied_boxes(data, scene)
    manual = gram_live.manual_boxes(annotations)
    camera = scene.lower()
    recording = scratch / "road.ndjson"

    def replay(boxes, source, model, sampled, stride, diagnostic):
        gram.write_detection_frames(sampled, (boxes[row["id"]] for row in sampled), model,
                                    recording, camera=camera, collect_predictions=False, fps=fps)
        return compare(args, scratch, f"{camera}-{source}-stride{stride}",
                       gram.bundle_for(model, 0.1, camera=camera), recording,
                       truth, len(sampled), diagnostic=diagnostic)

    for stride in args.strides or ([5, 2, 1] if args.legacy_road_clock else [6, 3, 1]):
        sampled = images[::stride]
        result = replay(supplied, "supplied", digest, sampled, stride, False)
        control = replay(manual, "manual", gram.DATASET_SHA256, sampled, stride, True)
        if control["timeline_sha256"] != result["timeline_sha256"]:
            raise ValueError("manual boxes and supplied detections cover different frames")
        yield result, control


def evaluate(args, scratch):
    if gram_live.sha256(args.labels) != gram.DATASET_SHA256:
        raise ValueError("GRAM-RTM development kit checksum mismatch")
    offline = read_json(ROOT / "verification/high-rate.json")["offline_urban1"]
    models = {name: offline[name]["model_sha256"] for name in ("yolox-tiny", "yolox-s")}
    protocol = {"baseline_schema": args.baseline_schema, "candidate_schema": args.candidate_schema,
                "limits": LIMITS,
                "urban1_template": "examples/urban1-v5.json", "minimum_score": 0.1, "stable_frames": 2,
                "gram_labels_sha256": gram.DATASET_SHA256, "gram_frame_interval_us": gram.FRAME_US,
                "gram_line": gram.bundle_for(gram.DATASET_SHA256, 0.1)["cameras"][0]["lines"][0],
                "model_sha256": models}
    results, controls = [], []
    recording = scratch / "sample.ndjson"
    with ZipFile(args.labels) as archive:
        if args.urban1_tiny or args.urban1_s or args.live:
            truth, images, _, _ = gram.ground_truth(archive, 1, collect_boxes=False)
            for model, source in (("yolox-tiny", args.urban1_tiny), ("yolox-s", args.urban1_s)):
                if not source:
                    continue
                digest = models[model]
                for stride in args.strides or [5, 2, 1]:
                    sampled = images[::stride]
                    groups = gram.cached_detections(source, sampled, digest)
                    gram.write_detection_frames(sampled, groups, digest, recording, collect_predictions=False)
                    name = f"urban1-{model}-stride{stride}"
                    results.append(compare(args, scratch, name, urban_config(digest),
                                           recording, truth, len(sampled)))
            results.extend(live_replays(args, scratch, truth, models))
        if args.roads:
            if not args.legacy_road_clock:
                protocol.pop("gram_frame_interval_us")
                protocol["source_fps"] = gram.SOURCE_FPS
            protocol["supplied_detections_sha256"] = {}
            for scene in ("M-30", "M-30-HD"):
                for result, control in road_replays(args, scratch, scene, archive, protocol):
                    results.append(result)
                    controls.append(control)
    report = {"schema_version": 1, "protocol": protocol, "passed": all(row["passed"] for row in results),
              "passed_cases": sum(row["passed"] for row in results), "total_cases": len(results), "results": results}
    if controls or args.night:
        report["diagnostic_only"] = {"manual_boxes": controls}
    if args.night:
        report["diagnostic_only"]["night"] = {"reference": "examples/night-review.json",
                                              "results": list(night_reviews(args, scratch, models))}
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--labels", type=Path, default=Path("_build/data/gram-labels.zip"))
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--candidate-schema", type=int, choices=(5, 6, 7, 8, 9, 10), default=5)
    parser.add_argument("--baseline-schema", type=int, choices=(4, 5, 6, 7, 8, 9), help="default: preceding schema")
    parser.add_argument("--queue-aware", action="store_true", help="include queue-aware recordings in --live")
    parser.add_argument("--urban1-tiny", type=Path, help="Urban1 YOLOX-Tiny detection NDJSON")
    parser.add_argument("--urban1-s", type=Path, help="Urban1 YOLOX-S detection NDJSON")
    parser.add_argument("--strides", type=int, nargs="+", choices=(1, 2, 3, 5, 6),
                        help="default: Urban1 5/2/1, roads 6/3/1 at 30 fps")
    parser.add_argument("--legacy-road-clock", action="store_true",
                        help="reproduce the old 25 fps road benchmark with default strides 5/2/1")
    parser.add_argument("--roads", action="store_true", help="evaluate both M-30 sites with supplied detections")
    parser.add_argument("--live", type=Path, default=[], action="append",
                        help="directory with fixed and adaptive Urban1 recordings for both YOLOX models")
    parser.add_argument("--night", type=Path, help="also review tiny.ndjson and s.ndjson against visual estimates")
    parser.add_argument("--night-video", type=Path, default=Path("_build/data/night.webm"))
    args = parser.parse_args()
    if args.baseline_schema is None:
        args.baseline_schema = args.candidate_schema - 1
    if args.baseline_schema >= args.candidate_schema:
        parser.error("the baseline must precede the candidate")
    if args.queue_aware and not args.live:
        parser.error("--queue-aware requires --live")
    if not (args.urban1_tiny or args.urban1_s or args.roads or args.live):
        parser.error("select at least one labelled source")
    if args.legacy_road_clock and not args.roads:
        parser.error("--legacy-road-clock requires --roads")
    if args.strides and len(args.strides) != len(set(args.strides)):
        parser.error("duplicate sampling strides")
    try:
        args.output.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.output) as staging, tempfile.TemporaryDirectory() as directory:
            staged = Path(staging)
            report = evaluate(argparse.Namespace(**(vars(args) | {"output": staged})), Path(directory))
            gram.write_json(staged / "results.json", report)
            for case in staged.glob("*-compare.json"):
                case.replace(args.output / case.name)
            (staged / "results.json").replace(args.output / "results.json")
        return 0 if report["passed"] else 3
    except (BadZipFile, KeyError, OSError, TypeError, ValueError) as error:
        print(f"verification error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
