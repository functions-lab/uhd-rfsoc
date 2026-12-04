"""Timed TTL outputs and the TTL input pin roles (ttl_out.py) without a
board: the commands (ttl_out_enable, set_ttl_out, ttl_out_at, ttl_out_seq,
ttl_out_pulse, ttl_out_flush, set_ttl_out_mode, get_ttl_out, info ttl_out= /
ttl_pins=, get_ttl ttl_pins=) through ttl_out.TtlOut and eth100g.Eth100G
against test_ttl.StreamerRegs' model of udp_streamer page 1 (revision 2:
purges with BUSY, one event per beat, T < 2^63, EPOCH purge count; revision
1: {f, r} tags), previous-T check, FULL, flush, late / apply_late, the
writer's view of r lagging the adc side's; images without outputs (page 1 never touched: it
aliases page 0); the time base changes (set_time, retune, reload); the safe
state at claim end / new claim / bring-up / exit and --keep-ttl-out."""
import os
import re
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
sys.path.insert(0, HERE)
import eth100g  # noqa: E402
import ttl_out  # noqa: E402
from protocol import Session  # noqa: E402
from test_protocol import core, kv  # noqa: E402
from test_ttl import RTL, make_eth, order, stub_hw, ttl_core  # noqa: E402

RTL_OUT = os.path.join(os.path.dirname(RTL), "ttl_out.v")

E = eth100g
SPEC = {  # design_3g.md, page 1
    "STR_TTL_OUT_INFO": 0x100, "STR_TTL_OUT_OE": 0x104, "STR_TTL_OUT_SET": 0x108, "STR_TTL_OUT_CTRL": 0x10C,
    "STR_TTL_OUT_T_LO": 0x110, "STR_TTL_OUT_T_HI": 0x114, "STR_TTL_OUT_PUSH": 0x118,
    "STR_TTL_OUT_QUEUED": 0x11C, "STR_TTL_OUT_EXECUTED": 0x120, "STR_TTL_OUT_LATE": 0x124,
    "STR_TTL_OUT_SEQ_ERR": 0x128, "STR_TTL_OUT_FULL": 0x12C, "STR_TTL_OUT_FLUSHED": 0x130,
    "STR_TTL_OUT_LAST_LO": 0x134, "STR_TTL_OUT_LAST_HI": 0x138, "STR_TTL_OUT_PUSHED": 0x13C,
    "STR_TTL_OUT_EPOCH": 0x140, "STR_TTL_OUT_BUSY": 0x144}
GET_TTL_OUT_KEYS = ["n", "levels", "oe", "pins", "queued", "free", "depth", "executed", "late", "late_flag",
                    "seq_err", "full", "flushed", "pushed", "last", "d_out_beats", "beat_ticks",
                    "latency_ticks", "mode"]


def out_core(**kw):
    kw.setdefault("out", 8)
    kw.setdefault("pins", 8)
    be, c, s = ttl_core(**kw)
    c.handle_line(s, "claim")
    return be, c, s


def page1_writes(regs):
    return [(o, v) for o, v in regs.log if isinstance(o, int) and o >= 0x100]


class Registers(unittest.TestCase):
    def test_addresses_match_the_spec(self):
        for name, off in SPEC.items():
            self.assertEqual(getattr(E, name), off, name)
        self.assertEqual(E.STR_FEATURE_TTL_OUT, 1 << 4)
        self.assertEqual((E.TTL_OUT_APPLY_LATE, E.TTL_OUT_CLEAR, E.TTL_OUT_FLUSH, E.TTL_OUT_LATE_FLAG),
                         (1, 1 << 8, 1 << 9, 1 << 16))
        self.assertEqual(E.TTL_OUT_REVISION, 2)

    def test_addresses_match_the_rtl_header(self):
        # the page-1 register map is in ttl_out.v's header (udp_streamer
        # instantiates it on page 1)
        with open(RTL_OUT) as f:
            hdr = f.read().split("`timescale")[0]
        self.assertIn("TTL_OUT_INFO", hdr)
        for name, off in SPEC.items():
            rtl = name[4:]
            m = re.search(r"0x([0-9A-F]{3}) (?:/ 0x[0-9A-F]{3} )?%s\b" % rtl, hdr)
            if m is None and rtl.endswith(("_LO", "_HI")):
                continue                  # documented as a lo / hi pair
            self.assertIsNotNone(m, rtl)
            self.assertEqual(int(m.group(1), 16), off, rtl)

    def test_page1_gated_on_features4(self):
        """An image without outputs aliases page 1 onto page 0 (0x104 =
        CTRL ...): nothing reads or writes it -- not even INFO."""
        eth, regs = make_eth(8, out=0)
        self.assertEqual(eth.ttl_out_info(), (0, 0, 0, 0))
        for fn in (lambda: eth.ttl_out_oe(1), lambda: eth.ttl_out_set(1, 1), lambda: eth.ttl_out_push([(4, 1, 1)]),
                   lambda: eth.ttl_out_ctrl(E.TTL_OUT_FLUSH), eth.ttl_out_state, eth.ttl_out_epoch):
            with self.assertRaises(RuntimeError):
                fn()
        eth.ttl_out_quiet()
        self.assertEqual(regs.page1_aliased, [])
        self.assertEqual(regs.log, [])
        eth, regs = make_eth(8, out=8)
        self.assertEqual(eth.ttl_out_info(), (8, 2, 2, 512))
        regs.out_rev = 1                       # revision 1: driven too
        self.assertEqual(eth.ttl_out_info(), (8, 1, 2, 512))
        for rev in (0, 3):                     # unknown revisions: not driven
            regs.out_rev = rev
            self.assertEqual(eth.ttl_out_info()[:2], (0, rev))
            with self.assertRaises(RuntimeError):
                eth.ttl_out_oe(1)

    def test_t_hi_written_only_when_it_changes(self):
        """2 AXI writes per event while T_HI stays; T_HI again after a flush."""
        eth, regs = make_eth(8, out=8)
        eth.ttl_out_info()
        ev = [(1000 + 8 * i, 1, i & 1) for i in range(100)]
        eth.ttl_out_push(ev)
        w = page1_writes(regs)
        self.assertEqual(len(w), 1 + 2 * 100)
        self.assertEqual([o for o, _ in w].count(E.STR_TTL_OUT_T_HI), 1)
        regs.log.clear()
        eth.ttl_out_push([((1 << 32) + 4, 1, 1), ((1 << 32) + 8, 1, 0)])
        self.assertEqual([o for o, _ in page1_writes(regs)].count(E.STR_TTL_OUT_T_HI), 1)
        regs.log.clear()
        eth.ttl_out_ctrl(E.TTL_OUT_FLUSH)
        eth.ttl_out_push([((1 << 32) + 12, 1, 1)])
        self.assertEqual([o for o, _ in page1_writes(regs)].count(E.STR_TTL_OUT_T_HI), 1)


class NoOutputs(unittest.TestCase):
    """Images without outputs: get_ttl_out OK n=0 with the reason, the other
    commands ERR naming it, nothing crashes, page 1 never touched."""

    CASES = [  # (model kwargs, board, ttl_pins, words of the note)
        (dict(n=8), "zcu216", "pmod0", "no timed TTL outputs"),
        (dict(n=0), "zcu216", "none", "no timed TTL outputs"),   # every build without TTL
        (dict(n=0), "rfsoc4x2", "none", "no TTL outputs on this board (rfsoc4x2"),
    ]

    def test_commands(self):
        for kw, board, pins, note in self.CASES:
            be, c, s = ttl_core(out=0, board=board, **kw)
            self.assertTrue(c.handle_line(s, "get_ttl_out").startswith("OK n=0;note="), kw)  # no claim needed
            d = kv(c.handle_line(s, "get_ttl_out"))
            self.assertEqual(set(d), {"n", "note"})
            self.assertIn(note, d["note"])
            c.handle_line(s, "claim")
            i = kv(c.handle_line(s, "info"))
            self.assertEqual((i["ttl_out"], i["ttl_pins"]), ("0", pins), kw)
            for cmd in ("ttl_out_enable 1", "set_ttl_out 1 1", "ttl_out_at 400 1 1", "ttl_out_seq 400,1,1",
                        "ttl_out_pulse 400 1 8", "ttl_out_flush", "set_ttl_out_mode apply_late"):
                r = c.handle_line(s, cmd)
                self.assertTrue(r.startswith("ERR no TTL outputs: "), (cmd, r))
                self.assertIn(note, r)
            self.assertEqual(c.handle_line(s, "unclaim"), "OK")
            be.close()
            self.assertEqual(be.regs.page1_aliased, [], kw)
            self.assertNotIn(E.STR_CTRL, [o for o, _ in be.regs.log])
        be, c, s = core()                       # a backend that knows nothing of outputs
        self.assertTrue(c.handle_line(s, "get_ttl_out").startswith("OK n=0;note="))

    def test_hw_backend_bring_up_and_release(self):
        """HwBackend on the model of an older image: the bring-up, a retune,
        set_time, the --no-load quiet path and release never touch page 1."""
        from hw_backend import HwBackend
        hb, regs, msgs = stub_hw(out=0)
        hb._retune_to(hb._variant_of(4))
        hb.set_time(1000)
        hb.ttl_out_release()
        HwBackend._ttl_quiet_attached(hb.eth, eth_of=lambda x: x)
        self.assertEqual(regs.page1_aliased, [])
        self.assertIsNone(hb._tout)
        hb, regs, msgs = stub_hw(out=0)
        self.assertTrue(any("[o] TTL outputs: none (the loaded image has no timed TTL outputs" in m
                            for m in msgs), msgs)

    def test_note_names_the_builds_with_outputs(self):
        """A ZCU216 image without outputs (every published build but two):
        the note says so and names the two builds that have them -- no
        commit ids, no internal labels."""
        import re
        note = ttl_out.no_outputs_note("zcu216")
        self.assertIn("the loaded image has no timed TTL outputs", note)
        self.assertIn("zcu216_v49_1ch_qsfp_f2_fs2500", note)
        self.assertIn("zcu216_v49_16ch_qsfp_f8_fs2500", note)
        self.assertIsNone(re.search(r"\b[0-9a-f]{7}\b|\br[0-9]\b|PMOD0_0", note), note)
        self.assertNotIn(";", note)


class Commands(unittest.TestCase):
    def test_enable_set_and_read_back(self):
        be, c, s = out_core()
        r = be.regs
        self.assertEqual(c.handle_line(s, "ttl_out_enable 5"), "OK 5")
        self.assertEqual(r.out_oe, 5)
        self.assertTrue(c.handle_line(s, "ttl_out_enable 256").startswith("ERR"))
        self.assertEqual(c.handle_line(s, "set_ttl_out 3 1"), "OK 1")
        self.assertEqual(c.handle_line(s, "set_ttl_out 2 2"), "OK 3")
        d = kv(c.handle_line(s, "get_ttl_out"))
        # pins 1, 3..7 not driven: read high (the ZCU216's undriven level)
        self.assertEqual((d["levels"], d["oe"], d["pins"]), ("3", "5", "251"))
        s2 = Session("198.51.100.8:40001", "192.0.2.1")
        self.assertEqual(c.handle_line(s2, "set_ttl_out 1 1"), "ERR claimed")
        self.assertTrue(c.handle_line(s2, "get_ttl_out").startswith("OK n=8;"))   # read only: no claim
        self.assertEqual(c.handle_line(s, "set_ttl_out 1"), "ERR usage: set_ttl_out <mask> <value>")

    def test_info_and_get_ttl_out_keys(self):
        be, c, s = out_core()
        i = kv(c.handle_line(s, "info"))
        self.assertEqual((i["ttl_out"], i["ttl_pins"]), ("8", "pmod0"))
        self.assertEqual(kv(c.handle_line(s, "get_ttl"))["ttl_pins"], "pmod0")
        d = kv(c.handle_line(s, "get_ttl_out"))
        self.assertEqual(list(d)[:len(GET_TTL_OUT_KEYS)], GET_TTL_OUT_KEYS)
        self.assertEqual((d["n"], d["depth"], d["free"], d["d_out_beats"], d["beat_ticks"], d["latency_ticks"],
                          d["mode"]), ("8", "512", "512", "2", "4", "8", "drop"))

    def test_at_and_seq(self):
        be, c, s = out_core()
        r = be.regs
        r.log.clear()
        self.assertEqual(c.handle_line(s, "ttl_out_at 1000 1 1"), "OK queued=1 free=511")
        self.assertEqual(r.out_fifo[-1][:3], (1000, 1, 1))
        w = page1_writes(r)
        self.assertEqual([o for o, _ in w], [E.STR_TTL_OUT_T_HI, E.STR_TTL_OUT_T_LO, E.STR_TTL_OUT_PUSH])
        r.log.clear()
        self.assertEqual(c.handle_line(s, "ttl_out_seq " + " ".join(f"{2000 + 8 * i},3,{i & 3}" for i in range(50))),
                         "OK n=50 queued=51 free=461")
        self.assertEqual(len(page1_writes(r)), 100)            # 2 writes per event, T_HI unchanged
        # one beat (4 ticks): merged, later wins per bit; value bits outside the mask dropped
        r.log.clear()
        self.assertEqual(c.handle_line(s, "ttl_out_seq 3000,3,3 3001,1,0 3003,4,255 3004,1,1"),
                         "OK n=2 queued=53 free=459")
        self.assertEqual([e[:3] for e in r.out_fifo[-2:]], [(3000, 7, 6), (3004, 1, 1)])

    def test_batch_is_checked_before_anything_is_written(self):
        be, c, s = out_core()
        r = be.regs
        c.handle_line(s, "ttl_out_at 1000 1 1")
        r.log.clear()
        for cmd, why in (("ttl_out_seq 2000,1,1 1990,1,0", "non-decreasing"),
                         ("ttl_out_seq 2000,1,1 2004,256,0", "mask 256 out of range"),
                         ("ttl_out_seq 2000,0,0", "mask 0"),
                         ("ttl_out_seq 2000,1", "want <ticks>,<mask>,<value>"),
                         ("ttl_out_at 996 1 0", "before the last event queued"),
                         ("ttl_out_at 1002 1 0", "in the beat of the last event queued"),
                         ("ttl_out_pulse 2000 1 2", "both edges in one beat"),
                         ("ttl_out_pulse 2000 1 0", "out of range")):
            rep = c.handle_line(s, cmd)
            self.assertTrue(rep.startswith("ERR"), (cmd, rep))
            self.assertIn(why, rep, cmd)
        self.assertEqual(page1_writes(r), [])
        self.assertEqual(len(r.out_fifo), 1)
        # the full queue: refused whole
        r.out_depth = be._tout.depth = 4         # (an image with a 4-event queue)
        rep = c.handle_line(s, "ttl_out_seq " + " ".join(f"{4000 + 8 * i},1,{i & 1}" for i in range(4)))
        self.assertTrue(rep.startswith("ERR TTL output queue: 4 event(s), 3 free of 4"), rep)
        self.assertEqual(page1_writes(r), [])
        self.assertEqual(c.handle_line(s, "ttl_out_seq 4000,1,1 4008,1,0 4016,1,1"), "OK n=3 queued=4 free=0")

    def test_a_whole_queue_in_one_line(self):
        """512 events with the longest tick values (19 digits: T < 2^63) fit one request line."""
        import protocol
        be, c, s = out_core()
        t0 = (1 << 63) - 8 * 600
        line = "ttl_out_seq " + " ".join(f"{t0 + 8 * i},255,{255 * (i & 1)}" for i in range(512))
        self.assertLessEqual(len(line), protocol.MAX_LINE)
        self.assertEqual(c.handle_line(s, line), "OK n=512 queued=512 free=0")

    def test_pulse(self):
        be, c, s = out_core()
        self.assertEqual(c.handle_line(s, "ttl_out_pulse 1000 6 4"), "OK n=2 queued=2 free=510")
        self.assertEqual([e[:3] for e in be.regs.out_fifo], [(1000, 6, 6), (1004, 6, 0)])
        # 3 ticks from 1001 crosses into the next beat: two events (a one-beat pulse)
        self.assertEqual(c.handle_line(s, "ttl_out_pulse 2001 1 3"), "OK n=2 queued=4 free=508")

    def test_flush_and_mode(self):
        """CTRL [0] is a level: the flush strobe keeps apply_late."""
        be, c, s = out_core()
        r = be.regs
        self.assertEqual(c.handle_line(s, "set_ttl_out_mode apply_late"), "OK apply_late")
        c.handle_line(s, "ttl_out_seq 1000,1,1 2000,1,0")
        r.log.clear()
        self.assertEqual(c.handle_line(s, "ttl_out_flush"), "OK")
        self.assertEqual(page1_writes(r), [(E.STR_TTL_OUT_CTRL, E.TTL_OUT_APPLY_LATE | E.TTL_OUT_FLUSH)])
        d = kv(c.handle_line(s, "get_ttl_out"))
        self.assertEqual((d["mode"], d["queued"], d["flushed"]), ("apply_late", "0", "2"))
        self.assertTrue(c.handle_line(s, "set_ttl_out_mode late").startswith("ERR bad mode"))
        # after a flush the previous-T check starts again: an earlier T is fine
        self.assertTrue(c.handle_line(s, "ttl_out_at 500 1 1").startswith("OK"))

    def test_execution_late_and_apply_late(self):
        be, c, s = out_core()
        r = be.regs
        c.handle_line(s, "ttl_out_enable 1")
        c.handle_line(s, "ttl_out_seq 1000,1,1 1004,1,0 2000,1,1")
        r.out_step(1000)
        self.assertEqual(r.out_levels, 1)
        r.out_step(1500)                            # 1004's beat began long ago: late, dropped
        r.out_step(2000)
        d = kv(c.handle_line(s, "get_ttl_out"))
        self.assertEqual((d["executed"], d["late"], d["late_flag"], d["last"], d["levels"]),
                         ("2", "1", "1", "2000", "1"))
        c.handle_line(s, "set_ttl_out_mode apply_late")
        c.handle_line(s, "ttl_out_at 2400 1 0")
        r.out_step(2500)                            # late, executed at once
        d = kv(c.handle_line(s, "get_ttl_out"))
        self.assertEqual((d["executed"], d["late"], d["levels"]), ("3", "2", "0"))

    def test_counter_identity_with_applied_late(self):
        """Seen on hardware: an applied-late event counts in EXECUTED
        AND LATE, so PUSHED = EXECUTED + LATE + FLUSHED + QUEUED fails by
        the applied-late count. get_ttl_out gives late_applied (derived:
        EXECUTED + LATE + FLUSHED + QUEUED - PUSHED) and late_dropped, and
        PUSHED = EXECUTED + late_dropped + FLUSHED + QUEUED holds in both
        modes."""
        be, c, s = out_core()
        r = be.regs

        def ident(d):
            return int(d["pushed"]) == (int(d["executed"]) + int(d["late_dropped"]) + int(d["flushed"])
                                        + int(d["queued"]))
        c.handle_line(s, "ttl_out_enable 1")
        c.handle_line(s, "ttl_out_seq 1000,1,1 1004,1,0 2000,1,1 9000,1,0")
        r.out_step(1000)
        r.out_step(1500)                            # 1004 late, dropped
        r.out_step(2000)
        d = kv(c.handle_line(s, "get_ttl_out"))
        self.assertEqual((d["late"], d["late_applied"], d["late_dropped"], d["queued"]), ("1", "0", "1", "1"))
        self.assertTrue(ident(d), d)
        c.handle_line(s, "set_ttl_out_mode apply_late")
        c.handle_line(s, "ttl_out_flush")
        c.handle_line(s, "ttl_out_seq 2400,1,0 2800,1,1")
        r.out_step(3500)                            # both late, applied at once
        d = kv(c.handle_line(s, "get_ttl_out"))
        self.assertEqual((d["late"], d["late_applied"], d["late_dropped"]), ("3", "2", "1"))
        e, lt, f, q, p = (int(d[k]) for k in ("executed", "late", "flushed", "queued", "pushed"))
        self.assertEqual(e + lt + f + q - p, 2)        # the old identity is off by the applied-late events
        self.assertTrue(ident(d), d)

    def test_atomic_batch_time_base_change_during_it(self):
        """A time base change the daemon did not make (the end of an ADC
        reset) in the middle of a batch: EPOCH r changes -> the whole queue
        flushed, ERR saying so; nothing of it executes."""
        be, c, s = out_core()
        r = be.regs
        c.handle_line(s, "ttl_out_at 500 1 1")
        write, n = r.write, [0]

        def write_and_edge(off, v):
            write(off, v)
            if off == E.STR_TTL_OUT_PUSH:
                n[0] += 1
                if n[0] == 2:
                    r.tbgen += 1                     # a new time base
        r.write = write_and_edge
        rep = c.handle_line(s, "ttl_out_seq 1000,1,1 1008,1,0 1016,1,1")
        r.write = write
        self.assertTrue(rep.startswith("ERR TTL output batch not queued whole: the time base changed"), rep)
        self.assertIn("every event queued before it discarded", rep)
        self.assertEqual(r.out_fifo, [])
        self.assertEqual(kv(c.handle_line(s, "get_ttl_out"))["executed"], "0")
        self.assertTrue(c.handle_line(s, "ttl_out_at 400 1 1").startswith("OK"))

    def test_atomic_batch_refused_push(self):
        """The FPGA refuses a push the daemon did not foresee (its previous T
        unknown to the daemon): PUSHED short -> flushed, ERR with SEQ_ERR."""
        be, c, s = out_core()
        r = be.regs
        r.out_prev_t = 5000                          # as if someone else had pushed T 5000
        rep = c.handle_line(s, "ttl_out_seq 1000,1,1 6000,1,0")
        self.assertTrue(rep.startswith("ERR TTL output batch not queued whole: the FPGA took 1 of 2 "
                                       "(SEQ_ERR +1, FULL +0, BUSY +0)"), rep)
        self.assertEqual(r.out_fifo, [])


class Revision2(unittest.TestCase):
    """TTL_OUT_INFO revision 2: a purge (FLUSH, time base change,
    hold) refuses PUSHes while it runs (BUSY, CTRL [17]); the FPGA refuses a
    second event in one beat and any T >= 2^63 (SEQ_ERR); EPOCH [23:16]
    counts purges. The daemon waits for a purge to end before it queues,
    never loses an event to BUSY, and refuses T >= 2^63 itself."""

    def test_queue_waits_for_a_purge(self):
        be, c, s = out_core()
        r = be.regs
        r.out_purge_lag = 6                        # a purge reads busy for 6 accesses
        c.handle_line(s, "ttl_out_seq 1000,1,1 2000,1,0")
        p0 = r.out_purges
        self.assertEqual(c.handle_line(s, "ttl_out_flush"), "OK")
        self.assertFalse(r.out_busy())              # the flush returns once the purge is over
        self.assertEqual((r.out_c["flushed"], r.out_purges - p0), (2, 1))
        be.eth.ttl_out_ctrl(E.TTL_OUT_FLUSH)        # a purge the daemon did not start
        self.assertTrue(r.out_busy())
        self.assertTrue(c.handle_line(s, "ttl_out_at 500 1 1").startswith("OK"))
        self.assertEqual((r.out_c["busy"], r.out_c["pushed"], r.out_fifo[-1][:3]), (0, 3, (500, 1, 1)))

    def test_busy_that_never_ends(self):
        be, c, s = out_core()
        r = be.regs
        r.out_purge_lag = 10 ** 9
        be.eth.ttl_out_ctrl(E.TTL_OUT_FLUSH)
        r.log.clear()
        rep = c.handle_line(s, "ttl_out_at 500 1 1")
        self.assertTrue(rep.startswith("ERR TTL outputs busy"), rep)
        self.assertEqual([o for o, _ in page1_writes(r)], [])

    def test_t_at_2_63_refused_before_anything_is_written(self):
        be, c, s = out_core()
        r = be.regs
        r.log.clear()
        rep = c.handle_line(s, f"ttl_out_at {1 << 63} 1 1")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertIn("2^63", rep)
        self.assertEqual(page1_writes(r), [])
        self.assertTrue(c.handle_line(s, f"ttl_out_at {(1 << 63) - 1} 1 1").startswith("OK"))

    def test_same_beat_in_one_batch_merged_across_commands_refused(self):
        """ttl4.on() and ttl5.on() at the same time: one batch merges them
        into one event (both take effect); as two commands the second is
        refused by the daemon (it would be SEQ_ERR in the FPGA), never
        queued to be dropped as late."""
        be, c, s = out_core()
        r = be.regs
        self.assertEqual(c.handle_line(s, "ttl_out_seq 1000,16,16 1001,32,32"), "OK n=1 queued=1 free=511")
        self.assertEqual(r.out_fifo[-1][:3], (1000, 48, 48))
        rep = c.handle_line(s, "ttl_out_at 2002 16 0")
        self.assertTrue(rep.startswith("OK"), rep)
        rep = c.handle_line(s, "ttl_out_at 2003 32 0")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertIn("one ttl_out_seq", rep)
        self.assertEqual((r.out_c["seq_err"], r.out_c["pushed"]), (0, 2))

    def test_set_time_waits_for_the_purge(self):
        """The writer sees the load late (out_r_lag) and the purge takes a
        while (out_purge_lag): set_time returns after both; an event queued
        right after it executes, none is refused BUSY or discarded."""
        hb, regs, msgs = stub_hw(out=8)
        regs.out_r_lag, regs.out_purge_lag = 3, 5
        hb.ttl_out_queue([(5000, 1, 1), (6000, 1, 0)])
        hb.set_time(1000)
        self.assertTrue(any("set_time: 2 queued event(s) discarded (FLUSHED +2" in m for m in msgs), msgs)
        hb.ttl_out_queue([(2000, 1, 1)])
        regs.out_step(2000)
        self.assertEqual((regs.out_levels, regs.out_c["executed"], regs.out_c["flushed"], regs.out_c["busy"]),
                         (1, 1, 2, 0))

    def test_get_ttl_out_busy_keys(self):
        be, c, s = out_core()
        r = be.regs
        d = kv(c.handle_line(s, "get_ttl_out"))
        self.assertEqual((d["revision"], d["busy"], d["refused_busy"]), ("2", "0", "0"))
        self.assertEqual(d["purges"], str(r.out_purges))     # (the claim's flushes count too)
        r.out_purge_lag = 10 ** 9
        be.eth.ttl_out_ctrl(E.TTL_OUT_FLUSH)
        be.eth.ttl_out_push([(4000, 1, 1)])
        d = kv(c.handle_line(s, "get_ttl_out"))
        self.assertEqual((d["busy"], d["refused_busy"]), ("1", "1"))


class MinPinSpacing(unittest.TestCase):
    """The pins are HD-bank LVCMOS18 pads behind the board's level
    shifter: a one-beat (3.2 ns) pulse never reaches the header. The daemon
    refuses two changes of one pin closer than TtlOut.MIN_PIN_NS (20 ns,
    provisional until measured on hardware), within a batch and against the
    last change queued on that pin; other pins are free; a time base
    change starts again, a flush keeps the changes whose T had come (they
    executed). Order errors are checked first (T5)."""

    RATE = 1.25e9                                  # ticks/s: 20 ns = 25 ticks

    def core(self):
        be, c, s = out_core(out_tick_rate=self.RATE)
        return be, c, s

    def test_the_number(self):
        from ttl_out import TtlOut
        self.assertEqual(TtlOut.MIN_PIN_NS, 20.0)
        be, c, s = self.core()
        st = c.handle_line(s, "get_ttl_out")
        self.assertIn("min_pin_ticks=25", st)

    def test_within_a_batch(self):
        be, c, s = self.core()
        r = be.regs
        rep = c.handle_line(s, "ttl_out_seq 1000,1,1 1016,1,0")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertIn("PMOD1_0", rep)
        self.assertIn("20 ns", rep)
        self.assertEqual(r.out_c["pushed"], 0)
        self.assertTrue(c.handle_line(s, "ttl_out_seq 1000,1,1 1025,1,0").startswith("OK"))
        # another pin one beat later: free
        self.assertTrue(c.handle_line(s, "ttl_out_seq 2000,1,1 2004,2,2").startswith("OK"))

    def test_across_commands_and_after_a_flush(self):
        be, c, s = self.core()
        self.assertTrue(c.handle_line(s, "ttl_out_at 1000 3 3").startswith("OK"))
        rep = c.handle_line(s, "ttl_out_at 1008 2 0")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertIn("PMOD1_1", rep)
        self.assertTrue(c.handle_line(s, "ttl_out_at 1008 4 4").startswith("OK"))
        self.assertEqual(c.handle_line(s, "ttl_out_flush"), "OK")
        self.assertTrue(c.handle_line(s, "ttl_out_at 1012 2 0").startswith("OK"))

    def test_pulse_narrower_than_the_minimum(self):
        be, c, s = self.core()
        rep = c.handle_line(s, "ttl_out_pulse 4000 1 8")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertTrue(c.handle_line(s, "ttl_out_pulse 4000 1 25").startswith("OK"))

    def test_order_errors_come_first(self):
        """T5: an event before the last one queued on its pin is an order
        error (the FPGA's SEQ_ERR), never a negative spacing."""
        be, c, s = self.core()
        self.assertTrue(c.handle_line(s, "ttl_out_at 1000 1 1").startswith("OK"))
        rep = c.handle_line(s, "ttl_out_at 990 1 0")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertIn("before the last event queued", rep)
        self.assertNotIn("PMOD1_0 changes", rep)
        self.assertNotRegex(rep, r"changes -\d")
        rep = c.handle_line(s, "ttl_out_at 1001 1 0")         # same beat: order, not spacing
        self.assertIn("in the beat of the last event queued", rep)

    def test_a_flush_keeps_the_changes_that_may_have_executed(self):
        """T5: after a flush the record keeps a pin's last change if its T
        had come (it executed: the pin did change then); a T still ahead was
        discarded and is forgotten; an event before the kept change is in
        the past -- late, the FPGA's -- and not refused for spacing."""
        be, c, s = self.core()
        r = be.regs
        r.time = 0
        self.assertTrue(c.handle_line(s, "ttl_out_at 1000 1 1").startswith("OK"))
        self.assertEqual(c.handle_line(s, "ttl_out_flush"), "OK")     # T 1000 still ahead: discarded
        self.assertTrue(c.handle_line(s, "ttl_out_at 1000 1 1").startswith("OK"))
        r.time = 5000                                                  # now it has come
        self.assertEqual(c.handle_line(s, "ttl_out_flush"), "OK")
        rep = c.handle_line(s, "ttl_out_at 1012 1 0")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertIn("PMOD1_0 changes 12 ticks", rep)
        self.assertTrue(c.handle_line(s, "ttl_out_at 1025 1 0").startswith("OK"))
        self.assertEqual(c.handle_line(s, "ttl_out_flush"), "OK")
        rep = c.handle_line(s, "ttl_out_at 900 1 0")                   # before the kept change: late
        self.assertTrue(rep.startswith("OK"), rep)

    def test_off_without_a_tick_rate(self):
        be, c, s = out_core()                      # the other tests' fake: no tick rate given
        self.assertTrue(c.handle_line(s, "ttl_out_seq 1000,1,1 1004,1,0").startswith("OK"))


class EnableGuard(unittest.TestCase):
    """T2 (safety): a pin is driven only after its read-back with OE 0 was
    steady high (the ZCU216's undriven level) for TtlOut.ENABLE_WATCH_S; a
    pin read low or changing is driven from outside: ERR naming it, OE
    unchanged, unless `force`."""

    def test_a_pin_read_low_is_refused(self):
        be, c, s = out_core()
        r = be.regs
        r.out_ext = 0xFF & ~0x04                       # something holds PMOD1_2 low
        rep = c.handle_line(s, "ttl_out_enable 7")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertIn("PMOD1_2 reads low", rep)
        self.assertIn("force", rep)
        self.assertEqual(r.out_oe, 0)                  # nothing changed, not even pins 0 and 1
        self.assertEqual(c.handle_line(s, "ttl_out_enable 3"), "OK 3")
        self.assertEqual(c.handle_line(s, "ttl_out_enable 7 force"), "OK 7")

    def test_a_changing_pin_is_refused(self):
        be, c, s = out_core()
        r = be.regs
        r.out_ext_toggle = 0x10                        # a signal on PMOD1_4
        rep = c.handle_line(s, "ttl_out_enable 16")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertRegex(rep, r"PMOD1_4 changed \d+ time")
        self.assertEqual(r.out_oe, 0)
        self.assertEqual(c.handle_line(s, "ttl_out_enable 15"), "OK 15")

    def test_only_newly_driven_pins_are_watched(self):
        be, c, s = out_core()
        self.assertEqual(c.handle_line(s, "set_ttl_out 1 0"), "OK 0")
        self.assertEqual(c.handle_line(s, "ttl_out_enable 1"), "OK 1")   # PMOD1_0 now driven low by us
        self.assertEqual(c.handle_line(s, "ttl_out_enable 3"), "OK 3")   # only PMOD1_1 watched
        self.assertEqual(c.handle_line(s, "ttl_out_enable 0"), "OK 0")   # disabling: never refused

    def test_usage(self):
        be, c, s = out_core()
        self.assertEqual(c.handle_line(s, "ttl_out_enable 1 forc"), "ERR usage: ttl_out_enable <mask> [force]")
        self.assertEqual(c.handle_line(s, "ttl_out_enable"), "ERR usage: ttl_out_enable <mask> [force]")


class Revision1(unittest.TestCase):
    """An image with TTL_OUT_INFO revision 1 (flush tags, no BUSY)
    is still driven."""

    def test_r5_image(self):
        be, c, s = out_core()
        r = be.regs
        r.out_rev = 1
        r.reset()
        be._tout.revision = 1
        be.eth.ttl_out_info()
        self.assertEqual(c.handle_line(s, "ttl_out_seq 1000,1,1 2000,1,0"), "OK n=2 queued=2 free=510")
        self.assertEqual(c.handle_line(s, "ttl_out_flush"), "OK")
        self.assertEqual(r.out_c["flushed"], 2)
        self.assertTrue(c.handle_line(s, "ttl_out_at 500 1 1").startswith("OK"))
        d = kv(c.handle_line(s, "get_ttl_out"))
        self.assertEqual((d["revision"], d["busy"], d["refused_busy"]), ("1", "0", "0"))


class TimeBase(unittest.TestCase):
    def test_set_time_waits_for_the_writer(self):
        """After a load the writer's r lags (a few cycles); an event queued
        then would carry the old r and be discarded. set_time returns only
        once the writer has the new r; queued events before it are discarded
        and counted in the log."""
        hb, regs, msgs = stub_hw(out=8)
        regs.out_r_lag = 3
        hb.ttl_out_queue([(5000, 1, 1), (6000, 1, 0)])
        hb.set_time(1000)
        self.assertTrue(any("set_time: 2 queued event(s) discarded (FLUSHED +2" in m for m in msgs), msgs)
        hb.ttl_out_queue([(2000, 1, 1)])
        regs.out_step(2000)
        self.assertEqual((regs.out_levels, regs.out_c["executed"], regs.out_c["flushed"]), (1, 1, 2))

    def test_the_model_catches_a_missing_wait(self):
        """The same without the wait (eth's own set_time): the event is
        discarded -- the check above is not vacuous."""
        hb, regs, msgs = stub_hw(out=8)
        regs.out_r_lag = 3
        hb.eth.set_time(1000)
        hb.eth.ttl_out_push([(2000, 1, 1)])
        regs.out_step(2000)
        self.assertEqual((regs.out_c["executed"], regs.out_c["flushed"]), (0, 1))

    def test_retune(self):
        """Events queued before a retune never execute (the hold and the
        load change r); counted after the release; later ones execute."""
        hb, regs, msgs = stub_hw(out=8)
        regs.out_r_lag = 2
        hb.ttl_out_queue([(9000, 1, 1), (9100, 1, 0), (9200, 1, 1)])
        hb._retune_to(hb._variant_of(4))
        i = next(k for k, m in enumerate(msgs) if "[o] TTL outputs: retune: 3 queued event(s) discarded" in m)
        j = next(k for k, m in enumerate(msgs) if "TTL inputs watched again" in m)
        self.assertGreater(i, j)                     # after the release (nothing moves while held)
        t = regs.time + 400
        hb.ttl_out_queue([(t, 2, 2)])
        regs.out_step(t)
        self.assertEqual((regs.out_levels, regs.out_c["executed"]), (2, 1))

    def test_reload(self):
        hb, regs, msgs = stub_hw(out=8)
        eth = hb.eth

        def bring_up(bitstream, load, rx_freqs, tx_freqs, refclk, variant):
            hb.eth = eth
            regs.reset()
            hb.variant, hb.rx_decim, hb.tx_interp = variant, variant.factor, variant.factor
            hb._ttl_bring_up(msgs.append)
            hb._ttl_out_bring_up(msgs.append)
        hb._bring_up = bring_up
        hb._rx_freq_mem, hb._tx_freq_mem, hb._default_rx_freq, hb._default_tx_freq = {}, {}, 6e8, 6e8
        hb._refclk = False
        hb.ttl_out_queue([(9000, 1, 1), (9100, 1, 0)])
        old = hb._tout
        state = hb._quiesce(reload=True)
        hb._reload(hb._variant_of(2), state)
        self.assertTrue(any("reload: OE 0 (high-Z) and 2 queued event(s) flushed on the old FPGA" in m for m in msgs))
        self.assertIsNot(hb._tout, old)
        self.assertEqual(regs.out_oe, 0)

    def _reload_hw(self, purge_lag=0):
        hb, regs, msgs = stub_hw(out=8)
        eth = hb.eth
        seen = {}

        def bring_up(bitstream, load, rx_freqs, tx_freqs, refclk, variant):
            # what the old FPGA did between the quiesce and its reprogramming
            seen.update(oe=regs.out_oe, executed=regs.out_c["executed"], queued=len(regs.out_fifo))
            hb.eth = eth
            regs.reset()
            regs.out_purge_lag = 0
            hb.variant, hb.rx_decim, hb.tx_interp = variant, variant.factor, variant.factor
            hb._ttl_bring_up(msgs.append)
            hb._ttl_out_bring_up(msgs.append)
        hb._bring_up = bring_up
        hb._rx_freq_mem, hb._tx_freq_mem, hb._default_rx_freq, hb._default_tx_freq = {}, {}, 6e8, 6e8
        hb._refclk = False
        return hb, regs, msgs, seen

    def test_reload_disables_and_flushes_the_old_fpga_first(self):
        """A reload: before the old FPGA is dropped its outputs go high-Z and
        its queue is flushed (the purge waited out), so an event that comes
        due before the PL is reprogrammed never fires (no pulse cut after
        its rising edge); the log says what was discarded. After the reload
        the outputs stay disabled, and enabling them again watches the pins
        first (pin safety)."""
        hb, regs, msgs, seen = self._reload_hw()
        hb.ttl_out_set(0xFF, 0)
        hb._tout.driven_outside = lambda m: []
        hb.ttl_out_enable(0x01)
        t = regs.time + 400
        hb.ttl_out_queue([(t, 1, 1), (t + 400, 1, 0)])
        state = hb._quiesce(reload=True)
        regs.out_step(t)                         # time passes on the old FPGA before it is dropped:
        regs.out_step(t + 400)                   # both events come due
        hb._reload(hb._variant_of(2), state)
        self.assertEqual(seen, dict(oe=0, executed=0, queued=0))
        self.assertEqual(regs.out_levels, 0)
        self.assertTrue(any("reload: OE 0 (high-Z) and 2 queued event(s) flushed" in m for m in msgs), msgs)
        self.assertFalse(any("none executes" in m for m in msgs), msgs)
        self.assertEqual(regs.out_oe, 0)         # not re-enabled by the reload
        watched = []
        hb._tout.driven_outside = lambda m: watched.append(m) or []
        hb.ttl_out_enable(0x01)
        self.assertEqual(watched, [0x01])        # the pin rule again on the new FPGA

    def test_reload_with_a_stuck_purge_on_the_old_fpga(self):
        """The old FPGA's flush purge never ends: bounded, logged, and the
        reload goes on (that FPGA is going away); OE was 0 before."""
        hb, regs, msgs, seen = self._reload_hw()
        hb._tout._sleep = regs.out_elapse
        hb.ttl_out_set(0xFF, 0)
        hb._tout.driven_outside = lambda m: []
        hb.ttl_out_enable(0x01)
        hb.ttl_out_queue([(regs.time + 400, 1, 1)])
        regs.out_purge_lag = 10 ** 9
        state = hb._quiesce(reload=True)
        hb._reload(hb._variant_of(2), state)
        self.assertEqual(seen["oe"], 0)
        self.assertTrue(any("purge did not end" in m for m in msgs), msgs)
        self.assertEqual(hb.variant.factor, 2)
        self.assertIsNotNone(hb._tout)

    def test_a_failed_reload_and_fallback_drop_the_outputs(self):
        """A reload whose fallback reload fails too leaves the PL unknown:
        the old TtlOut (its register object on the old FPGA) is dropped, so
        no later output command or claim-end release writes page 1; the
        commands say why."""
        from backend import BackendError
        hb, regs, msgs, seen = self._reload_hw()

        def bring_up(*a, **kw):
            raise RuntimeError("PL load failed")
        hb._bring_up = bring_up
        with self.assertRaises(BackendError):
            hb._switch_to(hb._variant_of(2), "TEST", "reload")
        self.assertIsNone(hb._tout)
        self.assertEqual(hb.ttl_out_n, 0)
        n = len(page1_writes(regs))
        with self.assertRaises(BackendError) as cm:
            hb.ttl_out_set(0xFF, 0)
        self.assertIn("no TTL outputs", str(cm.exception))
        self.assertIn("PL load failed", str(cm.exception))
        hb.ttl_out_release("claim released")
        self.assertEqual(len(page1_writes(regs)), n)

    def test_the_reload_after_a_failed_retune_and_retune_back(self):
        """The last-resort reload (the retune and the retune back both
        failed) disables and flushes the old FPGA's outputs first, as every
        other reload does, and says so."""
        hb, regs, msgs, seen = self._reload_hw()
        hb.ttl_out_set(0xFF, 0)
        hb._tout.driven_outside = lambda m: []
        hb.ttl_out_enable(0x01)
        hb.ttl_out_queue([(regs.time + 4000, 1, 1)])

        def retune_hw(v):
            raise RuntimeError("MMCM did not lock")
        hb._retune_hw = retune_hw
        from backend import BackendError
        with self.assertRaises(BackendError):
            hb._retune_to(hb._variant_of(4))
        self.assertEqual(seen["oe"], 0)
        self.assertEqual(seen["queued"], 0)
        self.assertTrue(any("[o] TTL outputs: reload: OE 0 (high-Z)" in m for m in msgs), msgs)


class PurgeRule(unittest.TestCase):
    """The only safe rule after an adc-side change (a
    hold, a load, the converter reset) is "EPOCH [23:16] moved, then BUSY
    clear": BUSY rises only once the status snapshot that carries the
    change reaches the register side, so right after the change it can
    still read 0. The model's writer view lags by out_r_lag accesses (time
    passing, out_elapse, ends the lag) and a purge reads busy for
    out_purge_lag accesses."""

    def _seen(self, regs):
        """(the writer has seen every adc-side change, busy, queued)"""
        return regs.r_wr == regs.r_adc(), regs.out_busy(), len(regs.out_fifo)

    def test_clock_not_touched_before_the_hold_purge_is_over(self):
        """F1: the hold confirmed, its purge not yet seen by the writer (busy
        reads 0) or still draining: the MMCM is touched only after the purge
        count has moved and busy is clear (and the queue is empty)."""
        for r_lag, p_lag in ((3, 0), (0, 5), (3, 5)):
            hb, regs, msgs = stub_hw(out=8)
            hb._tout._sleep = regs.out_elapse
            regs.out_r_lag, regs.out_purge_lag = r_lag, p_lag
            hb.ttl_out_queue([(9000, 1, 1), (9100, 1, 0)])
            p0, at_clock = regs.out_purges, []
            inner = hb._retune_hw

            def retune_hw(v, inner=inner, regs=regs, at_clock=at_clock):
                at_clock.append(self._seen(regs) + ((regs.out_purges - p0) & 0xFF,))
                inner(v)
            hb._retune_hw = retune_hw
            hb._retune_to(hb._variant_of(4))
            self.assertEqual(at_clock, [(True, False, 0, 1)], (r_lag, p_lag))
            # F2: after_change waits for the LOAD's purge too (not satisfied by the hold's)
            self.assertEqual(self._seen(regs), (True, False, 0), (r_lag, p_lag))
            self.assertEqual((regs.out_purges - p0) & 0xFF, 2, (r_lag, p_lag))
            self.assertTrue(any("retune: 2 queued event(s) discarded" in m for m in msgs), msgs)
            t = regs.time + 400
            hb.ttl_out_queue([(t, 2, 2)])
            regs.out_step(t)
            self.assertEqual((regs.out_c["executed"], regs.out_c["busy"]), (1, 0), (r_lag, p_lag))

    def test_purge_that_never_ends_refuses_the_clock_change(self):
        """F1: bounded; a clear error; the hold written off again; the clock
        untouched; then BUSY stuck is visible (get_ttl_out stuck=1) and every
        push is refused with that reason until the purge is over."""
        hb, regs, msgs = stub_hw(out=8)
        regs.out_purge_lag = 10 ** 9
        hb.ttl_out_queue([(9000, 1, 1)])
        from backend import BackendError
        with self.assertRaises(BackendError) as cm:
            hb._retune_to(hb._variant_of(4))
        self.assertIn("clock change refused before the clock was touched", str(cm.exception))
        self.assertIn("purge", str(cm.exception))
        self.assertNotIn("MMCM", [o for o, _ in regs.log])
        self.assertEqual(regs.read(eth100g.STR_TTL_HOLD) & 1, 0)
        self.assertEqual(hb.variant.factor, 2)
        st = hb.ttl_out_status()
        self.assertEqual(st["stuck"], 1)
        self.assertTrue(st["stuck_why"])
        self.assertTrue(any("STUCK" in m for m in msgs), msgs)
        regs.log.clear()
        with self.assertRaises(BackendError) as cm:
            hb.ttl_out_queue([(20000, 2, 2)])
        self.assertIn("stuck", str(cm.exception))
        self.assertIn("reload", str(cm.exception))             # the recovery named
        self.assertEqual([o for o, _ in page1_writes(regs)], [])
        # the adc side comes back (the purge ends): the next command recovers
        regs.out_purge_lag, regs._busy_left = 0, 1
        hb.ttl_out_queue([(20000, 2, 2)])
        self.assertEqual(hb.ttl_out_status()["stuck"], 0)
        self.assertTrue(any("recovered" in m for m in msgs), msgs)

    def test_reload_with_a_purge_that_never_ends(self):
        """F1 on _reload: the new FPGA up, its hold's purge never ends: the
        reload fails (BackendError) with the hold off and the time not loaded."""
        hb, regs, msgs = stub_hw(out=8)
        eth = hb.eth

        def bring_up(bitstream, load, rx_freqs, tx_freqs, refclk, variant):
            hb.eth = eth
            regs.reset()
            hb.variant, hb.rx_decim, hb.tx_interp = variant, variant.factor, variant.factor
            hb._ttl_bring_up(msgs.append)
            hb._ttl_out_bring_up(msgs.append)
            regs.out_purge_lag = 10 ** 9
            regs.log.clear()
        hb._bring_up = bring_up
        hb._rx_freq_mem, hb._tx_freq_mem, hb._default_rx_freq, hb._default_tx_freq = {}, {}, 6e8, 6e8
        hb._refclk = False
        from backend import BackendError
        with self.assertRaises(BackendError) as cm:
            hb._reload(hb._variant_of(8), dict(rx_cfg=None, tx_cfg=None, rx_gain={}, tx_gain={}, time=None))
        self.assertIn("purge", str(cm.exception))
        self.assertNotIn("load", order(regs))
        self.assertNotIn(("MMCM", 8, "held"), order(regs))
        self.assertEqual(regs.read(eth100g.STR_TTL_HOLD) & 1, 0)

    def test_after_change_waits_for_every_change_in_flight(self):
        """F2: one purge over (the count moved, busy clear) while another
        change is still on its way in a status snapshot: after_change looks
        again a snapshot later and waits for that purge too."""
        hb, regs, msgs = stub_hw(out=8)
        t = hb._tout
        t._sleep = regs.out_elapse
        snap = t.before_change()
        regs.tbgen += 1                              # change A: seen at once, purged
        hb.eth.ttl_out_epoch()
        regs.out_r_lag, regs.out_purge_lag = 50, 4
        regs.tbgen += 1                              # change B: not yet seen by the writer
        t.after_change(snap, "test")
        self.assertEqual(self._seen(regs), (True, False, 0))
        self.assertEqual((regs.out_purges - ((snap["epoch"] >> 16) & 0xFF)) & 0xFF, 2)

    def test_batch_pushed_in_the_snapshot_window_is_refused(self):
        """F2: a time base change lands just before a batch; BUSY still reads
        0 (the snapshot is on its way), the pushes are accepted and then
        purged. The daemon judges the batch only after a snapshot has had
        time to arrive: ERR (flushed), never OK for events that cannot run."""
        be, c, s = out_core()
        r = be.regs
        be._tout._sleep = r.out_elapse
        r.out_r_lag = 50
        r.tbgen += 1                                  # a time base change the daemon did not make
        rep = c.handle_line(s, "ttl_out_seq 100000,1,1 200000,1,0")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertIn("time base changed", rep)
        self.assertEqual(r.out_fifo, [])

    def test_flush_follows_the_rule(self):
        """F2: ttl_out_flush returns once a purge after the FLUSH is complete
        (count moved, busy clear); one that never ends: ERR, stuck."""
        be, c, s = out_core()
        r = be.regs
        r.out_purge_lag = 4
        p0 = r.out_purges
        self.assertEqual(c.handle_line(s, "ttl_out_flush"), "OK")
        self.assertEqual(((r.out_purges - p0) & 0xFF, r.out_busy()), (1, False))
        r.out_purge_lag = 10 ** 9
        rep = c.handle_line(s, "ttl_out_flush")
        self.assertTrue(rep.startswith("ERR"), rep)
        self.assertIn("stuck", rep)
        self.assertEqual(kv(c.handle_line(s, "get_ttl_out"))["stuck"], "1")


class SafeState(unittest.TestCase):
    def _use(self, c, s):
        for cmd in ("ttl_out_enable 255", "set_ttl_out 255 165", "set_ttl_out_mode apply_late",
                    "ttl_out_seq 100000,1,0 200000,1,1"):
            self.assertTrue(c.handle_line(s, cmd).startswith("OK"), cmd)

    def test_claim_end_new_claim_and_exit(self):
        for end in ("unclaim", "disconnect", "close"):
            be, c, s = out_core()
            r = be.regs
            self._use(c, s)
            if end == "unclaim":
                c.handle_line(s, "unclaim")
            elif end == "disconnect":
                c.disconnect(s)
            else:
                be.close()
            self.assertEqual((r.out_oe, r.out_levels, r.out_mode, len(r.out_fifo)), (0, 0, 0, 0), end)
            self.assertTrue(any("2 queued event(s) flushed, levels 0, OE 0" in m for m in be.msgs), end)

    def test_keep(self):
        be, c, s = out_core(keep=True)
        r = be.regs
        self._use(c, s)
        c.handle_line(s, "unclaim")
        self.assertEqual((r.out_oe, r.out_levels, r.out_mode, len(r.out_fifo)), (255, 165, 0, 0))
        s2 = Session("198.51.100.8:40001", "192.0.2.1")
        c.handle_line(s2, "claim")                 # a new session: kept too
        self.assertEqual((r.out_oe, r.out_levels), (255, 165))
        self.assertEqual(kv(c.handle_line(s2, "get_ttl_out"))["keep"], "1")
        be.close()
        self.assertEqual((r.out_oe, r.out_levels), (255, 165))

    def test_new_claim_after_a_dead_session(self):
        """A claim when nobody holds it: the safe state (a session that left
        without a release, e.g. a daemon restarted with --no-load)."""
        be, c, s = ttl_core(out=8)
        be.regs.out_oe, be.regs.out_levels = 3, 3
        c.handle_line(s, "claim")
        self.assertEqual((be.regs.out_oe, be.regs.out_levels), (0, 0))

    def test_bring_up_and_no_load(self):
        from hw_backend import HwBackend
        hb, regs, msgs = stub_hw(out=8)
        self.assertTrue(any("[o] TTL outputs: 8 on PMOD1_0..7" in m and "high-Z" in m for m in msgs), msgs)
        regs.out_oe, regs.out_levels, regs.out_mode = 7, 7, 1
        regs.out_fifo.append((1 << 40, 1, 1, regs.out_f, regs.r_wr))
        regs.log.clear()
        HwBackend._ttl_quiet_attached(hb.eth, eth_of=lambda x: x)        # --no-load: flushed, mode kept
        self.assertIn((E.STR_TTL_OUT_CTRL, E.TTL_OUT_APPLY_LATE | E.TTL_OUT_FLUSH), regs.log)
        self.assertEqual(regs.out_fifo, [])
        hb._ttl_out_bring_up(msgs.append)                                # then the safe state
        self.assertEqual((regs.out_oe, regs.out_levels, regs.out_mode), (0, 0, 0))
        hb2, regs2, msgs2 = stub_hw(out=8, keep=True)
        regs2.out_oe = regs2.out_levels = 9
        hb2._ttl_out_bring_up(msgs2.append)
        self.assertEqual((regs2.out_oe, regs2.out_levels), (9, 9))
        self.assertTrue(any("levels and OE kept (--keep-ttl-out)" in m for m in msgs2))

    def test_option_and_config(self):
        import board_config
        import uhd_rfsoc_daemon
        a = uhd_rfsoc_daemon.build_argparser().parse_args(["--keep-ttl-out"])
        self.assertTrue(a.keep_ttl_out)
        self.assertFalse(uhd_rfsoc_daemon.build_argparser().parse_args([]).keep_ttl_out)
        self.assertEqual(board_config.parse("keep_ttl_out = 1\n")["keep_ttl_out"], "1")
        with self.assertRaises(board_config.ConfigError):
            board_config.parse("keep_ttl_out = maybe\n")
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".conf", delete=False) as f:
            f.write("data_ip = 192.0.2.2\nkeep_ttl_out = yes\n")
        try:
            self.assertEqual(board_config.keep_ttl_out(False, config=f.name), (True, f.name))
            self.assertEqual(board_config.keep_ttl_out(True, config=f.name)[1], "--keep-ttl-out")
        finally:
            os.unlink(f.name)


class PinRoles(unittest.TestCase):
    def test_names(self):
        self.assertEqual([ttl_out.input_pins(8, "zcu216"), ttl_out.input_pins(0, "zcu216"),
                          ttl_out.input_pins(8, "rfsoc4x2")],
                         ["pmod0", "none", "none"])
        self.assertEqual(ttl_out.pin_name("pmod0", 3), "PMOD0_3")
        self.assertEqual(ttl_out.pin_name("none", 3), "input 3")
        self.assertEqual(ttl_out.pins_range("pmod0", 8), "PMOD0_0..7")

    def test_bring_up_log_names_the_pins(self):
        hb, regs, msgs = stub_hw()
        self.assertTrue(any("8 event inputs on PMOD0_0..7 (input i = PMOD0_i; all alike)" in m
                            for m in msgs), msgs)
        self.assertEqual(hb.ttl_pins, "pmod0")


class HostTools(unittest.TestCase):
    """host/tools/ttl_out_check.py and ttl_loop_check.py: their --selftest
    (the first against this daemon's ControlCore over TCP on the register
    model above, the second on a fake device with known answers; each with
    negative cases)."""

    def _run(self, tool, word):
        import subprocess
        path = os.path.join(HERE, "..", "..", "..", "host", "tools", tool)
        r = subprocess.run([sys.executable, path, "--selftest"], capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(word + " PASS", r.stdout)
        return r.stdout

    def test_ttl_out_check(self):
        out = self._run("ttl_out_check.py", "TTL_OUT_SELFTEST")
        self.assertIn("TTL_OUT_CHECK PASS", out)
        self.assertIn("negative case (events executed late): FAIL as expected", out)
        # the daemon's 20 ns rule is live in the fake (25 ticks at 1.25 GHz): the
        # tool's pulse is at the floor and a narrower one is refused
        self.assertIn("ok   pulse: width 28 ticks (floor min_pin_ticks 25)", out)
        self.assertIn("ok   minimum: a 24-tick pulse: ttl_out_pulse: ERR", out)
        self.assertIn("negative case (pins driven from outside): reported, never enabled", out)
        self.assertIn("negative case (Ctrl-C while a pin is driven): OE 0 afterwards", out)

    def test_ttl_check_stream_verdict(self):
        """ttl_check.py's stream check: a run with events and an events-off
        reference run of the same stream. Either one unclean fails the
        check, and the line says which (an underflowing stream never passes
        because the reference underflowed too)."""
        import importlib.util
        import threading
        from types import SimpleNamespace
        path = os.path.join(HERE, "..", "..", "..", "host", "tools", "ttl_check.py")
        spec = importlib.util.spec_from_file_location("ttl_check_under_test", path)
        tc = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(tc)
        runs = []

        class Stream:
            def __init__(self, usrp, nch, st=None):
                self.st, self.stop_ev = object(), threading.Event()

            def start(self):
                pass

            def join(self, t):
                pass

            def result(self, rate):
                return dict(clean=runs.pop(0))
        tc.Rx = tc.Tx = Stream
        tc.gen_run = lambda *a, **k: None
        tc.gen_check = lambda *a: dict(ok=True)
        ttl = SimpleNamespace(off=lambda: None)
        a = SimpleNamespace(secs=0, period_us=100, inputs=1, n=4)
        import contextlib
        import io
        for off, on, ok, word in ((True, True, True, "clean"),
                                  (True, False, False, "only with events"),
                                  (False, False, False, "events-off reference run"),
                                  (False, True, False, "events-off reference run")):
            runs[:] = [off, on]
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rec = tc.stream_check(None, ttl, 1, 4, 1, 1e6, "tx", a)
            self.assertEqual(rec["ok"], ok, (off, on, rec))
            self.assertIn(word, rec["stream_verdict"], (off, on))
            if not ok:
                self.assertIn("tx: FAIL", out.getvalue(), (off, on))

    def test_ttl_loop_check(self):
        out = self._run("ttl_loop_check.py", "TTL_LOOP_SELFTEST")
        self.assertIn("smallest D never late: 150.0 us (adaptive)", out)
        self.assertIn("the 20 ns rule: a one-beat pulse refused; the width sweep started at 3 beat(s)", out)
        self.assertIn("negative case (nothing wired, signals that start after the idle watch", out)


if __name__ == "__main__":
    unittest.main()
