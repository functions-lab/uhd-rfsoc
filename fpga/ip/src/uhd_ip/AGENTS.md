# AGENTS.md — fpga/ip/src/uhd_ip

Working directory of the UHD data-plane IP (every board: ZCU216, RFSoC 4x2,
ZCU208, ZCU111). Read before touching `src/`.

## Layout and flow
- `src/<core>.v` — the RTL (Verilog-2001 + XPM). One module per file, no
  sub-modules, EXCEPT `tx_beamformer.v`, which instantiates the beamformer_1.0
  datapath `src/{beamformer_v1_0,beamformer_channel}.sv` (packaged together
  with it; keep those two unmodified: PIPE=1 is tx_beamformer.v's own
  re-pipelined, bit-identical copy of their arithmetic). The register map is
  in each file's header.
- `sim/` — xsim testbenches + Python checkers. Every regression replays a log
  against an exact Python model; "PASS" means bit-exact, not "looks right".
  - `run_sim.sh` (streamer) / `run_sim_player.sh` (player, and with `-d INTEG`
    streamer + player + arbiter): env knobs `FMTS` (0 sc16 1 sc8 2 sc12 3
    fc32), `WIDTHS` (128 256 512 1024), `TICK_STEPS`, `FAST`, `TXBW`, `CHAIN`.
    `run_sim_interleave.sh`, `run_sim_bf.sh` (TX beamformer, PIPE 0 and 1),
    `run_sim_rbf.sh` (RX beamformer), `run_sim_arb.sh` (axis_pkt_arb against
    its previous skid-buffer form `sim/axis_pkt_arb_skid_ref.v`, every port
    every cycle). Make targets: `sim sim-fmt sim-max sim-wide sim-interleave
    sim-bf sim-rbf sim-arb sim-gap sim-rate sim-loop` (`all` runs them all).
  - `GAP=g` [`GPH=p`] on `run_sim.sh` / `run_sim_player.sh` (`sim-gap`): the
    streamer's tvalid, the player's adc_time and DAC tready one cycle in 2^g,
    as behind the low-rate chains at depth g. A testbench process added for
    it goes LAST in its module: SV seeds each process's `$urandom` by
    declaration order, and GAP = 0 must replay the original stimulus.
  - `run_sim_rate.sh` (`sim-rate`): `rx_rate` / `tx_rate` with their real FIR
    Compiler stages (`rate_fir_ip.tcl`: a project per geometry), every depth,
    bit-exact against `check_rate.py` (whose `selftest` checks the filter
    spec), and the cadence: RX one output, TX one take, every 2^k cycles
    (`ASSERT_RX_PERIODIC` / `ASSERT_TX_PERIODIC`, "Timed start at depth k").
  - `run_sim_loop.sh` (`sim-loop`): `tb_rate_loop.sv`, TX -> RX end to end
    (udp_player -> tx_slice -> tx_rate -> a 37-cycle loop -> rx_rate ->
    udp_streamer, real FIR stages): timed impulse bursts over several chain
    releases, with or without the daemon's `stream_setup_tx` register
    sequence between bursts (`TOGGLES`: 0 none, 4 today's, 1 / 2 the one
    before the dac_src fix). `check_loop.py`: one TX -> RX delay for every
    burst, the take cadence, no late start counted.
  - `otw_ref.py` = reference sc8/sc12/fc32 converters (shared with the checkers;
    the daemon's `rfsoc/server/vrt.py` is the other reference).
- `package_ip.tcl` (`make package`) → `../../repo/uhd_ip/<core>_1.0`
  (`user.org:uhd:<core>:1.0`), the HDL copied into each IP. It refuses to save
  a core whose bus interfaces, user parameters or AXI-Lite block (`reg0`)
  differ from what the block designs connect. HDL with `[` `]` inside a Tcl
  description string breaks it (command substitution): avoid brackets there.
- `ooc_timing.tcl` (`make ooc`) — out-of-context timing for streamer / player
  at the deployed beat widths.
- `rate/` — the low-rate chains' filter (`design_hb.py` -> `rate_hb.coe`),
  their FIR Compiler contract and Gate 0 (`spike/`): "Low-rate chains" below. The hubs
  `rx_rate` / `tx_rate` are the exception to "no FIR inside": FIR Compiler
  cores cannot be packaged into them, so they expose one AXIS pair per stage
  (`m_st<i>g<g>` / `s_st<i>g<g>`) and the block designs place the FIRs.

## Rules
- After ANY change in `src/` (comments included: the packaged copy must stay
  identical): run the matching sims, then `make package`, and commit `src/`
  together with `fpga/ip/repo/uhd_ip`. A bitstream built from a stale package
  silently carries the old RTL.
- Never edit `fpga/ip/repo/uhd_ip` by hand — it is generated.
- Block designs instantiate the packaged IP, never this RTL as module
  references (rule: a block-design directory holds only `.tcl` + `.xdc`).
- The geometries that matter (N_CH, BEAT_W, converter clock) are the
  `v49_geometry` rows of the four block designs; the beamformer sims'
  `COMBOS` lists cover them — keep them in step.
- Contract changes (registers, wire format) go into the Protocol (top
  `AGENTS.md`) and the board driver (`rfsoc/server/`) in the same change.

## Key facts
- axis_pkt_arb feeds the CMAC TX, whose tready is the hard block's tx_rdy:
  late at 322 MHz. It must stay off wide enables: the output is a two-entry
  FIFO whose entries are written from the arbiter side only, tready moves just
  the read pointer and count. (An output+skid register form missed timing by
  ~0.2 ns on ~860 CE endpoints, placement-dependent.)
- RX beamformer: ch0 = sat16((Σ x_c·w_c + 2^(14+SHIFT)) >> (15+SHIFT)); SHIFT
  reset log2(N); LOAD applies W[] and SHIFT atomically; latency 7+log2(N).
  The §5 test pattern is inserted AFTER it (a pattern capture is never beamformed).
- TX beamformer: PIPE=1 (5-cycle) above a 150 MHz converter clock (every
  template), PIPE=0 (beamformer_v1_0 as is, 3-cycle) otherwise; the IP's math
  WRAPS (no saturation) — keep |x|·|w| ≤ 1.
- Format converters (FMT register) sit after the TX buffer / before the RX
  FIFO; sc16 is the unconverted path (bypass). TICK_STEP is 1 on every build
  (one tick per 32-bit slot, Protocol §9).
- Beat widths 128 / 256 / 512 carry every format the rate allows (RX fc32
  not at 512: it would need two FIFO words per clock). The cores also accept
  a 1024-bit beat, which carries sc8 ONLY (one 32-slot beat = one wire word
  per clock); no v49 build has one (Protocol §10), `make sim-wide` keeps it
  working: the streamer drops (and counts) every packet of another FMT and
  the player holds play-out.

## Low-rate chains (`rate/`, `src/rx_rate.v`, `src/tx_rate.v`)

The contract between `src/rx_rate.v` / `src/tx_rate.v`, their FIR Compiler
stages (`rate_sr_cfg`, verbatim in every block design and in
`sim/rate_fir_ip.tcl`) and the bit-exact model `sim/check_rate.py`. Measured
with FIR Compiler 7.2 (rev 16, Vivado 2021.1) in behavioural simulation.

### The filter

One half-band for every stage and both directions: `rate_hb.coe`, 63 taps
(J = 16), 18-bit integers = coefficient x 2^17, centre 65536 (made and checked
by `design_hb.py`): passband 0.4 x the output rate, ripple 0.0006 dB;
stopband from 0.6 x the output rate, 87.9 dB after quantisation.

Every stage is polyphase. The FIR Compiler core runs only the odd branch
g = h[0::2] (2J = 32 taps, symmetric), single rate; the hub adds the centre
tap (65536 = 2^16, the only non-zero tap of the other branch) as a delay:

    RX ÷2   y[m]    = sat16((fir(xe)[m] + 65536 xo[m - J] + 2^16) >>> 17)
            xe[i] = x[2i], xo[i] = x[2i + 1]
    TX ×2   y[2m]   = sat16((fir(x)[m] + 2^15) >>> 16)      (gain 2: the same integers, 16 fractional bits)
            y[2m+1] = x[m - (J - 1)]

`>>>` arithmetic (round half up), saturation to [-32768, 32767]. State is
zero after the chain reset.

### FIR Compiler configuration (rate_sr_cfg)

Stage i (1 = next to the RFDC) of a build with SPC samples per channel per
beat runs its FIR at p = SPC / 2^i samples per clock per path, in both
directions (RX: the even half of a stage input of SPC / 2^(i-1); TX: the
whole stage input). `Clock_Frequency` is a nominal 100 and
`Sample_Frequency` 100 x p: the core's architecture depends on the ratio
only. Single_Rate, Symmetric, Integer_Coefficients 18 bit, Data_Width 16,
Full_Precision out (34 bits, in 40-bit lanes, sign-extended), ARESETn,
M_DATA_Has_TREADY, S_DATA_Has_FIFO.

### tdata lanes (measured: an impulse per input lane)

Sample-major, in and out: lane = s * paths + a, sample s of the clock's
vector, path a. 16-bit input lanes, 40-bit output lanes. Paths are the I
and Q of each channel: path 2c = I, 2c + 1 = Q of channel c (of the
instance's share of the channels).

- At most 16 paths per instance: builds with 2 N_CH > 16 (16 channels) use
  G = 2 identical instances per stage, lanes 0..15 and 16..31, fed and
  enabled together (cycle-aligned; the chain sims check it bit-exact).
- One output per input (the core's zero state at reset): the hub's centre
  FIFO pairs output m with input m by count.
- **FIR Compiler pads the half-length of a symmetric filter to a multiple of
  its oversampling rate with leading zeros** (`C_COEF_FILE_LINES` of the
  generated core: 13 -> 14 at 2 cycles per sample, -> 16 at 4), which delays
  its output by that many samples: measured 1 and 3 samples with a 26-tap
  branch, independent of the input's phase. The 32-tap branch (half-length
  16) divides every time-shared rate the chains use (2, 4, 8, 16) and takes
  one multiplier at 32 and 64, so no padding: this is why the filter has 63
  taps and not the 51 the spec alone needs.
- After `aresetn` the core holds `s_axis_data_tready` low for some cycles:
  the hubs start their stages (`crst`) only once every FIR in use is ready.

### Timed start at depth k (udp_player)

`udp_player` decides a timed start two pipeline stages before a beat
reaches the DAC. Behind `tx_rate` the DAC side takes a beat one cycle in 2^k
and `adc_time` advances one beat in 2^k cycles, so the original allowance
(adc_time of the previous cycle + 2 beats) started bursts and stamped
BURST_ACK / UNDERFLOW / TIME_ERROR one beat off. `udp_streamer` now exports
`adc_tick` (its s_axis_tvalid: adc_time advances at this edge) and the player
registers adc_time + (adc_tick ? 2 : 1) beats = the adc_time of the current
cycle + 1 beat. Whenever time advances every cycle (every depth-0 build,
adc_tick = 1) that is the original value: the depth-0 regressions and the
player / integration logs are byte-identical to the original cores; `make
sim-gap` (GAP = 1..6) passes. The packaged player reads adc_tick = 1 when
it is unconnected.

BURST_ACK at depth k: the player raises it when it decides the burst's last
beat; behind `tx_rate` that beat leaves up to one low-rate beat (2^k
converter cycles, ~2 us at 1.92 MS/s) later, so the status packet can reach
the host that much before the last beat is played. Its TSF is exact. The
gap testbenches allow exactly that (`check_player.py --gap`).

The take cadence (`tx_rate`). All of the above assumes `tx_rate` takes the
player's beat at a fixed cycle relative to `adc_tick`. Taking it on the
stages' demand did not: a FIR stage below one sample per clock pulls its
input irregularly (measured, 2021.1: gaps 4..11 cycles at 2^k = 8, 4..19
at 16, 23..38 at 32 for SPC 8 at depth 5), so each burst's first beat met
the strobe of its label a beat early or late. A timed burst then played one
beat (2^k cycles) off, per burst (`tb_rate_loop`, 2ch SPC 4 depth 3: 169.9
or 173.9 samples, and an on-time burst counted late), as on an RFSoC 4x2 at
1ch 3.84 MS/s and 2ch 15.625 MS/s. A run of `tx_rate`'s input dry (the
daemon's `stream_setup_tx` once wrote CTRL without dac_src: the player's
tvalid dropped for a dozen register writes) added a sub-beat shift per
session; the daemon keeps dac_src in every write now
(`rfsoc/server/tests/test_eth100g_ctrl.py`). `tx_rate` now takes s_axis
on a strobe one cycle in 2^k counted from the chain's release (`rx_rate`'s
output, the tick, runs at a fixed phase from the same release: one per 2^k
cycles at every geometry and depth, `ASSERT_RX_PERIODIC`), into an 8-beat
FIFO the stages drain; a demand on an empty FIFO takes a zero beat (the
start-up fill: up to 4 beats, then the FIFO holds the jitter's slack, at
most 2 beats measured). Take j of a release is at a fixed cycle and plays at
a fixed cycle: one TX -> RX delay per geometry and depth, whether or not the player offered a beat at every strobe
(`make sim-loop`, every toggle). The chain's latency grows by the FIFO's
occupancy (1-2 beats).

### Gate 0: FIR Compiler stages

Gate 0 (`rate/spike/fir_spike.tcl`, `fir_spike.sh <release> <out> [dir:p:paths ...]`): out-of-context synthesis, xczu49dr-ffvf1760-2-e, 3.2 ns (312.5 MHz), FIR
Compiler 7.2. `fir_spike.sh <release> <out> [dir:p:paths ...]`.

#### First architecture (rejected): FIR Compiler decimators / interpolators

Integer-rate ÷2 / ×2 cores with the 51-tap half-band. Half-band structure is
refused above one sample per clock (super sample rate), and there the core
spends ~51 multipliers per output sample (the zeros and the symmetry are not
used):

| dir | p (samples/clock) | paths | DSP | WNS (ns) |
|---|---|---|---|---|
| rx | 8 | 2 | 208 | 0.738 |
| rx | 4 | 2 | 104 | 1.241 |
| rx | 2 | 2 | 52 | 1.602 |
| rx | 1 (half-band) | 2 | 14 | 2.027 |
| rx | 0.5 (half-band) | 2 | 8 | 2.141 |
| tx | 8 | 2 | 208 | 0.759 |
| rx | 4 | 16 | 832 | -0.949 |
| tx | 4 | 16 | 1024 | -1.297 |

The RFSoC 4x2 2ch (8 samples per clock) would have exceeded the budget.

#### Chosen: the polyphase odd branch (rate_sr_cfg, 32 taps symmetric)

2021.1:

| p (samples/clock/path) | paths | DSP | WNS (ns) |
|---|---|---|---|
| 4 | 2 | 128 | 1.117 |
| 2 | 2 | 64 | 1.513 |
| 1 | 2 | 32 | 1.799 |
| 0.5 | 2 | 16 | 1.998 |
| 0.25 | 2 | 8 | 2.146 |
| 0.125 | 2 | 4 | 2.235 |
| 1/16, 1/32, 1/64 | 2 | 2 | 2.246 |

16 DSP per path per sample per clock (16 multipliers: the symmetric 32 taps),
at least one per path. BRAM 0. A design's chains (RX + TX, every stage,
2 N_CH paths):

| design | SPC | K | DSP (RX + TX) | of 4272 |
|---|---|---|---|---|
| ZCU216 1ch | 4 | 5 | 248 | 6 % |
| ZCU216 2ch | 4 | 5 | 496 | 12 % |
| ZCU216 4ch | 4 | 5 | 992 | 23 % |
| ZCU216 8ch | 2 | 5 | 992 | 23 % |
| ZCU216 16ch | 1 | 5 | ~1000 | 23 % |
| RFSoC 4x2 1ch | 8 | 6 | 504 | 12 % |
| RFSoC 4x2 2ch (4915.2 / 4800) | 8 | 6 | 1008 | 24 % |
| RFSoC 4x2 2ch (5000) | 4 | 6 | 504 | 12 % |
| ZCU208 1ch / 2ch | 8 | 6 | 504 / 1008 | 12 / 24 % |
| ZCU208 4ch / 8ch | 4 / 2 | 6 | 1008 / 1008 | 24 % |

Gate 0 DSP / BRAM: **pass** (<= 1500 DSP, <= 10 % BRAM). Whole designs:
the template builds' utilization reports.

#### Every release

`fir_compiler:7.2` is current in 2021.1, 2022.1 and 2024.1 (`rate_sr_cfg`
generates in each). The chain sims with each release's own FIR Compiler
models (`RATE_TAG=v<rel> VIVADO_ROOT=... GEOMS="1:4:5:1 2:8:6:1"
sim/run_sim_rate.sh`, RX and TX, every depth): bit-exact against
`check_rate.py` in all three, no stall, no DAC underrun — the cores pad and
delay alike (2021.1 runs all eight geometries: `make sim-rate`). The take
strobe's cadence (`ASSERT_TX_PERIODIC`) holds with all three's models (TX at
those two geometries for 2022.1 and 2024.1, every geometry for 2021.1).
Whole-design timing per release: the template builds.

### Measured on hardware

On a ZCU216 and an RFSoC 4x2 (PYNQ 2.7 sets), RX + TX over 100 GbE:

- `benchmark_rate`, 10 s per run, every new rate at N = 1, 2, 4, 8, 16
  (ZCU216) and N = 1, 2 (4x2): every sample received; the only events
  (1-2 TX underruns per run, once an RX drop) at the highest aggregates
  (~0.5 GS/s each way on the ZCU216 16ch, ~1.25 GS/s on the 4x2 2ch), as
  at the existing rates of the same aggregate: a host-throughput limit.
- `rate_sweep.sh` (in-place retune, TX -> RX pulse), 1ch, down to 1.92
  MS/s: PASS on both, pulse 83-101 dB; a 2e6 request on the ZCU216 is met
  from below with 1.953125 MS/s.
- `rate_bandwidth.py`, 1ch: -3 dB at 0.96 x the rate in both directions
  (1.92 MS/s: 1.84-1.85 MHz), RX stopband -83 to -93 dB.
- Phase, straight TXk -> RXk cabling: the ZCU216's channels 0-3 (one tile)
  keep their relative phase over retunes at 1.92 MS/s (spread <= 0.37 deg)
  as at 61.44 MS/s; the 4x2's two channels (two tiles) change relative
  phase on every retune at every rate, existing ones included, and hold it
  within one tuning (§3d).
- TX -> RX timing with the take strobe (RFSoC 4x2, the PYNQ 2.7 set rebuilt
  with it, over the air at 915 MHz): every chain rate of every template
  (N = 1, 2; fs 4915.2, 5000, 4800; depth 1..6), each over 8 in-place
  retunes (30 at 1ch 3.84, 2ch 3.84 and 2ch 15.625 MS/s), timed pulses
  from every TX to every RX channel at every start phase in the beat, with
  a new TX streamer every few bursts: one delay per path, spread <= 0.03
  sample over the retunes of one load of the bitstream (2ch 15.625 MS/s:
  192.32-192.87 samples by path, where the old bitstreams gave 188, 189,
  192 or 193 per burst; 2ch 3.84: 206.19, where they gave 199 or 207).
  A reload of the bitstream reruns MTS and moves it by the depth-0 MTS
  latency change scaled by 2^-k (below): up to 4 samples at depth 1 (1ch
  61.44 MS/s: 347.97 in one load, 351.98 in another), <= 0.05 at depth
  4..6. No async event, no FPGA late or underflow count; untimed bursts
  found every time. 60 s of continuous CW per chain rate: no phase step
  or underflow (one RX gap in 36 runs, counted by neither the FPGA nor
  the NIC: a host-side false gap, the RX lcore descheduled between its two
  NIC queues for longer than the 2 ms reorder wait; the host module now
  waits for a poll of the empty queue, `host/AGENTS.md` `reorder_ms`).
  At every chain rate also: the §5 pattern bit-exact in sc16, sc12 and sc8
  (and fc32 at 1ch), `bench_strict.sh rxtx` 10 s without a lost sample,
  `otw_tx_ota.py` every TX format within its limits of sc16; every
  RFDC-only rate of the same templates: one delay per session.
- Not changed by it, seen in the same runs: a timed burst that starts
  exactly at the previous burst's end is counted late (`time_error`) and
  plays one beat later (8 samples, 4 on the 2ch fs 5000 template), at
  depth 0 too; a gap of 64 samples or more is on time. At depth 0 a change
  of F reruns MTS (`Target_Latency` -1), so the delay there can move by a
  few samples per retune or reload (1ch 125 MS/s: 152.97-158.48);
  `RFSOC_MTS_TARGET` (`rfsoc/rfsoc_lib/AGENTS.md`) fixes the latency.
