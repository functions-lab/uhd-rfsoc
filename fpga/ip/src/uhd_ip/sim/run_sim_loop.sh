#!/usr/bin/env bash
# run_sim_loop.sh -- the TX -> RX timing of the low-rate chains end to end
# (tb_rate_loop: udp_player -> tx_slice -> tx_rate -> loop -> rx_rate ->
# udp_streamer, real FIR Compiler stages), checked by check_loop.py: every
# timed burst over every chain release at the same delay.
#   LOOPS="N:SPC:K:G:DEPTH ..."  (default: 1ch fs 4915.2 and 2ch fs 5000 at
#                                 depth 3, the second one with a FIR stage
#                                 below one sample per clock)
#   TOGGLES="0 4"   0 = no stream_setup_tx between bursts, 4 = the daemon's
#                   stream_setup_tx before every burst (dac_src kept). 1 / 2 =
#                   the sequence before the daemon fix (dac_src dropped, once
#                   per release / per burst): pass too, tx_rate takes on its
#                   strobe whatever the player offers
#   LOOP_NB / LOOP_NREL / LOOP_SEED   bursts per release, releases, seed
# A run of depth d takes ~2^d x longer (the FIR Compiler models): depth 5 at
# 1ch is ~20 min per toggle.
set -euo pipefail
cd "$(dirname "$0")"
VIVADO_ROOT=${VIVADO_ROOT:-$(v=$(command -v vivado) && dirname "$(dirname "$(readlink -f "$v")")" || echo /tools/Xilinx/Vivado/2021.1)}
source "$VIVADO_ROOT/settings64.sh"
HERE=$PWD
LOOPS=${LOOPS:-"1:8:3:1:3 2:4:3:1:3"}
fail=0
for geo in $LOOPS; do
  IFS=: read -r n s k g d <<< "$geo"
  for t in ${TOGGLES:-0 4}; do
    w=build_loop_n${n}_s${s}_k${k}_d${d}_t${t}
    echo "== loop N_CH=$n SPC=$s K=$k G=$g DEPTH=$d TOGGLE=$t"
    LOOP_TOGGLE=$t LOOP_NB=${LOOP_NB:-5} LOOP_NREL=${LOOP_NREL:-3} vivado -mode batch -nojournal -nolog \
      -source rate_fir_ip.tcl -tclargs loop "$n" "$s" "$k" "$g" "$HERE/$w" "$d" > "$HERE/$w.log" 2>&1 \
      || { echo "FAIL: vivado ($w.log)"; fail=1; continue; }
    f=$(find "$HERE/$w" -name loop.txt | head -1)
    python3 check_loop.py "$f" | tail -1 | tee "$HERE/$w.check"
    grep -q "^PASS" "$HERE/$w.check" || fail=1
  done
done
[ $fail = 0 ] && echo "ALL PASS" || { echo "SOME FAILED"; exit 1; }
