"""Timed TTL outputs (ttl_out.v), the daemon side, and the pin roles of
the TTL inputs.

The FPGA (udp_streamer page 1, FEATURES [4]; ZCU216: PMOD1_0..7) holds
one queue of {T, mask, value} events for all eight outputs: at device time T
(ticks of the timekeeper the input stamps use) the outputs in mask take the
bits of value. This module drives that block through eth100g.Eth100G
(ttl_out_*), under the backend's lock:

  * ttl_out_enable / set_ttl_out: OE and the immediate SET. Before a pin
    is driven (its OE bit newly set) its read-back is watched with OE 0 for
    ENABLE_WATCH_S: an undriven ZCU216 PMOD1 pin reads steady HIGH, so one
    that reads low or changes is driven from outside and is not enabled
    (ERR naming it; nothing changed) unless the command says `force`.
  * ttl_out_at / ttl_out_seq / ttl_out_pulse: one ATOMIC batch. Checked
    first -- masks and values within the outputs, T < 2^63, T
    non-decreasing (also against the last event this daemon queued, while
    TTL_OUT_EPOCH says the FPGA's previous-T check still holds it), no event
    in the beat of the last one already queued -- these first: the FPGA
    would refuse such an event (SEQ_ERR) -- then no output changed twice
    within MIN_PIN_NS (20 ns, provisional: HD-bank pads and the level
    shifter; against the last change queued on that pin, kept across a
    flush when it may have executed), free space (depth - QUEUED). Whether
    an event is late is the FPGA's to decide (drop / apply_late), never
    refused here
    -- then the events of one beat merged into one (later ones win per bit:
    the FPGA executes one event per beat; revision 2 refuses a second one in
    a beat, SEQ_ERR), then, revision 2, any purge in progress waited out
    (BUSY would refuse the pushes), then pushed (T_LO, T_HI only when it
    changes, PUSH), then checked: PUSHED moved by exactly the events pushed
    and TTL_OUT_EPOCH unchanged (a time base change the daemon did not
    make during the batch, e.g. the end of an ADC reset, or a refusal the
    checks above did not foresee). Otherwise the queue is
    FLUSHED (this batch and everything queued before it: the FPGA cannot
    take back part of a queue) and the command answers ERR saying so.
    Events of one beat given in two commands (ttl4.on() then ttl5.on() for
    the same T): the second is refused with ERR -- one beat holds one event
    and the first is already queued; give them in one ttl_out_seq (merged:
    both take effect) or one event with both bits in the mask.
  * Time base changes (set_time, a retune, a reload):
    the FPGA discards every event queued before one (revision 1: tag r;
    revision 2: a purge, PUSHes refused while it runs). The daemon makes
    sure the writer has seen the new time base before it queues again
    (revision 1: TTL_OUT_EPOCH r moved on; revision 2, the rule: the
    purge count EPOCH [23:16] moved on, THEN busy clear, and the same a
    snapshot later: _settled, used by before_change / after_change, every
    flush and before_clock: the hold's purge over BEFORE the
    converter clock is touched) and logs how many queued events were
    discarded (FLUSHED delta). Busy alone is not enough: it rises only once
    the status snapshot with the change arrives (~30 adc_clk cycles), so a
    batch is judged SNAP_S after its last push (a change just before it:
    ERR, flushed).
  * BUSY stuck (a purge that does not end: the converter clock stopped, or
    its reset held with events queued): loud (log error, get_ttl_out
    stuck=1, stuck_why), every push refused naming it, cleared by the next
    check that finds the purge over. No register write or s_axi reset ends
    it (the RTL's purge protocol has no reset); a reload does.
  * Safe state at claim end, a new claim, every bring-up and daemon exit:
    flush, levels 0, OE 0 (every pin high-Z) -- unless --keep-ttl-out /
    config keep_ttl_out: then only the flush (levels and OE kept).

Pin roles: a ZCU216 TTL image has PMOD0_0..7 = eight TTL inputs (input
i = PMOD0_i, all alike) and PMOD1_0..7 = eight timed TTL outputs.
`info ttl_pins=`.
"""
from __future__ import annotations

import logging
import time
from typing import Callable, List, Optional, Sequence, Tuple

log = logging.getLogger("uhd_rfsoc.ttl_out")

M32 = 0xFFFFFFFF
MODES = ("drop", "apply_late")
OUT_PINS = "pmod1"           # where the outputs are (ZCU216: output i = PMOD1_i)


class TtlOutError(Exception):
    """A request the outputs cannot honour (-> BackendError -> ERR)."""


# -- pin roles ---------------------------------------------------------------------
def input_pins(ttl_n: int, board_prefix: str) -> str:
    """Where the TTL inputs are (info ttl_pins=): pmod0 on a ZCU216 image
    with inputs (input i = PMOD0_i), none without inputs (or on a board
    without a TTL header)."""
    if ttl_n <= 0 or board_prefix != "zcu216":
        return "none"
    return "pmod0"


def pin_name(pins: str, i: int) -> str:
    """Input i's connector pin: PMOD0_i, else 'input i'."""
    return f"PMOD0_{i}" if pins == "pmod0" else f"input {i}"


def pins_range(pins: str, n: int) -> str:
    """'PMOD0_0..7' for n = 8 inputs on pmod0."""
    if n <= 0:
        return "none"
    if pins == "pmod0":
        return f"PMOD0_0..{n - 1}" if n > 1 else "PMOD0_0"
    return f"inputs 0..{n - 1}"


def no_outputs_note(board_prefix: str, revision: int = 0) -> str:
    """Why an image has no outputs (get_ttl_out note=, the ERR of the rest)."""
    if revision:
        from eth100g import TTL_OUT_REVISION
        return (f"this image's TTL outputs are revision {revision}, this daemon drives "
                f"{TTL_OUT_REVISION}: not used -- rebuild the bitstream")
    if board_prefix == "zcu216":
        return ("the loaded image has no timed TTL outputs: on a ZCU216 they are in the 1- and "
                "16-channel fs 2500 MS/s builds (zcu216_v49_1ch_qsfp_f2_fs2500, "
                "zcu216_v49_16ch_qsfp_f8_fs2500)")
    return f"no TTL outputs on this board ({board_prefix or 'unknown'}: TTL_OUT_N 0)"


def merge_beats(events: Sequence[Tuple[int, int, int]], beat: int) -> List[Tuple[int, int, int]]:
    """Events of one beat (T // beat) as one: the first T, the masks OR-ed,
    per bit the value of the last event that names it. In order."""
    out: List[Tuple[int, int, int]] = []
    last = -1                                 # the beat of out[-1]
    for t, m, v in events:
        v &= m
        bt = t // beat
        if bt == last:
            t0, m0, v0 = out[-1]
            out[-1] = (t0, m0 | m, (v0 & ~m) | v)
        else:
            out.append((t, m, v))
            last = bt
    return out


class TtlOut:
    """The outputs of one loaded FPGA (made at every bring-up)."""

    SYNC_S = 0.01            # wait for the writer to see a new time base (r crosses in ~4 cycles)
    PURGE_S = 0.05           # revision 2: wait for a purge to end (<= 515 entries + crossings: ~35 us at 15 MHz)
    DRAIN_S = 0.005          # wait for the discards at the head (within a few cycles)
    SET_S = 0.002            # wait for SET's levels to read back (~6 cycles + the snapshot)
    # an adc-side change reaches the register side with the
    # next status snapshot (~30 adc_clk cycles: 2 us at 15.36 MHz); BUSY
    # reads 0 until then. EPOCH read again after this long has every change
    # made before the first read in it (10 snapshots at the slowest clock)
    SNAP_S = 20e-6
    # the minimum time between two changes of ONE pin (any two queued
    # events whose masks name it). PROVISIONAL, until ttl_loop_check
    # measures the narrowest pulse that reaches the PMOD1 header: the pins
    # are LVCMOS18 pads in an HD bank (12 mA, slow slew) behind the board's
    # level shifter, which do not pass a one-beat (3.2 ns) pulse. Enforced
    # when the tick rate is known (the hardware backend).
    MIN_PIN_NS = 20.0
    # (safety) before driving a pin, its read-back with OE 0 is watched
    # this long (ENABLE_SAMPLES reads): low or changing = driven from outside
    ENABLE_WATCH_S = 0.05
    ENABLE_SAMPLES = 11

    def __init__(self, eth, lock, beat_ticks: Callable[[], int], pr: Callable[[str], None],
                 info: Tuple[int, int, int, int], keep: bool = False,
                 clock: Callable[[], float] = time.monotonic,
                 tick_rate: Optional[Callable[[], float]] = None,
                 sleep: Callable[[float], None] = time.sleep):
        self.eth, self.lock, self._beat, self._pr = eth, lock, beat_ticks, pr
        self.n, self.revision, self.d_out, self.depth = info
        self.full = (1 << self.n) - 1
        self.keep = bool(keep)
        self.mode = "apply_late" if getattr(eth, "_out_late", 0) else "drop"
        self._clock = clock
        self._sleep = sleep
        # the FPGA's previous-T check as this daemon last left it: (EPOCH
        # then, T of the last event queued); valid while EPOCH is unchanged
        self._prev: Optional[Tuple[int, int]] = None
        self._tick_rate = tick_rate
        # per pin, the T of the last event queued that names it (valid with _prev)
        self._pin_t: List[Optional[int]] = [None] * self.n
        # BUSY stuck (a purge that did not end): why, or ""
        self.stuck = ""

    # -- helpers ------------------------------------------------------------------
    @property
    def beat_ticks(self) -> int:
        return max(1, int(self._beat()))

    def _mask(self, m: int, what: str = "mask") -> int:
        m = int(m)
        if not 0 <= m <= self.full:
            raise TtlOutError(f"TTL output {what} {m} beyond the {self.n} outputs (0..{self.full})")
        return m

    @property
    def min_pin_ticks(self) -> int:
        """MIN_PIN_NS in ticks of the loaded build (rounded up); 0: not
        enforced (no tick rate)."""
        if self._tick_rate is None:
            return 0
        import math
        return int(math.ceil(self.MIN_PIN_NS * 1e-9 * float(self._tick_rate()) - 1e-9))

    def _check_pins(self, merged: Sequence[Tuple[int, int, int]], last: List[Optional[int]]) -> List[Optional[int]]:
        """The per-pin minimum spacing over `merged`, starting from `last`
        (per pin: T of its last queued event, or None). -> the new per-pin
        T, or TtlOutError naming the pin. Runs after the order checks, so
        T >= every pin's last T while the FPGA's previous-T check holds; an
        event before a pin's last change (only after a flush, which keeps the
        changes that may have executed: T <= the time then) is in the past:
        late, the FPGA's to drop or apply, not a spacing question."""
        mn = self.min_pin_ticks
        last = list(last)
        for t, m, _ in merged:
            for j in range(self.n):
                if not (m >> j) & 1:
                    continue
                if mn and last[j] is not None and 0 <= t - last[j] < mn:
                    rate = float(self._tick_rate())
                    raise TtlOutError(
                        f"T {t}: PMOD1_{j} changes {t - last[j]} ticks ({(t - last[j]) / rate * 1e9:.3g} ns) "
                        f"after its previous change at T {last[j]}; the minimum between two changes of one "
                        f"output is {mn} ticks ({self.MIN_PIN_NS:g} ns: provisional, until measured on "
                        f"hardware -- an HD-bank LVCMOS18 pad and the level shifter do not pass narrower "
                        f"pulses): nothing queued")
                last[j] = t
        return last

    def _forget(self) -> None:
        """A time base change: nothing queued before it relates to the new
        ticks (the per-pin record too)."""
        self._prev = None
        self._pin_t = [None] * self.n
        self.eth.ttl_out_forget_hi()

    # -- purges (revision 2) -----------------------------------------------------------------
    # The rule after anything that starts a purge (a FLUSH, a hold, a load,
    # the converter reset): EPOCH [23:16] (purges completed) moved on from
    # its value before, THEN busy (EPOCH [24]) clear -- and, read again
    # SNAP_S later, the same (no other change on its way in a status
    # snapshot). Busy alone is not enough: it rises only once the snapshot
    # with the change arrives, so it can read 0 right after the change and a
    # push then is accepted and purged (FLUSHED).
    def _settled(self, p0: Optional[int], timeout: float) -> Tuple[int, bool]:
        """Wait for the rule (p0: the purge count before; None: no purge
        expected, only busy clear and steady). -> (EPOCH, met)."""
        from eth100g import poll, TTL_OUT_EPOCH_BUSY
        e = self.eth
        end = time.monotonic() + timeout
        moved = p0 is None
        while True:
            v, ok = poll(e.ttl_out_epoch,
                         lambda v: (moved or (v >> 16) & 0xFF != p0) and not v & TTL_OUT_EPOCH_BUSY,
                         max(0.0, end - time.monotonic()))
            if not ok:
                return v, False
            moved = True
            self._sleep(self.SNAP_S)
            v2 = e.ttl_out_epoch()
            if v2 == v:
                return v, True
            # a change arrived (or a purge ended) meanwhile: wait for it too

    def _set_stuck(self, why: str) -> None:
        """BUSY stuck: loud, visible in get_ttl_out (stuck=1, stuck_why),
        every push refused naming it, until a later check finds the purge
        over (_check_stuck). The purge needs the converter clock running and
        out of reset (the adc side reads the queue out and reports); no
        register write and no s_axi reset ends it -- a reload does."""
        first = not self.stuck
        self.stuck = why
        log.error("TTL outputs: BUSY STUCK: %s", why)
        if first:
            self._pr(f"[o] TTL outputs: BUSY STUCK -- {why}; every push is refused until the purge ends "
                     f"(it needs the converter clock running; recovery: a reload of the bitstream -- a rate / "
                     f"channel change to another build, or a daemon restart)")

    def _check_stuck(self) -> bool:
        """Stuck: look again (the rule, without waiting long); clears it
        when the purge is over. -> still stuck."""
        if not self.stuck:
            return False
        if self.revision < 2:
            self.stuck = ""
            return False
        v, ok = self._settled(None, self.SYNC_S)
        if ok:
            self._pr(f"[o] TTL outputs: recovered -- the purge is over (EPOCH 0x{v:07x}); pushes taken "
                     f"again (was stuck: {self.stuck})")
            self.stuck = ""
            self._prev = None
            self.eth.ttl_out_forget_hi()
        return bool(self.stuck)

    def _stuck_error(self) -> TtlOutError:
        return TtlOutError(f"TTL outputs busy, stuck ({self.stuck}): nothing queued; the purge needs the "
                           f"converter clock running -- recovery: a reload of the bitstream (a rate / channel "
                           f"change to another build, or a daemon restart); get_ttl_out stuck=1 until then")

    def _flush(self) -> bool:
        """FLUSH, and (revision 2) its purge waited out by the rule: on
        return nothing is queued and pushes are taken again (else BUSY
        stuck, False). The FPGA's previous-T check restarts; the per-pin
        record keeps the changes that may have executed (T <= the device
        time once the purge is over: nothing is queued then, so a later T
        was discarded) -- the pin did change then, and the next change must
        keep its distance."""
        p0 = (self.eth.ttl_out_epoch() >> 16) & 0xFF if self.revision >= 2 else None
        self.eth.ttl_out_ctrl(self._ctrl_flush())
        self._prev = None
        self.eth.ttl_out_forget_hi()
        ok = True
        if self.revision >= 2:
            v, ok = self._settled(p0, self.PURGE_S)
            if not ok:
                self._set_stuck(f"the purge after a FLUSH not over after {self.PURGE_S:g} s (EPOCH 0x{v:07x})")
            elif self.stuck:
                self._check_stuck()
        if any(t is not None for t in self._pin_t):
            now = self.eth.get_time()
            self._pin_t = [t if t is not None and t <= now else None for t in self._pin_t]
        return ok

    def _idle(self) -> None:
        """Revision 2: no purge in progress, or TtlOutError (a PUSH now would
        be refused, BUSY); stuck: refused naming it unless it is over now."""
        if self._check_stuck():
            raise self._stuck_error()
        if not self.eth.ttl_out_wait_idle(self.PURGE_S):
            self._set_stuck(f"busy (a purge: a flush or a time base change) for more than {self.PURGE_S:g} s "
                            f"before a push")
            raise self._stuck_error()

    @staticmethod
    def _ctrl_flush() -> int:
        from eth100g import TTL_OUT_FLUSH
        return TTL_OUT_FLUSH

    # -- immediate ------------------------------------------------------------------
    def enable(self, mask: int, force: bool = False) -> int:
        """ttl_out_enable <mask> [force] -> OE as read back. The pins this
        newly drives are watched first (driven_outside); one driven from
        outside refuses the whole command (TtlOutError, OE unchanged)
        unless force."""
        mask = self._mask(mask)
        with self.lock:
            new = mask & ~self.eth.ttl_out_oe()
        if new and not force:
            bad = self.driven_outside(new)
            if bad:
                raise TtlOutError(
                    "not enabled (OE unchanged): " + "; ".join(f"PMOD1_{j} {why}" for j, why in bad)
                    + f" -- with OE 0 over {self.ENABLE_WATCH_S * 1e3:g} ms; an undriven ZCU216 PMOD1 pin "
                    "reads steady high, so something outside drives it and enabling it would make two "
                    "drivers fight. Remove that, or `ttl_out_enable <mask> force` to drive it anyway")
        with self.lock:
            return self.eth.ttl_out_oe(mask)

    def driven_outside(self, mask: int) -> List[Tuple[int, str]]:
        """The pins of mask (OE 0 on them) read back ENABLE_SAMPLES times
        over ENABLE_WATCH_S: [(pin, 'reads low' | 'changed k times')] for
        each one not steady high."""
        k = max(2, self.ENABLE_SAMPLES)
        seen = []
        for i in range(k):
            with self.lock:
                seen.append(self.eth.ttl_out_levels()[2])
            if i < k - 1:
                self._sleep(self.ENABLE_WATCH_S / (k - 1))
        bad = []
        for j in range(self.n):
            if not (mask >> j) & 1:
                continue
            bits = [(v >> j) & 1 for v in seen]
            ch = sum(1 for a, b in zip(bits, bits[1:]) if a != b)
            if ch:
                bad.append((j, f"changed {ch} time(s)"))
            elif not bits[0]:
                bad.append((j, "reads low"))
        return bad

    def set_now(self, mask: int, value: int) -> int:
        """set_ttl_out <mask> <value> -> the levels (read back once SET has
        crossed: the masked bits equal value's, or after SET_S)."""
        mask, value = self._mask(mask), self._mask(value, "value")
        from eth100g import poll
        with self.lock:
            self.eth.ttl_out_set(mask, value)
            return poll(lambda: self.eth.ttl_out_levels()[0], lambda lv: (lv ^ value) & mask == 0,
                        self.SET_S, 0.0001)[0]

    def set_mode(self, mode: str) -> str:
        if mode not in MODES:
            raise TtlOutError(f"TTL output mode {mode!r}: apply_late|drop")
        with self.lock:
            got = self.eth.ttl_out_set_mode(mode == "apply_late")
        self.mode = "apply_late" if got else "drop"
        if self.mode != mode:
            raise TtlOutError(f"TTL_OUT_CTRL [0] reads back {int(got)} after setting {mode}")
        return self.mode

    def flush(self) -> None:
        with self.lock:
            if not self._flush():
                raise self._stuck_error()

    # -- the queue ------------------------------------------------------------------------
    def pulse(self, t: int, mask: int, width: int) -> Tuple[int, int, int]:
        """ttl_out_pulse: mask high at t, low at t + width (two events)."""
        t, width = int(t), int(width)
        mask = self._mask(mask)
        b = self.beat_ticks
        if width < 1:
            raise TtlOutError(f"pulse width {width} ticks: at least one beat ({b} ticks)")
        if (t + width) // b == t // b:
            raise TtlOutError(f"pulse width {width} ticks puts both edges in one beat ({b} ticks): they "
                              f"would merge into one event (nothing to see); the minimum is one beat")
        if t + width >= 1 << 64:
            raise TtlOutError("pulse end beyond 2^64 ticks")
        return self.queue([(t, mask, mask), (t + width, mask, 0)])

    def queue(self, events: Sequence[Tuple[int, int, int]]) -> Tuple[int, int, int]:
        """One atomic batch (ttl_out_at, ttl_out_seq). -> (events queued after
        merging, QUEUED, free)."""
        if not events:
            raise TtlOutError("no events")
        from eth100g import TTL_OUT_T_MAX
        full, top, prev = self.full, TTL_OUT_T_MAX, 0
        ev = [(int(t), int(m), int(v)) for t, m, v in events]
        for i, (t, m, v) in enumerate(ev):          # one pass; the reasons only on a failure
            if not (prev <= t < top and 0 < m <= full and 0 <= v <= full):
                if not 0 <= t < top:
                    raise TtlOutError(f"event {i}: T {t} out of range (0 <= T < 2^63 ticks: the FPGA "
                                      f"refuses T >= 2^63)")
                self._mask(m)
                self._mask(v, "value")
                if m == 0:
                    raise TtlOutError(f"event {i}: mask 0 changes nothing")
                raise TtlOutError(f"event {i}: T {t} before the previous event's {prev}: events "
                                  f"must be given in non-decreasing T (the FPGA never reorders)")
            prev = t
        b = self.beat_ticks
        merged = merge_beats(ev, b)
        k = len(merged)
        e = self.eth
        with self.lock:
            self._idle()
            e0 = e.ttl_out_epoch()
            p0 = e.ttl_out_pushed()
            q0 = e.ttl_out_queued()
            free = max(0, self.depth - q0)
            prev = self._prev if self._prev is not None and self._prev[0] == e0 else None
            if prev is not None:
                if merged[0][0] < prev[1]:
                    raise TtlOutError(f"T {merged[0][0]} before the last event queued ({prev[1]}): the FPGA "
                                      f"refuses it (SEQ_ERR); queue later events, or ttl_out_flush first")
                if merged[0][0] // b == prev[1] // b:
                    raise TtlOutError(f"T {merged[0][0]} is in the beat of the last event queued ({prev[1]}, "
                                      f"beat {b} ticks): one beat holds one event and that one is queued "
                                      f"(the FPGA would refuse it: SEQ_ERR; revision 1: late); give both in "
                                      f"one ttl_out_seq (merged: both take effect) or use a later beat")
            # then the spacing (against the record kept across a flush; a
            # time base change, EPOCH moved, starts it again)
            if prev is None and self._prev is not None:
                self._pin_t = [None] * self.n          # EPOCH moved without this daemon's flush
            pins = self._check_pins(merged, self._pin_t)
            if k > free:
                raise TtlOutError(f"TTL output queue: {k} event(s), {free} free of {self.depth} "
                                  f"({q0} queued): nothing queued")
            s0 = e.ttl_out_refused()
            try:
                e.ttl_out_push(merged)
            except Exception:
                self._flush()
                raise
            p1 = e.ttl_out_pushed()
            if self.revision >= 2:
                # F2: a time base change just before the pushes is in EPOCH
                # only once its snapshot has arrived
                self._sleep(self.SNAP_S)
            e1 = e.ttl_out_epoch()
            got = (p1 - p0) & M32
            if got != k or e1 != e0:
                s1 = e.ttl_out_refused()
                why = []
                if got != k:
                    why.append(f"the FPGA took {got} of {k} (SEQ_ERR +{(s1[0] - s0[0]) & M32}, "
                               f"FULL +{(s1[1] - s0[1]) & M32}"
                               + (f", BUSY +{(s1[2] - s0[2]) & M32})" if self.revision >= 2 else ")"))
                if (e1 >> 8) & 0xF != (e0 >> 8) & 0xF:
                    why.append("the time base changed just before or during the batch")
                elif e1 != e0:
                    why.append(f"TTL_OUT_EPOCH moved 0x{e0:07x} -> 0x{e1:07x} (a flush or a purge "
                               f"during the batch)")
                self._flush()
                log.warning("TTL outputs: batch of %d refused: %s; flushed", k, "; ".join(why))
                raise TtlOutError("TTL output batch not queued whole: " + "; ".join(why) + ": the queue was "
                                  "flushed (this batch AND every event queued before it discarded)")
            self._prev = (e1, merged[-1][0])
            self._pin_t = pins
            q1 = e.ttl_out_queued()
        return k, q1, max(0, self.depth - q1)

    # -- time base changes ------------------------------------------------------------------
    def before_change(self) -> dict:
        """Before a load of the timekeeper / a hold: what is queued."""
        with self.lock:
            e = self.eth
            return dict(obj=self, epoch=e.ttl_out_epoch(), flushed=e.ttl_out_flushed(),
                        queued=e.ttl_out_queued())

    def before_clock(self, snap: dict, cause: str) -> None:
        """The hold confirmed, BEFORE the converter clock is
        touched: the purge the hold began waited out by the rule (EPOCH
        [23:16] moved on from snap, then busy clear and steady). The clock
        must not stop while it drains (the adc side reads the queue out).
        Not over in SYNC_S + PURGE_S: TtlOutError (BUSY stuck; the caller
        refuses the clock change). snap's EPOCH becomes the one now, so
        after_change waits for a purge AFTER this one (the load's)."""
        if self.revision < 2:
            return
        with self.lock:
            p0 = (snap["epoch"] >> 16) & 0xFF
            v, ok = self._settled(p0, self.SYNC_S + self.PURGE_S)
            if not ok:
                self._set_stuck(f"the purge the hold before the {cause} began not over after "
                                f"{self.SYNC_S + self.PURGE_S:g} s (EPOCH 0x{v:07x})")
                raise TtlOutError(f"TTL outputs: the purge the hold began did not end in "
                                  f"{self.SYNC_S + self.PURGE_S:g} s (EPOCH 0x{v:07x}: BUSY stuck); the "
                                  f"converter clock must not stop while the queue drains")
            snap["epoch"] = v

    def after_change(self, snap: dict, cause: str, wait: bool = True) -> int:
        """After it: the writer has seen the new time base -- revision 1:
        EPOCH r moved on (an event pushed before that would carry the old r
        and be discarded), then the events queued before it discarded at the
        head (QUEUED drained, DRAIN_S at most); revision 2: the rule
        (_settled: the purge count EPOCH [23:16] moved on from snap, then
        busy clear, and still so a snapshot later -- a push before that is
        refused, BUSY, or accepted and then discarded) -- else BUSY stuck
        after SYNC_S + PURGE_S (loud; pushes refused until it clears); and
        how many were discarded logged (FLUSHED delta). -> that delta."""
        from eth100g import poll
        with self.lock:
            e = self.eth
            if self.revision >= 2:
                p0 = (snap["epoch"] >> 16) & 0xFF
                if wait:
                    v, ok = self._settled(p0, self.SYNC_S + self.PURGE_S)
                    if not ok:
                        self._set_stuck(f"no purge completed {self.SYNC_S + self.PURGE_S:g} s after the "
                                        f"{cause} (EPOCH 0x{v:07x})")
                    elif self.stuck:
                        self._check_stuck()
            else:
                r0 = (snap["epoch"] >> 8) & 0xF
                if wait and not poll(e.ttl_out_epoch, lambda v: (v >> 8) & 0xF != r0, self.SYNC_S)[1]:
                    log.warning("TTL outputs: TTL_OUT_EPOCH r still %d %g s after the %s: events "
                                "queued now may be discarded", r0, self.SYNC_S, cause)
                if snap["queued"]:
                    poll(e.ttl_out_queued, lambda q: not q, self.DRAIN_S)
            d = (e.ttl_out_flushed() - snap["flushed"]) & M32
            self._forget()
        if snap["queued"] or d:
            self._pr(f"[o] TTL outputs: {cause}: {d} queued event(s) discarded (FLUSHED +{d}; "
                     f"{snap['queued']} were queued) -- nothing queued before a time base change executes")
        return d

    # -- safe state ------------------------------------------------------------------------
    def before_drop(self) -> dict:
        """A reload: this FPGA is about to be reprogrammed, and until then its
        queue would still execute. OE 0 first (every pin high-Z: nothing it
        does from here reaches a pin), then FLUSH and its purge waited out by
        the rule, bounded (PURGE_S): a purge that does not end is logged and
        not waited for longer -- this FPGA is going away. --keep-ttl-out does
        not apply (the reprogrammed FPGA starts with OE 0 anyway).
        -> dict(oe: OE before, queued: QUEUED before, flushed: FLUSHED
        delta, purged: the purge ended)."""
        with self.lock:
            e = self.eth
            oe, q, f0 = e.ttl_out_oe(), e.ttl_out_queued(), e.ttl_out_flushed()
            e.ttl_out_oe(0)
            ok = self._flush()
            d = (e.ttl_out_flushed() - f0) & M32
        return dict(oe=oe, queued=q, flushed=d, purged=ok)

    def release(self, why: str) -> None:
        """Claim end, a new claim, bring-up, daemon exit: flush and the mode
        back to drop; unless keep: levels 0 and OE 0 too (every pin high-Z)."""
        with self.lock:
            e = self.eth
            st = e.ttl_out_levels()
            q = e.ttl_out_queued()
            if self.mode != "drop" or getattr(e, "_out_late", 0):
                e.ttl_out_set_mode(False)
                self.mode = "drop"
            self._flush()
            if not self.keep:
                e.ttl_out_set(0xFF, 0)
                e.ttl_out_oe(0)
        if self.keep:
            if q or st[1]:
                self._pr(f"[o] TTL outputs ({why}): {q} queued event(s) flushed; levels 0x{st[0]:02x} "
                         f"OE 0x{st[1]:02x} kept (--keep-ttl-out)")
        elif q or st[0] or st[1]:
            self._pr(f"[o] TTL outputs ({why}): {q} queued event(s) flushed, levels 0, OE 0 (high-Z; was "
                     f"levels 0x{st[0]:02x} OE 0x{st[1]:02x})")

    # -- read back ------------------------------------------------------------------------
    def status(self) -> dict:
        with self.lock:
            self._check_stuck()
            st = self.eth.ttl_out_state()
        b = self.beat_ticks
        st.update(n=self.n, depth=self.depth, free=max(0, self.depth - st["queued"]),
                  d_out_beats=self.d_out, beat_ticks=b, latency_ticks=self.d_out * b,
                  mode="apply_late" if st.pop("apply_late") else "drop", revision=self.revision,
                  keep=int(self.keep), min_pin_ticks=self.min_pin_ticks,
                  stuck=int(bool(self.stuck)), stuck_why=self.stuck or "-")
        # seen on hardware: an applied-late event (apply_late) counts
        # in EXECUTED AND LATE; the registers do not separate applied from
        # dropped late events. Derived from one read (EXECUTED, LATE,
        # FLUSHED and QUEUED's resolved count come from one status snapshot;
        # nothing pushes meanwhile: the lock): late_applied = EXECUTED +
        # LATE + FLUSHED + QUEUED - PUSHED, late_dropped = LATE - it, so that
        # PUSHED = EXECUTED + late_dropped + FLUSHED + QUEUED. -1 for both
        # when that does not fit (counters cleared while events were queued)
        a = (st["executed"] + st["late"] + st["flushed"] + st["queued"] - st["pushed"]) & M32
        if a > st["late"]:
            st.update(late_applied=-1, late_dropped=-1)
        else:
            st.update(late_applied=a, late_dropped=st["late"] - a)
        return st
