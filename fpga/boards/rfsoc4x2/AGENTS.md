# AGENTS.md — fpga/boards/rfsoc4x2

Design rules and board facts of the RFSoC 4x2 builds; the flow rules are in
`../../AGENTS.md`. What differs from the ZCU216 (`../zcu216/AGENTS.md`):

- Designs: `block_designs/rfsoc4x2_uhd_v49/` (250 MHz family, fs 5000 and
  4800) and
  `block_designs/rfsoc4x2_uhd_v49_245m76/` (245.76 MHz family, fs 4915.2,
  PL_CLK 122.88 MHz, SYSREF 7.68 MHz; Protocol §8a). Non-Xilinx IP:
  `fpga/ip/repo/uhd_ip` and the two I/Q joiners in `fpga/ip/repo`
  (`dual_rf_adc_iq_merger` for N = 1, `dual_channel_rf_adc_iq_packer` for
  N = 2; `board_ip_repos`).
- Part `xczu48dr-ffvg1517-2-e`, board part `realdigital.org:rfsoc4x2:part0:1.0`
  from `board_files/` (`board_files` in `board.tcl`). The PS is the board
  preset (`apply_board_preset`) plus what the design uses: HPM0_LPD only
  (128 bit; registers at 0x8000_0000), pl_clk0 100 MHz, one fabric reset,
  IRQ0/1. On PYNQ the boot firmware configures the PS; the bitstream's PS
  settings matter for the `.hwh` (PL clock) and correctness.
- The RF-ADC tiles are DUAL: I and Q leave on separate slices with S samples
  per clock. Fabric = fs / F / S; ADC Data_Width = S, DAC Data_Width = 2S
  (the ZCU216 formula is off by 2x here). `v49_rfdc_creation` creates the
  RFDC at the build's geometry (Outclk fs/128, written to 3 decimals rounded
  half up, as the IP lists it), `apply_geometry` / `verify_rate_variant`
  as on the ZCU216.
- Geometry rows (`v49_geometry`): 1ch S = 8 (256-bit beat); 2ch F2 at S = 8
  (512-bit beat), the other 2ch rows at S = 4 (256-bit); the 245.76 MHz
  design's 2ch rows are all S = 8. The 2ch template is the F2 row at every
  fs (`builds.txt`): 2 x 2500 / 2457.6 / 2400 MS/s in sc8, the next factor
  (1666.67 MS/s at fs 5000) in sc12, 1250 MS/s and below in sc16, all on the
  512-bit beat, so no 2ch rate of a prebuilt set streams RX fc32 (Protocol
  §10). The 2ch F >= 4 rows at fs 5000 are fixed `ladder` builds on a
  256-bit beat, which do (625 MS/s and below); installed next to the
  template, the daemon uses one for its rate (Protocol §8).
- Channel map (the SMA ports PYNQ's base overlay uses): ch0 DAC s20 / ADC
  tile 2 (m20 I, m21 Q); ch1 DAC s00 / ADC tile 0 (m02 I, m03 Q)
  (`v49_channel_slices`; `rfsoc/server/boards.py`).
- 100 GbE: one QSFP28 on GTY quad 128 (X0Y4..X0Y7, CMACE4_X0Y0), cmac_100g
  built with `CMAC_LANES qsfp128` (one QPLL common). Refclk MGTREFCLK0_128
  (AA33/AA34) = the board's Si570 at 156.25 MHz from power-up: nothing
  programs it (`boards.py` gt_refclk "si570"). QSFP28 ResetL (AL21) high,
  LPMode (AN22) low, ModSelL (AK22) low, held by the generated RTL top
  (`board_top_ties`). Pins: Real Digital's RFSoC4x2-BSP constraints and
  PYNQ's RFSoC4x2 base overlay.
- Tile clock, shared by the ADCs and DACs: `dac2_clk` enters DAC tile 2 (230)
  and is forwarded to every other tile (PG269 "PLL Reference Clock
  Forwarding"; Clock_Source 6), whose PLLs make fs: 500 MHz at fs 5000, 600
  at 4800, 491.52 at 4915.2 (`v49_refclk`). `adc2_clk` is not used. Run on a
  board: 2ch, fs 5000. Against a separate bypassed-PLL clock per converter
  kind it measured 24-27 fs of jitter (26-38 before) and 1-2 dB more SINAD.
- MTS: PL_CLK (AN11/AP11) and PL_SYSREF (AP18/AR18) from the LMK04828; DAC
  and ADC tiles 0 and 2 only (MyMTS tile mask 0b0101, reference tile 2).
- Implementation strategy per build: `builds.txt` (routing-dominated paths
  in the 322 MHz CMAC domain need Performance_ExtraTimingOpt on this part;
  2ch F16 Performance_Explore).
