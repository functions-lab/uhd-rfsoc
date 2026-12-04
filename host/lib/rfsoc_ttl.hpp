// rfsoc_ttl.hpp -- the FPGA's TTL status packets (TTL revision
// 2: udp_player's §7 status sender, on the 100G link, to the device's async
// port), the host's loss accounting, the queue between the status thread and
// the application. Standard C++ only, so the no-board check
// (tools/rfsoc_ttl_check.cpp) builds it without UHD.
//
// UDP payload (246 bytes, from byte 42 of the 288-byte Ethernet frame),
// little-endian:
//    0..23 the §7 words: 0 u32 magic 0x5A17A5C0, 4 u32 stream ID 0x5A177710
//   (TTL), 8 u32 TSF hi, 12 u32 TSF lo (FPGA time when the packet was built),
//   16 u32 event code 0x77170000 (TTL), 20 u32 consumed words (valid, not an
//   FC update)
//   24 u32 TTL magic 0x5A17771E   28 u32 packet sequence (since the CMAC
//   side's reset)   32 u32 session (new at every load of the FPGA)   36 u8
//   events n (1..6)   37 u8 inputs N   38 u16 ticks per beat   40 u8 TTL
//   revision (2)   41..53 zero
//   54 + 32k, k < 6 (slots k >= n zero): u64 time (ticks), u32 index, u32
//   drops (events with a lower index the FPGA dropped), u8 edges, u8 levels,
//   u8 epoch (resets of the FPGA's event FIFO), u8 holds (TTL holds begun:
//   inputs not watched in between), u8 count[8] (each input's edge counter,
//   low byte, after this event), u32 time base generation.
//
// Pin roles: the inputs are PMOD0_0..7 on a ZCU216 image with timed TTL
// outputs (info ttl_pins=pmod0: eight TTL inputs, all alike), PMOD1_0..7 on
// an earlier unpublished one
// (pmod1; a daemon without ttl_pins= on a ZCU216 with inputs: pmod1). The
// timed TTL outputs (ttl::out below, info ttl_out=N) are PMOD1_0..7.
//
// Time base: an event's time is in ticks of the time base of its
// generation; the daemon's get_ttl time_bases lists, per session, the
// generation, the tick rate it began with, why and the time loaded
// (time_base_table below): seconds = ticks / tick rate of (session, gen).
#pragma once

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <map>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace rfsoc { namespace ttl {

constexpr uint32_t kMagic        = 0x5A17771Eu;
constexpr uint32_t kStatusMagic  = 0x5A17A5C0u; // §7 word 0
constexpr uint32_t kTtlSid       = 0x5A177710u; // §7 word 1
constexpr uint32_t kTtlCode      = 0x77170000u; // §7 word 4
constexpr size_t kPayloadBytes   = 246; // 288 - 42
constexpr size_t kHeader         = 24;  // the TTL header follows the §7 words
constexpr size_t kRecords        = 54;  // first event record
constexpr uint8_t kRevision      = 2;
constexpr size_t kEventsPerFrame = 6;
constexpr size_t kEventBytes     = 32;
constexpr size_t kMaxInputs      = 8;

struct event
{
    uint64_t ticks  = 0; // FPGA time of the beat of the edge(s)
    uint32_t index  = 0; // FPGA event number (dropped events included)
    uint32_t drops  = 0; // FPGA drops among the events with a lower index
    uint8_t edges   = 0; // inputs with a selected edge in that beat
    uint8_t levels  = 0; // every input's level after the edge(s)
    uint8_t epoch   = 0; // resets of the FPGA's event FIFO (mod 256)
    uint8_t holds   = 0; // TTL holds begun (mod 256): a change = inputs not watched in between
    uint8_t count[kMaxInputs] = {};
    uint32_t gen     = 0; // time base generation of `ticks`
    uint32_t session = 0; // the frame's session (the FPGA load), for the time base table
    int64_t host_ns  = 0; // host poll time: CLOCK_REALTIME when the poll that got its packet returned
};

struct frame
{
    uint32_t seq = 0, session = 0;
    uint8_t n = 0, inputs = 0, revision = 0;
    uint16_t beat_ticks = 0;
    uint64_t tsf = 0; // §7 words 2, 3: FPGA time when the packet was built
    event ev[kEventsPerFrame];
};

inline uint64_t rd_le(const uint8_t* p, int n)
{
    uint64_t v = 0;
    for (int i = n - 1; i >= 0; --i)
        v = (v << 8) | p[i];
    return v;
}

//! a UDP payload -> frame; false if it is not a well-formed TTL status
//! packet (§7 magic, TTL stream ID and event code, TTL magic, revision 2,
//! the length), or (inputs >= 0) not one of a build with that many inputs
inline bool parse(const uint8_t* p, size_t len, frame& f, int inputs = -1)
{
    if (len < kPayloadBytes or rd_le(p, 4) != kStatusMagic or rd_le(p + 4, 4) != kTtlSid
        or rd_le(p + 16, 4) != kTtlCode or rd_le(p + kHeader, 4) != kMagic)
        return false;
    const uint8_t* h = p + kHeader;
    f.tsf        = (rd_le(p + 8, 4) << 32) | rd_le(p + 12, 4);
    f.seq        = uint32_t(rd_le(h + 4, 4));
    f.session    = uint32_t(rd_le(h + 8, 4));
    f.n          = h[12];
    f.inputs     = h[13];
    f.beat_ticks = uint16_t(rd_le(h + 14, 2));
    f.revision   = h[16];
    if (f.revision != kRevision or f.n < 1 or f.n > kEventsPerFrame or f.inputs < 1
        or f.inputs > kMaxInputs)
        return false;
    if (inputs >= 0 and f.inputs != inputs)
        return false;
    for (size_t k = 0; k < f.n; ++k) {
        const uint8_t* e = p + kRecords + kEventBytes * k;
        f.ev[k].ticks    = rd_le(e, 8);
        f.ev[k].index    = uint32_t(rd_le(e + 8, 4));
        f.ev[k].drops    = uint32_t(rd_le(e + 12, 4));
        f.ev[k].edges    = e[16];
        f.ev[k].levels   = e[17];
        f.ev[k].epoch    = e[18];
        f.ev[k].holds    = e[19];
        for (size_t i = 0; i < kMaxInputs; ++i)
            f.ev[k].count[i] = e[20 + i];
        f.ev[k].gen     = uint32_t(rd_le(e + 28, 4));
        f.ev[k].session = f.session;
    }
    return true;
}

//! The TTL inputs this host uses, from the daemon's `info` (ttl=, and
//! ttl_carrier=): only a daemon that sends the events in TTL status packets
//! (ttl_carrier=status, TTL revision 2) is used. 0 otherwise, `why` saying
//! why when the daemon does report inputs (empty: there are none).
inline int usable_inputs(const std::string& ttl, const std::string& carrier, std::string& why)
{
    why.clear();
    int n = 0;
    try {
        n = ttl.empty() ? 0 : std::stoi(ttl);
    } catch (...) {
        why = "the daemon's info ttl=" + ttl + " is not a number";
        return 0;
    }
    if (n <= 0)
        return 0;
    if (carrier == "status")
        return n;
    if (carrier.empty())
        why = "the daemon reports " + std::to_string(n) + " TTL inputs but sends their events as "
              "revision-1 event frames (no info ttl_carrier=); this host receives TTL status "
              "packets (ttl_carrier=status, TTL revision 2) only -- update the daemon and the "
              "bitstream";
    else
        why = "the daemon's TTL carrier '" + carrier + "' is unknown to this host (it receives "
              "ttl_carrier=status)";
    return 0;
}

//! Where the TTL inputs are: the daemon's info ttl_pins= (pmod0 |
//! pmod1 | none); a daemon without the key (empty): pmod1 for a ZCU216 with
//! inputs (its earlier unpublished images), none otherwise.
inline std::string input_pins(const std::string& info_ttl_pins, const std::string& product, int ttl_n)
{
    if (not info_ttl_pins.empty())
        return info_ttl_pins;
    return (ttl_n > 0 and (product == "zcu216" or product.empty())) ? "pmod1" : "none";
}

//! Input i's connector pin: "PMOD0_3" (pins pmod0), "PMOD1_3" (pmod1),
//! else "input 3".
inline std::string pin_name(const std::string& pins, int i)
{
    if (pins == "pmod0")
        return "PMOD0_" + std::to_string(i);
    if (pins == "pmod1")
        return "PMOD1_" + std::to_string(i);
    return "input " + std::to_string(i);
}

//! The active inputs, one line (get_ttl active= / edge_age_ms=): the
//! inputs whose count the daemon saw move within the last 2 s, named by the
//! connector (`pins`, input_pins(): PMOD0_i on a ZCU216 image with timed TTL
//! outputs, PMOD1_i on an earlier unpublished one -- the default, what a daemon without ttl_pins= has),
//! with how long ago the daemon last saw each move. active < 0: the daemon
//! does not report it (older daemon).
inline std::string active_inputs_line(long long active, int n, const std::string& edge_age_ms,
                                      const std::string& pins = "pmod1")
{
    if (active < 0)
        return "active inputs: unknown (a daemon without get_ttl active=; ttl_check.py --inputs auto "
               "counts the edges itself)";
    std::vector<std::string> age;
    {
        std::stringstream ss(edge_age_ms);
        std::string x;
        while (std::getline(ss, x, ','))
            age.push_back(x);
    }
    std::string s;
    for (int i = 0; i < n; i++) {
        if (not((active >> i) & 1))
            continue;
        s += (s.empty() ? "" : ", ") + pin_name(pins, i);
    }
    std::string seen; // inputs that moved before, not in this window
    for (int i = 0; i < n and i < int(age.size()); i++)
        if (not((active >> i) & 1) and age[i] != "-" and not age[i].empty())
            seen += (seen.empty() ? "" : ", ") + pin_name(pins, i) + " " + age[i] + " ms ago";
    return "active inputs: " + (s.empty() ? std::string("none") : s)
           + (seen.empty() ? std::string() : " (earlier: " + seen + ")");
}

//! One entry of the daemon's time base table (get_ttl time_bases): the time
//! base generation `gen` of FPGA load `session` began with `tick_rate`, for
//! `cause` (start, set_time, retune, reload), loading `ticks` (-1:
//! not loaded: the bring-up's time from the reset).
struct time_base
{
    uint32_t session = 0, gen = 0;
    double tick_rate = 0.0;
    std::string cause;
    long long ticks = -1;
};

//! The daemon's time base table, by (session, generation). An event's time
//! in seconds of the device timeline is ticks / tick rate of ITS generation;
//! across a retune the daemon loads the same instant in the new rate (to
//! ~1 ms: the wall-clock time of the retune), so the seconds go on. A
//! generation not in the table yet (events can arrive before the reply to
//! the rate change that made them): read the table again, and call miss();
//! after kMaxRereads reads it is still missing it is unresolvable(): the
//! daemon's table keeps the last 64 generations of a session and has
//! dropped it (or never had it): report those events as unresolvable, never
//! guess a tick rate.
class time_base_table
{
public:
    //! "session:gen:tick_rate:cause:ticks,..." (get_ttl time_bases); malformed
    //! entries are skipped. Merges: entries of earlier reads are kept.
    void merge(const std::string& s)
    {
        std::stringstream ss(s);
        std::string item;
        while (std::getline(ss, item, ',')) {
            std::stringstream is(item);
            std::string f[5];
            int k = 0;
            while (k < 5 and std::getline(is, f[k], ':'))
                k++;
            if (k != 5)
                continue;
            try {
                time_base t;
                t.session   = uint32_t(std::stoull(f[0]));
                t.gen       = uint32_t(std::stoull(f[1]));
                t.tick_rate = std::stod(f[2]);
                t.cause     = f[3];
                t.ticks     = (f[4] == "-") ? -1 : std::stoll(f[4]);
                if (t.tick_rate > 0.0)
                    _m[{t.session, t.gen}] = t;
            } catch (...) {
            }
        }
    }
    const time_base* find(uint32_t session, uint32_t gen) const
    {
        auto it = _m.find({session, gen});
        return it == _m.end() ? nullptr : &it->second;
    }
    //! the event's time in seconds; false if its generation is not known
    bool seconds(const event& e, double& s) const
    {
        const time_base* t = find(e.session, e.gen);
        if (t == nullptr)
            return false;
        s = double(e.ticks) / t->tick_rate;
        return true;
    }
    size_t size() const { return _m.size(); }
    //! re-reads of the daemon's table a missing generation is given
    static constexpr int kMaxRereads = 3;
    //! the table was read again and (session, gen) is still not in it
    int miss(uint32_t session, uint32_t gen) { return ++_miss[{session, gen}]; }
    bool unresolvable(uint32_t session, uint32_t gen) const
    {
        if (find(session, gen) != nullptr)
            return false;
        auto it = _miss.find({session, gen});
        return it != _miss.end() and it->second >= kMaxRereads;
    }

private:
    std::map<std::pair<uint32_t, uint32_t>, time_base> _m;
    std::map<std::pair<uint32_t, uint32_t>, int> _miss;
};

//! What the host can tell about the events it did not get. Every count is
//! exact for the events up to the last one received (nothing can be known
//! about later ones): between two received events a and b,
//!  * b.index - a.index - 1 events were missed;
//!  * b.drops - a.drops of them the FPGA dropped (its event FIFO was full);
//!  * the rest: across an epoch change, discarded by a reset of the FPGA's
//!    event FIFO (a CMAC link reset; a retune does not reset it, the daemon
//!    holds the inputs instead) -- else lost on the way (UDP);
//!  * per input, the count bytes say how many of ITS edges were missed (exact
//!    while fewer than 256 of them are missed between two received events).
//! Nothing is counted before the first event received: events the FPGA
//! produced before the subscribe (or between subscribe and the first poll,
//! which the device avoids by polling first) were discarded there, not lost
//! in transit (the FPGA counts them: udp_player TTL_DISCARDED, get_ttl
//! discarded=).
//! A new session is a new load of the FPGA: everything starts over from its
//! first event (`restarts`). A packet sequence that goes back is a CMAC-side
//! reset (`link_resets`); one that repeats with the same events is a
//! duplicate, ignored. Between two received events, a new time base
//! generation is a time load (`time_base_changes`: their times are in
//! different bases, see time_base_table), a new hold count a TTL hold
//! (`holds`: the inputs were not watched for part of the interval -- the
//! daemon holds them while it retunes; their edges then are neither stamped
//! nor counted, so no count can say how many).
struct tracker
{
    bool started = false, have_event = false;
    uint32_t session = 0, last_seq = 0, last_first = 0;
    uint32_t last_index = 0, last_drops = 0;
    uint8_t last_epoch = 0, last_holds = 0;
    uint32_t last_gen  = 0;
    uint8_t last_count[kMaxInputs] = {};
    uint64_t frames = 0, events = 0, frames_lost = 0, duplicates = 0;
    uint64_t events_missed = 0, fpga_drops = 0, lost_at_reset = 0, lost_in_transit = 0;
    uint64_t link_resets = 0, restarts = 0, time_base_changes = 0, holds = 0;
    uint64_t edges_missed[kMaxInputs] = {};
    uint64_t edges_seen[kMaxInputs]   = {};

    //! false: a duplicate of the last frame, ignored (its events are not new)
    bool add(const frame& f)
    {
        if (not started or f.session != session) {
            if (started)
                restarts++;
            started    = true;
            have_event = false;
            session    = f.session;
            last_seq   = f.seq - 1;
        } else {
            const int32_t ds = int32_t(f.seq - last_seq);
            if (ds == 0 and f.ev[0].index == last_first) {
                duplicates++;
                return false;
            }
            if (ds <= 0) { // the CMAC side reset: its packet sequence starts over
                link_resets++;
                last_seq = f.seq - 1;
            }
        }
        frames_lost += uint32_t(f.seq - last_seq - 1);
        last_seq   = f.seq;
        last_first = f.ev[0].index;
        frames++;
        for (size_t k = 0; k < f.n; ++k) {
            const event& e = f.ev[k];
            if (have_event) {
                const uint32_t d = e.index - last_index;
                if (d == 0 or d >= 0x80000000u)
                    continue; // not a later event (cannot happen in one session)
                const uint32_t gap = d - 1;
                uint32_t fifo      = e.drops - last_drops;
                if (fifo > gap)
                    fifo = gap;
                events_missed += gap;
                fpga_drops += fifo;
                if (e.epoch != last_epoch)
                    lost_at_reset += gap - fifo;
                else
                    lost_in_transit += gap - fifo;
                for (size_t i = 0; i < kMaxInputs; ++i) {
                    const uint8_t want = uint8_t(last_count[i] + ((e.edges >> i) & 1));
                    edges_missed[i] += uint8_t(e.count[i] - want);
                }
                if (e.gen != last_gen)
                    time_base_changes++;
                holds += uint8_t(e.holds - last_holds);
            }
            for (size_t i = 0; i < kMaxInputs; ++i) {
                last_count[i] = e.count[i];
                edges_seen[i] += (e.edges >> i) & 1;
            }
            last_index = e.index;
            last_drops = e.drops;
            last_epoch = e.epoch;
            last_gen   = e.gen;
            last_holds = e.holds;
            have_event = true;
            events++;
        }
        return true;
    }
};

//! The received events between the status thread and the application's
//! reads (mb/ttl/events), bounded (the oldest go first, counted). A read
//! takes at most max_take events out under the lock and formats them after
//! it, so the status thread is never held off by a big read.
class event_queue
{
public:
    explicit event_queue(size_t max = size_t(1) << 20, size_t max_take = 65536)
        : _max(max), _max_take(max_take)
    {
    }
    void push(const event& e)
    {
        std::lock_guard<std::mutex> l(_m);
        if (_q.size() >= _max) {
            _q.pop_front();
            overflow++;
        }
        _q.push_back(e);
        _cv.notify_all();
    }
    void stop()
    {
        std::lock_guard<std::mutex> l(_m);
        _stop = true;
        _cv.notify_all();
    }
    size_t size()
    {
        std::lock_guard<std::mutex> l(_m);
        return _q.size();
    }
    //! "ticks,index,edges,levels,host_ns,session,gen,holds;..." of the oldest
    //! queued events (at most max_take); waits up to timeout seconds for one
    //! when none is queued
    std::string take(double timeout)
    {
        std::vector<event> v;
        {
            std::unique_lock<std::mutex> l(_m);
            if (_q.empty() and timeout > 0.0)
                _cv.wait_for(
                    l, std::chrono::duration<double>(timeout), [this] { return not _q.empty() or _stop; });
            const size_t n = std::min(_q.size(), _max_take);
            v.assign(_q.begin(), _q.begin() + n);
            _q.erase(_q.begin(), _q.begin() + n);
        }
        std::string out;
        out.reserve(v.size() * 72);
        for (const event& e : v) {
            if (not out.empty())
                out += ';';
            out += std::to_string(e.ticks) + "," + std::to_string(e.index) + "," + std::to_string(e.edges) + ","
                   + std::to_string(e.levels) + "," + std::to_string(e.host_ns) + "," + std::to_string(e.session)
                   + "," + std::to_string(e.gen) + "," + std::to_string(e.holds);
        }
        return out;
    }
    uint64_t overflow = 0;

private:
    std::mutex _m;
    std::condition_variable _cv;
    std::deque<event> _q;
    size_t _max, _max_take;
    bool _stop = false;
};

// ---------------------------------------------------------------------------
// Timed TTL outputs: the daemon's commands, built and parsed.
// "At device time T (ticks of the timekeeper the input stamps use), the
// outputs of mask take value's bits"; output i = PMOD1_i; one queue of
// `depth` events for all of them, executed in the beat that contains T, the
// pin changing d_out_beats beats later (+ the output flop and level
// shifter). One beat holds one event: events of one beat in one batch
// (seq) are merged by the daemon (later ones win per bit: both take effect);
// an event for the beat of one already queued by an earlier command is
// refused (ERR) -- give simultaneous changes in one seq. A batch is queued
// whole or not at all.
namespace out {

struct event
{
    uint64_t ticks = 0;
    unsigned mask = 0, value = 0;
};

inline std::string enable_cmd(unsigned mask)
{
    return "ttl_out_enable " + std::to_string(mask & 0xFFu);
}
inline std::string set_cmd(unsigned mask, unsigned value)
{
    return "set_ttl_out " + std::to_string(mask & 0xFFu) + " " + std::to_string(value & 0xFFu);
}
inline std::string at_cmd(const event& e)
{
    return "ttl_out_at " + std::to_string(e.ticks) + " " + std::to_string(e.mask & 0xFFu) + " "
           + std::to_string(e.value & 0xFFu);
}
//! one atomic batch: "ttl_out_seq t,m,v t,m,v ..." (T non-decreasing)
inline std::string seq_cmd(const std::vector<event>& ev)
{
    std::string s = "ttl_out_seq";
    for (const event& e : ev)
        s += " " + std::to_string(e.ticks) + "," + std::to_string(e.mask & 0xFFu) + ","
             + std::to_string(e.value & 0xFFu);
    return s;
}
//! mask high at ticks, low at ticks + width (width >= one beat)
inline std::string pulse_cmd(uint64_t ticks, unsigned mask, uint64_t width)
{
    return "ttl_out_pulse " + std::to_string(ticks) + " " + std::to_string(mask & 0xFFu) + " "
           + std::to_string(width);
}
inline std::string flush_cmd() { return "ttl_out_flush"; }
inline std::string mode_cmd(bool apply_late)
{
    return std::string("set_ttl_out_mode ") + (apply_late ? "apply_late" : "drop");
}
inline std::string status_cmd() { return "get_ttl_out"; }

//! Output i's connector pin (ZCU216).
inline std::string pin_name(int i) { return "PMOD1_" + std::to_string(i); }

inline unsigned long long parse_u(const std::string& s, const char* what)
{
    if (s.empty() or s.find_first_not_of("0123456789") != std::string::npos)
        throw std::invalid_argument(std::string("TTL output ") + what + " '" + s + "' is not a number");
    try {
        return std::stoull(s);
    } catch (const std::out_of_range&) {
        throw std::invalid_argument(std::string("TTL output ") + what + " '" + s + "' out of range");
    }
}

//! A user's event list (a tree node's value): "ticks,mask,value" items
//! separated by spaces or ';', or one "ticks mask value". Ticks < 2^63,
//! masks / values 0..255. Throws std::invalid_argument.
inline std::vector<event> parse_events(const std::string& text)
{
    std::vector<std::string> tok;
    {
        std::string cur;
        for (char c : text) {
            if (c == ' ' or c == ';' or c == '\t' or c == '\n') {
                if (not cur.empty())
                    tok.push_back(cur);
                cur.clear();
            } else
                cur += c;
        }
        if (not cur.empty())
            tok.push_back(cur);
    }
    std::vector<event> ev;
    if (tok.size() == 3 and tok[0].find(',') == std::string::npos) {
        tok = {tok[0] + "," + tok[1] + "," + tok[2]};
    }
    for (const std::string& t : tok) {
        const size_t a = t.find(','), b = (a == std::string::npos) ? a : t.find(',', a + 1);
        if (b == std::string::npos or t.find(',', b + 1) != std::string::npos)
            throw std::invalid_argument("TTL output event '" + t + "': want ticks,mask,value");
        event e;
        e.ticks       = parse_u(t.substr(0, a), "ticks");
        if (e.ticks >= (1ULL << 63))
            throw std::invalid_argument("TTL output event '" + t + "': T must be below 2^63 ticks (the FPGA "
                                        "refuses a later T)");
        const auto m  = parse_u(t.substr(a + 1, b - a - 1), "mask");
        const auto v  = parse_u(t.substr(b + 1), "value");
        if (m > 255 or v > 255)
            throw std::invalid_argument("TTL output event '" + t + "': mask and value are 0..255");
        e.mask  = unsigned(m);
        e.value = unsigned(v);
        ev.push_back(e);
    }
    if (ev.empty())
        throw std::invalid_argument("no TTL output event in '" + text + "'");
    return ev;
}

//! key=value items of a reply body, separated by ';' (get_ttl_out: values
//! such as note= hold spaces) or, in a body without ';', by spaces
//! (ttl_out_at / _seq / _pulse)
inline std::map<std::string, std::string> kv(const std::string& body)
{
    std::map<std::string, std::string> m;
    std::string cur;
    const char sep = body.find(';') != std::string::npos ? ';' : ' ';
    auto take      = [&] {
        const size_t eq = cur.find('=');
        if (eq != std::string::npos and eq > 0)
            m[cur.substr(0, eq)] = cur.substr(eq + 1);
        cur.clear();
    };
    for (char c : body) {
        if (c == sep)
            take();
        else
            cur += c;
    }
    take();
    return m;
}

//! the reply of ttl_out_at / ttl_out_seq / ttl_out_pulse (after "OK "):
//! "[n=<k> ]queued=<n> free=<n>"; n = -1 when absent (ttl_out_at: 1)
struct queued
{
    long long n = -1, queued = -1, free = -1;
};
inline bool parse_queued(const std::string& body, queued& q)
{
    const auto m = kv(body);
    try {
        if (not m.count("queued") or not m.count("free"))
            return false;
        q.queued = std::stoll(m.at("queued"));
        q.free   = std::stoll(m.at("free"));
        q.n      = m.count("n") ? std::stoll(m.at("n")) : -1;
    } catch (...) {
        return false;
    }
    return true;
}

//! get_ttl_out (after "OK "). n = 0: no outputs, `note` says why.
struct status
{
    int n = 0;
    unsigned levels = 0, oe = 0, pins = 0;
    long long queued = 0, free = 0, depth = 0;
    unsigned long long executed = 0, late = 0, seq_err = 0, full = 0, flushed = 0, pushed = 0;
    bool late_flag = false;
    unsigned long long last = 0;
    int d_out_beats = 0, beat_ticks = 0;
    long long latency_ticks = 0;
    std::string mode, note;
};
inline bool parse_status(const std::string& body, status& st)
{
    const auto m = kv(body);
    auto ull     = [&](const char* k) { return m.count(k) ? std::stoull(m.at(k)) : 0ULL; };
    try {
        if (not m.count("n"))
            return false;
        st.n    = std::stoi(m.at("n"));
        st.note = m.count("note") ? m.at("note") : std::string();
        if (st.n == 0)
            return true;
        st.levels        = unsigned(ull("levels"));
        st.oe            = unsigned(ull("oe"));
        st.pins          = unsigned(ull("pins"));
        st.queued        = (long long)ull("queued");
        st.free          = (long long)ull("free");
        st.depth         = (long long)ull("depth");
        st.executed      = ull("executed");
        st.late          = ull("late");
        st.late_flag     = ull("late_flag") != 0;
        st.seq_err       = ull("seq_err");
        st.full          = ull("full");
        st.flushed       = ull("flushed");
        st.pushed        = ull("pushed");
        st.last          = ull("last");
        st.d_out_beats   = int(ull("d_out_beats"));
        st.beat_ticks    = int(ull("beat_ticks"));
        st.latency_ticks = (long long)ull("latency_ticks");
        st.mode          = m.count("mode") ? m.at("mode") : std::string();
    } catch (...) {
        return false;
    }
    return true;
}

//! the beat-aligned T the FPGA executes an event at (T rounded down)
inline uint64_t beat_of(uint64_t ticks, int beat_ticks)
{
    return beat_ticks > 0 ? ticks - ticks % uint64_t(beat_ticks) : ticks;
}

} // namespace out

}} // namespace rfsoc::ttl
