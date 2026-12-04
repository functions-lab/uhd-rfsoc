"""The device time carried over a retune (D2, Protocol §8): the same
instant in the new tick rate, without the bias of the AXI-Lite accesses.

On the board the timekeeper is read, the converter clock changes, and the
time is loaded again in the new rate; every Python AXI-Lite access takes
tens of microseconds. Measured on zcu216-1 before this fix: each retune
stepped the device time by -0.124 +- 0.004 ms (the read is older than the
host stamp taken after it; the value is computed before the writes that
load it). Here a fake device runs its timekeeper on a fake host clock that
every register access advances by a fixed latency (a read samples in the
middle of its latency, a write lands at its end), so the step a carry
leaves is exactly computable: it must be within 20 us, with no systematic
sign, also with jitter on every access."""
import os
import random
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
sys.path.insert(0, HERE)
import eth100g  # noqa: E402
from test_ttl import stub_hw  # noqa: E402


class FakeClock:
    def __init__(self):
        self.t = 1000.0

    def __call__(self):
        return self.t


class RunningTimekeeper:
    """Wraps test_ttl.StreamerRegs: a timekeeper that runs on `clock` at the
    tick rate `rate_of()`, accesses that take time (read_s / write_s, plus
    +-jitter_s uniform), TIME_CTRL [0] loading TIME_SET when the write lands.
    segs: (host instant, device ticks, rate) -- the device time is
    ticks + (h - instant) * rate within a segment."""

    def __init__(self, regs, clock, rate_of, read_s=10e-6, write_s=15e-6, jitter_s=0.0, seed=1):
        self.regs, self.clock, self.rate_of = regs, clock, rate_of
        self.read_s, self.write_s, self.jitter_s = read_s, write_s, jitter_s
        self.rng = random.Random(seed)
        self.segs = [(clock(), 0, rate_of())]
        self.loads = []                       # (host instant, value)
        self._frozen_hi = 0
        self._read, self._write = regs.read, regs.write
        regs.read, regs.write = self.read, self.write

    def _lat(self, base):
        return base + (self.rng.uniform(-self.jitter_s, self.jitter_s) if self.jitter_s else 0.0)

    def now(self, h=None):
        h = self.clock() if h is None else h
        h0, v0, r = self.segs[-1]
        return int(v0 + (h - h0) * r)

    def rate_changed(self):
        """The converter clock changed: the counter goes on at the new rate."""
        h = self.clock()
        self.segs.append((h, self.now(h), self.rate_of()))

    def secs(self, h):
        """Device seconds at host instant h in the segment in effect then
        (what continuity is judged on)."""
        for h0, v0, r in reversed(self.segs):
            if h0 <= h:
                return (v0 + (h - h0) * r) / r
        raise ValueError(h)

    def read(self, off):
        e = eth100g
        lat = self._lat(self.read_s)
        self.clock.t += lat / 2
        if off == e.STR_TIME_NOW_LO:
            t = self.now()
            self._frozen_hi = t >> 32
            v = t & 0xFFFFFFFF
        elif off == e.STR_TIME_NOW_HI:
            v = self._frozen_hi
        else:
            v = self._read(off)
        self.clock.t += lat / 2
        return v

    def write(self, off, v):
        e = eth100g
        self.clock.t += self._lat(self.write_s)
        self._write(off, v)
        if off == e.STR_TIME_CTRL and v & 1:
            h = self.clock()
            val = self.regs.time
            self.segs.append((h, val, self.rate_of()))
            self.loads.append((h, val))


def carry_setup(jitter_s=0.0, seed=1, read_s=10e-6, write_s=15e-6):
    hb, regs, msgs = stub_hw()
    clock = FakeClock()
    hb._clock = clock
    tk = RunningTimekeeper(regs, clock, lambda: hb.tick_rate, read_s=read_s, write_s=write_s,
                           jitter_s=jitter_s, seed=seed)
    # 100 s of device time at the old rate before the change
    tk.segs = [(clock(), int(100 * hb.tick_rate), hb.tick_rate)]
    inner = hb._retune_hw

    def retune_hw(v):
        inner(v)
        clock.t += 0.8                      # the MMCM, MTS: ~1 s of host time
        tk.rate_changed()
    hb._retune_hw = retune_hw
    return hb, regs, msgs, clock, tk


def step_of(hb, tk, clock, f):
    """Retune to factor f; the step (s) the carry left: device seconds just
    after it minus the old timeline extrapolated to the same instant."""
    old = tk.segs[-1]
    hb._retune_to(hb._variant_of(f))
    h = clock()
    after = tk.secs(h)
    before = (old[1] + (h - old[0]) * old[2]) / old[2]
    return after - before


class TimeCarry(unittest.TestCase):
    def test_fixed_latency_no_bias(self):
        """Fixed 10 us reads and 15 us writes: the step is far below 20 us
        (the old code left -(read + 2 writes + busy read + write)...)."""
        hb, regs, msgs, clock, tk = carry_setup()
        steps = [step_of(hb, tk, clock, f) for f in (4, 2, 4, 2)]
        for s in steps:
            self.assertLess(abs(s), 20e-6, steps)
        self.assertTrue(any("carried over" in m for m in msgs))

    def test_jitter_no_systematic_sign(self):
        """+-5 us of jitter on every access, 20 retunes: every step within
        20 us, and their mean within 5 us of 0 (no accumulating bias)."""
        hb, regs, msgs, clock, tk = carry_setup(jitter_s=5e-6, seed=7)
        steps = [step_of(hb, tk, clock, 4 if i % 2 == 0 else 2) for i in range(20)]
        self.assertLess(max(abs(s) for s in steps), 20e-6, steps)
        self.assertLess(abs(sum(steps) / len(steps)), 5e-6, steps)

    def test_slow_accesses(self):
        """Python on the board: 40 us reads, 60 us writes (fixed). The old
        code's step here is about -0.3 ms; the carry must stay within 20 us."""
        hb, regs, msgs, clock, tk = carry_setup(read_s=40e-6, write_s=60e-6)
        for f in (4, 2):
            s = step_of(hb, tk, clock, f)
            self.assertLess(abs(s), 20e-6, s)

    def test_residual_corrected_by_a_second_load(self):
        """One write far slower than the calibration (the board was busy):
        the read-back sees the residual and a second load corrects it; both
        loads are generations of the record (same cause), the last one
        the carried time."""
        hb, regs, msgs, clock, tk = carry_setup()
        e = eth100g
        write = tk.write
        hit = []

        def slow_once(off, v):
            if off == e.STR_TIME_CTRL and v & 1 and not hit:
                hit.append(1)
                clock.t += 300e-6              # this strobe lands 0.3 ms late
            write(off, v)
        regs.write = slow_once
        g0 = regs.tbgen
        s = step_of(hb, tk, clock, 4)
        self.assertLess(abs(s), 20e-6, s)
        self.assertEqual(len(tk.loads), 2)
        tb = [(g, c) for _, g, _, c, _ in hb.ttl_time_bases()]
        self.assertEqual(tb[-2:], [(g0 + 1, "retune"), (g0 + 2, "retune")])
        self.assertTrue(any("second load" in m for m in msgs), msgs)

    def test_static_timekeeper_is_not_corrected(self):
        """A timekeeper that does not advance between two reads (no
        converter clock) cannot be verified: one load, no correction."""
        hb, regs, msgs = stub_hw()
        hb._retune_to(hb._variant_of(4))
        loads = [x for x in regs.log if x[0] == eth100g.STR_TIME_CTRL and x[1] & 1]
        self.assertEqual(len(loads), 1)


if __name__ == "__main__":
    unittest.main()
