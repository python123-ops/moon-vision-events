"""Replay fixed UA-DETRAC daytime sequences with frozen Urban1 motion and line rules."""

import argparse
import hashlib
import json
import subprocess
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
from verify_crossings import LIMITS, check_reference_changes


class Sequence(NamedTuple):
    weather: str
    frames: int
    crossings: int
    xml_sha256: str
    images_sha256: str
    always_occupied: bool = False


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
# Frozen before running inference on these four clips. MVI_40902 has
# no contacts in the selected region and no reference crossings.
ADDITIONAL = {
    "MVI_39501": Sequence(
        "cloudy", 540, 30,
        "d2e519ea3e6990b7eef5ff7fbba50803c5914a0b23d6d113baa028c1a2f0e6e0",
        "d6eef780aad8c24368d50dbcf47e051fc8cac5db2621b5ecb6b6b2c19c07ace4",
    ),
    "MVI_40711": Sequence(
        "cloudy", 1030, 14,
        "3fa1b81df0f5f9f997a58225830c64fcd39180d57b626e206c27b375ac6ec8e8",
        "ea1ded815acd182defc721c8de8f5a26e4c1046983dd087cea6fabc237b7fdd6",
    ),
    "MVI_40864": Sequence(
        "rainy", 1515, 15,
        "74de32395e1e23975932173e18b5b1cb2936bdc5d2da0e51a5df66e8972bffbb",
        "dfd3681ecb81384d59364f3b4caf0f6a2c99d58afd38b456c0deee9d9d1e53cb",
    ),
    "MVI_40902": Sequence(
        "rainy", 1005, 0,
        "9bcf41176876996386769a2873e391449335a8f7250a5d950b093bd316b1b5b9",
        "fb9d335bd2672588753af637d87cd704f52c8e99282b2868e0d1ee76da98ac1b",
    ),
}
# Select all remaining stable rainy test clips with continuous labels and the
# two shortest remaining cloudy clips. A vehicle may stay in the ROI throughout.
VALIDATION = {
    "MVI_40855": Sequence(
        "cloudy", 1090, 23,
        "577351bec22e368dda12d00a424d2f1ef6393f8dbc6bd3708b2601bbb8a5e599",
        "73fb0fe9a46045dafe46c41db626d9e9be9a007b26e3011aba6588515d79e5d9",
    ),
    "MVI_40701": Sequence(
        "cloudy", 1130, 25,
        "d2f317e05ff09ebc5a16232c4da78755f5d41c85955bcd57c416caa39e3a0d70",
        "bd3d2cdd93008f0bed8bc3f20ed2274d706a68d630c1f4c7478cb99e797619f4",
    ),
    "MVI_40904": Sequence(
        "rainy", 1270, 1,
        "8f0491025240215f5045107b9cb664b0e9c9fdf09253182dffab4017412bc72b",
        "c9bd1ed26e1acba1cb6f517b8022dc8a0451eff45ad8c781a8f36104ff3965f6",
        True,
    ),
    "MVI_40901": Sequence(
        "rainy", 1335, 1,
        "3d102d914f35c0c6b7df978393456d22be1cce52d8507f313eb2add9e5861251",
        "bc6b6da7febef293998bac0ab91331a6a867e7200118138eb64efb7421affc8f",
        True,
    ),
    "MVI_40891": Sequence(
        "rainy", 1545, 9,
        "a19547a2e65f977de244f8917db379bfb1f9b9218b94b1cd6359dbf00865a394",
        "cbc5fb3ed1fdd1e9ab6259b121d8fd96689d736ca5ecdfaada15a3818b78d1d4",
    ),
    "MVI_40863": Sequence(
        "rainy", 1670, 3,
        "6de301580ebf482c7af4c922c6445edcd9a04469064f0d70ef0f87f44df3596b",
        "a8312769f68cca461c596d970ad95447f119bae375c5ad0b1d63ecd8cc40dd95",
    ),
    "MVI_40905": Sequence(
        "rainy", 1710, 0,
        "7021fa5320b46034d5b928571b69ccdb3401c57b3337ae7f2eab162c2b26b27c",
        "69681b10ef6fbf0231b2a24b9f55741468ef100c96115b5f39b3778b846d0062",
        True,
    ),
    "MVI_40892": Sequence(
        "rainy", 1790, 33,
        "927b7b34f944e621e2b91f5ec7a777a5baece055ccc9007482de7dd99c5bb60e",
        "7b722eb7edec553128661ebfbc49280c5182a0824505e9ab730483abf2073c5b",
    ),
}
MODEL_SHA256 = "427cc366d34e27ff7a03e2899b5e3671425c262ea2291f88bb942bc1cc70b0f7"
MODEL_DIGESTS = {
    "yolox-tiny": MODEL_SHA256,
    "yolox-s": "c5c2d13e59ae883e6af3b45daea64af4833a4951c92d116ec270d9ddbe998063",
}
PROTOCOL_SHA256 = "659ad8d8ae81baf69f1532c4825c05956c05a092e2143087a9580998083ac98b"
V10_PROTOCOLS = {
    "yolox-tiny": "eeaf12c06805b0e6fd08a5b380725a9f3b1e831165216a26b06f1e67b638c0f9",
    "yolox-s": "eec1cbb86c443e6af2dfb6e6cd5eae0886fe3b612da149cc4f311c8c2dd353cf",
}
STRIDE = 2
CROSSING_LIMITS = {k: LIMITS[k] for k in ("minimum_f1", "maximum_count_wape", "event_tolerance_us")}


def near_line_reversals(contacts, tracks):
    """Flag rapid returns with no clear departure. Keep the full reference for scoring."""
    pairs = []
    for track, events in contacts.items():
        for first, second in zip(events, events[1:]):
            a, b = first["pts_us"], second["pts_us"]
            if first["direction"] == second["direction"] or b - a > 1_000_000:
                continue
            points = [(i, delta, h) for i, delta, h in tracks[track] if a <= i <= b]
            if (not points or any(abs(y) > max(0.01, h / 8) for _, y, h in points)
                    or any(after[0] - before[0] > 1_000_000 // ua.FPS for before, after in zip(points, points[1:]))):
                continue
            pairs.append({"track_id": track, "first_us": a, "return_us": b,
                          "max_distance_px": round(max(abs(y) for _, y, _ in points) * ua.HEIGHT, 3)})
    return pairs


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
    contacts, tracks = {}, {}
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
            tracks.setdefault(identity, []).append((gram.frame_time_us(index, ua.FPS), y - line,
                                                    (box[3] - box[1]) / ua.HEIGHT))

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
                contacts.setdefault(identity, []).append(truth[-1])
        if index % STRIDE == 0:
            manual.append(boxes)
        # Never infer a duration beyond the final source label.
        if index + 1 < spec.frames:
            occupancy.append({"camera_id": camera, "session_id": camera, "region_id": 1,
                              "occupied": occupied, "start_us": gram.frame_time_us(index, ua.FPS),
                              "end_us": gram.frame_time_us(index + 1, ua.FPS)})
    expected_states = {True} if spec.always_occupied else ({False, True} if spec.crossings else {False})
    if len(truth) != spec.crossings or {row["occupied"] for row in occupancy} != expected_states:
        raise ValueError(f"unexpected crossing or occupancy labels for {name}")
    return occupancy, truth, manual, ignored, near_line_reversals(contacts, tracks)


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


def run_audit(exe, before, after, recording, truth, labels):
    proc = subprocess.run([exe, "audit", before, after, recording, truth, labels], capture_output=True)
    if proc.returncode not in (0, 3):
        raise RuntimeError(proc.stderr.decode(errors="replace"))
    report = json.loads(proc.stdout)
    check_reference_changes(report)
    if report["kind"] != "camera.audit" or report["passed"] != (proc.returncode == 0):
        raise ValueError("native audit status mismatch")
    return report


def presence_control(args, scratch, name, bundle, recording, truth, selected):
    """Measure all visible vehicles separately without changing the selected gate."""
    control = live.occupancy_controls(bundle)["presence"]
    candidate = scratch / "presence.json"
    gram.write_json(candidate, control)
    audit = run_audit(args.exe, scratch / f"v{args.candidate_schema}.json", candidate,
                      recording, truth, scratch / "occupancy.json")
    before, after = selected["occupancy"], audit["occupancy"]
    region, = after["regions"]
    if (audit["baseline_bundle_id"] != selected["candidate_bundle_id"]
            or audit["candidate_bundle_id"] == audit["baseline_bundle_id"]
            or before["recording_fingerprint"] != after["recording_fingerprint"]
            or region["baseline"] != before["regions"][0]["candidate"]
            or audit["baseline"] != selected["candidate"] or audit["candidate"] != audit["baseline"]
            or audit["baseline_confirmation_delay_us"] != audit["candidate_confirmation_delay_us"]
            or audit["negative_control"] != selected["negative_control"]
            or audit["passed"] != (audit["crossings_passed"] and region["passed"])):
        raise ValueError(f"presence control changed crossing evidence or the input for {name}")
    if args.audit_dir:
        gram.write_json(args.audit_dir / f"{name}-presence.json", audit)
    return {"bundle_id": audit["candidate_bundle_id"], "occupancy": region["candidate"],
            "failed_checks": region["failed_checks"], "occupancy_passed": region["passed"],
            "passed": audit["passed"]}


def compare_audit(args, scratch, name, recording, digest, motion, frames, negative, *, save=False):
    candidate = args.candidate_schema
    baseline = candidate - 1
    for schema in (baseline, candidate):
        bundle = live.urban_bundle(digest, motion, schema=schema)
        bundle["cameras"][0]["id"] = name.lower()
        gram.write_json(scratch / f"v{schema}.json", bundle)
    truth = "--no-crossings" if negative else scratch / "truth.json"
    report = run_audit(args.exe, scratch / f"v{baseline}.json", scratch / f"v{candidate}.json",
                       recording, truth, scratch / "occupancy.json")
    areas = report["occupancy"]
    region, = areas["regions"]
    if (report["negative_control"] != negative or report["frames"] != frames
            or report["baseline_gap_count"] or report["candidate_gap_count"]
            or report["baseline_bundle_id"] == report["candidate_bundle_id"]
            or areas["camera_id"] != name.lower() or areas["session_id"] != name.lower()
            or areas["passed"] != region["passed"]
            or (candidate == 9 and (report["baseline"] != report["candidate"]
                                    or report["baseline_confirmation_delay_us"] != report["candidate_confirmation_delay_us"]))
            or (candidate == 10 and region["baseline"] != region["candidate"])
            or any(report[key] != value for key, value in LIMITS.items())
            or any(areas[key] != value for key, value in live.OCCUPANCY_LIMITS.items())
            or areas["max_metric_regression"] != LIMITS["max_metric_regression"]
            or report["passed"] != (report["crossings_passed"] and areas["passed"])):
        raise ValueError(f"inconsistent replay, thresholds or audit status for {name}")
    versions = {}
    for version, side in ((f"v{baseline}", "baseline"), (f"v{candidate}", "candidate")):
        score = report[side]["score"]
        meets = (score["fp"] == 0 if negative else score["f1"] >= LIMITS["minimum_f1"]
                 and score["count_wape"] <= LIMITS["maximum_count_wape"])
        if side == "candidate" and meets != report["absolute_limits_met"]:
            raise ValueError(f"invalid crossing verdict for {name}")
        versions[version] = {
            "data_fingerprint": report["data_fingerprint"], "frames": frames, "gap_count": 0,
            "crossings": report[side]["score"], "confirmation_delay_us": report[f"{side}_confirmation_delay_us"],
            "crossing_limits_met": meets, "occupancy": region[side],
            "bundle_id": report[f"{side}_bundle_id"],
        }
    live.apply_occupancy_limits({"results": versions})
    if save and args.audit_dir:
        args.audit_dir.mkdir(parents=True, exist_ok=True)
        gram.write_json(args.audit_dir / f"{name}.json", report)
    changes = report["reference_changes"]
    details = {}
    if candidate == 10:
        details = {"recovered": len(changes["recovered"]), "lost": len(changes["lost"]),
                   "crossings_passed": report["crossings_passed"], "occupancy_passed": areas["passed"],
                   "regression": report["overall_regression"] or bool(report["regressed_scenes"])}
        if save and motion is not None:
            details["presence_control"] = presence_control(args, scratch, name, bundle, recording, truth, report)
    return {"recording_sha256": live.sha256(recording), "passed": report["passed"], **details,
            "negative_control": negative, "failed_occupancy_checks": region["failed_checks"], **versions}


def compare(args, scratch, name, images, groups, digest, motion, *, save=False):
    recording = scratch / "frames.ndjson"
    gram.write_detection_frames(images, groups, digest, recording, camera=name.lower(),
                                fps=ua.FPS, collect_predictions=False)
    if args.candidate_schema >= 9:
        negative = (SEQUENCES | ADDITIONAL | VALIDATION)[name].crossings == 0
        return compare_audit(args, scratch, name, recording, digest, motion, len(images), negative, save=save)
    versions = {}
    for schema in (7, 8):
        bundle = live.urban_bundle(digest, motion, schema=schema)
        bundle["cameras"][0]["id"] = name.lower()
        gram.write_json(scratch / "bundle.json", bundle)
        result = live.score(args.exe, scratch, scratch / "bundle.json", recording)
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
    occupancy, truth, manual, ignored, reversals = annotations(labels, name, spec)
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
        "full_frame": compare(args, scratch, name, images, groups, detector.digest, motion, save=True),
        "without_ignored_centers": compare(args, scratch, name, images, filtered, detector.digest, motion),
        "manual_boxes": compare(args, scratch, name, images, manual, spec.xml_sha256, motion),
    }
    version = f"v{args.candidate_schema}"
    selected = variants["full_frame"][version]
    for variant in variants.values():
        control = variant[version]
        if (control["crossings"]["tp"] + control["crossings"]["fn_count"] != len(truth)
                or control["data_fingerprint"] != selected["data_fingerprint"]
                or any(control["occupancy"][key] != selected["occupancy"][key]
                       for key in ("labelled_us", "observed_us", "observed_windows"))):
            raise ValueError(f"control timeline changed for {name}")
    return {
        **{key: value for key, value in spec._asdict().items() if key != "always_occupied"},
        **({"near_line_reversals": reversals} if args.candidate_schema >= 10 else {}),
        "sampled_frames": len(images),
        "labelled_intervals": len(occupancy), "occupied_intervals": sum(row["occupied"] for row in occupancy),
        "ignored_rectangles": len(ignored),
        "removed_detections": sum(map(len, groups)) - sum(map(len, filtered)),
        "passed": variants["full_frame"].get("passed", selected["crossing_limits_met"] and selected["occupancy_limits_met"]),
        **variants,
    }


def run(args):
    from video import load_detector

    expected = MODEL_DIGESTS[args.detector]
    width = ua.INPUT_SIDES[args.detector]
    if live.sha256(args.model) != expected:
        raise ValueError(f"expected the pinned {args.detector} weights")
    detector = load_detector(args.detector, str(args.model), threads=1, width=width)
    if detector.width != width or detector.digest != expected:
        raise ValueError("unexpected detector input or weights")
    motion = live.read_motion_rule(Path("examples/urban1-motion.json"))
    schema = 9 if args.candidate_schema == 10 else 8
    bundle = live.urban_bundle(expected, motion, schema=schema)
    protocol_sha = V10_PROTOCOLS[args.detector] if args.candidate_schema == 10 else PROTOCOL_SHA256
    # Pin the shared bundle and limits without depending on JSON whitespace.
    protocol = [bundle, CROSSING_LIMITS, live.OCCUPANCY_LIMITS, ua.FPS, STRIDE, ua.WIDTH, ua.HEIGHT]
    canonical = json.dumps(protocol, sort_keys=True, separators=(",", ":")).encode()
    if hashlib.sha256(canonical).hexdigest() != protocol_sha:
        raise ValueError("holdout rules or evaluation limits changed")
    expanded = args.candidate_schema >= 9
    if args.candidate_schema == 10:
        development, additional = SEQUENCES | ADDITIONAL, VALIDATION
        selection = ("Six development clips. The two shortest remaining cloudy sequences and all remaining "
                     "rainy sequences with a stable camera and consecutive labels starting at frame one.")
    else:
        development, additional = SEQUENCES, ADDITIONAL if expanded else {}
        selection = ("Two development sequences, two further cloudy sequences, a rainy one with both states "
                     "and a rainy negative control." if expanded else
                     "The sole sunny and shortest cloudy stable test sequences with consecutive labels.")
    collection = development | additional
    xml = args.archive / "ua-test-xml.zip" if args.archive.is_dir() else args.archive
    with ZipFile(xml) as labels, tempfile.TemporaryDirectory() as tmp:
        scenes = {name: evaluate(args, Path(tmp), labels, detector, motion, name, spec)
                  for name, spec in collection.items()}
    return {
        "dataset": "UA-DETRAC test",
        "source": "https://www.kaggle.com/datasets/bratjay/ua-detrac-orig",
        "selection": selection,
        **({"baseline_schema": args.candidate_schema - 1, "candidate_schema": args.candidate_schema,
            "max_metric_regression": LIMITS["max_metric_regression"],
            "development": list(development), "additional": list(additional),
            "additional_passed": sum(scenes[key]["passed"] for key in additional)} if expanded else {}),
        "protocol_sha256": protocol_sha,
        "source_fps": ua.FPS, "stride": STRIDE, "sampled_fps": ua.FPS / STRIDE,
        "width": ua.WIDTH, "height": ua.HEIGHT, "workers": args.workers, "threads_per_inference": 1,
        "detector": args.detector, "input_width": width, "model_sha256": detector.digest,
        "line": gram.LINE, "region": gram.REGION, "motion": motion,
        "minimum_score": bundle["minimum_score"], "stable_frames": bundle["stable_frames"],
        "max_gap_us": bundle["max_gap_us"], "window_us": bundle["window_us"],
        "crossing_limits": CROSSING_LIMITS, "occupancy_limits": live.OCCUPANCY_LIMITS,
        "gate": (f"All full-frame v{args.candidate_schema} audits must pass. Negative controls require zero crossings."
                 if expanded else "Both full-frame v8 runs must pass crossing and occupancy limits."),
        "controls": "Remove detections centered in XML ignore rectangles, or use manual boxes without track IDs.",
        **({"presence_control": "Disable motion on the full-frame candidate. The main gate stays unchanged."}
           if args.candidate_schema == 10 else {}),
        "passed": all(scene["passed"] for scene in scenes.values()), "scenes": scenes,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, required=True, help="original ZIP or directory of scene ZIPs")
    parser.add_argument("--model", type=Path)
    parser.add_argument("--detector", choices=tuple(MODEL_DIGESTS), default="yolox-tiny")
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--workers", type=int, default=8)
    parser.add_argument("--candidate-schema", type=int, choices=(8, 9, 10), default=8)
    parser.add_argument("--audit-dir", type=Path, help="write full-frame audit reports for the workbench")
    parser.add_argument("--output", type=Path, required=True, help="destination JSON file")
    args = parser.parse_args()
    if args.audit_dir and args.candidate_schema < 9:
        parser.error("--audit-dir requires --candidate-schema 9 or later")
    if args.detector != "yolox-tiny" and args.candidate_schema != 10:
        parser.error("the published v8 and v9 comparisons require yolox-tiny")
    if args.model is None:
        args.model = Path("_build/data") / (args.detector.replace("-", "_") + ".onnx")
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
        selected = scene["full_frame"][f"v{args.candidate_schema}"]
        print(name, "crossings", selected["crossing_limits_met"], "occupancy", selected["occupancy_limits_met"])
    return 0 if report["passed"] else 3


if __name__ == "__main__":
    raise SystemExit(main())
