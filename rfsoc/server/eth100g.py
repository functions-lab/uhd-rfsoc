"""FPGA register map of the `eth100g` hierarchy of the zcu216_v49_<N>ch_qsfp builds.

EVERY FPGA ADDRESS THE DAEMON USES FOR THE 100G PATH LIVES IN THIS FILE.

Sources of truth:
  fpga/boards/<board>/block_designs/<board>_uhd_v49*/   IP names and addresses (AXI-Lite on pl_clk0)
  fpga/ip/src/uhd_ip/src/udp_streamer.v    streamer map (header table)
  fpga/ip/src/uhd_ip/src/udp_player.v      player map (header table)
  fpga/ip/src/uhd_ip/src/tx_beamformer.v   TX beamformer map (header)
  fpga/ip/src/uhd_ip/src/rx_beamformer.v   RX beamformer map (header)
  fpga/ip/src/cmac_100g/cmac_100g.v        CMAC ctl/status bit layout (header)

  0x8002_0000  eth100g/udp_streamer  ADC -> UDP/VRT
  0x8003_0000  eth100g/udp_player    UDP/VRT -> DAC, ARP, async status, flow control
  0x8004_0000  eth100g/cmac_gpio     AXI GPIO dual: ch1 = CMAC ctl (out, default
                                     0x0000F003), ch2 = CMAC status (in)
  0x8005_0000  eth100g/cmac_freq     AXI GPIO dual, inputs: ch1 = GT refclk kHz,
                                     ch2 = CMAC user clock kHz (156250 / 322266)
  0x8006_0000  eth100g/tx_beamformer N >= 2 builds only: tx_beamformer.py
  0x8007_0000  eth100g/rx_beamformer N >= 2 builds that have it: rx_beamformer.py

udp_streamer's m_axis_adc copy is unused and udp_player's s_axis_dma input
is tied idle in every build, so the DAC source is ALWAYS the player (CTRL
dac_src = 1): set at bring-up (`player_enable`) and kept by every later
write; an idle or flushed player outputs zeros.

There is NO cmac_usplus AXI4-Lite in this build: the CMAC is the example-design
core in the RTL top, and an RTL controller does RX + RS-FEC on, send RFI until
aligned, TX enable. Software controls it only through cmac_gpio.

IPs are resolved by ip_dict name (key suffix), with the addresses above as a
fallback when the hwh does not list them (module references can be missing).
"""
from __future__ import annotations

import logging
import time
from collections import OrderedDict
from typing import Callable, Dict, Optional, Tuple

log = logging.getLogger("uhd_rfsoc.eth100g")

# --------------------------------------------------------------------------
# IP names (ip_dict key suffixes) and fallback addresses
# --------------------------------------------------------------------------
IP_RANGE = 0x10000
STREAMER = ("udp_streamer", 0x80020000)
PLAYER = ("udp_player", 0x80030000)
CMAC_GPIO = ("cmac_gpio", 0x80040000)
CMAC_FREQ = ("cmac_freq", 0x80050000)

# --------------------------------------------------------------------------
# eth100g/udp_streamer (uhd_ip/src/udp_streamer.v)
# --------------------------------------------------------------------------
STR_ID = 0x00                 # RO 'ZS01'
STR_ID_VALUE = 0x5A533031
STR_CTRL = 0x04               # [0] enable [1] test pattern [2] clear stats (self-clearing)
STR_CTRL_ENABLE = 1 << 0      # 0 => every command is ignored
STR_CTRL_PATTERN = 1 << 1
STR_CTRL_CLEAR_STATS = 1 << 2
STR_STREAM_CMD = 0x08         # W: [1:0] mode, [8] now. Snapshots NUM_SAMPS/CMD_TIME.
                              # R [0] busy: the last command is still crossing to
                              # adc_clk (a write then is ignored); an older bitstream reads 0
STR_STREAM_CMD_BUSY = 1 << 0
STR_CMD_STOP = 0
STR_CMD_CONTINUOUS = 1
STR_CMD_NUM_DONE = 2
STR_CMD_NUM_MORE = 3          # like num_done, no EOB on the last packet
STR_CMD_NOW = 1 << 8
STR_NUM_SAMPS_LO = 0x0C       # RTL rounds up to 16
STR_NUM_SAMPS_HI = 0x10
STR_CMD_TIME_LO = 0x14
STR_CMD_TIME_HI = 0x18
STR_TIME_NOW_LO = 0x1C        # RO, reading LO freezes HI
STR_TIME_NOW_HI = 0x20
STR_TIME_SET_LO = 0x24
STR_TIME_SET_HI = 0x28
STR_TIME_CTRL = 0x2C          # [0] load TIME_SET now (strobe)
STR_TIME_CTRL_SET_NOW = 1 << 0
STR_FEATURES = 0x90           # RO [1] TTL inputs [4] timed TTL outputs (0 on a build without TTL)
STR_FEATURE_TTL = 1 << 1
# TTL event inputs (udp_streamer.v); FEATURES [1] = 0: none (these read 0)
STR_TTL_INFO = 0x94           # RO [3:0] N [7:4] revision [15:8] events per packet [31:16] FIFO depth
TTL_REVISION = 2              # the revision this daemon drives: TTL_HOLD, TTL_TBGEN, holds /
                              # generation (1), the events in udp_player's TTL status packets (2)
STR_TTL_RISE = 0x98           # RW [N-1:0] rising edges selected (0 after reset)
STR_TTL_FALL = 0x9C           # RW [N-1:0] falling edges selected
STR_TTL_TEST = 0xA0           # RW [N-1:0] driven by the internal test generator
STR_TTL_TEST_HALF = 0xA4      # RW half period of the test square wave, beats
STR_TTL_LEVELS = 0xA8         # RO current levels
STR_TTL_EVENTS = 0xAC         # RO events produced (dropped ones included)
STR_TTL_DROPS = 0xB0          # RO events dropped: event FIFO full
# 0xB4..0xC0 (revision 1: event frame count and destination) read 0 in revision 2
STR_TTL_SEND = 0xC4           # RW [0] send the events (subscribed; 0 after reset: discarded and
                              # counted, PLY_TTL_DISCARDED). A write sets it only with the key in
                              # [31:16] (a revision-1 port write clears it). R [31] still crossing
TTL_SEND_KEY = 0x5E4D << 16
STR_TTL_SEND_ON = TTL_SEND_KEY | 1
STR_TTL_SEND_OFF = TTL_SEND_KEY     # (on revision 1 the same write is TTL_DST_PORT 0: no frames)
STR_TTL_SEND_BUSY = 1 << 31
STR_TTL_GAP = 0xC8            # RW [15:0] rate limit: a packet credit per GAP tx_clk cycles
TTL_GAP_MIN = 640             # revision 2: values below read 640 = 1.99 us: one TTL status
                              # packet is 312 B of 100G line time (8.04 tx_clk cycles), so at most
                              # 1.26 % of the line (an earlier image clamps at 8 instead)
STR_TTL_SESSION = 0xCC        # RW copied into every TTL status packet (written at every bring-up)
STR_TTL_COUNT0 = 0xD0         # RO + 4i: selected edges of input i
STR_TTL_HOLD = 0xF0           # RW [0] hold: no event produced, no edge counted (0 after reset)
                              # R [1] in effect (pipeline empty) [15:8] holds begun (mod 256)
STR_TTL_HOLD_ON = 1 << 0
STR_TTL_HELD = 1 << 1
STR_TTL_TBGEN = 0xF4          # RO time base generation: +1 at every load / end of adc reset
TTL_MAX_INPUTS = 8
# Timed TTL outputs (ttl_out.v, ttl_out.py), page 1 (0x100 + ...), FEATURES [4]. An
# image without them ALIASES page 1 onto page 0 (0x104 = CTRL, 0x108 =
# STREAM_CMD, 0x12C = TIME_CTRL ...): nothing here is read or written before
# FEATURES [4] has been seen set (Eth100G.ttl_out_info).
STR_FEATURE_TTL_OUT = 1 << 4
STR_TTL_OUT_INFO = 0x100      # RO [3:0] N [7:4] revision [15:8] D_OUT beats [31:16] FIFO depth
TTL_OUT_REVISION = 2          # the newest revision this daemon drives
TTL_OUT_REVISIONS = (1, 2)    # 1: flush tags; 2: purge, BUSY, one event per beat
STR_TTL_OUT_OE = 0x104        # RW [N-1:0] 1 = drive the pin (reset 0: high-Z)
STR_TTL_OUT_SET = 0x108       # W [7:0] mask [15:8] value: at once. R [7:0] levels [15:8] OE
                              # (in effect) [23:16] pins read back (the IOBUF input)
STR_TTL_OUT_CTRL = 0x10C      # RW [0] apply_late (a LEVEL: every write carries it). W1 strobes:
                              # [8] clear the counters and the sticky flag [9] flush. R [16] sticky late
                              # [17] busy (revision 2: a purge, PUSHes refused)
TTL_OUT_APPLY_LATE = 1 << 0
TTL_OUT_CLEAR = 1 << 8
TTL_OUT_FLUSH = 1 << 9
TTL_OUT_LATE_FLAG = 1 << 16
TTL_OUT_BUSY_FLAG = 1 << 17
STR_TTL_OUT_T_LO = 0x110      # RW T of the next PUSH (staged)
STR_TTL_OUT_T_HI = 0x114      # RW (kept: an equal HI need not be written again)
STR_TTL_OUT_PUSH = 0x118      # W [7:0] mask [15:8] value: queue {T, mask, value}
STR_TTL_OUT_QUEUED = 0x11C    # RO events in the FIFO (write side)
STR_TTL_OUT_EXECUTED = 0x120  # RO events executed (on time + late with apply_late)
STR_TTL_OUT_LATE = 0x124      # RO late events
STR_TTL_OUT_SEQ_ERR = 0x128   # RO PUSHes refused: T < previous T (revision 2: T not in a later
                              # beat than the previous, or T >= 2^63)
STR_TTL_OUT_FULL = 0x12C      # RO PUSHes refused: FIFO full
STR_TTL_OUT_FLUSHED = 0x130   # RO events discarded (time base change, flush)
STR_TTL_OUT_LAST_LO = 0x134   # RO T of the last executed event; reading LO freezes HI
STR_TTL_OUT_LAST_HI = 0x138
STR_TTL_OUT_PUSHED = 0x13C    # RO PUSHes accepted
STR_TTL_OUT_EPOCH = 0x140     # RO [3:0] f (flushes) [11:8] r (time base changes, as the writer tags);
                              # revision 2: [23:16] purges completed [24] busy. The rule after a
                              # FLUSH / hold / load / converter reset: [23:16] moved on, THEN [24]
                              # clear (busy rises only with the next status snapshot: ~30 adc_clk
                              # cycles after a converter-side change; TtlOut._settled)
TTL_OUT_EPOCH_BUSY = 1 << 24
STR_TTL_OUT_BUSY = 0x144      # RO (revision 2) PUSHes refused: busy (a purge)
TTL_OUT_T_MAX = 1 << 63       # revision 2 refuses T >= 2^63 (SEQ_ERR); the daemon refuses it first
TTL_OUT_MAX = 8
STR_SRC_MAC_LO = 0x30
STR_SRC_MAC_HI = 0x34
STR_DST_MAC_LO = 0x38
STR_DST_MAC_HI = 0x3C
STR_SRC_IP = 0x40
STR_DST_IP = 0x44
STR_SRC_PORT = 0x48
STR_DST_PORT_BASE = 0x4C
STR_NPORTS = 0x50
STR_SPP = 0x54                # coerced to a multiple of 16 in 16..2048
STR_SID = 0x58
STR_PKTS_LO = 0x60
STR_PKTS_HI = 0x64
STR_OVERFLOWS = 0x68
STR_STATUS = 0x6C             # [0] streaming [1] cmac rx aligned [2] cmac tx ready
STR_STATUS_STREAMING = 1 << 0  #     [3] command rejected since last clear (sticky)
STR_STATUS_RX_ALIGNED = 1 << 1
STR_STATUS_TX_READY = 1 << 2
STR_STATUS_CMD_REJECTED = 1 << 3
STR_FIFO_HWM = 0x70
STR_CMDS = 0x74               # RO, commands accepted (gray-coded CDC from adc_clk)
STR_FMT = 0x78                # RW, Protocol §10 OTW format (FMT_CODES); written idle

STREAM_MODE_CODES = {
    "stop_cont": STR_CMD_STOP,
    "start_cont": STR_CMD_CONTINUOUS,
    "num_done": STR_CMD_NUM_DONE,
    "num_more": STR_CMD_NUM_MORE,
}

# --------------------------------------------------------------------------
# eth100g/udp_player (uhd_ip/src/udp_player.v)
# --------------------------------------------------------------------------
PLY_ID = 0x00                 # RO 'ZP01'
PLY_ID_VALUE = 0x5A503031
PLY_CTRL = 0x04               # [0] enable [1] dac_src [2] clear stats [3] flush (strobe)
PLY_CTRL_ENABLE = 1 << 0
PLY_CTRL_DAC_SRC = 1 << 1     # 1 = player (always); 0 = s_axis_dma, tied idle on v49
PLY_CTRL_CLEAR_STATS = 1 << 2
PLY_CTRL_FLUSH = 1 << 3
PLY_CTRL_DST_COMMIT = 1 << 4  # R: the destination commit (the ASYNC_PORT write) is not applied yet
                              # (until the sender took it between two packets; a write of
                              # [4] is ignored. An earlier image: W [4] committed, but CTRL is level bits:
                              # never write it -- the ASYNC_PORT write commits on both)
PLY_CTRL_LEVELS = PLY_CTRL_ENABLE | PLY_CTRL_DAC_SRC   # every CTRL write carries these (H2)
PLY_MY_MAC_LO = 0x08
PLY_MY_MAC_HI = 0x0C
PLY_MY_IP = 0x10
PLY_TX_PORT = 0x14            # 49900
PLY_HOST_MAC_LO = 0x18
PLY_HOST_MAC_HI = 0x1C
PLY_HOST_IP = 0x20
PLY_ASYNC_PORT = 0x24         # 49826; the write commits the destination (MAC, IP, port)
PLY_SRC_PORT = 0x28           # 49801
PLY_FC_INTERVAL = 0x2C        # words (daemon default backend.DEFAULT_FC_INTERVAL = 512)
PLY_TX_BUF_WORDS = 0x30       # RO host credit (32752 = 2 MiB - 16 words on the v49 builds)
PLY_SID = 0x34
PLY_STATS = OrderedDict([     # RO counters
    ("rx_frames", 0x40),
    ("rx_bad_fcs", 0x44),
    ("arp_replies", 0x48),
    ("udp_accepted", 0x4C),
    ("udp_dropped_overflow", 0x50),
    ("seq_errors", 0x54),
    ("underflows", 0x58),
    ("late", 0x5C),
    ("bursts_acked", 0x60),
    ("consumed_words", 0x64),  # free-running; only a reset clears it
    ("udp_malformed", 0x6C),
    ("status_pkts", 0x70),
    ("untimed_starts_gated", 0x80),    # 0 on a bitstream without the gate
    ("untimed_gate_timeouts", 0x84),
])
# TTL inputs (revision 2): free-running, not cleared by clear stats
PLY_TTL_PKTS = 0x88           # RO TTL status packets sent (not in status_pkts)
PLY_TTL_DISCARDED = 0x8C      # RO TTL records discarded while TTL_SEND was 0
PLY_TTL_EPOCH = 0x90          # RO tx_clk resets ended since configuration (never reset): TTL_PKTS
                              # and TTL_DISCARDED restart at 0 when it moves (0 on an image without it)
PLY_CONSUMED = 0x64
PLY_STATUS = 0x68             # [0] playing [1] buffer_empty
PLY_STATUS_PLAYING = 1 << 0
PLY_STATUS_BUF_EMPTY = 1 << 1
PLY_FMT = 0x74                # RW, Protocol §10 OTW format (FMT_CODES); written idle
# §10 format codes of STR_FMT / PLY_FMT. A bitstream built before §10 has no
# FMT register: the write is ignored and it reads back 0 (sc16).
FMT_CODES = OrderedDict([("sc16", 0), ("sc8", 1), ("sc12", 2), ("fc32", 3)])
# Untimed-start gate (udp_player 0x78 / 0x7C): an untimed burst plays from its
# first word, and at full rate the host refills barely faster than the DAC
# drains, so the player holds it until USTART words are buffered, its EOB
# packet has arrived, or UTIMEOUT tx_clk cycles passed. 4096 words = 256 KiB:
# 21 us of a 96 Gb/s stream; the timeout (100 us at the CMAC's 322.27 MHz)
# bounds what a short burst without EOB waits. Ignored by a bitstream built
# before the gate (the writes go nowhere).
PLY_USTART = 0x78
PLY_UTIMEOUT = 0x7C
USTART_WORDS = 4096
UTIMEOUT_CYCLES = 32227
TX_PORT = 49900
TX_SRC_PORT = 49801

# --------------------------------------------------------------------------
# eth100g/cmac_gpio (cmac_100g/cmac_100g.v header)
# --------------------------------------------------------------------------
GPIO_DATA = 0x00              # ch1: CMAC ctl (all outputs)
GPIO2_DATA = 0x08             # ch2: CMAC status (all inputs)
CTL_SYS_RESET = 1 << 0        # GT sys_reset: hold high until the refclk is valid
CTL_RSFEC = 1 << 1            # RS-FEC both directions (must match the NIC)
CTL_RXPOL_SHIFT = 4           # [7:4] rx polarity per lane (SFP0..3)
CTL_TXPOL_SHIFT = 8           # [11:8] tx polarity per lane
CTL_LPM_SHIFT = 12            # [15:12] 1 = LPM, 0 = DFE per lane
CTL_LOOPBACK = 1 << 16        # near-end PMA loopback, all lanes
CTL_DEFAULT = 0x0000F003      # C_DOUT_DEFAULT: reset held, RS-FEC on, LPM

ST_RX_ALIGNED = 1 << 0
ST_RX_STATUS = 1 << 1
ST_RSFEC_LANE_ALIGN = 1 << 2
ST_TX_ENABLED = 1 << 27
CMAC_STATUS_FIELDS = [        # (name, lsb, width)
    ("rx_aligned", 0, 1),
    ("rx_status", 1, 1),
    ("rsfec_lane_align", 2, 1),
    ("rsfec_am_lock", 3, 4),      # per lane 0..3
    ("gt_powergood", 7, 4),
    ("rx_reset_done", 11, 4),
    ("tx_reset_done", 15, 4),
    ("usr_tx_reset", 19, 1),
    ("usr_rx_reset", 20, 1),
    ("rx_local_fault", 21, 1),
    ("rx_remote_fault", 22, 1),
    ("rx_hi_ber", 23, 1),
    ("tx_overflow_seen", 24, 1),
    ("tx_underflow_seen", 25, 1),
    ("rx_misaligned", 26, 1),
    ("tx_enabled", 27, 1),
]

# --------------------------------------------------------------------------
# eth100g/cmac_freq
# --------------------------------------------------------------------------
FREQ_REFCLK = 0x00            # ch1: measured GT refclk, kHz
FREQ_USRCLK = 0x08            # ch2: measured CMAC user clock, kHz
REFCLK_KHZ = 156250
REFCLK_TOL_KHZ = 50
USRCLK_KHZ = 322266
USRCLK_TOL_KHZ = 100


# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------

def poll(read: Callable[[], object], done: Callable[[object], bool], timeout_s: float,
         interval_s: float = 0.0002) -> Tuple[object, bool]:
    """read() until done(value), at most timeout_s: -> (last value, done).

    The clock is taken BEFORE each read and a timeout rests only on a read
    made after the deadline, and never on the first: a thread descheduled
    past the deadline between a read and the clock check (a loaded board)
    reads once more instead of giving up on a stale value (the
    descheduling pattern). time.monotonic is looked up at every call (the
    tests replace it)."""
    deadline = time.monotonic() + timeout_s
    n = 0
    while True:
        late = time.monotonic() > deadline
        v = read()
        n += 1
        if done(v):
            return v, True
        if late and n > 1:
            return v, False
        time.sleep(interval_s)


def mac_to_int(mac: str) -> int:
    parts = mac.split(":")
    if len(parts) != 6:
        raise ValueError(f"bad MAC {mac!r}")
    v = 0
    for p in parts:
        b = int(p, 16)
        if not 0 <= b <= 0xFF:
            raise ValueError(f"bad MAC {mac!r}")
        v = (v << 8) | b
    return v


def ip_to_int(ip: str) -> int:
    parts = [int(p) for p in ip.split(".")]
    if len(parts) != 4 or any(not 0 <= p <= 255 for p in parts):
        raise ValueError(f"bad IPv4 {ip!r}")
    return (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]


def build_ctl(rsfec: bool = True, rxpol: int = 0, txpol: int = 0,
              lpm_mask: int = 0xF, loopback: bool = False,
              sys_reset: bool = False) -> int:
    return ((CTL_SYS_RESET if sys_reset else 0) | (CTL_RSFEC if rsfec else 0)
            | ((rxpol & 0xF) << CTL_RXPOL_SHIFT) | ((txpol & 0xF) << CTL_TXPOL_SHIFT)
            | ((lpm_mask & 0xF) << CTL_LPM_SHIFT) | (CTL_LOOPBACK if loopback else 0))


def decode_ctl(ctl: int) -> "OrderedDict[str, object]":
    return OrderedDict([
        ("sys_reset", ctl & 1), ("rsfec", (ctl >> 1) & 1),
        ("rxpol", "0x%x" % ((ctl >> CTL_RXPOL_SHIFT) & 0xF)),
        ("txpol", "0x%x" % ((ctl >> CTL_TXPOL_SHIFT) & 0xF)),
        ("lpm", "0x%x" % ((ctl >> CTL_LPM_SHIFT) & 0xF)),
        ("loopback", (ctl >> 16) & 1)])


def decode_cmac_status(st: int) -> "OrderedDict[str, object]":
    out = OrderedDict()
    for name, lsb, width in CMAC_STATUS_FIELDS:
        v = (st >> lsb) & ((1 << width) - 1)
        out[name] = format(v, "04b")[::-1] if width == 4 else v   # lane0 first
    return out


def format_cmac_status(st: int) -> str:
    d = decode_cmac_status(st)
    lanes = " ".join(f"{k}[0..3]={d[k]}" for k in
                     ("rsfec_am_lock", "gt_powergood", "rx_reset_done", "tx_reset_done"))
    flags = " ".join(f"{k}={v}" for k, v in d.items() if not isinstance(v, str))
    return f"0x{st:08x} {flags} {lanes}"


def _resolve(ip_dict: dict, name: str, fallback: int) -> Tuple[str, int, int]:
    keys = [k for k in ip_dict if k == name or k.endswith("/" + name)]
    if len(keys) == 1:
        d = ip_dict[keys[0]]
        return keys[0], int(d["phys_addr"]), int(d.get("addr_range", IP_RANGE))
    if len(keys) > 1:
        raise KeyError(f"several IPs named {name}: {keys}")
    log.warning("%s not in ip_dict; using fallback address 0x%08x", name, fallback)
    return "eth100g/" + name + " (fallback)", fallback, IP_RANGE


# --------------------------------------------------------------------------
# driver
# --------------------------------------------------------------------------

class Eth100G:
    """udp_streamer + udp_player + CMAC ctl/status + clock meters.

    The constructor only READS (ID checks), so it is safe for a status dump.
    """

    def __init__(self, ip_dict: Optional[dict] = None, mmio_factory=None,
                 check_ids: bool = True):
        if mmio_factory is None:
            from pynq import MMIO as mmio_factory  # noqa: N813
        if ip_dict is not None and hasattr(ip_dict, "ip_dict"):
            ip_dict = ip_dict.ip_dict          # an Overlay was passed
        ip_dict = ip_dict or {}
        self.names = {}
        m = {}
        for key, (name, addr) in (("s", STREAMER), ("p", PLAYER),
                                  ("g", CMAC_GPIO), ("f", CMAC_FREQ)):
            full, base, rng = _resolve(ip_dict, name, addr)
            self.names[name] = (full, base)
            m[key] = mmio_factory(base, rng)
        self.s, self.p, self.g, self.f = m["s"], m["p"], m["g"], m["f"]
        if check_ids:
            for mm, reg, want, name in ((self.s, STR_ID, STR_ID_VALUE, "udp_streamer"),
                                        (self.p, PLY_ID, PLY_ID_VALUE, "udp_player")):
                got = mm.read(reg)
                if got != want:
                    raise RuntimeError(f"{name}: ID 0x{got:08x}, expected 0x{want:08x} "
                                       f"-- is a zcu216_v49_<N>ch_qsfp build loaded?")
        log.info("eth100g: %s", ", ".join(f"{n} {f}@0x{b:08x}"
                                          for n, (f, b) in self.names.items()))
        self._ctrl = 0

    # -- small helpers --------------------------------------------------------
    def _w64(self, lo_off: int, hi_off: int, value: int) -> None:
        value = int(value) & 0xFFFFFFFFFFFFFFFF
        self.s.write(lo_off, value & 0xFFFFFFFF)
        self.s.write(hi_off, value >> 32)

    # -- streamer ---------------------------------------------------------------
    def set_addresses(self, my_mac: str, my_ip: str) -> None:
        """FPGA-side MAC/IP in both streamer and player (player answers ARP)."""
        mm = mac_to_int(my_mac)
        self.s.write(STR_SRC_MAC_LO, mm & 0xFFFFFFFF)
        self.s.write(STR_SRC_MAC_HI, mm >> 32)
        self.s.write(STR_SRC_IP, ip_to_int(my_ip))
        self.p.write(PLY_MY_MAC_LO, mm & 0xFFFFFFFF)
        self.p.write(PLY_MY_MAC_HI, mm >> 32)
        self.p.write(PLY_MY_IP, ip_to_int(my_ip))

    def player_enable(self) -> None:
        """Player enabled (ARP, TX credit) and selected as the DAC source; the
        DAC plays zeros until a burst arrives."""
        self.p.write(PLY_TX_PORT, TX_PORT)
        self.p.write(PLY_SRC_PORT, TX_SRC_PORT)
        self.p.write(PLY_CTRL, PLY_CTRL_ENABLE | PLY_CTRL_DAC_SRC)

    def probe_formats(self) -> list:
        """§10 formats both the streamer and the player implement: write each
        FMT code and read it back (an unmapped register reads 0), then 0
        (sc16). Only while idle (bring-up)."""
        have = []
        for name, code in FMT_CODES.items():
            self.s.write(STR_FMT, code)
            self.p.write(PLY_FMT, code)
            if self.s.read(STR_FMT) == code and self.p.read(PLY_FMT) == code:
                have.append(name)
        self.s.write(STR_FMT, 0)
        self.p.write(PLY_FMT, 0)
        return have

    def configure(self, src_mac: str, src_ip: str, dst_mac: str, dst_ip: str,
                  src_port: int, dst_port_base: int, nports: int, spp: int,
                  sid: int, pattern: bool, fmt: str = "sc16") -> int:
        """Header template; returns the SPP the RTL accepted. `fmt` (§10) is
        written before SPP, which the RTL coerces to the format's granule."""
        self.s.write(STR_CTRL, 0)            # disabled while the template changes
        smac, dmac = mac_to_int(src_mac), mac_to_int(dst_mac)
        self._zero_port_counter(smac, dmac, src_ip, dst_ip, src_port, sid)
        self.s.write(STR_SRC_MAC_LO, smac & 0xFFFFFFFF)
        self.s.write(STR_SRC_MAC_HI, smac >> 32)
        self.s.write(STR_DST_MAC_LO, dmac & 0xFFFFFFFF)
        self.s.write(STR_DST_MAC_HI, dmac >> 32)
        self.s.write(STR_SRC_IP, ip_to_int(src_ip))
        self.s.write(STR_DST_IP, ip_to_int(dst_ip))
        self.s.write(STR_SRC_PORT, int(src_port) & 0xFFFF)
        self.s.write(STR_DST_PORT_BASE, int(dst_port_base) & 0xFFFF)
        self.s.write(STR_NPORTS, int(nports))
        code = FMT_CODES[fmt]
        self.s.write(STR_FMT, code)
        if self.s.read(STR_FMT) != code:
            raise RuntimeError(f"udp_streamer FMT reads back {self.s.read(STR_FMT)} after "
                               f"writing {code} ({fmt}): this bitstream has no §10 converter")
        self.s.write(STR_SPP, int(spp))
        self.s.write(STR_SID, int(sid) & 0xFFFFFFFF)
        self._ctrl = STR_CTRL_ENABLE | (STR_CTRL_PATTERN if pattern else 0)
        self.s.write(STR_CTRL, self._ctrl | STR_CTRL_CLEAR_STATS)
        self.s.write(STR_CTRL, self._ctrl)
        return self.s.read(STR_SPP)

    def _zero_port_counter(self, smac: int, dmac: int, src_ip: str, dst_ip: str,
                           src_port: int, sid: int) -> None:
        """Bring udp_streamer's destination-port counter back to 0.

        The streamer sends packet i to dst_port_base + (k mod NPORTS) and
        never resets k when the template changes, so a session's first packet
        went to the previous session's next port: after a 4-port session, a
        2-port client's first packet arrived on base + 2 or base + 3 (no flow
        rule: lost to the kernel; with a rule: behind its successor on the
        same queue). k wraps to 0 after any packet sent with NPORTS = 1: send
        one 16-slot packet to the discard port (UDP 9) first.
        """
        self.s.write(STR_SRC_MAC_LO, smac & 0xFFFFFFFF)
        self.s.write(STR_SRC_MAC_HI, smac >> 32)
        self.s.write(STR_DST_MAC_LO, dmac & 0xFFFFFFFF)
        self.s.write(STR_DST_MAC_HI, dmac >> 32)
        self.s.write(STR_SRC_IP, ip_to_int(src_ip))
        self.s.write(STR_DST_IP, ip_to_int(dst_ip))
        self.s.write(STR_SRC_PORT, int(src_port) & 0xFFFF)
        self.s.write(STR_DST_PORT_BASE, 9)
        self.s.write(STR_NPORTS, 1)
        self.s.write(STR_FMT, FMT_CODES["sc16"])
        self.s.write(STR_SPP, 16)
        self.s.write(STR_SID, int(sid) & 0xFFFFFFFF)
        self.s.write(STR_CTRL, STR_CTRL_ENABLE)
        before = self.s.read(STR_PKTS_LO)
        try:
            self.stream_cmd("num_done", 16, True, 0)
        except RuntimeError as e:
            log.warning("udp_streamer port-counter reset: %s", e)
        if not poll(lambda: self.s.read(STR_PKTS_LO), lambda v: v != before, 0.05, 0.0005)[1]:
            log.warning("udp_streamer port-counter reset: no packet went out in 50 ms")
        self.s.write(STR_CTRL, 0)

    def stream_cmd(self, mode: str, num_samps: int, now: bool, time_ticks: int,
                   timeout_s: float = 0.02) -> None:
        """Issue one command; RuntimeError if the RTL does not accept it.

        Acceptance = CMDS advances (it crosses from adc_clk, so poll briefly).
        A start while the streamer is not idle is rejected by the RTL: the
        caller stops first (HwBackend does).
        """
        code = STREAM_MODE_CODES[mode]
        # the previous command must have crossed to adc_clk: the RTL ignores a
        # STREAM_CMD write while one is crossing (an older bitstream reads 0)
        if not poll(lambda: self.s.read(STR_STREAM_CMD), lambda v: not v & STR_STREAM_CMD_BUSY,
                    timeout_s)[1]:
            raise RuntimeError("udp_streamer STREAM_CMD stays busy")
        before = self.s.read(STR_CMDS)
        # operands FIRST: the STREAM_CMD write snapshots them
        self._w64(STR_NUM_SAMPS_LO, STR_NUM_SAMPS_HI, num_samps)
        self._w64(STR_CMD_TIME_LO, STR_CMD_TIME_HI, time_ticks)
        self.s.write(STR_STREAM_CMD, code | (STR_CMD_NOW if now else 0))
        if poll(lambda: self.s.read(STR_CMDS), lambda v: v != before, timeout_s, 0.0005)[1]:
            return
        st = self.status()
        raise RuntimeError(
            f"streamer did not accept {mode} (STATUS=0x{st:08x}"
            f"{' rejected' if st & STR_STATUS_CMD_REJECTED else ''}"
            f"{' streaming' if st & STR_STATUS_STREAMING else ''}, CMDS {before}, "
            f"CTRL=0x{self.s.read(STR_CTRL):08x})")

    def wait_idle(self, timeout_s: float = 0.1) -> bool:
        return poll(self.streaming, lambda v: not v, timeout_s, 0.001)[1]

    def set_time(self, ticks: int) -> None:
        self._w64(STR_TIME_SET_LO, STR_TIME_SET_HI, ticks)
        self.s.write(STR_TIME_CTRL, STR_TIME_CTRL_SET_NOW)

    # -- the time at a known host instant (a carry over a retune, D2) ----------
    def time_bracketed(self, clock: Callable[[], float]) -> Tuple[int, float, float]:
        """(device ticks, host instant, half-width): TIME_NOW read between
        two host stamps. The LO read is the sample (it freezes HI), so the
        device had `ticks` somewhere in [h0, h1]: at their midpoint +- half
        that span."""
        h0 = clock()
        lo = self.s.read(STR_TIME_NOW_LO)
        h1 = clock()
        hi = self.s.read(STR_TIME_NOW_HI)
        return (hi << 32) | lo, (h0 + h1) / 2, (h1 - h0) / 2

    def write_seconds(self, clock: Callable[[], float], n: int = 3) -> float:
        """One AXI-Lite write from here, measured: n writes of TIME_SET_LO
        (harmless: only a TIME_CTRL strobe uses TIME_SET)."""
        h0 = clock()
        for _ in range(n):
            self.s.write(STR_TIME_SET_LO, 0)
        return (clock() - h0) / n

    def time_load_at(self, value_at: Callable[[float], int], clock: Callable[[], float],
                     lead_s: float) -> Tuple[int, float, float]:
        """Load value_at(h) now, h = the host instant the load is predicted to
        happen: lead_s after the stamp taken just before TIME_SET is written
        (the TIME_CTRL strobe is the third write after it). -> (value,
        stamp before, stamp after)."""
        h0 = clock()
        v = int(value_at(h0 + lead_s))
        self._w64(STR_TIME_SET_LO, STR_TIME_SET_HI, v)
        self.s.write(STR_TIME_CTRL, STR_TIME_CTRL_SET_NOW)
        return v, h0, clock()

    # -- TTL event inputs (udp_streamer.v) -------------------------------------
    def ttl_present(self) -> bool:
        """FEATURES [1]: the build has TTL inputs (of any revision)."""
        return bool(self.s.read(STR_FEATURES) & STR_FEATURE_TTL)

    def ttl_revision(self) -> int:
        """TTL_INFO [7:4]; 0 on a build without TTL inputs (or one from before
        the hold and the time base generation)."""
        if not self.ttl_present():
            return 0
        return (self.s.read(STR_TTL_INFO) >> 4) & 0xF

    def ttl_info(self) -> Tuple[int, int, int]:
        """(inputs, events per packet, FIFO depth); (0, 0, 0) on a build without
        them, or with an older revision than TTL_REVISION (revision 0: no time
        base generation, its retunes cannot be held; revision 1: the events
        travel in the streamer's own event frames, which this daemon no
        longer drives -- treated as none)."""
        if self.ttl_revision() < TTL_REVISION:
            return 0, 0, 0
        v = self.s.read(STR_TTL_INFO)
        return v & 0xF, (v >> 8) & 0xFF, v >> 16

    def ttl_write(self, rise: int, fall: int, test: int, half: int, gap: int,
                  dst: Optional[Tuple[str, str, int]]) -> None:
        """The whole TTL configuration (revision 2). dst = (host IP, host MAC,
        async port): the status destination of udp_player (its HOST_MAC,
        HOST_IP, then ASYNC_PORT, whose write commits the three as one unit;
        the packets switch between two packets), then TTL_SEND on; an
        unchanged destination is not rewritten. None: TTL_SEND off (records
        discarded and counted in PLY_TTL_DISCARDED); the destination stays."""
        if dst is not None:
            self.ttl_set_destination(*dst)
        self.s.write(STR_TTL_RISE, int(rise))
        self.s.write(STR_TTL_FALL, int(fall))
        if int(half) != self.s.read(STR_TTL_TEST_HALF):      # quasi-static: change it stopped
            self.s.write(STR_TTL_TEST, 0)
            self.s.write(STR_TTL_TEST_HALF, int(half))
        self.s.write(STR_TTL_TEST, int(test))
        self.s.write(STR_TTL_GAP, int(gap))
        self._ttl_send(dst is not None)

    def status_destination(self) -> Tuple[int, int, int, int]:
        """udp_player's HOST_MAC lo/hi, HOST_IP, ASYNC_PORT registers (what the
        last commit sent, if the daemon wrote them in that order)."""
        return (self.p.read(PLY_HOST_MAC_LO), self.p.read(PLY_HOST_MAC_HI) & 0xFFFF,
                self.p.read(PLY_HOST_IP), self.p.read(PLY_ASYNC_PORT) & 0xFFFF)

    def ttl_set_destination(self, ip: str, mac: str, port: int, timeout_s: float = 0.01) -> None:
        """The status destination (shared by the TX status and the TTL status
        packets: one per claim): MAC, IP, then the committing ASYNC_PORT
        write, after any earlier commit has crossed; nothing if the
        registers already hold it (a commit then is harmless, but needless)."""
        m = mac_to_int(mac)
        want = (m & 0xFFFFFFFF, m >> 32, ip_to_int(ip), int(port) & 0xFFFF)
        if self.status_destination() == want:
            return
        if not poll(lambda: self.p.read(PLY_CTRL), lambda v: not v & PLY_CTRL_DST_COMMIT, timeout_s)[1]:
            raise RuntimeError("udp_player destination commit stays busy")
        self.p.write(PLY_HOST_MAC_LO, want[0])
        self.p.write(PLY_HOST_MAC_HI, want[1])
        self.p.write(PLY_HOST_IP, want[2])
        self.p.write(PLY_ASYNC_PORT, want[3])

    def _ttl_send(self, on: bool, timeout_s: float = 0.01) -> None:
        """TTL_SEND (with its key), after the previous value has crossed (a
        write during a crossing is applied after it: this keeps the order
        plain)."""
        if not poll(lambda: self.s.read(STR_TTL_SEND), lambda v: not v & STR_TTL_SEND_BUSY, timeout_s)[1]:
            raise RuntimeError("udp_streamer TTL_SEND stays busy")
        self.s.write(STR_TTL_SEND, STR_TTL_SEND_ON if on else STR_TTL_SEND_OFF)

    def ttl_session(self, value: int) -> None:
        self.s.write(STR_TTL_SESSION, int(value) & 0xFFFFFFFF)

    def ttl_holds(self) -> int:
        """TTL_HOLD [15:8]: holds begun, mod 256."""
        return (self.s.read(STR_TTL_HOLD) >> 8) & 0xFF

    def ttl_hold(self, on: bool, timeout_s: float = 0.05) -> int:
        """TTL_HOLD on / off, and wait until the converter clock domain has
        it: on -- no event is produced or counted any more and none is left in
        the pipeline; off -- inputs watched again. Returns the hold count
        (holds begun, mod 256). Raises RuntimeError if it does not take effect
        (e.g. the converter clock is not running); a hold that does not take
        effect is written off again. A hold is confirmed by HELD AND the hold
        count moving on: a HELD left over from a release that did not take
        effect is waited out first, never taken as the confirmation."""
        deadline = time.monotonic() + timeout_s

        def wait(cond, what):
            v, ok = poll(lambda: self.s.read(STR_TTL_HOLD), cond, max(0.0, deadline - time.monotonic()))
            if not ok:
                raise RuntimeError(f"udp_streamer TTL_HOLD: {what} after {timeout_s:g} s")
            return v
        if not on:
            self.s.write(STR_TTL_HOLD, 0)
            return (wait(lambda v: not v & STR_TTL_HELD, "release not in effect") >> 8) & 0xFF
        try:
            v0 = wait(lambda v: not v & STR_TTL_HELD, "a previous release still not in effect")
            self.s.write(STR_TTL_HOLD, STR_TTL_HOLD_ON)
            h0 = (v0 >> 8) & 0xFF
            v = wait(lambda v: v & STR_TTL_HELD and (v >> 8) & 0xFF != h0, "hold not in effect")
            return (v >> 8) & 0xFF
        except RuntimeError:
            self.s.write(STR_TTL_HOLD, 0)
            raise

    def ttl_tbgen(self) -> int:
        """The time base generation in effect (TTL_TBGEN)."""
        return self.s.read(STR_TTL_TBGEN)

    def ttl_wait_tbgen(self, before: int, timeout_s: float = 0.01) -> int:
        """After a load: TTL_TBGEN once it has moved on from `before` (it
        crosses from the converter clock domain with the status snapshot)."""
        g, ok = poll(lambda: self.s.read(STR_TTL_TBGEN), lambda v: v != before, timeout_s)
        if not ok:
            raise RuntimeError("udp_streamer TTL_TBGEN did not move after a time load")
        return g

    def ttl_state(self, n: int) -> dict:
        return dict(rise=self.s.read(STR_TTL_RISE), fall=self.s.read(STR_TTL_FALL),
                    test=self.s.read(STR_TTL_TEST), test_half=self.s.read(STR_TTL_TEST_HALF),
                    gap=self.s.read(STR_TTL_GAP), send=self.s.read(STR_TTL_SEND) & 1,
                    session=self.s.read(STR_TTL_SESSION), tbgen=self.s.read(STR_TTL_TBGEN),
                    hold=self.s.read(STR_TTL_HOLD),
                    levels=self.s.read(STR_TTL_LEVELS), events=self.s.read(STR_TTL_EVENTS),
                    drops=self.s.read(STR_TTL_DROPS), ttl_pkts=self.p.read(PLY_TTL_PKTS),
                    discarded=self.p.read(PLY_TTL_DISCARDED),
                    epoch=self.p.read(PLY_TTL_EPOCH),
                    status_pkts=self.p.read(PLY_STATS["status_pkts"]),
                    counts=[self.s.read(STR_TTL_COUNT0 + 4 * i) for i in range(n)])

    # -- timed TTL outputs (ttl_out.v, FEATURES [4]) -----------------------------
    # Page 1 is touched only after ttl_out_info() has seen FEATURES [4] set
    # (_out_ok): on an older image the same offsets are page 0's registers.
    _out_ok = False
    _out_late = 0            # CTRL [0] (apply_late), carried by every CTRL write
    _out_thi = None          # T_HI as last written (None: unknown, write it)
    _out_rev = 0             # TTL_OUT_INFO revision of the usable block

    def ttl_out_present(self) -> bool:
        """FEATURES [4]: the build has timed TTL outputs (of any revision)."""
        return bool(self.s.read(STR_FEATURES) & STR_FEATURE_TTL_OUT)

    def ttl_out_info(self) -> Tuple[int, int, int, int]:
        """(outputs, revision, D_OUT beats, FIFO depth). (0, 0, 0, 0) without
        FEATURES [4] (page 1 not read); (0, revision, 0, 0) for a revision
        this daemon does not drive or a malformed INFO. Enables the other
        ttl_out_* accessors only for a usable block."""
        self._out_ok, self._out_thi, self._out_rev = False, None, 0
        if not self.ttl_out_present():
            return 0, 0, 0, 0
        v = self.s.read(STR_TTL_OUT_INFO)
        n, rev, d_out, depth = v & 0xF, (v >> 4) & 0xF, (v >> 8) & 0xFF, v >> 16
        if rev not in TTL_OUT_REVISIONS or not 1 <= n <= TTL_OUT_MAX or depth == 0:
            return 0, rev, 0, 0
        self._out_ok, self._out_rev = True, rev
        self._out_late = self.s.read(STR_TTL_OUT_CTRL) & TTL_OUT_APPLY_LATE
        return n, rev, d_out, depth

    def _out(self):
        if not self._out_ok:
            raise RuntimeError("udp_streamer: no timed TTL outputs (FEATURES [4] = 0: page 1 is "
                               "page 0 aliased; not touched)")
        return self.s

    def ttl_out_quiet(self) -> None:
        """--no-load (a used FPGA): queued events flushed (the mode kept), if
        the image has outputs; nothing on an image without them."""
        if self.ttl_out_info()[0]:
            self.ttl_out_ctrl(TTL_OUT_FLUSH)

    def ttl_out_ctrl(self, strobes: int = 0) -> None:
        """A CTRL write: apply_late (the level) and the W1 strobes given."""
        self._out().write(STR_TTL_OUT_CTRL, self._out_late | (strobes & (TTL_OUT_CLEAR | TTL_OUT_FLUSH)))
        if strobes & TTL_OUT_FLUSH:
            self._out_thi = None

    def ttl_out_set_mode(self, apply_late: bool) -> bool:
        self._out_late = TTL_OUT_APPLY_LATE if apply_late else 0
        self.ttl_out_ctrl(0)
        return bool(self._out().read(STR_TTL_OUT_CTRL) & TTL_OUT_APPLY_LATE)

    def ttl_out_oe(self, mask: Optional[int] = None) -> int:
        s = self._out()
        if mask is not None:
            s.write(STR_TTL_OUT_OE, int(mask) & 0xFF)
        return s.read(STR_TTL_OUT_OE) & 0xFF

    def ttl_out_set(self, mask: int, value: int) -> None:
        self._out().write(STR_TTL_OUT_SET, ((int(value) & 0xFF) << 8) | (int(mask) & 0xFF))

    def ttl_out_levels(self) -> Tuple[int, int, int]:
        """(levels, OE in effect, pins read back)."""
        v = self._out().read(STR_TTL_OUT_SET)
        return v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF

    def ttl_out_forget_hi(self) -> None:
        self._out_thi = None

    def ttl_out_push(self, events) -> None:
        """Queue [(T, mask, value), ...] in that order: T_LO, T_HI only when it
        differs from the last one written, PUSH -- 2 writes per event
        typically. The FPGA refuses (and counts) a T below the previous one
        or a push into a full FIFO; the caller checks PUSHED."""
        w = self._out().write
        hi_last = self._out_thi
        try:
            for t, m, v in events:
                hi = t >> 32
                if hi != hi_last:
                    w(STR_TTL_OUT_T_HI, hi)
                    hi_last = hi
                w(STR_TTL_OUT_T_LO, t & 0xFFFFFFFF)
                w(STR_TTL_OUT_PUSH, (v << 8) | m)
        finally:
            self._out_thi = hi_last

    def ttl_out_epoch(self) -> int:
        return self._out().read(STR_TTL_OUT_EPOCH)

    def ttl_out_busy(self) -> bool:
        """Revision 2: a purge in progress (CTRL [17]: PUSHes refused, BUSY);
        revision 1 has no such state (False)."""
        return self._out_rev >= 2 and bool(self._out().read(STR_TTL_OUT_CTRL) & TTL_OUT_BUSY_FLAG)

    def ttl_out_wait_idle(self, timeout_s: float) -> bool:
        """Until no purge is in progress (revision 2; at once on revision 1)."""
        if self._out_rev < 2:
            return True
        return poll(self.ttl_out_busy, lambda b: not b, timeout_s)[1]

    def ttl_out_purges(self) -> int:
        """Revision 2: purges completed (EPOCH [23:16], mod 256); 0 on revision 1."""
        return (self.ttl_out_epoch() >> 16) & 0xFF if self._out_rev >= 2 else 0

    def ttl_out_queued(self) -> int:
        return self._out().read(STR_TTL_OUT_QUEUED)

    def ttl_out_pushed(self) -> int:
        return self._out().read(STR_TTL_OUT_PUSHED)

    def ttl_out_flushed(self) -> int:
        return self._out().read(STR_TTL_OUT_FLUSHED)

    def ttl_out_refused(self) -> Tuple[int, int, int]:
        """(SEQ_ERR, FULL, BUSY): PUSHes refused so far (BUSY 0 on revision 1)."""
        s = self._out()
        return (s.read(STR_TTL_OUT_SEQ_ERR), s.read(STR_TTL_OUT_FULL),
                s.read(STR_TTL_OUT_BUSY) if self._out_rev >= 2 else 0)

    def ttl_out_state(self) -> dict:
        s = self._out()
        lv, oe, pins = self.ttl_out_levels()
        ctrl = s.read(STR_TTL_OUT_CTRL)
        epoch = s.read(STR_TTL_OUT_EPOCH)
        lo = s.read(STR_TTL_OUT_LAST_LO)        # freezes HI
        hi = s.read(STR_TTL_OUT_LAST_HI)
        return dict(levels=lv, oe=oe, pins=pins, queued=s.read(STR_TTL_OUT_QUEUED),
                    executed=s.read(STR_TTL_OUT_EXECUTED), late=s.read(STR_TTL_OUT_LATE),
                    late_flag=int(bool(ctrl & TTL_OUT_LATE_FLAG)), apply_late=ctrl & TTL_OUT_APPLY_LATE,
                    seq_err=s.read(STR_TTL_OUT_SEQ_ERR), full=s.read(STR_TTL_OUT_FULL),
                    flushed=s.read(STR_TTL_OUT_FLUSHED), pushed=s.read(STR_TTL_OUT_PUSHED),
                    last=(hi << 32) | lo, epoch=epoch,
                    busy=int(self._out_rev >= 2 and bool(ctrl & TTL_OUT_BUSY_FLAG)),
                    refused_busy=s.read(STR_TTL_OUT_BUSY) if self._out_rev >= 2 else 0,
                    purges=(epoch >> 16) & 0xFF if self._out_rev >= 2 else 0)

    def get_time(self) -> int:
        lo = self.s.read(STR_TIME_NOW_LO)   # freezes HI
        hi = self.s.read(STR_TIME_NOW_HI)
        return (hi << 32) | lo

    def status(self) -> int:
        return self.s.read(STR_STATUS)

    def pkts(self) -> int:
        """Packets the streamer has emitted (64-bit, monotonic)."""
        while True:
            hi = self.s.read(STR_PKTS_HI)
            lo = self.s.read(STR_PKTS_LO)
            if self.s.read(STR_PKTS_HI) == hi:
                return (hi << 32) | lo

    def streaming(self) -> bool:
        return bool(self.status() & STR_STATUS_STREAMING)

    def streamer_stats(self) -> Dict[str, object]:
        st = self.status()
        return OrderedDict([
            ("pkts", self.s.read(STR_PKTS_LO) | (self.s.read(STR_PKTS_HI) << 32)),
            ("overflows", self.s.read(STR_OVERFLOWS)),
            ("fifo_hwm", self.s.read(STR_FIFO_HWM)),
            ("cmds", self.s.read(STR_CMDS)),
            ("streaming", int(bool(st & STR_STATUS_STREAMING))),
            ("cmac_rx_aligned", int(bool(st & STR_STATUS_RX_ALIGNED))),
            ("cmac_tx_ready", int(bool(st & STR_STATUS_TX_READY))),
            ("cmd_rejected", int(bool(st & STR_STATUS_CMD_REJECTED))),
            ("ctrl", "0x%08x" % self.s.read(STR_CTRL)),
            ("spp", self.s.read(STR_SPP)),
            ("fmt", self.s.read(STR_FMT)),
            ("time", self.get_time()),
        ])

    def stats(self) -> Dict[str, object]:
        """Everything for the `stats` command (streamer + player + CMAC)."""
        s = self.streamer_stats()
        # no MAC statistics block in this build: the streamer's packet count is
        # what the CMAC was handed
        s["cmac_tx_pkts"] = s["pkts"]
        st = self.cmac_status()
        s["cmac_status"] = "0x%08x" % st
        s["cmac_aligned"] = int(bool(st & ST_RX_ALIGNED))
        s["refclk_khz"] = self.refclk_khz()
        s["usrclk_khz"] = self.usrclk_khz()
        for k, v in self.player_stats().items():
            s["tx_" + k] = v
        return s

    # -- player (host -> DAC) --------------------------------------------------
    def tx_buf_words(self) -> int:
        return self.p.read(PLY_TX_BUF_WORDS)

    def consumed_words(self) -> int:
        return self.p.read(PLY_CONSUMED)

    def player_setup(self, my_mac: str, my_ip: str, host_mac: str,
                     host_ip: str, async_port: int, fc_interval: int,
                     sid: int, tx_port: int = TX_PORT,
                     src_port: int = TX_SRC_PORT, fmt: str = "sc16") -> int:
        """Program addresses, flush, select the player as DAC source.

        Returns the consumed-word count after the flush: it is free-running
        (only a reset clears it), so the host must use it as its baseline.
        """
        # flush with the player still enabled: a flush adds the buffered words
        # to consumed, so the host's credit stays exact
        self.p.write(PLY_CTRL, PLY_CTRL_LEVELS | PLY_CTRL_FLUSH)
        mm, hm = mac_to_int(my_mac), mac_to_int(host_mac)
        self.p.write(PLY_MY_MAC_LO, mm & 0xFFFFFFFF)
        self.p.write(PLY_MY_MAC_HI, mm >> 32)
        self.p.write(PLY_MY_IP, ip_to_int(my_ip))
        self.p.write(PLY_TX_PORT, int(tx_port) & 0xFFFF)
        self.p.write(PLY_HOST_MAC_LO, hm & 0xFFFFFFFF)
        self.p.write(PLY_HOST_MAC_HI, hm >> 32)
        self.p.write(PLY_HOST_IP, ip_to_int(host_ip))
        self.p.write(PLY_ASYNC_PORT, int(async_port) & 0xFFFF)
        self.p.write(PLY_SRC_PORT, int(src_port) & 0xFFFF)
        self.p.write(PLY_FC_INTERVAL, int(fc_interval))
        self.p.write(PLY_SID, int(sid) & 0xFFFFFFFF)
        code = FMT_CODES[fmt]           # §10, written while flushed (idle)
        self.p.write(PLY_FMT, code)
        if self.p.read(PLY_FMT) != code:
            raise RuntimeError(f"udp_player FMT reads back {self.p.read(PLY_FMT)} after "
                               f"writing {code} ({fmt}): this bitstream has no §10 converter")
        # the untimed-start gate, at most half the credit (quasi-static: idle)
        self.p.write(PLY_USTART, min(USTART_WORDS, self.tx_buf_words() // 2))
        self.p.write(PLY_UTIMEOUT, UTIMEOUT_CYCLES)
        ctrl = PLY_CTRL_ENABLE | PLY_CTRL_DAC_SRC
        self.p.write(PLY_CTRL, ctrl | PLY_CTRL_CLEAR_STATS)
        self.p.write(PLY_CTRL, ctrl)
        return self.consumed_words()

    def player_stop(self) -> None:
        """Flush the TX buffer; the DAC gets zeros (an idle player outputs
        zeros; it stays the DAC source). The player stays enabled so ARP keeps
        working."""
        ctrl = PLY_CTRL_ENABLE | PLY_CTRL_DAC_SRC
        self.p.write(PLY_CTRL, ctrl | PLY_CTRL_FLUSH)
        self.p.write(PLY_CTRL, ctrl)

    def player_stats(self) -> Dict[str, object]:
        out = OrderedDict((k, self.p.read(off)) for k, off in PLY_STATS.items())
        st = self.p.read(PLY_STATUS)
        out["playing"] = int(bool(st & PLY_STATUS_PLAYING))
        out["buffer_empty"] = int(bool(st & PLY_STATUS_BUF_EMPTY))
        out["ctrl"] = "0x%08x" % self.p.read(PLY_CTRL)
        out["buf_words"] = self.p.read(PLY_TX_BUF_WORDS)
        out["fmt"] = self.p.read(PLY_FMT)
        return out

    # -- CMAC (AXI GPIO) ----------------------------------------------------------
    def cmac_ctl(self) -> int:
        return self.g.read(GPIO_DATA)

    def cmac_set_ctl(self, ctl: int) -> None:
        self.g.write(GPIO_DATA, int(ctl) & 0xFFFFFFFF)

    def cmac_status(self) -> int:
        return self.g.read(GPIO2_DATA)

    def cmac_aligned(self) -> bool:
        return bool(self.cmac_status() & ST_RX_ALIGNED)

    def cmac_reset_pulse(self, ctl: Optional[int] = None, hold_s: float = 0.01) -> int:
        """GT sys_reset: bit0 = 1, then 0, other ctl bits kept (or set to `ctl`)."""
        base = (self.cmac_ctl() if ctl is None else int(ctl)) & ~CTL_SYS_RESET
        self.cmac_set_ctl(base | CTL_SYS_RESET)
        time.sleep(hold_s)
        self.cmac_set_ctl(base)
        return base

    def cmac_wait_aligned(self, timeout_s: float = 5.0, poll_s: float = 0.5,
                          report: Optional[Callable[[float, int], None]] = None) -> bool:
        t0 = time.monotonic()
        next_report = t0
        n = 0
        while True:
            now = time.monotonic()           # BEFORE the read: a timeout rests on a later read
            st = self.cmac_status()
            n += 1
            if report is not None and (now >= next_report or st & ST_RX_ALIGNED):
                report(now - t0, st)
                next_report = now + poll_s
            if st & ST_RX_ALIGNED:
                return True
            if now - t0 > timeout_s and n > 1:
                return False
            time.sleep(min(0.05, poll_s))

    # -- clock meters ---------------------------------------------------------------
    def refclk_khz(self) -> int:
        return self.f.read(FREQ_REFCLK)

    def usrclk_khz(self) -> int:
        return self.f.read(FREQ_USRCLK)
