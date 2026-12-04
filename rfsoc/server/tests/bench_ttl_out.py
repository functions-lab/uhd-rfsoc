#!/usr/bin/env python3
"""bench_ttl_out.py -- how many timed TTL output events per second
the daemon's Python AXI-Lite path sustains, without a board.

    python3 tests/bench_ttl_out.py [--dir DIR] [--events 200000] [--batch 500]

The register file is a numpy uint32 view of a memory-mapped file (DIR,
default a temporary directory) accessed through a class with pynq.MMIO's
read / write code path (offset checks, idx = offset >> 2, int(array[idx]) /
array[idx] = np.uint32(v)) -- what eth100g.Eth100G uses on the board, where
the mapping is /dev/mem of udp_streamer's AXI-Lite window. Measured (push,
batch: the median of 5 runs; seq, at: one run, their command lines are
built once):

  push      Eth100G.ttl_out_push alone: T_LO + PUSH per event (T_HI once),
            the 2-writes-per-event floor of the path;
  batch     TtlOut.queue of --batch events: the batch protocol around it
            (EPOCH / PUSHED / QUEUED / SEQ_ERR / FULL reads before, PUSHED /
            EPOCH / QUEUED after, the order / beat / free checks, the merge);
  seq       ControlCore.handle_line("ttl_out_seq t,m,v ...") with --batch
            events: the command parser on top (one TCP line per batch);
  at        ControlCore.handle_line("ttl_out_at t m v"): one event per command.

The fake PUSHED counter (a Python int bumped by every PUSH write) adds a
compare and an increment per write to batch, seq and at (slightly
pessimistic). On the board every write is a posted AXI-Lite
transaction through the PS-PL interface and every read stalls for its round
trip (not measured here), and the Cortex-A53 runs this Python several times
slower than a desktop x86: the board's numbers will be lower; this is the
Python-side ceiling of this machine, not a prediction (the batch figure
doubled when only the fake PUSHED counter was made cheaper).
"""
import argparse
import os
import statistics
import sys
import tempfile
import threading
import time

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
sys.path.insert(0, HERE)
import eth100g as E  # noqa: E402
from ttl_out import TtlOut  # noqa: E402


class MmapMMIO:
    """pynq.MMIO's read / write path over a numpy memmap."""

    def __init__(self, path, length=0x10000):
        self.mem = np.memmap(path, dtype=np.uint8, mode="w+", shape=(length,))
        self.array = self.mem.view(dtype=np.uint32)
        self.length = length

    def read(self, offset=0, length=4, word_order="little"):
        if length not in (1, 2, 4, 8):
            raise ValueError("MMIO currently only supports 1, 2, 4 and 8-byte reads.")
        if offset < 0:
            raise ValueError("Offset cannot be negative.")
        if offset % 4:
            raise MemoryError("Unaligned read: offset must be multiple of 4.")
        idx = offset >> 2
        lsb = int(self.array[idx])
        return lsb & ((2 ** (8 * length)) - 1)

    def write(self, offset, data):
        if offset < 0:
            raise ValueError("Offset cannot be negative.")
        if offset % 4:
            raise MemoryError("Unaligned write: offset must be multiple of 4.")
        if type(data) is int:
            idx = offset >> 2
            self.array[idx] = np.uint32(data)
        else:
            raise ValueError("Data type must be int or bytes.")


class CountingMMIO(MmapMMIO):
    """+ PUSHED counts the pushes (the batch check needs it; a Python int,
    read back through the same read path)."""

    pushes = 0

    def write(self, offset, data):
        MmapMMIO.write(self, offset, data)
        if offset == E.STR_TTL_OUT_PUSH:
            self.pushes += 1

    def read(self, offset=0, length=4, word_order="little"):
        v = MmapMMIO.read(self, offset, length, word_order)
        return self.pushes & 0xFFFFFFFF if offset == E.STR_TTL_OUT_PUSHED else v


def make(path, cls):
    s = cls(path)
    s.array[E.STR_ID >> 2] = E.STR_ID_VALUE
    s.array[E.STR_FEATURES >> 2] = 0x1F
    s.array[E.STR_TTL_OUT_INFO >> 2] = 8 | (1 << 4) | (2 << 8) | (512 << 16)
    others = {}

    def factory(base, rng):
        if base == E.STREAMER[1]:
            return s
        return others.setdefault(base, MmapMMIO(path + ".%x" % base))
    ip = {f"eth100g/{n}": dict(phys_addr=a, addr_range=0x10000)
          for n, a in (E.STREAMER, E.PLAYER, E.CMAC_GPIO, E.CMAC_FREQ)}
    eth = E.Eth100G(ip_dict=ip, mmio_factory=factory, check_ids=False)
    assert eth.ttl_out_info()[0] == 8
    return eth, s


def median_rate(fn, n_events, runs=5):
    r = []
    for _ in range(runs):
        t0 = time.perf_counter()
        fn()
        r.append(n_events / (time.perf_counter() - t0))
    return statistics.median(r)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dir", default=None, help="directory of the memory-mapped register file")
    ap.add_argument("--events", type=int, default=200000)
    ap.add_argument("--batch", type=int, default=500)
    a = ap.parse_args()
    d = a.dir or tempfile.mkdtemp(prefix="bench_ttl_out_")
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "udp_streamer.regs")
    out = {}

    eth, s = make(path, MmapMMIO)
    ev = [(1000 + 8 * i, 1, i & 1) for i in range(a.events)]
    out["push"] = median_rate(lambda: eth.ttl_out_push(ev), a.events)

    eth, s = make(path, CountingMMIO)
    lock = threading.RLock()
    t = TtlOut(eth, lock, lambda: 4, lambda m: None, eth.ttl_out_info())
    nb = a.events // a.batch
    base = [0]

    def batches():
        for _ in range(nb):
            b = base[0]
            t.queue([(b + 8 * i, 1, i & 1) for i in range(a.batch)])
            base[0] = b + 8 * a.batch
    out["batch"] = median_rate(batches, nb * a.batch)

    from protocol import ControlCore, Session
    from test_protocol import FakeBackend
    be = FakeBackend()
    be._tout = t
    c = ControlCore(be, serial="B", name="bench", data_ip="192.0.2.2", data_mac="02:00:00:00:00:01")
    sess = Session("198.51.100.7:40000", "192.0.2.1")
    c.handle_line(sess, "claim")
    t._prev = None
    base[0] = 1 << 33
    lines = []
    for k in range(nb):
        b = base[0] + k * 8 * a.batch
        lines.append("ttl_out_seq " + " ".join(f"{b + 8 * i},1,{i & 1}" for i in range(a.batch)))
    base[0] += nb * 8 * a.batch

    def seqs():
        for ln in lines:
            r = c.handle_line(sess, ln)
            assert r.startswith("OK n="), r
    t._prev = None
    out["seq"] = median_rate(seqs, nb * a.batch, runs=1)
    m = min(20000, a.events)
    b0 = base[0]
    at_lines = [f"ttl_out_at {b0 + 8 * i} 1 {i & 1}" for i in range(m)]

    def ats():
        for ln in at_lines:
            r = c.handle_line(sess, ln)
            assert r.startswith("OK queued="), r
    out["at"] = median_rate(ats, m, runs=1)
    import platform
    print(f"{platform.machine()} {platform.processor() or ''} python {platform.python_version()}, "
          f"register file {path}")
    for k, what in (("push", "Eth100G.ttl_out_push (2 writes/event)"),
                    ("batch", f"TtlOut.queue, batches of {a.batch}"),
                    ("seq", f"ttl_out_seq command, batches of {a.batch} (parser included)"),
                    ("at", "ttl_out_at command, one event each")):
        print(f"  {k:6s} {out[k]:12,.0f} events/s   {what}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
