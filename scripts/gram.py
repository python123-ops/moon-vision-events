"""Evaluate Urban1 against the manual annotations in the GRAM-RTM development kit."""

import argparse
import collections
import hashlib
import io
import json
import subprocess
import xml.etree.ElementTree as ET
import zlib
from concurrent.futures import ThreadPoolExecutor
from itertools import islice
from pathlib import Path
from tempfile import NamedTemporaryFile
from zipfile import BadZipFile, ZipFile


FPS = 25
STRIDE = 5
URBAN1_FRAMES = 23435
WIDTH, HEIGHT = 600, 360
FRAME_US = 1_000_000 // FPS
SOURCE_FPS = {"Urban1": FPS, "M-30": 30, "M-30-HD": 30}
WINDOW_US = 10_000_000
LINE = (0.03, 0.63, 0.80)
REGION = (0.03, 0.63, 0.76, 0.90)
SOURCE = "https://gram.web.uah.es/data/datasets/rtm/GRAM-RTMv4.zip"
DATASET_SHA256 = "acf7d560f0eb27e45325c35feea3e64d0ad1ba324db62ca0656c8ecf56bffb00"
VEHICLES = {"car", "van", "truck", "big-truck"}
DETECTOR_NAMES = {"ssd": "SSD-MobileNetV1-12", "yolox-tiny": "YOLOX-Tiny", "yolox-s": "YOLOX-S"}


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def box_clip(values, width=WIDTH, height=HEIGHT):
    limits = [width, height, width, height]
    box = [min(float(limit), max(0.0, float(value))) for limit, value in zip(limits, values, strict=True)]
    if box[0] >= box[2] or box[1] >= box[3]:
        return None
    return box


def coco_box(xyxy):
    left, top, right, bottom = xyxy
    return [left, top, right - left, bottom - top]


def anchor(xyxy, width=WIDTH, height=HEIGHT):
    return (xyxy[0] + xyxy[2]) / (2 * width), xyxy[3] / height


def scene_dimensions(scene):
    return {"Urban1": (WIDTH, HEIGHT, URBAN1_FRAMES),
            "M-30": (800, 480, 7520), "M-30-HD": (1200, 720, 9390)}[scene]


def frame_time_us(index, fps):
    """Convert a zero-based source index (possibly interpolated) without accumulating roundoff."""
    return round(index * (1_000_000 / fps))


def ground_truth(archive, stride, *, occupancy_labels=None, scene="Urban1", collect_boxes=True, fps=None):
    if fps is None:
        fps = SOURCE_FPS[scene]
    width, height, frame_count = scene_dimensions(scene)
    camera = scene.lower()
    prefix = f"GRAM-RTMv4/Annotations/{scene}/xml/"
    # The official evaluation scripts pair detection frame i with annotation (i-1).xml.
    index = {int(Path(name).stem) + 1: name for name in archive.namelist()
             if name.startswith(prefix) and name.endswith(".xml")}
    if set(index) != set(range(1, frame_count + 1)):
        raise ValueError(f"incomplete {scene} manual annotation sequence")
    last_sample = frame_time_us((len(index) - 1) // stride * stride, fps)
    references = []
    previous = {}
    images, annotations = [], []
    region_truth = collections.defaultdict(lambda: [0, 0])
    for frame_id, name in sorted(index.items()):
        root = ET.fromstring(archive.read(name))
        if root.find("size") is not None and (
                int(root.findtext("size/width")), int(root.findtext("size/height"))) != (width, height):
            raise ValueError(f"unexpected {scene} dimensions at frame {frame_id}")
        timestamp = frame_time_us(frame_id - 1, fps)
        sampled = (frame_id - 1) % stride == 0
        if sampled:
            images.append({"id": frame_id, "width": width, "height": height})
        occupied = False
        for item in root.findall("object"):
            if item.findtext("class") not in VEHICLES:
                continue
            bbox = box_clip([item.findtext(f"bndbox/{key}") for key in ("xmin", "ymin", "xmax", "ymax")],
                            width, height)
            if bbox is None:
                continue
            x, y = anchor(bbox, width, height)
            occupied |= REGION[0] < x < REGION[2] and REGION[1] < y < REGION[3]
            if sampled and collect_boxes:
                box = coco_box(bbox)
                annotations.append({"id": len(annotations) + 1, "image_id": frame_id,
                                    "category_id": 1, "bbox": box, "area": box[2] * box[3], "iscrowd": 0})
            identity = int(item.findtext("ID"))
            if identity <= 0 or y == LINE[1]:
                continue
            old = previous.get(identity)
            previous[identity] = (frame_id, x, y)
            if old is None or frame_id - old[0] > 2 or (old[2] < LINE[1]) == (y < LINE[1]):
                continue
            fraction = (LINE[1] - old[2]) / (y - old[2])
            crossing_x = old[1] + fraction * (x - old[1])
            if LINE[0] <= crossing_x <= LINE[2]:
                references.append({"camera_id": camera, "session_id": camera,
                                   "rule_id": 1, "direction": "left_to_right" if old[2] > LINE[1] else "right_to_left",
                                   "pts_us": frame_time_us(old[0] - 1 + fraction * (frame_id - old[0]), fps)})
        if timestamp < last_sample:
            end = frame_time_us(frame_id, fps)
            window = region_truth[timestamp // WINDOW_US * WINDOW_US]
            window[0] += end - timestamp
            window[1] += end - timestamp if occupied else 0
            if occupancy_labels is not None:
                if occupancy_labels and occupancy_labels[-1]["occupied"] == occupied:
                    occupancy_labels[-1]["end_us"] = end
                else:
                    occupancy_labels.append({
                        "camera_id": camera, "session_id": camera, "region_id": 1,
                        "start_us": timestamp, "end_us": end, "occupied": occupied,
                    })
    return references, images, annotations, region_truth


def bundle_for(model, confidence, *, camera="urban1"):
    return {
        "schema_version": 1, "model_sha256": model, "minimum_score": confidence,
        "stable_frames": 2, "max_gap_us": 800_000, "window_us": WINDOW_US,
        "cameras": [{
            "id": camera,
            "lines": [{"id": 1, "start": [LINE[0], LINE[1]], "end": [LINE[2], LINE[1]]}],
            "regions": [{"id": 1, "vertices": [[REGION[0], REGION[1]], [REGION[2], REGION[1]],
                                               [REGION[2], REGION[3]], [REGION[0], REGION[3]]]}],
        }],
    }


def detections_for(data, images, model, output):
    groups = collections.defaultdict(list)
    coco = []
    sampled_ids = {image["id"] for image in images}
    for line in data.decode("ascii").splitlines():
        frame, x1, y1, x2, y2, score = line.split()
        frame = int(frame)
        if frame not in sampled_ids:
            continue
        score = float(score)
        bbox = box_clip([x1, y1, x2, y2])
        if bbox is not None and 0 <= score <= 1:
            groups[frame].append({"xyxy": bbox, "score": score, "class_id": 1})
            coco.append({"image_id": frame, "category_id": 1, "bbox": coco_box(bbox), "score": score})
    with output.open("w", encoding="utf-8") as stream:
        for seq, image in enumerate(images, 1):
            frame = image["id"]
            record = {"kind": "frame", "schema_version": 1, "camera_id": "urban1",
                      "session_id": "urban1", "seq": seq, "pts_us": (frame - 1) * FRAME_US,
                      "width": WIDTH, "height": HEIGHT, "model_sha256": model,
                      "detections": groups[frame]}
            stream.write(json.dumps(record, separators=(",", ":")) + "\n")
    return coco


def write_detection_frames(images, groups, model, output, *, camera="urban1", collect_predictions=True, fps=None):
    if fps is None:
        fps = SOURCE_FPS.get(camera.upper(), FPS)
    predictions = []
    temporary = None
    try:
        with NamedTemporaryFile(mode="w", dir=output.parent, encoding="utf-8", newline="\n",
                                suffix=".ndjson.part", delete=False) as stream:
            temporary = Path(stream.name)
            for sequence, (image, detections) in enumerate(zip(images, groups, strict=True), 1):
                frame_id = image["id"]
                record = {"kind": "frame", "schema_version": 1, "camera_id": camera,
                          "session_id": camera, "seq": sequence, "pts_us": frame_time_us(frame_id - 1, fps),
                          "width": image.get("width", WIDTH), "height": image.get("height", HEIGHT),
                          "model_sha256": model, "detections": detections}
                stream.write(json.dumps(record, separators=(",", ":"), allow_nan=False) + "\n")
                if collect_predictions:
                    predictions.extend({"image_id": frame_id, "category_id": 1,
                                        "bbox": coco_box(det["xyxy"]), "score": det["score"]} for det in detections)
        temporary.replace(output)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
    return predictions


def cached_detections(path, images, model, *, scene="Urban1"):
    width, height, frame_count = scene_dimensions(scene)
    fps = SOURCE_FPS[scene]
    wanted = iter(image["id"] for image in images)
    target = next(wanted, None)
    previous = -1
    expected = {"kind": "frame", "schema_version": 1, "camera_id": scene.lower(),
                "session_id": scene.lower(), "width": width, "height": height, "model_sha256": model}
    with path.open(encoding="utf-8") as stream:
        for sequence, raw in enumerate(stream, 1):
            row = json.loads(raw)
            if not isinstance(row, dict):
                raise ValueError(f"invalid cached {scene} frame on line {sequence}")
            pts = row.get("pts_us")
            detections = row.get("detections")
            if ({key: row.get(key) for key in expected} != expected or type(row.get("seq")) is not int
                    or row["seq"] != sequence
                    or type(pts) is not int or not previous < pts < frame_time_us(frame_count, fps)
                    or not isinstance(detections, list) or len(detections) > 128):
                raise ValueError(f"invalid cached {scene} frame on line {sequence}")
            previous = pts
            index = round(pts * fps / 1_000_000)
            if pts != frame_time_us(index, fps):
                raise ValueError(f"invalid cached {scene} timestamp on line {sequence}")
            frame_id = index + 1
            if target is None or frame_id < target:
                continue
            if frame_id != target:
                raise ValueError(f"cache lacks sampled {scene} frame {target}")
            yield detections
            target = next(wanted, None)
    if target is not None:
        raise ValueError(f"cache ends before sampled {scene} frame {target}")


def ordered_inference(infer, encoded, workers):
    if workers == 1:
        yield from map(infer, encoded)
        return
    with ThreadPoolExecutor(max_workers=workers) as pool:
        while batch := list(islice(encoded, 2 * workers)):
            # Bound pending frames and emit in source order.
            yield from pool.map(infer, batch)


def infer_jpegs(detector, encoded, workers, width, height):
    import av

    def infer(item):
        name, data = item
        with av.open(io.BytesIO(data), format="mjpeg") as source:
            frame = next(source.decode(video=0), None)
        if frame is None or (frame.width, frame.height) != (width, height):
            raise ValueError(f"invalid JPEG or unexpected image dimensions in {name}")
        return detector.detect(frame)

    return ordered_inference(infer, encoded, workers)


def infer_images(path, model, images, output, detector_name, workers, threads, *,
                 scene="Urban1", collect_predictions=True):
    from video import load_detector

    width, height, _ = scene_dimensions(scene)
    detector = load_detector(detector_name, str(model), threads=threads, width=640)
    with ZipFile(path) as archive:
        if len(archive.namelist()) != len(set(archive.namelist())):
            raise ValueError(f"duplicate entries in {scene} image archive")

        def encoded_frames():
            for image in images:
                name = f"{scene}/image{image['id']:06d}.jpg"
                try:
                    data = archive.read(name)
                except (BadZipFile, KeyError, zlib.error) as error:
                    raise ValueError(f"cannot read {scene} frame {name}") from error
                yield name, data

        groups = infer_jpegs(detector, encoded_frames(), workers, width, height)
        predictions = write_detection_frames(images, groups, detector.digest, output, camera=scene.lower(),
                                             fps=SOURCE_FPS[scene], collect_predictions=collect_predictions)
    return detector.digest, predictions


def run_suite(executable, out, references, frame_count, region_truth, detector_description, stride):
    base = out / "bundle.json"
    candidate = out / "candidate.json"
    rows = out / "detections.ndjson"
    truth = out / "truth.json"
    process = subprocess.run(
        [str(executable), "compare", str(base), str(candidate), str(rows), str(rows), str(truth)],
        capture_output=True, text=True, check=False,
    )
    if process.returncode != 3:
        raise RuntimeError(f"the release gate returned {process.returncode} for the blind candidate: {process.stderr}")
    compared = json.loads(process.stdout)
    write_json(out / "compare.json", compared)

    def capture(command, path):
        with path.open("wb") as stream:
            subprocess.run([str(executable), *command], check=True, stdout=stream)

    capture(["bbox", str(out / "coco.json"), str(out / "predictions.json")], out / "boxes.json")
    capture(["replay", str(base), str(rows)], out / "events.ndjson")
    occupancy = collections.defaultdict(lambda: [0, 0])
    with (out / "events.ndjson").open(encoding="utf-8") as records:
        for row in records:
            record = json.loads(row)
            if record["kind"] == "occupancy":
                window = record["data"]
                tally = occupancy[int(window["window_start_us"])]
                tally[0] += int(window["observed_us"])
                tally[1] += int(window["occupied_us"])
    total_expected = sum(a for a, _ in region_truth.values())
    total_observed = sum(a for a, _ in occupancy.values())
    ratios = []
    for start, (duration, expected) in region_truth.items():
        observed, occupied = occupancy[start]
        if observed:
            ratios.append(abs(occupied / observed - expected / duration))
    box_report = json.loads((out / "boxes.json").read_text(encoding="utf-8"))
    baseline = compared["baseline"]["score"]
    report = {
        "source": SOURCE, "data_sha256": DATASET_SHA256, "sequence": "Urban1",
        "nominal_source_fps": FPS, "sample_stride": stride, "sampled_frames": frame_count,
        "detector": detector_description,
        "reference_crossings": len(references), "line_normalized": LINE,
        "baseline": baseline, "candidate": compared["candidate"]["score"],
        "candidate_rejected": not compared["passed"],
        "relative_regression": compared["overall_regression"],
        "boxes": box_report.get("summary", box_report.get("metrics")),
        "occupancy_window_mae": sum(ratios) / len(ratios) if ratios else None,
        "occupancy_coverage_fraction": total_observed / total_expected,
        "target_f1": 0.90, "target_count_wape": 0.10,
    }
    write_json(out / "results.json", report)
    print(json.dumps(report, indent=2))


def compare_bundle_versions(executable, out, bundle):
    updated = out / "bundle-v2.json"
    write_json(updated, bundle | {"schema_version": 2})
    rows = out / "detections.ndjson"
    compared = subprocess.run(
        [str(executable), "compare", str(out / "bundle.json"), str(updated),
         str(rows), str(rows), str(out / "truth.json")],
        capture_output=True, check=False,
    )
    if compared.returncode not in (0, 3):
        raise RuntimeError(compared.stderr.decode(errors="replace"))
    (out / "bundle-versions.json").write_bytes(compared.stdout)
    result = json.loads(compared.stdout)
    print(json.dumps({"baseline": result["baseline"]["score"],
                      "candidate": result["candidate"]["score"],
                      "compare_exit": compared.returncode}, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--labels", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--exe", type=Path)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--images", type=Path, help="official Urban1 image ZIP")
    source.add_argument("--reuse-detections", type=Path,
                        help="reuse a recorded Urban1 detection stream that covers the requested sample")
    parser.add_argument("--model", type=Path, help="ONNX weights for inference or cache validation")
    parser.add_argument("--detector", choices=DETECTOR_NAMES, default="ssd")
    parser.add_argument("--workers", type=int, default=1, help="concurrent offline frame inference")
    parser.add_argument("--threads", type=int, default=2, help="ONNX Runtime intra-op threads")
    parser.add_argument("--sample-stride", type=int, default=STRIDE,
                        help="keep every Nth source frame while leaving the crossing labels fixed (default: 5)")
    parser.add_argument("--oracle", action="store_true",
                        help="feed manual boxes to isolate tracking and time-sampling errors")
    parser.add_argument("--compare-bundle-versions", action="store_true",
                        help="also compare bundle schemas 1 and 2 on the same detection frames")
    args = parser.parse_args()
    model_input = args.images or args.reuse_detections
    if bool(model_input) != bool(args.model):
        parser.error("--images or --reuse-detections requires --model")
    if args.oracle and model_input:
        parser.error("--oracle is a separate diagnostic from model inference or reuse")
    if not (1 <= args.workers <= 16 and 1 <= args.threads <= 16):
        parser.error("--workers and --threads must be between 1 and 16")
    if args.compare_bundle_versions and not args.exe:
        parser.error("--compare-bundle-versions requires --exe")
    if not 1 <= args.sample_stride < URBAN1_FRAMES:
        parser.error("--sample-stride must retain at least two Urban1 frames")
    frames = args.output / "detections.ndjson"
    if args.reuse_detections and args.reuse_detections.resolve() == frames.resolve():
        parser.error("write resampled detections to a different output directory")
    with args.labels.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != DATASET_SHA256:
            raise ValueError("GRAM-RTM development kit checksum mismatch")
    args.output.mkdir(parents=True, exist_ok=True)
    with ZipFile(args.labels) as archive:
        references, images, annotations, region_truth = ground_truth(archive, args.sample_stride)
        write_json(args.output / "truth.json", references)
        data = archive.read("GRAM-RTMv4/Results/Detection/Urban1/detection_results.txt")
    if args.images:
        detector, coco = infer_images(args.images, args.model, images, frames, args.detector,
                                      args.workers, args.threads)
        description = {"name": DETECTOR_NAMES[args.detector], "sha256": detector}
    elif args.reuse_detections:
        with args.model.open("rb") as stream:
            detector = hashlib.file_digest(stream, "sha256").hexdigest()
        groups = cached_detections(args.reuse_detections, images, detector)
        coco = write_detection_frames(images, groups, detector, frames)
        description = {"name": DETECTOR_NAMES[args.detector], "sha256": detector}
    else:
        if args.oracle:
            rows = []
            for box in annotations:
                x, y, width, height = box["bbox"]
                rows.append(f"{box['image_id']} {x} {y} {x + width} {y + height} 0.99")
            data = ("\n".join(rows) + "\n").encode("ascii")
        detector = hashlib.sha256(data).hexdigest()
        coco = detections_for(data, images, detector, frames)
        name = "Urban1 manual boxes (oracle)" if args.oracle else "Urban1 detection_results.txt supplied with GRAM-RTM 2013.4"
        description = {"name": name, "sha256": detector}
    write_json(args.output / "coco.json", {"images": images, "annotations": annotations,
               "categories": [{"id": 1, "name": "vehicle"}]})
    write_json(args.output / "predictions.json", coco)
    bundle = bundle_for(detector, 0.1)
    write_json(args.output / "bundle.json", bundle)
    write_json(args.output / "candidate.json", bundle_for(detector, 1.0))
    if args.exe:
        run_suite(args.exe, args.output, references, len(images), region_truth, description,
                  args.sample_stride)
        if args.compare_bundle_versions:
            compare_bundle_versions(args.exe, args.output, bundle)
    else:
        print(f"{len(references)} reference crossings across {len(images)} sampled frames")


if __name__ == "__main__":
    main()
