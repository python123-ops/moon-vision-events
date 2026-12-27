"""Evaluate every stable night sequence in the UA-DETRAC test split with fixed models or rules."""

import argparse
import hashlib
import json
import math
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext
from itertools import product
from pathlib import Path
from zipfile import BadZipFile, ZipFile

import gram
import gram_live
import verify_crossings as crossings


WIDTH, HEIGHT, FPS = 960, 540, 25
ANNOTATIONS_FILE = "annotations.json"
STRIDES = (5, 2, 1)
INPUT_SIDES = {"yolox-tiny": 416, "yolox-s": 640}
MODELS = tuple(INPUT_SIDES)
TEST_XML = "DETRAC-Test-Annotations-XML/DETRAC-Test-Annotations-XML"
IMAGES = "DETRAC-Images/DETRAC-Images"
LABELS = {
    "MVI_40742": "0364d4428215e98a59264a540d2b8f7218a3b0c488bc271d093fa53d439a0610",
    "MVI_40743": "c8a8ee2411df9feaa1482bb3f9b39e9be52a0e7184a77e321a3b4a7c0a3e11c6",
    "MVI_40772": "5eb7f2f1b261b5dad226b2aae59e984a45fad86ec4088791c51ee21156945b9f",
    "MVI_40773": "10454921ec353499ef85ff0b83f8e67b9a692809d0d5be8eaeec4db45dc5f175",
    "MVI_40774": "dc676601b1abd60dced781ee4ec85f730ee73c9d12c9f0b11d2b36580cbf133f",
    "MVI_40775": "db6bb521552b2d665f5f0f910cdcdff46df78ecb643343418caa6c40af1719e5",
    "MVI_40792": "141479733d4b252b0d8cf522a6e028300a7cbe8324e6905bab0e87bf23332d77",
    "MVI_40793": "4722cf82de9c036745a7b4ab3e727a8a068a4f1a1e3d9238a44158c97b2a5242",
}


IMAGE_DIGESTS = {
    "MVI_40742": "f0ee0007faa0c683042dc20d65074cd9522e31de7fe0ca07ea5e43f5e7d7fda8",
    "MVI_40743": "79c0b2b5898beeb068f080cce3fdd4e1e755ac39c086c0ef02e9f6ad59730dbe",
    "MVI_40772": "c551919dd4fbd093608df69e1cdacb6ceecede17d4bc5755933bba9783e3f3e8",
    "MVI_40773": "a20f09b387333eac5a0fdd69cd43f1b349544bc82ce32900efdb60f9da0fe08e",
    "MVI_40774": "ffe71530065edb0173ea1e5416c28aad41c145746256cbc72329dab407236be6",
    "MVI_40775": "66617dfaed3fa08c979315fc8295391433e395faa611ff89a30fc9c51031d127",
    "MVI_40792": "fdb05c5fdddb0a75383133a0e31d52d9f628c61cb749a25e268566d80feecefc",
    "MVI_40793": "091d81d40fcde4b6d6a5f44c44a6c5e4f5249a7e126845fa073a261916e7b906",
}


def stable_night(attributes):
    return (attributes is not None and attributes.get("camera_state") == "stable"
            and attributes.get("sence_weather") == "night")


def validate_split(archive):
    members = [key for key in archive.namelist() if key.startswith(TEST_XML + "/") and key.endswith(".xml")]
    if len(set(members)) != 40 or len(members) != 40:
        raise ValueError("expected all 40 UA-DETRAC test annotations")
    selected = set()
    for key in members:
        with archive.open(key) as xml:
            headers = ET.iterparse(xml, events=("start",))
            attributes = next((node for _, node in headers if node.tag == "sequence_attribute"), None)
            if attributes is None:
                raise ValueError(f"missing sequence attributes in {key}")
            if stable_night(attributes):
                selected.add(key)
    if selected != {f"{TEST_XML}/{name}.xml" for name in LABELS}:
        raise ValueError("stable night selection differs from the pinned test split")


def read_labels(archive, name):
    raw = archive.read(f"{TEST_XML}/{name}.xml")
    if hashlib.sha256(raw).hexdigest() != LABELS[name]:
        raise ValueError(f"unexpected test annotations for {name}")
    return ET.fromstring(raw)


def recording_name(name, model):
    return f"{name}-{model}.ndjson"


def capture(archive_path, data, output, model, workers, digest):
    from video import load_detector

    weights = data / (model.replace("-", "_") + ".onnx")
    if gram_live.sha256(weights) != digest:
        raise ValueError(f"unexpected weights for {model}")
    detector = load_detector(model, str(weights), threads=1, width=INPUT_SIDES[model])
    if detector.width != INPUT_SIDES[model]:
        raise ValueError("detector input dimensions changed")
    if detector.digest != digest:
        raise ValueError("model changed while loading")
    files = {}
    parts = archive_path.is_dir()
    with ZipFile(archive_path / "ua-test-xml.zip" if parts else archive_path) as labels:
        for name in LABELS:
            count = len(read_labels(labels, name).findall("frame"))
            images = [{"id": n, "width": WIDTH, "height": HEIGHT} for n in range(1, count + 1)]
            path = output / recording_name(name, model)
            fingerprint = hashlib.sha256()

            def encoded():
                for item in images:
                    member = f"{IMAGES}/{name}/img{item['id']:05d}.jpg"
                    raw = archive.read(member)
                    fingerprint.update(hashlib.sha256(raw).digest())
                    yield member, raw

            with ZipFile(archive_path / f"{name}.zip") if parts else nullcontext(labels) as archive:
                groups = gram.infer_jpegs(detector, encoded(), workers, WIDTH, HEIGHT)
                gram.write_detection_frames(images, groups, digest, path, camera=name.lower(),
                                            fps=FPS, collect_predictions=False)
            if fingerprint.hexdigest() != IMAGE_DIGESTS[name]:
                raise ValueError(f"image digest mismatch for {name}")
            files[name] = {"images_sha256": fingerprint.hexdigest(), "detections_sha256": gram_live.sha256(path)}
            print(model, name, count, flush=True)
    return files


def rectangle(element):
    if element is None:
        raise ValueError("a labelled target has no rectangle")
    x, y, w, h = (float(element.attrib[field]) for field in ("left", "top", "width", "height"))
    if not all(map(math.isfinite, (x, y, w, h))) or w <= 0 or h <= 0:
        raise ValueError("invalid UA-DETRAC rectangle")
    box = gram.box_clip((x, y, x + w, y + h), WIDTH, HEIGHT)
    if box is None:
        raise ValueError("UA-DETRAC rectangle outside the image")
    return box


def included(box, ignored):
    x, y = (box[0] + box[2]) / 2, (box[1] + box[3]) / 2
    return not any(left <= x < right and top <= y < bottom for left, top, right, bottom in ignored)


def annotate(exe, scratch, camera, frames):
    """Derive references at the source frame rate before sampling any detections."""
    path = scratch / ANNOTATIONS_FILE
    with path.open("w", encoding="utf-8") as output:
        json.dump({"camera_id": camera, "session_id": camera, "width": WIDTH, "height": HEIGHT,
                   "fps": FPS, "line": gram.LINE, "region": gram.REGION, "frames": frames}, output,
                  separators=(",", ":"), allow_nan=False)
    proc = subprocess.run([exe, "annotate", path], capture_output=True)
    if proc.returncode:
        raise ValueError(proc.stderr.decode(errors="replace"))
    return json.loads(proc.stdout)


def reference_data(tree, name, exe, scratch, stride):
    """Keep source labels intact for scoring. Only the manual box control uses the stride."""
    ignored = [rectangle(box) for box in tree.findall("ignored_region/box")]
    labels, manual = [], []
    for index, frame in enumerate(tree.iterfind("frame")):
        targets = [{"track_id": int(target.attrib["id"]), "xyxy": rectangle(target.find("box"))}
                   for target in frame.findall("target_list/target")]
        labels.append({"frame_no": int(frame.attrib["num"]), "targets": targets})
        if index % stride == 0:
            manual.append([{"xyxy": target["xyxy"], "class_id": 1, "score": 0.99} for target in targets])
    return annotate(exe, scratch, name.lower(), labels), manual, ignored


def annotations(tree, name, exe, scratch):
    if tree.get("name") != name or not stable_night(tree.find("sequence_attribute")):
        raise ValueError(f"{name} is not a stable night sequence")
    report, manual, ignored = reference_data(tree, name, exe, scratch, 1)
    truth = report["crossings"]
    if not truth:
        raise ValueError(f"no reference crossings for {name}")
    return truth, manual, ignored


def valid_detection(row):
    if not isinstance(row, dict) or type(row.get("class_id")) is not int or row["class_id"] != 1:
        return False
    box, score = row.get("xyxy"), row.get("score")
    if not isinstance(box, list) or len(box) != 4 or type(score) not in (int, float) or not 0 <= score <= 1:
        return False
    return (all(type(v) in (int, float) for v in box)
            and 0 <= box[0] < box[2] <= WIDTH and 0 <= box[1] < box[3] <= HEIGHT)


def read_recording(path, name, digest, count, metadata):
    if metadata["images_sha256"] != IMAGE_DIGESTS[name] or metadata["detections_sha256"] != gram_live.sha256(path):
        raise ValueError(f"input digest mismatch for {name}")
    expected = {"kind": "frame", "schema_version": 1, "camera_id": name.lower(), "session_id": name.lower(),
                "width": WIDTH, "height": HEIGHT, "model_sha256": digest}
    with path.open(encoding="utf-8") as source:
        for seq in range(1, count + 1):
            line = source.readline()
            if not line:
                raise ValueError(f"missing frame in {name} at index {seq}")
            row = json.loads(line)
            if (not isinstance(row, dict) or row.get("seq") != seq or type(row.get("seq")) is not int
                    or type(row.get("pts_us")) is not int or row["pts_us"] != gram.frame_time_us(seq - 1, FPS)
                    or any(row.get(key) != value for key, value in expected.items())
                    or not isinstance(row.get("detections"), list) or len(row["detections"]) > 128
                    or not all(map(valid_detection, row["detections"]))):
                raise ValueError(f"invalid frame in {name} at index {seq}")
            yield row["detections"]
        if source.read(1):
            raise ValueError(f"unexpected extra frames in {name}")


def resample(stream, name, groups, model, stride, ignored):
    removed = 0
    for index, detections in enumerate(groups):
        if index % stride:
            continue
        keep = [row for row in detections if included(row["xyxy"], ignored)]
        removed += len(detections) - len(keep)
        row = {"kind": "frame", "schema_version": 1, "camera_id": name.lower(), "session_id": name.lower(),
               "width": WIDTH, "height": HEIGHT, "seq": index // stride + 1,
               "pts_us": gram.frame_time_us(index, FPS), "model_sha256": model, "detections": keep}
        stream.write(json.dumps(row, separators=(",", ":"), allow_nan=False) + "\n")
    return removed


def bundle(model, schema=6):
    config = gram.bundle_for(model, 0.1)
    cameras = [config["cameras"][0] | {"id": name.lower(), "regions": []} for name in LABELS]
    return config | {"schema_version": schema, "cameras": cameras}


def score_control(exe, scratch, path, timeline, model, dest, schema):
    config = scratch / "control.json"
    gram.write_json(config, bundle(model, schema))
    run = subprocess.run([exe, "score", config, path, scratch / "truth.json"], capture_output=True, text=True)
    if run.returncode not in (0, 3):
        raise ValueError(f"manual box replay failed: {run.stderr}")
    result = json.loads(run.stdout)
    if result["data_fingerprint"] != timeline or result["gap_count"]:
        raise ValueError("manual control did not cover the same source frames")
    gram.write_json(dest, result | {"diagnostic_only": True})
    return result["crossings"]


def compact(report):
    rows = {scene["camera_id"]: scene["metrics"] for scene in report["scenes"]}
    if set(rows) != {name.lower() for name in LABELS}:
        raise ValueError("incomplete per-camera score")
    passed = [name for name, score in rows.items()
              if score["f1"] >= crossings.LIMITS["minimum_f1"] and score["count_wape"] is not None
              and score["count_wape"] <= crossings.LIMITS["maximum_count_wape"]]
    return {"score": report["score"], "cameras_meeting_absolute_limits": sorted(passed), "cameras": rows}


def compare_rules(args, dest, scratch, tag, path, model, truth, detector_report, side):
    """Replay identical boxes and verify that both comparisons produced identical candidate events."""
    before, after = bundle(model, args.bundle_schema - 1), bundle(model, args.bundle_schema)
    report = crossings.run_comparison(args.exe, scratch, tag, before, after, path, path, truth,
                                      detector_report["frames"])
    if (report["candidate_bundle_id"] != detector_report[f"{side}_bundle_id"]
            or report["data_fingerprint"] != detector_report["data_fingerprint"]
            or report["candidate_gap_count"] or report["candidate"] != detector_report[side]):
        raise ValueError(f"inconsistent target events in {tag}")
    gram.write_json(dest / f"{tag}-compare.json", report)
    changes = report["reference_changes"]
    regressions = {f"{row['camera_id']}/{row['session_id']}": row["metrics"] for row in report["baseline"]["scenes"]
                   if f"{row['camera_id']}/{row['session_id']}" in report["regressed_scenes"]}
    return {"baseline_bundle_id": report["baseline_bundle_id"], "candidate_bundle_id": report["candidate_bundle_id"],
            "baseline_score": report["baseline"]["score"], "recovered": len(changes["recovered"]),
            "lost": len(changes["lost"]), "missed_by_both": changes["missed_by_both"],
            "baseline_for_regressions": regressions,
            "absolute_limits_met": report["absolute_limits_met"], "overall_regression": report["overall_regression"],
            "regressed_scenes": report["regressed_scenes"], "passed": report["passed"]}


def gate_summary(results, schema):
    if not results:
        raise ValueError("empty night evaluation")
    detector_passed = all(row["upgrade_passed"] for row in results)
    if schema == 6:
        return {"passed": detector_passed}
    by_model = {}
    for model in MODELS:
        failed = [f"{row['scope']}-stride{row['stride']}" for row in results
                  if not row["rule_upgrades"][model]["passed"]]
        by_model[model] = {"passed_cases": len(results) - len(failed), "total_cases": len(results),
                           "failed_cases": failed}
    rules_passed = all(not stats["failed_cases"] for stats in by_model.values())
    return {"passed": detector_passed and rules_passed, "detector_upgrade_passed": detector_passed,
            "passed_detector_cases": sum(row["upgrade_passed"] for row in results),
            "total_detector_cases": len(results), "rule_upgrade_passed": rules_passed,
            "baseline_bundle_schema": schema - 1, "rule_upgrades_by_model": by_model,
            "passed_rule_cases": sum(stats["passed_cases"] for stats in by_model.values()),
            "total_rule_cases": len(results) * len(MODELS)}


def evaluate(args, dest, scratch, recordings, metadata, models):
    schema = args.bundle_schema
    truth, scenes, files = [], {}, {}
    archive = args.archive / "ua-test-xml.zip" if args.archive.is_dir() else args.archive
    with ZipFile(archive) as labels:
        for name in LABELS:
            references, manual, ignored = annotations(read_labels(labels, name), name, args.exe, scratch)
            scenes[name] = (manual, ignored)
            truth.extend(references)
            files[name] = {"annotated_frames": len(manual), "reference_crossings": len(references),
                           "ignored_regions": len(ignored), "xml_sha256": LABELS[name],
                           "images_sha256": IMAGE_DIGESTS[name],
                           "detections_sha256": {m: metadata[m][name]["detections_sha256"] for m in MODELS}}
    control_id = hashlib.sha256("".join(LABELS.values()).encode("ascii")).hexdigest()
    results = []
    for stride, scope in product(STRIDES, ("full", "masked")):
        tag = f"night-{scope}-stride{stride}"
        paths, removed = {}, {}
        for model in (*MODELS, "manual"):
            removed[model] = 0
            paths[model] = scratch / f"{model}.ndjson"
            with paths[model].open("w", encoding="utf-8", newline="\n") as stream:
                for name, (manual, ignored) in scenes.items():
                    excluded = ignored if scope == "masked" else []
                    if model == "manual":
                        groups, digest = manual, control_id
                    else:
                        digest = models[model]
                        groups = read_recording(recordings / recording_name(name, model), name, digest,
                                                len(manual), metadata[model][name])
                    removed[model] += resample(stream, name, groups, digest, stride, excluded)
        frames = sum(len(range(0, len(manual), stride)) for manual, _ in scenes.values())
        tiny, large = MODELS
        report = crossings.run_comparison(args.exe, scratch, tag, bundle(models[tiny], schema),
                                          bundle(models[large], schema), paths[tiny], paths[large], truth, frames)
        if scope == "masked" and report["data_fingerprint"] != results[-1]["timeline_sha256"]:
            raise ValueError("ignore regions changed the timeline")
        if report["candidate_gap_count"]:
            raise ValueError("unexpected gaps in the night replay")
        gram.write_json(dest / f"{tag}-compare.json", report)
        control = score_control(args.exe, scratch, paths["manual"], report["data_fingerprint"],
                                control_id, dest / f"{tag}-manual.json", schema)
        row = {"scope": scope, "fps": FPS / stride, "stride": stride, "sampled_frames": frames, "references": len(truth),
               "timeline_sha256": report["data_fingerprint"], "upgrade_passed": report["passed"],
               "removed_boxes": removed, "absolute_limits_met": report["absolute_limits_met"],
               "overall_regression": report["overall_regression"], "regressed_scenes": report["regressed_scenes"],
               tiny: compact(report["baseline"]), large: compact(report["candidate"]),
               "manual_diagnostic_only": compact(control)}
        if schema >= 7:
            row["rule_upgrades"] = {
                name: compare_rules(args, dest, scratch, f"{tag}-{name}-v{schema - 1}-v{schema}",
                                    paths[name], models[name], truth, report, side)
                for name, side in ((tiny, "baseline"), (large, "candidate"))
            }
        results.append(row)
        print(tag, row[tiny]["score"], row[large]["score"], flush=True)
    gates = gate_summary(results, schema)
    option = f" --bundle-schema {schema}" if schema >= 7 else ""
    return {"schema_version": 1, "dataset": "https://www.kaggle.com/datasets/bratjay/ua-detrac-orig",
            "selection": "All stable night sequences in the test split. Only annotated frames are evaluated.",
            "test_sequences": 40, "annotated_frames": sum(item["annotated_frames"] for item in files.values()),
            "reference_crossings": len(truth), "image_size": [WIDTH, HEIGHT],
            "reference": "Interpolate bottom centres of the same annotated ID at most two source frames apart.",
            "ignore_policy": "Masked runs exclude observed box centres in XML ignore regions before tracking, including the manual control. Reference events are unchanged.",
            "source_fps": FPS, "minimum_score": 0.1, "stable_frames": 2, "line": gram.LINE,
            "limits": crossings.LIMITS, "bundle_schema": schema,
            "reproduction": {
                "inference": "CPU, one ONNX thread per model. Deterministic frame selection.",
                "model_input_sides": INPUT_SIDES,
                "models": [f"python scripts/fetch-demo.py --model-only --detector {model}" for model in MODELS],
                "evaluate": "python scripts/verify_night.py --archive _build/data/ua-detrac-orig.zip "
                            f"--workers 8{option} --output _build/acceptance/ua-recordings",
                "replay": "python scripts/verify_night.py --archive _build/data/ua-detrac-orig.zip "
                          f"--reuse-recordings _build/acceptance/ua-recordings{option} --output _build/acceptance/night-v{schema}",
            },
            "baseline": MODELS[0], "candidate": MODELS[1], "model_sha256": models, "sources": files,
            **gates, "results": results}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", required=True, type=Path, help="UA-DETRAC original ZIP or directory of scene ZIPs")
    parser.add_argument("--data", type=Path, default=Path("_build/data"))
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--workers", type=int, default=4, help="JPEG workers per model, one CPU thread per ONNX call")
    parser.add_argument("--reuse-recordings", type=Path)
    parser.add_argument("--bundle-schema", type=int, choices=(6, 7, 8, 9, 10), default=6,
                        help="schemas 7 and later compare against the prior schema for each fixed detector")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if not 1 <= args.workers <= 16:
        parser.error("--workers must be between 1 and 16")
    try:
        args.output.mkdir(parents=True, exist_ok=True)
        archive = args.archive / "ua-test-xml.zip" if args.archive.is_dir() else args.archive
        with ZipFile(archive) as labels:
            validate_split(labels)
        pinned = crossings.read_json(crossings.ROOT / "verification/high-rate.json")["offline_urban1"]
        models = {model: pinned[model]["model_sha256"] for model in MODELS}
        with tempfile.TemporaryDirectory(dir=args.output) as temp, tempfile.TemporaryDirectory() as scratch:
            dest = Path(temp)
            recordings = args.reuse_recordings or dest
            if args.reuse_recordings:
                metadata = crossings.read_json(recordings / "recordings.json")
            else:
                with ThreadPoolExecutor(max_workers=2) as pool:
                    jobs = {m: pool.submit(capture, args.archive, args.data, dest, m, args.workers, models[m])
                            for m in MODELS}
                    metadata = {model: job.result() for model, job in jobs.items()}
                gram.write_json(dest / "recordings.json", metadata)
            report = evaluate(args, dest, Path(scratch), recordings, metadata, models)
            gram.write_json(dest / "results.json", report)
            for file in list(dest.iterdir()):
                if file.name != "results.json":
                    file.replace(args.output / file.name)
            (dest / "results.json").replace(args.output / "results.json")
        if args.bundle_schema >= 7:
            print(f"Rule upgrades: {report['passed_rule_cases']}/{report['total_rule_cases']}. "
                  f"Detector changes: {report['passed_detector_cases']}/{report['total_detector_cases']}.")
        return 0 if report["passed"] else 3
    except (BadZipFile, KeyError, OSError, TypeError, ValueError, ImportError, ET.ParseError) as error:
        print(f"night evaluation error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
