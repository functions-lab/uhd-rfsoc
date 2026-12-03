#!/usr/bin/env python3
"""udp_player CTRL as the daemon writes it: dac_src (CTRL[1]) is 1 in every
write after bring-up. With it 0, even for the few register writes of a
stream_setup_tx, the player's m_axis_dac is the tied-off s_axis_dma (tvalid
low): the TX low-rate chain runs dry and restarts at a phase of its own
against the timekeeper, and timed TX at the chain rates lands up to a beat
off (fpga/ip/src/uhd_ip/sim/tb_rate_loop.sv, TOGGLE 1 / 2)."""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import eth100g  # noqa: E402

PLAYER_BASE = eth100g.PLAYER[1]


class FakeMMIO:
    """Registers as plain storage; every write is logged per base."""
    log = []

    def __init__(self, base, rng):
        self.base, self.regs = base, {}

    def write(self, off, val):
        self.regs[off] = val
        FakeMMIO.log.append((self.base, off, val))

    def read(self, off):
        return self.regs.get(off, 0)


class PlayerCtrlTest(unittest.TestCase):
    def setUp(self):
        FakeMMIO.log = []
        self.eth = eth100g.Eth100G({}, mmio_factory=FakeMMIO, check_ids=False)

    def ctrl_writes(self):
        return [v for b, o, v in FakeMMIO.log if b == PLAYER_BASE and o == eth100g.PLY_CTRL]

    def assert_dac_src_kept(self, what):
        w = self.ctrl_writes()
        self.assertTrue(w, f"{what}: no CTRL write")
        for v in w:
            self.assertTrue(v & eth100g.PLY_CTRL_DAC_SRC, f"{what}: CTRL 0x{v:x} drops dac_src")
            self.assertTrue(v & eth100g.PLY_CTRL_ENABLE, f"{what}: CTRL 0x{v:x} drops enable")

    def test_player_setup_keeps_dac_src(self):
        for fmt in ("sc16", "sc8", "sc12", "fc32"):
            FakeMMIO.log = []
            self.eth.player_setup("02:11:22:33:44:55", "192.168.5.2", "1a:2b:3c:4d:5e:6f",
                                  "192.168.5.1", 49826, 512, 0x5A170000, fmt=fmt)
            self.assert_dac_src_kept(f"player_setup otw={fmt}")
            self.assertTrue(any(v & eth100g.PLY_CTRL_FLUSH for v in self.ctrl_writes()),
                            "player_setup no longer flushes")

    def test_player_stop_and_enable_keep_dac_src(self):
        self.eth.player_stop()
        self.assert_dac_src_kept("player_stop")
        FakeMMIO.log = []
        self.eth.player_enable()
        self.assert_dac_src_kept("player_enable")


if __name__ == "__main__":
    unittest.main()
