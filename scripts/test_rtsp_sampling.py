import unittest

from rtsp_sampling import AdaptiveSampler, FixedSampler


class FixedSamplerTests(unittest.TestCase):
    def test_source_and_fixed_rate_resume_on_a_new_media_clock(self):
        points = [0, 40_000, 80_000, 370_000, 400_000]
        source = FixedSampler("source")
        self.assertTrue(all(source.admit(pts) for pts in points))
        self.assertEqual(source.skipped_frames, 0)
        fixed = FixedSampler(12.5)
        self.assertEqual([pts for pts in points if fixed.admit(pts)], [0, 80_000, 370_000, 400_000])
        fixed.reset_media_clock()
        self.assertTrue(fixed.admit(0))
        self.assertFalse(fixed.admit(40_000))
        self.assertEqual(fixed.skipped_frames, 2)


class AdaptiveSamplerTests(unittest.TestCase):
    def test_load_reduces_rate_before_gradual_recovery(self):
        sampler = AdaptiveSampler(12.5)
        self.assertEqual(sampler.target_fps, 2.0)
        sampler.observe(50_000_000)
        self.assertEqual(sampler.target_fps, 12.5)
        sampler.observe(350_000_000)
        self.assertAlmostEqual(sampler.target_fps, 4.25)
        sampler.observe(50_000_000)
        self.assertGreater(sampler.target_fps, 4.25)
        self.assertLess(sampler.target_fps, 12.5)
        for _ in range(40):
            sampler.observe(50_000_000)
        self.assertEqual(sampler.target_fps, 12.5)
        self.assertAlmostEqual(sampler.lowest_feedback_fps, 4.25)

    def test_floor_respects_low_requested_fps(self):
        for ceiling, floor in ((12.5, 2.0), (1.5, 1.5)):
            with self.subTest(ceiling=ceiling):
                sampler = AdaptiveSampler(ceiling)
                sampler.observe(2_000_000_000)
                self.assertEqual(sampler.target_fps, floor)

    def test_media_cadence_and_source_gap(self):
        sampler = AdaptiveSampler(5.0)
        sampler.observe(50_000_000)
        points = [0, 40_000, 199_999, 200_000, 1_255_000, 1_280_000, 1_400_000]
        self.assertEqual([pts for pts in points if sampler.admit(pts)],
                         [0, 200_000, 1_255_000, 1_400_000])
        self.assertEqual(sampler.skipped_frames, 3)

    def test_reconnect_restarts_pts_and_keeps_processing_budget(self):
        sampler = AdaptiveSampler(12.5)
        self.assertTrue(sampler.admit(0))
        sampler.observe(340_000_000)
        self.assertFalse(sampler.admit(80_000))
        self.assertTrue(sampler.admit(400_000))
        sampler.reset_media_clock()
        self.assertTrue(sampler.admit(0))
        self.assertFalse(sampler.admit(80_000))
        self.assertAlmostEqual(sampler.target_fps, 2.5)
        self.assertEqual(sampler.skipped_frames, 2)


if __name__ == "__main__":
    unittest.main()
