// rfsoc_status.hpp -- the host side of the FPGA's status
// queue, without DPDK (rfsoc_dpdk.cpp drives it with a real NIC queue,
// tools/rfsoc_ttl_check.cpp with a fake one), so that what ships is what the
// no-board check tests:
//   * classify(): the dispatch predicate (words 0, 1 and 4 only) that sends a
//     TTL status packet to the TTL ring and every other §7 packet to the TX
//     streamer;
//   * ttl_ring: the SPSC ring of TTL payloads between the queue's poller and
//     the status thread (the TTL consumer), pre-allocated, overflow counted;
//   * queue_owner: who may poll the status queue -- the status thread, the TX
//     lcore or a port reconfiguration -- exactly one at any time;
//   * poll_once(): one poll round of the queue (the body both pollers run).
//
// One status destination per device (udp_player's HOST_MAC / HOST_IP /
// ASYNC_PORT): one rte_flow rule steers UDP to
// <host data ip>:<async port> into the status queue for the whole life of
// the device. With no TX streamer the status thread polls it (and naps when
// idle); a TX streamer's lcore takes it over for its credit (the thread parks
// first) and hands it back when it closes.
#pragma once

#include <time.h>
#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <exception>
#include <string>
#include <thread>
#include <vector>

namespace rfsoc { namespace status {

constexpr uint32_t kMagic        = 0x5A17A5C0u; // §7 word 0
constexpr uint32_t kTtlSid       = 0x5A177710u; // §7 word 1 of a TTL status packet
constexpr uint32_t kTtlCode      = 0x77170000u; // §7 word 4 of a TTL status packet
constexpr uint32_t kStatusBytes  = 24;          // §7 words 0..5
constexpr uint32_t kTtlPayload   = 246;         // UDP payload of a TTL status packet
constexpr uint32_t kTtlNOffset   = 36;          // payload byte: events in the packet (1..6)
constexpr uint16_t kStatusSrcPort = 49801;      // §7 udp_player SRC_PORT

inline uint32_t rd32(const uint8_t* p)
{
    return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24;
}

enum kind { KIND_FOREIGN, KIND_TTL, KIND_TX };

//! The dispatch predicate on the poller (the TX lcore must stay cheap): a
//! §7 packet (24 bytes or more, word 0 the magic) is TTL if word 1 is the TTL
//! stream ID and word 4 the TTL event code, else it is the TX streamer's
//! (which checks its own SID). Nothing else is read here; the TTL consumer
//! validates the rest.
inline kind classify(const uint8_t* p, uint32_t len)
{
    if (len < kStatusBytes or rd32(p) != kMagic)
        return KIND_FOREIGN;
    if (rd32(p + 4) == kTtlSid and rd32(p + 16) == kTtlCode)
        return KIND_TTL;
    return KIND_TX;
}

//! The stock §7 rule of a TX streamer from before TTL status packets (a
//! host's tx_streamer_impl::_on_status before them, verbatim): a payload is its
//! status if it has 24 bytes or more, the magic and ITS stream ID; anything
//! else is counted foreign and ignored (no credit, no event).
inline bool stock_tx_accepts(const uint8_t* p, uint32_t len, uint32_t sid)
{
    return len >= 24 and rd32(p) == kMagic and rd32(p + 4) == sid;
}

//! One TTL status packet as the poller received it.
struct ttl_slot
{
    int64_t host_ns    = 0; // CLOCK_REALTIME when the poll that got it returned
    uint32_t src_ip_be = 0; // IPv4 source (network order)
    uint16_t src_port  = 0;
    uint16_t len       = 0; // UDP payload bytes kept (at most sizeof(pay))
    uint32_t wire_len  = 0; // UDP payload bytes on the wire
    uint8_t pay[256];
};

//! SPSC ring of TTL payloads: the producer is whoever polls the status queue
//! (one at a time, queue_owner), the consumer the status thread. Allocated
//! once; a full ring drops the newest packet and counts it (packets and the
//! events they carried).
class ttl_ring
{
public:
    explicit ttl_ring(size_t n = 4096) : _slots(round_up(n)), _mask(round_up(n) - 1) {}
    size_t capacity() const
    {
        return _slots.size();
    }
    //! producer
    bool push(const uint8_t* pay, uint32_t len, uint32_t src_ip_be, uint16_t src_port, int64_t host_ns)
    {
        const uint64_t w = _w.load(std::memory_order_relaxed);
        if (w - _r.load(std::memory_order_acquire) >= _slots.size()) {
            overflow_pkts.fetch_add(1, std::memory_order_relaxed);
            overflow_events.fetch_add(len > kTtlNOffset ? pay[kTtlNOffset] : 0, std::memory_order_relaxed);
            return false;
        }
        ttl_slot& s = _slots[w & _mask];
        s.host_ns   = host_ns;
        s.src_ip_be = src_ip_be;
        s.src_port  = src_port;
        s.wire_len  = len;
        s.len       = uint16_t(len < sizeof(s.pay) ? len : sizeof(s.pay));
        std::memcpy(s.pay, pay, s.len);
        _w.store(w + 1, std::memory_order_release);
        return true;
    }
    //! consumer: f(const ttl_slot&) for at most max of the oldest; returns how many
    template <class F>
    size_t drain(F&& f, size_t max = 256)
    {
        const uint64_t r = _r.load(std::memory_order_relaxed);
        const uint64_t w = _w.load(std::memory_order_acquire);
        size_t n         = 0;
        for (; r + n != w and n < max; ++n)
            f(_slots[(r + n) & _mask]);
        _r.store(r + n, std::memory_order_release);
        return n;
    }
    size_t size() const
    {
        return size_t(_w.load(std::memory_order_acquire) - _r.load(std::memory_order_acquire));
    }
    std::atomic<uint64_t> overflow_pkts{0}, overflow_events{0};

private:
    static size_t round_up(size_t n)
    {
        size_t p = 1;
        while (p < n)
            p <<= 1;
        return p;
    }
    std::vector<ttl_slot> _slots;
    size_t _mask;
    alignas(64) std::atomic<uint64_t> _w{0};
    alignas(64) std::atomic<uint64_t> _r{0};
};

//! Who polls the status queue. DPDK queues are single-consumer, so exactly
//! one poller may call rx_burst on it at any time:
//!   OWNER_THREAD  the status thread (no TX streamer)
//!   OWNER_TX      a TX session's lcore (its credit)
//!   OWNER_PORT    a port reconfiguration (the queue is torn down and set up
//!                 again: nobody polls)
//!   OWNER_NONE    in between (the thread parked, nobody took it yet)
//! The thread polls only in a round that began with owner == THREAD and
//! want == THREAD; to give the queue away it stores NONE after its round, so
//! another taker (CAS NONE -> it) can never overlap a thread round. A taker
//! that does not see NONE within its timeout gives up (want back to THREAD)
//! and reports the failure: a failed handover is an error, never a second
//! poller. The takers themselves (TX start/stop, port reconfiguration) are
//! serialised by the caller (rfsoc_dpdk.cpp: under the port lock).
enum owner_t : int { OWNER_NONE = 0, OWNER_THREAD = 1, OWNER_TX = 2, OWNER_PORT = 3 };

class queue_owner
{
public:
    std::atomic<int> owner{OWNER_NONE};
    std::atomic<int> want{OWNER_THREAD};
    std::atomic<uint64_t> handovers{0}, failed_handovers{0};

    //! the status thread, at the start of every round: true = it may poll
    //! this round (and must not after it unless this says so again)
    bool thread_round()
    {
        const int o = owner.load(std::memory_order_acquire);
        const int w = want.load(std::memory_order_acquire);
        if (o == OWNER_THREAD) {
            if (w == OWNER_THREAD)
                return true;
            owner.store(OWNER_NONE, std::memory_order_release); // park: after its last round
            return false;
        }
        if (o == OWNER_NONE and w == OWNER_THREAD) {
            int e = OWNER_NONE;
            return owner.compare_exchange_strong(e, OWNER_THREAD, std::memory_order_acq_rel);
        }
        return false;
    }
    //! the status thread is gone: nobody polls until a taker comes
    void thread_exit()
    {
        int e = OWNER_THREAD;
        owner.compare_exchange_strong(e, OWNER_NONE, std::memory_order_acq_rel);
    }
    //! take the queue for `who` (OWNER_TX, OWNER_PORT); waits up to timeout_s
    //! for the thread to park. false: it did not -- nothing changed (the
    //! thread keeps the queue), failed_handovers counts it.
    bool acquire(int who, double timeout_s)
    {
        want.store(who, std::memory_order_release);
        const auto dl = std::chrono::steady_clock::now() + std::chrono::duration<double>(timeout_s);
        while (true) {
            int e = OWNER_NONE;
            if (owner.compare_exchange_strong(e, who, std::memory_order_acq_rel)) {
                handovers.fetch_add(1, std::memory_order_relaxed);
                return true;
            }
            if (std::chrono::steady_clock::now() > dl) {
                want.store(OWNER_THREAD, std::memory_order_release);
                failed_handovers.fetch_add(1, std::memory_order_relaxed);
                return false;
            }
            std::this_thread::sleep_for(std::chrono::microseconds(10));
        }
    }
    //! `who` is done (its lcore stopped): back to the thread
    void release(int who)
    {
        int e = who;
        owner.compare_exchange_strong(e, OWNER_NONE, std::memory_order_acq_rel);
        want.store(OWNER_THREAD, std::memory_order_release);
    }
    bool held_by(int who) const
    {
        return owner.load(std::memory_order_acquire) == who;
    }
};

//! A port reconfiguration while the status queue is parked (OWNER_PORT):
//! start(nq) sets the port up again with nq sample queues and, once it runs,
//! hands the status queue back to the thread. If start throws, the port is
//! stopped and the queue must not simply be released (nobody may poll a
//! stopped port), so the previous configuration is started instead
//! (start(old_nq)), which hands the queue back on it: the TX status and the
//! TTL status packets are received again, and the caller gets the first
//! error with that said. If that fails too, down(why) is told (the queue
//! stays parked: nothing is received until a later start succeeds) and the
//! error says that. Every exit either resumes the queue or reports it down.
template <class Err, class Start, class Down>
void restart_parked(uint16_t nq, uint16_t old_nq, Start start, Down down)
{
    std::string first;
    try {
        start(nq);
        return;
    } catch (const std::exception& e) {
        first = e.what();
    }
    try {
        start(old_nq);
    } catch (const std::exception& e) {
        const std::string why = first + "; restarting the port with its previous " + std::to_string(old_nq)
                                + " RX queue(s) failed too (" + e.what()
                                + "): no TX status and no TTL status packets are received until a "
                                  "later stream start brings the port up";
        down(why);
        throw Err(why);
    }
    throw Err(first + " (the port runs again with its previous " + std::to_string(old_nq)
              + " RX queue(s): the status queue, TTL status packets included, is polled again)");
}

//! The TX streamer's side: every non-TTL §7 payload while it owns the queue.
//! Called on the TX lcore: must not block.
class tx_sink
{
public:
    virtual ~tx_sink() = default;
    virtual void on_status(const uint8_t* payload, uint32_t len) = 0;
};

//! The status thread's consumer of the TTL ring (the device).
class ttl_consumer
{
public:
    virtual ~ttl_consumer() = default;
    virtual void on_ttl(const ttl_slot& s) = 0;
};

//! Poller-side counters (one poller at a time; read by any thread).
struct poll_counters
{
    std::atomic<uint64_t> pkts{0};   // packets taken from the queue
    std::atomic<uint64_t> ttl{0};    // TTL status packets put in the ring
    std::atomic<uint64_t> tx{0};     // other §7 packets given to a TX streamer
    std::atomic<uint64_t> no_tx{0};  // other §7 packets with no TX streamer (dropped)
    std::atomic<uint64_t> bad{0};    // not a §7 packet to our address / port
    std::atomic<uint64_t> polls{0};  // non-empty polls
};

//! One frame of a burst, as the queue adapter parsed it.
struct frame
{
    bool ok = false; // a UDP payload to our IP and the async port
    const uint8_t* pay = nullptr;
    uint32_t len       = 0;
    uint32_t src_ip_be = 0;
    uint16_t src_port  = 0;
};

inline int64_t realtime_ns()
{
    timespec ts;
    ::clock_gettime(CLOCK_REALTIME, &ts); // vDSO: no system call
    return int64_t(ts.tv_sec) * 1000000000 + ts.tv_nsec;
}

constexpr size_t kBurst = 16;

//! One poll round of the status queue: Q::burst(frame*, max) returns up to
//! max frames, Q::done() frees them. TTL -> ring (host_ns: one stamp for
//! the burst, taken when the poll returned), other §7 -> sink (or counted
//! no_tx without one). Returns the frames taken.
template <class Q>
size_t poll_once(Q& q, ttl_ring* ring, tx_sink* sink, poll_counters& c, int64_t (*now)() = realtime_ns)
{
    frame f[kBurst];
    const size_t n = q.burst(f, kBurst);
    if (n == 0)
        return 0;
    const int64_t t = now();
    c.polls.fetch_add(1, std::memory_order_relaxed);
    c.pkts.fetch_add(n, std::memory_order_relaxed);
    for (size_t i = 0; i < n; i++) {
        const kind k = f[i].ok ? classify(f[i].pay, f[i].len) : KIND_FOREIGN;
        if (k == KIND_TTL and ring) {
            if (ring->push(f[i].pay, f[i].len, f[i].src_ip_be, f[i].src_port, t))
                c.ttl.fetch_add(1, std::memory_order_relaxed);
        } else if (k == KIND_TX and sink) {
            sink->on_status(f[i].pay, f[i].len);
            c.tx.fetch_add(1, std::memory_order_relaxed);
        } else if (k == KIND_TX) {
            c.no_tx.fetch_add(1, std::memory_order_relaxed);
        } else {
            c.bad.fetch_add(1, std::memory_order_relaxed);
        }
    }
    q.done();
    return n;
}

}} // namespace rfsoc::status
