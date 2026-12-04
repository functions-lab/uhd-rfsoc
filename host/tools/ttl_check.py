#!/usr/bin/env python3
"""ttl_check.py -- check the TTL event inputs of a TTL build through UHD, on a board.

    sudo -E uhd-rfsoc /usr/bin/python3 host/tools/ttl_check.py --addr <board> [--channels 1] [--rate R]
         [--inputs auto|MASK] [--active-secs S] [--period-us 100] [--secs 3]
         [--stream rx,tx] [--storm] [--retune RATE] [--pins-quiet 0xff] [--pins 0x0f]
         [--drift SECS] [--wakeup N] [--all] [--json out.json] [--raw-dump DIR]

Needs nothing wired: the FPGA's internal test generator drives the inputs (a
square wave, rounded to whole beats). Wiring (ZCU216): a TTL signal on any
input pin -- PMOD0 on a TTL image (input i = PMOD0_i: eight TTL inputs,
all alike; get_ttl / info ttl_pins=pmod0), PMOD1 on older images (input i =
PMOD1_i) -- ground on a PMOD ground pin, 3.3 V logic level-shifted to the
1.8 V bank, never 5 V; nothing to configure. The lines name the pins by
the daemon's ttl_pins= (mb/ttl/pins; a daemon without it: PMOD1).

  active   (always, reported) every input's both edges enabled for
           --active-secs (default 1 s; 3 s with --inputs auto; 0: skipped),
           then ONE line: "active inputs: PMOD0_0 (120 edges, 40/s), ..."
           or "active inputs: none". --inputs auto (the default): the
           generator checks then run on every input that did NOT toggle
           (all eight PMOD0 inputs when nothing did; an input driven from
           outside -- an external TTL source -- is left to its signal, the
           same rule for every input, PMOD0_0 included); --inputs MASK: on
           those inputs. The events reach the host in TTL status
packets (TTL revision 2) on the 100G link, to the device's async port: the
module's status thread (or a TX streamer's lcore) polls that DPDK queue, tree
/mboards/0/ttl. One process, one claim. Each check prints one line (more with
details), then its evidence chain (below):

  gen      generator, rising edges, no stream: every spacing equals the
           programmed period exactly (ticks), index contiguous, the FPGA's
           counters and event count against what arrived, nothing missed;
           plus the arrival spacing jitter (host poll stamps against the
           event times; absolute latency needs a reference the host lacks).
  rx, tx   (--stream) the same check while an RX stream runs / while TX
           sends ALL-ZERO samples, each after an events-off control run of
           the same stream: either run unclean fails the check, and the
           line says which (only with events on: TTL disturbs the stream;
           the events-off reference run: the stream itself fails).
  storm    (--storm) an event every beat: the event FIFO overflows on purpose;
           the accounting must close exactly: FPGA events = received +
           missed, missed = FPGA drops + lost at a reset + lost in transit,
           the frames' drop counts = the FPGA's; events the application
           never read (host queue overflow) are counted separately.
  retune   (--retune R) the generator at 1 kHz across set_rx_rate(R) and
           back: the daemon holds the inputs while the clock changes, so
           every event is in exactly one time base generation, 2 base
           changes each marked by a hold, spacing exact (ticks) within each,
           nothing missed, the counters frozen during the holds (the
           daemon's release check: hold_log "ok"); the absolute times from
           the daemon's time base table (seconds = ticks / tick rate of the
           event's session and generation) never go back. A rate change
           the daemon served by a RELOAD (a new session) is reported as
           such and FAILS the check (no hold was exercised; not a TTL
           fault). --all retunes to a rate the daemon lists as reachable by
           a retune (get_ttl retune_rates); none listed: NOT RUN, said on
           the final line.
  pins     (--pins-quiet M) real inputs M with nothing wired (or nothing
           switching): no event, levels constant -- judged; (--pins M) the
           same, reported only (something may be wired).
  drift    (--drift S) the generator for S seconds: host clock against the
           board's sample clock (least squares, ppm) and the arrival
           residuals -- reported.

A generation not in the daemon's time base table is looked for again, a
bounded number of times (REREADS); one still missing then is unresolvable
(the table keeps a session's last 64 generations): its events are counted
and reported as such, never given a guessed tick rate. Any exception in a
check is that check's FAIL line (the JSON is written all the same).
  wakeup   (--wakeup N) a blocking read of events: how long after the poll
           stamp (host_ns) the application has a lone event -- reported.

The evidence chain (no tcpdump: the port is DPDK's), after every check, the
difference of each counter across it, from the FPGA to the application:
  FPGA     get_ttl ttl_pkts (TTL status packets sent), discarded (records
           discarded while not subscribed), events / drops
  NIC      mb/ttl/stats nic_q_ipackets (the status queue: TTL and TX status
           packets), nic_imissed / nic_rx_nombuf (the whole port)
  poller   poll_pkts, ttl_pkts (into the TTL ring), ring_overflow_pkts,
           ttl_consumed (out of it, by the status thread), tx_status, status_no_tx
  tracker  frames, duplicates, foreign, frames_lost, events, missed
It is judged: FPGA ttl_pkts = poller ttl_pkts + ring overflow = consumed =
tracker frames + duplicates + foreign; the first link that loses a packet
names where it went. (get_ttl status_pkts is the TX streams' status count: it
starts over at every TX stream setup, so it is reported, never differenced.)
--raw-dump DIR saves, per check, the raw event strings and the daemon's
time_bases / hold_log / fpga_status / stats read before and after it, and
runs the module with UHD_RFSOC_TTL_DUMP=DIR/ttl_dump.bin: every TTL status
packet the status thread took from the ring, as received; per check the
packets it added are decoded (count, sequence gaps, events, rejected ones) and
checked against the chain.

Two rules from the board runs: the streaming window has no control call (a
property-tree read that asks the daemon is a TCP round trip over the
management LAN, 2.5-5 ms over a Wi-Fi path, enough to starve a high-rate TX):
everything is configured before the stream starts and read back after it
stops, and only the events node (local) is read meanwhile; and the events are
stored as the raw strings while streaming and parsed after (pure-Python work
holds the GIL and starves the stream thread). Every input is disabled again
at the end. Exit status 0 when every judged check passed.
"""
import argparse
import gc
import json
import statistics
import sys
import threading
import time

T = "/mboards/0/ttl/"
HOST_KEYS = ("frames", "events", "missed", "fpga_drops", "lost_at_reset", "lost_in_transit", "frames_lost",
             "duplicates", "link_resets", "restarts", "time_base_changes", "holds", "queue_overflow", "queued",
             "foreign",
             # the poller, the ring, the NIC (the evidence chain)
             "poll_pkts", "ttl_pkts", "ttl_consumed", "tx_status", "status_no_tx", "status_bad",
             "ring_overflow_pkts", "ring_overflow_events", "handover_failures", "nic_q_ipackets", "nic_q_errors",
             "nic_imissed", "nic_rx_nombuf", "dumped")
FPGA_KEYS = ("events", "drops", "ttl_pkts", "discarded")
# udp_player's ttl_pkts / discarded restart at 0 at each tx_clk reset; get_ttl
# epoch counts those resets (0 on an image without the epoch counter: unknown)
RESTARTING = ("ttl_pkts", "discarded")


def kv(s):
    return dict(x.split("=", 1) for x in s.split(";") if "=" in x)


def parse_events(raw):
    """raw strings of mb/ttl/events -> event dicts
    (ticks,index,edges,levels,host_ns,session,gen,holds per event)."""
    out = []
    for chunk in raw:
        for rec in chunk.split(";"):
            if rec:
                t, idx, edges, lvl, host_ns, sess, gen, holds = (int(x) for x in rec.split(","))
                out.append(dict(t=t, idx=idx, edges=edges, levels=lvl, host_ns=host_ns, session=sess,
                                gen=gen, holds=holds))
    return out


REREADS = 3          # reads of the time base table a missing generation is given


def hold_log(s):
    """get_ttl hold_log -> [(session, holds, gen_on, ticks_on, gen_off, ticks_off, check)];
    check: the daemon's release check, "ok" or "bad/<what changed>" (None: a
    daemon from before it)"""
    out = []
    for e in s.split(","):
        f = e.split(":")
        if len(f) in (6, 7):
            out.append(tuple(int(x) for x in f[:6]) + (f[6] if len(f) == 7 else None,))
    return out


def time_bases(s):
    """get_ttl time_bases -> {(session, gen): (tick_rate, cause, ticks or None)}"""
    out = {}
    for e in s.split(","):
        f = e.split(":")
        if len(f) == 5:
            out[(int(f[0]), int(f[1]))] = (float(f[2]), f[3], None if f[4] == "-" else int(f[4]))
    return out


class Ttl:
    def __init__(self, usrp):
        self.tree = usrp.get_tree()
        self.sink = None                    # --raw-dump: every raw event string read

    def i(self, name, value=None):
        node = self.tree.access_int(T + name)
        if value is not None:
            node.set(int(value))
        return node.get()

    def s(self, name):
        return self.tree.access_str(T + name).get()

    def raw(self, timeout=0.0):
        """the queued events as the module's string (local: no daemon call)"""
        self.tree.access_double(T + "wait_timeout").set(timeout)
        r = self.s("events")
        if r and self.sink is not None:
            self.sink.append(r)
        return r

    def resolve(self, keys, wait=0.2):
        """the time base table with every (session, gen) of keys, read again up
        to REREADS times while one is missing -> (table, unresolvable keys)"""
        keys = set(keys)
        tb = self.bases()
        for _ in range(REREADS):
            if keys <= tb.keys():
                break
            time.sleep(wait)
            tb.update(self.bases())
        return tb, sorted(keys - tb.keys())

    def daemon_reads(self):
        return {k: self.s(k) for k in ("time_bases", "hold_log", "fpga_status", "stats")}

    def events(self, timeout=0.0):
        return parse_events([self.raw(timeout)])

    def bases(self):
        return time_bases(self.s("time_bases"))

    def holds(self):
        return hold_log(self.s("hold_log"))

    def snapshot(self):
        """counters of the FPGA (daemon call) and of the host"""
        return dict(f=kv(self.s("fpga_status")), s=kv(self.s("stats")),
                    c=[int(x) for x in self.s("counts").split(",")])

    def off(self):
        """edge selection off first, then the generator: going back to the pin cannot add an event"""
        self.i("rise", 0)
        self.i("fall", 0)
        self.i("test_mask", 0)


def collect_raw(ttl, secs, poll=0.05):
    """the raw event strings for secs; no parsing, no daemon call (see the header)"""
    raw, end = [], time.time() + secs
    while time.time() < end:
        r = ttl.raw(0.0)
        if r:
            raw.append(r)
        time.sleep(poll)
    return raw


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(p / 100.0 * len(xs)))] if xs else None


def delta(a, b):
    """FPGA and host counters between two snapshots. A changed get_ttl epoch
    (udp_player's tx_clk was reset between them): ttl_pkts and discarded
    restarted at 0, so the difference is b's value -- a LOWER bound of what
    the FPGA did (f["_epoch"] = (before, after) says so)"""
    f = {k: int(b["f"][k]) - int(a["f"][k]) for k in FPGA_KEYS if k in a["f"] and k in b["f"]}
    ea, eb = a["f"].get("epoch"), b["f"].get("epoch")
    if ea is not None and eb is not None and ea != eb:
        for k in RESTARTING:
            if k in b["f"]:
                f[k] = int(b["f"][k])
        f["_epoch"] = (int(ea), int(eb))
    s = {k: int(b["s"][k]) - int(a["s"][k]) for k in HOST_KEYS if k in a["s"] and k in b["s"]}
    c = [y - x for x, y in zip(a["c"], b["c"])]
    return f, s, c


def half_beats(period_us, tick, beat):
    return max(1, int(round(period_us * 1e-6 * tick / beat / 2)))


def linfit(x, y):
    xm, ym = statistics.fmean(x), statistics.fmean(y)
    sxx = sum((a - xm) ** 2 for a in x)
    b = sum((a - xm) * (c - ym) for a, c in zip(x, y)) / sxx
    a0 = ym - b * xm
    res = [c - (a0 + b * a) for a, c in zip(x, y)]
    se = (sum(r * r for r in res) / max(1, len(x) - 2) / sxx) ** 0.5
    return a0, b, se, res


# -- the evidence chain and the raw dump ----------------------------------------------
DUMP_MAGIC = 0x31445454                     # "TTD1": the module's UHD_RFSOC_TTL_DUMP record


def read_dump(path, start, end=None):
    """the TTL status packets the module dumped between two file offsets ->
    [(flags, host_ns, src_ip, src_port, payload)], the offset reached"""
    import struct
    out = []
    with open(path, "rb") as f:
        f.seek(start)
        data = f.read() if end is None else f.read(end - start)
    o = 0
    while o + 24 <= len(data):
        magic, flags, host_ns, ip, port, n = struct.unpack_from("<IIqIHH", data, o)
        if magic != DUMP_MAGIC or o + 24 + n > len(data):
            break
        out.append((flags, host_ns, ip, port, data[o + 24:o + 24 + n]))
        o += 24 + n
    return out, start + o


def decode_dump(pkts):
    """the dumped packets: count, the TTL packet sequence's gaps / repeats,
    events, rejected ones (TTL revision 2 layout, rfsoc_ttl.hpp)"""
    import struct
    seqs, events, rejected, bad = [], 0, 0, 0
    for flags, _, _, _, p in pkts:
        if flags & 1:
            rejected += 1
            continue
        if len(p) < 54 or struct.unpack_from("<I", p, 24)[0] != 0x5A17771E:
            bad += 1
            continue
        seqs.append(struct.unpack_from("<I", p, 28)[0])
        events += p[36]
    gaps = sum((y - x - 1) & 0xFFFFFFFF for x, y in zip(seqs, seqs[1:]) if ((y - x) & 0xFFFFFFFF) < 0x80000000)
    back = sum(1 for x, y in zip(seqs, seqs[1:]) if ((y - x) & 0xFFFFFFFF) >= 0x80000000 or y == x)
    return dict(packets=len(pkts), accepted=len(seqs), events=events, rejected=rejected, malformed=bad,
                seq_gaps=gaps, seq_back_or_repeat=back, first_seq=seqs[0] if seqs else None,
                last_seq=seqs[-1] if seqs else None)


def chain(a, b, name, dump=None):
    """the evidence chain across a check (FPGA -> NIC -> poller -> ring ->
    consumer -> tracker), judged; dump: the raw dump's packets of the check"""
    fd, sd, _ = delta(a, b)
    g = lambda d, k: d.get(k, 0)
    sent = g(fd, "ttl_pkts")
    polled = g(sd, "ttl_pkts") + g(sd, "ring_overflow_pkts")
    restarted = fd.get("_epoch")
    consumed = g(sd, "ttl_consumed")
    tracked = g(sd, "frames") + g(sd, "duplicates") + g(sd, "foreign")
    links = [("FPGA sent -> poller took", sent, polled), ("poller -> ring -> consumer", g(sd, "ttl_pkts"), consumed),
             ("consumer -> tracker", consumed, tracked)]
    if dump is not None:
        links.append(("consumer -> raw dump", consumed, dump["packets"]))
    # across a tx_clk reset the FPGA's count is from the reset on only: the
    # poller may have taken more (sent before it), never fewer
    first_loss = next((f"{w}: {x} -> {y}" for w, x, y in links
                       if (x > y if (restarted and w.startswith("FPGA")) else x != y)), None)
    ok = first_loss is None and g(sd, "handover_failures") == 0
    rec = dict(fpga=fd, host=sd, links=[dict(link=w, a=x, b=y) for w, x, y in links], first_loss=first_loss,
               fpga_status_pkts_now=b["f"].get("status_pkts"), dump=dump, ok=ok)
    if restarted:
        print(f"   chain {name}: udp_player was reset during the check (get_ttl epoch {restarted[0]} -> "
              f"{restarted[1]}): its ttl_pkts / discarded restarted at 0, the FPGA side is a lower bound",
              flush=True)
    print(f"   chain {name}: FPGA ttl_pkts {sent}{'+' if restarted else ''} (discarded {g(fd, 'discarded')}, events {g(fd, 'events')}, "
          f"drops {g(fd, 'drops')}) | NIC status queue {g(sd, 'nic_q_ipackets')} pkts, port imissed "
          f"{g(sd, 'nic_imissed')} rx_nombuf {g(sd, 'nic_rx_nombuf')} | poller {g(sd, 'poll_pkts')} pkts: TTL "
          f"{g(sd, 'ttl_pkts')} + ring overflow {g(sd, 'ring_overflow_pkts')}, TX status {g(sd, 'tx_status')}, "
          f"no TX {g(sd, 'status_no_tx')}, foreign {g(sd, 'status_bad')} | consumed {consumed} | tracker frames "
          f"{g(sd, 'frames')} dup {g(sd, 'duplicates')} foreign {g(sd, 'foreign')} lost {g(sd, 'frames_lost')}"
          + (f" | dump {dump['packets']} pkts, seq gaps {dump['seq_gaps']}, rejected {dump['rejected']}"
             if dump is not None else "")
          + (f" -> {'OK' if ok else 'FAIL (' + (first_loss or 'handover failures') + ')'}"), flush=True)
    return rec


# -- streams (quiet: started after, stopped before every control call) ---------------
class Rx(threading.Thread):
    """one run of an RX stream; `st`: the streamer of an earlier run (one
    streamer per direction and process, as the board harness had)"""

    def __init__(self, usrp, nch, st=None):
        import numpy as np
        import uhd
        super().__init__(daemon=True)
        if st is None:
            sa = uhd.usrp.StreamArgs("sc16", "sc16")
            sa.channels = list(range(nch))
            st = usrp.get_rx_stream(sa)
        self.uhd, self.st = uhd, st
        self.buf = np.empty((nch, self.st.get_max_num_samps()), dtype=np.uint32)
        self.stop_ev = threading.Event()
        self.samps = self.overflows = self.timeouts = self.other = 0
        self.first_err = None
        self.t0 = self.t1 = None
        self.exc = None

    def run(self):
        try:
            self._run()
        except Exception as e:              # the result says so (no thread traceback only)
            self.exc = repr(e)
            self.t1 = time.time()

    def _run(self):
        u = self.uhd
        md = u.types.RXMetadata()
        sc = u.types.StreamCMD(u.types.StreamMode.start_cont)
        sc.stream_now = True
        self.st.issue_stream_cmd(sc)
        self.t0 = time.time()
        while not self.stop_ev.is_set():
            self.samps += self.st.recv(self.buf, md, 1.0)
            e = md.error_code
            if e == u.types.RXMetadataErrorCode.none:
                continue
            if e == u.types.RXMetadataErrorCode.overflow:
                self.overflows += 1
            elif e == u.types.RXMetadataErrorCode.timeout:
                self.timeouts += 1
            else:
                self.other += 1
            if self.first_err is None:
                self.first_err = f"{md.strerror()} at {time.time() - self.t0:.3f} s"
        self.t1 = time.time()
        self.st.issue_stream_cmd(u.types.StreamCMD(u.types.StreamMode.stop_cont))
        end = time.time() + 0.5
        while time.time() < end:
            if self.st.recv(self.buf, md, 0.1) == 0 and md.error_code == u.types.RXMetadataErrorCode.timeout:
                break

    def result(self, rate):
        secs = (self.t1 - self.t0) if self.t0 is not None and self.t1 is not None else 0.0
        return dict(kind="rx", seconds=secs, samples_per_ch=self.samps, expected_approx=rate * secs,
                    overflows=self.overflows, timeouts=self.timeouts, other_errors=self.other,
                    first_error=self.first_err, exception=self.exc,
                    clean=self.exc is None and self.t1 is not None and self.overflows == 0 and self.other == 0)


class Tx(threading.Thread):
    """one run of a TX stream of zeros; `st` as for Rx"""

    def __init__(self, usrp, nch, st=None):
        import numpy as np
        import uhd
        super().__init__(daemon=True)
        if st is None:
            sa = uhd.usrp.StreamArgs("sc16", "sc16")
            sa.channels = list(range(nch))
            st = usrp.get_tx_stream(sa)
        self.uhd, self.st = uhd, st
        self.buf = np.zeros((nch, self.st.get_max_num_samps()), dtype=np.uint32)   # ALL ZERO
        self.stop_ev = threading.Event()
        self.samps = 0
        self.ev = dict(underflow=0, underflow_in_packet=0, seq_error=0, seq_error_in_packet=0,
                       time_error=0, burst_ack=0, other=0)
        self.async_stop = threading.Event()
        self.t0 = self.t1 = None
        self.exc = None

    def _async(self):
        C = self.uhd.types.TXMetadataEventCode
        names = {C.underflow: "underflow", C.underflow_in_packet: "underflow_in_packet",
                 C.seq_error: "seq_error", C.seq_error_in_packet: "seq_error_in_packet",
                 C.time_error: "time_error", C.burst_ack: "burst_ack"}
        md = self.uhd.types.TXAsyncMetadata()
        while not self.async_stop.is_set():
            if self.st.recv_async_msg(md, 0.1):
                self.ev[names.get(md.event_code, "other")] += 1

    def run(self):
        try:
            self._run()
        except Exception as e:
            self.exc = repr(e)
            self.t1 = time.time()
        finally:
            self.async_stop.set()

    def _run(self):
        at = threading.Thread(target=self._async, daemon=True)
        at.start()
        md = self.uhd.types.TXMetadata()
        md.start_of_burst, md.has_time_spec = True, False
        self.t0 = time.time()
        while not self.stop_ev.is_set():
            self.samps += self.st.send(self.buf, md, 1.0)
            md.start_of_burst = False
        md.end_of_burst = True
        self.st.send(self.buf[:, :0].copy(), md, 1.0)
        self.t1 = time.time()
        end = time.time() + 3.0
        while time.time() < end and self.ev["burst_ack"] == 0:
            time.sleep(0.05)
        self.async_stop.set()
        at.join()

    def result(self, rate):
        secs = (self.t1 - self.t0) if self.t0 is not None and self.t1 is not None else 0.0
        bad = {k: v for k, v in self.ev.items() if k != "burst_ack" and v}
        return dict(kind="tx_zeros", seconds=secs, samples_per_ch=self.samps, expected_approx=rate * secs,
                    events=self.ev, exception=self.exc,
                    clean=self.exc is None and self.t1 is not None and not bad and self.ev["burst_ack"] >= 1)


# -- the checks ----------------------------------------------------------------------
def gen_run(ttl, tick, beat, period_us, mask, secs, stream=None):
    """generator on `mask`, rising edges; control calls only before and after"""
    half = half_beats(period_us, tick, beat)
    ttl.off()
    collect_raw(ttl, 0.3)
    a = ttl.snapshot()
    ttl.i("test_half_beats", half)
    ttl.i("test_mask", mask)               # generator first, then the edges: no pin edge enters
    time.sleep(0.01)
    ttl.i("rise", mask)
    if stream is not None:
        stream.start()
    raw = collect_raw(ttl, secs)
    if stream is not None:
        stream.stop_ev.set()
        stream.join(15)
    ttl.i("rise", 0)
    ttl.i("test_mask", 0)
    raw += collect_raw(ttl, 0.5)
    return dict(raw=raw, a=a, b=ttl.snapshot(), half=half, period=2 * half * beat, mask=mask, secs=secs)


def gen_check(d, tick, n, label):
    ev = parse_events(d["raw"])
    fd, sd, cd = delta(d["a"], d["b"])
    sp = [y["t"] - x["t"] for x, y in zip(ev, ev[1:])]
    bad = [(i, x) for i, x in enumerate(sp) if x != d["period"]]
    contiguous = all(y["idx"] - x["idx"] == 1 for x, y in zip(ev, ev[1:]))
    per_in = [sum(1 for e in ev if e["edges"] >> i & 1) for i in range(n)]
    ok = (len(ev) >= 10 and not bad and contiguous and all(e["edges"] == d["mask"] for e in ev)
          and cd[:n] == per_in and sd.get("missed", 1) == 0 and fd["drops"] == 0 and fd["events"] == len(ev)
          and len({e["gen"] for e in ev}) == 1)
    jit = [((y["host_ns"] - x["host_ns"]) - (y["t"] - x["t"]) / tick * 1e9) / 1e3 for x, y in zip(ev, ev[1:])]
    rec = dict(period_ticks=d["period"], half_beats=d["half"], mask=d["mask"], events=len(ev),
               rate_hz=len(ev) / d["secs"], wrong_spacings=len(bad), wrong_examples=bad[:10],
               index_contiguous=contiguous, per_input_events=per_in, fpga_counts_delta=cd[:n], fpga=fd, host=sd,
               spacing_jitter_us=dict(p50=pct(jit, 50), p99=pct(jit, 99), min=min(jit, default=None),
                                      max=max(jit, default=None)), ok=ok)
    print(f"{label}: generator 0x{d['mask']:x}, period {d['period']} ticks ({d['period'] / tick * 1e6:.3f} us): "
          f"{len(ev)} events, {len(bad)} wrong spacings, index {'contiguous' if contiguous else 'GAPS'}, "
          f"counters {'match' if cd[:n] == per_in else 'MISMATCH'}, FPGA events/drops {fd['events']}/{fd['drops']}, "
          f"missed {sd.get('missed')} -> {'OK' if ok else 'FAIL'}", flush=True)
    if jit:
        print(f"   arrival: spacing jitter p50 {pct(jit, 50):.2f} us, p99 {pct(jit, 99):.2f} us, "
              f"max {max(jit):.2f} us", flush=True)
    return rec


def stream_check(usrp, ttl, tick, beat, nch, rate, kind, a):
    """an events-off control run of the stream, then the generator during it"""
    mk = Rx if kind == "rx" else Tx
    gc.disable()                            # no multi-ms GC pass (GIL held) while a stream thread runs
    try:
        s = mk(usrp, nch)
        ttl.off()
        s.start()
        time.sleep(a.secs)
        s.stop_ev.set()
        s.join(15)
        ctl = s.result(rate)
        s = mk(usrp, nch, s.st)            # the same streamer: never two on the same channels
        d = gen_run(ttl, tick, beat, a.period_us, a.inputs, a.secs, stream=s)
        on = s.result(rate)
    finally:
        gc.enable()
    rec = gen_check(d, tick, a.n, f"{kind}")
    rec.update(stream_events_on=on, stream_events_off=ctl)
    # either run unclean fails the check: the events-off reference run
    # unclean means the stream itself is not working here, and a check on a
    # broken stream proves nothing about TTL
    if on["clean"] and ctl["clean"]:
        verdict = "clean"
    elif not ctl["clean"] and not on["clean"]:
        verdict = "NOT CLEAN in both runs, the events-off reference run too: the stream itself fails"
    elif not ctl["clean"]:
        verdict = ("NOT CLEAN in the events-off reference run (the run with events was clean): the stream "
                   "itself fails")
    else:
        verdict = "NOT CLEAN only with events: TTL disturbs the stream"
    clean = bool(on["clean"] and ctl["clean"])
    rec["stream_verdict"] = verdict
    print(f"   {kind} stream: events on {on}, events off {ctl} -> {verdict}", flush=True)
    if not clean:
        print(f"{kind}: FAIL ({verdict})", flush=True)
    rec["ok"] = rec["ok"] and clean
    exc = [(w, r["exception"]) for w, r in (("events on", on), ("events off", ctl)) if r.get("exception")]
    if exc:                                 # the stream itself raised: the check could not run
        print(f"{kind}: FAIL (the {kind} stream raised: "
              + "; ".join(f"{w}: {e}" for w, e in exc) + ")", flush=True)
        rec["ok"] = False
    return rec


def storm_check(ttl, one, dur=0.05):
    ttl.off()
    collect_raw(ttl, 0.3)
    a = ttl.snapshot()
    ttl.i("test_half_beats", 1)
    ttl.i("test_mask", one)
    ttl.i("rise", one)
    ttl.i("fall", one)
    time.sleep(dur)
    ttl.i("rise", 0)
    ttl.i("fall", 0)
    raw = collect_raw(ttl, 1.0)
    ttl.i("test_mask", 0)
    # one more event closes the count (the last storm events were dropped at a full FIFO)
    ttl.i("test_half_beats", 1 << 30)
    ttl.i("rise", one)
    ttl.i("test_mask", one)
    raw += collect_raw(ttl, 0.3)
    ttl.off()
    raw += collect_raw(ttl, 0.3)
    b = ttl.snapshot()
    fd, sd, _ = delta(a, b)
    read = len(parse_events(raw))
    acc = sd["fpga_drops"] + sd["lost_in_transit"] + sd["lost_at_reset"]
    ok = (fd["drops"] > 0 and fd["events"] == sd["events"] + sd["missed"] and sd["missed"] == acc
          and sd["fpga_drops"] == fd["drops"]
          and read == sd["events"] - sd["queue_overflow"] - sd.get("queued", 0))
    print(f"storm: FPGA {fd['events']} events, {fd['drops']} dropped there; host received {sd['events']} "
          f"(read {read}, {sd['queue_overflow']} overflowed its queue, {sd.get('queued', 0)} still queued), missed {sd['missed']} = FPGA drops "
          f"{sd['fpga_drops']} + lost at a reset {sd['lost_at_reset']} + in transit {sd['lost_in_transit']} "
          f"-> {'OK' if ok else 'FAIL'}", flush=True)
    return dict(fpga=fd, host=sd, read=read, identity="FPGA events = received + missed; missed = FPGA drops + "
                "lost at a reset + lost in transit; read = received - queue overflow - still queued", ok=ok)


def retune_check(usrp, ttl, beat, nch, mask, r2):
    one = mask & -mask
    r1, tick1 = usrp.get_rx_rate(0), usrp.get_master_clock_rate()
    half = half_beats(1000.0, tick1, beat)
    period = 2 * half * beat               # ticks: the same at every rate (a beat is beat ticks)
    ttl.off()
    collect_raw(ttl, 0.3)
    a = ttl.snapshot()
    s0 = a["f"].get("session")
    ttl.i("test_half_beats", half)
    ttl.i("test_mask", one)
    ttl.i("rise", one)
    raw = collect_raw(ttl, 0.5)
    t = [time.time()]
    for c in range(nch):
        usrp.set_rx_rate(r2, c)
    t.append(time.time())
    rmid = usrp.get_rx_rate(0)
    raw += collect_raw(ttl, 0.5)
    for c in range(nch):
        usrp.set_rx_rate(r1, c)
    t.append(time.time())
    raw += collect_raw(ttl, 0.5)
    ttl.off()
    raw += collect_raw(ttl, 0.5)
    b = ttl.snapshot()
    ev = parse_events(raw)
    sessions = sorted({e["session"] for e in ev} | {s0, b["f"].get("session")} - {None}, key=str)
    if len({str(x) for x in sessions}) > 1:
        # the daemon served the rate change by reloading the FPGA: a new
        # session, the counters and the index start over, no hold was made
        print(f"retune {r1 / 1e6:g} -> {rmid / 1e6:g} -> {r1 / 1e6:g} MS/s: this rate change was a reload "
              f"(session {s0} -> {b['f'].get('session')}): no retune, no hold exercised -> FAIL "
              f"(not a TTL fault: choose a rate from get_ttl retune_rates={b['f'].get('retune_rates', '?')})",
              flush=True)
        return dict(rate_from=r1, rate_to=rmid, reload=True, sessions=[str(x) for x in sessions],
                    events=len(ev), retune_rates=b["f"].get("retune_rates"), ok=False)
    tb, unknown = ttl.resolve({(e["session"], e["gen"]) for e in ev})
    hl = ttl.holds()[-2:]
    hold_bad = [h for h in hl if h[6] not in ("ok", None)]
    fd, sd, cd = delta(a, b)
    # the blind intervals (daemon's hold log), in seconds of the device timeline
    blind = [(h[3] / tb[(h[0], h[2])][0], h[5] / tb[(h[0], h[4])][0]) for h in hl
             if (h[0], h[2]) in tb and (h[0], h[4]) in tb]
    secs = [e["t"] / tb[(e["session"], e["gen"])][0] if (e["session"], e["gen"]) in tb else None for e in ev]
    changes, gaps, bad, back = 0, [], 0, 0
    for k in range(1, len(ev)):
        x, y = ev[k - 1], ev[k]
        if y["gen"] != x["gen"]:
            changes += 1
            if y["holds"] == x["holds"]:
                bad += 1                   # a base change during a retune must come with a hold
            if secs[k] is not None and secs[k - 1] is not None:
                gaps.append(secs[k] - secs[k - 1])
            elif not any(h[0] == y["session"] and h[1] == y["holds"] and h[2] == x["gen"]
                         and h[4] == y["gen"] for h in hl):
                bad += 1                   # no hold in the daemon's log for this base change
        elif y["t"] - x["t"] != period:
            bad += 1
        if secs[k] is not None and secs[k - 1] is not None and secs[k] <= secs[k - 1]:
            back += 1
    contiguous = all(y["idx"] - x["idx"] == 1 for x, y in zip(ev, ev[1:]))
    ok = (len(ev) > 100 and not unknown and changes == 2 and bad == 0 and back == 0 and contiguous
          and len(blind) == 2 and not hold_bad
          and sd.get("missed", 1) == 0 and fd["events"] == len(ev) and cd[one.bit_length() - 1] == len(ev))
    rec = dict(rate_from=r1, rate_to=rmid, retune_secs=[t[1] - t[0], t[2] - t[1]], events=len(ev),
               base_changes=changes, irregular=bad, seconds_back=back, unknown_bases=unknown,
               gaps_s=gaps, blind_s=[(round(h0, 6), round(h1, 6), round(h1 - h0, 6)) for h0, h1 in blind],
               hold_log=hl, hold_check_bad=hold_bad, index_contiguous=contiguous, fpga=fd, host=sd, counts_delta=cd,
               time_bases={f"{k[0]}:{k[1]}": v for k, v in tb.items()}, ok=ok)
    print(f"retune {r1 / 1e6:g} -> {rmid / 1e6:g} -> {r1 / 1e6:g} MS/s ({t[1] - t[0]:.2f} s, {t[2] - t[1]:.2f} s): "
          f"{len(ev)} events, {changes} time base changes, {bad} irregular, gaps {[round(g, 4) for g in gaps]} s "
          f"(inputs not watched {[round(h1 - h0, 4) for h0, h1 in blind]} s), "
          f"seconds back {back}, unresolvable bases {unknown}, hold check "
          f"{[h[6] for h in hl]}, missed {sd.get('missed')} -> {'OK' if ok else 'FAIL'}",
          flush=True)
    return rec


def pins_check(ttl, n, mask, secs, judged):
    mask &= (1 << n) - 1
    ttl.off()
    collect_raw(ttl, 0.3)
    a = ttl.snapshot()
    lv = [ttl.i("levels")]
    ttl.i("rise", mask)
    ttl.i("fall", mask)
    raw, end = [], time.time() + secs
    while time.time() < end:
        raw += collect_raw(ttl, 0.25)
        lv.append(ttl.i("levels"))
    ttl.off()
    raw += collect_raw(ttl, 0.3)
    ev = parse_events(raw)
    _, _, cd = delta(a, ttl.snapshot())
    quiet = not ev and len(set(x & mask for x in lv)) == 1 and not any(cd[:n])
    print(f"pins 0x{mask:x} for {secs:g} s: {len(ev)} events, levels {sorted({'0x%02x' % x for x in lv})}, "
          f"counter deltas {cd[:n]}" + (f" -> {'OK (quiet)' if quiet else 'FAIL (not quiet)'}" if judged else ""),
          flush=True)
    for e in ev[:20]:
        print(f"   t {e['t']} edges 0x{e['edges']:02x} levels 0x{e['levels']:02x}")
    return dict(mask=mask, secs=secs, events=len(ev), levels=sorted(set(lv)), counts_delta=cd[:n],
                first_events=ev[:50], quiet=quiet, ok=quiet if judged else None)


def pins_prefix(ttl_pins):
    """the inputs' connector from the daemon's ttl_pins= (pmod0 | pmod1
    | none): "PMOD0" / "PMOD1"; a daemon without it (empty): PMOD1."""
    return {"pmod0": "PMOD0", "pmod1": "PMOD1", "": "PMOD1"}.get(ttl_pins or "", "input ")


def active_check(ttl, n, secs, pins="PMOD1"):
    """every input's both edges for secs: which toggled (count moved), one
    line, input i named <pins>_i (pins_prefix())"""
    pre = pins if pins.endswith(" ") else pins + "_"
    full = (1 << n) - 1
    ttl.off()
    collect_raw(ttl, 0.3)
    a = ttl.snapshot()
    lv = [ttl.i("levels")]
    ttl.i("rise", full)
    ttl.i("fall", full)
    raw = collect_raw(ttl, secs)
    lv.append(ttl.i("levels"))
    ttl.off()
    raw += collect_raw(ttl, 0.3)
    _, _, cd = delta(a, ttl.snapshot())
    act = [i for i in range(n) if cd[i] > 0]
    line = "active inputs: " + (", ".join(f"{pre}{i} ({cd[i]} edges, {cd[i] / secs:.3g}/s)" for i in act) if act
                                else f"none (nothing toggled on {pre}0..{n - 1} in {secs:g} s; levels "
                                     f"{sorted({'0x%02x' % x for x in lv})})")
    print(line, flush=True)
    return dict(secs=secs, active=act, mask=sum(1 << i for i in act), edges=cd[:n], levels=sorted(set(lv)),
                events=len(parse_events(raw)), line=line, ok=None)


def drift_check(ttl, tick, beat, one, secs, period_us):
    ttl.off()
    collect_raw(ttl, 0.3)
    ttl.i("test_half_beats", half_beats(period_us, tick, beat))
    ttl.i("test_mask", one)
    ttl.i("rise", one)
    raw = collect_raw(ttl, secs, poll=0.5)
    ttl.off()
    raw += collect_raw(ttl, 0.5)
    allev = parse_events(raw)
    tb, unres = ttl.resolve({(e["session"], e["gen"]) for e in allev})
    ev = [e for e in allev if (e["session"], e["gen"]) in tb]
    nun = len(allev) - len(ev)
    if nun:
        print(f"drift: {nun} of {len(allev)} events in a generation the daemon's table does not list after "
              f"{REREADS} re-reads (unresolvable: {unres}): left out", flush=True)
    if len({(e["session"], e["gen"]) for e in ev}) > 1:
        print("drift: the time base changed during the run (a time load): not measured", flush=True)
        return dict(events=len(ev), unresolvable_events=nun, unresolvable_bases=unres, ok=None)
    if len(ev) < 10:
        print(f"drift: only {len(ev)} events with a known time base", flush=True)
        return dict(events=len(ev), unresolvable_events=nun, unresolvable_bases=unres, ok=None)
    rate = tb[(ev[0]["session"], ev[0]["gen"])][0]
    td = [(e["t"] - ev[0]["t"]) / rate for e in ev]
    th = [(e["host_ns"] - ev[0]["host_ns"]) / 1e9 for e in ev]
    _, b, se, res = linfit(td, th)
    ru = [r * 1e6 for r in res]
    blk = {}
    for x, y, r in zip(td, th, res):          # lower envelope: the earliest arrival per 10 s
        k = int(x // 10)
        if k not in blk or r < blk[k][2]:
            blk[k] = (x, y, r)
    env = linfit([v[0] for v in blk.values()], [v[1] for v in blk.values()]) if len(blk) >= 3 else None
    rec = dict(secs=secs, period_us=period_us, events=len(ev), unresolvable_events=nun,
               unresolvable_bases=unres, host_per_device_minus_1_ppm=(b - 1) * 1e6,
               se_ppm=se * 1e6, envelope_ppm=(env[1] - 1) * 1e6 if env else None,
               residual_us=dict(stdev=statistics.pstdev(ru), p50=pct(ru, 50), p99=pct(ru, 99), max=max(ru)),
               note="(host CLOCK_REALTIME / board sample clock) - 1; > 0: the host clock runs fast", ok=None)
    print(f"drift {secs:g} s, {len(ev)} events: host/board - 1 = {rec['host_per_device_minus_1_ppm']:.4f} "
          f"+- {rec['se_ppm']:.4f} ppm (envelope {rec['envelope_ppm']}), residual stdev "
          f"{rec['residual_us']['stdev']:.1f} us, p99 {rec['residual_us']['p99']:.1f} us", flush=True)
    return rec


def wakeup_check(ttl, tick, beat, one, nev, period_us=10000.0):
    ttl.off()
    collect_raw(ttl, 0.3)
    ttl.i("test_half_beats", half_beats(period_us, tick, beat))
    ttl.i("test_mask", one)
    ttl.i("rise", one)
    time.sleep(0.05)
    collect_raw(ttl, 0.05)
    d, end = [], time.time() + nev * period_us * 2e-6 + 5
    while len(d) < nev and time.time() < end:
        r = ttl.raw(1.0)
        t_app = time.time_ns()
        recs = [x for x in r.split(";") if x]
        if len(recs) == 1:                  # a lone event the read waited for
            d.append((t_app - int(recs[0].split(",")[4])) / 1e3)
    ttl.tree.access_double(T + "wait_timeout").set(0.0)
    ttl.off()
    collect_raw(ttl, 0.3)
    if not d:
        print("wakeup: no read returned a lone event (the events came in batches)", flush=True)
        return dict(n=0, ok=None)
    rec = dict(n=len(d), app_minus_poll_us=dict(min=min(d), p50=pct(d, 50), p90=pct(d, 90), p99=pct(d, 99),
                                                  max=max(d)), ok=None)
    print(f"wakeup: a blocking read returns after the poll stamp: {rec['app_minus_poll_us']} us", flush=True)
    return rec


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--addr", required=True)
    ap.add_argument("--channels", type=int, default=1)
    ap.add_argument("--args", default="", help="more device args (k=v,...)")
    ap.add_argument("--rate", type=float, help="set this rate first (RX and TX)")
    ap.add_argument("--inputs", type=lambda x: "auto" if x == "auto" else int(x, 0), default="auto",
                    help="test-generator inputs (mask), or auto (default): first every input's edges enabled "
                         "and the ones that toggled reported (the input pins driven from outside), then "
                         "the generator on every other input (all eight PMOD0 inputs when nothing toggled)")
    ap.add_argument("--active-secs", type=float, help="length of the active-inputs watch (default 1 s, "
                    "3 s with --inputs auto; 0: none)")
    ap.add_argument("--period-us", type=float, default=100.0, help="test square-wave period")
    ap.add_argument("--secs", type=float, default=3.0, help="length of each generator / stream run")
    ap.add_argument("--stream", default="", help="rx, tx or rx,tx: the generator check during that stream")
    ap.add_argument("--storm", action="store_true", help="overflow the event FIFO on purpose")
    ap.add_argument("--retune", type=float, help="retune to this rate and back during the generator")
    ap.add_argument("--pins-quiet", type=lambda x: int(x, 0), default=0, help="real inputs, nothing wired: judged")
    ap.add_argument("--pins", type=lambda x: int(x, 0), default=0, help="real inputs to watch: reported")
    ap.add_argument("--pin-secs", type=float, default=10.0)
    ap.add_argument("--drift", type=float, default=0.0, help="seconds of drift measurement")
    ap.add_argument("--drift-period-us", type=float, default=20000.0)
    ap.add_argument("--wakeup", type=int, default=0, help="blocking reads to time")
    ap.add_argument("--all", action="store_true", help="rx,tx streams, storm, a retune to the first rate "
                    "the daemon lists as reachable by a retune (get_ttl retune_rates; none: NOT RUN) and "
                    "back, pins-quiet 0xff, drift 60 s, wakeup 200")
    ap.add_argument("--json")
    ap.add_argument("--raw-dump", metavar="DIR", help="per check: raw event strings, daemon reads before/after, "
                    "and the module's raw packet dump (UHD_RFSOC_TTL_DUMP=DIR/ttl_dump.bin) decoded")
    a = ap.parse_args()
    a.auto = a.inputs == "auto"
    if a.auto:
        a.inputs = 0xFF                     # narrowed in run() to the inputs that did not toggle
    if a.active_secs is None:
        a.active_secs = 3.0 if a.auto else 1.0
    if a.all:
        a.stream = a.stream or "rx,tx"
        a.storm = True
        a.pins_quiet = a.pins_quiet or 0xFF
        a.drift = a.drift or 60.0
        a.wakeup = a.wakeup or 200
    out = dict(checks={})
    ok = True
    try:
        ok = run(a, out)
    except Exception as e:                  # before or around the checks: still a FAIL line and the JSON
        import traceback
        print(f"FAIL: {e!r}", flush=True)
        out["error"], out["traceback"] = repr(e), traceback.format_exc()
        ok = False
    out["ok"] = bool(ok)
    if a.json:
        with open(a.json, "w") as f:
            json.dump(out, f, indent=1, default=str)
    nj = [k for k in ("retune",) if k in out["checks"] and out["checks"][k].get("ok") is None]
    print(("PASS" if ok else "FAIL") + (f" (NOT RUN: {', '.join(nj)} -- the hold was not exercised)" if nj else ""))
    return 0 if ok else 1


def run(a, out):
    import os
    sys.setswitchinterval(0.0005)           # a stream thread gets the GIL back quickly
    dump_path = None
    if a.raw_dump:
        os.makedirs(a.raw_dump, exist_ok=True)
        dump_path = os.path.join(a.raw_dump, "ttl_dump.bin")
        open(dump_path, "wb").close()
        os.environ["UHD_RFSOC_TTL_DUMP"] = dump_path   # read by the module at make()
    import uhd
    extra = ("," + a.args) if a.args else ""
    usrp = uhd.usrp.MultiUSRP(f"type=rfsoc,addr={a.addr},channels={a.channels}{extra}")
    nch = a.channels
    if a.rate:
        for c in range(nch):
            usrp.set_rx_rate(a.rate, c)
            usrp.set_tx_rate(a.rate, c)
    tree = usrp.get_tree()
    if not tree.exists(T + "num_inputs"):
        print("FAIL: no TTL inputs (info ttl=0: not a TTL build; or a daemon of TTL revision 0/1, without "
              "ttl_carrier=status; or the status service did not start -- see the log)")
        out["error"] = "no TTL inputs"
        return False
    ttl = Ttl(usrp)
    a.n = n = ttl.i("num_inputs")
    tick, rate = usrp.get_master_clock_rate(), usrp.get_rx_rate(0)
    st = kv(ttl.s("fpga_status"))
    beat = int(st["beat_ticks"])
    pins = pins_prefix(st.get("ttl_pins", ""))
    where = f"{pins}0..{n - 1}" if pins.endswith(" ") else f"{pins}_0..{n - 1}"
    if a.all and a.retune is None:
        rr = [float(x) for x in st.get("retune_rates", "").split(",") if x]
        if rr:
            a.retune = rr[0]
        else:
            print("retune: the daemon lists no rate it reaches by a retune (get_ttl retune_rates is empty): "
                  "NOT RUN", flush=True)
            out["checks"]["retune"] = dict(ok=None, not_run="no retune rate")
    a.inputs &= (1 << n) - 1
    one = a.inputs & -a.inputs
    out.update(channels=nch, rate=rate, tick_rate=tick, beat_ticks=beat, inputs=n, fpga_status=st,
               stats_start=kv(ttl.s("stats")), time_source=usrp.get_time_source(0))
    print(f"{n} TTL inputs on {where}, {nch} ch at {rate / 1e6:g} MS/s, tick rate {tick / 1e6:g} MHz, beat {beat} ticks, "
          f"session {st.get('session')}, TTL status packets to {st.get('dst')}", flush=True)
    s0 = kv(ttl.s("stats"))
    print(f"   at the subscribe: the FPGA had discarded {s0.get('fpga_discarded_at_subscribe', '?')} event(s) "
          f"(not subscribed: not lost in transit); status queue {s0.get('queue', '?')}, async port "
          f"{s0.get('async_port', '?')}", flush=True)
    ok = True

    def check(name, fn, judged=True):
        """one check: its record, a FAIL line on any exception, --raw-dump"""
        nonlocal ok
        dump = None
        if a.raw_dump:
            dump = dict(before=ttl.daemon_reads(), raw=[])
            ttl.sink = dump["raw"]
        snap0 = ttl.snapshot()
        off0 = os.path.getsize(dump_path) if dump_path else 0
        try:
            r = fn()
        except Exception as e:
            import traceback
            print(f"{name}: FAIL (exception {e!r})", flush=True)
            r = dict(ok=False, error=repr(e), traceback=traceback.format_exc())
        finally:
            ttl.sink = None
            try:                            # the chain after every check (quiet: the check drained)
                collect_raw(ttl, 0.2)
                snap1 = ttl.snapshot()      # reading stats flushes the module's dump
                dd = None
                if dump_path:
                    pk, _ = read_dump(dump_path, off0)
                    dd = decode_dump(pk)
                c = chain(snap0, snap1, name, dd)
            except Exception as e:
                c = dict(ok=False, error=repr(e))
                print(f"   chain {name}: FAIL (exception {e!r})", flush=True)
            r["chain"] = c
            if judged and c.get("ok") is False:
                r["ok"] = False
            if dump is not None:
                try:
                    dump["after"] = ttl.daemon_reads()
                except Exception as e:
                    dump["after"] = repr(e)
                with open(os.path.join(a.raw_dump, f"{name}.json"), "w") as f:
                    json.dump(dump, f, indent=1)
        out["checks"][name] = r
        if judged and r.get("ok") is False:
            ok = False
        return r

    try:
        if a.active_secs > 0:
            check("active", lambda: active_check(ttl, n, a.active_secs, pins), judged=False)
        if a.auto:                          # the generator on every input that carries nothing of its own
            act = out["checks"].get("active", {}).get("mask", 0) & a.inputs
            a.inputs = (a.inputs & ~act) or a.inputs
            one = a.inputs & -a.inputs
            print(f"generator inputs (auto): 0x{a.inputs:02x}" + (f" (not 0x{act:02x}: they toggled on their own)"
                                                                   if act else ""), flush=True)
        check("gen", lambda: gen_check(gen_run(ttl, tick, beat, a.period_us, a.inputs, a.secs), tick, n, "gen"))
        for kind in [k for k in a.stream.split(",") if k]:
            check(kind, lambda: stream_check(usrp, ttl, tick, beat, nch, rate, kind, a))
        if a.storm:
            check("storm", lambda: storm_check(ttl, one))
        if a.pins_quiet:
            check("pins_quiet", lambda: pins_check(ttl, n, a.pins_quiet, a.pin_secs, True))
        if a.pins:
            check("pins", lambda: pins_check(ttl, n, a.pins, a.pin_secs, False), judged=False)
        if a.wakeup:
            check("wakeup", lambda: wakeup_check(ttl, tick, beat, one, a.wakeup), judged=False)
        if a.drift:
            check("drift", lambda: drift_check(ttl, tick, beat, one, a.drift, a.drift_period_us), judged=False)
        if a.retune:                         # last: a retune stops streaming and changes the tick rate
            check("retune", lambda: retune_check(usrp, ttl, beat, nch, a.inputs, a.retune))
    finally:
        ttl.off()
    out["stats_end"] = kv(ttl.s("stats"))
    return ok


if __name__ == "__main__":
    sys.exit(main())
