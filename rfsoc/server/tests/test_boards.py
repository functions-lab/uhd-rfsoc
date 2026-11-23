#!/usr/bin/env python3
"""The board table (boards.py): channel maps, bitstream names, detection.
Pins what the bring-up and the .hwh scan rely on; a new board gets its own
case here."""
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import boards  # noqa: E402


class Boards(unittest.TestCase):
    def test_zcu216_channel_map(self):
        b = boards.get_board("zcu216")
        # Protocol §9: channel c = tile c // 4, block c % 4, one slice per ADC
        for c in range(16):
            self.assertEqual(b.dac_slice(c), (c // 4, c % 4))
            self.assertEqual(b.adc_slices(c), [(c // 4, c % 4)])
        self.assertEqual((b.mts_tiles, b.mts_ref_tile, b.masked_tiles), (0b1111, 1, ()))
        with self.assertRaises(ValueError):
            b.dac_slice(16)

    def test_rfsoc4x2_channel_map(self):
        b = boards.get_board("RFSoC4x2")
        # the SMA ports: ch0 DAC s20 / ADC m20 + m21, ch1 DAC s00 / ADC m02 + m03
        self.assertEqual([b.dac_slice(c) for c in (0, 1)], [(2, 0), (0, 0)])
        self.assertEqual([b.adc_slices(c) for c in (0, 1)], [[(2, 0), (2, 1)], [(0, 2), (0, 3)]])
        self.assertEqual([b.api_block(s) for s in b.adc_slices(1)], [(0, 1), (0, 1)])
        self.assertEqual((b.mts_tiles, b.mts_ref_tile, b.masked_tiles), (0b0101, 2, (1, 3)))
        self.assertEqual(b.adc_samples_per_clock(8), 8.0)
        with self.assertRaises(ValueError):
            b.adc_block(2)

    def test_iq_channel_maps(self):
        # Protocol §12: ZCU216 channel c = tile c // 2, I block 2 (c % 2),
        # Q block + 1, both directions, 8 channels
        z = boards.get_board("zcu216")
        for c in range(8):
            t, b = c // 2, 2 * (c % 2)
            self.assertEqual(z.adc_block(c, iq=True), (t, b))
            self.assertEqual(z.adc_q_block(c), (t, b + 1))
            self.assertEqual(z.adc_slices(c, iq=True), [(t, b)])
            self.assertEqual(z.dac_slice(c, iq=True), (t, b))
            self.assertEqual(z.dac_q_slice(c), (t, b + 1))
        self.assertEqual((z.channels_max(), z.channels_max(True, True)), (16, 8))
        with self.assertRaises(ValueError):
            z.adc_block(8, iq=True)
        # RFSoC 4x2: RX only, the two converters of ADC tiles 2 and 0
        # (I = API block 0 = slices 0, 1; Q = API block 1); no DAC pair
        r = boards.get_board("rfsoc4x2")
        self.assertEqual([r.adc_block(c, iq=True) for c in (0, 1)], [(2, 0), (0, 0)])
        self.assertEqual([r.adc_q_block(c) for c in (0, 1)], [(2, 1), (0, 1)])
        self.assertEqual([r.adc_slices(c, iq=True) for c in (0, 1)],
                         [[(2, 0), (2, 1)], [(0, 0), (0, 1)]])
        self.assertTrue(r.has_iq(rx=True))
        self.assertFalse(r.has_iq(rx=False))
        self.assertEqual((r.channels_max(rx_iq=True), r.channels_max(tx_iq=True)), (2, 0))
        with self.assertRaises(ValueError):
            r.dac_slice(0, iq=True)

    def test_bitstream_names(self):
        z = boards.BOARDS["ZCU216"]
        self.assertEqual(z.name_channels("zcu216_v49iq_8ch_qsfp_f4_fs2500.bit"), 8)
        self.assertEqual(z.name_mode("zcu216_v49iq_8ch_qsfp_f4_fs2500.bit"), "iq")
        self.assertEqual(z.name_mode("zcu216_v49_8ch_qsfp_f4_fs2500"), "real")
        self.assertIsNone(z.name_mode("rfsoc4x2_v49iq_1ch_qsfp_f2_fs5000"))
        self.assertIs(boards.board_of_bitstream("rfsoc4x2_v49iq_2ch_qsfp_f4_fs5000.bit"),
                      boards.BOARDS["RFSOC4X2"])
        self.assertIs(boards.board_of_bitstream("zcu216_v49_4ch_qsfp_f2_fs2500.bit"),
                      boards.BOARDS["ZCU216"])
        self.assertIs(boards.board_of_bitstream("rfsoc4x2_v49_2ch_qsfp_f4_fs5000"),
                      boards.BOARDS["RFSOC4X2"])
        self.assertIsNone(boards.board_of_bitstream("base.bit"))
        self.assertEqual(boards.BOARDS["ZCU216"].name_channels("zcu216_v49_16ch_qsfp_f8_fs2457p6.bit"), 16)
        for b in boards.BOARDS.values():
            self.assertTrue(os.path.basename(b.default_bitstream).startswith(b.prefix + "_v49_1ch_qsfp"))

    def test_detect(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertIs(boards.detect_board(d), boards.BOARDS[boards.DEFAULT_BOARD])
            open(os.path.join(d, "rfsoc4x2_v49iq_1ch_qsfp_f2_fs5000.bit"), "w").close()
            self.assertIs(boards.detect_board(d), boards.BOARDS["RFSOC4X2"])   # an I/Q build alone
            open(os.path.join(d, "rfsoc4x2_v49_1ch_qsfp_f2_fs5000.bit"), "w").close()
            self.assertIs(boards.detect_board(d), boards.BOARDS["RFSOC4X2"])
            open(os.path.join(d, "zcu216_v49_1ch_qsfp_f2_fs2500.bit"), "w").close()
            with self.assertRaises(ValueError):
                boards.detect_board(d)        # two boards' builds: --board needed
            self.assertIs(boards.detect_board(d, "zcu216_v49_1ch_qsfp_f2_fs2500.bit"),
                          boards.BOARDS["ZCU216"])

    def test_every_board_has_its_clock_files(self):
        here = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        for b in boards.BOARDS.values():
            self.assertTrue(os.path.isdir(os.path.join(here, "rfsoc_lib", "xrfclk", b.name)), b.name)


if __name__ == "__main__":
    unittest.main()
