"""Send a public video and an external NDJSON example to a running gateway."""

import argparse
import json
import os
import subprocess
import sys
import time
import urllib.request
import uuid
from pathlib import Path


def session_events(base, session_id):
    cursor = "0"
    while True:
        with urllib.request.urlopen(
            f"{base}/v1/events?camera=external&after={cursor}&limit=500", timeout=4
        ) as response:
            page = json.load(response)
        events = [event for event in page["events"] if event["session_id"] == session_id]
        next_cursor = str(page["next_cursor"])
        if events or next_cursor == cursor:
            return {"events": events, "next_cursor": next_cursor}
        cursor = next_cursor


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gateway", default="http://127.0.0.1:8787")
    parser.add_argument("--data", type=Path, default=Path("_build/data"))
    parser.add_argument("--output", type=Path, default=Path("_build/demo"))
    parser.add_argument("--seconds", type=int, default=20)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    url = args.gateway.rstrip("/")
    deadline = time.monotonic() + 25
    while True:
        try:
            with urllib.request.urlopen(url + "/healthz", timeout=2) as response:
                response.read()
            break
        except OSError:
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.25)
    subprocess.run([sys.executable, "scripts/fetch-demo.py", "--dir", str(args.data)], check=True)
    suffix = uuid.uuid4().hex[:12]
    endpoint = url + "/v1/frames"
    subprocess.run([
        sys.executable, "scripts/video.py", str(args.data / "street.webm"),
        "--model", str(args.data / "ssd_mobilenet_v1_12.onnx"), "--camera", "street",
        "--session-id", f"street-{suffix}", "--endpoint", endpoint, "--seconds", str(args.seconds),
        "--summary", str(args.output / "video.json"),
    ], check=True)
    headers = {"Content-Type": "application/json"}
    if token := os.environ.get("MOON_VISION_TOKEN"):
        headers["Authorization"] = f"Bearer {token}"
    for row in Path("examples/detections.ndjson").read_text(encoding="utf-8").splitlines():
        frame = json.loads(row)
        frame["session_id"] = f"external-{suffix}"
        request = urllib.request.Request(endpoint, json.dumps(frame).encode(), headers)
        with urllib.request.urlopen(request, timeout=4) as response:
            print(response.read().decode())
    remaining = session_events(url, f"external-{suffix}")
    if not remaining["events"]:
        raise AssertionError("the external NDJSON example produced no crossing")
    (args.output / "external-events.json").write_text(
        json.dumps(remaining, indent=2) + "\n", encoding="utf-8"
    )


if __name__ == "__main__":
    main()
