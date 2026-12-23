#!/usr/bin/env bash
# run.sh <demo> <N> [options] -- run an N-channel demo (N = 1, 2, 4, 8, 16) on the board
# through uhd-rfsoc (DPDK; asks for the sudo password).
#
#   demo: tones            N-channel tone bursts through GNU Radio (grc/tones_<N>ch.grc)
#         waterfall        gap-free GPU waterfall in a Qt window (grc/waterfall_<N>ch.grc)
#         waterfall-web    the same GPU waterfall in a browser (http://127.0.0.1:8080)
#
#   run.sh tones 4                                   # 4T4R at 625 MS/s per channel
#   run.sh tones 1 --addr <board-ip> -r 2.5e9        # 1ch at 2500 MS/s (RFSoC 4x2)
#   run.sh tones 4 -f 950e6 -t 20e6 --tx-phases 0,90,180,-90 --tx-amps 0.25,0.25,0.25,0.25
#   run.sh waterfall 4 --addr <board-ip>
#   run.sh waterfall-web 4 --addr <board-ip>         # then open http://127.0.0.1:8080
#   run.sh waterfall 1 --sim 1                       # synthetic source, no board
#   Options after N go to the flowgraph (tones, waterfall) or to the web server
#   (waterfall-web: see `python3 rfsoc_spectrogram/rfsoc_waterfall_web.py --help`).
#   -r: per-channel rate (default: N's fastest sc16 rate on the ZCU216), served from below.
#
#   SECONDS_HEADLESS=<s>  tones, waterfall: run without a display (Qt offscreen) for <s>
#                         seconds, save the window to $SNAPSHOT (default ./<demo>_<N>ch.png)
#                         and exit.
#
# Needs the board daemon serving, except with --sim 1 (it loads the matching bitstream
# itself; only one process owns the board at a time). tones and waterfall need a display unless headless. waterfall
# and waterfall-web need a CUDA GPU with the toolkit (nvcc, cuFFT), cmake and libuhd-dev:
# the library rfsoc_spectrogram/build/librfsoc_waterfall.so is built on first use. The
# compiled .py goes to ~/.cache/uhd_rfsoc_gnuradio, rebuilt when the .grc is newer, with
# GNU Radio 3.10's grcc (GRCC=<path>).
set -euo pipefail
GRCC=${GRCC:-grcc}
D=$(cd "$(dirname "$0")" && pwd)
LIB=$D/rfsoc_spectrogram
OUT=${XDG_CACHE_HOME:-$HOME/.cache}/uhd_rfsoc_gnuradio
usage() { sed -n '2,/^set -e/p' "$0" | grep '^#' | sed 's/^# \{0,1\}//'; exit 2; }
[ $# -ge 2 ] || usage
DEMO=$1; N=$2; shift 2
case $N in 1|2|4|8|16) ;; *) echo "N must be 1, 2, 4, 8 or 16, not '$N'" >&2; exit 2 ;; esac

build_lib() {
    if [ ! -e "$LIB/build/librfsoc_waterfall.so" ]; then
        echo "building $LIB/build/librfsoc_waterfall.so" >&2
        cmake -S "$LIB" -B "$LIB/build" -DCMAKE_BUILD_TYPE=Release > /dev/null
        cmake --build "$LIB/build" -j "$(nproc)" > /dev/null
    fi
}

# compile grc/<name>.grc to $OUT/<name>.py when the .grc, or the block file $2, is newer
compile() {  # $1 = name, $2 = block definition (optional)
    local G=$D/grc/$1.grc PY=$OUT/$1.py
    [ -f "$G" ] || { echo "no flowgraph $G; have:" >&2; ls "$D/grc" | grep '\.grc$' >&2; exit 2; }
    mkdir -p "$OUT"
    [ "$PY" -nt "$G" ] && [ "$PY" -nt "${2:-$G}" ] || "$GRCC" -o "$OUT" "$G" > /dev/null
}

headless() {  # $1 = demo name
    if [ -n "${SECONDS_HEADLESS:-}" ]; then
        export QT_QPA_PLATFORM=offscreen
        export UHD_RFSOC_GR_SNAPSHOT=${SNAPSHOT:-$PWD/$1_${N}ch.png} UHD_RFSOC_GR_SNAPSHOT_S=$SECONDS_HEADLESS
    fi
}

case $DEMO in
tones)
    compile "tones_${N}ch"
    headless tones
    exec uhd-rfsoc python3 "$OUT/tones_${N}ch.py" "$@"
    ;;
waterfall)
    build_lib
    export GRC_BLOCKS_PATH=$LIB${GRC_BLOCKS_PATH:+:$GRC_BLOCKS_PATH}
    compile "waterfall_${N}ch" "$LIB/rfsoc_spectrogram.block.yml"
    export PYTHONPATH=$LIB${PYTHONPATH:+:$PYTHONPATH}
    headless waterfall
    # sudo drops PYTHONPATH, so it is handed over through env
    exec uhd-rfsoc env "PYTHONPATH=$PYTHONPATH" python3 "$OUT/waterfall_${N}ch.py" "$@"
    ;;
waterfall-web)
    build_lib
    # sudo drops PYTHONPATH, so it is handed over through env
    exec uhd-rfsoc env "PYTHONPATH=$LIB${PYTHONPATH:+:$PYTHONPATH}" python3 "$LIB/rfsoc_waterfall_web.py" --nch "$N" "$@"
    ;;
*)
    echo "unknown demo '$DEMO': tones, waterfall or waterfall-web" >&2
    exit 2
    ;;
esac
