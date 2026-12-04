#!/usr/bin/env python3
"""ttl_out_check.py -- the timed TTL outputs through the
daemon's control port, no UHD and nothing wired.

    python3 host/tools/ttl_out_check.py --addr <board> status
    python3 host/tools/ttl_out_check.py --addr <board> [--hold S] enable 0xff
    python3 host/tools/ttl_out_check.py --addr <board> [--hold S] set <mask> <value>
    python3 host/tools/ttl_out_check.py --addr <board> [--hold S] at <ticks|+secs> <mask> <value>
    python3 host/tools/ttl_out_check.py --addr <board> [--hold S] pulse <ticks|+secs> <mask> <width ticks>
    python3 host/tools/ttl_out_check.py --addr <board> check [--json out.json]
    python3 host/tools/ttl_out_check.py --selftest

ZCU216: output i = PMOD1_i (PMOD1 = eight timed TTL outputs; the eight
TTL inputs are PMOD0). An image without outputs answers get_ttl_out n=0 with the reason:
printed, exit status 2.

  status   get_ttl_out (no claim): levels, OE, pins read back, the queue,
           the counters, the latency T -> pin (d_out_beats x beat_ticks).
  enable / set / at / pulse
           one command after a claim (T "+0.5" = 0.5 s from now, beat
           aligned); --hold S keeps the connection (and the claim) S seconds
           to look at the pins. OE is 0 again on every exit (the tool's
           finally, Ctrl-C and SIGTERM included; the daemon's safe state at
           the claim's end too, unless --keep-ttl-out). enable: the pin rule
           first (below); a pin driven from outside is not enabled.
  check    judged, nothing wired. The pin rule (ttl_pin_safety.py): OE 0,
           levels 0, every pin's read-back watched with OE 0 for 3 s (an
           undriven ZCU216 PMOD1 pin reads steady high; one that reads low
           or changes is driven from outside: reported, never enabled), then
           each safe pin driven ALONE, its level set before its OE: 1 and 0
           read back from the pad, OE 0 again. The rest with OE 0 (levels
           register, pins high-Z): levels set and read back; a batch of
           events at now + 50 ms, all executed on time, the levels and LAST
           after it; the narrowest pulse the daemon takes (get_ttl_out
           min_pin_ticks: 20 ns, provisional, rounded up to a beat) executes
           and one a tick narrower is refused; a late event dropped (drop
           mode, LATE, the sticky flag) and one applied (apply_late); a
           flush of a far event (FLUSHED, never executed); a batch out of
           order refused whole; OE 0 and the claim released at the end. One
           line per step, then TTL_OUT_CHECK PASS / FAIL.
  --selftest
           check against an in-process daemon (rfsoc/server's ControlCore
           behind its TCP ControlServer on 127.0.0.1, the register model of
           udp_streamer page 1 from its tests, a virtual device clock, the
           daemon's 20 ns rule at 1.25 GHz: 25 ticks), with negative cases:
           a broken head (events executed late: FAIL expected), pins driven
           from outside (one low, one toggling: reported, never enabled; the
           daemon refuses them too), Ctrl-C while a pin is driven (OE 0
           after), an image without outputs. TTL_OUT_SELFTEST PASS / FAIL.
"""
import argparse
import json
import os
import socket
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ttl_pin_safety as safety  # noqa: E402

PORT = 49710


class DaemonError(RuntimeError):
    pass


class Daemon:
    """the daemon's control port: one line out, one line back"""

    def __init__(self, addr, port=PORT, timeout=5.0):
        self.sock = socket.create_connection((addr, port), timeout=timeout)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.f = self.sock.makefile("rb")

    def call(self, line):
        """-> the reply after "OK" ("" for a bare OK); ERR: DaemonError"""
        self.sock.sendall(line.encode() + b"\n")
        r = self.f.readline().decode(errors="replace").rstrip("\r\n")
        if r == "OK":
            return ""
        if r.startswith("OK "):
            return r[3:]
        raise DaemonError(f"{line.split(' ')[0]}: {r or 'connection closed'}")

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def kv(body):
    """get_ttl_out (';'-separated, note= holds spaces) or the queue replies
    (space-separated) -> dict"""
    sep = ";" if ";" in body else " "
    return dict(x.split("=", 1) for x in body.split(sep) if "=" in x)


def status(d):
    s = kv(d.call("get_ttl_out"))
    return {k: (v if k in ("mode", "note", "stuck_why") else int(v)) for k, v in s.items()}


def status_lines(s):
    if not s.get("n"):
        return [f"no TTL outputs: {s.get('note', '?')}"]
    n = s["n"]
    return [f"{n} TTL outputs on PMOD1_0..{n - 1}: levels 0x{s['levels']:02x}, OE 0x{s['oe']:02x}, "
            f"pins 0x{s['pins']:02x}; mode {s['mode']}",
            f"queue {s['queued']} of {s['depth']} ({s['free']} free); executed {s['executed']}, late {s['late']}"
            f" (flag {s['late_flag']}), refused seq {s['seq_err']} / full {s['full']}"
            + (f" / busy {s['refused_busy']}" if "refused_busy" in s else "") + f", flushed {s['flushed']},"
            f" pushed {s['pushed']}, last T {s['last']}"
            + (f" (late: {s['late_applied']} applied, {s['late_dropped']} dropped; pushed = executed + dropped"
               f" + flushed + queued)" if "late_applied" in s else ""),
            f"T -> pin: {s['d_out_beats']} beats x {s['beat_ticks']} ticks = {s['latency_ticks']} ticks "
            f"(+ the output flop and level shifter)"] + (
        [f"BUSY STUCK (every push refused until the purge ends; a reload recovers): {s.get('stuck_why', '?')}"]
        if s.get("stuck") else [])


def parse_t(d, s, beat):
    """"<ticks>" or "+<secs>" (from now, beat aligned up)"""
    if s.startswith("+"):
        rate = float(kv(d.call("info"))["tick_rate"])
        t = int(d.call("get_time")) + int(float(s[1:]) * rate)
        return -(-t // beat) * beat
    return int(s, 0)


# --------------------------------------------------------------------------
# check: judged, nothing wired
# --------------------------------------------------------------------------

def run_check(d, sleep=time.sleep, out=None, watch_s=safety.WATCH_S):
    """-> True when every step passed; out: a dict filled with the steps.
    The pins are touched only by the rule of ttl_pin_safety: OE 0 first, the
    read-back watched with OE 0 for watch_s (a pin low or changing is driven
    from outside: reported, never enabled), each safe pin then driven alone
    with its level set before its OE, OE 0 again on any exit."""
    out = {} if out is None else out
    steps = out.setdefault("steps", [])
    s0 = status(d)
    if not s0.get("n"):
        print(f"TTL outputs: none ({s0.get('note', '?')}): NOT RUN", flush=True)
        out["not_run"] = s0.get("note")
        return None
    n, beat = s0["n"], s0["beat_ticks"]
    floor = int(s0.get("min_pin_ticks", 0))          # the daemon's minimum between two changes of a pin
    full = (1 << n) - 1
    info = kv(d.call("info"))
    rate = float(info["tick_rate"])
    ok = True

    def step(name, good, line, **rec):
        nonlocal ok
        print(f"{'ok  ' if good else 'FAIL'} {name}: {line}", flush=True)
        steps.append(dict(name=name, ok=bool(good), line=line, **rec))
        ok = ok and bool(good)

    def now():
        return int(d.call("get_time"))

    def wait_until(t, margin=0.01):
        while True:
            dt = (t - now()) / rate + margin
            if dt <= 0:
                return
            sleep(min(dt, 0.2))

    def up(t):
        return -(-int(t) // beat) * beat

    d.call("claim")
    try:
        d.call("ttl_out_enable 0")                      # high-Z first, then the levels
        d.call(f"set_ttl_out {full} 0")
        d.call("set_ttl_out_mode drop")
        d.call("ttl_out_flush")
        # the pins with OE 0: which are safe to drive
        free, bad = safety.watch(lambda: status(d)["pins"], n, watch_s, sleep)
        line = safety.report(free, bad, n, watch_s)
        print(f"     {line}", flush=True)
        out["pins_free"], out["pins_driven_outside"] = free, {f"PMOD1_{j}": w for j, w in bad.items()}
        # each safe pin alone: level 0, OE on, 1 and 0 read back from the pad, OE off
        got = {}
        for j in range(n):
            if not free >> j & 1:
                continue
            m = 1 << j
            d.call(f"set_ttl_out {m} 0")
            d.call(f"ttl_out_enable {m}")
            r = []
            for v in (m, 0):
                d.call(f"set_ttl_out {m} {v}")
                r.append(status(d)["pins"] & m == v)
            d.call("ttl_out_enable 0")
            got[j] = all(r)
        if free:
            step("drive", all(got.values()) and status(d)["oe"] == 0,
                 f"{len(got)} pin(s), one at a time: " + ", ".join(
                     f"PMOD1_{j} {'1/0 read back' if g else 'NOT read back'}" for j, g in got.items()),
                 pins=got)
        else:
            print("     drive: no pin safe to drive: NOT RUN (the pads were not read back)", flush=True)
            out["drive_not_run"] = True
        # the rest with OE 0 (the levels register; the pins stay high-Z)
        pat = 0x5A & full
        lv = int(d.call(f"set_ttl_out {full} {pat}"))
        s = status(d)
        step("set", lv == pat and s["levels"] == pat and s["oe"] == 0,
             f"levels 0x{lv:02x}, read back 0x{s['levels']:02x} (want 0x{pat:02x}), OE 0x{s['oe']:02x}")
        # a batch of events at now + 50 ms, 1 ms apart
        s0 = status(d)
        k = 64
        sp = up(rate * 1e-3)
        t0 = up(now() + int(rate * 0.05))
        ev = [(t0 + i * sp, full, (i * 37) & full) for i in range(k)]
        r = kv(d.call("ttl_out_seq " + " ".join(f"{t},{m},{v}" for t, m, v in ev)))
        step("queue", int(r["n"]) == k and int(r["queued"]) >= k, f"n={r['n']} queued={r['queued']} free={r['free']}")
        wait_until(ev[-1][0])
        s = status(d)
        dx, dl = s["executed"] - s0["executed"], s["late"] - s0["late"]
        step("execute", dx == k and dl == 0 and s["queued"] == 0 and s["last"] == ev[-1][0]
             and s["levels"] == ev[-1][2],
             f"executed +{dx} late +{dl} (want +{k} +0), queued {s['queued']}, last {s['last']} "
             f"(want {ev[-1][0]}), levels 0x{s['levels']:02x} (want 0x{ev[-1][2]:02x})",
             t0=t0, spacing=sp, events=k)
        # the narrowest pulse the daemon takes (its floor, min_pin_ticks; at
        # least one beat) is queued and executes; one tick narrower is refused
        d.call(f"set_ttl_out {full} 0")
        w = up(max(floor, beat))
        s0 = status(d)
        t = up(now() + int(rate * 0.02))
        r = kv(d.call(f"ttl_out_pulse {t} 1 {w}"))
        wait_until(t + w)
        s = status(d)
        step("pulse", int(r["n"]) == 2 and s["executed"] - s0["executed"] == 2 and s["levels"] == 0
             and s["last"] == t + w,
             f"width {w} ticks (floor min_pin_ticks {floor}): n={r['n']}, executed "
             f"+{s['executed'] - s0['executed']}, levels 0x{s['levels']:02x}, last {s['last']}", width=w, floor=floor)
        if floor > beat:
            s0 = status(d)
            t = up(now() + int(rate * 0.02))
            try:
                d.call(f"ttl_out_pulse {t} 1 {floor - 1}")
                refused = None
            except DaemonError as e:
                refused = str(e)
            s = status(d)
            step("minimum", refused is not None and "PMOD1_0" in refused and s["pushed"] == s0["pushed"],
                 f"a {floor - 1}-tick pulse: {refused or 'ACCEPTED'}; pushed +{s['pushed'] - s0['pushed']}")
        else:
            print(f"     minimum: the daemon enforces none here (min_pin_ticks {floor}): NOT RUN", flush=True)
        # late: dropped, then applied
        d.call("ttl_out_flush")
        s0 = status(d)
        t = (now() - int(rate * 0.01)) // beat * beat
        d.call(f"ttl_out_at {t} 1 1")
        sleep(0.01)
        s = status(d)
        step("late, drop", s["late"] - s0["late"] == 1 and s["executed"] == s0["executed"] and s["late_flag"] == 1
             and s["levels"] & 1 == 0,
             f"late +{s['late'] - s0['late']}, executed +{s['executed'] - s0['executed']}, flag {s['late_flag']}, "
             f"levels 0x{s['levels']:02x} (want +1 +0 1, bit 0 low)")
        d.call("set_ttl_out_mode apply_late")
        d.call("ttl_out_flush")
        s0 = status(d)
        t = (now() - int(rate * 0.01)) // beat * beat
        d.call(f"ttl_out_at {t} 1 1")
        sleep(0.01)
        s = status(d)
        # an applied late event counts in EXECUTED and LATE (seen on
        # hardware): the identity is pushed = executed + late_dropped +
        # flushed + queued, late_applied moving with it
        da = s.get("late_applied", 0) - s0.get("late_applied", 0)
        ident = (s["pushed"] == s["executed"] + s["late_dropped"] + s["flushed"] + s["queued"]
                 if "late_dropped" in s else True)
        step("late, apply_late", s["late"] - s0["late"] == 1 and s["executed"] - s0["executed"] == 1
             and s["levels"] & 1 == 1 and s["mode"] == "apply_late"
             and ("late_applied" not in s or da == 1) and ident,
             f"late +{s['late'] - s0['late']}, executed +{s['executed'] - s0['executed']}, late_applied "
             f"+{da}, levels 0x{s['levels']:02x}, mode {s['mode']}; pushed {s['pushed']} = executed + "
             f"late_dropped + flushed + queued: {ident} (want +1 +1 +1, bit 0 high, True)")
        d.call("set_ttl_out_mode drop")
        # a flush of a far event
        s0 = status(d)
        d.call(f"ttl_out_at {now() + int(rate * 10)} 1 0")
        d.call("ttl_out_flush")
        s = status(d)
        step("flush", s["queued"] == 0 and s["flushed"] - s0["flushed"] == 1 and s["executed"] == s0["executed"],
             f"queued {s['queued']}, flushed +{s['flushed'] - s0['flushed']}, executed "
             f"+{s['executed'] - s0['executed']} (want 0, +1, +0)")
        # out of order: refused whole, nothing written
        s0 = status(d)
        t = now() + int(rate * 1)
        try:
            d.call(f"ttl_out_seq {t},1,1 {t - 8 * beat},1,0")
            refused = None
        except DaemonError as e:
            refused = str(e)
        s = status(d)
        step("order", refused is not None and s["pushed"] == s0["pushed"] and s["queued"] == 0,
             f"{refused or 'accepted'}; pushed +{s['pushed'] - s0['pushed']}")
        d.call("ttl_out_flush")
        out["final"] = status(d)
    finally:
        try:                                            # OE 0 whatever happened (Ctrl-C too)
            d.call("ttl_out_enable 0")
        except (DaemonError, OSError):
            pass
        try:
            d.call("unclaim")
        except (DaemonError, OSError):
            pass
    s = status(d)
    step("release", s["oe"] == 0 and (s.get("keep") or (s["levels"] == 0 and s["queued"] == 0)),
         f"after the claim: OE 0x{s['oe']:02x} levels 0x{s['levels']:02x} queued {s['queued']}")
    print(f"TTL_OUT_CHECK {'PASS' if ok else 'FAIL'}", flush=True)
    return ok


# --------------------------------------------------------------------------
# selftest: an in-process daemon over TCP
# --------------------------------------------------------------------------

def _server_dir():
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "rfsoc", "server")


def fake_daemon(out=8, pins=8, board="zcu216"):
    """-> (port, stop, backend, opts): rfsoc/server's ControlCore with its
    tests' register model of udp_streamer (page 1: timed outputs) behind the
    daemon's own TCP ControlServer on 127.0.0.1. The device time is virtual
    (no wall-clock dependency): every get_time moves it 2 us, opts["sleep"]
    (run_check's sleep) by the time slept; the model's head runs
    continuously -- an event queued before its T executes at T, one whose T
    had passed when it was queued is late. opts["coarse"] = True: the head
    looks at the queue only when time moves (a broken head: events whose
    beat began in between are late)."""
    srv = os.path.abspath(_server_dir())
    for p in (srv, os.path.join(srv, "tests")):
        if p not in sys.path:
            sys.path.insert(0, p)
    import logging
    logging.getLogger("uhd_rfsoc").setLevel(logging.ERROR)
    from test_ttl import ttl_core                    # noqa: E402
    from uhd_rfsoc_daemon import ControlServer       # noqa: E402
    rate = 1.25e9                                    # the fake's info tick_rate
    # the daemon's minimum between two changes of a pin applies (20 ns = 25
    # ticks at this rate), as on a board
    be, core, _ = ttl_core(out=out, pins=pins, board=board, out_tick_rate=rate if out else None)
    r, vt = be.regs, [1_000_000]
    opts = dict(coarse=False)

    def advance(ticks):
        with core.lock:
            prev, new = vt[0], vt[0] + int(ticks)
            r.out_step(prev)                         # queued since the last move with T before it: late
            while r.out_fifo and r.out_fifo[0][0] <= new and not opts["coarse"]:
                k = len(r.out_fifo)
                r.out_step(r.out_fifo[0][0])
                if len(r.out_fifo) == k:
                    break
            r.time = vt[0] = new
            r.out_step(new)

    def get_time():
        advance(rate * 2e-6)
        return vt[0]
    be.get_time = get_time
    opts["sleep"] = lambda secs: advance(rate * secs)
    server = ControlServer(core, "127.0.0.1", 0)
    server.start()
    return server.sock.getsockname()[1], server.stop, be, opts


def _oe_writes(regs):
    """every value written to TTL_OUT_OE in the model"""
    return [v for o, v in regs.log if o == 0x104]


def selftest():
    import contextlib
    import io
    ok = True
    port, stop, be, opts = fake_daemon()
    try:
        d = Daemon("127.0.0.1", port)
        print("\n".join(status_lines(status(d))))
        out = {}
        r = run_check(d, sleep=opts["sleep"], out=out)
        names = [x["name"] for x in out["steps"]]
        pulse = next(x for x in out["steps"] if x["name"] == "pulse")
        ok &= (r is True and all(x["ok"] for x in out["steps"]) and len(names) == 11
               and "minimum" in names and pulse["floor"] == 25 and pulse["width"] == 28)
        # every OE write drove at most one pin (or none)
        ok &= all(bin(v).count("1") <= 1 for v in _oe_writes(be.regs))
        print(f"the daemon's floor (20 ns at 1.25 GHz): {pulse['floor']} ticks; the pulse {pulse['width']} ticks; "
              f"OE writes {sorted(set(_oe_writes(be.regs)))} (one pin at a time)")
        # a negative case: a head that looks at the queue only when time moves ->
        # the batch executes late; the check must say FAIL on that step
        opts["coarse"] = True
        buf, neg_out = io.StringIO(), {}
        with contextlib.redirect_stdout(buf):
            neg = run_check(d, sleep=opts["sleep"], out=neg_out)
        bad = [x["name"] for x in neg_out["steps"] if not x["ok"]]
        ok &= neg is False and "execute" in bad
        print(f"negative case (events executed late): {'FAIL as expected, ' + ', '.join(bad) if neg is False else 'NOT CAUGHT'}")
        d.close()
    finally:
        stop()
    # pins driven from outside: PMOD1_3 held low, PMOD1_5 toggling -> reported,
    # never enabled (neither by the tool nor, asked directly, by the daemon)
    port, stop, be, opts = fake_daemon()
    try:
        regs = be.regs
        regs.out_ext, regs.out_ext_toggle = 0xFF & ~0x08, 0x20
        d = Daemon("127.0.0.1", port)
        o = {}
        with contextlib.redirect_stdout(io.StringIO()):
            r = run_check(d, sleep=opts["sleep"], out=o)
        never = all(not v & 0x28 for v in _oe_writes(regs))
        drive = next((x for x in o["steps"] if x["name"] == "drive"), {})
        good = (r is True and never and o["pins_free"] == 0xD7
                and set(o["pins_driven_outside"]) == {"PMOD1_3", "PMOD1_5"} and len(drive.get("pins", {})) == 6)
        d.call("claim")
        try:
            d.call("ttl_out_enable 8")
            good = False
        except DaemonError as e:
            good &= "PMOD1_3 reads low" in str(e)
        d.call("unclaim")
        print(f"negative case (pins driven from outside): {'reported, never enabled' if good else 'NOT CAUGHT'}: "
              f"{o.get('pins_driven_outside')}")
        ok &= good
        # Ctrl-C in the middle (while a pin is driven): OE 0 afterwards
        regs.out_ext, regs.out_ext_toggle = 0xFF, 0
        calls = [0]

        def sleep_then_interrupt(secs):
            opts["sleep"](secs)
            if regs.out_oe:
                calls[0] += 1
                raise KeyboardInterrupt
        hit = False
        orig = Daemon.call

        def call(self, line):                       # a sleep inside the drive step: the "Ctrl-C" there
            r = orig(self, line)
            if line.startswith("ttl_out_enable ") and line != "ttl_out_enable 0" and not hit:
                sleep_then_interrupt(0.001)
            return r
        Daemon.call = call
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                run_check(d, sleep=opts["sleep"])
        except KeyboardInterrupt:
            hit = True
        finally:
            Daemon.call = orig
        good = hit and status(d)["oe"] == 0 and regs.out_oe == 0
        print(f"negative case (Ctrl-C while a pin is driven): {'OE 0 afterwards' if good else 'NOT CAUGHT'}")
        ok &= good
        d.close()
    finally:
        stop()
    port, stop, be, opts = fake_daemon(out=0, pins=0)
    try:
        d = Daemon("127.0.0.1", port)
        s = status(d)
        lines = status_lines(s)
        print("an image without outputs: " + lines[0])
        ok &= s == {"n": 0, "note": s.get("note")} and "no timed TTL outputs" in s["note"]
        d.call("claim")
        try:
            d.call("ttl_out_enable 1")
            ok = False
        except DaemonError as e:
            ok &= "no TTL outputs" in str(e)
        ok &= run_check(d, sleep=opts["sleep"]) is None
        d.close()
    finally:
        stop()
    print(f"TTL_OUT_SELFTEST {'PASS' if ok else 'FAIL'}")
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--addr")
    ap.add_argument("--port", type=int, default=PORT, help="control TCP port")
    ap.add_argument("--hold", type=float, default=0.0, help="keep the claim this many seconds before leaving")
    ap.add_argument("--json")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("cmd", nargs="*", help="status | enable M | set M V | at T M V | pulse T M W | check")
    a = ap.parse_args()
    if a.selftest:
        return selftest()
    safety.sigterm_as_interrupt()
    if not a.addr or not a.cmd:
        ap.error("--addr and a command (or --selftest)")
    d = Daemon(a.addr, a.port)
    try:
        c, args = a.cmd[0], a.cmd[1:]
        if c == "status":
            s = status(d)
            print("\n".join(status_lines(s)))
            if a.json:
                with open(a.json, "w") as f:
                    json.dump(s, f, indent=1)
            return 0 if s.get("n") else 2
        if c == "check":
            out = {}
            r = run_check(d, out=out)
            if a.json:
                with open(a.json, "w") as f:
                    json.dump(out, f, indent=1)
            return 2 if r is None else (0 if r else 1)
        s = status(d)
        if not s.get("n"):
            print(status_lines(s)[0])
            return 2
        d.call("claim")
        beat = s["beat_ticks"]
        if c == "enable" and len(args) == 1:
            m = int(args[0], 0)
            d.call("ttl_out_enable 0")              # the rule (ttl_pin_safety): high-Z, watch, then drive
            free, bad = safety.watch(lambda: status(d)["pins"], s["n"])
            print(safety.report(free, bad, s["n"]))
            if m & ~free:
                print(f"ERR not enabled: 0x{m & ~free:02x} includes pins driven from outside (or beyond the "
                      f"outputs); the levels are 0x{status(d)['levels']:02x} -- set them first (set M V)")
                return 1
            print(f"OE 0x{int(d.call('ttl_out_enable %d' % m)):02x} (levels 0x{status(d)['levels']:02x})")
        elif c == "set" and len(args) == 2:
            print(f"levels 0x{int(d.call('set_ttl_out %d %d' % (int(args[0], 0), int(args[1], 0)))):02x}")
        elif c == "at" and len(args) == 3:
            t = parse_t(d, args[0], beat)
            print(f"T {t}: {d.call('ttl_out_at %d %d %d' % (t, int(args[1], 0), int(args[2], 0)))}")
        elif c == "pulse" and len(args) == 3:
            t = parse_t(d, args[0], beat)
            print(f"T {t}: {d.call('ttl_out_pulse %d %d %d' % (t, int(args[1], 0), int(args[2], 0)))}")
        else:
            ap.error(f"unknown command or arguments: {' '.join(a.cmd)}")
        if a.hold > 0:
            time.sleep(a.hold)
        print("\n".join(status_lines(status(d))))
        return 0
    except DaemonError as e:
        print(f"ERR {e}")
        return 1
    finally:
        for line in ("ttl_out_enable 0", "unclaim"):  # OE 0 on any exit (Ctrl-C, SIGTERM too)
            try:
                d.call(line)
            except (DaemonError, OSError):
                pass
        d.close()


if __name__ == "__main__":
    sys.exit(main())
