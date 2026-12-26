"""Filter vehicle detections by the centre of their box on a fixed camera mask."""

import hashlib
import io
import math


class DetectionMask:
    def __init__(self, width, height, pixels, digest):
        if len(pixels) != width * height or not any(pixels):
            raise ValueError("the ROI mask must contain at least one included pixel")
        self.width = width
        self.height = height
        self.pixels = pixels
        self.digest = digest

    @classmethod
    def decode(cls, data):
        import av

        if data.startswith(b"\xff\xd8"):
            image_format = "mjpeg"
        elif data.startswith(b"\x89PNG\r\n\x1a\n"):
            image_format = "png_pipe"
        else:
            raise ValueError("expected a JPEG or PNG ROI mask")
        with av.open(io.BytesIO(data), format=image_format) as source:
            frames = source.decode(video=0)
            frame = next(frames, None)
            if frame is None or next(frames, None) is not None:
                raise ValueError("expected exactly one image in the ROI mask")
            pixels = frame.to_ndarray(format="rgb24").any(axis=2).tobytes()
            return cls(frame.width, frame.height, pixels, hashlib.sha256(data).hexdigest())

    def check_size(self, width, height):
        if (width, height) != (self.width, self.height):
            raise ValueError(f"ROI mask {self.width}x{self.height} does not match video {width}x{height}")

    def contains(self, box):
        # GRAM's inROI uses the nearest one-based centre pixel and excludes exact black.
        x = min(self.width, max(1, math.floor((box[0] + box[2]) / 2 + 0.5)))
        y = min(self.height, max(1, math.floor((box[1] + box[3]) / 2 + 0.5)))
        return bool(self.pixels[(y - 1) * self.width + x - 1])

    def select(self, detections):
        return [row for row in detections if self.contains(row["xyxy"])]
