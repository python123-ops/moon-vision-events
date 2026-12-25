"""Media-time sampling for RTSP streams and recorded video."""

import threading


class FixedSampler:
    def __init__(self, fps):
        self.interval_us = None if fps == "source" else 1_000_000 / fps
        self.skipped_frames = 0
        self.pressure_skips = 0
        self._next_us = 0

    def reset_media_clock(self):
        self._next_us = 0

    def admit(self, pts_us, *, ready=None):
        if self.interval_us is None:
            return True
        if pts_us < self._next_us:
            self.skipped_frames += 1
            return False
        # A busy queue defers this opportunity. Keep the current time slot
        # open so a later source frame can use it when capacity returns.
        if ready is not None and not ready():
            self.pressure_skips += 1
            self.skipped_frames += 1
            return False
        self._next_us = (int(pts_us / self.interval_us) + 1) * self.interval_us
        return True


class AdaptiveSampler:
    def __init__(self, ceiling_fps):
        self.ceiling_fps = ceiling_fps
        self.floor_fps = min(2.0, ceiling_fps)
        self.lowest_feedback_fps = ceiling_fps
        self.skipped_frames = 0
        self._target_fps = self.floor_fps
        self._service_ns = None
        self._sample_at_us = None
        self._lock = threading.Lock()

    @property
    def target_fps(self):
        with self._lock:
            return self._target_fps

    def observe(self, processing_ns):
        """Update the budget from inference, serialization and delivery time."""
        processing_ns = max(1, processing_ns)
        if self._service_ns is None:
            self._service_ns = processing_ns
        else:
            # Reduce load promptly and require sustained headroom before restoring it.
            weight = 0.5 if processing_ns > self._service_ns else 0.125
            self._service_ns += weight * (processing_ns - self._service_ns)
        rate = min(self.ceiling_fps, max(self.floor_fps, 0.85e9 / self._service_ns))
        with self._lock:
            self._target_fps = rate
            self.lowest_feedback_fps = min(self.lowest_feedback_fps, rate)

    def reset_media_clock(self):
        self._sample_at_us = None

    def admit(self, pts_us):
        """Apply the current cadence before assigning a sample sequence number."""
        if self._sample_at_us is None:
            self._sample_at_us = pts_us
            return True
        interval_us = round(1_000_000 / self.target_fps)
        elapsed = pts_us - self._sample_at_us
        if elapsed < interval_us:
            self.skipped_frames += 1
            return False
        # Advance by whole periods to keep sampling on the media-time grid.
        self._sample_at_us += (elapsed // interval_us) * interval_us
        return True
