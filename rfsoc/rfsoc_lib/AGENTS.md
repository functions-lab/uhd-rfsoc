# AGENTS.md — rfsoc_lib

What a change here must keep (the daemon, `../server/hw_backend.py`, is the
only caller of the bring-up; `README.md` maps the modules).

- **One configuration dict.** `rfdc.py` and `rfdc_task.py` read the
  module-global `rfdc_config.RFDC_CONFIG` whatever the board. The daemon
  copies the board's clock limits (`RFSOC4X2_MIN_MAX_CONFIG`) and then the
  loaded build's geometry (`NEW_CONFIG`: fs, factor, NCOs, PL clock) into
  it before `RfdcTask`. Per-tile / per-block keys (`DACNCO<t><b>`,
  `ADCDecimFactor<t><b>`, ...) fall back to the flat ones (`RfdcConfig`).
- **The bring-up is `RfdcTask.run()`, in this order:** clock chips
  (`set_external_clocks`: always, so a run depends on its own
  configuration), `relock_pl_mmcm` (a clock-family change leaves the MTS
  MMCM unlocked), tile power-up (`MyRFdc.init`; the LMX2594 output is the
  shared reference of the tile PLLs, or fs itself on a build with the PLLs
  bypassed: the ZCU111's, and Gen3 ones from before the shared clock), block configuration (`setup`), NCOs. MTS is the daemon's,
  after the task (`MyMTS`), because it must end locked.
- **CWD = the library root** during `set_external_clocks` (the register
  files are `./rfsoc_lib/xrfclk/<board>/`); `xrfclk` needs `$BOARD`
  (`run_daemon.sh` sets both). `clock_plan` itself needs neither and is
  what the daemon's bitstream scan calls off the board.
- **Never rewrite an unchanged factor.** `XRFdc_SetDecimationFactor` /
  `SetInterpolationFactor` re-derive the fabric word width even when the
  value is unchanged, which breaks the compiled Data_Width gearbox; the
  guards in `config_adc_block` / `config_dac_block` stay. The daemon's
  run-time retune writes the factor and then puts the compiled
  `FabRdVldWords` / `FabWrVldWords` back.
- **MTS resets undo two things.** `MyMTS.init_tile_sync` resets the MTS
  clocking wizard (MMCM back to the build's frequency) and the DAC tiles
  (interpolation back to the build's). The `after_clkwiz_reset` /
  `after_dac_reset` hooks exist so a retune can put its own values back
  inside the sync; keep them.
- **A DAC tile reset stops the ADC tiles' clock** on a build whose ADC tiles
  take it from a DAC tile (Protocol §8a): the daemon restarts them in
  `after_dac_reset`, before the ADC side syncs.
- `RFSOC_MTS_TARGET="<dac>,<adc>"` (environment) sets a fixed MTS target
  latency instead of -1 (align to the slowest tile); opt-in, not yet
  characterised. `RFDC_CONFIG['NCOEventSource'] = "SYSREF"` applies
  mixer updates on a SYSREF edge instead of per tile (groundwork for
  cross-tile NCO phase, Protocol §3d); the daemon does not set it.
- `clk_wiz.mmcm_exact` must give the same (D, M, O) the FPGA build's
  `v49_clk_exact` gives (`fpga/boards/`): a factor the MMCM cannot make
  exactly from the build's PL clock is not offered.
- **Clock register files: every board has its directory, all tracked**
  (`xrfclk/<Board.name>/`; a build whose pair is missing is skipped at the
  daemon's scan):
  - `ZCU216/`: both LMK04828 plans (plain and `_ext`), LMX2594 for fs 2500,
    2400, 2457.6 (and 1638.4, which no build uses), and the 8A34001 file.
  - `RFSoC4x2/`: both LMK04828 plans (plain and `_ext`), LMX2594 for fs
    5000, 4800, 4915.2 (and 2457.6 / 1638.4, which no build uses).
  - `ZCU208/`: the ZCU216's LMK04828 files (the same CLK104) and LMX2594
    as the RFSoC 4x2. No 8A34001 file of its own: `gt_refclk.py`
    programs it from `ZCU216/gt_refclk_8a34001_156M25.txt`.
  - These three also have the LMX2594 at the shared tile references: 500 (fs
    2500, 5000), 600 (2400, 4800) and 491.52 (2457.6, 4915.2). The files at
    fs serve builds with the tile PLLs bypassed, and the FPGA flow, which
    picks a build's clock family from them: keep both.
  - `ZCU111/`: LMK04208 (not LMK04828) + LMX2594 for its two families (fs
    4000, 3932.16). No `_ext` file: `Board.external_ref` is False and the
    board runs on its own oscillator.
- `gt_refclk.py` (ZCU216 and ZCU208; the RFSoC 4x2's and ZCU111's refclk
  is a fixed Si570):
  reads need no bus write; `program_gt_refclk` refuses a register file that
  would not give the target frequency, and is never run while the 100G
  link is in use (it restarts the GT refclk). The daemon programs it only
  when its status says the chip is unconfigured.
- Multi-tile sync needs `xrfdc.RFdc.mts_dac` / `mts_adc`; PYNQ 2.7, 3.0
  and 3.1 lack them (`../setup_board.sh` adds them). `MyMTS` assumes they exist; the
  daemon checks before any hardware is touched.
