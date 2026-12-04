# AGENTS.md — fpga/boards/zcu216

Design rules and board facts of the ZCU216 builds; the flow rules are in
`../../AGENTS.md`, the rates in Protocol §9 (top `AGENTS.md`).

- Designs: `block_designs/zcu216_uhd_v49/` (250 MHz family: LMX2594 from
  250 MHz, PL_CLK 300 MHz, SYSREF 10 MHz, fs 2500 and 2400) and
  `block_designs/zcu216_uhd_v49_245m76/` (245.76 MHz family: PL_CLK 122.88
  MHz, SYSREF 7.68 MHz, fs 2457.6; Protocol §8a). Non-Xilinx IP: only
  `fpga/ip/repo/uhd_ip`.
- `v49_geometry` (in the design tcl) is the N -> factor / Data_Width / beat /
  fabric-clock table: beats of 128 (1ch), 256 (2ch) and 512 bits (4, 8,
  16ch), fabric clock = fs / F / (Data_Width / 2) = MTS_clk_wiz clk_out1
  (`v49_clk_exact` writes an exact MMCM setting when the wizard's solver
  misses), at most 312.5 MHz (the templates: 312.5 at fs 2500, 307.2 at
  2457.6, 300 at 2400). `v49_apply_geometry` writes the row into the design,
  `verify_rate_variant` checks everything the daemon relies on.
- Run-time rate (Protocol §8): MTS_clk_wiz has dynamic reconfiguration
  (`USE_DYN_RECONFIG`, checked), so every build is a template, built and
  timed at its factor and serving every Gen3 factor above it. Data_Width,
  the beat and fs stay the build's: another fs is another bitstream.
- fs is set when the RFDC is created (`create_hier_cell_rfdc`): rewriting
  Sampling_Rate afterwards detaches tiles 0, 2, 3 from tile 1's clock
  distribution. Writing a converter mode drops Multi_Tile_Sync to false, so
  the geometry dict re-asserts it in the same `set_property`.
- Channel c = ADC/DAC tile c/4, block c%4; N > 1 joins them with
  axis_combiner / axis_broadcaster (channel-major beat) and eth100g's
  ch_interleave makes the sample-major wire order; the RX and TX
  beamformers (N >= 2) sit on the channel-major beat (Protocol §11).
- 100 GbE: the four zSFP28 cages, one CAUI-4 lane each (GTY quads 128 and
  129; `board_cmac_lanes zsfp`). Its refclk is the 8A34001, which boots
  unconfigured; the daemon programs it at bring-up
  (`fpga/ip/src/cmac_100g/AGENTS.md`).
- The RFDC comes up only through rfsoc_lib's `RfdcTask` at the compiled
  factor (`rfsoc/server/hw_backend.py`); MTS must lock before any
  measurement (the daemon refuses to serve otherwise, and retries: MTS can
  fail its first attempt after a reboot). A tile whose converter clock is
  not good is refused unless `--allow-unlocked`.
- Wiring (PMOD roles; the rule for users): PMOD0 = eight TTL INPUTS,
  PMOD1 = eight timed TTL OUTPUTS (ARTIQ-style). TTL sources to PMOD0
  pins, TTL consumers to PMOD1 pins, ground to a PMOD ground pin. 3.3 V
  logic on the headers (the level translators' header side; the FPGA bank
  88 is 1.8 V), never 5 V. Every input is alike (input 0 too); every input
  can be enabled at once (mask 255) and `get_ttl active` /
  `ttl_check.py --inputs auto` say which toggled. An unconnected PMOD pin
  reads HIGH and static (measured on a ZCU216 with an earlier image, whose
  inputs were on PMOD1: with one wire on PMOD1_0 the other seven read
  `levels=254` and gave 0 edges in 5 s). Earlier unpublished images had the
  TTL inputs on PMOD1 and no outputs; the daemon reports `info`
  `ttl_pins=pmod0` and `ttl_out=8` for the current ones.
- TTL inputs: `ttl_in[0..7]` = PMOD0_0..7 (G15 G16 H14 H15 G13 H13 J13
  J14, bank 88, LVCMOS18, false paths; pins from the ZCU216 master XDC),
  udp_streamer `TTL_N` 8, both designs (every channel count): eight plain
  TTL inputs, one 3-flop synchroniser per pin into the TTL stamper (all
  eight pins one bit-parallel path). `m_axis_ttl` + `ttl_cfg` go to
  udp_player `s_axis_ttl` / `ttl_cfg` (TTL status packets, TTL
  revision 2).
- TTL outputs (`src/ttl_out.v` in uhd_ip): `ttl_out[0..7]` = PMOD1_0..7 (L17 M17 M14
  N14 M15 N15 M16 N16, bank 88, LVCMOS18), udp_streamer `TTL_OUT_N` 8: its
  `ttl_out` gpio interface is made external, the wrapper puts an IOBUF on
  each pin (top-level port `ttl_out_tri_io[7:0]`, checked by generating the
  wrapper); value and tri-state flops in the fabric (packed
  into HDIOLOGIC with IOB / IOB_TRI_REG, whose 8 ns minimum period fails
  the pulse-width check at 312.5 MHz: a test top with ttl_out + IOBUFs on
  these pins, -4.8 ns on 16 endpoints, and earlier builds that packed
  them: WPWS -4.800); so IOB "FALSE" on them, flop -> pad bounded in the XDC
  (level <= 4.0 ns, tri-state <= 8.0 ns, set_max_delay -datapath_only; the
  test top at 312.5 MHz: 2.95 .. 3.17 ns, WPWS +1.058, all met), reported
  per pin by every build (`<name>.ttl_out_pads.rpt`), so the pin time is
  the RTL's D_OUT plus that constant, and the loopback constant C is
  measured per build on hardware; the input synchronisers' first flops
  (pin_s1) are fabric flops too (IOB "FALSE"); the read-back is a false
  path. The flow files an image as good only with setup, hold AND pulse
  width met and, with TTL outputs in the design, the pad report complete:
  pins=8, a clock-to-pad for every pin's level and tri-state path (no "-"),
  no I/O-logic flops (flow/verdicts.tcl, tclsh-tested: `make test-flow`). High-Z from configuration until TTL_OUT_OE. UNVERIFIED ON
  HARDWARE: nobody has yet driven a ZCU216 PMOD pin outward through the
  board's level shifter; the first hardware test measures whether it drives
  and its rise / fall times. Jumper J27 (open by default) would tie
  PMOD1_0 / PMOD1_1 to the MSP430: keep it open.
- The RFSoC 4x2 designs have no TTL inputs (`TTL_N` 0, udp_player
  `TTL_EN` 0) and no TTL outputs (`TTL_OUT_N` 0). The headers' numbering,
  the level shifters and their 5 V tolerance are not verified against the
  ZCU216 schematic (the XDC says so).
- Implementation strategy per build: `builds.txt` (the 512-bit-beat
  templates need Performance_ExtraTimingOpt for the 322 MHz CMAC-side paths).
