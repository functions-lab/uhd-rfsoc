"""TTL event inputs (TTL revision 2) without a board: the
control commands (set_ttl, set_ttl_test, set_ttl_gap, get_ttl,
ttl_subscribe status, info ttl= / ttl_carrier=) and their register writes,
through eth100g.Eth100G against models of udp_streamer's TTL register file
and udp_player's status destination; the one-destination-per-claim rule
with stream_setup_tx; the release and reload rules; the register addresses
against the RTL headers. The events themselves never pass through the
daemon: the FPGA sends them in TTL status packets on the 100G link
(tb_ttl.sv, tb_udp_player.sv)."""
import os
import re
import sys
import unittest
from types import SimpleNamespace

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
sys.path.insert(0, HERE)
import eth100g  # noqa: E402
from backend import BackendError  # noqa: E402
from protocol import ControlCore, Session  # noqa: E402
from test_protocol import FakeBackend, core, kv  # noqa: E402

RTL = os.path.join(HERE, "..", "..", "..", "fpga", "ip", "src", "uhd_ip", "src", "udp_streamer.v")
PLY_RTL = os.path.join(HERE, "..", "..", "..", "fpga", "ip", "src", "uhd_ip", "src", "udp_player.v")


class StreamerRegs:
    """udp_streamer's AXI-Lite file as far as the daemon's TTL code uses it:
    the reset values and write rules of the RTL (masks cut to N, HALF 0 -> 1,
    GAP below gap_floor -> gap_floor (640; 8 on an earlier image),
    TTL_SEND set only with its key; revision 1: GAP 0 -> 1
    and 0xC4 the event frames' port), the read-only status registers
    settable by the test; STREAM_CMD busy for `cmd_busy` reads after a
    write (a write while busy is ignored, as in the RTL)."""

    BEAT = 4

    def __init__(self, n=8, rev=2):
        self.n, self.rev = n, rev
        self.cmd_busy, self._busy = 0, 0
        self.cmds_lost = 0
        self.log = []                      # (offset, value) of every write
        self.ro = {}
        self.hold_works = True             # False: TTL_HOLD never takes effect
        self.stale_held = 0                # reads of HELD = 1 left over from a failed release
        self.gap_floor = 640               # TTL_GAP clamp of the RTL (an earlier image: 8)
        # timed TTL outputs (page 1, FEATURES [4]): opt-in. out_n = 0: an
        # image without them, whose page 1 ALIASES page 0 (every access to
        # 0x100.. is recorded in page1_aliased and goes to off & 0xFF)
        self.out_n, self.out_rev, self.out_d_out, self.out_depth = 0, 2, 2, 512
        self.out_r_lag = 0                 # accesses for which the writer still shows the old r
        self.out_purge_lag = 0             # revision 2: accesses a purge reads busy (0: done at once)
        # pins read back with OE 0: an undriven ZCU216 PMOD1 pin reads high
        # (out_ext); out_ext_toggle: bits something outside toggles at every
        # read of TTL_OUT_SET (a signal on the pin)
        self.out_ext = 0xFF
        self.out_ext_toggle = 0
        self.page1_aliased = []
        self.reset()

    def reset(self):
        """The FPGA configured: registers, the time base generation (1: the
        adc_clk reset has ended)."""
        e = eth100g
        self.r = {e.STR_TTL_RISE: 0, e.STR_TTL_FALL: 0, e.STR_TTL_TEST: 0,
                  e.STR_TTL_TEST_HALF: 1, e.STR_TTL_GAP: 1024, e.STR_TTL_SEND: 0,
                  e.STR_TTL_SESSION: 0, e.STR_TTL_HOLD: 0}
        self.tbgen, self.holds, self.time = 1, 0, 0
        self._out_reset()
        if getattr(self, "ply", None) is not None:
            self.ply.__init__()            # the player is configured with it

    # -- page 1, the timed TTL outputs ------------------------------------------
    def _out_reset(self):
        """Power-up: levels 0, OE 0, empty queue, counters 0, f = 0, the
        writer's r = the adc side's."""
        self.out_oe = self.out_levels = self.out_mode = self.out_flag = 0
        self.out_t = [0, 0]                # staged T lo, hi
        self.out_fifo = []                 # (T, mask, value, f, r)
        self.out_f, self.out_prev_t, self.out_last_beat = 0, None, None
        self.out_c = dict(executed=0, late=0, seq_err=0, full=0, flushed=0, pushed=0, busy=0)
        self.out_last = 0
        self.r_wr = self._r_seen = self.r_adc()
        self._r_lag_left = 0
        # revision 2: no tags; a purge discards everything queued
        self.out_purges = 0
        self._purge_adc = False            # the adc side blocked: all queued is discarded
        self._busy_left = 0                # accesses the writer still reads busy (a purge)

    def r_adc(self):
        """The adc side's time-base change count: every time base generation
        and every hold begun (mod 16; revision 2: mod 256)."""
        return (self.tbgen + self.holds) & (0xFF if self.out_rev >= 2 else 0xF)

    def out_busy(self):
        """Revision 2: the writer side in a purge (PUSHes refused, BUSY)."""
        return self.out_rev >= 2 and self._busy_left > 0

    def _purge_start(self):
        """Revision 2: the writer side starts a purge (a FLUSH, or seeing a
        change of the adc side): busy for out_purge_lag accesses."""
        self._purge_adc = True
        self._busy_left = self.out_purge_lag
        if not self._busy_left:
            self._purge_done()

    def _purge_done(self):
        while self.out_fifo:
            self.out_fifo.pop(0)
            self.out_c["flushed"] += 1
        self._purge_adc, self.out_prev_t = False, None
        self.out_purges = (self.out_purges + 1) & 0xFF

    def _out_sync(self):
        """The writer side catches up with r (after out_r_lag accesses); its
        previous-T check starts again at a change. Revision 2: the adc side
        discards everything from the change on (pushes the writer takes before
        it sees the change included); the writer, once it sees it, runs a
        purge."""
        ra = self.r_adc()
        if ra != self._r_seen:
            self._r_seen, self._r_lag_left = ra, self.out_r_lag
            if self.out_rev >= 2:
                self._purge_adc = True
        if self.r_wr != ra:
            if self._r_lag_left > 0:
                self._r_lag_left -= 1
            else:
                self.r_wr, self.out_prev_t = ra, None
                if self.out_rev >= 2:
                    self._purge_start()
                    return
        if self._busy_left > 0:
            self._busy_left -= 1
            if not self._busy_left:
                self._purge_done()

    def out_elapse(self, s):
        """Time passes (TtlOut's sleep): any wait is longer
        than one status snapshot, so the writer has seen every change of the
        adc side (its view no longer lags; a purge still takes its accesses)."""
        if s > 0:
            self._r_lag_left = 0

    def _out_held(self):
        return bool(self.r[eth100g.STR_TTL_HOLD] & 1) if self.n else False

    def _out_stale(self, ev):
        if self.out_rev >= 2:
            return self._purge_adc
        return ev[4] != self.r_adc() or ev[3] != self.out_f

    def out_drain(self):
        """The head discards events queued before a time base change or a
        flush (within a few cycles; revision 1: not while held)."""
        while self.out_fifo and (self.out_rev >= 2 or not self._out_held()) and self._out_stale(self.out_fifo[0]):
            self.out_fifo.pop(0)
            self.out_c["flushed"] += 1

    def out_step(self, now=None):
        """The adc side at device time `now` (default the timekeeper): the
        head executes when its beat begins, is late when it has begun."""
        now = self.time if now is None else now
        nb = now // self.BEAT
        self.out_drain()
        while self.out_fifo and not self._out_held():
            ev = self.out_fifo[0]
            if self._out_stale(ev):
                self.out_drain()
                continue
            tb = ev[0] // self.BEAT
            late = tb < nb or (self.out_last_beat is not None and tb <= self.out_last_beat)
            if not late and tb > nb:
                break
            self.out_fifo.pop(0)
            if late:
                self.out_c["late"] += 1
                self.out_flag = 1
                if not self.out_mode:
                    continue
            self.out_levels = (self.out_levels & ~ev[1]) | (ev[2] & ev[1])
            self.out_c["executed"] += 1
            self.out_last, self.out_last_beat = ev[0], max(tb, nb)

    def _out_read(self, off):
        e = eth100g
        self._out_sync()
        self.out_drain()
        full = (1 << self.out_n) - 1
        if off == e.STR_TTL_OUT_INFO:
            return self.out_n | (self.out_rev << 4) | (self.out_d_out << 8) | (self.out_depth << 16)
        if off == e.STR_TTL_OUT_OE:
            return self.out_oe
        if off == e.STR_TTL_OUT_SET:
            self.out_ext ^= self.out_ext_toggle
            pins = (self.out_levels & self.out_oe) | (self.out_ext & ~self.out_oe & full)
            return self.out_levels | (self.out_oe << 8) | (pins << 16)
        if off == e.STR_TTL_OUT_CTRL:
            return self.out_mode | (self.out_flag << 16) | (int(self.out_busy()) << 17)
        if off in (e.STR_TTL_OUT_T_LO, e.STR_TTL_OUT_T_HI):
            return self.out_t[off == e.STR_TTL_OUT_T_HI]
        if off == e.STR_TTL_OUT_QUEUED:
            return len(self.out_fifo)
        names = {e.STR_TTL_OUT_EXECUTED: "executed", e.STR_TTL_OUT_LATE: "late",
                 e.STR_TTL_OUT_SEQ_ERR: "seq_err", e.STR_TTL_OUT_FULL: "full",
                 e.STR_TTL_OUT_FLUSHED: "flushed", e.STR_TTL_OUT_PUSHED: "pushed"}
        if self.out_rev >= 2:
            names[e.STR_TTL_OUT_BUSY] = "busy"
        if off in names:
            return self.out_c[names[off]] & 0xFFFFFFFF
        if off == e.STR_TTL_OUT_LAST_LO:
            self._last_hi = self.out_last >> 32
            return self.out_last & 0xFFFFFFFF
        if off == e.STR_TTL_OUT_LAST_HI:
            return getattr(self, "_last_hi", 0)
        if off == e.STR_TTL_OUT_EPOCH:
            v = ((self.r_wr & 0xF) << 8) | (self.out_f & 0xF)
            if self.out_rev >= 2:
                v |= (self.out_purges << 16) | (int(self.out_busy()) << 24)
            return v
        return 0

    def _out_write(self, off, v):
        e = eth100g
        self._out_sync()
        full = (1 << self.out_n) - 1
        if off == e.STR_TTL_OUT_OE:
            self.out_oe = v & full
        elif off == e.STR_TTL_OUT_SET:
            m = v & full
            self.out_levels = (self.out_levels & ~m) | ((v >> 8) & m)
        elif off == e.STR_TTL_OUT_CTRL:
            self.out_mode = v & 1
            if v & e.TTL_OUT_CLEAR:
                self.out_c = {k: 0 for k in self.out_c}
                self.out_flag = 0
            if v & e.TTL_OUT_FLUSH and self.out_rev >= 2:
                if not self.out_busy():        # a FLUSH during a purge adds nothing
                    self.out_f = (self.out_f + 1) & 0xF
                    self._purge_start()
            elif v & e.TTL_OUT_FLUSH:
                self.out_f = (self.out_f + 1) & 0xF
                self.out_prev_t = None
                self.out_drain()
        elif off in (e.STR_TTL_OUT_T_LO, e.STR_TTL_OUT_T_HI):
            self.out_t[off == e.STR_TTL_OUT_T_HI] = v & 0xFFFFFFFF
        elif off == e.STR_TTL_OUT_PUSH:
            t = (self.out_t[1] << 32) | self.out_t[0]
            b = self.BEAT
            if self.out_busy():
                self.out_c["busy"] += 1
            elif self.out_rev >= 2 and (t >= 1 << 63 or (self.out_prev_t is not None
                                                         and t // b <= self.out_prev_t // b)):
                self.out_c["seq_err"] += 1         # revision 2: one event per beat, T < 2^63
            elif self.out_prev_t is not None and t < self.out_prev_t:
                self.out_c["seq_err"] += 1
            elif len(self.out_fifo) >= self.out_depth:
                self.out_c["full"] += 1
            else:
                self.out_fifo.append((t, v & full, (v >> 8) & full, self.out_f, self.r_wr))
                self.out_c["pushed"] += 1
                self.out_prev_t = t

    def read(self, off):
        e = eth100g
        if off >= 0x100:
            if not self.out_n:
                self.page1_aliased.append(("r", off))
                return self.read(off & 0xFF)
            return self.ro[off] if off in self.ro else self._out_read(off)
        if off == e.STR_FEATURES:
            return (2 if self.n else 0) | (16 if self.out_n else 0)
        if off == e.STR_TTL_INFO:
            return (512 << 16) | (6 << 8) | (self.rev << 4) | self.n if self.n else 0
        if off in self.ro:
            return self.ro[off]
        if not self.n and off >= e.STR_TTL_INFO:
            return 0
        if off == e.STR_TTL_HOLD:
            on = self.r[e.STR_TTL_HOLD] & 1
            held = on if self.hold_works else 0
            if self.stale_held:
                self.stale_held -= 1
                held = 1
            return on | (held << 1) | (self.holds << 8)
        if off == e.STR_TTL_TBGEN:
            return self.tbgen
        if off == e.STR_TIME_CTRL:
            return 0                       # busy: crossings are instant here
        if off == e.STR_STREAM_CMD:
            if self._busy:
                self._busy -= 1
                return 1
            return 0
        if self.rev >= 2 and off in (0xB4, 0xB8, 0xBC, 0xC0):
            return 0                       # revision 1's frame count and destination
        if off == e.STR_TTL_SEND and self.rev >= 2:
            return self.r[off] & 1
        if off == e.STR_TIME_NOW_LO:
            return self.time & 0xFFFFFFFF  # the timekeeper does not run here
        if off == e.STR_TIME_NOW_HI:
            return self.time >> 32
        return self.r.get(off, 0)

    def write(self, off, v):
        e = eth100g
        if off >= 0x100:
            if not self.out_n:
                self.page1_aliased.append(("w", off, v))
                return self.write(off & 0xFF, v)
            self.log.append((off, v))
            self._out_write(off, v)
            return
        self.log.append((off, v))
        mask = (1 << self.n) - 1
        if off in (e.STR_TTL_RISE, e.STR_TTL_FALL, e.STR_TTL_TEST):
            v &= mask
        elif off == e.STR_TTL_TEST_HALF or (off == e.STR_TTL_GAP and self.rev < 2):
            v = v or 1
        elif off == e.STR_TTL_GAP:
            v = max(v & 0xFFFF, self.gap_floor)
        elif off == e.STR_TTL_SEND and self.rev >= 2:
            v = int((v >> 16) == 0x5E4D and bool(v & 1))
        elif off == e.STR_STREAM_CMD:
            if self._busy:
                self.cmds_lost += 1        # ignored by the RTL
                return
            self._busy = self.cmd_busy
            self.r[e.STR_CMDS] = self.r.get(e.STR_CMDS, 0) + 1
        elif off == e.STR_TTL_HOLD and self.n:
            v &= 1
            if v and not self.r[e.STR_TTL_HOLD] & 1:
                self.holds = (self.holds + 1) & 0xFF
        elif off == e.STR_TIME_CTRL:
            # the RTL loads TIME_SET aligned down to a beat (stub_hw's: 4 ticks)
            tset = (self.r.get(e.STR_TIME_SET_HI, 0) << 32) | self.r.get(e.STR_TIME_SET_LO, 0)
            tset -= tset % self.BEAT
            if v & 1:
                self.time, self.tbgen = tset, self.tbgen + 1
        self.r[off] = v


class PlayerRegs:
    """udp_player's status destination as the daemon's TTL code uses it
    (revision 2): HOST_MAC / HOST_IP written alone change nothing; the
    ASYNC_PORT write commits the three as one unit, CTRL [4]
    reads busy for `commit_busy` reads after it; the TTL counters (RO,
    settable by the test). `committed` = what the status packets use."""

    def __init__(self):
        e = eth100g
        self.log = []
        self.ro = {}
        self.commit_busy, self._busy = 0, 0
        self.r = {e.PLY_HOST_MAC_LO: 0xFFFFFFFF, e.PLY_HOST_MAC_HI: 0xFFFF,
                  e.PLY_HOST_IP: 0xC0A80501, e.PLY_ASYNC_PORT: 49826, e.PLY_CTRL: 0}
        self.committed = self._dst()
        self.commits = []
        self.ctrl_writes = []              # every CTRL value written (H2)

    def _dst(self):
        e = eth100g
        return (self.r[e.PLY_HOST_MAC_LO], self.r[e.PLY_HOST_MAC_HI], self.r[e.PLY_HOST_IP],
                self.r[e.PLY_ASYNC_PORT])

    def read(self, off):
        e = eth100g
        if off in self.ro:
            return self.ro[off]
        if off == e.PLY_CTRL:
            busy = 1 if self._busy else 0
            if self._busy:
                self._busy -= 1
            return (self.r[off] & 3) | (busy << 4)
        return self.r.get(off, 0)

    def write(self, off, v):
        e = eth100g
        self.log.append((off, v))
        # the ASYNC_PORT write is the only commit, CTRL [4] is read-only
        # busy (writes of [4] ignored; the daemon never writes it)
        commit = off == e.PLY_ASYNC_PORT
        if off == e.PLY_ASYNC_PORT:
            v &= 0xFFFF
        if off == e.PLY_CTRL:
            self.ctrl_writes.append(v)
            v &= 0xF
        self.r[off] = v
        if commit:
            self.committed = self._dst()
            self.commits.append(self.committed)
            self._busy = self.commit_busy


def make_eth(n=8, rev=2, out=0):
    regs = StreamerRegs(n, rev)
    regs.out_n = out
    ply = PlayerRegs()
    regs.ply = ply
    other = StreamerRegs(0)
    ip_dict = {f"eth100g/{name}": dict(phys_addr=addr, addr_range=0x10000)
               for name, addr in (eth100g.STREAMER, eth100g.PLAYER, eth100g.CMAC_GPIO, eth100g.CMAC_FREQ)}
    eth = eth100g.Eth100G(ip_dict=ip_dict, check_ids=False,
                          mmio_factory=lambda base, rng: (regs if base == eth100g.STREAMER[1] else
                                                          ply if base == eth100g.PLAYER[1] else other))
    return eth, regs


class TtlBackend(FakeBackend):
    """FakeBackend with HwBackend's TTL register side (hw_backend.py)."""

    def __init__(self, n=8, out=0, pins=None, keep=False, board="zcu216", out_tick_rate=None, **kw):
        # pins: accepted for older callers (host/tools/ttl_out_check.py); no effect
        super().__init__(**kw)
        self.eth, self.regs = make_eth(n, out=out)
        self._ttl_n = self.eth.ttl_info()[0]
        # as HwBackend._ttl_bring_up / _ttl_out_bring_up do it
        from ttl_out import TtlOut, input_pins, no_outputs_note
        self._ttl_pins = input_pins(self._ttl_n, board)
        self.msgs = []
        info = self.eth.ttl_out_info()
        self.keep_ttl_out = keep
        if info[0]:
            self._tout = TtlOut(self.eth, self._lock, lambda: self.beat_slots * self.ticks_per_slot,
                                self.msgs.append, info, keep=keep,
                                tick_rate=(lambda: out_tick_rate) if out_tick_rate else None)
            self._tout.release("bring-up")
        else:
            self._tout_note = no_outputs_note(board, info[1])

    def _ttl_hw_write(self, cfg):
        self.eth.ttl_write(cfg["rise"], cfg["fall"], cfg["test"], cfg["test_half"], cfg["gap"], cfg["dst"])

    def _ttl_hw_read(self):
        st = self.eth.ttl_state(self.ttl_n)
        st.update(n=self.ttl_n, per_frame=6, depth=512, beat_ticks=self.beat_slots * self.ticks_per_slot)
        return st


def ttl_core(n=8, **kw):
    be = TtlBackend(n, **kw)
    c = ControlCore(be, serial="FAKE-1", name="zcu216", data_ip="192.0.2.2",
                    data_mac="02:00:00:00:00:01")
    return be, c, Session("198.51.100.7:40000", "192.0.2.1")


class Registers(unittest.TestCase):
    def test_addresses_match_the_rtl_header(self):
        """Every STR_TTL_* offset is the one udp_streamer.v's header gives."""
        with open(RTL) as f:
            hdr = f.read().split("`timescale")[0]
        names = {"TTL_INFO": "STR_TTL_INFO", "TTL_RISE": "STR_TTL_RISE", "TTL_FALL": "STR_TTL_FALL",
                 "TTL_TEST": "STR_TTL_TEST", "TTL_TEST_HALF": "STR_TTL_TEST_HALF",
                 "TTL_LEVELS": "STR_TTL_LEVELS", "TTL_EVENTS": "STR_TTL_EVENTS",
                 "TTL_DROPS": "STR_TTL_DROPS", "TTL_SEND": "STR_TTL_SEND",
                 "TTL_GAP": "STR_TTL_GAP", "TTL_SESSION": "STR_TTL_SESSION",
                 "TTL_HOLD": "STR_TTL_HOLD", "TTL_TBGEN": "STR_TTL_TBGEN"}
        for rtl, py in names.items():
            m = re.search(r"0x([0-9A-F]{2}) %s\b" % rtl, hdr)
            self.assertIsNotNone(m, rtl)
            self.assertEqual(int(m.group(1), 16), getattr(eth100g, py), rtl)
        m = re.search(r"0x([0-9A-F]{2}) \+ 4i TTL_COUNT", hdr)
        self.assertEqual(int(m.group(1), 16), eth100g.STR_TTL_COUNT0)
        self.assertIn("[1] TTL event inputs", hdr)
        self.assertEqual(eth100g.STR_FEATURE_TTL, 1 << 1)
        # TTL_SEND's key, the gap floor, STREAM_CMD busy
        self.assertIn("with the key 0x5E4D in [31:16]", hdr)
        self.assertEqual(eth100g.TTL_SEND_KEY, 0x5E4D << 16)
        self.assertIn("below 640 count as 640, the floor", hdr)
        self.assertEqual(eth100g.TTL_GAP_MIN, 640)
        self.assertRegex(hdr, r"0x08 STREAM_CMD[^\n]*\n(//[^\n]*\n)*//[^\n]*R \[0\][^\n]*busy")

    def test_player_addresses_match_the_rtl_header(self):
        with open(PLY_RTL) as f:
            hdr = f.read().split("`timescale")[0]
        for rtl, py in (("TTL_PKTS", "PLY_TTL_PKTS"), ("TTL_DISCARDED", "PLY_TTL_DISCARDED"),
                        ("TTL_EPOCH", "PLY_TTL_EPOCH")):
            m = re.search(r"0x([0-9A-F]{2}) %s\b" % rtl, hdr)
            self.assertIsNotNone(m, rtl)
            self.assertEqual(int(m.group(1), 16), getattr(eth100g, py), rtl)
        # R3: the ASYNC_PORT write is the only commit; CTRL [4] is read-only busy
        self.assertIn("0x24 ASYNC_PORT (49826): the write commits the destination", hdr)
        self.assertIn("committed by the write to ASYNC_PORT (the only commit)", hdr)
        self.assertRegex(hdr, r"\[4\] R: a destination commit")
        self.assertIn("Writes of [4] are\n//                             ignored", hdr)
        self.assertEqual(eth100g.PLY_CTRL_DST_COMMIT, 1 << 4)
        self.assertIn("0x70 status_pkts sent (TTL", hdr)

    def test_info_without_ttl(self):
        eth, _ = make_eth(0)
        self.assertEqual(eth.ttl_info(), (0, 0, 0))
        eth, _ = make_eth(8)
        self.assertEqual(eth.ttl_info(), (8, 6, 512))
        with open(RTL) as f:
            self.assertIn("2 = (this core)", f.read().split("`timescale")[0])
        self.assertEqual(eth100g.TTL_REVISION, 2)

    def test_older_revision_is_no_ttl(self):
        """A TTL build from before the hold and the time base generation
        (revision 0), or one whose events travel in the streamer's own event
        frames (revision 1): this daemon does not use its inputs (info
        ttl=0, a warning saying why), and writes nothing."""
        import threading
        from hw_backend import HwBackend
        for rev, why in ((0, "time base generation"), (1, "the events in TTL status packets")):
            eth, regs = make_eth(8, rev=rev)
            self.assertEqual(eth.ttl_info(), (0, 0, 0))
            self.assertTrue(eth.ttl_present())
            hb = HwBackend.__new__(HwBackend)
            hb._lock = threading.RLock()
            hb.eth = eth
            hb.board = SimpleNamespace(prefix="zcu216")
            msgs = []
            hb._ttl_bring_up(msgs.append)
            self.assertEqual(hb.ttl_n, 0)
            self.assertIn("revision %d" % rev, msgs[-1])
            self.assertIn(why, msgs[-1])
            self.assertFalse(regs.log)
            self.assertFalse(regs.ply.log)


class HoldRegister(unittest.TestCase):
    def test_stale_held_is_not_a_confirmation(self):
        """B6: after a release that did not take effect, HELD still reads 1;
        the next hold must not take that as its confirmation."""
        eth, regs = make_eth(8)
        regs.stale_held = 10 ** 9              # the converter clock stopped: never clears
        with self.assertRaises(RuntimeError):
            eth.ttl_hold(True, timeout_s=0.005)
        regs.stale_held = 3                    # clears after 3 reads
        h0 = regs.holds
        self.assertEqual(eth.ttl_hold(True), (h0 + 1) & 0xFF)

    def test_refused_hold_is_written_off(self):
        eth, regs = make_eth(8)
        regs.hold_works = False
        with self.assertRaises(RuntimeError):
            eth.ttl_hold(True, timeout_s=0.005)
        self.assertEqual(regs.r[eth100g.STR_TTL_HOLD] & 1, 0)


class HwBackendRegisters(unittest.TestCase):
    def test_no_load_attach_quiets_the_inputs(self):
        """B7: --no-load attaches to a used FPGA; before the bring-up touches
        any clock the inputs are held, masks off, nothing sent (TTL_SEND off;
        on a revision-1 image the same write is TTL_DST_PORT 0)."""
        import inspect
        from hw_backend import HwBackend
        e = eth100g
        for rev in (2, 1):
            eth, regs = make_eth(8, rev=rev)
            regs.r.update({e.STR_TTL_RISE: 0xFF, e.STR_TTL_FALL: 3, e.STR_TTL_TEST: 0x80,
                           e.STR_TTL_SEND: 1 if rev == 2 else 49827})
            HwBackend._ttl_quiet_attached(eth, eth_of=lambda x: x)
            self.assertEqual([regs.r[o] for o in (e.STR_TTL_RISE, e.STR_TTL_FALL, e.STR_TTL_TEST)],
                             [0, 0, 0])
            self.assertEqual(regs.read(e.STR_TTL_SEND) & 0xFFFF, 0, rev)   # rev 1: port 0
            self.assertEqual(regs.r[e.STR_TTL_HOLD] & 1, 1)
        eth0, regs0 = make_eth(0)
        HwBackend._ttl_quiet_attached(eth0, eth_of=lambda x: x)
        self.assertFalse(regs0.log)

        def bad_id(ol):
            raise RuntimeError("udp_streamer: ID 0x0, expected ...")
        HwBackend._ttl_quiet_attached(object(), eth_of=bad_id)   # not raised here: step 5 says so
        src = inspect.getsource(HwBackend._bring_up)
        self.assertLess(src.index("_ttl_quiet_attached"), src.index("_RfdcTask("))

    """HwBackend's own register side (_ttl_hw_write / _ttl_hw_read), on an
    object without the bring-up (no pynq): the Backend.ttl_* rules through it."""

    def test_hw_backend_hooks(self):
        import threading
        from hw_backend import HwBackend
        hb = HwBackend.__new__(HwBackend)
        hb._lock = threading.RLock()
        hb.eth, regs = make_eth(8)
        hb._ttl_n, hb._ttl_per_frame, hb._ttl_depth = hb.eth.ttl_info()[0], 8, 512
        hb.num_channels = 2
        hb.variant = SimpleNamespace(nch=2, tick_step=1, beat_slots=8)  # the loaded build
        e = eth100g
        self.assertEqual(hb.ttl_configure(rise=5, fall=1, gap=3000)["rise"], 5)
        hb.ttl_subscribe("192.0.2.10", "0a:1b:2c:3d:4e:5f", 49826)
        dst = (0x2C3D4E5F, 0x0A1B, 0xC000020A, 49826)
        self.assertEqual((regs.r[e.STR_TTL_RISE], regs.r[e.STR_TTL_FALL], regs.r[e.STR_TTL_GAP],
                          regs.read(e.STR_TTL_SEND), regs.ply.committed), (5, 1, 3000, 1, dst))
        regs.ply.ro.update({e.PLY_TTL_PKTS: 77, e.PLY_TTL_DISCARDED: 5, 0x70: 9})
        st = hb.ttl_status()
        self.assertEqual((st["n"], st["beat_ticks"], st["rise"], st["dst"], st["send"], st["ttl_pkts"],
                          st["discarded"], st["status_pkts"]),
                         (8, 8, 5, ("192.0.2.10", "0a:1b:2c:3d:4e:5f", 49826), 1, 77, 5, 9))
        with self.assertRaises(BackendError):
            hb.ttl_configure(rise=0x100)
        regs.reset()                                   # a reload
        hb.ttl_restore()
        self.assertEqual((regs.r[e.STR_TTL_RISE], regs.read(e.STR_TTL_SEND), regs.ply.committed),
                         (5, 1, dst))
        hb.ttl_reset()
        self.assertEqual((regs.r[e.STR_TTL_RISE], regs.read(e.STR_TTL_SEND), regs.r[e.STR_TTL_GAP]),
                         (0, 0, 1024))
        self.assertEqual(regs.ply.committed, dst)      # the destination stays
        hb.eth = None                                  # between two loads
        with self.assertRaises(BackendError):
            hb.ttl_configure(rise=1)

    def test_hw_backend_bring_up(self):
        """Every load writes the reset state (--no-load: a used FPGA) and a new
        session value for the TTL status packets."""
        import threading
        from hw_backend import HwBackend
        hb = HwBackend.__new__(HwBackend)
        hb._lock = threading.RLock()
        hb.eth, regs = make_eth(8)
        hb.board = SimpleNamespace(prefix="zcu216")
        e = eth100g
        regs.r.update({e.STR_TTL_RISE: 0xFF, e.STR_TTL_TEST: 0x80, e.STR_TTL_SEND: 1})
        hb._ttl_bring_up(lambda m: None)
        self.assertEqual((hb.ttl_n, hb._ttl_per_frame, hb._ttl_depth), (8, 6, 512))
        self.assertEqual((regs.r[e.STR_TTL_RISE], regs.r[e.STR_TTL_TEST], regs.read(e.STR_TTL_SEND)), (0, 0, 0))
        self.assertFalse(regs.ply.commits)             # not subscribed: no destination written
        s1 = regs.r[e.STR_TTL_SESSION]
        hb._ttl_bring_up(lambda m: None)
        self.assertNotEqual(s1, 0)
        self.assertNotEqual(regs.r[e.STR_TTL_SESSION], s1)
        hb.eth, regs = make_eth(0)                     # a build without TTL: nothing written
        hb._ttl_bring_up(lambda m: None)
        self.assertEqual(hb.ttl_n, 0)
        self.assertFalse(regs.log)


def stub_hw(n=8, factor=2, out=0, keep=False):
    """A HwBackend without pynq: the TTL / time register side on the
    model, the clock change (_retune_hw) a stub that notes itself in the
    register log (with the hold state it found) and sets the new factor."""
    import threading
    from hw_backend import HwBackend
    hb = HwBackend.__new__(HwBackend)
    hb._lock = threading.RLock()
    hb.eth, regs = make_eth(n, out=out)
    hb.keep_ttl_out = keep
    msgs = []
    hb._pr = msgs.append
    hb.num_channels, hb.adc_rate = 1, 2.5e9

    def variant(f):
        return SimpleNamespace(nch=1, tick_step=1, beat_slots=4, factor=f, built_factor=2,
                               rate=2.5e9 / f, name="zcu216_v49_1ch_test", fabric_mhz=625.0 / f,
                               bitstream="x.bit", at_factor=lambda g: variant(g))
    hb._variant_of = variant
    hb.variant, hb.rx_decim, hb.tx_interp = variant(factor), factor, factor
    hb.board, hb._time_source = SimpleNamespace(prefix="zcu216"), "internal"
    hb._rx_cfg, hb._tx_cfg = None, None
    hb._user_rx_gain, hb._user_tx_gain, hb._rx_freq, hb._tx_freq = {}, {}, [6e8], [6e8]
    hb.reloads, hb.bf, hb.rbf = 0, None, None
    hb.mmcm_fail = []                   # factors whose clock change raises

    def retune_hw(v):
        hold = regs.read(eth100g.STR_TTL_HOLD)
        regs.log.append(("MMCM", (v.factor, hold & 3)))
        if v.factor in hb.mmcm_fail:
            hb.mmcm_fail.remove(v.factor)
            raise RuntimeError("MMCM did not lock")
        hb.variant, hb.rx_decim, hb.tx_interp = v, v.factor, v.factor
    hb._retune_hw = retune_hw
    hb._ttl_bring_up(msgs.append)
    hb._ttl_out_bring_up(msgs.append)
    regs.log.clear()
    return hb, regs, msgs


def order(regs):
    """The register log reduced to what the bracket is about."""
    e, out = eth100g, []
    for off, v in regs.log:
        if off == "MMCM":
            out.append(("MMCM", v[0], "held" if v[1] == 3 else "NOT HELD"))
        elif off == e.STR_TTL_HOLD:
            out.append(("hold", v & 1))
        elif off == e.STR_TIME_CTRL:
            out.append({1: "load"}.get(v, v))
    return out


class RetuneBracket(unittest.TestCase):
    """TTL inputs at a retune (hardware test C6): the event inputs held, and the hold
    confirmed, before the MMCM is touched; the time loaded in the new tick
    rate; then released -- on every path that changes the converter clock.
    The time base generation that load began is recorded with the new rate."""

    def test_retune(self):
        hb, regs, msgs = stub_hw()
        g0 = regs.tbgen
        hb._retune_to(hb._variant_of(4))
        self.assertEqual(order(regs), [("hold", 1), ("MMCM", 4, "held"), "load", ("hold", 0)])
        tb = hb.ttl_time_bases()
        self.assertEqual([(g, r, c) for _, g, r, c, _ in tb],
                         [(g0, 1.25e9, "start"), (g0 + 1, 625e6, "retune")])
        self.assertEqual(tb[-1][0], hb._ttl_session)
        self.assertEqual(regs.holds, 1)
        self.assertTrue(any("TTL inputs held" in m for m in msgs))

    def test_hold_log(self):
        """The blind interval, explicitly: per hold, the device time when it
        was confirmed (old base; it began before) and when its release was
        confirmed (new base; it ended before), with their generations."""
        hb, regs, msgs = stub_hw()
        s, g0 = hb._ttl_session, regs.tbgen
        regs.time = 123_456_789
        hb._retune_to(hb._variant_of(4))
        loaded = hb.ttl_time_bases()[-1][4]
        self.assertEqual(hb.ttl_hold_log(), [(s, 1, g0, 123_456_789, g0 + 1, loaded, "ok")])
        be, c, ss = ttl_core()
        c.handle_line(ss, "claim")
        be._ttl_session = 7
        be._ttl_hold_log_add(1, 1, 1000, 2, 600, "ok")
        self.assertEqual(kv(c.handle_line(ss, "get_ttl"))["hold_log"], "7:1:1:1000:2:600:ok")
        self.assertEqual(kv(c.handle_line(ss, "get_ttl"))["retune_rates"], "")

    def test_retune_rates(self):
        """B10: get_ttl retune_rates= -- the rates a rate change reaches by a
        retune of the loaded bitstream (a TTL hold), not a reload."""
        hb, regs, msgs = stub_hw()
        v = hb._variant_of

        def other(r):
            return SimpleNamespace(nch=1, rate=r, bitstream="y.bit", retunable=False)
        hb.variants = {(1, 1.25e9): SimpleNamespace(**dict(vars(v(2)), retunable=True)),
                       (1, 6.25e8): SimpleNamespace(**dict(vars(v(4)), retunable=True)),
                       (1, 1e9): other(1e9), (2, 6.25e8): other(6.25e8)}
        self.assertEqual(hb.retune_rates(), [6.25e8])

    def test_retune_fails_and_goes_back(self):
        hb, regs, msgs = stub_hw()
        hb.mmcm_fail = [4]
        with self.assertRaises(BackendError):
            hb._retune_to(hb._variant_of(4))
        self.assertEqual(order(regs), [("hold", 1), ("MMCM", 4, "held"), ("MMCM", 2, "held"), "load",
                                       ("hold", 0)])
        self.assertEqual([(r, c) for _, _, r, c, _ in hb.ttl_time_bases()][-1], (1.25e9, "retune"))

    def test_reload_at_another_factor(self):
        """_reload: a new bitstream (new session, new generations) brought up at
        its built factor, then retuned: held around that clock change too."""
        hb, regs, msgs = stub_hw()
        s0, eth = hb._ttl_session, hb.eth

        def bring_up(bitstream, load, rx_freqs, tx_freqs, refclk, variant):
            hb.eth = eth
            regs.reset()
            regs.log.append(("MMCM", (variant.factor, 0)))   # the PL configured: no hold yet
            hb.variant, hb.rx_decim, hb.tx_interp = variant, variant.factor, variant.factor
            hb._ttl_bring_up(msgs.append)
        hb._bring_up = bring_up
        hb._rx_freq_mem, hb._tx_freq_mem, hb._default_rx_freq, hb._default_tx_freq = {}, {}, 6e8, 6e8
        hb._refclk = False
        hb._reload(hb._variant_of(8), dict(rx_cfg=None, tx_cfg=None, rx_gain={}, tx_gain={}, time=None))
        o = order(regs)
        i = o.index(("MMCM", 8, "held"))
        self.assertEqual(o[i - 1:], [("hold", 1), ("MMCM", 8, "held"), "load", ("hold", 0)])
        tb = [t for t in hb.ttl_time_bases() if t[0] == hb._ttl_session]
        self.assertNotEqual(hb._ttl_session, s0)
        self.assertEqual([(g, r, c) for _, g, r, c, _ in tb], [(1, 1.25e9, "start"), (2, 312.5e6, "reload")])

    def test_time_carried_over_without_set_time(self):
        """B1: no client ever called set_time -- the retune still loads the
        same instant in the new rate (not 0): the seconds go on."""
        hb, regs, msgs = stub_hw()
        regs.time = 1_250_000_000 * 100            # 100 s at 1.25 GHz
        hb._retune_to(hb._variant_of(4))           # to 625 MHz
        t = hb.ttl_time_bases()[-1][4]
        self.assertAlmostEqual(t / 625e6, 100.0, delta=0.5)
        (s, h, g_on, t_on, g_off, t_off, ok), = hb.ttl_hold_log()
        self.assertGreaterEqual(t_off / 625e6, t_on / 1.25e9)

    def test_reload_fallback_hold_log(self):
        """The retune fails, so does the way back: the old build is reloaded
        inside the outer hold. The new FPGA's own bracket logs its hold; the
        outer one (begun on the previous FPGA) is not logged."""
        hb, regs, msgs = stub_hw()
        s0, eth = hb._ttl_session, hb.eth

        def bring_up(bitstream, load, rx_freqs, tx_freqs, refclk, variant):
            hb.eth = eth
            regs.reset()
            hb.variant, hb.rx_decim, hb.tx_interp = variant, variant.factor, variant.factor
            hb._ttl_bring_up(msgs.append)
        hb._bring_up = bring_up
        hb._rx_freq_mem, hb._tx_freq_mem, hb._default_rx_freq, hb._default_tx_freq = {}, {}, 6e8, 6e8
        hb._refclk = False
        hb.mmcm_fail = [4, 2]
        with self.assertRaises(BackendError):
            hb._retune_to(hb._variant_of(4))
        s1 = hb._ttl_session
        self.assertNotEqual(s1, s0)
        self.assertEqual([(h[0], h[2], h[4]) for h in hb.ttl_hold_log()], [(s1, 1, 2)])

    def test_hold_not_confirmed_refuses_before_the_clock(self):
        hb, regs, msgs = stub_hw()
        regs.hold_works = False
        with self.assertRaises(BackendError) as cm:
            hb._retune_to(hb._variant_of(4))
        self.assertIn("before the clock was touched", str(cm.exception))
        self.assertNotIn("MMCM", [x[0] for x in order(regs) if isinstance(x, tuple)])
        self.assertNotIn("load", order(regs))
        # B3: the hold is not left on, and nothing was quiesced
        self.assertEqual(regs.r[eth100g.STR_TTL_HOLD] & 1, 0)
        self.assertEqual(order(regs), [("hold", 1), ("hold", 0)])

    def test_release_check(self):
        """A3: the state the hold froze is compared before the clock change
        and before the release; a change is reported, not trusted."""
        hb, regs, msgs = stub_hw()
        hb._retune_to(hb._variant_of(4))
        self.assertEqual(hb.ttl_hold_log()[-1][6], "ok")
        inner = hb._retune_hw

        def corrupting(v):
            regs.ro[eth100g.STR_TTL_EVENTS] = regs.ro.get(eth100g.STR_TTL_EVENTS, 0) + 1
            regs.ro[eth100g.STR_TTL_COUNT0 + 4 * 7] = 5
            inner(v)
        hb._retune_hw = corrupting
        hb._retune_to(hb._variant_of(2))
        st = hb.ttl_hold_log()[-1][6]
        self.assertTrue(st.startswith("bad"), st)
        self.assertIn("events", st)
        self.assertIn("count7", st)
        self.assertTrue(any("TTL hold check FAILED" in m for m in msgs))

    def test_release_check_hold_count(self):
        """A3: the hold count must have moved on by exactly one."""
        hb, regs, msgs = stub_hw()
        write = regs.write

        def double(off, v):
            write(off, v)
            if off == eth100g.STR_TTL_HOLD and v & 1:
                regs.holds = (regs.holds + 1) & 0xFF      # a second hold counted
        regs.write = double
        hb._retune_to(hb._variant_of(4))
        st = hb.ttl_hold_log()[-1][6]
        self.assertTrue(st.startswith("bad/") and "holdcount" in st, st)


class TimeBases(unittest.TestCase):
    """The pairing a host uses: every generation of this session in
    get_ttl time_bases with its tick rate, cause and loaded time."""

    def test_loads_and_report(self):
        hb, regs, msgs = stub_hw()
        hb.set_time(1003)                  # aligned down to the 4-tick beat
        hb.set_time(77)
        s = hb._ttl_session
        self.assertEqual(hb.ttl_time_bases(),
                         [(s, 1, 1.25e9, "start", None), (s, 2, 1.25e9, "set_time", 1000),
                          (s, 3, 1.25e9, "set_time", 76)])

    def test_get_ttl_fields(self):
        be, c, s = ttl_core()
        c.handle_line(s, "claim")
        be._ttl_session = 7
        be._tb_add(1, "start", None)
        be._tb_add(2, "set_time", 40)
        be._tb_add(3, "retune", None)
        be.tick_rate_override = None
        be.regs.tbgen = 3
        d = kv(c.handle_line(s, "get_ttl"))
        r = "%.17g" % be.tick_rate
        self.assertEqual(d["time_bases"], f"7:1:{r}:start:-,7:2:{r}:set_time:40,7:3:{r}:retune:-")
        self.assertEqual((d["tbgen"], d["hold"], d["holds"]), ("3", "0", "0"))


class Commands(unittest.TestCase):
    def test_without_ttl(self):
        for be, c, s in (core(), ttl_core(0)):
            c.handle_line(s, "claim")
            self.assertEqual(kv(c.handle_line(s, "info"))["ttl"], "0")
            self.assertEqual(kv(c.handle_line(s, "info"))["ttl_carrier"], "none")
            for cmd in ("set_ttl 1 0", "set_ttl_test 1 4", "set_ttl_gap 100", "get_ttl",
                        "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 49826",
                        "ttl_subscribe 192.0.2.10 0a:1b:2c:3d:4e:5f 49827"):
                self.assertTrue(c.handle_line(s, cmd).startswith("ERR no TTL inputs"), cmd)
            self.assertEqual(c.handle_line(s, "ttl_subscribe off"), "OK")   # harmless
            self.assertEqual(c.handle_line(s, "unclaim"), "OK")

    def test_configure_and_read_back(self):
        be, c, s = ttl_core()
        e, r = eth100g, be.regs
        self.assertEqual(c.handle_line(s, "set_ttl 1 0"), "ERR not claimed")
        c.handle_line(s, "claim")
        self.assertEqual(kv(c.handle_line(s, "info"))["ttl"], "8")
        self.assertEqual(kv(c.handle_line(s, "info"))["ttl_carrier"], "status")
        self.assertEqual(c.handle_line(s, "set_ttl 3 132"), "OK 3 132")
        self.assertEqual((r.r[e.STR_TTL_RISE], r.r[e.STR_TTL_FALL]), (3, 132))
        self.assertTrue(c.handle_line(s, "set_ttl 256 0").startswith("ERR TTL rise mask 256 beyond"))
        self.assertTrue(c.handle_line(s, "set_ttl -1 0").startswith("ERR"))
        self.assertTrue(c.handle_line(s, "set_ttl 1").startswith("ERR usage"))
        # test generator: 4 slots per beat on this 1ch fake -> ticks = 4 x beats
        self.assertEqual(c.handle_line(s, "set_ttl_test 192 37"), "OK 192 37 %d" % (37 * be.beat_slots))
        self.assertEqual((r.r[e.STR_TTL_TEST], r.r[e.STR_TTL_TEST_HALF]), (192, 37))
        # a new half period is written with the generator stopped first
        r.log.clear()
        c.handle_line(s, "set_ttl_test 192 5")
        seq = [(o, v) for o, v in r.log if o in (e.STR_TTL_TEST, e.STR_TTL_TEST_HALF)]
        self.assertEqual(seq, [(e.STR_TTL_TEST, 0), (e.STR_TTL_TEST_HALF, 5), (e.STR_TTL_TEST, 192)])
        self.assertTrue(c.handle_line(s, "set_ttl_test 1 0").startswith("ERR"))
        self.assertEqual(c.handle_line(s, "set_ttl_gap 2560"), "OK 2560")
        self.assertEqual(r.r[e.STR_TTL_GAP], 2560)
        self.assertTrue(c.handle_line(s, "set_ttl_gap 0").startswith("ERR"))
        self.assertTrue(c.handle_line(s, "set_ttl_gap 65536").startswith("ERR"))
        # the floor (R2: 640 = 1.26 % of the line): refused with a reason,
        # nothing written -- also on an earlier image, whose RTL clamps at 8
        for floor in (640, 8):
            r.gap_floor = floor
            r.log.clear()
            for g in (1, 8, 256, 639):
                reply = c.handle_line(s, "set_ttl_gap %d" % g)
                self.assertTrue(reply.startswith("ERR TTL gap %d not in 640..65535" % g), reply)
                self.assertIn("1.26 % of the 100G line", reply)
            self.assertFalse(r.log)
            self.assertEqual(c.handle_line(s, "set_ttl_gap 640"), "OK 640")
            self.assertEqual(r.r[e.STR_TTL_GAP], 640)
        c.handle_line(s, "set_ttl_gap 2560")
        # status: what the FPGA counts
        r.ro.update({e.STR_TTL_LEVELS: 0x81, e.STR_TTL_EVENTS: 1000, e.STR_TTL_DROPS: 7})
        r.ply.ro.update({e.PLY_TTL_PKTS: 130, e.PLY_TTL_DISCARDED: 12, 0x70: 44, e.PLY_TTL_EPOCH: 3})
        for i in range(8):
            r.ro[e.STR_TTL_COUNT0 + 4 * i] = 10 * i
        t = [100.0]
        be._ttl_clock = lambda: t[0]
        d = kv(c.handle_line(s, "get_ttl"))
        self.assertEqual(d, dict(n="8", rise="3", fall="132", test="192", test_half="5", gap="2560",
                                 levels="129", events="1000", drops="7", send="0", ttl_pkts="130",
                                 discarded="12", status_pkts="44", epoch="3",
                                 counts="0,10,20,30,40,50,60,70",
                                 active="0", active_ms="2000", edge_age_ms="-,-,-,-,-,-,-,-",
                                 per_frame="6", depth="512",
                                 beat_ticks=str(be.beat_slots), session="0", tbgen="1", hold="0",
                                 holds="0", time_bases="", hold_log="", retune_rates="", dst="off",
                                 ttl_pins="pmod0"))
        # the active inputs: counts a read saw move within the last 2 s
        t[0] += 1.5
        r.ro[e.STR_TTL_COUNT0 + 4 * 2] += 3
        r.ro[e.STR_TTL_COUNT0 + 4 * 5] += 1
        d = kv(c.handle_line(s, "get_ttl"))
        self.assertEqual((d["active"], d["active_ms"], d["edge_age_ms"]),
                         ("36", "2000", "-,-,0,-,-,0,-,-"))
        # reads back to back (a host's tree reads get_ttl per node): still active
        t[0] += 0.003
        d = kv(c.handle_line(s, "get_ttl"))
        self.assertEqual((d["active"], d["edge_age_ms"]), ("36", "-,-,3,-,-,3,-,-"))
        t[0] += 0.003
        self.assertEqual(kv(c.handle_line(s, "get_ttl"))["active"], "36")
        # an input every 0.5 s keeps it active across many quick reads
        for k in range(38):
            t[0] += 0.05
            if k % 10 == 0:
                r.ro[e.STR_TTL_COUNT0 + 4 * 2] += 1
            d = kv(c.handle_line(s, "get_ttl"))
        self.assertEqual(d["active"], "36")                  # 5: 1.906 s ago, still in the window
        t[0] += 0.2
        d = kv(c.handle_line(s, "get_ttl"))
        self.assertEqual(d["active"], "4")                   # 5: 2.106 s ago, out; 2 moved 0.75 s ago
        t[0] += 2.0
        d = kv(c.handle_line(s, "get_ttl"))
        self.assertEqual(d["active"], "0")

    def test_subscribe_release_and_reload(self):
        be, c, s = ttl_core()
        e, r, p = eth100g, be.regs, be.regs.ply
        c.handle_line(s, "claim")
        c.handle_line(s, "set_ttl 1 2")
        self.assertTrue(c.handle_line(s, "ttl_subscribe status 192.0.2.300 0a:1b:2c:3d:4e:5f 1").startswith("ERR bad IPv4"))
        self.assertTrue(c.handle_line(s, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e 1").startswith("ERR bad MAC"))
        self.assertTrue(c.handle_line(s, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 0").startswith("ERR"))
        self.assertTrue(c.handle_line(s, "ttl_subscribe frames 192.0.2.10 0a:1b:2c:3d:4e:5f 1").startswith("ERR usage"))
        self.assertFalse(p.commits)
        r.log.clear()
        self.assertEqual(c.handle_line(s, "ttl_subscribe status 192.0.2.10 0A:1B:2C:3D:4E:5F 49826"),
                         "OK status 192.0.2.10 0a:1b:2c:3d:4e:5f 49826")
        dst = (0x2C3D4E5F, 0x0A1B, 0xC000020A, 49826)
        self.assertEqual(p.commits, [dst])
        # the player's MAC, IP, then the committing port; then TTL_SEND on
        self.assertEqual([o for o, _ in p.log], [e.PLY_HOST_MAC_LO, e.PLY_HOST_MAC_HI, e.PLY_HOST_IP,
                                                  e.PLY_ASYNC_PORT])
        self.assertEqual([v for o, v in r.log if o == e.STR_TTL_SEND], [e.STR_TTL_SEND_ON])
        self.assertEqual(r.read(e.STR_TTL_SEND), 1)
        self.assertEqual(kv(c.handle_line(s, "get_ttl"))["dst"], "192.0.2.10/0a:1b:2c:3d:4e:5f/49826")
        self.assertEqual(kv(c.handle_line(s, "get_ttl"))["send"], "1")
        # the same destination again: nothing rewritten, no commit
        p.log.clear()
        c.handle_line(s, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 49826")
        self.assertFalse(p.log)
        # another destination (no TX stream): MAC, IP, then the commit -- no
        # TTL_SEND off window in between (it would discard events)
        r.log.clear()
        c.handle_line(s, "ttl_subscribe status 192.0.2.11 0a:1b:2c:3d:4e:60 49828")
        self.assertEqual(p.commits[-1], (0x2C3D4E60, 0x0A1B, 0xC000020B, 49828))
        self.assertNotIn(e.STR_TTL_SEND_OFF, [v for o, v in r.log if o == e.STR_TTL_SEND])
        c.handle_line(s, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 49826")
        # a mask change does not touch the destination or TTL_SEND
        r.log.clear()
        p.log.clear()
        c.handle_line(s, "set_ttl 3 2")
        self.assertFalse(p.log)
        self.assertEqual(r.read(e.STR_TTL_SEND), 1)
        # a reload resets the FPGA: the client's settings come back
        r.reset()
        be.ttl_restore()
        self.assertEqual((r.r[e.STR_TTL_RISE], r.r[e.STR_TTL_FALL], r.read(e.STR_TTL_SEND), p.committed),
                         (3, 2, 1, dst))
        # to a bitstream without TTL inputs: nothing to restore, commands refused
        be._ttl_n = 0
        be.ttl_restore()
        self.assertTrue(c.handle_line(s, "set_ttl 1 0").startswith("ERR no TTL inputs"))
        be._ttl_n = 8
        self.assertEqual(c.handle_line(s, "ttl_subscribe off"), "OK")
        self.assertEqual(r.read(e.STR_TTL_SEND), 0)
        self.assertEqual(p.committed, dst)             # the destination stays
        c.handle_line(s, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 49826")
        c.handle_line(s, "set_ttl_test 1 9")
        # release: back to the reset state, nothing sent
        self.assertEqual(c.handle_line(s, "unclaim"), "OK")
        self.assertEqual({o: r.r[o] for o in (e.STR_TTL_RISE, e.STR_TTL_FALL, e.STR_TTL_TEST,
                                              e.STR_TTL_SEND, e.STR_TTL_GAP)},
                         {e.STR_TTL_RISE: 0, e.STR_TTL_FALL: 0, e.STR_TTL_TEST: 0,
                          e.STR_TTL_SEND: 0, e.STR_TTL_GAP: 1024})
        s2 = Session("198.51.100.8:40001", "192.0.2.1")
        c.handle_line(s2, "claim")
        self.assertEqual(kv(c.handle_line(s2, "get_ttl"))["dst"], "off")

    def test_revision1_subscribe_is_refused(self):
        """An earlier host's subscribe (the revision-1 form, exactly as its
        _ttl_start sends it): ERR saying what changed, nothing written -- the
        host then runs without TTL (its TTL nodes are not created)."""
        be, c, s = ttl_core()
        e, r = eth100g, be.regs
        c.handle_line(s, "claim")
        r.log.clear()
        reply = c.handle_line(s, "ttl_subscribe 192.0.2.10 0a:1b:2c:3d:4e:5f 49827")
        self.assertTrue(reply.startswith("ERR ttl_subscribe <ip> <mac> <port> is the TTL revision-1 form"),
                        reply)
        self.assertIn("ttl_subscribe status <ip> <mac> <async_port>", reply)
        self.assertIn("update the host module", reply)
        self.assertFalse(r.log)
        self.assertFalse(r.ply.log)
        self.assertEqual(r.read(e.STR_TTL_SEND), 0)
        # the rest of that host's session works: TX and RX setup, get_ttl
        self.assertTrue(c.handle_line(s, "stream_setup_tx 0 192.0.2.10 0a:1b:2c:3d:4e:5f 49826").startswith("OK"))
        self.assertTrue(c.handle_line(s, "get_ttl").startswith("OK"))

    def test_one_async_destination_per_claim(self):
        """The TX status and the TTL status packets share the player's
        status destination: while subscribed, stream_setup_tx must name the
        same one (an error that says what to do otherwise); while a TX
        stream is set up, a subscribe must name its destination."""
        be, c, s = ttl_core()
        c.handle_line(s, "claim")
        c.handle_line(s, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 49826")
        reply = c.handle_line(s, "stream_setup_tx 0 192.0.2.10 0a:1b:2c:3d:4e:5f 50000")
        self.assertTrue(reply.startswith("ERR async destination is 192.0.2.10/0a:1b:2c:3d:4e:5f:49826 "
                                         "(TTL events subscribed)"), reply)
        self.assertIn("async_port=49826", reply)
        self.assertIsNone(getattr(be, "tx_setup", None))
        for other in ("192.0.2.11 0a:1b:2c:3d:4e:5f 49826", "192.0.2.10 0a:1b:2c:3d:4e:60 49826"):
            self.assertTrue(c.handle_line(s, "stream_setup_tx 0 " + other).startswith("ERR async destination"))
        # the same destination (the MAC in another case): accepted
        self.assertTrue(c.handle_line(s, "stream_setup_tx 0 192.0.2.10 0A:1B:2C:3D:4E:5F 49826").startswith("OK"))
        # TX set up: a subscribe elsewhere refused, the same accepted
        c.handle_line(s, "ttl_subscribe off")
        reply = c.handle_line(s, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 50000")
        self.assertTrue(reply.startswith("ERR async destination is 192.0.2.10/0a:1b:2c:3d:4e:5f:49826 "
                                         "(the TX stream's)"), reply)
        self.assertTrue(c.handle_line(s, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 49826")
                        .startswith("OK"))
        # stream_stop_tx: TTL stays on -- TTL_SEND, the player enabled, the
        # committed destination; then any destination may be subscribed
        dst = be.regs.ply.committed
        c.handle_line(s, "stream_stop_tx 0")
        self.assertEqual(be.regs.read(eth100g.STR_TTL_SEND), 1)
        self.assertEqual(be.regs.ply.committed, dst)
        self.assertEqual(dst[3], 49826)
        # what HwBackend.stream_stop_tx does to the player (Eth100G.player_stop:
        # a flush): the player stays enabled, the destination committed
        be.regs.ply.log.clear()
        be.eth.player_stop()
        self.assertTrue(be.regs.ply.read(eth100g.PLY_CTRL) & eth100g.PLY_CTRL_ENABLE)
        self.assertEqual(be.regs.ply.committed, dst)
        self.assertEqual(be.regs.read(eth100g.STR_TTL_SEND), 1)
        self.assertNotIn(eth100g.PLY_ASYNC_PORT, [o for o, _ in be.regs.ply.log])
        self.assertTrue(c.handle_line(s, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 50000")
                        .startswith("OK"))
        # not subscribed: stream_setup_tx anywhere
        c.handle_line(s, "ttl_subscribe off")
        self.assertTrue(c.handle_line(s, "stream_setup_tx 0 192.0.2.12 0a:1b:2c:3d:4e:61 40000").startswith("OK"))
        # the release forgets both
        c.handle_line(s, "unclaim")
        s2 = Session("198.51.100.8:40001", "192.0.2.1")
        c.handle_line(s2, "claim")
        self.assertTrue(c.handle_line(s2, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 49826")
                        .startswith("OK"))

    def test_disconnect_releases(self):
        be, c, s = ttl_core()
        c.handle_line(s, "claim")
        c.handle_line(s, "set_ttl 255 255")
        c.handle_line(s, "ttl_subscribe status 192.0.2.10 0a:1b:2c:3d:4e:5f 49826")
        self.assertEqual(be.regs.read(eth100g.STR_TTL_SEND), 1)
        c.disconnect(s)
        self.assertEqual(be.regs.r[eth100g.STR_TTL_RISE], 0)
        self.assertEqual(be.regs.read(eth100g.STR_TTL_SEND), 0)


class StreamCmdBusy(unittest.TestCase):
    def test_stream_cmd_waits_for_busy(self):
        """STREAM_CMD: the RTL ignores a write while the previous command is
        still crossing to adc_clk (read [0] busy); the daemon polls it before
        every write, so back-to-back commands are all taken."""
        eth, regs = make_eth(8)
        regs.cmd_busy = 3
        for _ in range(12):
            eth.stream_cmd("stop_cont", 0, True, 0)
        self.assertEqual(regs.cmds_lost, 0)
        self.assertEqual(regs.r[eth100g.STR_CMDS], 12)
        regs.cmd_busy, regs._busy = 10 ** 9, 10 ** 9        # never crosses
        with self.assertRaises(RuntimeError):
            eth.stream_cmd("stop_cont", 0, True, 0, timeout_s=0.003)

    def test_stream_cmd_busy_poll_descheduled(self):
        """The daemon descheduled past the deadline right after a busy read
        (a loaded board): the busy bit is read once more before giving up,
        so a command that has crossed meanwhile is not refused."""
        eth, regs = make_eth(8)
        regs.cmd_busy = 1                  # one busy read, then free
        t = [0.0]

        def clock():                       # every call: 1 s later
            t[0] += 1.0
            return t[0]
        real = eth100g.time.monotonic
        eth100g.time.monotonic = clock
        try:
            eth.stream_cmd("stop_cont", 0, True, 0)
            eth.stream_cmd("stop_cont", 0, True, 0)
        finally:
            eth100g.time.monotonic = real
        self.assertEqual((regs.cmds_lost, regs.r[eth100g.STR_CMDS]), (0, 2))


    def test_every_deadline_poll_survives_descheduling(self):
        """The descheduling pattern: a poll loop that reads, then is
        descheduled past its deadline, then checks the clock, gave up on a
        stale read. Every deadline loop of eth100g must read once more after
        the deadline: each is driven here with a register that is busy (or
        not yet moved) for ONE read, and a clock that jumps 1 s per call."""
        t = [0.0]

        def clock():
            t[0] += 1.0
            return t[0]

        def once(value_first, value_then):
            n = [0]

            def f(*a):
                n[0] += 1
                return value_first if n[0] == 1 else value_then
            return f
        real = eth100g.time.monotonic
        eth100g.time.monotonic = clock
        try:
            eth, regs = make_eth(8, out=8)
            read = regs.read
            # TTL_SEND busy for one read
            busy = once(eth100g.STR_TTL_SEND_BUSY, 0)
            regs.read = lambda off: busy() if off == eth100g.STR_TTL_SEND else read(off)
            eth._ttl_send(True)
            regs.read = read
            # the player's destination commit busy for one read
            regs.ply._busy = 1
            eth.ttl_set_destination("192.168.5.9", "0a:00:00:00:00:02", 50000)
            # TTL_TBGEN unchanged for one read after a load
            g0 = regs.tbgen
            regs.tbgen += 1
            moved = once(g0, g0 + 1)
            regs.read = lambda off: moved() if off == eth100g.STR_TTL_TBGEN else read(off)
            self.assertEqual(eth.ttl_wait_tbgen(g0), g0 + 1)
            regs.read = read
            # TTL_HOLD: HELD seen one read late
            hold_read = [0]

            def lagging(off):
                v = read(off)
                if off == eth100g.STR_TTL_HOLD and v & eth100g.STR_TTL_HELD:
                    hold_read[0] += 1
                    if hold_read[0] == 1:
                        return v & ~eth100g.STR_TTL_HELD & ~(0xFF << 8) | ((regs.holds - 1) & 0xFF) << 8
                return v
            regs.read = lagging
            eth.ttl_hold(True)
            regs.read = read
            eth.ttl_hold(False)
            # the stream: idle after one read; the CMAC aligned after one read
            eth.streaming = once(True, False)
            self.assertTrue(eth.wait_idle())
            eth.cmac_status = once(0, eth100g.ST_RX_ALIGNED)
            self.assertTrue(eth.cmac_wait_aligned(timeout_s=0.5))
        finally:
            eth100g.time.monotonic = real


class PlayerCtrl(unittest.TestCase):
    """CTRL [1:0] (enable, DAC source) are levels: a write without them
    switches the player off and the DAC to the s_axis_dma pass-through, so
    every CTRL write carries both; [4] (read-only commit busy) is never
    written."""

    def test_every_ctrl_write_keeps_the_levels(self):
        E = eth100g
        eth, regs = make_eth(8)
        p = regs.ply
        p.r[E.PLY_FMT] = 0
        eth.player_enable()
        eth.player_setup("02:00:00:00:00:01", "192.0.2.2", "0a:1b:2c:3d:4e:5f", "192.0.2.10",
                         49826, 512, 0x5A170000)
        eth.player_stop()
        self.assertGreaterEqual(len(p.ctrl_writes), 5)
        for v in p.ctrl_writes:
            self.assertEqual(v & 3, 3, hex(v))
            self.assertFalse(v & E.PLY_CTRL_DST_COMMIT, hex(v))
        self.assertIn(3 | E.PLY_CTRL_FLUSH, p.ctrl_writes)   # the flush of player_setup


if __name__ == "__main__":
    unittest.main()
