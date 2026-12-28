"""Run a self-contained three-session acceptance demo against the native gateway."""

import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time

import verify
from verify_crossings import run_comparison


BUNDLE = Path("examples/acceptance-v7.json")
FORWARD = [34, 40, 45, 53, 61, 69]
REVERSE = [72, 64, 56, 48, 40, 34]
# Missing observation 4 straddles the line. Only the subsequent return counts.
ROUTES = {"edge": (15, FORWARD), "return": (70, REVERSE),
          "resume": (50, [34, 41, 45, None, 54, 59, 67, *REVERSE])}
EXPECTED = [("edge", "right_to_left", 262500), ("return", "left_to_right", 275000),
            ("resume", "left_to_right", 975000)]
MARKER = '<script type="application/json" id="example-comparison">null</script>'


def samples(bundle):
    for session, (x, bottoms) in ROUTES.items():
        for seq, bottom in enumerate(bottoms, 1):
            if bottom is None:
                continue
            row = verify.frame(bundle, "gate", session, seq, x, interval=100_000)
            row["detections"][0]["xyxy"] = [x - 15, bottom - 30, x + 15, bottom]
            yield row


def prepare(exe, workspace, output):
    bundle = json.loads(BUNDLE.read_text(encoding="utf-8"))
    assert bundle["model_sha256"] == hashlib.sha256(b"synthetic-gate-v1").hexdigest()
    rows = list(samples(bundle))
    recording = output / "gate.ndjson"
    recording.write_text("".join(json.dumps(row, separators=(",", ":")) + "\n" for row in rows), encoding="utf-8")
    truth = [{"camera_id": "gate", "session_id": session, "rule_id": 1, "direction": direction, "pts_us": pts}
             for session, direction, pts in EXPECTED]
    compare = run_comparison(exe, workspace, "edge", bundle | {"schema_version": 6}, bundle,
                             recording, recording, truth, len(rows))
    assert compare["passed"] and compare["baseline"]["score"]["fn_count"] == 1
    assert compare["candidate"]["score"]["tp"] == 3 and compare["candidate"]["score"]["fp"] == 0
    recovered, = compare["reference_changes"]["recovered"]
    assert recovered["reference"]["session_id"] == "edge"
    verify.write_json(workspace / "bundle.json", bundle)
    verify.write_json(output / "truth.json", truth)
    verify.write_json(output / "comparison.json", compare)
    return rows, compare


def calibration_recording(folder, config, template, session, x, occupied):
    """An empty region followed by a parked vehicle or an unmatched stationary detection."""
    rows = []
    for i in range(31):
        row = verify.frame(config, "gate", session, i + 1, x, interval=100_000)
        if i < 10:
            row["detections"] = []
        rows.append(row)
    labels = [label | {"session_id": session, "start_us": 0, "end_us": 1_000_000, "occupied": False}
              for label in template]
    labels += [label | {"start_us": 1_000_000, "end_us": 3_000_000,
                        "occupied": occupied and label["region_id"] == 1} for label in labels]
    path = folder / (session + ".ndjson")
    path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
    verify.write_json(path.with_suffix(".json"), labels)
    return [path, path.with_suffix(".json")]


def prepare_audit(exe, output):
    """A moving car and a parked detection drifting across a zone edge."""
    output.mkdir(parents=True, exist_ok=True)
    config = json.loads(BUNDLE.read_text(encoding="utf-8"))
    left, right = config["cameras"][0]["regions"]
    left["motion"] = {"min_displacement": 0.03, "hold_ms": 2000, "zones_xyxy": [[0.25, 0.2, 0.4, 0.9]]}
    right["motion"]["zones_xyxy"] = [[0.6, 0.2, 0.95, 0.9]]
    for schema in (8, 9):
        verify.write_json(output / f"v{schema}.json", config | {"schema_version": schema})
    rows = []
    for seq, bottom in enumerate(FORWARD, 1):
        row = verify.frame(config, "gate", "pilot", seq, 15, interval=100_000)
        row["detections"][0]["xyxy"] = [0, bottom - 30, 30, bottom]
        x = 61 if seq in (1, 5) else 59
        row["detections"].append({"xyxy": [x - 15, 40, x + 15, 70], "score": 0.9, "class_id": 1})
        rows.append(row)
    recording = output / "pilot.ndjson"
    recording.write_text("".join(json.dumps(row, separators=(",", ":")) + "\n" for row in rows), encoding="utf-8")
    verify.write_json(output / "truth.json", [{"camera_id": "gate", "session_id": "pilot",
                       "rule_id": 1, "direction": "right_to_left", "pts_us": 262500}])
    verify.write_json(output / "occupancy.json", [
        {"camera_id": "gate", "session_id": "pilot", "region_id": region,
         "start_us": 0, "end_us": 500000, "occupied": region == 1}
        for region in (1, 2)
    ])
    command = [exe, "audit", output / "v8.json", output / "v9.json", recording,
               output / "truth.json", output / "occupancy.json"]
    audit = json.loads(subprocess.check_output(command))
    assert audit["passed"] and audit["crossings_passed"] and audit["candidate"]["score"]["tp"] == 1
    first, second = audit["occupancy"]["regions"]
    assert first["region_id"] == 1 and int(first["baseline"]["false_negative_us"]) == 100_000
    assert second["region_id"] == 2 and int(second["baseline"]["false_positive_us"]) == 200_000
    assert all(row["candidate"]["error_fraction"] == 0.0 for row in [first, second])
    verify.write_json(output / "audit.json", audit)
    rollout = json.loads(subprocess.check_output(
        [exe, "check-rollout", output / "v8.json", output / "v9.json", output / "audit.json"]))
    assert rollout["decision"] == "ready" and rollout["ready_cameras"] == rollout["total_cameras"] == 1
    verify.write_json(output / "rollout.json", rollout)
    current = config | {"schema_version": 10}
    verify.write_json(output / "v10.json", current)
    labels = json.loads((output / "occupancy.json").read_bytes())
    training = calibration_recording(output, current, labels, "train", 30, True)
    day = calibration_recording(output, current, labels, "day", 31, True)
    calibration = json.loads(subprocess.check_output(
        [exe, "calibrate", output / "v10.json", *training, *day]))
    assert calibration["decision"] == "candidate" and calibration["selected_regions"] == [1]
    verify.write_json(output / "calibration.json", calibration)
    verify.write_json(output / "presence-check.json", calibration["candidate"])
    calibration_recording(output, current, labels, "rain", 32, False)
    return audit


def clips():
    """Render the detector inputs, including the missing frame, without any external video."""
    import base64
    import io

    import av
    import numpy as np

    result = {}
    for session, (x, bottoms) in ROUTES.items():
        video = io.BytesIO()
        with av.open(video, mode="w", format="mp4") as container:
            stream = container.add_stream("libx264", rate=10)
            stream.width = stream.height = 100
            stream.pix_fmt = "yuv420p"
            for bottom in bottoms:
                pixels = np.full((100, 100, 3), [42, 54, 67], dtype=np.uint8)
                pixels[:, :5] = pixels[:, 95:] = [21, 33, 42]
                pixels[::2, 39:41] = [135, 145, 149]
                pixels[49:51, 10:90] = [252, 191, 73]
                if bottom is not None:
                    pixels[bottom-30:bottom, x-15:x+15] = [62, 183, 178]
                    pixels[bottom-22:bottom-15, x-12:x+12] = [11, 63, 82]
                else:
                    pixels[:] = [25, 27, 31]
                container.mux(stream.encode(av.VideoFrame.from_ndarray(pixels, format="rgb24")))
            container.mux(stream.encode())
        result[session] = "data:video/mp4;base64," + base64.b64encode(video.getvalue()).decode()
    return result


def inspection_reports(exe, pilot):
    """Use the same CLI files an operator would import, including failed clips."""
    def review(name, *command):
        result = subprocess.run([exe, *command], stdout=subprocess.PIPE, timeout=20)
        if result.returncode != 3:
            raise ValueError(f"{name} should require review, got {result.returncode}")
        report = json.loads(result.stdout)
        verify.write_json(pilot / f"{name}.json", report)
        return report

    rows = (pilot / "pilot.ndjson").read_text(encoding="utf-8").splitlines()
    pair = [pilot / "v8.json", pilot / "v9.json"]
    coverage, audits = [], []
    for session, clip in [("end", rows[:-1]), ("gap", rows[:2] + rows[3:])]:
        path = pilot / f"{session}.ndjson"
        path.write_text("\n".join(clip).replace('"pilot"', f'"{session}"') + "\n", encoding="utf-8")
        labels = []
        for item in ("truth", "occupancy"):
            source = (pilot / f"{item}.json").read_text(encoding="utf-8")
            target = pilot / f"{session}-{item}.json"
            target.write_text(source.replace('"pilot"', f'"{session}"'), encoding="utf-8")
            labels.append(target)
        review(session, "audit", *pair, path, *labels)
        audits.append(pilot / f"{session}.json")
        coverage.append(review(f"{session}-coverage", "coverage", pair[1], path, labels[1]))
    batch = review("inspect", "check-rollout", *pair, pilot / "audit.json", *audits)
    return [batch, *coverage]


def demo_page(workspace, comparison, audit, include_clips, inspections):
    html = verify.REVIEW.read_text(encoding="utf-8")
    rain = json.loads(Path("verification/negative-v10.json").read_bytes())
    queue = json.loads(Path("verification/queue-audit-v11.json").read_bytes())
    slow = json.loads(Path("verification/slow-audit-v12.json").read_bytes())
    width = json.loads(Path("verification/width-audit-v13.json").read_bytes())
    refine = json.loads(Path("verification/refine-audit-v14.json").read_bytes())
    revised, = refine["reference_changes"]["recovered"]
    assert revised["evidence"]["raw_contact_us"] == "45913751" and revised["observed"]["pts_us"] == "46306417"
    assert not refine["passed"] and refine["occupancy"]["passed"] and not refine["reference_changes"]["lost"]
    assert width["passed"] and width["baseline"]["score"]["fp"] == 3
    assert width["candidate"]["score"]["fp"] == 0 and not width["reference_changes"]["lost"]
    assert not slow["passed"] and slow["occupancy"]["passed"]
    assert len(slow["reference_changes"]["recovered"]) == len(slow["timing_review"]) == 1
    assert queue["passed"] and queue["baseline"] == queue["candidate"]
    assert rain["negative_control"] and rain["baseline"]["score"]["fp"] == 1
    assert rain["candidate"]["score"]["fp"] == 0 and rain["passed"]
    for tag, value in ((MARKER, comparison), (MARKER.replace("comparison", "audit"), audit),
                       (MARKER.replace("comparison", "inspection"), inspections),
                       (MARKER.replace("comparison", "bus"), json.loads(Path("verification/bus-review-v17.json").read_bytes())),
                       (MARKER.replace("comparison", "latency"), json.loads(Path("verification/latency-v18.json").read_bytes())),
                       (MARKER.replace("comparison", "rain"), rain),
                       (MARKER.replace("comparison", "queue"), queue),
                       (MARKER.replace("comparison", "slow"), slow),
                       (MARKER.replace("comparison", "width"), width),
                       (MARKER.replace("comparison", "refine"), refine),
                       (MARKER.replace("comparison", "clips"), clips() if include_clips else None)):
        assert html.count(tag) == 1, f"missing demo placeholder {tag}"
        payload = json.dumps(value, separators=(",", ":")).replace("<", "\\u003c")
        html = html.replace(tag, tag.replace(">null<", ">" + payload + "<"))
    page = workspace / "index.html"
    page.write_text(html, encoding="utf-8")
    assert page.stat().st_size <= 262144, "workbench exceeds the gateway HTML size limit"
    return page


def verify_shift(base, start, database, bundle_id, output):
    # Run the same paginated client that an external consumer can use.
    command = [sys.executable, "examples/shift_report.py", "gate", str(start), str(int(time.time()) + 1),
               "--gateway", base, "--limit", "1"]
    shift = json.loads(subprocess.check_output(command))
    assert int(shift["session_count"]) == int(shift["retained_events"]) == 3
    assert int(shift["outbox_pending"]) == 0 and int(shift["retained_gaps"]) >= 3
    directions = {line["direction"]: int(line["count"]) for line in shift["lines"]}
    assert directions == {"left_to_right": 2, "right_to_left": 1}
    with sqlite3.connect(database) as db:
        received = {key: json.loads(payload) for key, payload in db.execute("SELECT id,payload FROM received")}
    assert len(received) == 3
    for row, (session, direction, pts) in zip(shift["events"], EXPECTED, strict=True):
        event = row["event"]
        assert event == received[event["event_id"]] and event["bundle_id"] == bundle_id
        assert (event["session_id"], event["direction"]) == (session, direction)
        assert abs(int(event["pts_us"]) - pts) <= 1
        summary = verify.get(base, f"/v1/session?camera=gate&session={session}")
        left, right = summary["regions"]
        assert (left["region_id"], right["region_id"]) == (1, 2)
        assert (int(left["occupied_us"]) > 0) == (session == "edge")
        assert (int(right["occupied_us"]) > 0) == (session != "edge")
        if session == "resume":
            assert int(right["observed_us"]) == 1_000_000 and int(right["observed_segments"]) == 2
    gaps = verify.get(base, "/v1/gaps?camera=gate&session=resume")["gaps"]
    assert [gap["after_seq"] for gap in gaps if gap["reason"] == "missing_frames"] == [3]
    verify.write_json(output / "shift.json", shift)
    return directions


def exercise(stack, args, workspace):
    rows, comparison = prepare(args.exe, workspace, args.output)
    audit = prepare_audit(args.exe, args.output / "pilot")
    page = demo_page(workspace, comparison, audit, args.clips, inspection_reports(args.exe, args.output / "pilot"))
    port = args.port or verify.free_port()
    base = verify.base_url(port)
    receiver_port = verify.free_port()
    receiver = verify.base_url(receiver_port)
    database = workspace / "receiver.sqlite"
    receiver_process = verify.spawn(stack, [
        sys.executable, "examples/receiver.py", database, "--port", str(receiver_port),
    ], args.output / "receiver.log")
    verify.wait_for(lambda: verify.get(receiver, "/healthz")["received"] == 0)
    gateway = verify.gateway(stack, args.exe, workspace, args.output, port, receiver + "/events",
                             host=args.host, page=page)
    assert verify.request(base, "/") == page.read_bytes()
    start = int(time.time())
    for row in rows:
        assert verify.post(base, row)["status"] == "accepted"
    assert verify.post(base, rows[-1])["status"] == "duplicate"
    verify.wait_for(lambda: verify.get(receiver, "/healthz")["received"] == 3)
    verify.wait_for(lambda: int(verify.get(base, "/healthz")["outbox_pending"]) == 0)
    directions = verify_shift(base, start, database, comparison["candidate_bundle_id"], args.output)
    report = {"fixture": "synthetic-gate-v1", "bundle_schema": 7, "bundle_id": comparison["candidate_bundle_id"],
              "frames": len(rows), "sessions": len(ROUTES), "regions": 2, "duplicate_ignored": True,
              "directions": directions, "unique_receipts": 3, "outbox_pending": 0,
              "missing_frame_after_seq": 3, "false_crossings_across_gap": 0,
              "v6": comparison["baseline"]["score"], "v7": comparison["candidate"]["score"]}
    verify.write_json(args.output / "acceptance.json", report)
    print(json.dumps(report, indent=2), flush=True)
    if not args.check:
        print(f"Open {base}/ for the synthetic gate demo. Press Ctrl+C to stop.", flush=True)
        while gateway.poll() is None and receiver_process.poll() is None:
            time.sleep(1)
        raise RuntimeError(f"gateway or receiver stopped, see logs in {args.output}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--output", type=Path, default=Path("_build/acceptance-demo"))
    parser.add_argument("--check", action="store_true", help="verify and exit using an ephemeral port")
    parser.add_argument("--clips", action="store_true", help="embed synthetic MP4s using PyAV and NumPy")
    parser.add_argument("--host", choices=["127.0.0.1", "0.0.0.0"], default="127.0.0.1")
    parser.add_argument("--port", type=int)
    args = parser.parse_args()
    if not __debug__ or "MOON_VISION_TOKEN" in os.environ:
        parser.error("use Python without -O and run the isolated demo without MOON_VISION_TOKEN")
    if args.port is None and not args.check:
        args.port = 8787
    if args.port is not None and not 1 <= args.port <= 65535:
        parser.error("port must be in 1..65535")
    args.exe = args.exe.resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    try:
        with tempfile.TemporaryDirectory(prefix="vision-gate-") as tmp, contextlib.ExitStack() as stack:
            exercise(stack, args, Path(tmp))
    except KeyboardInterrupt:
        if args.check:
            raise


if __name__ == "__main__":
    main()
