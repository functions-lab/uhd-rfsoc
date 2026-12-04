// rfsoc_ttl_check -- the TTL status packet parser, the loss accounting, the
// event queue (lib/rfsoc_ttl.hpp) and the status queue's
// dispatch, TTL ring and poller handover (lib/rfsoc_status.hpp, §7) without
// a board.
//
// The golden packet below is the UDP payload of the first TTL status packet
// the RTL simulation sends (fpga/ip/src/uhd_ip/sim/tb_ttl.sv writes it to
// ttl_status.hex; S_WIDTH 128: a rising edge on input 0 at tick 4432, event
// 0, no drop, epoch 1, no hold, time base generation 1, session 0x5E5510A1,
// beat = 4 ticks, TTL revision 2). The other cases are altered copies of it:
// rejected packets, and sequences with missed events, dropped events, lost
// packets, resets, duplicates, time base changes, against the accounting the
// module reports (mb/ttl/stats); the absolute time of events across a retune
// (hardware test C6) from the daemon's time base table; a stock (pre-TTL)
// TX streamer's rule and this host's dispatch given the packet; the TTL
// ring's overflow; the handover of the status queue between the status
// thread and TX streamers while TTL and FC packets flow; the daemon's info
// of TTL revisions 0/1/2. Exit status = failures.
#include "rfsoc_status.hpp"
#include "rfsoc_ttl.hpp"
#include <deque>
#include <mutex>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

using namespace rfsoc;

static const char* kGolden =
    "c0a5175a1077175a000000006011000000001777000000001e77175a00000000a110555e010804000200000000000000"
    "000000000000501100000000000000000000000000000101010001000000000000000100000000000000000000000000"
    "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
    "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
    "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
    "000000000000";

static int failures = 0;
static void check(const char* what, unsigned long long got, unsigned long long want)
{
    if (got != want) {
        failures++;
        std::printf("FAIL %s: got %llu, want %llu\n", what, got, want);
    } else
        std::printf("ok   %s = %llu\n", what, got);
}

static std::vector<uint8_t> golden()
{
    std::vector<uint8_t> b;
    const std::string h = kGolden;
    for (size_t i = 0; i + 1 < h.size(); i += 2)
        b.push_back(uint8_t(std::stoul(h.substr(i, 2), nullptr, 16)));
    return b;
}
static void put(std::vector<uint8_t>& b, size_t off, uint64_t v, int n)
{
    for (int i = 0; i < n; i++)
        b[off + i] = uint8_t(v >> (8 * i));
}
// an event of a test frame: index, drops before it, epoch, edges, the count
// bytes of inputs 0 and 1 after it
struct ev_spec
{
    uint32_t index, drops;
    uint8_t epoch, edges, count0, count1 = 0;
    uint32_t gen = 1;
    uint8_t holds = 0;
    uint64_t ticks = 0; // 0: 3808 + 16 x index
};
static ttl::frame make(uint32_t seq, const std::vector<ev_spec>& ev, uint32_t session = 0x5E5510A1u)
{
    auto b = golden();
    put(b, ttl::kHeader + 4, seq, 4);
    put(b, ttl::kHeader + 8, session, 4);
    b[ttl::kHeader + 12] = uint8_t(ev.size());
    for (size_t k = 0; k < ev.size(); k++) {
        const size_t o = ttl::kRecords + 32 * k;
        put(b, o, ev[k].ticks ? ev[k].ticks : 3808 + 16 * uint64_t(ev[k].index), 8);
        put(b, o + 8, ev[k].index, 4);
        put(b, o + 12, ev[k].drops, 4);
        b[o + 16] = ev[k].edges;
        b[o + 17] = ev[k].edges;
        b[o + 18] = ev[k].epoch;
        b[o + 19] = ev[k].holds;
        b[o + 20] = ev[k].count0;
        b[o + 21] = ev[k].count1;
        put(b, o + 28, ev[k].gen, 4);
    }
    ttl::frame f;
    if (not ttl::parse(b.data(), b.size(), f, 8))
        std::printf("FAIL building a frame\n"), failures++;
    return f;
}
// events first..last of input 0, none dropped before `drops`
static std::vector<ev_spec> run(uint32_t first, uint32_t last, uint32_t drops, uint8_t epoch = 1)
{
    std::vector<ev_spec> v;
    for (uint32_t i = first; i <= last; i++)
        v.push_back({i, drops, epoch, 1, uint8_t(i + 1)});
    return v;
}

// ---------------------------------------------------------------------------
// the status queue (rfsoc_status.hpp)
// ---------------------------------------------------------------------------
namespace st = rfsoc::status;
constexpr uint32_t kTxSid = 0x5A170000u; // §6 kTxSidBase: the TX stream's ID

// a TTL status packet: the golden one with packet sequence and event index k
static std::vector<uint8_t> ttl_pkt(uint32_t k)
{
    auto b = golden();
    put(b, ttl::kHeader + 4, k, 4);
    put(b, ttl::kRecords + 8, k, 4);
    return b;
}
// a §7 TX status packet (an FC update): sequence in word 2, credit in word 5
static std::vector<uint8_t> fc_pkt(uint32_t k)
{
    std::vector<uint8_t> b(24, 0);
    put(b, 0, st::kMagic, 4);
    put(b, 4, kTxSid, 4);
    put(b, 8, k, 4);
    put(b, 20, 4096u * k, 4);
    return b;
}

// a NIC queue: the generator pushes (any thread), one poller at a time pops;
// a second poller inside burst()..done() is counted (overlaps)
struct fake_nic
{
    std::mutex m;
    std::deque<std::vector<uint8_t>> q;
    size_t depth = 4096; // kStatusRxd
    uint64_t drops = 0;  // full (imissed)
    std::atomic<int> in{0};
    std::atomic<uint64_t> overlaps{0}, bursts{0};
    std::vector<std::vector<uint8_t>> held;
    double hold_us = 0; // a poll takes this long (widens any overlap window)
    void push(std::vector<uint8_t> b)
    {
        std::lock_guard<std::mutex> l(m);
        if (q.size() >= depth)
            drops++;
        else
            q.push_back(std::move(b));
    }
    size_t burst(st::frame* f, size_t max)
    {
        if (in.fetch_add(1) != 0) { // a second poller: counted, and kept off the queue's state
            overlaps++;
            in.fetch_sub(1);
            return 0;
        }
        bursts++;
        if (hold_us > 0) {
            const auto t1 = std::chrono::steady_clock::now() + std::chrono::duration<double, std::micro>(hold_us);
            while (std::chrono::steady_clock::now() < t1)
                ;
        }
        {
            std::lock_guard<std::mutex> l(m);
            while (held.size() < max and not q.empty()) {
                held.push_back(std::move(q.front()));
                q.pop_front();
            }
        }
        for (size_t i = 0; i < held.size(); i++) {
            f[i]           = st::frame{};
            f[i].ok        = true;
            f[i].pay       = held[i].data();
            f[i].len       = uint32_t(held[i].size());
            f[i].src_ip_be = 0x0A00000Au;
            f[i].src_port  = st::kStatusSrcPort;
        }
        const size_t n = held.size();
        if (n == 0)
            in.fetch_sub(1);
        return n;
    }
    void done()
    {
        held.clear();
        in.fetch_sub(1);
    }
    size_t size()
    {
        std::lock_guard<std::mutex> l(m);
        return q.size();
    }
};

// the TX streamer's side: FC sequence, in order, once each
struct fc_sink : st::tx_sink
{
    std::atomic<uint64_t> got{0};
    uint32_t last = 0;
    bool any = false;
    uint64_t out_of_order = 0;
    void on_status(const uint8_t* p, uint32_t len) override
    {
        if (not st::stock_tx_accepts(p, len, kTxSid))
            return;
        const uint32_t k = st::rd32(p + 8);
        if (any and k <= last) // gaps: the updates while no TX streamer ran (no_tx)
            out_of_order++;
        last = k;
        any  = true;
        got++;
    }
};

static int64_t fake_now_calls = 0;
static int64_t fake_now()
{
    fake_now_calls++;
    return 1234567890123;
}

static void status_checks()
{
    const auto g = golden();
    // dispatch, and the stock rule (compatibility)
    {
        const auto fc = fc_pkt(7);
        check("dispatch: the TTL status packet (246-byte payload of the 288-byte frame) -> TTL",
              st::classify(g.data(), uint32_t(g.size())), st::KIND_TTL);
        check("dispatch: a TX status packet -> TX streamer", st::classify(fc.data(), 24), st::KIND_TX);
        auto x = g;
        x[16] ^= 1; // the TTL stream ID with another code: not TTL
        check("dispatch: TTL stream ID, another event code -> TX streamer (which ignores it)",
              st::classify(x.data(), uint32_t(x.size())), st::KIND_TX);
        check("dispatch: shorter than 24 bytes -> foreign", st::classify(fc.data(), 23), st::KIND_FOREIGN);
        x = g;
        x[0] ^= 1;
        check("dispatch: no §7 magic -> foreign", st::classify(x.data(), uint32_t(x.size())), st::KIND_FOREIGN);
        check("compat: a stock TX streamer's rule ignores the TTL status packet",
              st::stock_tx_accepts(g.data(), uint32_t(g.size()), kTxSid), 0);
        check("compat: ... and still takes its own TX status", st::stock_tx_accepts(fc.data(), 24, kTxSid), 1);
    }
    // the daemon's info: TTL revision 0 (no ttl=), 1 (ttl= without
    // ttl_carrier=: event frames), 2 (ttl_carrier=status)
    {
        std::string why;
        check("info rev 2 (ttl=8 ttl_carrier=status): 8 inputs used", ttl::usable_inputs("8", "status", why), 8);
        check("info rev 1 (ttl=8, no ttl_carrier): not used", ttl::usable_inputs("8", "", why), 0);
        check("info rev 1: ... with a reason", not why.empty(), 1);
        std::printf("     rev 1: %s\n", why.c_str());
        check("info rev 0 (no ttl=): none", ttl::usable_inputs("0", "", why), 0);
        check("info rev 0: ... silently", why.empty(), 1);
        check("info: an unknown carrier: not used", ttl::usable_inputs("8", "frames", why), 0);
    }
    // events before the subscribe: discarded by the FPGA (TTL_DISCARDED),
    // never counted lost by the host
    {
        ttl::tracker trk;
        trk.add(make(0, {{500, 37, 1, 1, 1}}));
        trk.add(make(1, {{501, 37, 1, 1, 2}}));
        check("before subscribe: first event index 500 -> nothing missed", trk.events_missed, 0);
        check("before subscribe: ... nothing lost in transit", trk.lost_in_transit, 0);
        check("before subscribe: ... no FPGA drops counted", trk.fpga_drops, 0);
        check("before subscribe: ... no packet lost (first sequence 0)", trk.frames_lost, 0);
    }
    // the ring: overflow counted in packets and events; host_ns one stamp per poll
    {
        st::ttl_ring r(4);
        for (int i = 0; i < 6; i++)
            r.push(g.data(), uint32_t(g.size()), 0, 0, i);
        check("ring: capacity 4", r.capacity(), 4);
        check("ring: 2 packets over", r.overflow_pkts.load(), 2);
        check("ring: their events counted (n byte)", r.overflow_events.load(), 2);
        int64_t first = -1;
        check("ring: 4 drained", r.drain([&](const st::ttl_slot& sl) { if (first < 0) first = sl.host_ns; }), 4);
        check("ring: the oldest kept (FIFO, the newest dropped)", uint64_t(first), 0);

        fake_nic nic;
        for (int i = 0; i < 3; i++)
            nic.push(ttl_pkt(i));
        nic.push(fc_pkt(1));
        st::ttl_ring r2(16);
        st::poll_counters c;
        fc_sink sink;
        fake_now_calls = 0;
        check("poll: 4 frames", st::poll_once(nic, &r2, &sink, c, fake_now), 4);
        check("poll: one host_ns stamp for the burst", uint64_t(fake_now_calls), 1);
        bool same = true;
        r2.drain([&](const st::ttl_slot& sl) { same = same and sl.host_ns == 1234567890123; });
        check("poll: every TTL slot carries it", same, 1);
        check("poll: 3 TTL, 1 to the TX streamer", c.ttl.load() * 10 + c.tx.load(), 31);
        check("poll: an empty poll takes no stamp", st::poll_once(nic, &r2, &sink, c, fake_now) == 0
                                                       and fake_now_calls == 1, 1);
    }
    // the handover: a status thread, TX streamers opened and closed while TTL
    // and FC packets flow. One poller at any time; no packet lost or seen
    // twice; credit arrives in every TX session.
    {
        fake_nic nic;
        nic.hold_us = 3;
        st::queue_owner own;
        st::ttl_ring ring(4096);
        st::poll_counters c;
        fc_sink sink;
        std::atomic<bool> stop_gen{false}, stop_thr{false};
        std::atomic<uint64_t> n_ttl{0}, n_fc{0};
        // the generator: a TTL storm with FC updates in between
        std::thread gen([&] {
            uint32_t t = 0, f = 0;
            while (not stop_gen) {
                for (int i = 0; i < 8; i++)
                    nic.push(ttl_pkt(t++));
                nic.push(fc_pkt(f++));
                n_ttl = t;
                n_fc  = f;
                std::this_thread::sleep_for(std::chrono::microseconds(20));
            }
        });
        // the consumer's view: TTL packet sequence once each, in order
        uint64_t consumed = 0, ttl_bad = 0;
        uint32_t last_seq = 0;
        auto consume = [&](const st::ttl_slot& sl) {
            ttl::frame fr;
            if (not ttl::parse(sl.pay, sl.len, fr, 8) or (consumed and fr.seq != last_seq + 1))
                ttl_bad++;
            last_seq = fr.seq;
            consumed++;
        };
        auto thread_body = [&] {
            while (not stop_thr) {
                size_t got = 0;
                if (own.thread_round())
                    got += st::poll_once(nic, &ring, nullptr, c);
                got += ring.drain(consume);
                if (not got)
                    std::this_thread::sleep_for(std::chrono::microseconds(50)); // the nap
            }
            own.thread_exit();
            while (ring.drain(consume))
                ;
        };
        // the TX lcore: one thread for the whole test (an EAL lcore is
        // launched at once after the handover); it polls while a session
        // runs, with the same guard as tx_main
        struct tx_lcore
        {
        };
        std::atomic<bool> lc_run{false}, lc_quit{false};
        std::atomic<int> lc_polling{0};
        std::thread lcore([&] {
            while (not lc_quit) {
                if (lc_run.load(std::memory_order_acquire)) {
                    lc_polling = 1;
                    if (own.held_by(st::OWNER_TX))
                        st::poll_once(nic, &ring, &sink, c);
                } else {
                    lc_polling = 0;
                }
            }
        });
        auto open_tx = [&](tx_lcore&) { lc_run.store(true, std::memory_order_release); };
        auto close_tx = [&](tx_lcore&) {
            lc_run.store(false, std::memory_order_release);
            while (lc_polling.load()) // rte_eal_wait_lcore
                ;
            own.release(st::OWNER_TX);
        };
        auto wait_credit = [&](uint64_t from, double s) {
            const auto dl = std::chrono::steady_clock::now() + std::chrono::duration<double>(s);
            while (sink.got.load() <= from and std::chrono::steady_clock::now() < dl)
                std::this_thread::yield();
            return sink.got.load() > from;
        };

        // a TX streamer opened before the status thread's first round
        check("handover: a TX streamer before the first subscribe takes the queue",
              own.acquire(st::OWNER_TX, 1.0), 1);
        tx_lcore l1;
        open_tx(l1);
        std::thread thr(thread_body);
        bool ok = wait_credit(0, 1.0);
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
        check("handover: ... the thread does not poll while it runs", own.held_by(st::OWNER_TX), 1);
        check("handover: ... and its credit arrives", ok, 1);
        close_tx(l1);

        // open / close TX streamers repeatedly
        int sessions = 0, no_credit = 0, refused = 0;
        for (int i = 0; i < 300; i++) {
            if (not own.acquire(st::OWNER_TX, 1.0)) {
                refused++;
                continue;
            }
            tx_lcore l;
            open_tx(l);
            if (not wait_credit(sink.got.load(), 0.5))
                no_credit++;
            std::this_thread::sleep_for(std::chrono::microseconds(100 + 37 * (i % 17)));
            close_tx(l);
            sessions++;
            std::this_thread::sleep_for(std::chrono::microseconds(50 + 29 * (i % 11)));
        }
        check("handover: 300 TX sessions opened and closed", sessions, 300);
        check("handover: ... none refused", refused, 0);
        check("handover: ... credit arrived in every one", no_credit, 0);

        // a port reconfiguration (OWNER_PORT): the thread parks, nobody
        // polls while the queue is set up again, then the thread resumes
        {
            check("port reconfiguration: the thread parks", own.acquire(st::OWNER_PORT, 1.0), 1);
            const uint64_t b0 = nic.bursts.load();
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
            check("port reconfiguration: ... nobody polls meanwhile", nic.bursts.load() - b0, 0);
            own.release(st::OWNER_PORT);
            const auto dl = std::chrono::steady_clock::now() + std::chrono::seconds(1);
            while (not own.held_by(st::OWNER_THREAD) and std::chrono::steady_clock::now() < dl)
                std::this_thread::yield();
            check("port reconfiguration: ... then the thread polls again", own.held_by(st::OWNER_THREAD), 1);
        }

        // a port restart that throws after the queue was parked
        // (st::restart_parked, rfsoc_dpdk.cpp ensure_started): the queue is
        // never left parked silently -- the previous configuration resumes it,
        // or, when that fails too, the error and down() say it is not polled
        {
            auto thread_polls = [&] {
                const auto dl = std::chrono::steady_clock::now() + std::chrono::seconds(1);
                while (not own.held_by(st::OWNER_THREAD) and std::chrono::steady_clock::now() < dl)
                    std::this_thread::yield();
                return own.held_by(st::OWNER_THREAD);
            };
            auto start_failing = [&](uint16_t bad) {
                return [&own, bad](uint16_t nq) {
                    if (nq == bad)
                        throw std::runtime_error("rte_eth_dev_configure(4 RX queues): -22");
                    own.release(st::OWNER_PORT); // the port runs: status_resume_after_port
                };
            };
            std::string downs;
            auto down = [&downs](const std::string& why) { downs += why; };
            std::string err;
            check("port restart fails: the thread parks", own.acquire(st::OWNER_PORT, 1.0), 1);
            try {
                st::restart_parked<std::runtime_error>(4, 2, start_failing(4), down);
            } catch (const std::exception& e) {
                err = e.what();
            }
            check("port restart fails: ... the error is raised", not err.empty(), 1);
            check("port restart fails: ... and says the previous configuration runs again",
                err.find("previous 2 RX queue(s)") != std::string::npos
                    and err.find("polled again") != std::string::npos, 1);
            check("port restart fails: ... the thread polls again (not left parked)", thread_polls(), 1);
            check("port restart fails: ... not reported down", downs.empty(), 1);

            err.clear();
            check("port restart and its fallback fail: the thread parks", own.acquire(st::OWNER_PORT, 1.0), 1);
            const uint64_t b0 = nic.bursts.load();
            try {
                st::restart_parked<std::runtime_error>(4, 2, [](uint16_t) {
                    throw std::runtime_error("rte_eth_dev_start: -5");
                }, down);
            } catch (const std::exception& e) {
                err = e.what();
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
            check("port restart and its fallback fail: ... the error says nothing is received",
                err.find("no TX status and no TTL status packets are received") != std::string::npos, 1);
            check("port restart and its fallback fail: ... reported down", downs == err, 1);
            check("port restart and its fallback fail: ... nobody polls the stopped port",
                nic.bursts.load() - b0, 0);
            st::restart_parked<std::runtime_error>(2, 2, start_failing(4), down);
            check("port restart and its fallback fail: ... a later start resumes the thread", thread_polls(), 1);
        }

        // two TX streamers: the second is refused (a reported failure), the
        // first keeps polling alone
        tx_lcore a;
        check("two TX: the first takes the queue", own.acquire(st::OWNER_TX, 1.0), 1);
        open_tx(a);
        const uint64_t f0 = own.failed_handovers.load();
        check("two TX: the second is refused", own.acquire(st::OWNER_TX, 0.02), 0);
        check("two TX: ... and counted (handover_failures)", own.failed_handovers.load() - f0, 1);
        check("two TX: the first still gets credit", wait_credit(sink.got.load(), 0.5), 1);
        close_tx(a);

        // the device closed with a TX streamer open: the thread stops, the
        // TX lcore keeps its credit, then closes; nobody polls after
        tx_lcore b;
        check("close with TX open: TX takes the queue", own.acquire(st::OWNER_TX, 1.0), 1);
        open_tx(b);
        stop_thr = true;
        thr.join();
        check("close with TX open: the TX lcore keeps getting credit", wait_credit(sink.got.load(), 0.5), 1);
        close_tx(b);
        check("close with TX open: then nobody owns the queue", own.owner.load(), st::OWNER_NONE);

        stop_gen = true;
        gen.join();
        lc_quit = true;
        lcore.join();
        // accounting: everything produced is consumed, queued in the ring
        // (put there by the last TX lcore after the thread stopped) or still
        // in the NIC queue; FC updates went to a TX streamer or (no TX
        // streamer) were counted no_tx by the thread
        uint64_t in_nic_ttl = 0, in_nic_fc = 0;
        for (auto& b : nic.q)
            (b.size() == 24 ? in_nic_fc : in_nic_ttl)++;
        std::printf("     handover: %llu TTL packets, %llu FC packets, %llu polls, %llu handovers\n",
                    (unsigned long long)n_ttl.load(), (unsigned long long)n_fc.load(),
                    (unsigned long long)nic.bursts.load(), (unsigned long long)own.handovers.load());
        check("handover: never two pollers at once", nic.overlaps.load(), 0);
        check("handover: no NIC queue overflow in the test", nic.drops, 0);
        check("handover: no ring overflow", ring.overflow_pkts.load(), 0);
        check("handover: TTL packets once each, in order", ttl_bad, 0);
        check("handover: TTL: consumed + in the ring + in the NIC = sent",
              consumed + ring.size() + in_nic_ttl, n_ttl.load());
        check("handover: FC updates in order, none twice", sink.out_of_order, 0);
        check("handover: FC: to a TX streamer + no TX streamer + in the NIC = sent",
              sink.got.load() + c.no_tx.load() + in_nic_fc, n_fc.load());
        check("handover: FC: nothing foreign", c.bad.load(), 0);
    }
}

int main()
{
    auto g = golden();
    check("golden payload bytes", g.size(), ttl::kPayloadBytes);
    ttl::frame f;
    check("golden parses", ttl::parse(g.data(), g.size(), f, 8), 1);
    check("seq", f.seq, 0);
    check("session", f.session, 0x5E5510A1u);
    check("n", f.n, 1);
    check("inputs", f.inputs, 8);
    check("beat ticks", f.beat_ticks, 4);
    check("TTL revision", f.revision, 2);
    check("TSF (words 2, 3)", f.tsf, 0x1160);
    check("event ticks", f.ev[0].ticks, 4432);
    check("event index", f.ev[0].index, 0);
    check("event drops", f.ev[0].drops, 0);
    check("event edges", f.ev[0].edges, 1);
    check("event levels", f.ev[0].levels, 1);
    check("event epoch", f.ev[0].epoch, 1);
    check("event count[0]", f.ev[0].count[0], 1);
    check("event count[1]", f.ev[0].count[1], 0);
    check("event holds", f.ev[0].holds, 0);
    check("event time base generation", f.ev[0].gen, 1);
    check("event session (from the header)", f.ev[0].session, 0x5E5510A1u);

    // PMOD0 = eight TTL inputs; the FPGA stamps all eight through one
    // bit-parallel path (one record per beat: edges / levels bit i, count
    // byte i), and the host decodes and tracks every input alike
    {
        bool alike = true;
        ttl::frame f0;
        for (int i = 0; i < 8; i++) {
            auto b        = golden();
            const size_t o = ttl::kRecords;
            b[o + 16]     = uint8_t(1u << i); // edges
            b[o + 17]     = uint8_t(1u << i); // levels
            for (int k = 0; k < 8; k++)
                b[o + 20 + k] = uint8_t(k == i ? 1 : 0);
            ttl::frame fi;
            if (not ttl::parse(b.data(), b.size(), fi, 8)) {
                alike = false;
                continue;
            }
            if (i == 0)
                f0 = fi;
            ttl::tracker t;
            t.add(fi);
            alike = alike and fi.ev[0].ticks == f0.ev[0].ticks and fi.ev[0].index == f0.ev[0].index
                    and fi.ev[0].gen == f0.ev[0].gen and fi.ev[0].epoch == f0.ev[0].epoch
                    and fi.ev[0].edges == (1u << i) and fi.ev[0].levels == (1u << i)
                    and fi.ev[0].count[i] == 1 and t.edges_seen[i] == 1 and t.events == 1
                    and ttl::pin_name("pmod0", i) == "PMOD0_" + std::to_string(i);
        }
        check("inputs 0..7 (PMOD0_0..7): the same record, time and tracking for each", alike, 1);
    }

    // rejected
    auto b = g;
    b[0] ^= 1;
    check("wrong §7 magic rejected", ttl::parse(b.data(), b.size(), f), 0);
    b = g;
    b[4] ^= 1;
    check("another stream ID rejected", ttl::parse(b.data(), b.size(), f), 0);
    b = g;
    b[16] ^= 1;
    check("another event code rejected", ttl::parse(b.data(), b.size(), f), 0);
    b = g;
    b[ttl::kHeader] ^= 1;
    check("wrong TTL magic rejected", ttl::parse(b.data(), b.size(), f), 0);
    b = g;
    b[ttl::kHeader + 16] = 1;
    check("TTL revision 1 rejected", ttl::parse(b.data(), b.size(), f), 0);
    b = g;
    check("short payload rejected", ttl::parse(b.data(), b.size() - 1, f), 0);
    b = g;
    b[ttl::kHeader + 12] = 0;
    check("n = 0 rejected", ttl::parse(b.data(), b.size(), f), 0);
    b[ttl::kHeader + 12] = 7;
    check("n = 7 rejected", ttl::parse(b.data(), b.size(), f), 0);
    b = g;
    b[ttl::kHeader + 13] = 9;
    check("9 inputs rejected", ttl::parse(b.data(), b.size(), f), 0);
    b = g;
    check("a frame of another build's N rejected", ttl::parse(b.data(), b.size(), f, 3), 0);
    check("... and of this build's accepted", ttl::parse(b.data(), b.size(), f, 8), 1);

    // finding 1: the FIFO full holding 100..611, later events dropped;
    // frame F1 (100..105) is received, F2 (106..111) is lost on the wire, F3
    // (112..117) arrives -- built after 50 more drops of events beyond 611:
    // 6 events lost in transit, none in the FPGA
    {
        ttl::tracker s;
        s.add(make(10, run(100, 105, 40)));
        s.add(make(12, run(112, 117, 40)));
        check("finding 1: frame lost in a storm -> lost in transit", s.lost_in_transit, 6);
        check("finding 1: ... none of the missed dropped in the FPGA", s.fpga_drops, 0);
        check("finding 1: frames lost", s.frames_lost, 1);
    }
    // ... and FPGA drops between two received events: 606..611 received (the
    // FIFO's last), 612..661 dropped, 662 is the next one (drops field 90)
    {
        ttl::tracker s;
        s.add(make(20, run(606, 611, 40)));
        s.add(make(21, run(662, 662, 90)));
        check("finding 1: 50 dropped in the FPGA", s.fpga_drops, 50);
        check("finding 1: ... none lost in transit", s.lost_in_transit, 0);
        check("finding 1: missed", s.events_missed, 50);
    }
    // finding 2: the index past 2^31; a retune resets the event FIFO
    // (epoch 1 -> 2) but not the index, the frame sequence goes on
    {
        ttl::tracker s;
        s.add(make(500, run(0x80000010u, 0x80000011u, 7)));
        s.add(make(501, run(0x80000020u, 0x80000020u, 7, 2)));
        check("finding 2: past 2^31, a reset's gap is attributed to the reset", s.lost_at_reset, 14);
        check("finding 2: ... not to the wire", s.lost_in_transit, 0);
        check("finding 2: missed", s.events_missed, 14);
        // a new load of the FPGA (another session): starts over, no loss
        s.add(make(0, run(0, 1, 0), 0x12345678u));
        check("finding 2: a new session is a restart", s.restarts, 1);
        check("finding 2: ... not a loss", s.events_missed, 14);
    }
    // finding 5: a CMAC link reset with events queued: the frame
    // sequence starts over, the index goes on, the epoch changes -- the
    // discarded events are counted, as lost at the reset
    {
        ttl::tracker s;
        s.add(make(300, run(1000, 1005, 0)));
        s.add(make(0, run(1530, 1531, 3, 2)));
        check("finding 5: link reset seen", s.link_resets, 1);
        check("finding 5: no frame counted lost across it", s.frames_lost, 0);
        check("finding 5: missed across it", s.events_missed, 524);
        check("finding 5: ... 3 dropped in the FPGA", s.fpga_drops, 3);
        check("finding 5: ... the rest discarded by the reset", s.lost_at_reset, 521);
        check("finding 5: ... none lost in transit", s.lost_in_transit, 0);
    }
    // a duplicated frame is ignored, its events count once
    {
        ttl::tracker s;
        check("duplicate: first copy taken", s.add(make(7, run(1, 1, 0))), 1);
        check("duplicate: second copy ignored", s.add(make(7, run(1, 1, 0))), 0);
        check("duplicate: events counted once", s.events, 1);
        check("duplicate: counted", s.duplicates, 1);
        check("duplicate: not a link reset", s.link_resets, 0);
    }
    // per-input edges and the 32-bit wraps
    {
        ttl::tracker s;
        s.add(make(1, run(10, 10, 0)));
        s.add(make(2, {{11, 0, 1, 2, 11, 1}})); // input 1 only: input 0's count stays
        check("input 0 unchanged by input 1's event", s.edges_missed[0], 0);
        check("input 1: its edge seen", s.edges_seen[1], 1);
        check("input 1: none missed", s.edges_missed[1], 0);
        s.add(make(3, {{15, 0, 1, 1, 15}}));      // 12..14 (input 0) missed: its count 12 -> 15
        check("input 0: 3 edges missed", s.edges_missed[0], 3);
        ttl::tracker w;
        w.add(make(0xFFFFFFFFu, {{0xFFFFFFFFu, 0xFFFFFFFFu, 1, 1, 0}}));
        w.add(make(0, {{1, 0, 1, 1, 2}}));
        check("wrap: no frame lost across the sequence wrap", w.frames_lost, 0);
        check("wrap: not a link reset", w.link_resets, 0);
        check("wrap: one missed across the index wrap", w.events_missed, 1);
        check("wrap: ... dropped in the FPGA (drops wrapped too)", w.fpga_drops, 1);
    }
    // time base generations and holds between received events
    {
        ttl::tracker s;
        s.add(make(1, {{1, 0, 1, 1, 2, 0, 1, 0}, {2, 0, 1, 1, 3, 0, 2, 0}}));  // a load between 1 and 2
        s.add(make(2, {{3, 0, 1, 1, 4, 0, 3, 1}}));                           // a hold, then a load
        check("generation: time base changes between received events", s.time_base_changes, 2);
        check("generation: holds between received events", s.holds, 1);
        check("generation: nothing missed (no event is made during a hold)", s.events_missed, 0);
    }
    // the daemon's table: parse, merge, look up
    {
        ttl::time_base_table t;
        t.merge("7:1:1250000000:start:-,7:2:625000000:retune:504000000000,junk,7:x:1:a:1,8:1:2e9:reload:0");
        check("time bases: entries kept (malformed ones skipped)", t.size(), 3);
        const ttl::time_base* e = t.find(7, 2);
        check("time bases: (7, 2) found", e != nullptr, 1);
        check("time bases: its tick rate", e ? uint64_t(e->tick_rate) : 0, 625000000);
        check("time bases: its loaded time", e ? uint64_t(e->ticks) : 0, 504000000000ull);
        check("time bases: start loads nothing (-1)", t.find(7, 1) ? t.find(7, 1)->ticks == -1 : 0, 1);
        check("time bases: another session's same generation is another entry",
              t.find(8, 1) ? uint64_t(t.find(8, 1)->tick_rate) : 0, 2000000000);
        check("time bases: an unknown generation is not guessed", t.find(7, 3) == nullptr, 1);
        t.merge("7:3:1250000000:retune:1000");
        check("time bases: a later read adds it", t.find(7, 3) != nullptr, 1);
        // bounded re-reads: a generation still missing after
        // kMaxRereads reads is unresolvable (the 64-entry table dropped it)
        int reads = 0;
        while (not t.unresolvable(7, 9) and reads < 100) {
            t.merge("7:4:1250000000:set_time:0");
            t.miss(7, 9);
            reads++;
        }
        check("time bases: re-reads for a missing generation are bounded", reads, ttl::time_base_table::kMaxRereads);
        check("time bases: a known generation is never unresolvable", t.unresolvable(7, 3), 0);
    }
    // hardware test C6, as it is now: the generator at 1 kHz, the host
    // retunes 1250 -> 625 -> 1250 MS/s. The daemon holds the inputs (1.05 s
    // and 1.69 s with nothing watched) and loads the same instant in the new
    // tick rate (to ~1 ms: here +0.7 ms and -0.4 ms off). Event ticks alone
    // jump back (the naive reading, ticks / 1250 MHz, goes back in time);
    // ticks / the tick rate of each event's (session, generation) gives the
    // device timeline: 1 ms spacing within a base, the hold's blind interval
    // between two, monotonic throughout.
    {
        const uint32_t S = 2218234089u;
        struct seg
        {
            double from, to, rate, err;
            uint32_t gen;
            uint8_t holds;
        };
        const seg segs[] = {{806.000, 806.500, 1.25e9, 0.0, 1, 0},
                            {807.550, 808.200, 6.25e8, +0.7e-3, 2, 1},
                            {809.890, 810.400, 1.25e9, -0.4e-3, 3, 2}};
        ttl::tracker trk;
        std::vector<ttl::event> got;
        uint32_t seq = 0, idx = 0;
        for (const seg& g : segs)
            for (double t = g.from; t < g.to - 1e-9; t += 1e-3) {
                // the event's ticks: its time in the base (rate, with the
                // carry-over error of the load that began it)
                const auto tick = uint64_t(std::llround((t + g.err) * g.rate));
                ttl::frame f = make(seq++, {{idx, 0, 1, 1, uint8_t(idx + 1), 0, g.gen, g.holds, tick}}, S);
                idx++;
                trk.add(f);
                got.push_back(f.ev[0]);
            }
        ttl::time_base_table tb;
        tb.merge("2218234089:1:1250000000:start:-,2218234089:2:625000000:retune:504223614548,"
                 "2218234089:3:1250000000:retune:1012362470000");
        int back_naive = 0, back = 0, unknown = 0, wrong_spacing = 0;
        long long naive_jump = 0;
        std::vector<double> gaps;
        double prev = -1.0;
        for (size_t k = 0; k < got.size(); k++) {
            double sec;
            if (not tb.seconds(got[k], sec)) {
                unknown++;
                continue;
            }
            if (k > 0) {
                const long long dt = (long long)(got[k].ticks) - (long long)(got[k - 1].ticks);
                if (dt < 0) {
                    back_naive++;
                    naive_jump = dt;
                }
                if (sec <= prev)
                    back++;
                if (got[k].gen == got[k - 1].gen and std::fabs(sec - prev - 1e-3) > 1e-9)
                    wrong_spacing++;
                if (got[k].gen != got[k - 1].gen)
                    gaps.push_back(sec - prev);
            }
            prev = sec;
        }
        std::printf("     retune: %zu events; ticks alone go back %d time(s) (by %lld ticks); "
                    "the gaps across the two retunes %.4f s and %.4f s\n",
                    got.size(), back_naive, naive_jump, gaps.size() > 0 ? gaps[0] : 0.0,
                    gaps.size() > 1 ? gaps[1] : 0.0);
        check("retune: every event's generation is in the table", unknown, 0);
        check("retune: ticks alone (one tick rate) go back in time", back_naive >= 1, 1);
        check("retune: seconds from the table never go back", back, 0);
        check("retune: 1 ms spacing within each time base (to 1 ns)", wrong_spacing, 0);
        check("retune: two base changes", gaps.size(), 2);
        // (last event before, first after: the blind interval + one period +
        // the carry-over errors)
        check("retune: gap 1 = 1.05 s hold + 1 ms + 0.7 ms", gaps.size() > 0 and std::fabs(gaps[0] - 1.0517) < 1e-6, 1);
        check("retune: gap 2 = 1.69 s hold + 1 ms - 0.4 ms - 0.7 ms",
              gaps.size() > 1 and std::fabs(gaps[1] - 1.6899) < 1e-6, 1);
        check("retune: the tracker sees two time base changes", trk.time_base_changes, 2);
        check("retune: ... two holds (the inputs not watched)", trk.holds, 2);
        check("retune: ... and nothing missed", trk.events_missed, 0);
    }
    // finding 4b: a read of a big backlog must not hold the listener
    // (push) off while it formats the text; and a read takes at most 65536
    {
        ttl::event_queue q;
        ttl::event e;
        for (int i = 0; i < (1 << 20); i++) {
            e.index = uint32_t(i);
            q.push(e);
        }
        std::atomic<bool> go{false};
        std::string got;
        std::thread reader([&] {
            go  = true;
            got = q.take(0.0);
        });
        while (not go)
            std::this_thread::yield();
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
        double worst = 0;
        for (int i = 0; i < 50; i++) {
            const auto t0 = std::chrono::steady_clock::now();
            q.push(e);
            worst = std::max(worst, std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count());
        }
        reader.join();
        std::printf("     queue: longest push during a read of a 2^20-event backlog: %.3f ms\n", worst * 1e3);
        check("finding 4b: the listener's push is not held by a big read (< 5 ms)", worst < 5e-3, 1);
        check("finding 4b: one read takes at most 65536 events",
              size_t(std::count(got.begin(), got.end(), ';') + 1), 65536);
        check("finding 4b: the rest stays queued", q.size(), (1 << 20) + 50 - 65536);
    }
    status_checks();
    // the one-line active inputs (get_ttl active= / edge_age_ms=)
    {
        const std::string a = ttl::active_inputs_line(0x21, 8, "0,-,-,-,-,0,1200,-");
        std::printf("     %s\n", a.c_str());
        check("active inputs line: PMOD1_0 and PMOD1_5, PMOD1_6 earlier",
              a == "active inputs: PMOD1_0, PMOD1_5 (earlier: PMOD1_6 1200 ms ago)", 1);
        const std::string z = ttl::active_inputs_line(0, 8, "-,-,-,-,-,-,-,-");
        std::printf("     %s\n", z.c_str());
        check("active inputs line: none", z == "active inputs: none", 1);
        check("active inputs line: an older daemon",
              ttl::active_inputs_line(-1, 8, "").rfind("active inputs: unknown", 0) == 0, 1);
    }
    // the pin roles (input i = PMOD0_i on a ZCU216 image with timed TTL outputs)
    {
        const std::string a = ttl::active_inputs_line(0x21, 8, "0,-,-,-,-,0,1200,-", "pmod0");
        std::printf("     %s\n", a.c_str());
        check("active inputs line (pins pmod0): PMOD0_0 and PMOD0_5, PMOD0_6 earlier",
              a == "active inputs: PMOD0_0, PMOD0_5 (earlier: PMOD0_6 1200 ms ago)", 1);
        check("input pins: the daemon's ttl_pins= wins", ttl::input_pins("pmod0", "zcu216", 8) == "pmod0", 1);
        check("input pins: a daemon without ttl_pins=, ZCU216 with inputs: pmod1",
              ttl::input_pins("", "zcu216", 8) == "pmod1", 1);
        check("input pins: a daemon without ttl_pins=, no inputs: none", ttl::input_pins("", "zcu216", 0) == "none",
              1);
        check("input pins: a daemon without ttl_pins=, RFSoC 4x2: none",
              ttl::input_pins("", "rfsoc4x2", 0) == "none", 1);
        check("pin name pmod0 3", ttl::pin_name("pmod0", 3) == "PMOD0_3", 1);
        check("pin name pmod1 7", ttl::pin_name("pmod1", 7) == "PMOD1_7", 1);
        check("pin name none", ttl::pin_name("none", 2) == "input 2", 1);
    }
    // the timed TTL output commands and replies
    {
        namespace o = ttl::out;
        check("out: enable cmd", o::enable_cmd(0x1A5) == "ttl_out_enable 165", 1);
        check("out: set cmd", o::set_cmd(3, 1) == "set_ttl_out 3 1", 1);
        check("out: at cmd", o::at_cmd({123456789012ULL, 1, 1}) == "ttl_out_at 123456789012 1 1", 1);
        check("out: seq cmd", o::seq_cmd({{1000, 3, 1}, {1008, 3, 2}}) == "ttl_out_seq 1000,3,1 1008,3,2", 1);
        check("out: pulse cmd", o::pulse_cmd(4000, 6, 8) == "ttl_out_pulse 4000 6 8", 1);
        check("out: flush cmd", o::flush_cmd() == "ttl_out_flush", 1);
        check("out: mode cmds",
              o::mode_cmd(true) == "set_ttl_out_mode apply_late" and o::mode_cmd(false) == "set_ttl_out_mode drop",
              1);
        check("out: status cmd", o::status_cmd() == "get_ttl_out", 1);
        check("out: output pin name", o::pin_name(4) == "PMOD1_4", 1);
        const auto ev = o::parse_events("1000,3,1 1008,3,2;2000,255,0");
        check("out: parse 3 events", ev.size(), 3);
        check("out: parse event 2 ticks", ev.size() == 3 ? ev[2].ticks : 0, 2000);
        check("out: parse event 2 mask", ev.size() == 3 ? ev[2].mask : 0, 255);
        check("out: parse event 1 value", ev.size() == 3 ? ev[1].value : 0, 2);
        const auto one = o::parse_events("9223372036854775807 1 0");
        check("out: parse 'ticks mask value' (the largest T: 2^63 - 1)",
              one.size() == 1 and one[0].ticks == (~0ULL >> 1) and one[0].mask == 1, 1);
        int bad = 0;
        for (const char* s : {"", "1000,3", "1000,256,0", "1000,1,1,1", "x,1,1", "1000,-1,0", "1000 1",
                              "184467440737095516160,1,1", "9223372036854775808,1,1", "18446744073709551615 1 0"}) {
            try {
                o::parse_events(s);
            } catch (const std::invalid_argument&) {
                bad++;
            }
        }
        check("out: 10 malformed event lists refused (a 21-digit tick, T >= 2^63)", bad, 10);
        o::queued q;
        check("out: parse at reply", o::parse_queued("queued=1 free=511", q) and q.queued == 1 and q.free == 511
                                         and q.n == -1, 1);
        check("out: parse seq reply", o::parse_queued("n=50 queued=51 free=461", q) and q.n == 50 and q.free == 461,
              1);
        check("out: parse a ';' reply too", o::parse_queued("n=2;queued=4;free=508", q) and q.queued == 4, 1);
        check("out: a reply without queued= refused", o::parse_queued("n=2", q), 0);
        o::status st;
        const std::string body = "n=8;levels=3;oe=5;pins=1;queued=2;free=510;depth=512;executed=7;late=1;"
                                 "late_flag=1;seq_err=0;full=0;flushed=4;pushed=13;last=123456;d_out_beats=2;"
                                 "beat_ticks=4;latency_ticks=8;mode=drop;revision=1;epoch=258;keep=0";
        check("out: parse status", o::parse_status(body, st), 1);
        check("out: status n / levels / oe / pins", st.n == 8 and st.levels == 3 and st.oe == 5 and st.pins == 1, 1);
        check("out: status queue", st.queued == 2 and st.free == 510 and st.depth == 512, 1);
        check("out: status counters", st.executed == 7 and st.late == 1 and st.late_flag and st.flushed == 4
                                          and st.pushed == 13 and st.last == 123456, 1);
        check("out: status latency", st.d_out_beats == 2 and st.beat_ticks == 4 and st.latency_ticks == 8, 1);
        check("out: status mode", st.mode == "drop", 1);
        o::status none;
        check("out: parse status, no outputs",
              o::parse_status("n=0;note=no TTL outputs on this board (rfsoc4x2: TTL_OUT_N 0)", none), 1);
        check("out: no outputs: n 0 and the note",
              none.n == 0 and none.note == "no TTL outputs on this board (rfsoc4x2: TTL_OUT_N 0)", 1);
        check("out: a status without n= refused", o::parse_status("levels=1", none), 0);
        check("out: beat of 1003 (4-tick beat)", o::beat_of(1003, 4), 1000);
    }
    std::printf(failures ? "TTL_CHECK FAIL %d\n" : "TTL_CHECK PASS\n", failures);
    return failures;
}
