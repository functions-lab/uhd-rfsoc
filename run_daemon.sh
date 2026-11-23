#!/usr/bin/env bash
# run_daemon.sh -- run the UHD daemon on the board (in its checkout of this
# repository). After it says "serving", the PC finds the board with
# `uhd_find_devices --args type=rfsoc` and `sudo uhd_usrp_probe --args type=rfsoc`.
#
#   ./run_daemon.sh [start] [daemon options]   start in the background, wait until it serves
#   ./run_daemon.sh fg [daemon options]        run in the foreground (Ctrl-C stops it)
#   ./run_daemon.sh stop | restart | status
#   ./run_daemon.sh log                        follow the log
#
# Daemon options go to rfsoc/server/uhd_rfsoc_daemon.py (e.g. --bitstream X.bit;
# its --help lists them); --allow-unlocked is always given. It loads the
# bitstreams in rfsoc/server/ (rfsoc/push_bitstreams.sh puts them there) and
# reads rfsoc/server/uhd_rfsoc.conf (`sudo rfsoc/setup_board.sh` creates it
# from uhd_rfsoc.conf.example and prepares the PYNQ image, once). Root via
# sudo, Python from the PYNQ venv. Log: /tmp/uhd_daemon.log (the previous
# run's: /tmp/uhd_daemon.log.1).
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRV=$ROOT/rfsoc/server
PY=${UHD_DAEMON_PYTHON:-/usr/local/share/pynq-venv/bin/python3}
LOG=/tmp/uhd_daemon.log
OUT=/tmp/uhd_daemon.out

pids() { pgrep -f '[u]hd_rfsoc_daemon[.]py' || true; }

# PYNQ's board name (its xrfclk needs $BOARD set), as /etc/profile.d/boardname.sh sets it
pynq_board() { [ -n "${BOARD:-}" ] && echo "$BOARD" || tr -d '\0' 2>/dev/null < /proc/device-tree/chosen/pynq_board || echo ZCU216; }

addr() { ip -4 -br addr show eth0 2>/dev/null | awk '{print $3}' | cut -d/ -f1; }

check() {
    [ -x "$PY" ] || { echo "no PYNQ Python at $PY: run this on the board (or set UHD_DAEMON_PYTHON)" >&2; exit 1; }
    [ -f "$SRV/uhd_rfsoc.conf" ] || { echo "no $SRV/uhd_rfsoc.conf: run 'sudo rfsoc/setup_board.sh' once (it creates it from uhd_rfsoc.conf.example), then set data_ip in it" >&2; exit 1; }
    compgen -G "$SRV/*_v49*_*ch_qsfp*.bit" > /dev/null || { echo "no bitstreams in $SRV: install them from the PC with rfsoc/get_bitstreams.sh <user>@<board> (prebuilt) or rfsoc/push_bitstreams.sh <bit_dir> <user>@<board> (your builds)" >&2; exit 1; }
}

# the channel counts of the bitstreams here (<board>_v49_<N>ch_qsfp*.bit; with
# iq: those of the I/Q->I/Q builds, <board>_v49iq_<N>ch_qsfp*.bit), e.g. 1/2/4/8/16
chan_counts() {
    local f n=() pre=_v49_; [ "${1:-}" = iq ] && pre=_v49iq_
    for f in "$SRV"/*${pre}*ch_qsfp*.bit; do [ -e "$f" ] || continue; f=${f##*$pre}; n+=("${f%%ch_*}"); done
    [ ${#n[@]} -eq 0 ] || printf '%s\n' "${n[@]}" | sort -nu | paste -sd/
}

serving_hint() {
    local c q; c=$(chan_counts); q=$(chan_counts iq)
    echo "on the PC:  uhd_find_devices --args type=rfsoc"
    if [ -n "$c" ]; then
        echo "            sudo uhd_usrp_probe --args type=rfsoc,addr=$(addr),channels=${c%%/*}   # channels=$c"
        [ -z "$q" ] || echo "            I/Q->I/Q builds (Protocol §12): add mode=iq   # channels=$q"
    elif [ -n "$q" ]; then
        echo "            sudo uhd_usrp_probe --args type=rfsoc,addr=$(addr),channels=${q%%/*},mode=iq   # I/Q->I/Q, channels=$q"
    fi
}

start() {
    check
    if [ -n "$(pids)" ]; then
        echo "already running (pid $(pids | paste -sd' ')): ./run_daemon.sh restart to restart it"
        grep -h 'serving' "$LOG" 2>/dev/null | tail -n 1
        return 0
    fi
    sudo true                                   # ask for the password before going to the background
    [ -f "$LOG" ] && sudo mv -f "$LOG" "$LOG.1"
    cd "$SRV"
    sudo env BOARD="$(pynq_board)" XILINX_XRT=/usr setsid nohup "$PY" uhd_rfsoc_daemon.py \
        --allow-unlocked --log "$LOG" "$@" > "$OUT" 2>&1 < /dev/null &
    echo "starting (loads the bitstream and locks MTS; ~20 s), log $LOG"
    for _ in $(seq 120); do
        sleep 1
        if l=$(grep -h 'serving' "$LOG" 2>/dev/null | tail -n 1) && [ -n "$l" ]; then
            case $l in
            *"not serving"*) echo "$l" >&2; tail -n 20 "$OUT" >&2; exit 1 ;;
            *) echo "${l#*INFO }"; serving_hint; return 0 ;;
            esac
        fi
        if [ -z "$(pids)" ]; then
            echo "the daemon exited before serving:" >&2; tail -n 30 "$OUT" >&2; exit 1
        fi
    done
    echo "not serving after 120 s; see $LOG and $OUT" >&2; exit 1
}

stop() {
    local p
    p=$(pids)
    [ -n "$p" ] || { echo "not running"; return 0; }
    sudo kill $p
    for _ in $(seq 30); do [ -z "$(pids)" ] && { echo "stopped"; return 0; }; sleep 0.5; done
    sudo kill -9 $(pids) 2>/dev/null || true
    echo "stopped (killed)"
}

status() {
    local p
    p=$(pids)
    if [ -n "$p" ]; then
        echo "running (pid $(echo $p | tr '\n' ' '))"
        grep -hE 'serving|==== now|RATE CHANGE' "$LOG" 2>/dev/null | tail -n 2 | sed 's/^[^ ]* [^ ]* [A-Z]* //'
        serving_hint
    else
        echo "not running"
    fi
}

case ${1:-start} in
start)   shift || true; start "$@" ;;
fg)      shift; check; cd "$SRV"; [ -z "$(pids)" ] || { echo "already running: ./run_daemon.sh stop first" >&2; exit 1; }
         exec sudo env BOARD="$(pynq_board)" XILINX_XRT=/usr "$PY" uhd_rfsoc_daemon.py --allow-unlocked "$@" ;;
stop)    stop ;;
restart) shift; stop; start "$@" ;;
status)  status ;;
log)     exec tail -n 50 -F "$LOG" ;;
-h|--help|help) sed -n '2,/^set -e/p' "$0" | grep '^#' | sed 's/^# \{0,1\}//' ;;
-*)      start "$@" ;;
*)       echo "unknown command $1 (start, fg, stop, restart, status, log)" >&2; exit 2 ;;
esac
