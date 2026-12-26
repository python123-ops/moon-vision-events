"""Fetch pinned, publicly licensed demonstration inputs."""

import argparse
import hashlib
import shutil
import urllib.request
from pathlib import Path
from tempfile import NamedTemporaryFile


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
    "yolox_tiny.onnx": (
        "https://github.com/Megvii-BaseDetection/YOLOX/releases/download/0.1.1rc0/yolox_tiny.onnx",
        "sha256",
        "427cc366d34e27ff7a03e2899b5e3671425c262ea2291f88bb942bc1cc70b0f7",
    ),
    "yolox_s.onnx": (
        "https://github.com/Megvii-BaseDetection/YOLOX/releases/download/0.1.1rc0/yolox_s.onnx",
        "sha256",
        "c5c2d13e59ae883e6af3b45daea64af4833a4951c92d116ec270d9ddbe998063",
    ),
}
MODELS = {"ssd": "ssd_mobilenet_v1_12.onnx", "yolox-tiny": "yolox_tiny.onnx", "yolox-s": "yolox_s.onnx"}


def digest(path, algorithm="sha256"):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, algorithm).hexdigest()


def fetch(directory, name):
    url, algorithm, expected = ASSETS[name]
    destination = directory / name
    if destination.exists() and digest(destination, algorithm) == expected:
        return destination
    request = urllib.request.Request(url, headers={"User-Agent": "MoonVisionEvents/0.1 (licensed demo)"})
    partial = None
    print(f"Downloading {name}", flush=True)
    try:
        with urllib.request.urlopen(request, timeout=45) as response, NamedTemporaryFile(
            dir=directory, suffix=".part", delete=False
        ) as stream:
            partial = Path(stream.name)
            shutil.copyfileobj(response, stream)
        if digest(partial, algorithm) != expected:
            raise ValueError(f"checksum mismatch for {name}")
        partial.replace(destination)
    finally:
        if partial is not None:
            partial.unlink(missing_ok=True)
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", default="_build/data", type=Path)
    media = parser.add_mutually_exclusive_group()
    media.add_argument("--night", action="store_true")
    media.add_argument("--model-only", action="store_true", help="skip demonstration videos")
    parser.add_argument("--detector", choices=MODELS, default="ssd")
    args = parser.parse_args()
    args.dir.mkdir(parents=True, exist_ok=True)
    assets = [] if args.model_only else ["street.webm"]
    if args.night:
        assets.append("night.webm")
    for name in [*assets, MODELS[args.detector]]:
        path = fetch(args.dir, name)
        print(f"{digest(path)}  {path}")


if __name__ == "__main__":
    main()
