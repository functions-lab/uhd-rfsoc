# AGENTS.md — fpga/ip/src/uhd_ip

Working directory of the UHD data-plane IP (ZCU216 and RFSoC 4x2). Read before
touching `src/`.

## Layout and flow
- `src/<core>.v` — the RTL (Verilog-2001 + XPM). One module per file, no
  sub-modules, EXCEPT `tx_beamformer.v`, which instantiates the beamformer_1.0
  datapath `src/{beamformer_v1_0,beamformer_channel}.sv` (packaged together
  with it; keep those two unmodified: PIPE=1 is tx_beamformer.v's own
  re-pipelined, bit-identical copy of their arithmetic), and `udp_player.v`,
  which instantiates `src/ttl_status_tx.v` (its TTL status packets; packaged
  with it, compiled by every script that compiles the player). The register
  map is in each file's header.
- `sim/` — xsim testbenches + Python checkers. Every regression replays a log
  against an exact Python model; "PASS" means bit-exact, not "looks right".
  - `run_sim.sh` (streamer) / `run_sim_player.sh` (player, and with `-d INTEG`
    streamer + player + arbiter): env knobs `FMTS` (0 sc16 1 sc8 2 sc12 3
    fc32), `WIDTHS` (128 256 512 1024), `TICK_STEPS`, `FAST`, `TXBW`, `CHAIN`.
    `run_sim_interleave.sh`, `run_sim_bf.sh` (TX beamformer, PIPE 0 and 1),
    `run_sim_rbf.sh` (RX beamformer), `run_sim_arb.sh` (axis_pkt_arb against
    its previous skid-buffer form `sim/axis_pkt_arb_skid_ref.v`, every port
    every cycle),
    `run_sim_ttl.sh` (`tb_ttl.sv`: TTL events -> udp_streamer's
    m_axis_ttl -> udp_player's TTL status packets (`src/ttl_status_tx.v`)
    through axis_pkt_arb, byte-exact, with RX streaming, ARP replies from
    the same sender and event storms, the time base generation of every
    event, stamping across a load now (edges in its beat and the next, a
    generator stream, a load of 0), a retune under TTL_HOLD; prints the
    pin-to-packet latency; then LINE=1: sc16 at ~98 % of the 100G line rate, where a storm
    at the default TTL_GAP and at the floor 640 must drop no sample packet,
    every ARP request is answered and the FC due -> tlast delay is printed
    (FC_DELAY); then TOUT=1 at 128 and 512 bits: the timed TTL outputs
    (`src/ttl_out.v`) jumpered back to the inputs (output k -> input 7 - k),
    printing the loopback constant C (TTL_OUT_LOOP: input stamp - the first
    tick of T's beat; 2 beats; also a load now purging the queue, a stall, a retune
    with events queued, the accounting identity); then ttl_out's unit
    benches `tb_ttl_out.sv` and `tb_ttl_out_rev.sv` (edge
    cases), each at 4 and 16 ticks per beat, adc_clk fast and slow;
    then udp_player with `TTL_EN` 0, `tb_player_ttl_en0.sv`).
    `run_sim_player.sh` also checks the TTL status packets against the TX
    path (no-stream delivery, FC under a storm at TTL_GAP 8 (driven below
    the streamer's floor on purpose) / 640 with the worst added FC wait
    printed, the FC packet count (at 640 >= 7/8 of the count without TTL; at
    gap 8 >= burst words / (FC_INTERVAL + 17) - 2, every step waiting for at
    most one TTL packet; a TTL packet that moves the FC reference leaves 0),
    then B1 with the output stalled while a non-TTL status packet is in the
    sender until the next FC update and a TTL packet are due together
    (the FC update must go first, and the case must occur), CTRL[0] off,
    flush / stream_setup_tx / destination change during a storm, the
    release with records staged; `flush_busy` from flops only against its
    definition every cycle). With `FAST` (a group per cycle) the late burst
    and the starvation burst resume play-out from a 512-slot packet: from a
    256-slot one the next packet arrived 1..3 converter cycles late or not,
    by clock phase (sc12, 512 bits);
    `-d OLD_RTL` compiles its INTEG phases against cores without
    `s_axis_ttl` (they must fail there).
    Make targets: `sim sim-chain sim-ship sim-fmt sim-max sim-wide
    sim-interleave sim-bf sim-rbf sim-arb sim-ttl` (`all` runs them
    all; `sim-chain`: the player with the 8-stage deep play-out
    chain of every v49 build, 64-word stages, at 128 and 512 bits, sc16 and
    fc32 -- the 4 slices of each stage in lockstep, no slice written while
    full, flush_busy over every stage's reset-busy, timed bursts on their
    beat -- and `sim-ship`: the shipped geometry itself, TX_BUF_WORDS 32768
    and 8 x 4096, at 128 and 512 bits, sc16 and fc32, ~10 min. Both check
    the overflow phase's park against the geometry (fc32: two wire words
    per chain word), the most writes after prog_full per stage and the
    crossing FIFO (< the 16-word slack), and a flush swept over every hop
    phase. Without `sim-chain` no `make all` target set `CHAIN`, and the
    overflow phase was failing at the shipped geometry (consumed read after
    a fixed wait while the chain still filled; the park sent without flow
    control, which at fc32 also overran the bench's frame memory -- now an
    ERROR of its own) and at fc32 8 x 64. The flush sweep waits, after each
    flush, for the adc-side window (fl_cnt_d, 255 adc_clk) and flush_busy
    to end: status reads idle / empty and flush_busy falls (~245 ns in the
    bench) before that window ends (~890 ns), and an sc8 / sc12 packet
    accepted in between is popped by the expander's prefetch and lost
    whole, with no event (sc16 / fc32 hold it and play it). The RTL of
    the shipped images behaves so; the daemon's reply after a
    flush comes later than the window, so a host never sends inside it.
  - `otw_ref.py` = reference sc8/sc12/fc32 converters (shared with the checkers;
    the daemon's `rfsoc/server/vrt.py` is the other reference).
- `package_ip.tcl` (`make package`) → `../../repo/uhd_ip/<core>_1.0`
  (`user.org:uhd:<core>:1.0`), the HDL copied into each IP. It refuses to save
  a core whose bus interfaces, user parameters or AXI-Lite block (`reg0`)
  differ from what the block designs connect. HDL with `[` `]` inside a Tcl
  description string breaks it (command substitution): avoid brackets there.
- `ooc_timing.tcl` (`make ooc`) — out-of-context timing for streamer / player
  at the deployed beat widths.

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
- TTL event inputs (udp_streamer `TTL_N`, 0 = none, the default; the ZCU216
  designs set 8; TTL revision 2): events are 512-deep FIFO'd into tx_clk;
  the FIFO's read side is udp_streamer `m_axis_ttl` (one 32-byte record per
  beat) + the `ttl_cfg` sideband, wired to udp_player `s_axis_ttl` /
  `ttl_cfg` in the ZCU216 block designs (left unconnected on the RFSoC 4x2:
  tvalid 0, send 0). udp_player's `ttl_status_tx` stages 6 records,
  rate-limits (TTL_GAP, floor 640: 312 bytes of line per 640 tx_clk
  cycles, 1.26 % of the 100G line) and its status FSM sends them as 288-byte
  TTL status packets (same sender, source port, destination, IP id
  counter, words 0..5), granted last (ARP, adc events, seq error, FC, TTL);
  a TTL packet does not count as an FC update (last_rep untouched). Nothing
  is sent while TTL_SEND is 0 (reset): records are discarded and counted
  (udp_player TTL_DISCARDED, 0x8C; TTL_SEND is the streamer's 0xC4, set
  only with the key 0x5E4D in [31:16]). The status destination
  (HOST_MAC/IP, ASYNC_PORT) crosses as one unit (xpm_cdc_handshake,
  committed by the ASYNC_PORT write only -- CTRL[4] is a read-only busy
  until the sender has applied it) and is applied between two packets; an
  s_axi reset commits the reset values. TTL_PKTS / TTL_DISCARDED reset with
  tx_clk; TTL_EPOCH (0x90) counts those resets. udp_player `TTL_EN` 0 (the
  RFSoC 4x2) leaves the TTL sender out.
- TTL input pins (`ttl_in`; ZCU216: PMOD0_0..7): ONE 3-flop synchroniser
  per pin, then the test generator muxed in (delayed alike) and one more
  register: TTL_LAT = 4 beats from an edge to its detection; the stamp is
  the edge's beat. The event index, drop count, per-input counters, epoch, hold
  count and time base generation (TTL_TBGEN: +1 per timekeeper load and at
  the end of the adc_clk reset; in every event) have initial values and no
  reset (only the configuration clears them), so a CMAC or PL reset is a
  gap in the index, attributed by the epoch; a TTL edge detected after a
  load now is stamped in the new base with the next generation. TTL_HOLD (the daemon sets it around every MMCM
  change): no event, no count, every surviving register with D = Q (the
  test generator held at its start), so runt pulses or a stopped adc_clk
  cannot change them; read [1] = in effect and the event pipeline empty.
  The event FIFO word is the 256-bit wire record.
- Timed TTL outputs (udp_streamer `TTL_OUT_N`, 0 = none, the default; the
  ZCU216 designs set 8 on PMOD1; `src/ttl_out.v`, register
  page 1 = byte offsets 0x100..0x144, FEATURES [4]): {T, mask, value}
  events in an async FIFO (TTL_OUT_DEPTH 512, + 3 staged), T in the
  timekeeper's ticks, applied in T's beat; the pin moves D_OUT = 2 beats
  after that beat starts. Registered 64-bit compares against now + 1 / 2
  beats (a prefetch and a head stage, `adv` = s_axis_tvalid: device time
  stops in a stall, and nothing is applied in it, so never early): one
  event per beat. Revision 2: PUSHes refused and counted when T is
  not in a later beat than the previous one or T >= 2^63 (SEQ_ERR), when
  full (FULL) and during a purge (BUSY); late ones counted (sticky flag)
  and dropped unless apply_late. A purge -- a time-base change (load now,
  end of the converter reset: TTL_TBGEN moves), a TTL_HOLD
  start, the converter reset, a FLUSH, an s_axi reset -- blocks the head in
  the cycle of the change and reads the whole FIFO out (FLUSHED) until the
  s_axi side has seen every accepted event resolved; no tags, no wrap: so
  nothing queued before a set_time, a retune or a FLUSH ever
  fires. PUSHED = EXECUTED + LATE_DROPPED + FLUSHED + QUEUED: an applied
  late event counts in EXECUTED and LATE (the registers do not split LATE;
  the benches check E + L + F + Q only with no applied-late event since
  their last counter clear). SET / OE / FLUSH /
  the s_axi reset share one ordered handshake. Value and tri-state flops
  are fabric flops (not I/O logic: the ZCU216's PMOD1 is an HD bank, whose
  HDIOLOGIC flops have an 8 ns minimum period); OE 0 (high-Z) and levels 0
  from configuration. The pins leave the core as
  `ttl_out_o/t/i`, packaged as one gpio interface `ttl_out` (TRI_O/T/I;
  the block design wrapper adds the IOBUFs). TTL_OUT_N > 0 needs TTL_N > 0
  (the time base generation).
- Format converters (FMT register) sit after the TX buffer / before the RX
  FIFO; sc16 is the unconverted path (bypass). TICK_STEP is 1 on every build
  (one tick per 32-bit slot, Protocol §9).
- Beat widths 128 / 256 / 512 carry every format the rate allows (RX fc32
  not at 512: it would need two FIFO words per clock). The cores also accept
  a 1024-bit beat, which carries sc8 ONLY (one 32-slot beat = one wire word
  per clock); no v49 build has one (Protocol §10), `make sim-wide` keeps it
  working: the streamer drops (and counts) every packet of another FMT and
  the player holds play-out.
