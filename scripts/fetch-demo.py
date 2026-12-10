"""Fetch pinned, publicly licensed demonstration inputs."""

import argparse
import hashlib
import shutil
import urllib.request
from pathlib import Path


ASSETS = {
    "street.webm": (
        "https://upload.wikimedia.org/wikipedia/commons/7/70/Street_traffic.webm",
        "sha1",
        "7f916030f14d84a65aa92077339f472897915fef",
    ),
    "night.webm": (
        "https://upload.wikimedia.org/wikipedia/commons/8/82/Cars_driving_at_night.webm",
        "sha1",
        "53fc56b2e6c053243f9ef377ada946abce4dcf63",
    ),
    "ssd_mobilenet_v1_12.onnx": (
        "https://huggingface.co/onnxmodelzoo/ssd_mobilenet_v1_12/resolve/"
        "019281f3fcb151a90e491f3b2f0273f9f31bd6be/ssd_mobilenet_v1_12.onnx?download=true",
        "sha256",
        "b8fba5e404077d4048d27fcd1667e85e27e192eb9bf51e696c46a3acd7d21058",
    ),
}


def digest(path, algorithm="sha256"):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, algorithm).hexdigest()


def fetch(directory, name):
    url, algorithm, expected = ASSETS[name]
    destination = directory / name
    if destination.exists() and digest(destination, algorithm) == expected:
        return destination
    request = urllib.request.Request(url, headers={"User-Agent": "MoonVisionEvents/0.1 (licensed demo)"})
    partial = destination.with_suffix(destination.suffix + ".part")
    print(f"Downloading {name}", flush=True)
    try:
        with urllib.request.urlopen(request, timeout=45) as response, partial.open("wb") as stream:
            shutil.copyfileobj(response, stream)
        if digest(partial, algorithm) != expected:
            raise ValueError(f"checksum mismatch for {name}")
        partial.replace(destination)
    finally:
        partial.unlink(missing_ok=True)
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", default="_build/data", type=Path)
    parser.add_argument("--night", action="store_true")
    args = parser.parse_args()
    args.dir.mkdir(parents=True, exist_ok=True)
    for name in ASSETS:
        if name != "night.webm" or args.night:
            path = fetch(args.dir, name)
            print(f"{digest(path)}  {path}")


if __name__ == "__main__":
    main()
