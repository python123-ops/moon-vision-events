"""Decode video and emit DetectionFrame v1 from a supported ONNX vehicle detector."""

import argparse
import collections
import hashlib
import json
import os
import queue
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from functools import partial
from pathlib import Path

import av
import numpy as np
import onnxruntime as ort

from roi import DetectionMask
from rtsp_sampling import AdaptiveSampler, FixedSampler


VEHICLES = {3, 6, 8}  # COCO car, bus, truck
OUTPUTS = ["detection_boxes", "detection_classes", "detection_scores", "num_detections"]
YOLOX_INPUT_SIDES = {"yolox-tiny": 416, "yolox-s": 640}
DETECTORS = ("ssd", *YOLOX_INPUT_SIDES)


class MediaClockError(ValueError):
    """Decoded timestamps cannot be reused within the current session."""


class CaptureComplete(Exception):
    """The requested live capture duration has elapsed."""


def file_hash(path):
    with open(path, "rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


class Detector:
    def __init__(self, path, threads, width):
        self.model = cpu_model(path, threads)
        model_input, = self.model.get_inputs()
        if model_input.type != "tensor(uint8)" or model_input.shape[-1] != 3 or not {
            out.name for out in self.model.get_outputs()
        }.issuperset(OUTPUTS):
            raise ValueError("the adapter expects the pinned SSD-MobileNetV1-12 ONNX tensor contract")
        self.input_name = model_input.name
        self.digest = file_hash(path)
        self.width = width

    def detect(self, frame):
        width = min(self.width, frame.width)
        height = max(1, round(frame.height * width / frame.width))
        rgb = frame.reformat(width=width, height=height, format="rgb24").to_ndarray()
        boxes, classes, scores, count = self.model.run(OUTPUTS, {self.input_name: rgb[None]})
        detections = []
        limit = int(count[0])
        for box, category, score in zip(boxes[0, :limit], classes[0, :limit], scores[0, :limit], strict=True):
            if len(detections) == 128:
                break
            if not np.all(np.isfinite(box)) or not np.isfinite(score) or not np.isfinite(category):
                continue
            if int(category) not in VEHICLES or not 0.0 <= score <= 1.0:
                continue
            y1, x1, y2, x2 = np.clip(box, 0.0, 1.0).astype(float)
            if x1 < x2 and y1 < y2:
                detections.append({
                    "xyxy": [x1 * frame.width, y1 * frame.height, x2 * frame.width, y2 * frame.height],
                    "score": float(score),
                    "class_id": 1,
                })
        return detections


def cpu_model(path, threads):
    options = ort.SessionOptions()
    options.intra_op_num_threads = threads
    options.inter_op_num_threads = 1
    options.log_severity_level = 3
    return ort.InferenceSession(path, sess_options=options, providers=["CPUExecutionProvider"])


class YoloX:
    """Decode the raw P5 grid output from Megvii's Tiny and S ONNX exports."""

    def __init__(self, path, threads, side):
        self.model = cpu_model(path, threads)
        model_input, = self.model.get_inputs()
        if model_input.type != "tensor(float)" or model_input.shape[1:] != [3, side, side]:
            raise ValueError(f"expected a YOLOX float32 NCHW input of {side}x{side}")
        self.width = side
        self.input_name = model_input.name
        self.digest = file_hash(path)
        cells, strides = [], []
        for stride in (8, 16, 32):
            side = self.width // stride
            y, x = np.indices((side, side), dtype=np.float32)
            cells.append(np.column_stack((x.ravel(), y.ravel())))
            strides.append(np.full(side * side, stride, dtype=np.float32))
        self.cells = np.concatenate(cells)
        self.strides = np.concatenate(strides)[:, None]

    def detect(self, frame):
        scale = min(self.width / frame.width, self.width / frame.height)
        w, h = max(1, int(frame.width * scale)), max(1, int(frame.height * scale))
        padded = np.full((self.width, self.width, 3), 114, dtype=np.uint8)
        padded[:h, :w] = frame.reformat(width=w, height=h, format="bgr24").to_ndarray()
        tensor = np.ascontiguousarray(padded.transpose(2, 0, 1)[None], dtype=np.float32)
        result, = self.model.run(None, {self.input_name: tensor})
        if result.shape != (1, len(self.cells), 85):
            raise ValueError(f"expected raw YOLOX grid output (1, {len(self.cells)}, 85)")
        rows = result[0]
        classes = rows[:, 5:].argmax(axis=1)
        scores = rows[:, 4] * rows[np.arange(len(rows)), classes + 5]
        relevant = np.isin(classes, [2, 5, 7]) & (0.1 <= scores) & (scores <= 1.0)
        keep = np.flatnonzero(relevant & np.isfinite(rows[:, :4]).all(axis=1))
        if keep.size == 0:
            return []
        centers = (rows[keep, :2] + self.cells[keep]) * self.strides[keep]
        half = np.exp(np.clip(rows[keep, 2:4], -16, 16)) * self.strides[keep] * 0.5
        boxes = np.column_stack((centers - half, centers + half)) / scale
        boxes[:, [0, 2]] = boxes[:, [0, 2]].clip(0, frame.width)
        boxes[:, [1, 3]] = boxes[:, [1, 3]].clip(0, frame.height)
        area = (boxes[:, 2] - boxes[:, 0]) * (boxes[:, 3] - boxes[:, 1])
        confidence = scores[keep]
        order = np.argsort(-confidence, kind="stable")[:300]
        order = order[area[order] > 0]
        detections = []
        while order.size > 0 and len(detections) < 128:
            index = order[0]
            detections.append({"xyxy": boxes[index].tolist(), "score": float(confidence[index]), "class_id": 1})
            rest = order[1:]
            lo = np.maximum(boxes[index, :2], boxes[rest, :2])
            hi = np.minimum(boxes[index, 2:], boxes[rest, 2:])
            intersection = np.prod(np.maximum(hi - lo, 0), axis=1)
            union = area[index] + area[rest] - intersection
            order = rest[intersection <= 0.45 * union]
        return detections


def load_detector(name, path, threads, width):
    if name == "ssd":
        return Detector(path, threads, width)
    return YoloX(path, threads, YOLOX_INPUT_SIDES[name])


def sampling_rate(value):
    if value == "source":
        return value
    try:
        fps = float(value)
    except ValueError:
        raise argparse.ArgumentTypeError("expected 1 to 60 fps or 'source'") from None
    if not 1 <= fps <= 60:
        raise argparse.ArgumentTypeError("expected 1 to 60 fps or 'source'")
    return fps


def is_rtsp(source):
    return source.lower().startswith(("rtsp://", "rtsps://"))


def samples(source, live, duration, realtime, admit, stop=None, *, short_probe=False, on_extra_frame=None):
    options = {"rtsp_transport": "tcp"} if live else {}
    if live and short_probe:
        # The default probe can release a second of buffered media in a burst.
        # Limit probing rather than obscuring the resulting PTS gap.
        options.update(analyzeduration="200000", probesize="262144")
    with av.open(source, options=options, timeout=(5.0, 3.0) if live else None) as video:
        video.streams.video[0].codec_context.thread_count = 2
        origin = previous = None
        pending = None
        sequence = 0
        start = time.monotonic()
        for frame in video.decode(video=0):
            # A stalled PTS can keep the decoder busy without yielding to the producer.
            if stop is not None and stop.is_set():
                return
            if frame.pts is None or frame.time_base is None:
                raise MediaClockError("frame has no presentation timestamp")
            absolute = int(frame.pts * frame.time_base * 1_000_000)
            if previous is not None and absolute < previous:
                raise MediaClockError("presentation timestamps went backwards")
            if absolute == previous:
                continue
            previous = absolute
            if origin is None:
                origin = absolute
            position = absolute - origin
            if duration and position / 1_000_000 >= duration:
                if live:
                    raise CaptureComplete
                break
            if realtime and stop is not None:
                # Make decisions at source time, after feedback from earlier frames.
                if stop.wait(max(0.0, start + position / 1_000_000 - time.monotonic())):
                    return
            if not admit(position):
                if on_extra_frame is not None:
                    pending = position, frame
                continue
            pending = None
            if realtime and stop is None:
                time.sleep(max(0.0, start + position / 1_000_000 - time.monotonic()))
            sequence += 1
            yield sequence, position, frame, time.monotonic_ns()
        # Only normal EOF or the requested time limit can close a file interval.
        if pending is not None:
            position, frame = pending
            if realtime:
                time.sleep(max(0.0, start + position / 1_000_000 - time.monotonic()))
            on_extra_frame()
            yield sequence + 1, position, frame, time.monotonic_ns()


def live_samples(args, sampler):
    """Drop the oldest queued frame under pressure while retaining source sequence numbers."""
    incoming = queue.Queue(maxsize=2)
    stop = threading.Event()
    rtsp = is_rtsp(args.source)
    # This decoder is the sole producer. Once the queue is empty the only
    # other thread can consume frames, never occupy the reserved slot.
    admit = partial(sampler.admit, ready=incoming.empty) if args.queue_aware else sampler.admit

    def read():
        outcome = None
        try:
            for item in samples(args.source, rtsp, args.seconds, not rtsp, admit, stop,
                                short_probe=args.queue_aware):
                if stop.is_set():
                    return
                while not stop.is_set():
                    try:
                        incoming.put_nowait(item)
                        break
                    except queue.Full:
                        try:
                            incoming.get_nowait()
                        except queue.Empty:
                            pass
        except Exception as error:
            outcome = error
        finally:
            while not stop.is_set():
                try:
                    incoming.put(outcome, timeout=0.25)
                    break
                except queue.Full:
                    pass

    producer = threading.Thread(target=read, daemon=True)
    producer.start()
    try:
        while True:
            item = incoming.get(timeout=15 if rtsp else None)
            if item is None:
                break
            if isinstance(item, Exception):
                raise item
            yield item
    finally:
        stop.set()
        producer.join(timeout=6)
        if producer.is_alive():
            raise RuntimeError("decoder failed to stop before its timeout")


def serialize(record):
    return json.dumps(record, separators=(",", ":"), allow_nan=False)


def publish(endpoint, data, token):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(endpoint, data=data.encode("utf-8"), headers=headers)
    for attempt in range(3):
        try:
            with urllib.request.urlopen(request, timeout=3) as response:
                response.read(4096)
                return True
        except urllib.error.HTTPError as error:
            if error.code < 500:
                raise RuntimeError(f"gateway rejected frame: {error.code} {error.read(4096)!r}") from error
        except (TimeoutError, OSError, urllib.error.URLError):
            pass
        time.sleep(0.1 * (attempt + 1))
    return False


def run(args, detector, record_file, *, roi=None):
    live = is_rtsp(args.source)
    if live and args.session_id:
        raise ValueError("RTSP sessions receive fresh IDs after each connection")
    fixed_session = args.session_id or (None if live else f"file-{file_hash(args.source)[:16]}")
    excluded = 0
    if roi is not None and not live and not args.session_id:
        fixed_session += f"-roi-{roi.digest[:16]}"
    if args.include_last and not args.session_id:
        cadence = f"{float(args.fps)}:{float(args.seconds)}"
        fixed_session += "-last-" + hashlib.sha256(cadence.encode()).hexdigest()[:12]
    latencies = collections.deque(maxlen=4096)
    captured = acknowledged = dropped = connections = skipped_samples = 0
    startup_drops = longest_interval_us = 0
    token = os.environ.get("MOON_VISION_TOKEN")
    adaptive = AdaptiveSampler(args.fps) if args.adaptive_fps else None
    sampler = adaptive or FixedSampler(args.fps)
    last_frame_added = False

    def count_last():
        nonlocal last_frame_added
        last_frame_added = True
        sampler.skipped_frames -= 1

    def emit(record):
        row = serialize(record)
        if record_file is not None:
            record_file.write(row + "\n")
            record_file.flush()
        if args.endpoint:
            return publish(args.endpoint, row, token)
        print(row, flush=True)
        return True

    for attempt in range(1 + args.reconnects if live else 1):
        session = fixed_session or f"live-{uuid.uuid4().hex}"
        previous_sequence = 0
        previous_timestamp = None
        sampler.reset_media_clock()
        source_frames = live_samples(args, sampler) if live or args.live_replay else samples(
            args.source, False, args.seconds, args.realtime, sampler.admit,
            on_extra_frame=count_last if args.include_last else None,
        )
        try:
            connections += 1
            while True:
                # Retry source failures only. Inference and output errors must reach the caller.
                try:
                    sequence, timestamp, frame, decoded_at = next(source_frames)
                except StopIteration:
                    break
                except (OSError, MediaClockError, queue.Empty, av.error.FFmpegError) as error:
                    if not live:
                        raise
                    reason = str(error) if isinstance(error, MediaClockError) else type(error).__name__
                    print(f"{args.camera}: RTSP decode interrupted ({reason})", file=sys.stderr)
                    break
                skipped_samples += sequence - previous_sequence - 1
                if previous_sequence == 0:
                    startup_drops += sequence - 1
                previous_sequence = sequence
                if previous_timestamp is not None:
                    longest_interval_us = max(longest_interval_us, timestamp - previous_timestamp)
                previous_timestamp = timestamp
                captured += 1
                processing_started = time.monotonic_ns()
                if roi is not None:
                    roi.check_size(frame.width, frame.height)
                detections = detector.detect(frame)
                if roi is not None:
                    selected = roi.select(detections)
                    excluded += len(detections) - len(selected)
                    detections = selected
                accepted = emit({
                    "kind": "frame",
                    "schema_version": 1,
                    "camera_id": args.camera,
                    "session_id": session,
                    "seq": sequence,
                    "pts_us": timestamp,
                    "width": frame.width,
                    "height": frame.height,
                    "model_sha256": detector.digest,
                    "detections": detections,
                })
                finished_at = time.monotonic_ns()
                if adaptive is not None:
                    adaptive.observe(finished_at - processing_started)
                if accepted:
                    acknowledged += 1
                    latencies.append(round((finished_at - decoded_at) / 1e6, 3))
                else:
                    dropped += 1
            if not live:
                break
        except CaptureComplete:
            break
        finally:
            source_frames.close()
        emit({
            "kind": "gap",
            "schema_version": 1,
            "camera_id": args.camera,
            "session_id": session,
            "reason": "stream_lost",
        })
        if attempt < args.reconnects:
            time.sleep(min(2 ** attempt, 5))
    offered = captured + skipped_samples
    result = {
        "camera": args.camera,
        "model_sha256": detector.digest,
        "fps_requested": args.fps,
        "model_input_max_width": detector.width,
        "cpu_threads": args.threads,
        "connections": connections,
        "sampled_frames": captured,
        "longest_sample_interval_us": longest_interval_us or None,
        "acknowledged_frames": acknowledged,
        "failed_posts": dropped,
        "adaptive_fps": adaptive is not None,
        "policy_skipped_frames": sampler.skipped_frames,
        "decoder_queue_drops": skipped_samples,
        "decoder_queue_startup_drops": startup_drops,
        "decoder_queue_drop_fraction": skipped_samples / offered if offered else 0.0,
        "latency_samples": len(latencies) if args.endpoint else 0,
        "decode_to_ack_p95_ms": float(np.percentile(latencies, 95)) if args.endpoint and latencies else None,
    }
    if roi is not None:
        result.update(roi_mask_sha256=roi.digest, roi_excluded_boxes=excluded)
    if adaptive is not None:
        result.update(
            adaptive_floor_fps=adaptive.floor_fps,
            adaptive_lowest_feedback_fps=round(adaptive.lowest_feedback_fps, 3) if captured else None,
            adaptive_final_target_fps=round(adaptive.target_fps, 3),
        )
    if args.queue_aware:
        result.update(queue_aware=True, pressure_skipped_frames=sampler.pressure_skips)
    if args.live_replay:
        result["live_replay"] = True
    if args.include_last:
        result.update(include_last=True, last_frame_added=last_frame_added)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source")
    parser.add_argument("--model", required=True)
    parser.add_argument("--detector", choices=DETECTORS, default="ssd")
    parser.add_argument("--camera", required=True)
    parser.add_argument("--roi-mask", type=Path, help="same-size JPEG or PNG, black excludes box centres")
    parser.add_argument("--session-id")
    parser.add_argument("--endpoint", help="gateway /v1/frames endpoint")
    parser.add_argument("--fps", type=sampling_rate, default=5,
                        help="sample up to this rate or use 'source' for every distinct source PTS")
    policy = parser.add_mutually_exclusive_group()
    policy.add_argument("--include-last", action="store_true",
                        help="also sample the last distinct file frame before EOF or --seconds")
    policy.add_argument("--adaptive-fps", action="store_true",
                        help="adapt the sampling rate to inference and delivery capacity")
    policy.add_argument("--queue-aware", action="store_true",
                        help="admit at most one waiting frame before assigning sequence numbers")
    parser.add_argument("--width", type=int, default=640)
    parser.add_argument("--threads", type=int, default=2)
    parser.add_argument("--seconds", type=float, default=0)
    parser.add_argument("--realtime", action="store_true", help="pace file samples at their media timestamps")
    parser.add_argument("--live-replay", action="store_true",
                        help="play a file at source speed through the bounded RTSP decoder queue")
    parser.add_argument("--reconnects", type=int, default=20)
    parser.add_argument("--record", type=Path)
    parser.add_argument("--summary", type=Path)
    args = parser.parse_args()
    if not (64 <= args.width <= 4096 and 1 <= args.threads <= 16
            and 0 <= args.seconds and 0 <= args.reconnects <= 1000):
        parser.error("invalid sampling, resize, thread, duration, or retry limits")
    if args.live_replay and is_rtsp(args.source):
        parser.error("--live-replay requires a video file")
    if args.include_last and (is_rtsp(args.source) or args.live_replay
                              or args.fps == "source" or not Path(args.source).is_file()):
        parser.error("--include-last requires a file and numeric --fps without --live-replay")
    if (args.adaptive_fps or args.queue_aware) and (
            not (is_rtsp(args.source) or args.live_replay) or args.fps == "source"):
        parser.error("live sampling policies require RTSP or --live-replay and a numeric --fps")
    roi = DetectionMask.decode(args.roi_mask.read_bytes()) if args.roi_mask else None
    detector = load_detector(args.detector, args.model, args.threads, args.width)
    if args.record:
        with args.record.open("w", encoding="utf-8", newline="\n") as stream:
            result = run(args, detector, stream, roi=roi)
    else:
        result = run(args, detector, None, roi=roi)
    if args.summary:
        args.summary.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(result), file=sys.stderr)
    return 0 if result["acknowledged_frames"] else 2


if __name__ == "__main__":
    raise SystemExit(main())
