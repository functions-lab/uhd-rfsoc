"""ttl_pin_safety.py -- the rule every host tool follows before it drives a
timed TTL output pin (ZCU216: output j = PMOD1_j), used by
ttl_out_check.py and ttl_loop_check.py.

  1. OE 0 on every output first (high-Z), then the levels 0.
  2. Watch every pin's read-back with OE 0 for WATCH_S (>= 3 s): an undriven
     ZCU216 PMOD1 pin reads steady HIGH. A pin that reads low, or changes,
     is driven from outside: it is reported and NEVER enabled.
  3. A pin is driven only after its level is set (level before OE), and
     one pin at a time (enable_one / disable).
  4. OE 0 on exit, also on an exception, Ctrl-C or SIGTERM (restore() in a
     finally; sigterm_as_interrupt()).

The daemon also refuses `ttl_out_enable` for a newly driven pin whose
read-back is low or changes over a short window (its own check, ~50 ms;
`force` overrides it -- these tools never give it).
"""
import signal
import time

WATCH_S = 3.0           # the read-back watch with OE 0 (the rule: at least 3 s)
PERIOD_S = 0.01         # one read every 10 ms


def watch(read_pins, n, secs=WATCH_S, sleep=time.sleep, period=PERIOD_S):
    """read_pins() -> the pins read back (bit j = PMOD1_j), all with OE 0.
    Reads for secs (a count of reads, so a virtual sleep works) -> (free
    mask: steady high; {pin: 'reads low' | 'changed k times'} for the
    others)."""
    k = max(2, int(round(secs / period)) + 1)
    seen = []
    for i in range(k):
        seen.append(int(read_pins()))
        if i < k - 1:
            sleep(period)
    free, bad = 0, {}
    for j in range(n):
        bits = [(v >> j) & 1 for v in seen]
        ch = sum(1 for a, b in zip(bits, bits[1:]) if a != b)
        if ch:
            bad[j] = f"changed {ch} time(s)"
        elif not bits[0]:
            bad[j] = "reads low"
        else:
            free |= 1 << j
    return free, bad


def report(free, bad, n, secs=WATCH_S):
    """One line: which pins are safe to drive, which are not and why."""
    line = (f"PMOD1 read-back with OE 0 over {secs:g} s: safe to drive "
            + (",".join(f"PMOD1_{j}" for j in range(n) if free >> j & 1) or "none"))
    if bad:
        line += "; NOT driven (something outside drives them): " + ", ".join(
            f"PMOD1_{j} {why}" for j, why in sorted(bad.items()))
    return line


def sigterm_as_interrupt():
    """SIGTERM ends the tool like Ctrl-C (KeyboardInterrupt), so its finally
    puts OE back to 0. Returns the previous handler."""
    def _h(signum, frame):
        raise KeyboardInterrupt(f"signal {signum}")
    try:
        return signal.signal(signal.SIGTERM, _h)
    except ValueError:              # not the main thread: leave it
        return None
