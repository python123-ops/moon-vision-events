"""Measure live sampling policies on the same labelled Urban1 timeline."""

import argparse
import collections
import contextlib
import copy
import hashlib
import json
import subprocess
import sys
import tempfile
from fractions import Fraction
from pathlib import Path
from zipfile import ZipFile

import gram
import verify
from rtsp_sampling import FixedSampler


MODES = ("fixed", "adaptive")
BUNDLE_SCHEMAS = (3, 4, 5, 6, 7, 8, 9, 10)
OCCUPANCY_LIMITS = {
    "minimum_coverage_fraction": 0.99,
    "maximum_error_fraction": 0.10,
    "maximum_window_mae": 0.10,
}
IMAGE_SHA256 = "dd82f2f564c36cca37523a26ab643c779612c9e25a05cb89fbfdc8470ba83b50"


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def prepare_video(images, path):
    """Mux the original JPEG packets in annotation order without re-encoding."""
    import av

    time_base = Fraction(1, gram.FPS)
    with ZipFile(images) as archive, av.open(str(path), "w", format="avi") as video:
        stream = video.add_stream("mjpeg", rate=gram.FPS)
        stream.width, stream.height = gram.WIDTH, gram.HEIGHT
        stream.pix_fmt = "yuvj420p"
        for index in range(gram.URBAN1_FRAMES):
            data = archive.read(f"Urban1/image{index + 1:06d}.jpg")
            packet = av.Packet(data)
            packet.stream = stream
            packet.pts = packet.dts = index
            packet.time_base = time_base
            video.mux(packet)


def sampling_modes(queue_aware):
    return (*MODES, "queue") if queue_aware else MODES


def capture_streams(args, workspace, video, bundle):
    """Give each replay its own gateway database and an identical camera and session."""
    with contextlib.ExitStack() as stack:
        gateways = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        endpoints = {}
        for mode in sampling_modes(args.queue_aware):
            directory = gateways / mode
            directory.mkdir()
            gram.write_json(directory / "bundle.json", bundle)
            port = verify.free_port()
            verify.gateway(stack, args.exe, directory, directory, port)
            endpoints[mode] = verify.base_url(port) + "/v1/frames"
        adapters = {}
        for mode in sampling_modes(args.queue_aware):
            command = [
                sys.executable, "scripts/video.py", video, "--live-replay", "--fps", str(args.fps),
                "--camera", "urban1", "--session-id", "urban1", "--endpoint", endpoints[mode],
                "--model", args.model, "--detector", args.detector, "--threads", str(args.threads),
                "--record", workspace / f"{mode}.ndjson", "--summary", workspace / f"{mode}.json",
            ]
            if mode == "adaptive":
                command.append("--adaptive-fps")
            elif mode == "queue":
                command.append("--queue-aware")
            adapters[mode] = verify.spawn(stack, command, workspace / f"{mode}.log")
        for mode, process in adapters.items():
            if process.wait(timeout=gram.URBAN1_FRAMES / gram.FPS + 120) != 0:
                log = (workspace / f"{mode}.log").read_text(encoding="utf-8", errors="replace")
                raise RuntimeError(f"{mode} replay failed: {log[-1500:]}")
            summary = json.loads((workspace / f"{mode}.json").read_text(encoding="utf-8"))
            if summary["failed_posts"] or summary["acknowledged_frames"] != summary["sampled_frames"]:
                raise RuntimeError(f"{mode} has unacknowledged detections")


def count_skipped(sampler, previous_pts, until_pts):
    # Reconstruct the source grid. Each non-selected due frame must be
    # accounted for by pressure rather than disappearing from the timeline.
    start = previous_pts + gram.FRAME_US if previous_pts >= 0 else 0
    for pts in range(start, until_pts, gram.FRAME_US):
        sampler.admit(pts, ready=lambda: False)


def recording_frames(frames, summary, adaptive, args, digest, *, queue_aware=False):
    """Check the original source timeline without filling or renumbering queue losses."""
    expected = {"camera": "urban1", "model_sha256": digest, "adaptive_fps": adaptive,
                "live_replay": True, "fps_requested": args.fps, "cpu_threads": args.threads,
                "failed_posts": 0, "connections": 1}
    if (any(summary.get(k) != v for k, v in expected.items())
            or summary.get("queue_aware", False) is not queue_aware or (queue_aware and adaptive)):
        raise ValueError(f"recording metadata mismatch for {frames.name}")
    if queue_aware:
        pressure = summary.get("pressure_skipped_frames")
        if type(pressure) is not int or not 0 <= pressure <= summary["policy_skipped_frames"]:
            raise ValueError("invalid pressure skip count")
        sampler = FixedSampler(args.fps)
    elif not adaptive:
        sampler = FixedSampler(args.fps)
        fixed_pts = [pts for pts in range(0, gram.URBAN1_FRAMES * gram.FRAME_US, gram.FRAME_US)
                     if sampler.admit(pts)]
    count = previous_seq = 0
    previous_pts = -1
    with frames.open(encoding="utf-8") as stream:
        for line in stream:
            row = json.loads(line)
            pts, seq = row["pts_us"], row["seq"]
            if (row["kind"] != "frame" or row["camera_id"] != "urban1" or row["session_id"] != "urban1"
                    or (row["width"], row["height"]) != (gram.WIDTH, gram.HEIGHT)
                    or row["model_sha256"] != digest or type(pts) is not int or pts % gram.FRAME_US
                    or not previous_pts < pts < gram.URBAN1_FRAMES * gram.FRAME_US
                    or type(seq) is not int or seq <= previous_seq):
                raise ValueError(f"invalid Urban1 timeline in {frames.name} on line {count + 1}")
            if queue_aware:
                count_skipped(sampler, previous_pts, pts)
                if seq != count + 1 or (count == 0 and pts != 0) or not sampler.admit(pts):
                    raise ValueError(f"invalid queue sampling cadence on line {count + 1}")
            if not adaptive and not queue_aware and (seq > len(fixed_pts) or fixed_pts[seq - 1] != pts):
                raise ValueError(f"fixed sampling time mismatch on line {count + 1}")
            count += 1
            previous_seq, previous_pts = seq, pts
            yield row
    if (not count or count != summary["acknowledged_frames"] or count != summary["sampled_frames"]
            or previous_seq - count != summary["decoder_queue_drops"]):
        raise ValueError(f"inconsistent recording counts for {frames.name}")
    if queue_aware:
        count_skipped(sampler, previous_pts, gram.URBAN1_FRAMES * gram.FRAME_US)
        if pressure != sampler.pressure_skips:
            raise ValueError("pressure skips disagree with the original recording cadence")
    if adaptive or queue_aware:
        complete = previous_seq + summary["policy_skipped_frames"] == gram.URBAN1_FRAMES
    else:
        complete = previous_seq == len(fixed_pts)
    if not complete:
        raise ValueError(f"incomplete Urban1 recording in {frames.name}")


def manual_boxes(annotations):
    boxes = collections.defaultdict(list)
    for annotation in annotations:
        x, y, width, height = annotation["bbox"]
        boxes[annotation["image_id"]].append({
            "xyxy": [x, y, x + width, y + height], "score": 0.99, "class_id": 1,
        })
    return boxes


def write_manual(rows, boxes, path):
    with path.open("w", encoding="utf-8", newline="\n") as stream:
        for row in rows:
            frame_id = row["pts_us"] // gram.FRAME_US + 1
            manual = row | {"model_sha256": gram.DATASET_SHA256, "detections": boxes.get(frame_id, [])}
            stream.write(json.dumps(manual, separators=(",", ":")) + "\n")


def empty_region_detections(frames, labels, minimum_score):
    """Locate recurring detector anchors in frames labelled as empty, before tracking."""
    cell_size = 30
    left, top, right, bottom = gram.REGION
    counts = collections.Counter()
    first_seen = {}
    empty_frames = with_detections = index = 0
    with frames.open(encoding="utf-8") as stream:
        for line in stream:
            frame = json.loads(line)
            pts = frame["pts_us"]
            while index < len(labels) and pts >= labels[index]["end_us"]:
                index += 1
            if index == len(labels):
                break
            if pts < labels[index]["start_us"] or labels[index]["occupied"]:
                continue
            empty_frames += 1
            cells = set()
            for detection in frame["detections"]:
                x, y = gram.anchor(detection["xyxy"])
                if detection["score"] >= minimum_score and left < x < right and top < y < bottom:
                    cell = (int(x * gram.WIDTH) // cell_size, int(y * gram.HEIGHT) // cell_size)
                    cells.add(cell)
                    first_seen.setdefault(cell, pts)
            if cells:
                with_detections += 1
                counts.update(cells)
    common = sorted(counts, key=lambda cell: (-counts[cell], cell))[:3]
    return {
        "labelled_empty_frames": empty_frames,
        "frames_with_detections": with_detections,
        "cell_size_px": cell_size,
        "most_frequent_cells": [
            {"left": x * cell_size, "top": y * cell_size, "frames": counts[(x, y)],
             "first_pts_us": first_seen[(x, y)]}
            for x, y in common
        ],
    }


def score(executable, workspace, bundle, frames, output=None):
    command = [executable, "score", bundle, frames, workspace / "truth.json", workspace / "occupancy.json"]
    process = subprocess.run(command, capture_output=True, check=False)
    if process.returncode not in (0, 3):
        raise RuntimeError(process.stderr.decode(errors="replace"))
    if output:
        output.write_bytes(process.stdout)
    return json.loads(process.stdout)


def score_summary(report):
    return {
        "data_fingerprint": report["data_fingerprint"], "frames": report["frames"],
        "gap_count": report["gap_count"], "crossings": report["crossings"]["score"],
        "confirmation_delay_us": report["confirmation_delay_us"],
        "crossing_limits_met": report["crossing_limits_met"], "occupancy": report["occupancy"],
    }


def read_motion_rule(path):
    def unique_fields(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError("duplicate field in motion rule")
        return fields

    motion = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_fields)
    if not isinstance(motion, dict):
        raise ValueError("--motion-rule must contain a JSON object")
    return motion


def urban_bundle(model_sha256, motion=None, *, schema=None):
    if schema is None:
        schema = 4 if motion is not None else 3
    if schema not in BUNDLE_SCHEMAS:
        raise ValueError("unsupported Urban1 bundle schema")
    if schema == 3 and motion is not None:
        raise ValueError("motion requires bundle schema 4 or later")
    bundle = gram.bundle_for(model_sha256, 0.1) | {"schema_version": schema}
    if motion is not None:
        required = {"min_displacement", "hold_ms"}
        if (not isinstance(motion, dict) or not required <= motion.keys()
                or motion.keys() - required - {"zones_xyxy"}
                or ("zones_xyxy" in motion and not isinstance(motion["zones_xyxy"], list))):
            raise ValueError("expected min_displacement, hold_ms and optional zones_xyxy")
        bundle["cameras"][0]["regions"][0]["motion"] = motion
    return bundle


def occupancy_controls(bundle):
    """Keep the model, camera geometry and crossing policy fixed."""
    region = bundle["cameras"][0]["regions"][0]
    if "motion" not in region:
        return {}
    presence = copy.deepcopy(bundle)
    del presence["cameras"][0]["regions"][0]["motion"]
    if presence["schema_version"] == 4:
        presence["schema_version"] = 3
    controls = {"presence": presence}
    if "zones_xyxy" in region["motion"]:
        whole = copy.deepcopy(bundle)
        del whole["cameras"][0]["regions"][0]["motion"]["zones_xyxy"]
        controls["whole_region"] = whole
    return controls


def checked_occupancy(selected, control):
    for key in ("data_fingerprint", "frames", "gap_count", "crossings", "confirmation_delay_us"):
        if selected[key] != control[key]:
            raise ValueError(f"motion changed {key} on identical detections")
    for key in ("labelled_us", "observed_us", "observed_windows"):
        if selected["occupancy"][key] != control["occupancy"][key]:
            raise ValueError(f"motion changed occupancy coverage: {key}")
    return control["occupancy"]


def evaluate_streams(args, workspace, bundle):
    occupancy = []
    with ZipFile(args.labels) as archive:
        truth, _, annotations, _ = gram.ground_truth(archive, 1, occupancy_labels=occupancy)
    boxes = manual_boxes(annotations)
    gram.write_json(workspace / "truth.json", truth)
    gram.write_json(workspace / "occupancy.json", occupancy)
    gram.write_json(workspace / "bundle.json", bundle)
    manual_bundle = workspace / "manual-bundle.tmp"
    manual_frames = workspace / "manual-frames.tmp"
    gram.write_json(manual_bundle, bundle | {"model_sha256": gram.DATASET_SHA256})
    controls = occupancy_controls(bundle)
    for name, config in controls.items():
        gram.write_json(workspace / f"{name}.tmp", config)
    records = args.reuse_recordings or workspace
    results = {}
    for mode in sampling_modes(args.queue_aware):
        frames = records / f"{mode}.ndjson"
        summary = json.loads((records / f"{mode}.json").read_text(encoding="utf-8"))
        rows = recording_frames(frames, summary, mode == "adaptive", args, bundle["model_sha256"],
                                queue_aware=mode == "queue")
        write_manual(rows, boxes, manual_frames)
        report = score(args.exe, workspace, workspace / "bundle.json", frames, workspace / f"{mode}-score.json")
        manual = score(args.exe, workspace, manual_bundle, manual_frames)
        if report["frames"] != summary["acknowledged_frames"]:
            raise ValueError(f"{mode} replay and gateway frame totals differ")
        if report["data_fingerprint"] != manual["data_fingerprint"]:
            raise ValueError("manual and model detections cover different timelines")
        results[mode] = score_summary(report) | {
            "recording_sha256": sha256(frames), "adapter": summary, "manual_boxes": score_summary(manual),
            "empty_region_detections": empty_region_detections(frames, occupancy, bundle["minimum_score"]),
        }
        if controls:
            results[mode]["occupancy_controls"] = {
                name: checked_occupancy(report, score(args.exe, workspace, workspace / f"{name}.tmp", frames))
                for name in controls
            }
    return {
        "dataset": "GRAM-RTM Urban1", "labels_sha256": gram.DATASET_SHA256,
        "source_frames": gram.URBAN1_FRAMES, "nominal_source_fps": gram.FPS,
        "reference_crossings": len(truth), "bundle_schema": bundle["schema_version"],
        "detector": args.detector, "results": results,
        **({"motion": bundle["cameras"][0]["regions"][0]["motion"]} if controls else {}),
    }


def apply_occupancy_limits(report):
    """Check each sampling mode independently, including incomplete observations."""
    report["occupancy_limits"] = OCCUPANCY_LIMITS.copy()
    for result in report["results"].values():
        occupancy = result["occupancy"]
        failed = []
        for limit, threshold in OCCUPANCY_LIMITS.items():
            direction, metric = limit.split("_", 1)
            value = occupancy.get(metric)
            if (type(value) not in (float, int) or not 0 <= value <= 1
                    or (direction == "minimum" and value < threshold)
                    or (direction == "maximum" and value > threshold)):
                failed.append(metric)
        result["occupancy_limits_met"] = not failed
        result["failed_occupancy_metrics"] = failed


def replay_status(report, queue_aware):
    selected = "queue" if queue_aware else "adaptive"
    result = report["results"][selected]
    passed = result["crossing_limits_met"]
    if "occupancy_limits" in report:
        passed = passed and result["occupancy_limits_met"]
    return 0 if passed else 3


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--labels", required=True, type=Path)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--images", type=Path, help="official Urban1 image ZIP")
    source.add_argument("--reuse-recordings", type=Path, help="directory with a completed replay pair")
    parser.add_argument("--detector", choices=gram.DETECTOR_NAMES, required=True)
    parser.add_argument("--model", required=True, type=Path)
    parser.add_argument("--bundle-schema", type=int, choices=BUNDLE_SCHEMAS,
                        help="defaults to 3 without motion, 4 with motion")
    parser.add_argument("--motion-rule", type=Path, help="JSON motion rule for the Urban1 region")
    parser.add_argument("--fps", default=12.5, type=float)
    parser.add_argument("--queue-aware", action="store_true",
                        help="also run a queue-aware stream and use its selected checks for the exit code")
    parser.add_argument("--check-occupancy", action="store_true",
                        help="also require coverage >= 0.99, duration error and window MAE <= 0.10")
    parser.add_argument("--threads", default=1, type=int)
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if not 1 <= args.fps <= 60 or not 1 <= args.threads <= 16:
        parser.error("expected 1 to 60 fps and 1 to 16 inference threads")
    if sha256(args.labels) != gram.DATASET_SHA256:
        raise ValueError("GRAM-RTM development kit checksum mismatch")
    motion = read_motion_rule(args.motion_rule) if args.motion_rule else None
    if args.bundle_schema == 3 and motion is not None:
        parser.error("--motion-rule requires bundle schema 4 or later")
    bundle = urban_bundle(sha256(args.model), motion, schema=args.bundle_schema)
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output) as temporary:
        workspace = Path(temporary)
        if args.images:
            if sha256(args.images) != IMAGE_SHA256:
                raise ValueError("Urban1 image archive checksum mismatch")
            with tempfile.TemporaryDirectory() as video_dir:
                video = Path(video_dir) / "urban1.avi"
                prepare_video(args.images, video)
                capture_streams(args, workspace, video, bundle)
        report = evaluate_streams(args, workspace, bundle)
        if args.check_occupancy:
            apply_occupancy_limits(report)
        gram.write_json(workspace / "results.json", report)
        for path in workspace.iterdir():
            if path.suffix in (".ndjson", ".json") and path.name != "results.json":
                path.replace(args.output / path.name)
        (workspace / "results.json").replace(args.output / "results.json")
    print(json.dumps(report, indent=2))
    return replay_status(report, args.queue_aware)


if __name__ == "__main__":
    raise SystemExit(main())
