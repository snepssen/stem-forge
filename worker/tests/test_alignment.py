import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from stemforge_worker import alignment, pipeline, wavio  # noqa: E402


class StemAlignmentTests(unittest.TestCase):
    rate = 12000

    def setUp(self):
        rng = np.random.default_rng(42)
        self.mix = rng.normal(0, 0.07, (2, 20 * self.rate)).astype(np.float32)
        self.extra = rng.normal(0, 0.07, (2, 2264)).astype(np.float32)

    def test_interior_gap_is_removed_before_residual_and_master_is_not_a_stem(self):
        cut = 10 * self.rate
        longer = np.concatenate((self.mix[:, :cut], self.extra, self.mix[:, cut:]), axis=1)
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            source = folder / "source"
            source.mkdir()
            master = source / "Original.wav"
            wavio.write_float(master, self.mix, self.rate)
            wavio.write_float(source / "0 Lead Vocals.wav", longer, self.rate)
            manifest = pipeline.ingest({"stems_dir": source, "project_dir": folder / "project",
                                        "original": str(master)}, lambda _: None, lambda _: None)
            self.assertEqual([s["name"] for s in manifest["stems"]], ["Lead Vocals"])
            edit = manifest["alignment"]
            self.assertEqual(edit["removed_frames"], self.extra.shape[1])
            self.assertLess(abs(edit["start_frame"] - cut), self.rate * 0.01)
            audio, _ = wavio.read_stereo(Path(manifest["cache_dir"]) / manifest["stems"][0]["file"])
            np.testing.assert_array_equal(audio[:, :cut - 200], self.mix[:, :cut - 200])
            np.testing.assert_array_equal(audio[:, cut + 200:], self.mix[:, cut + 200:])

    def test_tail_padding_or_unrelated_master_has_no_interior_gap(self):
        padded = np.concatenate((self.mix, self.extra), axis=1)
        self.assertIsNone(alignment.extra_span(padded, self.mix, self.rate))
        shifted = np.concatenate((self.extra, self.mix), axis=1)
        self.assertIsNone(alignment.extra_span(shifted, self.mix, self.rate))
        self.assertIsNone(alignment.extra_span(padded, self.mix[:, ::-1], self.rate))
