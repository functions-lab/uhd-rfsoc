#!/usr/bin/env python3
"""check_loop.py -- the TX -> RX delay of every burst of tb_rate_loop.

    check_loop.py <loop.txt>

Per burst (B line): the RX impulse response (R lines, channel 0 I by tick),
its peak located to a fraction of a sample (parabola through the peak and
its neighbours), delay = peak tick - burst TSF, in samples. Also, per burst,
where the impulse left the TX chain (T: the adc_time then, in beats after
the TSF, and the sample in that DAC beat) and arrived at rx_rate (X).
PASS when every burst of every release has the same delay (to 0.01 sample):
a timed burst then reaches the converters at a fixed time after its TSF;
and (G lines, each burst after a release's first) tx_rate took one beat
every 2^depth cycles at one fixed cycle after the timekeeper's tick, and the
player counted no late start (every burst is timed well ahead).
"""
import sys
from collections import defaultdict


def main(path):
    hdr = {}
    bursts, rx, tx, ax, ph, gl = [], {}, [], [], [], []
    for ln in open(path):
        t = ln.split()
        if not t:
            continue
        if t[0] == "#":
            for k, v in zip(t[1::2], t[2::2]):
                hdr[k] = int(v)
        elif t[0] == "B":
            bursts.append((int(t[1]), int(t[2]), int(t[3])))
            tx.append(None); ax.append(None)
        elif t[0] == "R":
            rx[int(t[1])] = int(t[2])
        elif t[0] == "T" and bursts:
            tx[-1] = (int(t[1]), int(t[2]), int(t[3]))
        elif t[0] == "X" and bursts:
            ax[-1] = (int(t[1]), int(t[2]))
        elif t[0] == "G":
            gl.append([int(v) for v in t[1:]])
        elif t[0] == "K":
            ph.append((int(t[1]), int(t[2]), int(t[3])))
    n = hdr["nch"]
    slots = n * hdr["spc"]
    for r, tp, kp in ph:
        print(f"release {r}: tick phase {tp}, take phase {kp} (mod 2^depth)")
    delays = defaultdict(list)
    ok = True
    for (r, b, w), tq, xq in zip(bursts, tx, ax):
        win = {k: v for k, v in rx.items() if w - 50 * slots <= k <= w + 150 * slots}
        if not win:
            print(f"rel {r} burst {b}: no RX response"); ok = False
            continue
        k = max(win, key=lambda q: abs(win[q]))
        y0, y1, y2 = (abs(rx.get(k - n, 0)), abs(rx[k]), abs(rx.get(k + n, 0)))
        den = y0 - 2 * y1 + y2
        frac = 0.5 * (y0 - y2) / den if den else 0.0
        d = (k - w) / n + frac
        delays[r].append(d)
        extra = ""
        if tq:
            extra += f"  TX out at adc_time {(tq[1] - w) / slots:+.0f} beats, sample {tq[2]}"
        if xq:
            extra += f"  ADC in at adc_time {(xq[1] - w) / slots:+.0f} beats"
        if tq and xq:
            extra += f"  (loop {xq[0] - tq[0]} cycles)"
        print(f"rel {r} burst {b}: tsf {w} delay {d:.3f} samples (peak {rx[k]}){extra}")
    gsc = 1 << hdr["depth"]
    tk = set()
    for g in gl:
        r, b, gmin, gmax, dmin, dmax = g[:6]
        late = g[10] if len(g) > 10 else 0
        if late:
            print(f"rel {r} burst {b}: {late} late start(s) counted"); ok = False
        if b == 0:
            continue                    # its window holds the release
        tk.add((dmin, dmax))
        if (gmin, gmax) != (gsc, gsc) or dmin != dmax:
            print(f"rel {r} burst {b}: take gaps {gmin}..{gmax} (want {gsc}), take - tick {dmin}..{dmax}")
            ok = False
    if len(tk) > 1:
        print(f"take - tick differs between bursts / releases: {sorted(tk)}"); ok = False
    allv = [d for v in delays.values() for d in v]
    for r, v in sorted(delays.items()):
        print(f"release {r}: delays {min(v):.3f} .. {max(v):.3f}")
    if not allv or max(allv) - min(allv) > 0.01:
        ok = False
    print(("PASS" if ok else "FAIL") + f": {len(allv)} bursts, delay {min(allv):.3f} .. {max(allv):.3f} samples"
          if allv else "FAIL: no bursts")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
