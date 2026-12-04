#!/usr/bin/env bash
# Simulate udp_streamer's TTL event inputs and the TTL status packets
# udp_player sends for them with xsim, through
# axis_pkt_arb; tb_ttl.sv checks itself.
# One run per S_WIDTH in $WIDTHS (default "128 256 512"), then (LINE=1, the
# default; LINE=0 skips it) the link-saturation run at 512 bits: sc16 at
# ~98 % of the 100G line, an event storm at the default rate limit and at its floor;
# then (SMALL=1, the default) a core built with TTL_N = 3 at 256 bits; then
# (TOUT=1, the default) the timed TTL outputs (ttl_out.v) looped back to
# the inputs at 128 and 512 bits (1 ch / 16 ch beats: the loopback constant
# C, pulses, 512 back to back, a full queue, late, order, flush at
# set_time / retune (TTL_HOLD),
# apply_late, a load now purging the queue, a stall, a retune with events
# queued, OE) and ttl_out's unit benches (below).
# The streamer has the ZCU216's pin roles in every run but the TTL_N = 3
# one: 8 TTL inputs (PMOD0) and 8 TTL outputs (TTL_OUT_N = 8, PMOD1); the
# TTL_N = 3 one has no outputs.
set -euo pipefail
cd "$(dirname "$0")"
VIVADO_ROOT=${VIVADO_ROOT:-$(v=$(command -v vivado) && dirname "$(dirname "$(readlink -f "$v")")" || echo /tools/Xilinx/Vivado/2021.1)}
source "$VIVADO_ROOT/settings64.sh"
XPM=$VIVADO_ROOT/data/ip/xpm
HERE=$PWD
RUNS=""
for W in ${WIDTHS:-128 256 512}; do RUNS="$RUNS $W:0:8:0"; done
if [ "${LINE:-1}" != 0 ]; then RUNS="$RUNS 512:1:8:0"; fi
if [ "${SMALL:-1}" != 0 ]; then RUNS="$RUNS 256:0:3:0"; fi
if [ "${TOUT:-1}" != 0 ]; then RUNS="$RUNS 128:0:8:1 512:0:8:1"; fi
for R in $RUNS; do
    IFS=: read -r W L N T <<< "$R"
    SFX=; WHAT=
    if [ "$L" = 1 ]; then SFX=_line; WHAT=", link saturated (LINE)"; fi
    if [ "$N" != 8 ]; then SFX=${SFX}_n$N; WHAT="$WHAT, TTL_N=$N"; fi
    if [ "$T" = 1 ]; then SFX=${SFX}_tout; WHAT="$WHAT, TTL outputs looped back (TOUT)"; fi
    echo "== udp_streamer TTL, S_WIDTH=$W$WHAT"
    WORK=build_ttl_w$W$SFX
    mkdir -p "$WORK" && cd "$WORK"
    xvlog -sv "$XPM/xpm_cdc/hdl/xpm_cdc.sv" "$XPM/xpm_memory/hdl/xpm_memory.sv" \
              "$XPM/xpm_fifo/hdl/xpm_fifo.sv" --work xpm=xsim.dir/xpm > xvlog_xpm.log
    xvlog "$VIVADO_ROOT/data/verilog/src/glbl.v" "$HERE/../src/udp_streamer.v" "$HERE/../src/ttl_out.v" \
          "$HERE/../src/axis_pkt_arb.v" "$HERE/../src/udp_player.v" \
          "$HERE/../src/ttl_status_tx.v" > xvlog_rtl.log
    xvlog -sv "$HERE/tb_ttl.sv" > xvlog_tb.log || { grep ERROR xvlog_tb.log; exit 1; }
    xelab -L xpm -debug typical --timescale 1ns/1ps -generic_top "S_WIDTH=$W" -generic_top "LINE=$L" -generic_top "TTL_NP=$N" -generic_top "TOUT=$T" \
          tb_ttl glbl -s tb > xelab.log || { grep ERROR xelab.log; exit 1; }
    xsim tb -runall -log xsim.log > /dev/null
    grep -E "^(ok|FAIL)|TTL_|FC_DELAY|     " xsim.log
    grep -q "TTL_PASS" xsim.log || { echo "FAIL: TTL testbench"; exit 1; }
    cd "$HERE"
done

# ttl_out's unit benches: tb_ttl_out (every T phase, full,
# flush, hold, reset, the immediate path) and tb_ttl_out_rev (edge
# cases: S1-S7, M a-c, the late boundary, a stall, an s_axi reset mid-purge
# and with adc_clk stopped, a PUSH in the first cycle of an s_axi reset),
# each at 4 and 16 ticks per beat (1 ch / 16 ch)
# and with adc_clk fast (312.5 MHz) and slow (15.4 / 60 MHz, below s_axi)
if [ "${TOUT:-1}" != 0 ]; then
    for C in 4:1.6 16:1.6 4:32.55 16:8.33; do
        IFS=: read -r TBK AH <<< "$C"
        for B in tb_ttl_out tb_ttl_out_rev; do
            echo "== ttl_out unit bench $B (8 outputs, depth 512, $TBK ticks per beat, adc_clk half period $AH ns)"
            WORK=build_${B}_tb${TBK}_ah${AH/./_}
            mkdir -p "$WORK" && cd "$WORK"
            xvlog -sv "$XPM/xpm_cdc/hdl/xpm_cdc.sv" "$XPM/xpm_memory/hdl/xpm_memory.sv" \
                      "$XPM/xpm_fifo/hdl/xpm_fifo.sv" --work xpm=xsim.dir/xpm > xvlog_xpm.log
            xvlog "$VIVADO_ROOT/data/verilog/src/glbl.v" "$HERE/../src/ttl_out.v" > xvlog_rtl.log
            xvlog -sv "$HERE/$B.sv" > xvlog_tb.log || { grep ERROR xvlog_tb.log; exit 1; }
            xelab -L xpm -debug off --timescale 1ns/1ps -generic_top "TB=$TBK" -generic_top "AH=$AH" \
                  $B glbl -s tb > xelab.log || { grep ERROR xelab.log; exit 1; }
            xsim tb -runall -log xsim.log > /dev/null
            grep -E "^(ok|ERROR|FAIL)|TB_ERRORS|TTL_OUT_" xsim.log
            grep -qE "TTL_OUT_(REV_)?PASS" xsim.log || { echo "FAIL: ttl_out unit bench $B TB=$TBK AH=$AH"; exit 1; }
            cd "$HERE"
        done
    done
fi

# udp_player built with TTL_EN = 0 (the RFSoC 4x2's designs): no TTL sender,
# s_axis_ttl_tready 0, the TTL registers 0, ARP replies still sent
echo "== udp_player TTL_EN=0"
WORK=build_ttl_en0
mkdir -p "$WORK" && cd "$WORK"
xvlog -sv "$XPM/xpm_cdc/hdl/xpm_cdc.sv" "$XPM/xpm_memory/hdl/xpm_memory.sv" \
          "$XPM/xpm_fifo/hdl/xpm_fifo.sv" --work xpm=xsim.dir/xpm > xvlog_xpm.log
xvlog "$VIVADO_ROOT/data/verilog/src/glbl.v" "$HERE/../src/udp_player.v" \
      "$HERE/../src/ttl_status_tx.v" > xvlog_rtl.log
xvlog -sv "$HERE/tb_player_ttl_en0.sv" > xvlog_tb.log || { grep ERROR xvlog_tb.log; exit 1; }
xelab -L xpm -debug off --timescale 1ns/1ps tb_player_ttl_en0 glbl -s tb > xelab.log || { grep ERROR xelab.log; exit 1; }
xsim tb -runall -log xsim.log > /dev/null
grep -E "^(ok|FAIL)|TTL_EN0_" xsim.log
grep -q "TTL_EN0_PASS" xsim.log || { echo "FAIL: TTL_EN=0 testbench"; exit 1; }
cd "$HERE"
