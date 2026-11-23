#!/usr/bin/env python3
"""I/Q->I/Q builds (Protocol §12) as the daemon reads them: the converter
mode from the RFDC parameters of the .hwh (Geometry, Variant), the channel
maps it gives, and what it refuses. Synthetic parameters with the values
Vivado 2021.1 writes into the .hwh of the fpga/boards designs (V49_MODE iq):
no board, no pynq (python3 -m unittest discover -s rfsoc/server/tests)."""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import boards  # noqa: E402
from hw_backend import Geometry, Variant, geo_iq  # noqa: E402


def zcu216_params(mode="iq", factor=2, dw=8):
    """Every ADC and DAC slice enabled at fs 2500, as zcu216_uhd_v49 builds
    them; iq: each tile's blocks 0/1 and 2/3 paired (I fine, Q off)."""
    p = {"C_High_Speed_ADC": "0"}
    fab = 2500.0 / factor / (dw / 2)
    for t in range(4):
        for k in ("ADC", "DAC"):
            p.update({f"C_{k}{t}_Sampling_Rate": "2.5", f"C_{k}{t}_Refclk_Freq": "2500.000",
                      f"C_{k}{t}_PLL_Enable": "false", f"C_{k}{t}_Fabric_Freq": f"{fab:.3f}"})
        for b in range(4):
            for k, fk in (("ADC", "Decimation"), ("DAC", "Interpolation")):
                p[f"C_{k}_Slice{t}{b}_Enable"] = "true"
                p[f"C_{k}_{fk}_Mode{t}{b}"] = str(factor)
                p[f"C_{k}_Data_Width{t}{b}"] = str(dw)
                p[f"C_{k}_Mixer_Mode{t}{b}"] = "1" if mode == "iq" else "0"
                p[f"C_{k}_Mixer_Type{t}{b}"] = "3" if mode == "iq" and b % 2 else "2"
    return p


def rfsoc4x2_params(mode="iq"):
    """The 2ch F4 template at fs 5000 (S = 4) as rfsoc4x2_uhd_v49 builds it:
    dual ADC tiles 0 and 2 with both converters (slices 0-3), tiles 1 and 3
    with one (slices 0, 1), DAC block 0 of each tile; iq: ADC tiles 0 and 2
    I/Q->I/Q (slices 0, 1 fine = API block 0, slices 2, 3 off = API block 1)."""
    p = {"C_High_Speed_ADC": "1"}
    for t in range(4):
        for k in ("ADC", "DAC"):
            p.update({f"C_{k}{t}_Sampling_Rate": "5.0", f"C_{k}{t}_Refclk_Freq": "5000.000",
                      f"C_{k}{t}_PLL_Enable": "false", f"C_{k}{t}_Fabric_Freq": "312.500"})
        for b in range(4 if t in (0, 2) else 2):
            iq = mode == "iq" and t in (0, 2)
            p.update({f"C_ADC_Slice{t}{b}_Enable": "true", f"C_ADC_Decimation_Mode{t}{b}": "4",
                      f"C_ADC_Data_Width{t}{b}": "4", f"C_ADC_Mixer_Mode{t}{b}": "1" if iq else "0",
                      f"C_ADC_Mixer_Type{t}{b}": "3" if iq and b >= 2 else "2"})
        p.update({f"C_DAC_Slice{t}0_Enable": "true", f"C_DAC_Interpolation_Mode{t}0": "4",
                  f"C_DAC_Data_Width{t}0": "8", f"C_DAC_Mixer_Mode{t}0": "0",
                  f"C_DAC_Mixer_Type{t}0": "2"})
    return p


class IqBuilds(unittest.TestCase):
    def test_zcu216_iq(self):
        z = boards.get_board("zcu216")
        geo = Geometry(zcu216_params(), z)
        self.assertEqual(geo.check(), [])
        self.assertEqual(geo_iq(geo), (True, True))
        i, q = geo.iq_blocks("adc")
        self.assertEqual(sorted(i), [(t, b) for t in range(4) for b in (0, 2)])
        self.assertEqual(sorted(q), [(t, b) for t in range(4) for b in (1, 3)])
        v = Variant("zcu216_v49iq_2ch_qsfp_f2_fs2500.bit", geo, board=z)
        self.assertEqual((v.mode, v.rx_iq, v.tx_iq, v.nch), ("iq", True, True, 2))
        self.assertEqual(v.rx_blocks, [(0, 0), (0, 2)])
        self.assertEqual(v.tx_slices, [(0, 0), (0, 2)])
        self.assertEqual((v.rate, v.beat_slots), (1.25e9, 8))     # as the real 2ch build
        self.assertEqual(v.mkey, ("iq", 2, 1.25e9))
        # 8 channels = all 16 converters at DW 4, F4
        v8 = Variant("zcu216_v49iq_8ch_qsfp_f4_fs2500.bit",
                     Geometry(zcu216_params(factor=4, dw=4), z), board=z)
        self.assertEqual(v8.rx_blocks[-1], (3, 2))
        self.assertEqual(v8.beat_slots, 16)

    def test_zcu216_refusals(self):
        z = boards.get_board("zcu216")
        geo = Geometry(zcu216_params(), z)
        with self.assertRaisesRegex(RuntimeError, "named as a real build"):
            Variant("zcu216_v49_2ch_qsfp_f2_fs2500.bit", geo, board=z)
        with self.assertRaisesRegex(RuntimeError, "named as a iq build"):
            Variant("zcu216_v49iq_2ch_qsfp_f2_fs2500.bit", Geometry(zcu216_params("real"), z), board=z)
        with self.assertRaisesRegex(RuntimeError, r"not in 1\.\.8"):
            Variant("zcu216_v49iq_16ch_qsfp_f8_fs2500.bit", geo, nch=16, board=z)
        # an I converter without its Q converter
        p = zcu216_params()
        p["C_ADC_Mixer_Type01"] = "2"
        self.assertTrue(any("pairs incomplete" in m for m in Geometry(p, z).check()))

    def test_zcu216_real_unchanged(self):
        z = boards.get_board("zcu216")
        v = Variant("zcu216_v49_4ch_qsfp_f2_fs2500.bit", Geometry(zcu216_params("real"), z), board=z)
        self.assertEqual((v.mode, v.rx_iq, v.tx_iq), ("real", False, False))
        self.assertEqual(v.rx_blocks, [(0, 0), (0, 1), (0, 2), (0, 3)])

    def test_rfsoc4x2_iq_rx_only(self):
        r = boards.get_board("rfsoc4x2")
        geo = Geometry(rfsoc4x2_params(), r)
        self.assertEqual(geo.check(), [])
        self.assertEqual(geo_iq(geo), (True, False))
        self.assertEqual(sorted(geo.iq_blocks("adc")[0]), [(0, 0), (2, 0)])
        self.assertEqual(sorted(geo.iq_blocks("adc")[1]), [(0, 1), (2, 1)])
        v = Variant("rfsoc4x2_v49iq_2ch_qsfp_f4_fs5000.bit", geo, board=r)
        self.assertEqual((v.mode, v.rx_iq, v.tx_iq), ("iq", True, False))
        self.assertEqual(v.rx_blocks, [(2, 0), (0, 0)])       # I converters vin2_01, vin0_01
        self.assertEqual(v.tx_slices, [(2, 0), (0, 0)])       # DACs unchanged
        self.assertEqual((v.rate, v.beat_slots), (1.25e9, 8))
        # the real build of the same (N, rate): channel 1 is converter 1 of tile 0
        vr = Variant("rfsoc4x2_v49_2ch_qsfp_f4_fs5000.bit", Geometry(rfsoc4x2_params("real"), r), board=r)
        self.assertEqual((vr.mode, vr.rx_blocks), ("real", [(2, 0), (0, 1)]))
        self.assertEqual(vr.key, v.key)
        self.assertNotEqual(vr.mkey, v.mkey)

    def test_rfsoc4x2_no_tx_pair(self):
        r = boards.get_board("rfsoc4x2")
        p = rfsoc4x2_params()
        # a DAC I/Q pair (blocks 0 and 1) the board cannot reach
        p.update({"C_DAC_Slice01_Enable": "true", "C_DAC_Interpolation_Mode01": "4",
                  "C_DAC_Data_Width01": "8", "C_DAC_Mixer_Mode00": "1", "C_DAC_Mixer_Mode01": "1",
                  "C_DAC_Mixer_Type01": "3"})
        with self.assertRaisesRegex(RuntimeError, "DAC side, where the RFSoC4x2 has no I/Q pair"):
            Variant("rfsoc4x2_v49iq_2ch_qsfp_f4_fs5000.bit", Geometry(p, r), board=r)


if __name__ == "__main__":
    unittest.main()
