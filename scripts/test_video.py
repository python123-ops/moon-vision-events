"""Exercise video sampling and reconnects without loading model or codec libraries."""

import io
import json
import sys
import unittest
from fractions import Fraction
from threading import Event
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

codec = SimpleNamespace(open=None, error=SimpleNamespace(FFmpegError=OSError))
with patch.dict(sys.modules, {"av": codec, "numpy": SimpleNamespace(), "onnxruntime": SimpleNamespace()}):
    import video


class FileSamplingTests(unittest.TestCase):
    def replay(self, times, *options):
        frames = [SimpleNamespace(pts=900 + ms, time_base=Fraction(1, 1000), width=128, height=100)
                  for ms in times]
        detector = MagicMock(digest="a" * 64, width=416)
        detector.detect.return_value = []
        argv = ["video.py", __file__, "--camera", "gate", "--model", "unused", "--fps", "12.5", *options]
        with (patch.object(video.av, "open") as source, patch.object(video, "load_detector", return_value=detector),
              patch.object(sys, "argv", argv), patch.object(sys, "stdout", io.StringIO()) as out,
              patch.object(sys, "stderr", io.StringIO()) as err):
            source.return_value.__enter__.return_value.decode.return_value = frames
            self.assertEqual(video.main(), 0)
        rows = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual([r["seq"] for r in rows], list(range(1, len(rows) + 1)))
        for call, row in zip(detector.detect.call_args_list, rows, strict=True):
            self.assertIs(call.args[0], frames[times.index(row["pts_us"] // 1000)])
        return rows, json.loads(err.getvalue())

    def test_hold_only_the_latest_distinct_skipped_frame(self):
        times = [0, 40, 80, 100, 120, 120]
        base, stats = self.replay(times)
        self.assertEqual([r["pts_us"] for r in base], [0, 80000])
        self.assertNotIn("include_last", stats)
        self.assertEqual(stats["policy_skipped_frames"], 3)
        rows, stats = self.replay(times, "--include-last")
        self.assertEqual([r["pts_us"] for r in rows], [0, 80000, 120000])
        self.assertTrue(rows[0]["session_id"].startswith(base[0]["session_id"] + "-last-"))
        self.assertTrue(stats["last_frame_added"])
        self.assertEqual((stats["sampled_frames"], stats["policy_skipped_frames"]), (3, 2))

    def test_no_extra_frame_on_grid_or_after_decode_failure(self):
        for times in ([0], [0, 40, 80, 80], [0, 40, 80, 120, 160]):
            rows, stats = self.replay(times, "--include-last", "--session-id", "manual")
            self.assertEqual(rows[-1]["session_id"], "manual")
            self.assertFalse(stats["last_frame_added"])
            self.assertEqual([r["pts_us"] for r in rows], list(range(0, times[-1] * 1000 + 1, 80000)))
        with self.assertRaises(video.MediaClockError):
            self.replay([0, 40, 30], "--include-last")

    def test_duration_is_exclusive_and_extra_frame_is_paced(self):
        times = [0, 40, 80, 120, 160]
        with patch.object(video.time, "sleep") as wait, patch.object(video.time, "monotonic", return_value=0):
            rows, stats = self.replay(times, "--include-last", "--seconds", "0.16", "--realtime")
        self.assertEqual([r["pts_us"] for r in rows], [0, 80000, 120000])
        self.assertEqual([call.args[0] for call in wait.call_args_list], [0, 0.08, 0.12])
        self.assertEqual(stats["policy_skipped_frames"], 1)
        full, _ = self.replay(times, "--include-last")
        self.assertNotEqual(rows[0]["session_id"], full[0]["session_id"])

    def test_reject_live_and_source_modes_before_loading_the_detector(self):
        for options in [["rtsp://camera"], ["rtsps://camera"], ["-"], [__file__, "--live-replay"],
                        [__file__, "--fps", "source"], [__file__, "--adaptive-fps"], [__file__, "--queue-aware"]]:
            argv = ["video.py", "--camera", "gate", "--model", "unused", "--include-last", *options]
            with (self.subTest(options=options), patch.object(sys, "argv", argv), patch.object(sys, "stderr", io.StringIO()),
                  patch.object(video, "load_detector") as load, self.assertRaises(SystemExit) as error):
                video.main()
            self.assertEqual(error.exception.code, 2)
            load.assert_not_called()


class LiveSamplingTests(unittest.TestCase):
    def setUp(self):
        self.source = self.enterContext(patch.object(video.av, "open"))
        self.decode = self.source.return_value.__enter__.return_value.decode
        self.detector = MagicMock(digest="a" * 64, width=416)
        self.detector.detect.return_value = []
        self.enterContext(patch.object(video, "load_detector", return_value=self.detector))
        argv = ["video.py", "rtsp://gate", "--camera", "gate", "--model", "unused",
                "--seconds", "1", "--reconnects", "1"]
        self.enterContext(patch.object(sys, "argv", argv))
        self.enterContext(patch.object(video.time, "sleep"))
        self.out = self.enterContext(patch.object(sys, "stdout", io.StringIO()))
        self.err = self.enterContext(patch.object(sys, "stderr", io.StringIO()))

    @staticmethod
    def frame(ms):
        return SimpleNamespace(pts=ms, time_base=Fraction(1, 1000), width=128, height=100)

    def test_stop_during_repeated_timestamps(self):
        def stalled():
            yield self.frame(100)
            yield self.frame(100)
            self.fail("decoder kept reading a stalled stream after cancellation")

        self.decode.return_value = stalled()
        stop = Event()
        stream = video.samples("rtsp://gate", True, 0, False, lambda pts: True, stop)
        self.assertEqual(next(stream)[:2], (1, 0))
        stop.set()
        self.assertIsNone(next(stream, None))

    def test_inference_error_does_not_reconnect_or_report_stream_loss(self):
        self.decode.return_value = [self.frame(100), self.frame(300)]
        self.detector.detect.side_effect = [[], OSError("inference failed")]
        with self.assertRaisesRegex(OSError, "inference failed"):
            video.main()
        self.assertEqual(self.source.call_count, 1)
        self.assertEqual(json.loads(self.out.getvalue())["kind"], "frame")
        self.assertNotIn("RTSP decode interrupted", self.err.getvalue())

    def test_record_failure_keeps_the_original_error_without_emitting_a_gap(self):
        self.decode.return_value = [self.frame(100)]
        sys.argv.extend(["--record", "frames.jsonl"])
        with patch.object(video.Path, "open") as target:
            output = target.return_value.__enter__.return_value
            output.flush.side_effect = OSError("recording failed")
            with self.assertRaisesRegex(OSError, "recording failed"):
                video.main()
        output.write.assert_called_once()
        self.assertEqual(json.loads(output.write.call_args.args[0])["kind"], "frame")
        self.assertEqual(self.source.call_count, 1)
        self.assertNotIn("RTSP decode interrupted", self.err.getvalue())

    def test_backwards_pts_reconnects_once_and_duration_ends_without_gap(self):
        self.decode.side_effect = [[self.frame(100), self.frame(80)], [self.frame(30), self.frame(1030)]]
        self.assertEqual(video.main(), 0)
        first, gap, resumed = map(json.loads, self.out.getvalue().splitlines())
        self.assertEqual((first["kind"], gap["kind"], resumed["kind"]), ("frame", "gap", "frame"))
        self.assertEqual(gap["reason"], "stream_lost")
        self.assertEqual(gap["session_id"], first["session_id"])
        self.assertNotEqual(resumed["session_id"], first["session_id"])
        self.assertEqual((resumed["seq"], resumed["pts_us"]), (1, 0))
        self.assertEqual(self.source.call_count, 2)
