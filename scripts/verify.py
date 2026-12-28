"""Run the gateway's reproducible integration, RTSP, or sustained-load checks."""

import argparse
import collections
import concurrent.futures
import contextlib
import copy
import hashlib
import json
import math
import os
import platform
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path


EXAMPLE = Path("examples/bundle.json")
REVIEW = Path("web/index.html")
ROUTE = [36, 40, 44, 48, 52, 56, 60]
HISTORICAL_REPLAYS = {
    1: "2c54867aa2caad7b3ade5e1c1b6313b8607e6f0ada05b2f3055b10bc38cfd412",
    2: "3a21b0cbed24a42ecca1e17f1e9839556d05d9d3297ee432ce5e60ca6b6e260c",
    3: "12a6ceb36099bd0dce472ecbaca753f53374e495ae5b028c9d56a6f61068f5b6",
    4: "8b912e9c268fafdfdff650c7f3f65e657c898954b3aee1a183fdddfd52d57872",
    5: "e7b07c24cb0c5136c1f0bba18d42f2415cc3f72a6b398a9ae40d9b913dfd2e9c",
    6: "c0bc8c24e0d41032e2e15473b236ea856e84373e921101af46091b92840373e7",
    7: "e24008e0f1206006c6d8901a591c172b18f715587b717514544b0a20ad601f55",
    8: "e44e5a8ef515207b2e4ec74a64d89a56db023465ba3a4540635cab6076cf17f5",
    9: "882d2517db69a6c8558376363125226de2f4c8a53018d33eb47090d61b5565cc",
    10: "7944c2b24c708362fb7b51238efc1d6ae0af253f09e4fa02650c6cca096eee6c",
    11: "a8bddcea7822b31ace6eaeae90fd50583bc3a25e03530d46acbb5d48b6b57a98",
    12: "d10a090bd6095084307c5ddb036c2b5cb23cbd6b81f3d520659f33b155908cea",
    13: "17ac9d004447f98248ceb4aa569e229672be255f86a4ca7e4dad9229ec045051",
    14: "4d4a6800a3ec78c5909bd63a29f51d58e945cbbc2fc516b83b1a54f2d3adea5b",
    15: "6416a217d56bbad688033ded9247eecd5be20ecbc8b9a85457b98c0e53f8c8a1",
    16: "0963e86e483f022f6819e3f70068ef3140a7fabe1e7d345ac385a0d3d15f8d0f",
    17: "5277c885ff0268211cead38e2a11f11116b6d428474b083b9f66cb5232f8da49",
    18: "a0fbf68b18b81ce527e2879130acf25756481218b711572fdaccb45e51dcccc5",
}


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def base_url(port):
    return f"http://127.0.0.1:{port}"


def request(base, path, record=None, status=200):
    body = None if record is None else json.dumps(record, separators=(",", ":")).encode()
    headers = {} if body is None else {"Content-Type": "application/json"}
    req = urllib.request.Request(base + path, body, headers)
    try:
        with urllib.request.urlopen(req, timeout=4) as response:
            result = response.read()
            actual = response.status
    except urllib.error.HTTPError as error:
        result = error.read()
        actual = error.code
    if actual != status:
        raise AssertionError(f"{path}: expected HTTP {status}, received {actual}: {result[:256]!r}")
    return result


def get(base, path):
    return json.loads(request(base, path))


def post(base, row, status=200):
    return json.loads(request(base, "/v1/frames", row, status=status))


def wait_for(predicate, seconds=20):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            result = predicate()
            if result:
                return result
        except (OSError, urllib.error.URLError):
            pass
        time.sleep(0.1)
    raise AssertionError(f"condition did not become true within {seconds}s")


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def read_bundle(schema_version):
    bundle = json.loads(EXAMPLE.read_text(encoding="utf-8")) | {"schema_version": schema_version}
    if schema_version >= 4:
        for camera in bundle["cameras"]:
            camera["regions"][0]["motion"] = {
                "min_displacement": 0.03, "hold_ms": 2000, "zones_xyxy": [[0.2, 0.2, 0.8, 0.9]],
            }
    if schema_version >= 11:
        external = next(c for c in bundle["cameras"] if c["id"] == "external")
        region = {"id": 1, "vertices": external["regions"][0]["vertices"],
                  "queue": {"hold_ms": 240, "exclude_centers_xyxy": [[0.55, 0.32, 0.75, 0.48]]}}
        queue = copy.deepcopy(external | {"id": "queue", "regions": [region]})
        if schema_version >= 13:
            queue["width_filter"] = {"min_width_at_bottom": 0.2, "horizon_y": 0.0}
        bundle["cameras"].append(queue)
    return bundle


def frame(bundle, camera, session, seq, x, *, interval=200_000, boxes=1):
    detections = [{"xyxy": [x - 15, 25, x + 15, 55], "score": 0.9, "class_id": 1}]
    for i in range(1, boxes):
        left = 2 + (i % 9) * 10
        top = 1 + (i // 9) * 3
        detections.append({"xyxy": [left, top, left + 6, top + 2], "score": 0.91, "class_id": 1})
    return {
        "kind": "frame", "schema_version": 1, "camera_id": camera, "session_id": session,
        "seq": seq, "pts_us": (seq - 1) * interval, "width": 100, "height": 100,
        "model_sha256": bundle["model_sha256"], "detections": detections,
    }


def stop(process, *, crash=False):
    if process.poll() is None:
        process.kill() if crash else process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


def spawn(stack, command, log):
    log_path = stack.enter_context(log.open("ab", buffering=0))
    process = subprocess.Popen(command, stdout=log_path, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
    stack.callback(stop, process)
    return process


def gateway(stack, executable, workspace, out, port, destination="-", *, host="127.0.0.1", page=REVIEW):
    process = spawn(stack, [
        executable, "serve", workspace / "bundle.json", workspace / "events.sqlite",
        f"{host}:{port}", destination, page,
    ], out / "gateway.log")
    try:
        wait_for(lambda: get(base_url(port), "/healthz").get("status") == "ready", seconds=10)
    except AssertionError as error:
        tail = (out / "gateway.log").read_text(encoding="utf-8", errors="replace")[-1500:]
        raise AssertionError(f"gateway did not start: {tail}") from error
    return process


def replay_check(exe, workspace, bundle):
    records = [frame(bundle, "external", "recorded", n, x) for n, x in enumerate(ROUTE, 1)]
    ndjson = workspace / "recorded.ndjson"
    ndjson.write_text("".join(json.dumps(row) + "\n" for row in records), encoding="utf-8")
    references = [{
        "camera_id": "external", "session_id": "recorded",
        "rule_id": 1, "direction": "left_to_right", "pts_us": 700000,
    }]
    truth = workspace / "truth.json"
    write_json(truth, references)
    bundle_path = workspace / "bundle.json"
    candidate = workspace / "bad-candidate.json"
    write_json(candidate, bundle | {"minimum_score": 1.0})
    command = [exe, "replay", bundle_path, ndjson]
    a = subprocess.check_output(command)
    b = subprocess.check_output(command)
    assert a == b
    line_event, = [record for row in a.splitlines() if (record := json.loads(row))["kind"] == "line.crossed"]
    assert int(line_event["pts_us"]) == 700000
    assert line_event["evidence_from_seq"] == 4 and line_event["evidence_to_seq"] == 6
    reject = subprocess.run(
        [exe, "compare", bundle_path, candidate, ndjson, ndjson, truth], capture_output=True, check=False
    )
    assert reject.returncode == 3, reject.stderr
    report = json.loads(reject.stdout)
    assert not report["passed"] and report["baseline"]["score"]["f1"] == 1.0
    assert len(report["changes"]["missing"]) == 1
    changes = report["reference_changes"]
    lost, = changes["lost"]
    assert changes["recovered"] == [] and changes["missed_by_both"] == changes["matched_by_both"] == 0
    assert lost["observed"] == report["changes"]["missing"][0]
    for key in ("event_id", "track_id", "segment_first_seq", "evidence_from_seq", "evidence_to_seq"):
        assert lost["evidence"][key] == line_event[key]
    assert lost["evidence"]["confirmation_xyxy"] == line_event["xyxy"]
    score_command = [exe, "score", bundle_path, ndjson, truth]
    scored = json.loads(subprocess.check_output(score_command))
    assert scored["crossings"] == report["baseline"] and scored["occupancy"] is None
    assert scored["data_fingerprint"] == report["data_fingerprint"]
    assert scored["confirmation_delay_us"] == report["baseline_confirmation_delay_us"]
    intervals = workspace / "occupied.json"
    write_json(intervals, [{
        "camera_id": "external", "session_id": "recorded", "region_id": 1,
        "start_us": 0, "end_us": "1400000", "occupied": True,
    }])
    scored = json.loads(subprocess.check_output([*score_command, intervals]))
    assert scored["occupancy"]["observed_us"] == "1200000"
    assert scored["occupancy"]["coverage_fraction"] == 6 / 7
    shortened = workspace / "short.ndjson"
    shortened.write_text(ndjson.read_text(encoding="utf-8").splitlines()[0] + "\n", encoding="utf-8")
    partial = subprocess.run([exe, "score", bundle_path, shortened, truth, intervals], capture_output=True)
    assert partial.returncode == 3
    empty = json.loads(partial.stdout)
    assert empty["occupancy"]["window_mae"] is None and empty["occupancy"]["coverage_fraction"] == 0
    assert empty["crossings"]["score"]["fn_count"] == 1
    mismatch = subprocess.run([exe, "compare", bundle_path, bundle_path, ndjson, shortened, truth],
                              capture_output=True)
    assert mismatch.returncode == 2 and b"same source frames" in mismatch.stderr
    digest = hashlib.sha256(a).hexdigest()
    assert digest == HISTORICAL_REPLAYS[bundle["schema_version"]], digest
    if bundle["schema_version"] >= 3:
        assert int(report["baseline_confirmation_delay_us"]["p95"]) == 300_000
        assert report["candidate_confirmation_delay_us"] == {
            "samples": 0, "p50": None, "p95": None, "max": None,
        }
    return {"replay_sha256": digest,
            "regression_exit": reject.returncode, "baseline_f1": report["baseline"]["score"]["f1"]}


def check_queue(base, bundle):
    """Observe a stopped car, brief detector loss and a parked car inside the mask."""
    def window(session):
        row, = get(base, f"/v1/occupancy?camera=queue&session={session}")["windows"]
        return row

    for seq in range(1, 7):
        assert post(base, frame(bundle, "queue", "waiting", seq, 40, interval=100_000))["status"] == "accepted"
    stopped = int(window("waiting")["occupied_us"])
    assert stopped == 400_000
    # Two full 100 ms intervals fit in the configured 240 ms hold.
    for seq, expected in enumerate((100_000, 200_000, 200_000), 7):
        empty = frame(bundle, "queue", "waiting", seq, 40, interval=100_000) | {"detections": []}
        assert post(base, empty)["status"] == "accepted"
        current = window("waiting")
        assert int(current["observed_us"]) == (seq - 1) * 100_000
        assert int(current["vehicle_us"]) == int(current["occupied_us"]) == stopped + expected
        assert int(current["peak"]) == 1

    for seq in range(1, 7):
        assert post(base, frame(bundle, "queue", "excluded", seq, 65, interval=100_000))["status"] == "accepted"
    excluded = window("excluded")
    assert int(excluded["observed_us"]) == 500_000
    assert all(int(excluded[key]) == 0 for key in ("occupied_us", "vehicle_us", "peak"))
    return {"stopped_occupied_us": stopped, "loss_observed_us": 300_000,
            "loss_occupied_us": int(current["occupied_us"]) - stopped,
            "excluded_occupied_us": int(excluded["occupied_us"])}


def integration(stack, args, workspace):
    bundle = read_bundle(args.bundle_schema)
    write_json(workspace / "bundle.json", bundle)
    report = replay_check(args.exe, workspace, bundle)
    gateway_port, receiver_port = free_port(), free_port()
    base = base_url(gateway_port)
    receiver = base_url(receiver_port)
    destination = receiver + "/events"
    proc = gateway(stack, args.exe, workspace, args.output, gateway_port, destination)
    started = time.monotonic()
    for seq, x in enumerate(ROUTE, 1):
        row = frame(bundle, "external", "stream-a", seq, x)
        assert post(base, row)["status"] == "accepted"
    events_before = get(base, "/v1/events")
    assert len(events_before["events"]) == 1
    assert len(get(base, "/v1/occupancy?camera=external")["windows"]) == 1
    assert post(base, row)["status"] == "duplicate"
    post(base, row | {"pts_us": row["pts_us"] + 1}, status=409)
    post(base, row | {"seq": 8, "detections": [{"xyxy": [-1, 0, 8, 9], "score": .9, "class_id": 1}]}, status=422)
    assert b"Vision Events" in request(base, "/")
    stop(proc, crash=True)
    gateway(stack, args.exe, workspace, args.output, gateway_port, destination)
    assert get(base, "/v1/events") == events_before
    assert post(base, row)["status"] == "duplicate"
    assert get(base, "/healthz")["outbox_pending"] in (1, "1")
    gap = get(base, "/v1/gaps")["gaps"][0]
    assert gap["reason"] == "gateway_restart"
    for seq, x in enumerate([40, 44, 56, 60, 62], 1):
        row = frame(bundle, "external", "stream-b", seq, x)
        if seq == 3:
            response = post(base, {
                "kind": "gap", "schema_version": 1, "camera_id": "external",
                "session_id": "stream-b", "reason": "test_disconnect",
            })
            assert response["status"] == "gap"
        post(base, row)
    assert len(get(base, "/v1/events")["events"]) == 1
    post(base, frame(bundle, "external", "stream-a", 8, 63), status=409)
    if args.bundle_schema >= 4:
        for seq in range(1, 5):
            assert post(base, frame(bundle, "external", "parked", seq, 40))["status"] == "accepted"
        windows = get(base, "/v1/occupancy?camera=external")["windows"]
        moving, = [row for row in windows if row["session_id"] == "stream-a"]
        parked, = [row for row in windows if row["session_id"] == "parked"]
        assert int(moving["occupied_us"]) > 0 and int(moving["peak"]) == 1
        assert int(parked["observed_us"]) == 600_000
        assert all(int(parked[key]) == 0 for key in ("occupied_us", "vehicle_us", "peak"))
        report["motion"] = {"moving_occupied_us": int(moving["occupied_us"]),
                            "parked_observed_us": int(parked["observed_us"]),
                            "parked_occupied_us": int(parked["occupied_us"])}
    if args.bundle_schema >= 11:
        report["queue"] = check_queue(base, bundle)
    time.sleep(max(0, args.outage_seconds - (time.monotonic() - started)))
    outage = time.monotonic() - started
    receiver_db = workspace / "receiver.sqlite"
    spawn(stack, [sys.executable, "examples/receiver.py", receiver_db, "--port", str(receiver_port)],
          args.output / "receiver.log")
    wait_for(lambda: get(receiver, "/healthz")["received"] == 1, seconds=40)
    wait_for(lambda: int(get(base, "/healthz")["outbox_pending"]) == 0, seconds=10)
    with sqlite3.connect(receiver_db) as conn:
        received, = conn.execute("SELECT id FROM received").fetchone()
    assert received == events_before["events"][0]["event_id"]
    assert b"vision_outbox_deliveries_total 1\n" in request(base, "/metrics")
    report.update({"receiver_outage_seconds": round(outage, 3), "committed_before_crash": 1,
                   "received_after_restart": 1, "pending_after_recovery": 0,
                   "conflicting_input": 409, "retired_input": 409,
                   "false_crossings_across_gap": 0})
    return report


def recovery_rows(bundle, camera, index):
    """A round trip, restart, split crossing, skipped frame and a new session."""
    # Reach the line at the first observation after a cut. There must be
    # no crossing without a measured approach in the new segment.
    positions = [32, 38, 44, 50, 56, 62, 68]
    route = positions if index % 2 == 0 else positions[::-1]
    forward = route + route[::-1]
    rows = [frame(bundle, camera, "first", n, x) for n, x in enumerate(forward, 1)]
    gap = {"kind": "gap", "schema_version": 1, "camera_id": camera, "session_id": "first"}
    rows.append(gap | {"reason": "gateway_restart"})
    for n, x in enumerate(forward + route, 15):
        if n == 25:
            rows.append(gap | {"reason": "stream_lost"})
        rows.append(frame(bundle, camera, "first", n, x))
    rows.extend(frame(bundle, camera, "first", n, x) for n, x in enumerate(route[::-1], 37))
    rows.extend(frame(bundle, camera, "second", n, x) for n, x in enumerate(route[::-1], 1))
    return rows


def session_page(base, key, query):
    rows, cursor = [], 0
    while True:
        page = get(base, f"/v1/{key}?{query}&limit=2&after={cursor}")
        if not page[key]:
            assert int(page["next_cursor"]) == cursor
            return rows
        assert int(page["next_cursor"]) > cursor and len(page[key]) <= 2
        cursor = int(page["next_cursor"])
        rows.extend(page[key])


def check_session(base, camera, session, replay, backlog):
    query = f"camera={camera}&session={session}"
    summary = get(base, "/v1/session?" + query)
    events = session_page(base, "events", query)
    gaps = session_page(base, "gaps", query)
    windows = get(base, "/v1/occupancy?" + query)["windows"]
    expected = [row for row in replay if row["session_id"] == session]
    assert events == [row for row in expected if row["kind"] == "line.crossed"]
    assert gaps == [row["data"] for row in expected if row["kind"] == "gap"]
    assert all(w["camera_id"] == camera and w["session_id"] == session for w in windows)
    assert summary["camera_id"] == camera and summary["session_id"] == session
    assert summary["current"] == (session == "second")
    assert int(summary["last_seq"]) == (43 if session == "first" else 7)
    assert int(summary["retained_events"]) == len(events)
    assert int(summary["retained_gaps"]) == len(gaps)
    assert int(summary["outbox_pending"]) == (len(events) if backlog else 0)
    counts = collections.Counter((e["bundle_id"], e["rule_id"], e["direction"]) for e in events)
    assert {(r["bundle_id"], r["rule_id"], r["direction"]): int(r["count"]) for r in summary["lines"]} == counts
    for line in summary["lines"]:
        assert int(line["outbox_pending"]) == (int(line["count"]) if backlog else 0)
    slices = [row["data"] for row in expected if row["kind"] == "occupancy"]
    region, = summary["regions"]
    assert int(region["observed_segments"]) == len({s["segment_first_seq"] for s in slices})
    for field in ("observed_us", "occupied_us", "vehicle_us"):
        assert int(region[field]) == sum(int(s[field]) for s in slices) == sum(int(w[field]) for w in windows)
    assert int(region["peak"]) == max(int(s["peak"]) for s in slices)
    assert region["occupancy_fraction"] == int(region["occupied_us"]) / int(region["observed_us"])
    return summary


def recovery(stack, args, workspace):
    bundle = read_bundle(args.bundle_schema)
    templates = [c for c in bundle["cameras"] if c["id"] in ("external", "queue")]
    cameras = [f"gate-{i}" for i in range(4)]
    bundle["cameras"] = [templates[i % len(templates)] | {"id": name} for i, name in enumerate(cameras)]
    config = workspace / "bundle.json"
    write_json(config, bundle)
    samples, replay = {}, {}
    for index, camera in enumerate(cameras):
        samples[camera] = recovery_rows(bundle, camera, index)
        source = "".join(json.dumps(row) + "\n" for row in samples[camera])
        offline = subprocess.check_output([args.exe, "replay", config, "-"], input=source.encode())
        rows = [json.loads(line) for line in offline.splitlines()]
        replay[camera] = [row | {"session_id": row["data"]["session_id"]} if "data" in row else row for row in rows]
        assert [r["data"]["reason"] for r in rows if r["kind"] == "gap"] == [
            "gateway_restart", "stream_lost", "missing_frames", "new_session"]
    port, receiver_port = free_port(), free_port()
    while receiver_port == port:
        receiver_port = free_port()
    base, receiver = base_url(port), base_url(receiver_port)
    destination = receiver + "/events"
    proc = gateway(stack, args.exe, workspace, args.output, port, destination)

    def feed(camera, resume):
        rows = samples[camera]
        if resume:
            last = rows[13]
            assert post(base, last)["status"] == "duplicate"
            post(base, last | {"pts_us": last["pts_us"] + 1}, status=409)
        for row in rows[15:] if resume else rows[:14]:
            if row["kind"] == "gap":
                assert post(base, row)["status"] == "gap"
                assert post(base, row)["status"] == "ignored"
            else:
                assert post(base, row)["status"] == "accepted"
        if resume:
            post(base, rows[0], status=409)

    with concurrent.futures.ThreadPoolExecutor(max_workers=len(cameras)) as pool:
        list(pool.map(lambda camera: feed(camera, False), cameras))
        pending = int(get(base, "/healthz")["outbox_pending"])
        assert pending == 8
        stop(proc, crash=True)
        # Simulate a receipt persisted by the receiver before its acknowledgement was lost.
        receiver_db = workspace / "receiver.sqlite"
        with sqlite3.connect(workspace / "events.sqlite") as db, sqlite3.connect(receiver_db) as inbox:
            seed = db.execute("SELECT id,payload FROM events ORDER BY cursor LIMIT 1").fetchone()
            inbox.execute("CREATE TABLE received (id TEXT PRIMARY KEY, payload TEXT NOT NULL)")
            inbox.execute("INSERT INTO received VALUES (?,?)", seed)
        gateway(stack, args.exe, workspace, args.output, port, destination)
        list(pool.map(lambda camera: feed(camera, True), cameras))

    for query in ("", "?camera=gate-0", "?session=first", "?camera=gate-0&session=first&limit=2",
                  "?camera=gate-0&session=first&after=0", "?camera=gate-0&session=first&session=second"):
        request(base, "/v1/session" + query, status=400)
    for key in ("events", "gaps", "occupancy"):
        request(base, f"/v1/{key}?session=first", status=400)
    for key in ("events", "gaps"):
        assert session_page(base, key, "camera=gate-0") == [
            row.get("data", row) for row in replay["gate-0"]
            if row["kind"] == ("gap" if key == "gaps" else "line.crossed")]
    request(base, "/v1/session?camera=gate-0&session=unknown", status=404)
    expected = {e["event_id"]: e for rows in replay.values() for e in rows if e["kind"] == "line.crossed"}
    assert len(expected) == 24
    assert int(get(base, "/healthz")["outbox_pending"]) == len(expected)
    sessions = [(name, session) for name in cameras for session in ("first", "second")]
    for camera, session in sessions:
        check_session(base, camera, session, replay[camera], True)
    spawn(stack, [sys.executable, "examples/receiver.py", receiver_db, "--port", str(receiver_port)],
          args.output / "receiver.log")
    wait_for(lambda: int(get(base, "/healthz")["outbox_pending"]) == 0, seconds=40)
    with sqlite3.connect(receiver_db) as db:
        received = {key: json.loads(payload) for key, payload in db.execute("SELECT id,payload FROM received")}
    assert received == expected
    final = [check_session(base, camera, session, replay[camera], False) for camera, session in sessions]
    committed = sum(row["kind"] == "frame" for rows in samples.values() for row in rows)
    metrics = request(base, "/metrics").decode()
    assert f"vision_frames_committed_total {committed}\n" in metrics
    assert f"vision_outbox_deliveries_total {len(expected)}\n" in metrics
    assert f"vision_events_retained {len(expected)}\n" in metrics
    return {"passed": True, "cameras": len(cameras), "sessions": len(sessions), "committed_frames": committed,
            "pending_at_crash": pending, "pending_before_receiver": len(expected), "preexisting_receipts": 1,
            "unique_receipts": len(received), "pending_after_recovery": 0,
            "gap_records": sum(int(row["retained_gaps"]) for row in final),
            "observed_us": sum(int(row["observed_us"]) for s in final for row in s["regions"]),
            "occupied_us": sum(int(row["occupied_us"]) for s in final for row in s["regions"]),
            "events_sha256": hashlib.sha256(json.dumps(expected, sort_keys=True).encode()).hexdigest()}


def lateral_upgrade(base, bundle, bundle_id):
    """Continue one stream through successive upgrades without replaying input."""
    version = bundle["schema_version"]
    offset = (version - 6) * 5
    for seq, y in enumerate([54, 62, 70, 78, 86], offset + 1):
        row = frame(bundle, "street", "lateral", seq, 15, interval=100_000)
        row["detections"][0]["xyxy"] = [0, y - 30, 30, y]
        assert post(base, row)["status"] == "accepted"
    assert post(base, row)["status"] == "duplicate"
    query = "camera=street&session=lateral"
    events = session_page(base, "events", query)
    if version == 6:
        assert events == []
    else:
        assert len(events) == version - 6
        event = events[-1]
        assert event["bundle_id"] == bundle_id and event["segment_first_seq"] == offset + 1
        assert event["direction"] == "right_to_left"
        assert abs(int(event["pts_us"]) - offset * 100_000 - 275_000) <= 1
        assert int(event["confirmed_pts_us"]) == (offset + 4) * 100_000
        assert (event["evidence_from_seq"], event["evidence_to_seq"]) == (offset + 3, offset + 5)
    return events[-1:]


def reversal_upgrade(base, bundle, bundle_id):
    """Cut the approach before the line, then reverse within the new segment."""
    version = bundle["schema_version"]
    session = f"turn-v{version}"
    for seq, x in enumerate([60, 56, 52, 48, 44, 40, 36, 36, 40, 44, 48, 52, 56], 1):
        if seq == 4:
            gap = {"kind": "gap", "schema_version": 1, "camera_id": "external",
                   "session_id": session, "reason": "stream_lost"}
            assert post(base, gap)["status"] == "gap"
        assert post(base, frame(bundle, "external", session, seq, x))["status"] == "accepted"
    events = session_page(base, "events", f"camera=external&session={session}")
    if version == 6:
        assert events == []
    else:
        event, = events
        assert event["bundle_id"] == bundle_id and event["segment_first_seq"] == 4
        assert event["direction"] == "left_to_right"
        assert abs(int(event["pts_us"]) - 2_100_000) <= 1 and int(event["confirmed_pts_us"]) == 2_400_000
        assert (event["evidence_from_seq"], event["evidence_to_seq"]) == (11, 13)
    return events


def bundle_switch(stack, args, workspace):
    port = free_port()
    base = base_url(port)
    bundle_path = workspace / "bundle.json"
    bundle_ids = []
    expected_events = []
    schemas = range(1, max(2, args.bundle_schema) + 1)
    for schema in schemas:
        bundle = read_bundle(schema)
        write_json(bundle_path, bundle)
        proc = gateway(stack, args.exe, workspace, args.output, port)
        bundle_id = get(base, "/healthz")["bundle_id"]
        bundle_ids.append(bundle_id)
        assert get(base, "/v1/events")["events"] == expected_events
        for seq, x in enumerate(ROUTE, 1):
            row = frame(bundle, "external", f"bundle-v{schema}", seq, x)
            assert post(base, row)["status"] == "accepted"
        events = get(base, "/v1/events")["events"]
        assert events[:-1] == expected_events and len(events) == len(expected_events) + 1
        assert events[-1]["bundle_id"] == bundle_id
        expected_events = events
        if args.bundle_schema >= 7 and schema >= 6:
            expected_events.extend(lateral_upgrade(base, bundle, bundle_id))
            expected_events.extend(reversal_upgrade(base, bundle, bundle_id))
        stop(proc)

    assert len(set(bundle_ids)) == len(schemas)
    write_json(bundle_path, read_bundle(1))
    gateway(stack, args.exe, workspace, args.output, port)
    assert get(base, "/healthz")["bundle_id"] == bundle_ids[0]
    assert get(base, "/v1/events")["events"] == expected_events
    for schema, bundle_id in zip(schemas, bundle_ids, strict=True):
        archived = get(base, f"/v1/bundle?{bundle_id}")
        assert archived["schema_version"] == schema
        assert archived["cameras"] == read_bundle(schema)["cameras"]
    report = {"schema_sequence": [*schemas, 1], "archived_bundles": len(bundle_ids),
              "retained_events": len(expected_events), "event_ids_preserved": True}
    if args.bundle_schema >= 7:
        for case, query, seq in (("lateral_crossing", "camera=street&session=lateral", 10),
                                 ("post_gap_reversal", "camera=external&session=turn-v7", 13)):
            summary = get(base, "/v1/session?" + query)
            events = session_page(base, "events", query)
            lateral = case == "lateral_crossing"
            expected = bundle_ids[6:] if lateral else [bundle_ids[6]]
            assert [event["bundle_id"] for event in events] == expected
            assert sorted((line["bundle_id"], int(line["count"])) for line in summary["lines"]) == sorted(
                (key, 1) for key in expected)
            assert int(summary["last_seq"]) == seq + 5 * (len(expected) - 1)
            assert int(summary["retained_events"]) == len(expected)
            report[case] = {"v6_events": 0, "v7_events": 1, "preserved_after_rollback": True,
                            "event_id": events[0]["event_id"]}
            for version in range(8, args.bundle_schema + 1):
                if lateral:
                    event = events[version - 7]
                else:
                    event, = session_page(base, "events", f"camera=external&session=turn-v{version}")
                assert event["bundle_id"] == bundle_ids[version - 1]
                report[case][f"v{version}_events"] = 1
                report[case][f"v{version}_event_id"] = event["event_id"]
    return report


def load(stack, args, workspace):
    bundle = read_bundle(args.bundle_schema)
    template = next(item for item in bundle["cameras"] if item["id"] == "external")
    ids = [f"load-{i}" for i in range(4)]
    bundle["cameras"] = [template | {"id": name} for name in ids]
    write_json(workspace / "bundle.json", bundle)
    port = free_port()
    proc = gateway(stack, args.exe, workspace, args.output, port)
    base = base_url(port)
    started = time.monotonic()
    frames_per_source = math.ceil(args.load_seconds * 10)

    def feed(camera):
        buckets = [0] * 1001
        peak = 0
        for n in range(1, frames_per_source + 1):
            if not args.unpaced:
                time.sleep(max(0, started + (n - 1) / 10 - time.monotonic()))
            step = (n - 1) % 14
            center = ROUTE[step] if step < len(ROUTE) else ROUTE[13 - step]
            tick = time.monotonic()
            response = post(base, frame(bundle, camera, "load", n, center, interval=100_000, boxes=args.boxes))
            assert response["status"] == "accepted"
            milliseconds = (time.monotonic() - tick) * 1000
            buckets[min(1000, math.ceil(milliseconds))] += 1
            if n % 100 == 0:
                peak = max(peak, rss_kib(proc.pid))
        return buckets, peak

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(feed, ids))
    samples = [sum(values[i] for values, _ in results) for i in range(1001)]
    total = frames_per_source * 4
    count = 0
    for p95, frequency in enumerate(samples):
        count += frequency
        if count >= total * .95:
            break
    metrics = request(base, "/metrics").decode()
    assert f"vision_frames_committed_total {total}\n" in metrics
    return {"streams": 4, "source_fps": 10, "boxes_per_frame": args.boxes,
            "simulated_seconds": args.load_seconds, "paced": not args.unpaced,
            "committed_frames": total, "elapsed_seconds": round(time.monotonic() - started, 3),
            "request_to_ack_p95_ms_upper_bin": p95, "p95_histogram_cap_ms": 1000,
            "gateway_peak_rss_kib_sampled": max(n for _, n in results),
            "database_bytes": (workspace / "events.sqlite").stat().st_size,
            "database_wal_bytes": (workspace / "events.sqlite-wal").stat().st_size,
            "metrics": metrics}


def rss_kib(pid):
    for row in Path(f"/proc/{pid}/status").read_text().splitlines():
        if row.startswith("VmRSS:"):
            return int(row.split()[1])
    return 0


def terminal_timeout(gap, final_state):
    # The other adapter can still be running five seconds after this one
    # finished. Only a timeout at its final committed frame is harmless.
    return (gap["reason"] == "source_timeout" and gap["session_id"] == final_state["session_id"]
            and int(gap["after_seq"]) == int(final_state["last_seq"]))


def rtsp_passed(streams, queue_aware):
    """A healthy queue must not hide sequence holes or unplanned reconnects."""
    if set(streams) != {"street", "night"}:
        return False
    for camera, row in streams.items():
        if not (row["p95_within_limit"] and row["enough_acknowledged_frames"] and row["all_frames_acknowledged"]):
            return False
        if queue_aware:
            expected = 2 if camera == "street" else 1
            if (row["connections"] != expected or row["decoder_queue_drops"]
                    or row["unexpected_gaps"]):
                return False
    return True


def rtsp(stack, args, workspace):
    from video import DETECTORS, sampling_rate

    fps = sampling_rate(args.rtsp_fps)
    if args.rtsp_detector not in DETECTORS or not 1 <= args.rtsp_threads <= 16:
        raise ValueError("invalid RTSP detector or thread limit")
    if (args.rtsp_adaptive_fps or args.rtsp_queue_aware) and fps == "source":
        raise ValueError("adaptive or queue-aware verification requires a numeric sampling rate")
    name = ("ssd_mobilenet_v1_12" if args.rtsp_detector == "ssd"
            else args.rtsp_detector.replace("-", "_"))
    model = args.rtsp_model or args.data / f"{name}.onnx"
    with model.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    bundle = read_bundle(args.bundle_schema) | {"model_sha256": digest}
    write_json(workspace / "bundle.json", bundle)
    port, media_port = free_port(), free_port()
    base = base_url(port)
    gateway(stack, args.exe, workspace, args.output, port)
    config = workspace / "mediamtx.yml"
    config.write_text(
        f"logLevel: warn\nrtspAddress: 127.0.0.1:{media_port}\nrtspTransports: [tcp]\n"
        "rtmp: false\nhls: false\nwebrtc: false\nsrt: false\nmoq: false\npaths:\n  all_others:\n",
        encoding="utf-8",
    )
    spawn(stack, [args.mediamtx, config], args.output / "mediamtx.log")

    def can_connect():
        with socket.create_connection(("127.0.0.1", media_port), timeout=0.5):
            return True

    wait_for(can_connect)

    def source(name):
        return f"rtsp://127.0.0.1:{media_port}/{name}"

    def publisher(name):
        command = [
            args.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "warning", "-re",
            "-stream_loop", "-1", "-i", args.data / f"{name}.webm", "-an",
            "-vf", "scale=1280:720", "-c:v", "libx264", "-threads", "2",
            "-preset", "ultrafast", "-tune", "zerolatency", "-g", "25",
            "-rtsp_transport", "tcp", "-f", "rtsp", source(name),
        ]
        if args.rtsp_publisher_cpus:
            command[:0] = ["taskset", "--cpu-list", args.rtsp_publisher_cpus]
        return spawn(stack, command, args.output / f"{name}-publisher.log")

    first = publisher("street")
    publisher("night")
    inference = {}
    for name in ("street", "night"):
        command = [
            sys.executable, "scripts/video.py", source(name), "--camera", name,
            "--model", model, "--detector", args.rtsp_detector, "--endpoint", base + "/v1/frames",
            "--seconds", "22", "--threads", str(args.rtsp_threads), "--fps", str(fps),
            "--summary", args.output / f"{name}.json",
        ]
        if args.rtsp_adaptive_fps:
            command.append("--adaptive-fps")
        elif args.rtsp_queue_aware:
            command.append("--queue-aware")
        inference[name] = spawn(stack, command, args.output / f"{name}-adapter.log")

    def cameras():
        return {src["camera_id"]: src for src in get(base, "/healthz")["sources"]}

    def both_online():
        states = cameras()
        return all(states.get(name, {}).get("online") for name in inference)

    wait_for(both_online, seconds=25)
    # Warm up both inference processes for the same interval before interrupting one source.
    warmup_seconds = 4
    time.sleep(warmup_seconds)
    before = cameras()
    assert all(before.get(name, {}).get("online") for name in inference)

    stop(first, crash=True)

    def unaffected_advanced():
        states = cameras()
        night = states["night"]
        return (not states["street"]["online"] and night["online"] and
                night["session_id"] == before["night"]["session_id"] and
                int(night["last_seq"]) > int(before["night"]["last_seq"]))

    wait_for(unaffected_advanced, seconds=12)
    publisher("street")

    def resumed():
        state = cameras()["street"]
        if state["online"] and state["session_id"] != before["street"]["session_id"]:
            return state
        return None

    wait_for(resumed, seconds=20)
    stats = {}
    target_p95_ms = 1000
    minimum_acknowledged_frames = 30
    for name, process in inference.items():
        if process.wait(timeout=40) != 0:
            raise RuntimeError(f"{name} RTSP adapter failed")
        result = json.loads((args.output / f"{name}.json").read_text(encoding="utf-8"))
        latency = result["decode_to_ack_p95_ms"]
        if args.rtsp_queue_aware and (not result.get("queue_aware")
                                      or not 0 <= result["pressure_skipped_frames"] <= result["policy_skipped_frames"]):
            raise RuntimeError(f"{name} did not preserve the queue sampling contract")
        stats[name] = result | {
            "all_frames_acknowledged": not result["failed_posts"] and (
                result["acknowledged_frames"] == result["sampled_frames"]),
            "p95_within_limit": latency is not None and latency <= target_p95_ms,
            "enough_acknowledged_frames": result["acknowledged_frames"] >= minimum_acknowledged_frames,
        }
    final = cameras()
    gap_counts = {name: collections.Counter() for name in inference}
    unexpected = collections.Counter()
    end_timeouts = collections.Counter()
    source_gap_recorded = False
    cursor = 0
    while True:
        page = get(base, f"/v1/gaps?after={cursor}&limit=500")
        for gap in page["gaps"]:
            camera, reason = gap["camera_id"], gap["reason"]
            gap_counts[camera][reason] += 1
            if (not source_gap_recorded and camera == "street" and gap["session_id"] == before["street"]["session_id"]
                    and reason in ("stream_lost", "source_timeout")):
                source_gap_recorded = True
            elif terminal_timeout(gap, final[camera]):
                end_timeouts[camera] += 1
            else:
                unexpected[camera] += 1
        if len(page["gaps"]) < 500:
            break
        cursor = page["next_cursor"]
    assert source_gap_recorded, "the interrupted publisher session has no recorded source gap"
    for name, counts in gap_counts.items():
        stats[name]["gateway_gap_counts"] = dict(counts)
        stats[name]["unexpected_gaps"] = unexpected[name]
        stats[name]["terminal_timeouts"] = end_timeouts[name]
    passed = rtsp_passed(stats, args.rtsp_queue_aware)
    return {"input_resolution": "1280x720", "detector": args.rtsp_detector,
            "two_streams": True, "reconnected": True,
            "unaffected_stream_advanced": True, "source_gap_recorded": source_gap_recorded,
            "warmup_seconds": warmup_seconds,
            "streams": stats, "target_p95_ms": target_p95_ms,
            "minimum_acknowledged_frames": minimum_acknowledged_frames, "passed": passed,
            "publisher_cpu_list": args.rtsp_publisher_cpus}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    if not __debug__:
        parser.error("verification requires Python assertions, run without -O")
    suites = {"integration": integration, "recovery": recovery, "bundle-switch": bundle_switch,
              "load": load, "rtsp": rtsp}
    parser.add_argument("--suite", choices=suites, default="integration")
    parser.add_argument("--bundle-schema", type=int, choices=sorted(HISTORICAL_REPLAYS), default=1)
    parser.add_argument("--exe", type=Path, default=Path("_build/native/release/build/cmd/cmd.exe"))
    parser.add_argument("--output", type=Path, default=Path("_build/verification"))
    parser.add_argument("--outage-seconds", type=float, default=2)
    parser.add_argument("--load-seconds", type=float, default=120)
    parser.add_argument("--unpaced", action="store_true")
    parser.add_argument("--boxes", type=int, default=24)
    parser.add_argument("--cpu-limit", type=int, default=4)
    parser.add_argument("--mediamtx", default="mediamtx")
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--data", type=Path, default=Path("_build/data"))
    parser.add_argument("--rtsp-detector", default="ssd")
    parser.add_argument("--rtsp-model", type=Path)
    parser.add_argument("--rtsp-fps", default="5", help="sampling rate or 'source' for the RTSP test")
    policy = parser.add_mutually_exclusive_group()
    policy.add_argument("--rtsp-adaptive-fps", action="store_true",
                        help="adjust the RTSP test sampling rate to processing capacity")
    policy.add_argument("--rtsp-queue-aware", action="store_true",
                        help="use queue-aware sampling on both RTSP streams")
    parser.add_argument("--rtsp-threads", type=int, default=1)
    parser.add_argument("--rtsp-publisher-cpus", help="CPU list for the FFmpeg publishers")
    args = parser.parse_args()
    if not (args.outage_seconds >= 0 and args.load_seconds > 0 and 1 <= args.boxes <= 100 and args.cpu_limit > 0):
        parser.error("invalid run limits")
    affinity = sorted(os.sched_getaffinity(0))[:args.cpu_limit]
    os.sched_setaffinity(0, affinity)
    args.exe = args.exe.resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="moon-vision-events-") as scratch:
        with contextlib.ExitStack() as stack:
            report = suites[args.suite](stack, args, Path(scratch))
    report["platform"] = f"{platform.system()} {platform.machine()}"
    if args.suite != "bundle-switch":
        report["bundle_schema"] = args.bundle_schema
    report["logical_cpus_available"] = len(affinity)
    write_json(args.output / f"{args.suite}.json", report)
    print(json.dumps(report, indent=2))
    return 3 if args.suite == "rtsp" and not report["passed"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
