import math
import tempfile
import unittest
import wave
from array import array
from dataclasses import replace
from pathlib import Path
from uuid import UUID

from voice_probe import audio as a
from voice_probe.contract import Frame, Progress

MS = 1_000_000
ATTEMPT, RESPONSE = UUID(int=1), UUID(int=2)


class Clock:
    now = 0

    def monotonic_ns(self):
        return self.now


def signal(i, hz, amplitude):
    return round(amplitude * math.sin(i * math.tau * hz / 16000))


class DuplexAudio(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "fixture.wav"
        self.reply = array("h", (signal(i, 211, 7000) + signal(i, 503, 1400)
                                 for i in range(16000)))
        with wave.open(str(self.path), "wb") as wav:
            wav.setparams((1, 2, 16000, 0, "NONE", ""))
            wav.writeframes(self.reply)
        self.clock = Clock()
        self.stops = []

    def stop(self, response, deadline):
        self.stops.append((response, self.clock.now, deadline))
        return Progress(response, self.clock.now + MS, "sink", 1900, 1900, MS)

    def probe(self):
        self.clock.now = 0
        p = a.Probe(self.path, ATTEMPT, RESPONSE, self.clock, self.stop, 9000*MS,
                    first_sample_ns=0, echo_offset_frames=320, background_rms=150)
        self.addCleanup(p.abort)
        return p

    def feed(self, p, *, correction=True, echo=True, sizes=(91, 319, 230),
             cutoff=180, lost=False, stall=False):
        mic = array("h")
        for i in range(16000):
            background = signal(i, 61, 200)
            reply = self.reply[i-320]//2 if echo and 320 <= i < cutoff*16 else 0
            voice = signal(i, 367, 3000) if correction and 1600 <= i < 7200 else 0
            mic.append(background + reply + voice)
        start = seq = 0
        while start < len(mic):
            end = min(len(mic), start + sizes[seq % len(sizes)])
            self.clock.now = end*a.SAMPLE_NS + (120*MS if stall and seq >= 10 else 0)
            frame = Frame(ATTEMPT, seq + int(lost and seq > 0), self.clock.now,
                          a.PCM, memoryview(mic)[start:end])
            p.observe(frame, p.reference)
            start, seq = end, seq + 1
        p.marks = a.Marks(self.clock, 20*MS, 100*MS, cutoff*MS, MS, False)
        return mic

    def score(self, p, progress=None):
        return p.assess(RESPONSE, p.stop_requested_ns,
                        (p.ack,) if progress is None else progress)

    def test_local_reply_and_bounded_frames(self):
        p = self.probe()
        self.assertEqual(p.reference.cast("h"), memoryview(self.reply))
        self.feed(p, sizes=(320,))
        self.assertEqual(p.buffering.microphone, a.PCM)
        self.assertEqual(p.buffering.largest_frame_bytes, 640)
        self.assertEqual(p.buffering.longest_gap_ns, 20*MS)
        self.assertEqual(p.buffering.microphone_queue_peak_bytes, 32000)
        self.assertEqual(p.buffering.playback_queue_peak_bytes, 32000)
        self.assertEqual(len(p.mic), 256000)
        q = self.probe()
        with self.assertRaises(ValueError):
            q.observe(Frame(ATTEMPT, 0, 0, replace(a.PCM, channels=2),
                            memoryview(b"xx")), q.reference)
        raw = self.path.read_bytes()
        for invalid in (raw[:-1], raw[:20]+b"\x03\x00"+raw[22:], b"bad"):
            self.path.write_bytes(invalid)
            with self.assertRaises(ValueError):
                self.probe()

    def test_first_words_survive_overlap(self):
        for sizes in ((320,), (91, 319, 230), (1100, 37)):
            p = self.probe()
            actual = self.feed(p, sizes=sizes)
            def listen(pcm, start, end):
                self.assertEqual((start, end), (1616, 2864))
                self.assertEqual(pcm.cast("h")[1500:7200], memoryview(actual)[1500:7200])
                return True
            p.listen = listen
            self.assertTrue(self.score(p).correction_audible)
            self.assertEqual(p.overlap_frames, 1248)
            self.assertEqual(p.detection.speech_onset_ns, 100*MS)
            arrival = next(t for t in p.receipts_ns if t >= 140*MS)
            self.assertEqual(p.detection.triggered_ns, arrival)
        self.assertEqual([s[0] for s in self.stops], [RESPONSE]*3)

    def test_echo_and_background_controls(self):
        for echo in (False, True):
            p = self.probe()
            self.feed(p, correction=False, echo=echo, cutoff=1000)
            self.assertIsNone(p.detection.triggered_ns)
            if echo:
                self.assertGreater(p.echo_millidb, -24000)
            else:
                self.assertLess(p.echo_millidb, -40000)
        self.assertEqual(self.stops, [])

    def test_audible_cutoff_uses_one_clock(self):
        for cutoff in (180, 690):
            p = self.probe()
            self.feed(p, cutoff=cutoff, sizes=(320,))
            p.listen = lambda *_: True
            result = self.score(p)
            self.assertEqual(p.provenance, "offline")
            self.assertTrue(p.usable)
            self.assertEqual(result.audible_cutoff_ns, cutoff*MS)
            self.assertEqual(p.latency_upper_ns, (cutoff-100+2)*MS)
            self.assertEqual(p.ack.observed_ns, 141*MS)
            self.assertEqual(self.stops[-1], (RESPONSE, 140*MS, 9000*MS))
        for change in (dict(clock=Clock()), dict(cutoff_ns=None), dict(onset_ns=None),
                       dict(uncertainty_ns=None), dict(uncertainty_ns=45*MS)):
            p = self.probe()
            self.feed(p)
            p.marks = replace(p.marks, **change)
            p.listen = lambda *_: True
            self.assertIsNone(self.score(p).correction_audible)
            self.assertFalse(p.usable)

    def test_progress_and_overflow_uncertainty(self):
        for lost, lower in ((False, 1400), (True, 1400), (False, None)):
            p = self.probe()
            self.feed(p, lost=lost)
            p.listen = lambda *_: False
            bound = Progress(RESPONSE, 160*MS, "conservative-bound", lower, 2240, 30*MS)
            result = self.score(p, (bound,))
            self.assertEqual(p.progress, (bound,))
            self.assertEqual(p.buffering.dropped_frames, int(lost))
            self.assertEqual(p.usable, not lost and lower is not None)
            if not lost:
                self.assertIs(result.correction_audible, False)
        p = self.probe()
        self.feed(p, stall=True)
        self.assertTrue(p.timing_gap)
        self.assertGreater(p.buffering.longest_gap_ns, 100*MS)
        p.listen = lambda *_: True
        self.assertIsNone(self.score(p).correction_audible)
        self.assertFalse(p.usable)
        p = self.probe()
        self.feed(p)
        p.listen = lambda *_: True
        self.score(p, ())
        self.assertFalse(p.usable)
        p = self.probe()
        with self.assertRaises(BufferError):
            p.observe(Frame(ATTEMPT, 0, 0, a.PCM, memoryview(bytes(3202))), p.reference)
        self.assertTrue(p.overflow)
        self.assertFalse(p.usable)
        self.assertFalse(any(p.reference))

    def test_samples_cleared_on_exit(self):
        def cancel(response, deadline):
            raise TimeoutError("stop cancelled")

        p = self.probe()
        p.stop = cancel
        with self.assertRaises(TimeoutError):
            self.feed(p)
        self.assertEqual(p.stop_requested_ns, 145625000)
        self.assertFalse(any(p.reference))
        self.assertFalse(any(p.mic))
        self.assertFalse(p.usable)

        for mode in ("score", "abort", "error"):
            p = self.probe()
            ref, mic = p.reference, memoryview(p.mic)
            self.feed(p, correction=mode != "abort")
            self.assertTrue(any(mic))
            if mode == "score":
                self.score(p)
            elif mode == "abort":
                count = len(self.stops)
                p.abort()
                with self.assertRaises(ValueError):
                    p.observe(Frame(ATTEMPT, 100, self.clock.now, a.PCM, ref[:640]), ref)
                self.assertEqual(len(self.stops), count)
            else:
                def fail(*args):
                    raise RuntimeError("cancelled")
                p.listen = fail
                with self.assertRaises(RuntimeError):
                    self.score(p)
            self.assertFalse(any(ref))
            self.assertFalse(any(mic))


if __name__ == "__main__":
    unittest.main()
