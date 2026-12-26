import importlib.util
import struct
import unittest
import zlib

from roi import DetectionMask


class DetectionMaskTest(unittest.TestCase):
    def test_exact_black_half_pixels_and_edges(self):
        mask = DetectionMask(3, 2, bytes([0, 1, 0, 0, 0, 1]), "test")
        rows = [{"xyxy": box} for box in (
            [0, 0, 1, 1], [0, 0, 3, 2], [2.5, 1.5, 3, 2], [1, 1, 3, 2],
        )]
        self.assertEqual(mask.select(rows), [rows[1], rows[2]])
        self.assertEqual(mask.select([]), [])
        self.assertEqual(len(rows), 4)
        mask.check_size(3, 2)
        with self.assertRaisesRegex(ValueError, "does not match"):
            mask.check_size(2, 3)
        with self.assertRaisesRegex(ValueError, "included pixel"):
            DetectionMask(3, 2, bytes(6), "empty")

    @unittest.skipUnless(importlib.util.find_spec("av") and importlib.util.find_spec("numpy"), "video extras")
    def test_decode_png_and_reject_other_formats(self):
        def chunk(kind, data):
            return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

        header = struct.pack(">IIBBBBB", 2, 1, 8, 2, 0, 0, 0)
        png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
               + chunk(b"IDAT", zlib.compress(bytes([0, 0, 0, 0, 0, 1, 0]))) + chunk(b"IEND", b""))
        mask = DetectionMask.decode(png)
        self.assertEqual(mask.pixels, bytes([0, 1]))
        with self.assertRaisesRegex(ValueError, "JPEG or PNG"):
            DetectionMask.decode(b"invalid")
