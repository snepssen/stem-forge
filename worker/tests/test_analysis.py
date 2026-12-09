# Stem Forge worker — MIT licence.
# The analysis engine on synthetic material whose answers are known.
import json
import math
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from stemforge_worker import analysis as A  # noqa: E402
from stemforge_worker import wavio  # noqa: E402

R = 48000
FFMPEG = shutil.which("ffmpeg") or next((p for p in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg")
                                         if Path(p).exists()), None)


def sine(f, seconds, amp=0.5, rate=R, phase=0.0):
    t = np.arange(int(seconds * rate)) / rate
    return amp * np.sin(2 * np.pi * f * t + phase)


def stereo(m):
    return np.vstack([m, m])


def kick_track(seconds, every, start=0.0, rate=R):
    """Decaying 55 Hz thumps every `every` seconds from `start`."""
    x = np.zeros(int(seconds * rate))
    hit = sine(55, 0.25, 0.8) * np.exp(-np.arange(int(0.25 * rate)) / (0.06 * rate))
    t = start
    times = []
    while t + 0.25 < seconds:
        i = int(t * rate)
        x[i:i + hit.size] += hit
        times.append(t)
        t += every
    return x, times


def make_project(d, stems, rate=R):
    """A project folder as Phase 1 writes it, from {group: (2, n) audio}."""
    d = Path(d)
    (d / "stems").mkdir(parents=True, exist_ok=True)
    out = []
    for g, a in stems.items():
        f = f"stems/{g}.wav"
        wavio.write_float(d / f, a.astype(np.float32), rate)
        out.append({"group": g, "label": A.LABEL[g], "file": f, "members": [], "sha256": wavio.sha256_file(d / f)})
    (d / "project.json").write_text(json.dumps({"stems": out, "sampleRate": rate}))
    return d


class Loudness(unittest.TestCase):
    def test_bs1770_reference_tone(self):
        # EBU Tech 3341 test 1: stereo 1 kHz at −23 dBFS reads −23.0 LUFS.
        x = stereo(sine(1000, 20, 10 ** (-23 / 20)))
        hop = int(R * A.FRAME_S)
        n = -(-x.shape[1] // hop)
        i, lra, short = A.loudness(x, R, hop, n)
        self.assertAlmostEqual(i, -23.0, delta=0.1)
        self.assertLess(lra, 0.2)
        self.assertAlmostEqual(float(np.median(short)), -23.0, delta=0.1)

    def test_other_rates(self):
        for rate in (44100, 96000):
            x = stereo(sine(1000, 10, 10 ** (-20 / 20), rate))
            hop = int(rate * A.FRAME_S)
            self.assertAlmostEqual(A.loudness(x, rate, hop, -(-x.shape[1] // hop))[0], -20.0, delta=0.1, msg=rate)

    def test_true_peak_between_samples(self):
        # fs/4 at 45°: every sample sits at ±0.707, the wave itself reaches 1.0.
        x = stereo(sine(R / 4, 1, 1.0, phase=math.pi / 4))
        self.assertAlmostEqual(20 * math.log10(np.max(np.abs(x))), -3.01, delta=0.02)
        self.assertAlmostEqual(A.true_peak(x), 0.0, delta=0.2)


class Events(unittest.TestCase):
    def test_kicks_found_once_each(self):
        x, times = kick_track(12, 0.5, 1.0)
        found = A.kicks(x, R)
        self.assertEqual(len(found), len(times))
        for (t, _, _), want in zip(found, times):
            self.assertLess(abs(t - want), 0.01)

    def test_onsets(self):
        x = np.zeros(R * 6)
        rng = np.random.default_rng(1)
        clicks = [0.5, 1.25, 2.0, 3.1, 4.4]
        for t in clicks:
            i = int(t * R)
            x[i:i + 2400] += rng.standard_normal(2400) * np.exp(-np.arange(2400) / 300) * 0.5
        found = [t for t, _ in A.onsets(x, R)]
        self.assertEqual(len(found), len(clicks))
        for t, want in zip(found, clicks):
            self.assertLess(abs(t - want), 0.02)


class Pitch(unittest.TestCase):
    def voice(self, f, seconds, harmonics=(1, 2, 3, 4, 5)):
        return sum(sine(f * h, seconds, 0.2 / h) for h in harmonics)

    def test_lowest_and_highest_sustained(self):
        x = np.concatenate([self.voice(147, 1.0), np.zeros(R // 4), self.voice(220, 1.0),
                            np.zeros(R // 4), self.voice(440, 1.0)])
        p = A.pitch_range(x, R, -(-len(x) // int(R * A.FRAME_S)))
        self.assertEqual(p["lowest_note"], "D3")
        self.assertEqual(p["highest_note"], "A4")
        self.assertTrue(p["reliable"])

    def test_octave_guard(self):
        # No energy at 110 Hz: whatever YIN says, the lowest note is A3, not A2.
        x = self.voice(110, 1.5, harmonics=(2, 3, 4, 5, 6))
        p = A.pitch_range(x, R, -(-len(x) // int(R * A.FRAME_S)))
        self.assertEqual(p["lowest_note"], "A3")

    def test_short_blips_are_not_notes(self):
        x = np.concatenate([self.voice(98, 0.08), np.zeros(R // 4), self.voice(196, 1.0)])
        p = A.pitch_range(x, R, -(-len(x) // int(R * A.FRAME_S)))
        self.assertEqual(p["lowest_note"], "G3")


@unittest.skipUnless(FFMPEG, "no ffmpeg")
class Codec(unittest.TestCase):
    def test_pre_echo_on_clicks_after_silence(self):
        # Sharp hits out of silence are where a transform codec smears
        # noise ahead of the attack; the measure must see it.
        rng = np.random.default_rng(3)
        x = np.zeros(R * 8)
        for t in [0.5 + 0.37 * i for i in range(20)]:
            i = int(t * R)
            x[i:i + 1200] += rng.standard_normal(1200) * np.exp(-np.arange(1200) / 150) * 0.6
        found = {c["id"]: c for c in A.codec_damage(FFMPEG, stereo(x), R, A.onsets(x, R), None)}
        measured = [c for c in found.values() if c["available"]]
        self.assertTrue(measured)
        for c in measured:
            self.assertGreater(c["pre_echo_share"], 0.3, c["id"])
            self.assertGreater(c["pre_echo_db_median"], 3.0, c["id"])


class Project(unittest.TestCase):
    """A whole synthetic song: 10 s of vocals alone, then drums and bass."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="stemforge-analysis-")
        n = 30 * R
        rng = np.random.default_rng(7)
        kick, cls.kick_times = kick_track(30, 0.5, 10.0)
        bass = np.zeros(n)
        bass[10 * R:] = sine(50, 20, 0.3) + 0.3 * sine(100, 20, 0.3)
        vox = sum(sine(196 * h, 30, 0.15 / h) for h in (1, 2, 3, 4)) * (0.6 + 0.4 * np.sin(2 * np.pi * 0.25 * np.arange(n) / R))
        # melodic: a wide pad whose low-mid sits on top of the bass's harmonics
        padL, padR = rng.standard_normal(n) * 0.02, rng.standard_normal(n) * 0.02
        resid = rng.standard_normal((2, n)) * 1e-4
        cls.stems = {"vocals": stereo(vox), "drums": stereo(kick), "bass": stereo(bass),
                     "melodic": np.vstack([padL, padR]), "residual": resid}
        cls.dir = make_project(cls.tmp, cls.stems)
        cls.result = A.analyze_project(cls.dir, FFMPEG)
        cls.doc = json.loads((cls.dir / "analysis.json").read_text())

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_file_shape(self):
        d = self.doc
        self.assertEqual(d["format"], "stem-forge-analysis")
        self.assertEqual(d["frame_count"], 300)
        for g in ["mix", "vocals", "drums", "bass", "melodic", "residual"]:
            fr = d["tracks"][g]["frames"]
            self.assertEqual(len(fr["level_db"]), 300)
            self.assertEqual(set(fr["bands_db"]), set(A.BAND_IDS))

    def test_mix_is_the_sum_of_the_stems(self):
        mix = sum(self.stems.values())
        hop = int(R * A.FRAME_S)
        i = A.loudness(mix, R, hop, 300)[0]
        self.assertAlmostEqual(self.doc["tracks"]["mix"]["summary"]["lufs_integrated"], round(i, 2), delta=0.01)

    def test_sections_and_events(self):
        secs = self.doc["sections"]
        self.assertEqual([s["kind"] for s in secs], ["intro", "full"])
        self.assertAlmostEqual(secs[1]["start"], 10.0, delta=1.0)
        ins = {e["stem"]: e["t"] for e in self.doc["events"] if e["kind"] == "in"}
        self.assertAlmostEqual(ins["drums"], 10.0, delta=1.0)
        self.assertAlmostEqual(ins["bass"], 10.0, delta=1.0)

    def test_kicks_and_kick_bass(self):
        kicks = self.doc["tracks"]["drums"]["kicks"]
        self.assertEqual(len(kicks), len(self.kick_times))
        kb = self.doc["masking"]["kick_bass"]
        self.assertEqual(kb["kicks"], len(kicks))

    def test_masking(self):
        pairs = {(p["a"], p["b"]): p["bands"] for p in self.doc["masking"]["pairs"]}
        # a 50 Hz bass and a 55 Hz kick fight in the sub band, from 10 s on
        self.assertIn("sub", pairs[("drums", "bass")])
        self.assertGreaterEqual(pairs[("drums", "bass")]["sub"]["spans"][0][0], 9.5)
        # the vocal never reaches the sub band (beyond the click of the
        # test signal's hard start, one 100 ms frame)
        for (a, b), bands in pairs.items():
            if "vocals" in (a, b) and "sub" in bands:
                self.assertLessEqual(bands["sub"]["share"], 0.01)

    def test_pitch(self):
        p = self.doc["pitch"]["vocals"]
        self.assertEqual(p["lowest_note"], "G3")
        self.assertEqual(p["highest_note"], "G3")

    def test_translation(self):
        tr = self.doc["translation"]
        self.assertEqual(tr["stems"]["bass"]["mono_fold_db"], 0.0)        # identical channels
        self.assertAlmostEqual(tr["stems"]["melodic"]["mono_fold_db"], -3.0, delta=0.2)   # unrelated channels
        self.assertGreater(tr["stems"]["bass"]["sub_share_of_bass"], 50)    # 50 Hz is sub
        self.assertGreater(tr["stems"]["drums"]["sub_share_of_bass"], 50)   # and so is the 55 Hz kick

    def test_cached_and_deterministic(self):
        before = (self.dir / "analysis.json").read_bytes()
        self.assertTrue(A.analyze_project(self.dir, FFMPEG)["cached"])
        A.analyze_project(self.dir, FFMPEG, force=True)
        self.assertEqual(before, (self.dir / "analysis.json").read_bytes())

    def test_log(self):
        self.assertTrue(any(line.startswith("Sections: Intro 0:00–0:10") for line in self.result["log"]), self.result["log"])

    @unittest.skipUnless(FFMPEG, "no ffmpeg")
    def test_codec(self):
        c = {x["id"]: x for x in self.doc["translation"]["codec"]}
        for cid in ("aac_128", "opus_160"):
            if not c[cid]["available"]:
                continue        # this ffmpeg lacks the encoder
            self.assertEqual(c[cid]["delay_samples"], 0)
            self.assertLess(c[cid]["damage_db"], -5)
            self.assertIsNotNone(c[cid]["true_peak_dbtp"])

    @unittest.skipUnless(FFMPEG, "no ffmpeg")
    def test_loudness_agrees_with_ffmpeg(self):
        """An independent BS.1770 implementation (ffmpeg's ebur128 filter; the
        parsing follows media-preflight's) must agree with ours."""
        for g in ("vocals", "drums", "melodic"):
            e = subprocess.run([FFMPEG, "-nostdin", "-hide_banner", "-nostats", "-i", str(self.dir / f"stems/{g}.wav"),
                                "-af", "ebur128=peak=true", "-f", "null", "-"], capture_output=True, text=True).stderr
            tail = e.split("Summary:")[-1]
            i = float(re.search(r"I:\s*(-?[\d.]+)\s*LUFS", tail).group(1))
            lra = float(re.search(r"LRA:\s*(-?[\d.]+)\s*LU", tail).group(1))
            s = self.doc["tracks"][g]["summary"]
            self.assertAlmostEqual(s["lufs_integrated"], i, delta=0.11, msg=g)
            if g != "drums":    # its LRA hangs on the 3 s ramp after silence: an edge case of the test signal
                self.assertAlmostEqual(s["lra_lu"], lra, delta=0.25, msg=g)


if __name__ == "__main__":
    unittest.main()


class Measure(unittest.TestCase):
    def test_measure_file(self):
        import tempfile, os
        from stemforge_worker import measure, wavio
        x = 10 ** (-23 / 20) * np.sin(2 * np.pi * 1000 * np.arange(R * 10) / R)
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "a.wav")
            wavio.write_float(path, stereo(x).astype(np.float32), R)
            r = measure.measure_file(path, FFMPEG, codec=bool(FFMPEG))
        self.assertAlmostEqual(r["lufs_integrated"], -23.0, delta=0.05)
        self.assertEqual(max(r["bands_db"], key=lambda k: r["bands_db"][k] if k != "vocal_focus" else -999), "mid")
        self.assertTrue(r["spectrum"]["hz"])
        if FFMPEG:
            self.assertTrue(any(c["available"] for c in r["codec"]))
