"""Check crossing schemas on every remaining stable UA-DETRAC test recording."""

import argparse
import hashlib
import json
import shutil
import tempfile
import xml.etree.ElementTree as ET
from contextlib import nullcontext
from pathlib import Path
from typing import NamedTuple
from zipfile import BadZipFile, ZipFile

import gram
import gram_live as live
import verify_holdout as holdout
import verify_night as ua
import verify_passage as passage


class Sequence(NamedTuple):
    weather: str
    frames: int
    # Inclusive source frame numbers and number of crossings in each continuous span.
    spans: tuple[tuple[int, int, int], ...]
    xml_sha256: str
    images_sha256: str
    tiny: str
    s: str


# Hash all images and detections, including the parts without labels.
SEQUENCES = {
    "MVI_39051": Sequence(
        "sunny", 1120, ((1, 991, 0), (1061, 1120, 0)),
        "c379907766c26646c08eb9716e28df055a64d7ab881aa985019ae9c0f5ccc863",
        "c663ee4e282efbb753108b669c3fc654eeb9a205b936d71131e4873aa0139629",
        "62cde0508d6c996710b95dfd8d56ee64262c9840bb801b7023b06e51a2a9a634",
        "61007d828cc2dc92cc3148a9f21cebf06146535566b54024f3c5a001c50edee0",
    ),
    "MVI_39211": Sequence(
        "sunny", 1660, ((1, 476, 7), (571, 1660, 9)),
        "86e17975608eaa2d260d078ad84a30f601759f6c5572ebca2c1fc4a417c46b55",
        "ab6aeb43748208049bf68c177ec000a04fdb4ea8a02943cec70fe397b3372e6b",
        "e4f7ae42988a40f619030630c1882afee0876e93e47e86dbc2d80867569f5666",
        "2060f241c6763da1b132ab1b781cabf7d082eb0caf015c66a6586579c8d48e1e",
    ),
    "MVI_39271": Sequence(
        "sunny", 1570, ((1, 76, 1), (81, 1570, 46)),
        "c3259c9f1cd23369e82fe53aee3dec735d5e0d72ecefa1f815bd09fc0ae674a7",
        "49852e3be99e50f32f77eb0b043c498633a3e400b8b59670465e5ac5fa519205",
        "ed2d47bb4bb48f91bad3437ce123e9645620bcf074871842bacaa88863e5f8ae",
        "ce2e7876e6108b205e3b9ab9b04fe321aff147519018335a2241a1673747a58f",
    ),
    "MVI_40712": Sequence(
        "cloudy", 2400, ((1, 2400, 27),),
        "58fbb87ed33db0af1ba034f3eca54951c507b6cbc4ea8dc3724bd1f4a52fc960",
        "28f2134e407bed156ec9cb4893feddb2f4f27574a21b11a27957b40c170c5192",
        "25cb038686ba8425430a1808c40a1f07d9bfc684fddae5d77184448f76bfceec",
        "02a5fef4df91f5f941a05f34b861d0f8fe1e5224544403162ef901c402f264f1",
    ),
    "MVI_40714": Sequence(
        "cloudy", 1180, ((1, 1180, 20),),
        "5d1baaa2d8019d9092e32b568a97c1bb6982018001d862ae218f6621a0c27c4a",
        "91b1710c6136e636f292974be6f09097c882c87d0f6d59d50bfbffcd4782e24b",
        "b591fad5dd9219a4c4f5dccb2f869b529a2a39ff5ee2b30d007da55fa3bc54e7",
        "bf492f3594b42dd2cb064501b15a1c46a9bf754b577ca2540ce6212e55bf0144",
    ),
    "MVI_40851": Sequence(
        "cloudy", 1140, ((1, 1140, 16),),
        "4f75d5479fb7186d3f12fda7535277720b5f9a872ac942159f7cc37836c76abf",
        "7f2e95f409d7130d541b37e27fbe1699a6615bd6314353db9fb81e6af9b82f02",
        "bfed92c5f53bf8229f0b39669d31d08243e9687c39456671ecb85ecdbffc3ee3",
        "5fa62ef70931e43e8253c6932b3da3f300cc36e81c1c8c11e516b1cc896c2168",
    ),
    "MVI_40852": Sequence(
        "cloudy", 1150, ((1, 1150, 24),),
        "6b00c762fb46d9638913c66fcfd2250be01e69f786c3d5b18a01ef866e131d69",
        "34e787f948c4b540282724289da2f1adfa4f8f42b4ba0a90b759d57f36ef988d",
        "bb58515d097ac2dfe97a880224ff3b5984cc433517e50cee53b13a48c5d93b45",
        "81f81c093e74c831532a8489adc30a7fa33b8fe9a0144b2a5daa46ff7946f60a",
    ),
    "MVI_40853": Sequence(
        "cloudy", 1590, ((1, 1590, 10),),
        "5aa16a5fc49be193fa91622f4131e7052f4f78e0cc0cb8d58a3a7e2dea24bf11",
        "d8673c806d4a386e05d112eef62b56bf67b97d4db16de25bc8f999b3946b0e86",
        "5ccfe3cb9c96bb017adbf631cd7399972abb5922166b77f25b94a5bf2b39b55e",
        "db19c06c74b86690e0ab2248ee9edd024700c6f45ce58656ff7496d1d8eaebc3",
    ),
    "MVI_40854": Sequence(
        "cloudy", 1195, ((1, 1195, 54),),
        "0ed968559e70193deef314770409fcd298fad3863369711bcdaa39ef1f7db2ea",
        "06f81fd68b8c45f6d1b41650257d6dd7a5bb6f67c818c4fd59741915c94cc5d1",
        "570afab787be07de29f4cbe9f176dbefb08fd0584a754a14076ba828cf80f812",
        "f3c8664a5ed1e57a953920ffd201798884a71c54ecb5b91a0bee80d9d9a42d8b",
    ),
}


def validate_split(archive):
    previous = {name for names in passage.GROUPS.values() for name in names}
    members = [p for p in archive.namelist() if p.startswith(ua.TEST_XML + "/") and p.endswith(".xml")]
    if len(members) != 40 or len(set(members)) != 40:
        raise ValueError("expected 40 distinct test annotations")
    stable = set()
    for member in members:
        with archive.open(member) as source:
            headers = ET.iterparse(source, events=("start",))
            attrs = next((node for _, node in headers if node.tag == "sequence_attribute"), None)
            if attrs is None or attrs.get("camera_state") not in ("stable", "unstable"):
                raise ValueError(f"unknown camera state for {member}")
            if attrs.get("camera_state") == "stable":
                stable.add(member)
    if (len(previous) != 22 or len(stable) != 31 or previous.intersection(SEQUENCES)
            or stable != {f"{ua.TEST_XML}/{name}.xml" for name in previous.union(SEQUENCES)}):
        raise ValueError("unexpected stable camera split")


def labels(archive, name, spec):
    raw = archive.read(f"{ua.TEST_XML}/{name}.xml")
    if hashlib.sha256(raw).hexdigest() != spec.xml_sha256:
        raise ValueError(f"changed XML for {name}")
    root = ET.fromstring(raw)
    attrs = root.find("sequence_attribute")
    if (root.get("name") != name or attrs is None or attrs.get("camera_state") != "stable"
            or attrs.get("sence_weather") != spec.weather):
        raise ValueError(f"unexpected scene for {name}")
    numbers = [int(frame.attrib["num"]) for frame in root.iterfind("frame")]
    if numbers != [i for first, last, _ in spec.spans for i in range(first, last + 1)]:
        raise ValueError(f"unexpected labelled frame ranges for {name}")
    return root


def recording(args, work, archive, name, spec, detector):
    path = (args.recordings or work) / f"{name}.ndjson"
    source = ZipFile(args.archive / f"{name}.zip") if args.archive.is_dir() else nullcontext(archive)
    with source as images:
        encoded = holdout.image_packets(images, name, spec)
        if detector is None:
            # Verify every source JPEG even when using cached detections.
            for _ in encoded:
                pass
        else:
            frames = ({"id": i, "width": ua.WIDTH, "height": ua.HEIGHT}
                      for i in range(1, spec.frames + 1, holdout.STRIDE))
            groups = gram.infer_jpegs(detector, encoded, args.workers, ua.WIDTH, ua.HEIGHT)
            gram.write_detection_frames(frames, groups, detector.digest, path, camera=name.lower(),
                                        fps=ua.FPS, collect_predictions=False)
    data = path.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if digest != getattr(spec, args.detector.split("-")[-1]):
        raise ValueError(f"unexpected {args.detector} recording digest for {name}")
    rows = data.splitlines(keepends=True)
    if len(rows) != len(range(1, spec.frames + 1, holdout.STRIDE)):
        raise ValueError(f"wrong sample count for {name}")
    expected = {"kind": "frame", "schema_version": 1, "camera_id": name.lower(), "session_id": name.lower(),
                "width": ua.WIDTH, "height": ua.HEIGHT, "model_sha256": holdout.MODEL_DIGESTS[args.detector]}
    for index, line in enumerate(rows):
        row = json.loads(line)
        if (not isinstance(row, dict) or any(row.get(k) != v for k, v in expected.items())
                or type(row.get("seq")) is not int or row["seq"] != index + 1
                or type(row.get("pts_us")) is not int
                or row["pts_us"] != gram.frame_time_us(index * holdout.STRIDE, ua.FPS)
                or not isinstance(row.get("detections"), list) or len(row["detections"]) > 128
                or not all(map(ua.valid_detection, row["detections"]))):
            raise ValueError(f"invalid {name} detection at sample {index + 1}")
    return rows, digest


def interval_inputs(exe, work, root, name, rows, first, last, count):
    # An absent XML frame is unlabelled. Only an explicit empty target list means no vehicles.
    # Annotate each continuous span separately so a gap cannot create a crossing or a queue hold.
    segment = ET.Element("sequence", name=name)
    ignored = root.find("ignored_region")
    if ignored is not None:
        segment.append(ignored)
    for frame in root.iterfind("frame"):
        number = int(frame.attrib["num"])
        if first <= number <= last:
            local = ET.SubElement(segment, "frame", num=str(number - first + 1))
            local.extend(frame)
    labels, _, masks = ua.reference_data(segment, name, exe, work, holdout.STRIDE)
    truth, occupancy = labels["crossings"], labels["occupancy"]
    if len(truth) != count or len(occupancy) != last - first:
        raise ValueError(f"changed reference events for {name} frames {first} to {last}")

    # The annotation parser requires frame 1. Restore original media time for the audit.
    start, end = (gram.frame_time_us(n - 1, ua.FPS) for n in (first, last))
    for event in truth:
        event["pts_us"] += start
    for item in occupancy:
        item["start_us"] += start
        item["end_us"] += start
    samples = rows[(first - 1) // holdout.STRIDE:(last - 1) // holdout.STRIDE + 1]
    if (not samples or json.loads(samples[0])["pts_us"] != start
            or not 0 <= end - json.loads(samples[-1])["pts_us"] < gram.frame_time_us(holdout.STRIDE, ua.FPS)):
        raise ValueError(f"misaligned audit window for {name}")
    path = work / "span.ndjson"
    path.write_bytes(b"".join(samples))
    return path, occupancy, truth, masks


def evaluate(args, work, key, name, inputs, first, last):
    recording_path, occupancy, truth, masks = inputs
    report = passage.replay(args, work, name, *inputs)
    area = report["occupancy"]
    if int(area["start_us"]) != occupancy[0]["start_us"] or int(area["end_us"]) != occupancy[-1]["end_us"]:
        raise ValueError(f"changed audit window for {key}")
    region, = area["regions"]
    current = passage.occupancy(region, "candidate")
    gram.write_json(work / f"{key}.json", report)
    if key != name:
        shutil.copyfile(work / f"{name}-bundle.json", work / f"{key}-bundle.json")
    return {"source": name, "first_frame": first, "last_frame": last, "reference_crossings": len(truth),
            "mask_count": len(masks), "recording_sha256": live.sha256(recording_path),
            **{k: report[k] for k in ("frames", "data_fingerprint", "negative_control", "overall_regression",
                                      "crossings_passed", "passed")},
            "baseline": passage.score(report, "baseline", current),
            "candidate": passage.score(report, "candidate", current),
            **{k: len(report["reference_changes"][k]) for k in ("recovered", "lost")},
            "occupancy": current | {"passed": region["passed"], "failed_checks": region["failed_checks"]}}


def check_sampling(args):
    if args.base not in (13, 15, 16, 17) or (ua.FPS, holdout.STRIDE, passage.queue.HOLD_MS) != (25, 2, 480):
        raise ValueError("changed schema, sampling or queue settings")


def fixed_baseline(args):
    suffix = args.detector.split("-")[-1]
    version = 14 if args.base == 15 else args.base
    path = passage.crossings.ROOT / "verification" / f"unseen-{suffix}-v{version}.json"
    return passage.read_baseline(path, args.detector, version, stride=holdout.STRIDE, source_fps=ua.FPS,
                                 input_width=ua.INPUT_SIDES[args.detector], width_filter=None,
                                 line=list(gram.LINE), region=list(gram.REGION))


def check_interval(base, key, row, old):
    if base == 15:
        old = passage.at_fixed_rate(old, row["baseline"]["bundle_id"])
    fields = ("source", "first_frame", "last_frame", "reference_crossings", "negative_control",
              "recording_sha256", "data_fingerprint", "occupancy", "mask_count", "frames")
    if row["baseline"] != old["candidate"] or any(row[k] != old[k] for k in fields):
        raise ValueError(f"fixed-rate baseline changed for {key}")


def run(args):
    check_sampling(args)
    if args.base >= 15:
        frozen = fixed_baseline(args)
    model = holdout.MODEL_DIGESTS[args.detector]
    side = ua.INPUT_SIDES[args.detector]
    detector = None
    if args.model:
        if live.sha256(args.model) != model:
            raise ValueError(f"expected the pinned {args.detector} weights")
        try:
            from video import load_detector
        except ImportError as error:
            raise RuntimeError(f"install requirements.txt for --model ({error})") from error
        detector = load_detector(args.detector, str(args.model), threads=1, width=side)
        if detector.width != side or detector.digest != model:
            raise ValueError("unexpected detector input or weights")
    archive_path = args.archive / "ua-test-xml.zip" if args.archive.is_dir() else args.archive
    scenes, sources = {}, {}
    with ZipFile(archive_path) as archive, tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        validate_split(archive)
        for name, spec in SEQUENCES.items():
            root = labels(archive, name, spec)
            rows, digest = recording(args, work, archive, name, spec, detector)
            keys = []
            for first, last, count in spec.spans:
                key = name if len(spec.spans) == 1 else f"{name}_{first}-{last}"
                inputs = interval_inputs(args.exe, work, root, name, rows, first, last, count)
                scenes[key] = evaluate(args, work, key, name, inputs, first, last)
                if args.base >= 15:
                    check_interval(args.base, key, scenes[key], frozen["scenes"][key])
                if args.audit_dir:
                    shutil.copyfile(work / ua.ANNOTATIONS_FILE, work / f"{key}-tracks.json")
                    shutil.copyfile(work / "base.json", work / f"{key}-base.json")
                keys.append(key)
            gaps = [[a[1] + 1, b[0] - 1] for a, b in zip(spec.spans, spec.spans[1:])]
            sources[name] = {"weather": spec.weather, "frames": spec.frames, "unlabelled_ranges": gaps,
                             "labelled_frames": len(root.findall("frame")), "sampled_frames": len(rows),
                             "audited_frames": sum(scenes[k]["frames"] for k in keys),
                             "xml_sha256": spec.xml_sha256, "images_sha256": spec.images_sha256,
                             "detections_sha256": digest, "intervals": keys,
                             "passed": all(scenes[k]["passed"] for k in keys)}
        if args.base >= 15:
            if scenes.keys() != frozen["scenes"].keys() or sources.keys() != frozen["sources"].keys():
                raise ValueError("changed recording set")
            for name, source in sources.items():
                # Passing depends on the candidate. The inputs and interval boundaries are fixed.
                if source != frozen["sources"][name] | {"passed": source["passed"]}:
                    raise ValueError(f"fixed-rate source changed for {name}")
        summary = passage.summarize(args.exe, work, scenes, list(scenes))
        if args.audit_dir:
            args.audit_dir.mkdir(parents=True, exist_ok=True)
            for key in scenes:
                for suffix in (".json", "-bundle.json", "-base.json", "-tracks.json"):
                    shutil.copyfile(work / f"{key}{suffix}", args.audit_dir / f"{key}{suffix}")
        if args.save_recordings:
            args.save_recordings.mkdir(parents=True, exist_ok=True)
            for name in sources:
                shutil.copyfile(work / f"{name}.ndjson", args.save_recordings / f"{name}.ndjson")
    summary.update(sources=len(sources), sources_passed=sum(s["passed"] for s in sources.values()),
                   reference_crossings=sum(row["reference_crossings"] for row in scenes.values()))
    for field in ("frames", "labelled_frames", "sampled_frames", "audited_frames"):
        summary[field] = sum(source[field] for source in sources.values())
    return {"detector": args.detector, "model_sha256": model, "input_width": side, "source_fps": ua.FPS,
            "stride": holdout.STRIDE, "hold_ms": passage.queue.HOLD_MS, "width_filter": None,
            "line": gram.LINE, "region": gram.REGION, "baseline_schema": args.base, "candidate_schema": args.base + 1,
            "crossing_limits": holdout.LIMITS, "occupancy_limits": live.OCCUPANCY_LIMITS,
            "sources": sources, "scenes": scenes, "summary": summary, "passed": summary["passed"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    passage.crossing_modes(parser, 13)
    parser.add_argument("--archive", required=True, type=Path, help="UA-DETRAC original ZIP or split directory")
    parser.add_argument("--detector", required=True, choices=tuple(holdout.MODEL_DIGESTS))
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--model", type=Path, help="pinned ONNX model")
    source.add_argument("--recordings", type=Path, help="directory of pinned sampled NDJSON recordings")
    parser.add_argument("--save-recordings", type=Path, help="save verified NDJSON after inference")
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--audit-dir", type=Path, help="export individual audit reports and candidate configurations")
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if not 1 <= args.workers <= 16:
        parser.error("expected 1 to 16 workers")
    if args.save_recordings and not args.model:
        parser.error("--save-recordings requires --model")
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
