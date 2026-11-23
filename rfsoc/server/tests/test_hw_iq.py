#!/usr/bin/env python3
"""HwBackend on an I/Q->I/Q build (Protocol §12) with the xrfdc driver
faked: which blocks get the factor, the NCO, the gains and the readback,
and the per-mode NCO memory. The HwBackend methods are the real ones; only
the hardware under them (tiles and blocks) is a stand-in. No board, no
pynq (python3 -m unittest discover -s rfsoc/server/tests)."""
import os
import sys
import threading
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import boards  # noqa: E402
from hw_backend import HwBackend, Geometry, geo_iq, stream_slices  # noqa: E402
from test_iq import zcu216_params  # noqa: E402

C2C, C2R = 1, 2


class Block:
    def __init__(self, factor, mode):
        self.NyquistZone = 1
        self.DecimationFactor = self.InterpolationFactor = factor
        self.MixerSettings = {"Freq": 0.0, "MixerMode": mode}
        self.DSA = {"DisableRTS": 0, "Attenuation": 0.0}


class Tile:
    def __init__(self, factor, mode):
        self.blocks = [Block(factor, mode) for _ in range(4)]
        self.PLLConfig = {"Enabled": 0}
        self.PLLLockStatus = 1


class Status:
    def get_adc_tile_state(self, t):
        return 15

    get_dac_tile_state = get_adc_tile_state


class My:
    """The parts of rfsoc_lib.rfdc.MyRFdc the backend calls."""

    def __init__(self, factor=2, mode=C2C):
        self.adc_tiles = [Tile(factor, mode) for _ in range(4)]
        self.dac_tiles = [Tile(factor, mode) for _ in range(4)]
        self.rfdc_status = Status()
        self.ncos = []

    def config_adc_nco(self, tile, b, mhz):
        self.ncos.append(("adc", self.adc_tiles.index(tile), b, mhz))

    def config_dac_nco(self, tile, b, mhz):
        self.ncos.append(("dac", self.dac_tiles.index(tile), b, mhz))


def backend(nch=2, mode=C2C):
    """A HwBackend in the state _bring_up leaves for a ZCU216 I/Q build."""
    z = boards.get_board("zcu216")
    hb = HwBackend.__new__(HwBackend)
    hb.board, hb.geo, hb.my = z, Geometry(zcu216_params(), z), My(mode=mode)
    hb._lock = threading.RLock()
    hb._xrfdc = None
    hb.adc_rate = hb.dac_rate = 2.5e9
    hb.rx_decim = hb.tx_interp = 2
    hb.num_channels = nch
    hb.rx_iq, hb.tx_iq = geo_iq(hb.geo)
    hb.rx_chans, hb.tx_chans = stream_slices(hb.geo, nch, z)
    hb.rx_q_chans = [z.adc_q_block(c) for c in range(nch)]
    hb.tx_q_chans = [z.dac_q_slice(c) for c in range(nch)]
    hb._freq_mem, hb._nco_zone = {}, {}
    hb._rx_freq, hb._tx_freq = [0.0] * nch, [0.0] * nch
    hb._user_rx_gain, hb._rx_gain = {}, [0.0] * nch
    hb._default_rx_freq = hb._default_tx_freq = 600e6
    return hb


class HwIq(unittest.TestCase):
    def test_factor_only_on_the_i_blocks(self):
        adc, dac = backend()._enabled_blocks()
        want = [(t, b) for t in range(4) for b in (0, 2)]
        self.assertEqual((adc, dac), (want, want))

    def test_nco_is_the_offset_on_the_pair(self):
        hb = backend()
        self.assertEqual(hb.rx_freq_range(0), (-1.25e9, 1.25e9))
        f = hb._program_nco("rx", 1, -10e6)          # channel 1 = tile 0, I 2, Q 3
        self.assertAlmostEqual(f, -10e6, delta=1.0)
        kind, t, b, mhz = hb.my.ncos[-1]
        self.assertEqual((kind, t, b), ("adc", 0, 2))
        self.assertAlmostEqual(mhz, 10.0, places=5)  # RX NCO = -f
        self.assertEqual([hb.my.adc_tiles[0].blocks[i].NyquistZone for i in (2, 3)], [1, 1])
        f = hb._program_nco("tx", 0, 3e9)            # clamped to +fs/2
        self.assertEqual(f, 1.25e9)
        self.assertEqual(hb.my.ncos[-1][:3], ("dac", 0, 0))
        # remembered per direction and mode: no carrier of a real build
        self.assertAlmostEqual(hb._fmem("rx", True)[1], -10e6, delta=1.0)
        self.assertEqual(hb._fmem("rx", False), {})
        self.assertEqual((hb._default_freq("rx", True), hb._default_freq("rx", False)), (0.0, 600e6))

    def test_gain_on_both_converters(self):
        hb = backend()
        self.assertEqual(hb.set_rx_gain(1, -5.0), -5.0)
        self.assertEqual([hb.my.adc_tiles[0].blocks[i].DSA["Attenuation"] for i in range(4)],
                         [0.0, 0.0, 5.0, 5.0])

    def test_readback_skips_q_and_checks_c2c(self):
        rb = backend()._readback()
        self.assertEqual(rb["factor_errors"], {})
        self.assertTrue(rb["adc_clock_ok"] and rb["dac_clock_ok"])
        # an I block that is not mixing C2C (the DAC tile reset restored
        # another mixer) refuses
        rb = backend(mode=C2R)._readback()
        self.assertIn("DAC00", rb["factor_errors"])
        self.assertIn("C2C", rb["factor_errors"]["DAC00"])


if __name__ == "__main__":
    unittest.main()
