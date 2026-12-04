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
# sudo, Python from the PYNQ venv.
#
# One checkout, one daemon: start / stop / restart / status / fg act only on
# the daemon THIS checkout started -- the interpreter running this
# checkout's rfsoc/server/uhd_rfsoc_daemon.py by its absolute path; its pid
# is kept in ./.run_daemon.pid -- never on another checkout's daemon or the
# systemd unit's. start refuses while any other daemon runs (they would
# share the FPGA and the ports): stop it where it was started. Log:
# /tmp/uhd_daemon<this checkout's path, / -> _>.log (the previous run's:
# .log.1; console output .out), not the stock /tmp/uhd_daemon.log;
# UHD_DAEMON_LOG overrides it.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SRV=$ROOT/rfsoc/server
SCRIPT=$SRV/uhd_rfsoc_daemon.py
PY=${UHD_DAEMON_PYTHON:-/usr/local/share/pynq-venv/bin/python3}
TAG=${ROOT//\//_}
LOG=${UHD_DAEMON_LOG:-/tmp/uhd_daemon$TAG.log}
OUT=${LOG%.log}.out
PIDFILE=$ROOT/.run_daemon.pid

# The daemon's processes, exactly: a Python interpreter whose script -- its
# first argument that is not an interpreter option (-u, -B, -X dev, -W arg,
# ...; -c / -m mean no script) -- is uhd_rfsoc_daemon.py: what start and fg
# run, and the systemd unit (`python3 -u uhd_rfsoc_daemon.py`). A process
# whose command line merely CONTAINS the name -- the caller's shell (`ssh
# board './run_daemon.sh stop; ... uhd_rfsoc_daemon.py ...'`), the sudo /
# env / setsid in front of the interpreter -- is not one: stop must not kill
# it (killing the interpreter ends sudo anyway). Of those, this checkout's
# is the one whose script is $SCRIPT, the absolute path start and fg give.
#
# script_of <pid dir>: the script a daemon interpreter runs, as given on its
# command line (nothing for any other process)
script_of() {
    local a i
    mapfile -d '' -t a < "$1/cmdline" 2>/dev/null || return 0
    [ "${#a[@]}" -ge 2 ] || return 0
    case ${a[0]##*/} in python*) ;; *) return 0 ;; esac
    i=1
    while [ "$i" -lt "${#a[@]}" ]; do
        case ${a[i]} in
        --) i=$((i + 1)); break ;;
        -c* | -m*) return 0 ;;                   # no script
        -X | -W) i=$((i + 2)) ;;                 # an option with its argument
        -?*) i=$((i + 1)) ;;
        *) break ;;
        esac
    done
    [ "$i" -lt "${#a[@]}" ] && [ "${a[i]##*/}" = uhd_rfsoc_daemon.py ] && echo "${a[i]}"
    return 0
}

# this checkout's daemon: its script by this checkout's absolute path
pids() {
    local d
    for d in /proc/[0-9]*; do
        [ "$(script_of "$d")" = "$SCRIPT" ] && echo "${d#/proc/}"
    done
    return 0
}

# every daemon on the board (this checkout's, another's, the systemd unit's): pid and script
all_daemons() {
    local d s
    for d in /proc/[0-9]*; do
        s=$(script_of "$d")
        [ -n "$s" ] && echo "${d#/proc/} $s"
    done
    return 0
}

# the other daemons: all_daemons minus this checkout's
others() { all_daemons | awk -v me="$SCRIPT" '$2 != me'; }

# PYNQ's board name (its xrfclk needs $BOARD set), as /etc/profile.d/boardname.sh sets it
pynq_board() { [ -n "${BOARD:-}" ] && echo "$BOARD" || tr -d '\0' 2>/dev/null < /proc/device-tree/chosen/pynq_board || echo ZCU216; }

addr() { ip -4 -br addr show eth0 2>/dev/null | awk '{print $3}' | cut -d/ -f1; }

check() {
    [ -x "$PY" ] || { echo "no PYNQ Python at $PY: run this on the board (or set UHD_DAEMON_PYTHON)" >&2; exit 1; }
    [ -f "$SRV/uhd_rfsoc.conf" ] || { echo "no $SRV/uhd_rfsoc.conf: run 'sudo rfsoc/setup_board.sh' once (it creates it from uhd_rfsoc.conf.example), then set data_ip in it" >&2; exit 1; }
    compgen -G "$SRV/*_v49_*ch_qsfp*.bit" > /dev/null || { echo "no bitstreams in $SRV: install them from the PC with rfsoc/get_bitstreams.sh <user>@<board> (prebuilt) or rfsoc/push_bitstreams.sh <bit_dir> <user>@<board> (your builds)" >&2; exit 1; }
}

# the channel counts of the bitstreams here (<board>_v49_<N>ch_qsfp*.bit), e.g. 1/2/4/8/16
chan_counts() {
    local f n=(); for f in "$SRV"/*_v49_*ch_qsfp*.bit; do f=${f##*_v49_}; n+=("${f%%ch_*}"); done
    printf '%s\n' "${n[@]}" | sort -nu | paste -sd/
}

serving_hint() {
    local c; c=$(chan_counts)
    echo "on the PC:  uhd_find_devices --args type=rfsoc"
    echo "            sudo uhd_usrp_probe --args type=rfsoc,addr=$(addr),channels=${c%%/*}   # channels=$c"
}

start() {
    check
    local o
    if [ -n "$(pids)" ]; then
        echo "already running (pid $(pids | paste -sd' ')): ./run_daemon.sh restart to restart it"
        grep -h 'serving' "$LOG" 2>/dev/null | tail -n 1
        return 0
    fi
    o=$(others)
    if [ -n "$o" ]; then
        echo "another daemon is running (not this checkout's, not touched):" >&2
        echo "$o" | sed 's/^/  pid /' >&2
        echo "stop it where it was started (its checkout's ./run_daemon.sh stop, or systemctl stop uhd-rfsoc)" >&2
        exit 1
    fi
    sudo true                                   # ask for the password before going to the background
    [ -f "$LOG" ] && sudo mv -f "$LOG" "$LOG.1"
    rm -f "$PIDFILE"
    cd "$SRV"
    sudo env BOARD="$(pynq_board)" XILINX_XRT=/usr setsid nohup "$PY" "$SCRIPT" \
        --allow-unlocked --log "$LOG" "$@" > "$OUT" 2>&1 < /dev/null &
    echo "starting (loads the bitstream and locks MTS; ~20 s), log $LOG"
    for _ in $(seq 120); do
        sleep 1
        [ -s "$PIDFILE" ] || pids | head -n 1 > "$PIDFILE"
        if l=$(grep -h 'serving' "$LOG" 2>/dev/null | tail -n 1) && [ -n "$l" ]; then
            case $l in
            *"not serving"*) echo "$l" >&2; tail -n 20 "$OUT" >&2; exit 1 ;;
            *) echo "${l#*INFO }"; serving_hint; return 0 ;;
            esac
        fi
        if [ -z "$(pids)" ]; then
            rm -f "$PIDFILE"
            echo "the daemon exited before serving:" >&2; tail -n 30 "$OUT" >&2; exit 1
        fi
    done
    echo "not serving after 120 s; see $LOG and $OUT" >&2; exit 1
}

# this checkout's daemon only: the pid in $PIDFILE if it still runs $SCRIPT,
# and any other interpreter running $SCRIPT (fg); another daemon is named,
# never touched
stop() {
    local p f o
    p=$(pids)
    if [ -s "$PIDFILE" ]; then
        f=$(cat "$PIDFILE")
        [ -d "/proc/$f" ] && [ "$(script_of "/proc/$f")" = "$SCRIPT" ] && p=$(printf '%s\n%s\n' "$f" "$p" | sort -u)
    fi
    rm -f "$PIDFILE"
    p=$(echo "$p" | sed '/^$/d')
    if [ -z "$p" ]; then
        echo "not running (this checkout's daemon, $SCRIPT)"
        o=$(others); [ -z "$o" ] || { echo "other daemons, not touched:"; echo "$o" | sed 's/^/  pid /'; }
        return 0
    fi
    sudo kill $p
    for _ in $(seq 30); do [ -z "$(pids)" ] && { echo "stopped"; return 0; }; sleep 0.5; done
    sudo kill -9 $(pids) 2>/dev/null || true
    echo "stopped (killed)"
}

status() {
    local p o
    p=$(pids)
    if [ -n "$p" ]; then
        echo "running (pid $(echo $p | tr '\n' ' ')), log $LOG"
        grep -hE 'serving|==== now|RATE CHANGE' "$LOG" 2>/dev/null | tail -n 2 | sed 's/^[^ ]* [^ ]* [A-Z]* //'
        serving_hint
    else
        echo "not running (this checkout's daemon, $SCRIPT)"
    fi
    o=$(others); [ -z "$o" ] || { echo "other daemons (not this checkout's):"; echo "$o" | sed 's/^/  pid /'; }
}

case ${1:-start} in
start)   shift || true; start "$@" ;;
fg)      shift; check; cd "$SRV"; [ -z "$(all_daemons)" ] || { echo "a daemon is running: ./run_daemon.sh status" >&2; exit 1; }
         exec sudo env BOARD="$(pynq_board)" XILINX_XRT=/usr "$PY" "$SCRIPT" --allow-unlocked "$@" ;;
stop)    stop ;;
restart) shift; stop; start "$@" ;;
status)  status ;;
log)     exec tail -n 50 -F "$LOG" ;;
-h|--help|help) sed -n '2,/^set -e/p' "$0" | grep '^#' | sed 's/^# \{0,1\}//' ;;
-*)      start "$@" ;;
*)       echo "unknown command $1 (start, fg, stop, restart, status, log)" >&2; exit 2 ;;
esac
