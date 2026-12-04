#!/usr/bin/env python3
"""ttl_loop_check.py -- timed TTL outputs looped back into the TTL inputs
through UHD, on a ZCU216 image with TTL inputs and timed TTL outputs.

    sudo -E uhd-rfsoc /usr/bin/python3 host/tools/ttl_loop_check.py --addr <board> [--rate R]
         [--pulses 100] [--max-width-beats 8] [--d-us adaptive|20,50,...] [--d-max-us 200000]
         [--reps 20] [--json out.json]
    python3 host/tools/ttl_loop_check.py --selftest

Wiring: jumpers from PMOD1 pins (the outputs, output j = PMOD1_j) to PMOD0
pins (the inputs, input i = PMOD0_i), any number,
in any order. Nothing to configure: the tool finds them.

  pins     the pin rule (ttl_pin_safety.py): OE 0, levels 0, then every
           PMOD1 pin's read-back watched with OE 0 for 3 s. An undriven
           ZCU216 PMOD1 pin reads steady high; one that reads low or changes
           is driven from outside: reported and never enabled. Every later
           step drives ONE pin, its level set before its OE, and OE is 0
           again at the end (also on an exception, Ctrl-C or SIGTERM). The
           inputs' edges during those 3 s (every output idle) mark the
           inputs that carry a signal of their own (driven from outside: an
           external TTL source, a generator): reported, never taken as a
           jumper -- the same rule for every input, PMOD0_0 included; an
           input with no signal of its own is never excluded.
  map      each safe output alone: 3 pulses of 1 ms, 3 ms apart (6
           toggles at known T). An input is its jumper only when its edges
           follow the toggles: exactly 6 edges, each within 50 us after one
           of the toggles, none elsewhere while the output was driven, and
           none during the idle watch ("PMOD1_2 -> PMOD0_5"). An input with
           edges that do not follow is reported, not mapped. None: FAIL
           (nothing wired, or an image without outputs).
  C        on the first pair, --pulses rising edges at scheduled beat
           aligned T (1 ms apart): C = the input's stamp - T, its mean,
           min, max and spread (max - min) over the pulses, and C - the
           daemon's latency_ticks (d_out_beats x beat: the rest is the pad,
           the jumper and the input path). Judged: every pulse seen, none
           late.
  width    pulses from the daemon's floor (get_ttl_out min_pin_ticks: the
           minimum between two changes of a pin, 20 ns provisional, rounded
           up to whole beats; never below it -- the daemon refuses those)
           up to --max-width-beats beats, 20 each: the smallest width whose
           every pulse (rise and fall) reaches the input, and every wider
           one too (reported).
  D        the host's round trip: the output rises at T; the host waits for
           the input's event (stamp E), then schedules the output's fall at
           E + D, --reps times per D (drop mode: a late event is counted,
           not executed). Adaptive (default): D doubles from 20 us until a
           D is never late (up to --d-max-us), then halves the gap to the
           last late D down to 10 % (or 10 us): the smallest never-late D,
           the host's reaction time edge -> output. --d-us 20,50,..: that
           ladder instead (the smallest D never late, and every larger one).
           Reported with the device-time delay from E to the host having the
           event (now - E at its arrival) and the control call's wall time.

The outputs are put back to the safe state at the end (OE 0, flushed,
levels 0). --selftest: the same on a fake device (FakeDev: a jumper map,
the output latency, an input path with +-1 tick jitter, a glitch filter, the
daemon's 20 ns rule and its enable check, pins read back with OE 0, inputs
with signals of their own, a host round trip -- known answers) and negative
cases (nothing wired but a periodic signal on an input; a pin driven from
outside; a host slower than every D; Ctrl-C while a pin is driven; an image
without outputs). TTL_LOOP_SELFTEST PASS / FAIL.
"""
import argparse
import json
import math
import os
import statistics
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ttl_pin_safety as safety  # noqa: E402

TIN, TOUT = "/mboards/0/ttl/", "/mboards/0/ttl_out/"


def kv(s):
    return dict(x.split("=", 1) for x in s.split(";") if "=" in x)


class TreeDev:
    """the device through UHD's property tree (mb/ttl, mb/ttl_out)"""

    def __init__(self, usrp):
        self.usrp, self.tree = usrp, usrp.get_tree()
        self.rate = usrp.get_master_clock_rate()
        self.n_in = self.tree.access_int(TIN + "num_inputs").get() if self.tree.exists(TIN + "num_inputs") else 0
        self.n_out = (self.tree.access_int(TOUT + "num_outputs").get()
                      if self.tree.exists(TOUT + "num_outputs") else 0)
        self.in_pins = (self.tree.access_str(TIN + "pins").get().upper()
                        if self.tree.exists(TIN + "pins") else "PMOD1")
        st = self.out_status() if self.n_out else {}
        self.beat = int(st.get("beat_ticks", 4))
        self.latency = int(st.get("latency_ticks", 0))
        self.floor = int(st.get("min_pin_ticks", 0))      # the daemon's minimum between two changes of a pin

    def now(self):
        ts = self.usrp.get_time_now()
        return ts.to_ticks(self.rate) if hasattr(ts, "to_ticks") else int(round(ts.get_real_secs() * self.rate))

    def sleep(self, s):
        time.sleep(s)

    def wall(self):
        return time.monotonic()

    def out_enable(self, m):
        self.tree.access_int(TOUT + "enable").set(m)

    def out_set(self, m, v):
        self.tree.access_str(TOUT + "set").set(f"{m} {v}")

    def out_seq(self, ev):
        n = self.tree.access_str(TOUT + "at")
        n.set(" ".join(f"{t},{m},{v}" for t, m, v in ev))
        return n.get()

    def out_mode(self, mode):
        self.tree.access_str(TOUT + "mode").set(mode)

    def out_flush(self):
        self.tree.access_int(TOUT + "flush").set(1)

    def out_status(self):
        return {k: (v if k in ("mode", "note", "stuck_why") else int(v))
                for k, v in kv(self.tree.access_str(TOUT + "status").get()).items()}

    def in_edges(self, rise, fall):
        self.tree.access_int(TIN + "rise").set(rise)
        self.tree.access_int(TIN + "fall").set(fall)

    def in_counts(self):
        return [int(x) for x in self.tree.access_str(TIN + "counts").get().split(",") if x]

    def in_events(self, timeout=0.0):
        """-> [(ticks, edges, levels)]"""
        self.tree.access_double(TIN + "wait_timeout").set(timeout)
        out = []
        for rec in self.tree.access_str(TIN + "events").get().split(";"):
            if rec:
                f = [int(x) for x in rec.split(",")]
                out.append((f[0], f[2], f[3]))
        return out


class FakeDev:
    """a device with known answers: jumper {output: input}, the output
    latency (d_out x beat), the input path (in_path ticks, jitter -1/0/+1 in
    turn), a glitch filter at the pin (pulses narrower than min_width ticks
    vanish); the daemon's rules -- two changes of one output closer than
    20 ns (floor, ticks) refused, a pin newly enabled whose read-back is low
    or changing refused; pins read back with OE 0 high unless ext_low (held
    low from outside) or ext_toggle (toggled at every read); ext_in {input:
    edges per second, or (edges per second, start s)}: a square wave of its
    own on that input (from start s, device time); the host: an
    event reaches it deliver_us (+ 10 us x (k % 5), k the event) after its
    stamp, a command the FPGA cmd_us after it is sent. oe_log: every OE
    written."""

    def __init__(self, jumper=None, n_in=8, n_out=8, rate=491.52e6, beat=4, d_out=2, in_path=13,
                 min_width=20, deliver_us=60.0, cmd_us=40.0, in_pins="PMOD0", ext_low=0, ext_toggle=0,
                 ext_in=None):
        self.jumper = {2: 5, 6: 1} if jumper is None else jumper
        self.n_in, self.n_out, self.rate, self.beat, self.in_pins = n_in, n_out, rate, beat, in_pins
        self.lat_out, self.in_path, self.min_width = d_out * beat, in_path, min_width
        self.latency = self.lat_out
        self.floor = int(math.ceil(20e-9 * rate - 1e-9)) if n_out else 0
        self.deliver, self.cmd = deliver_us * 1e-6 * rate, cmd_us * 1e-6 * rate
        self.t = 1_000_000
        self.queue, self.levels, self.oe, self.mode = [], 0, 0, "drop"
        self.executed = self.late = self.prev_t = 0
        self.pin_t = [None] * n_out
        self.rise = self.fall = 0
        self.trans = {i: [] for i in range(n_in)}       # input -> [(t, level)], not yet delivered
        self.counts = [0] * n_in
        self.pending = []                                 # delivered-ready events (t, edges, levels)
        self.in_levels, self.k = 0, 0
        self._jit = 0
        self.ext_low, self.ext_toggle, self._ext = ext_low, ext_toggle, 0xFF
        ext = {i: (v if isinstance(v, tuple) else (v, 0.0)) for i, v in (ext_in or {}).items()}
        self.ext_in = {i: rate / eps for i, (eps, _) in ext.items()}      # input -> ticks between edges
        self._ext_next = {i: self.t + st * rate + self.ext_in[i] / 3 for i, (_, st) in ext.items()}
        self.oe_log = []

    # time
    def _edge(self, i, t, lv):
        on = self.rise if lv else self.fall
        self.in_levels = (self.in_levels & ~(1 << i)) | (lv << i)
        if on >> i & 1:
            self.counts[i] += 1
            self.pending.append((t, 1 << i, self.in_levels))

    def _advance(self, to):
        to = -(-to // 1)                     # up: a fraction of a tick still moves time
        to = int(to)
        while self.queue and self.queue[0][0] <= to:
            t, m, v = self.queue.pop(0)
            self._execute(t - t % self.beat, m, v)
        self.t = max(self.t, to)
        for i, tr in self.trans.items():
            while tr and tr[0][0] + self.min_width <= self.t:     # past the glitch window: an edge
                t, lv, _ = tr.pop(0)
                self._edge(i, t, lv)
        for i, per in self.ext_in.items():
            while self._ext_next[i] <= self.t:
                t = int(self._ext_next[i])
                self._edge(i, t, 0 if self.in_levels >> i & 1 else 1)
                self._ext_next[i] += per
        self.pending.sort()

    def _execute(self, tb, m, v):
        new = (self.levels & ~m) | (v & m)
        ch = (new ^ self.levels) & self.oe
        self.levels = new
        self.executed += 1
        for j in range(self.n_out):
            if ch >> j & 1 and j in self.jumper:
                i = self.jumper[j]
                t_pin = tb + self.lat_out
                t = t_pin + self.in_path + (self._jit % 3 - 1)
                self._jit += 1
                tr = self.trans[i]
                if tr and t_pin - tr[-1][2] < self.min_width:
                    tr.pop()                       # a glitch at the pin: both edges vanish
                else:
                    tr.append((t, (new >> j) & 1, t_pin))

    def now(self):
        self._advance(self.t + 0.5e-6 * self.rate)    # a get_time call
        return self.t

    def sleep(self, s):
        self._advance(self.t + s * self.rate)

    def wall(self):
        return self.t / self.rate

    # outputs
    def _cmd(self):
        self._advance(self.t + self.cmd)

    def _pins(self):
        self._ext ^= self.ext_toggle
        ext = (self._ext & ~self.ext_low) & 0xFF
        return ((self.levels & self.oe) | (ext & ~self.oe)) & ((1 << self.n_out) - 1)

    def out_enable(self, m):
        self._cmd()
        new = m & ~self.oe
        if new & (self.ext_low | self.ext_toggle):            # the daemon's check (ttl_out_enable)
            raise RuntimeError(f"ERR not enabled (OE unchanged): 0x{new & (self.ext_low | self.ext_toggle):02x} "
                               "driven from outside")
        self.oe = m
        self.oe_log.append(m)

    def out_set(self, m, v):
        self._cmd()
        self.levels = (self.levels & ~m) | (v & m)

    def out_mode(self, mode):
        self._cmd()
        self.mode = mode

    def out_flush(self):
        self._cmd()
        self.queue, self.prev_t = [], 0
        self.pin_t = [t if t is not None and t <= self.t else None for t in self.pin_t]

    def out_seq(self, ev):
        self._cmd()                                 # arrives now
        if any(t < self.prev_t for t, _, _ in ev) or any(b[0] < a[0] for a, b in zip(ev, ev[1:])):
            raise RuntimeError("ERR T before the previous event's")
        last = list(self.pin_t)                     # the daemon's 20 ns rule, after the order check
        for t, m, _ in ev:
            for j in range(self.n_out):
                if m >> j & 1:
                    if last[j] is not None and 0 <= t - last[j] < self.floor:
                        raise RuntimeError(f"ERR T {t}: PMOD1_{j} changes {t - last[j]} ticks after its "
                                           f"previous change; the minimum is {self.floor} ticks (20 ns)")
                    last[j] = t
        self.pin_t = last
        nb = self.t // self.beat
        for t, m, v in ev:
            if t // self.beat < nb:
                self.late += 1
                if self.mode == "apply_late":
                    self._execute(self.t, m, v)
            else:
                self.queue.append((t, m, v))
            self.prev_t = t
        self._advance(self.t + self.cmd)            # the reply
        return f"n={len(ev)} queued={len(self.queue)} free={512 - len(self.queue)}"

    def out_status(self):
        self._cmd()
        return dict(n=self.n_out, levels=self.levels, oe=self.oe, pins=self._pins(), queued=len(self.queue),
                    executed=self.executed, late=self.late, beat_ticks=self.beat, latency_ticks=self.lat_out,
                    mode=self.mode, min_pin_ticks=self.floor)

    # inputs
    def in_edges(self, rise, fall):
        self._cmd()
        self.rise, self.fall = rise, fall

    def in_counts(self):
        self._cmd()
        return list(self.counts)

    def in_events(self, timeout=0.0):
        """the events whose delivery time has come; waits up to timeout"""
        end = self.t + timeout * self.rate
        while True:
            self._advance(self.t)
            ready = [e for e in self.pending if e[0] + self._delay(e) <= self.t]
            if ready or self.t >= end:
                break
            nxt = [e[0] + self._delay(e) for e in self.pending]
            nxt += [tr[0][0] + self.min_width for tr in self.trans.values() if tr]
            nxt += [q[0] for q in self.queue]
            nxt += list(self._ext_next.values())
            self._advance(min([end] + [x for x in nxt if x > self.t] or [end]))
        for e in ready:
            self.pending.remove(e)
            self.k += 1
        return ready

    def _delay(self, e):
        return self.deliver + (hash(e) % 5) * 10e-6 * self.rate


# --------------------------------------------------------------------------
# the checks (any device with TreeDev's methods)
# --------------------------------------------------------------------------

def align(t, beat):
    return -(-int(t) // beat) * beat


def until(dev, t):
    while True:
        dt = (t - dev.now()) / dev.rate
        if dt <= 0:
            return
        dev.sleep(min(dt + 0.001, 0.2))


def rises(ev, i):
    return [t for t, e, lv in ev if e >> i & 1 and lv >> i & 1]


def falls(ev, i):
    return [t for t, e, lv in ev if e >> i & 1 and not lv >> i & 1]


def drive_one(dev, j):
    """output j alone: its level 0 first, then its OE (the pin rule)"""
    m = 1 << j
    dev.out_set(m, 0)
    dev.out_enable(m)


def edges_of(ev, i):
    return sorted(t for t, e, _ in ev if e >> i & 1)


def find_map(dev, free, busy=(), pulses=3, tol_us=50.0):
    """{output j: [inputs whose edges follow j's toggles]}, {output j:
    {input: why not}} -- each output in free alone, `pulses` pulses of 1 ms
    3 ms apart: an input is a jumper when it has exactly 2 x pulses edges
    while j is driven, each within tol_us after one of the toggles (the pin
    and input path: a few ticks), and none elsewhere; inputs in busy (edges
    while every output was idle) never are."""
    ms = int(dev.rate * 1e-3)
    tol = int(dev.rate * tol_us * 1e-6)
    out, odd = {}, {}
    for j in range(dev.n_out):
        if not free >> j & 1:
            continue
        drive_one(dev, j)
        dev.in_events(0)
        t = align(dev.now() + 20 * ms, dev.beat)
        tog = []
        for k in range(pulses):
            tog += [t + 3 * k * ms, t + 3 * k * ms + ms]
        dev.out_seq([(x, 1 << j, (1 << j) if q % 2 == 0 else 0) for q, x in enumerate(tog)])
        until(dev, tog[-1] + 6 * ms)
        ev = dev.in_events(0.01)
        dev.out_enable(0)
        moved, why = [], {}
        for i in range(dev.n_in):
            e = edges_of(ev, i)
            if not e:
                continue
            follow = len(e) == len(tog) and all(x <= y <= x + tol for x, y in zip(tog, e))
            if i in busy:
                why[i] = f"{len(e)} edge(s), but it toggles on its own (edges with every output idle)"
            elif follow:
                moved.append(i)
            else:
                why[i] = f"{len(e)} edge(s) that do not follow the {len(tog)} toggles"
        if moved:
            out[j] = moved
        if why:
            odd[j] = why
    return out, odd


def measure_c(dev, j, i, n, spacing_us=1000.0, width_beats=8):
    sp = align(dev.rate * spacing_us * 1e-6, dev.beat)
    w = max(width_beats * dev.beat, align(getattr(dev, "floor", 0), dev.beat))
    m = 1 << j
    s0 = dev.out_status()
    dev.in_events(0)
    t0 = align(dev.now() + dev.rate * 0.02, dev.beat)
    ts = [t0 + k * sp for k in range(n)]
    for b in range(0, n, 200):                         # 400 events per batch (queue 512)
        ev = []
        for t in ts[b:b + 200]:
            ev += [(t, m, m), (t + w, m, 0)]
        if b:
            until(dev, ts[b - 1])
        dev.out_seq(ev)
    until(dev, ts[-1] + w + int(dev.rate * 0.005))
    got = sorted(rises(dev.in_events(0.05), i))
    s1 = dev.out_status()
    cs, missing = [], 0
    for t in ts:
        hit = [x for x in got if t <= x < t + sp // 2]
        if hit:
            cs.append(hit[0] - t)
        else:
            missing += 1
    late = s1["late"] - s0["late"]
    r = dict(pulses=n, seen=len(cs), missing=missing, late=late, latency_ticks=dev.latency, width_ticks=w)
    if cs:
        r.update(c_mean=statistics.mean(cs), c_min=min(cs), c_max=max(cs), spread=max(cs) - min(cs),
                 c_minus_latency=statistics.mean(cs) - dev.latency)
    r["ok"] = missing == 0 and late == 0 and bool(cs)
    return r


def min_width(dev, j, i, max_beats=8, m_pulses=20):
    """from the daemon's floor (min_pin_ticks, rounded up to beats; never
    below: it refuses those) up to max_beats (at least 4 widths)"""
    m = 1 << j
    floor = int(getattr(dev, "floor", 0))
    wb0 = max(1, -(-floor // dev.beat))
    table = {}
    for wb in range(wb0, max(max_beats, wb0 + 3) + 1):
        w = wb * dev.beat
        sp = align(max(4 * w, dev.rate * 50e-6), dev.beat)
        dev.in_events(0)
        t0 = align(dev.now() + dev.rate * 0.01, dev.beat)
        ev = []
        for k in range(m_pulses):
            ev += [(t0 + k * sp, m, m), (t0 + k * sp + w, m, 0)]
        dev.out_seq(ev)
        until(dev, t0 + m_pulses * sp + int(dev.rate * 0.005))
        e = dev.in_events(0.05)
        r, f = rises(e, i), falls(e, i)
        table[wb] = (len(r), len(f))
    ok_w = [wb for wb, (r, f) in table.items() if r == m_pulses and f == m_pulses]
    smallest = None
    for wb in sorted(table, reverse=True):
        if wb not in ok_w:
            break
        smallest = wb
    return dict(table={str(k): v for k, v in table.items()}, pulses=m_pulses, smallest_beats=smallest,
                smallest_ticks=None if smallest is None else smallest * dev.beat, floor_ticks=floor,
                first_beats=wb0)


def round_trip_one(dev, j, i, d, reps):
    """reps round trips at D = d us -> dict(late, reps, delay_to_host_us,
    call_wall_us); late None: no trigger edge seen"""
    m = 1 << j
    dt = int(dev.rate * d * 1e-6)
    late = 0
    delays, walls = [], []
    for _ in range(reps):
        dev.out_set(m, 0)
        until(dev, dev.now() + int(dev.rate * 0.002))
        dev.in_events(0)
        s0 = dev.out_status()
        t = align(dev.now() + dev.rate * 0.005, dev.beat)
        dev.out_seq([(t, m, m)])
        e = None
        deadline = dev.wall() + 1.0
        while e is None and dev.wall() < deadline:
            r = [x for x in rises(dev.in_events(0.2), i) if x >= t]
            e = r[0] if r else None
        if e is None:
            late = None
            break
        w0 = dev.wall()
        delays.append(dev.now() - e)
        dev.out_seq([(align(e + dt, dev.beat), m, 0)])
        walls.append(dev.wall() - w0)
        until(dev, e + dt + int(dev.rate * 0.001))
        late += dev.out_status()["late"] - s0["late"]
    return dict(late=late, reps=reps,
                delay_to_host_us=(statistics.median(delays) / dev.rate * 1e6) if delays else None,
                call_wall_us=(statistics.median(walls) * 1e6) if walls else None)


def round_trip(dev, j, i, d_us=None, reps=20, d_start=20.0, d_max=200000.0):
    """d_us: a fixed ladder (the smallest D never late, and every larger
    one); None: adaptive -- D doubles from d_start until never late (up to
    d_max), then the gap to the last late D halves down to 10 % of D (10 us
    at least): the smallest never-late D found."""
    res = {}

    def test(d):
        d = round(d, 1)
        if d not in res:
            res[d] = round_trip_one(dev, j, i, d, reps)
        return res[d]["late"]
    if d_us:
        for d in d_us:
            if test(d) is None:
                break
        never = None
        for d in sorted(res, reverse=True):
            if res[d]["late"] != 0:
                break
            never = d
    else:
        lo, hi, d = None, None, d_start
        while hi is None and d <= d_max:
            lt = test(d)
            if lt is None:
                break
            if lt == 0:
                hi = d
            else:
                lo, d = d, d * 2
        if hi is not None and lo is not None:
            while hi - lo > max(10.0, 0.1 * hi):
                mid = (lo + hi) / 2
                if test(mid) == 0:
                    hi = mid
                else:
                    lo = mid
        never = None if hi is None else round(hi, 1)
    dev.out_set(1 << j, 0)
    return dict(per_d={str(k): v for k, v in sorted(res.items())}, smallest_d_us_never_late=never,
                adaptive=not d_us)


def run(dev, pulses=100, max_width_beats=8, d_us=None, reps=20, out=None, watch_s=safety.WATCH_S, d_max=200000.0):
    out = {} if out is None else out
    if not dev.n_out or not dev.n_in:
        print(f"FAIL: {dev.n_in} TTL inputs, {dev.n_out} TTL outputs (a ZCU216 image with timed TTL outputs has both)")
        out["error"] = "no inputs or outputs"
        return False
    full_o, full_i = (1 << dev.n_out) - 1, (1 << dev.n_in) - 1
    ip = dev.in_pins
    try:
        dev.out_enable(0)                               # high-Z first, then the levels
        dev.out_set(full_o, 0)
        dev.out_mode("drop")
        dev.out_flush()
        dev.in_edges(full_i, full_i)
        dev.in_events(0)
        # the pin rule: every output's read-back with OE 0; the inputs' own edges meanwhile
        free, bad = safety.watch(lambda: dev.out_status()["pins"], dev.n_out, watch_s, dev.sleep)
        idle = dev.in_events(0.01)
        busy = sorted({i for i in range(dev.n_in) for _, e, _ in idle if e >> i & 1})
        out["pins_free"] = free
        out["pins_driven_outside"] = {f"PMOD1_{j}": w for j, w in bad.items()}
        out["inputs_busy"] = [f"{ip}_{i}" for i in busy]
        print(safety.report(free, bad, dev.n_out, watch_s), flush=True)
        if busy:
            print("inputs with edges while every output was idle (driven from outside, e.g. an external TTL "
                  "source; never taken as a jumper): " + ", ".join(f"{ip}_{i}" for i in busy), flush=True)
        mp, odd = find_map(dev, free, busy)
        out["map"] = {f"PMOD1_{j}": [f"{ip}_{i}" for i in v] for j, v in mp.items()}
        out["not_mapped"] = {f"PMOD1_{j}": {f"{ip}_{i}": w for i, w in v.items()} for j, v in odd.items()}
        pairs = [(j, v[0]) for j, v in sorted(mp.items()) if len(v) == 1]
        print("map: " + (", ".join(f"PMOD1_{j} -> " + "+".join(f"{ip}_{i}" for i in v) for j, v in sorted(mp.items()))
                         if mp else "no jumper found (nothing wired from PMOD1 to the inputs?)"), flush=True)
        for j, v in sorted(odd.items()):
            print(f"   not mapped while PMOD1_{j} toggled: " + ", ".join(f"{ip}_{i}: {w}" for i, w in v.items()),
                  flush=True)
        if not pairs:
            out["error"] = "no jumper" if not mp else "no output with exactly one input"
            print(f"TTL_LOOP_CHECK FAIL ({out['error']})")
            return False
        j, i = pairs[0]
        drive_one(dev, j)
        c = measure_c(dev, j, i, pulses)
        out["c"] = c
        if c.get("seen"):
            print(f"C (PMOD1_{j} -> {ip}_{i}, {c['seen']} of {c['pulses']} pulses of {c['width_ticks']} ticks): "
                  f"stamp - T mean {c['c_mean']:.2f} ticks, min {c['c_min']}, max {c['c_max']}, spread "
                  f"{c['spread']} ({c['spread'] / dev.rate * 1e9:.1f} ns); latency_ticks {c['latency_ticks']}, "
                  f"the rest {c['c_minus_latency']:.2f} ticks; late {c['late']} -> {'OK' if c['ok'] else 'FAIL'}",
                  flush=True)
        else:
            print(f"C: no pulse seen of {c['pulses']} -> FAIL", flush=True)
        w = min_width(dev, j, i, max_width_beats)
        out["width"] = w
        print(f"width (from the daemon's floor, min_pin_ticks {w['floor_ticks']}: {w['first_beats']} beat(s)): "
              + ", ".join(f"{k} beat(s) {r}/{f}" for k, (r, f) in w["table"].items())
              + f" (rises/falls of {w['pulses']}); smallest surviving: "
              + (f"{w['smallest_beats']} beat(s) = {w['smallest_ticks']} ticks" if w["smallest_beats"] else "none"),
              flush=True)
        rt = round_trip(dev, j, i, d_us, reps, d_max=d_max)
        out["round_trip"] = rt
        for d, r in rt["per_d"].items():
            print(f"D {d} us: late {r['late']} of {r['reps']}; event -> host {r['delay_to_host_us']:.1f} us "
                  f"(device time), the call {r['call_wall_us']:.1f} us (host wall)"
                  if r["delay_to_host_us"] is not None else f"D {d} us: no trigger edge seen", flush=True)
        print("smallest D never late: " + (f"{rt['smallest_d_us_never_late']} us" if rt["smallest_d_us_never_late"]
                                           is not None else "none up to " + (",".join(map(str, d_us)) if d_us else
                                                                             f"{d_max:g} us"))
              + (" (adaptive)" if rt["adaptive"] else ""), flush=True)
        ok = c["ok"]
        print(f"TTL_LOOP_CHECK {'PASS' if ok else 'FAIL'}")
        return ok
    finally:
        for f in (lambda: dev.out_enable(0), dev.out_flush, lambda: dev.out_set(full_o, 0),
                  lambda: dev.in_edges(0, 0)):          # OE 0 first, whatever happened
            try:
                f()
            except Exception as e:                  # noqa: BLE001 -- the report matters more
                print(f"restore: {e!r}")


def selftest():
    import contextlib
    import io
    ok = True
    out = {}
    # two jumpers, an 18 edges/s signal on PMOD0_3 and a fast one on PMOD0_7 (signals of their own)
    dev = FakeDev(ext_in={3: 18.0, 7: 2000.0})
    r = run(dev, pulses=60, reps=10, out=out)
    c, w, rt = out["c"], out["width"], out["round_trip"]
    want = dict(map={"PMOD1_2": ["PMOD0_5"], "PMOD1_6": ["PMOD0_1"]}, c_mean=21, spread=2, width=5, floor=10)
    got = dict(map=out["map"], c_mean=round(c["c_mean"]), spread=c["spread"], width=w["smallest_beats"],
               floor=w["floor_ticks"])
    d = rt["smallest_d_us_never_late"]
    per = {float(k): v["late"] for k, v in rt["per_d"].items()}
    below = [k for k in per if k < d]
    print(f"selftest: got {got}, D {d} us (tested {sorted(per)})")
    one_pin = all(bin(x).count("1") <= 1 for x in dev.oe_log) and dev.oe == 0
    ok &= (r is True and got == want and d is not None and 100 < d < 300 and per[d] == 0 and below
           and per[max(below)] > 0 and one_pin and "PMOD0_7" in out["inputs_busy"])
    # the daemon's floor: a pulse narrower than 20 ns is refused, so the sweep starts at it
    t = dev.now() + 10_000_000
    try:
        dev.out_seq([(t, 1, 1), (t + 4, 1, 0)])
        floor_ok = False
    except RuntimeError as e:
        floor_ok = "minimum" in str(e)
    print(f"the 20 ns rule: a one-beat pulse {'refused' if floor_ok else 'ACCEPTED'}; the width sweep started at "
          f"{w['first_beats']} beat(s) ({w['floor_ticks']}-tick floor); OE written {sorted(set(dev.oe_log))}")
    ok &= floor_ok and w["first_beats"] == 3

    def interrupted():
        d = FakeDev()
        orig = d.out_seq

        def seq(ev):
            if d.oe and len(ev) == 1:                    # in the round trip: a pin is driven
                raise KeyboardInterrupt
            return orig(ev)
        d.out_seq = seq
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                run(d, pulses=20, reps=3)
        except KeyboardInterrupt:
            return d.oe == 0 and d.oe_log[-1] == 0
        return False
    for name, dev, check in (
            ("nothing wired, a 2000 edges/s signal on PMOD0_3", FakeDev(jumper={}, ext_in={3: 2000.0}),
             lambda r, o: r is False and o.get("error") == "no jumper"),
            ("nothing wired, signals that start after the idle watch: 18 edges/s on PMOD0_3, 2000 on PMOD0_4",
             FakeDev(jumper={}, ext_in={3: (18.0, 3.05), 4: (2000.0, 3.05)}),
             lambda r, o: r is False and o.get("error") == "no jumper" and not o["inputs_busy"]
             and any("PMOD0_4" in v for v in o["not_mapped"].values())),
            ("PMOD1_2 -> PMOD0_5 wired, a 2000 edges/s signal on PMOD0_4 from after the idle watch",
             FakeDev(jumper={2: 5}, ext_in={4: (2000.0, 3.05)}),
             lambda r, o: r is True and o["map"] == {"PMOD1_2": ["PMOD0_5"]}),
            ("PMOD1_2 held low and PMOD1_4 toggled from outside", FakeDev(ext_low=0x04, ext_toggle=0x10),
             lambda r, o: r is True and o["map"] == {"PMOD1_6": ["PMOD0_1"]}
             and set(o["pins_driven_outside"]) == {"PMOD1_2", "PMOD1_4"}),
            ("a host slower than every D", FakeDev(deliver_us=3000.0),
             lambda r, o: r is True and o["round_trip"]["smallest_d_us_never_late"] is not None
             and o["round_trip"]["smallest_d_us_never_late"] > 3000),
            ("a host slower than --d-max-us", FakeDev(deliver_us=3000.0),
             lambda r, o: r is True and o["round_trip"]["smallest_d_us_never_late"] is None),
            ("an image without outputs", FakeDev(n_out=0), lambda r, o: r is False)):
        o = {}
        with contextlib.redirect_stdout(io.StringIO()):
            res = run(dev, pulses=20, reps=3, out=o, d_max=1000.0 if "d-max" in name else 200000.0)
        good = check(res, o) and (not dev.n_out or (dev.oe == 0 and not any(
            x & (dev.ext_low | dev.ext_toggle) for x in dev.oe_log)))
        print(f"negative case ({name}): {'as expected' if good else 'NOT CAUGHT'}"
              + (f" -- D {o['round_trip']['smallest_d_us_never_late']} us" if o.get("round_trip") else ""))
        ok &= good
    good = interrupted()
    print(f"negative case (Ctrl-C while a pin is driven): {'OE 0 afterwards' if good else 'NOT CAUGHT'}")
    ok &= good
    print(f"TTL_LOOP_SELFTEST {'PASS' if ok else 'FAIL'}")
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--addr")
    ap.add_argument("--args", default="", help="more device args (k=v,...)")
    ap.add_argument("--rate", type=float, help="set this rate first (RX and TX)")
    ap.add_argument("--pulses", type=int, default=100)
    ap.add_argument("--max-width-beats", type=int, default=8)
    ap.add_argument("--d-us", default="adaptive", help="adaptive (default) or a ladder 20,50,100,...")
    ap.add_argument("--d-max-us", type=float, default=200000.0, help="adaptive: give up above this D")
    ap.add_argument("--reps", type=int, default=20)
    ap.add_argument("--json")
    ap.add_argument("--selftest", action="store_true")
    a = ap.parse_args()
    if a.selftest:
        return selftest()
    if not a.addr:
        ap.error("--addr (or --selftest)")
    safety.sigterm_as_interrupt()
    d_us = None if a.d_us == "adaptive" else [float(x) for x in a.d_us.split(",") if x]
    import uhd
    usrp = uhd.usrp.MultiUSRP(f"type=rfsoc,addr={a.addr}" + (f",{a.args}" if a.args else ""))
    if a.rate:
        usrp.set_rx_rate(a.rate, 0)
        usrp.set_tx_rate(a.rate, 0)
    out = {}
    ok = run(TreeDev(usrp), a.pulses, a.max_width_beats, d_us, a.reps, out, d_max=a.d_max_us)
    if a.json:
        with open(a.json, "w") as f:
            json.dump(out, f, indent=1)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
