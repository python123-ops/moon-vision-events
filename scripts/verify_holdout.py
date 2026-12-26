"""Replay two fixed UA-DETRAC daytime sequences with frozen Urban1 motion and line rules."""

import argparse
import hashlib
import json
import sys
import tempfile
import xml.etree.ElementTree as ET
from contextlib import nullcontext
from pathlib import Path
from typing import NamedTuple
from zipfile import BadZipFile, ZipFile

import gram
import gram_live as live
import verify_night as ua
from verify_crossings import LIMITS


class Sequence(NamedTuple):
    weather: str
    frames: int
    crossings: int
    xml_sha256: str
    images_sha256: str


# Among stable test sequences with consecutive labels from frame 1, use the
# only sunny sequence and the shortest cloudy sequence. Both include empty time.
SEQUENCES = {
    "MVI_39371": Sequence(
        "sunny", 1390, 27,
        "bd435287f69bb1eca0b9365df088122c41e1bcdb9add7099a667fc227417f49e",
        "2dea797c55ead1680b648df6e18bba38868022f61c25a282960d6243200871b2",
    ),
    "MVI_39511": Sequence(
        "cloudy", 380, 10,
        "e82b1e8d02b1aa12a5fcf2937c68506d3148987200a6e2238baa3a71ebe40dd0",
        "011246b17b5f193362558d41cf991b57cc9054b45165b98a9554466d4d1e3eab",
    ),
}
MODEL_SHA256 = "427cc366d34e27ff7a03e2899b5e3671425c262ea2291f88bb942bc1cc70b0f7"
PROTOCOL_SHA256 = "659ad8d8ae81baf69f1532c4825c05956c05a092e2143087a9580998083ac98b"
STRIDE = 2
CROSSING_LIMITS = {k: LIMITS[k] for k in ("minimum_f1", "maximum_count_wape", "event_tolerance_us")}


def annotations(archive, name, spec):
    member = f"{ua.TEST_XML}/{name}.xml"
    if archive.namelist().count(member) != 1:
        raise ValueError(f"expected one test annotation for {name}")
    raw = archive.read(member)
    if hashlib.sha256(raw).hexdigest() != spec.xml_sha256:
        raise ValueError(f"unexpected XML digest for {name}")
    root = ET.fromstring(raw)
    attr = root.find("sequence_attribute")
    frames = root.findall("frame")
    if (root.get("name") != name or attr is None or attr.get("camera_state") != "stable"
            or attr.get("sence_weather") != spec.weather or len(frames) != spec.frames):
        raise ValueError(f"unexpected scene or frame count for {name}")

    camera = name.lower()
    ignored = [ua.rectangle(box) for box in root.findall("ignored_region/box")]
    occupancy, truth, manual, previous = [], [], [], {}
    left, top, right, bottom = gram.REGION
    start, line, end = gram.LINE
    for index, frame in enumerate(frames):
        if int(frame.attrib["num"]) != index + 1:
            raise ValueError(f"discontinuous annotations for {name}")
        seen, boxes, occupied = set(), [], False
        for target in frame.findall("target_list/target"):
            identity = int(target.attrib["id"])
            if identity <= 0 or identity in seen:
                raise ValueError(f"invalid target in {name} frame {index + 1}")
            seen.add(identity)
            box = ua.rectangle(target.find("box"))
            boxes.append({"xyxy": box, "class_id": 1, "score": 0.99})
            x, y = gram.anchor(box, ua.WIDTH, ua.HEIGHT)
            occupied |= left < x < right and top < y < bottom

            # Use all source labels and the same crossing interpolation as the night suite.
            if y == line:
                continue
            old = previous.get(identity)
            previous[identity] = index, x, y
            if old is None or index - old[0] > 2 or (old[2] < line) == (y < line):
                continue
            fraction = (line - old[2]) / (y - old[2])
            if start <= old[1] + fraction * (x - old[1]) <= end:
                truth.append({"camera_id": camera, "session_id": camera, "rule_id": 1,
                              "direction": "left_to_right" if old[2] > line else "right_to_left",
                              "pts_us": gram.frame_time_us(old[0] + fraction * (index - old[0]), ua.FPS)})
        if index % STRIDE == 0:
            manual.append(boxes)
        # Never infer a duration beyond the final source label.
        if index + 1 < spec.frames:
            occupancy.append({"camera_id": camera, "session_id": camera, "region_id": 1,
                              "occupied": occupied, "start_us": gram.frame_time_us(index, ua.FPS),
                              "end_us": gram.frame_time_us(index + 1, ua.FPS)})
    if len(truth) != spec.crossings or {row["occupied"] for row in occupancy} != {False, True}:
        raise ValueError(f"unexpected crossing or occupancy labels for {name}")
    return occupancy, truth, manual, ignored


def image_packets(archive, name, spec):
    prefix = f"{ua.IMAGES}/{name}/"
    files = sorted(path for path in archive.namelist() if path.startswith(prefix) and path.lower().endswith(".jpg"))
    if files != [f"{prefix}img{n:05d}.jpg" for n in range(1, spec.frames + 1)]:
        raise ValueError(f"missing, duplicate or extra JPEGs for {name}")
    digest = hashlib.sha256()
    for index, member in enumerate(files):
        data = archive.read(member)
        digest.update(hashlib.sha256(data).digest())
        if index % STRIDE == 0:
            yield member, data
    if digest.hexdigest() != spec.images_sha256:
        raise ValueError(f"unexpected image sequence digest for {name}")


def compare(exe, scratch, name, images, groups, digest, motion):
    recording = scratch / "frames.ndjson"
    gram.write_detection_frames(images, groups, digest, recording, camera=name.lower(),
                                fps=ua.FPS, collect_predictions=False)
    versions = {}
    for schema in (7, 8):
        bundle = live.urban_bundle(digest, motion, schema=schema)
        bundle["cameras"][0]["id"] = name.lower()
        gram.write_json(scratch / "bundle.json", bundle)
        result = live.score(exe, scratch, scratch / "bundle.json", recording)
        if (result["gap_count"] or result["frames"] != len(images)
                or any(result[key] != value for key, value in CROSSING_LIMITS.items())):
            raise ValueError(f"timeline or crossing limits changed for {name}")
        if schema == 7:
            baseline = result
        else:
            live.checked_occupancy(baseline, result)
        versions[f"v{schema}"] = live.score_summary(result) | {"bundle_id": result["bundle_id"]}
    live.apply_occupancy_limits({"results": versions})
    return {"recording_sha256": live.sha256(recording), **versions}


def evaluate(args, scratch, labels, detector, motion, name, spec):
    occupancy, truth, manual, ignored = annotations(labels, name, spec)
    gram.write_json(scratch / "occupancy.json", occupancy)
    gram.write_json(scratch / "truth.json", truth)
    images = [{"id": n, "width": ua.WIDTH, "height": ua.HEIGHT} for n in range(1, spec.frames + 1, STRIDE)]
    with ZipFile(args.archive / f"{name}.zip") if args.archive.is_dir() else nullcontext(labels) as archive:
        packets = image_packets(archive, name, spec)
        groups = list(gram.infer_jpegs(detector, packets, args.workers, ua.WIDTH, ua.HEIGHT))
    if (len(groups) != len(images) or any(len(group) > 128 or not all(map(ua.valid_detection, group))
                                         for group in groups)):
        raise ValueError(f"invalid detections for {name}")
    filtered = [[d for d in group if ua.included(d["xyxy"], ignored)] for group in groups]
    variants = {
        "full_frame": compare(args.exe, scratch, name, images, groups, MODEL_SHA256, motion),
        "without_ignored_centers": compare(args.exe, scratch, name, images, filtered, MODEL_SHA256, motion),
        "manual_boxes": compare(args.exe, scratch, name, images, manual, spec.xml_sha256, motion),
    }
    selected = variants["full_frame"]["v8"]
    for variant in variants.values():
        control = variant["v8"]
        if (control["data_fingerprint"] != selected["data_fingerprint"]
                or any(control["occupancy"][key] != selected["occupancy"][key]
                       for key in ("labelled_us", "observed_us", "observed_windows"))):
            raise ValueError(f"control timeline changed for {name}")
    return {
        **spec._asdict(), "sampled_frames": len(images),
        "labelled_intervals": len(occupancy), "occupied_intervals": sum(row["occupied"] for row in occupancy),
        "ignored_rectangles": len(ignored),
        "removed_detections": sum(map(len, groups)) - sum(map(len, filtered)),
        "passed": selected["crossing_limits_met"] and selected["occupancy_limits_met"],
        **variants,
    }


def run(args):
    from video import load_detector

    if live.sha256(args.model) != MODEL_SHA256:
        raise ValueError("expected the pinned YOLOX-Tiny weights")
    detector = load_detector("yolox-tiny", str(args.model), threads=1, width=416)
    if detector.width != 416 or detector.digest != MODEL_SHA256:
        raise ValueError("unexpected detector input or weights")
    motion = live.read_motion_rule(Path("examples/urban1-motion.json"))
    bundle = live.urban_bundle(MODEL_SHA256, motion, schema=8)
    # Pin the shared bundle and limits without depending on JSON whitespace.
    protocol = [bundle, CROSSING_LIMITS, live.OCCUPANCY_LIMITS, ua.FPS, STRIDE, ua.WIDTH, ua.HEIGHT]
    canonical = json.dumps(protocol, sort_keys=True, separators=(",", ":")).encode()
    if hashlib.sha256(canonical).hexdigest() != PROTOCOL_SHA256:
        raise ValueError("holdout rules or evaluation limits changed")
    xml = args.archive / "ua-test-xml.zip" if args.archive.is_dir() else args.archive
    with ZipFile(xml) as labels, tempfile.TemporaryDirectory() as tmp:
        scenes = {name: evaluate(args, Path(tmp), labels, detector, motion, name, spec)
                  for name, spec in SEQUENCES.items()}
    return {
        "dataset": "UA-DETRAC test",
        "source": "https://www.kaggle.com/datasets/bratjay/ua-detrac-orig",
        "selection": "The sole sunny and shortest cloudy stable test sequences with consecutive labels.",
        "protocol_sha256": PROTOCOL_SHA256,
        "source_fps": ua.FPS, "stride": STRIDE, "sampled_fps": ua.FPS / STRIDE,
        "width": ua.WIDTH, "height": ua.HEIGHT, "workers": args.workers, "threads_per_inference": 1,
        "detector": "yolox-tiny", "input_width": 416, "model_sha256": MODEL_SHA256,
        "line": gram.LINE, "region": gram.REGION, "motion": motion,
        "minimum_score": bundle["minimum_score"], "stable_frames": bundle["stable_frames"],
        "max_gap_us": bundle["max_gap_us"], "window_us": bundle["window_us"],
        "crossing_limits": CROSSING_LIMITS, "occupancy_limits": live.OCCUPANCY_LIMITS,
        "gate": "Both full-frame v8 runs must pass crossing and occupancy limits.",
        "controls": "Remove detections centered in XML ignore rectangles, or use manual boxes without track IDs.",
        "passed": all(scene["passed"] for scene in scenes.values()), "scenes": scenes,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, required=True, help="original ZIP or directory of scene ZIPs")
    parser.add_argument("--model", type=Path, default=Path("_build/data/yolox_tiny.onnx"))
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--workers", type=int, default=8)
    parser.add_argument("--output", type=Path, required=True, help="destination JSON file")
    args = parser.parse_args()
    if not 1 <= args.workers <= 16:
        parser.error("expected 1 to 16 workers")
    if args.output.suffix.lower() != ".json":
        parser.error("--output must be a JSON file")
    try:
        report = run(args)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.output.parent) as tmp:
            path = Path(tmp) / "results.json"
            gram.write_json(path, report)
            path.replace(args.output)
    except (OSError, ValueError, KeyError, RuntimeError, BadZipFile, ET.ParseError) as exc:
        print(f"holdout evaluation failed: {exc}", file=sys.stderr)
        return 2
    for name, scene in report["scenes"].items():
        selected = scene["full_frame"]["v8"]
        print(name, "crossings", selected["crossing_limits_met"], "occupancy", selected["occupancy_limits_met"])
    return 0 if report["passed"] else 3


if __name__ == "__main__":
    raise SystemExit(main())
