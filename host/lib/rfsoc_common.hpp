//
// uhd_rfsoc -- UHD out-of-tree device module for RFSoC boards (uhd-rfsoc).
// Shared declarations: constants, control client, network helpers and the
// device state that streamers share with the device.
//
// The wire contract is the Protocol section of ../../AGENTS.md. Keep the constants below in sync.
//
#pragma once

#include <uhd/exception.hpp>
#include <uhd/types/device_addr.hpp>
#include <uhd/types/sensors.hpp>
#include <uhd/utils/log.hpp>
#include <atomic>
#include <cstdint>
#include <memory>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <vector>

#define ZLOG_TRACE(msg) UHD_LOG_TRACE("RFSOC", msg)
#define ZLOG_DEBUG(msg) UHD_LOG_DEBUG("RFSOC", msg)
#define ZLOG_INFO(msg) UHD_LOG_INFO("RFSOC", msg)
#define ZLOG_WARN(msg) UHD_LOG_WARNING("RFSOC", msg)

namespace rfsoc {

// ---- Protocol constants -------------------------------------------------------------
constexpr uint16_t kDiscPort       = 49700; // §2
constexpr uint16_t kCtrlPort       = 49710; // §3
constexpr uint16_t kRecvPortBase   = 49810; // §1, host data UDP port base
constexpr uint16_t kTxPort         = 49900; // §6, FPGA TX sample port
constexpr uint16_t kAsyncOffset    = 16;    // §7, async_port = port_base + 16
constexpr uint32_t kRxSidBase      = 0x5A160000u; // §4
constexpr uint32_t kTxSidBase      = 0x5A170000u; // §6
constexpr uint32_t kAsyncMagic     = 0x5A17A5C0u; // §7
constexpr size_t kDefaultSpp       = 2048;
constexpr size_t kSampQuantum      = 16; // §4/§6/§9: FPGA works in 16-slot units
constexpr size_t kBeatSamps        = 4;  // one 128-bit ADC beat (slots)
constexpr size_t kTxMaxSpp         = 2048; // §6 (slots)
constexpr size_t kMaxChans         = 16; // §9: N = 1, 2, 4, 8, 16
constexpr size_t kHdrBytes         = 16; // 4-word header, §4/§6
constexpr const char* kDiscRequest     = "UHD-RFSOC-DISC?";
constexpr const char* kDiscReplyPrefix = "UHD-RFSOC-DISC ";

// ---- string helpers -------------------------------------------------------
std::vector<std::string> split(const std::string& s, char sep, bool keep_empty = true);
std::string trim(const std::string& s);
double parse_double(const std::string& s, const std::string& what);
long long parse_ll(const std::string& s, const std::string& what);
std::string fmt_double(double v); // "%.17g"
//! Packets per application buffer (device/stream arg spb_pkts=): a number
//! (1..64) is taken as it is; "auto" (the default) sizes get_max_num_samps()
//! to about kAutoBufUs of samples at `rate` (per channel) and N channels,
//! 1..32 packets of spp slots. One fixed 32 was 1.07 ms at 61.44 MS/s: a
//! split-8 gNB (OCUDU / srsRAN Project) reads RX in blocks of that size and
//! may run TX only 1 ms ahead of the last RX block, so it underflowed
//! continuously; at the high rates auto still gives 32.
constexpr double kAutoBufUs = 250.0;
size_t buf_pkts_from_arg(const std::string& arg, double rate, size_t nchan, size_t spp);
//! "k=v;k=v" -> device_addr_t (Protocol §2/§3)
uhd::device_addr_t parse_kv(const std::string& s);
//! the board's name for people, from discovery / `info` product= ("zcu216"
//! -> "ZCU216"); an unknown product is shown as it is
std::string board_display_name(const std::string& product);
//! CPU list "2-5", "2:3:4:5", "2;3", "2 3" (or "2,3" where UHD's arg parser
//! does not split on commas); uhd::value_error naming `what` otherwise
std::vector<unsigned> parse_cpus(const std::string& s, const std::string& what);

// ---- control client (Protocol §3) -----------------------------------------
class ctrl_client
{
public:
    using sptr = std::shared_ptr<ctrl_client>;
    ctrl_client(const std::string& host, uint16_t port, double timeout_s);
    ~ctrl_client();

    //! Send one request line; returns the text after "OK" (leading space
    //! stripped). Throws uhd::runtime_error on "ERR ..." and uhd::io_error on
    //! a broken connection or timeout. Thread-safe.
    //! timeout_s < 0: the client's default (ctrl_timeout).
    //! idle: called over and over while waiting (the wait spins then); what
    //! the calling thread must keep doing meanwhile. It must not throw.
    using idle_fn = std::function<void()>;
    std::string call(
        const std::string& line, double timeout_s = -1.0, const idle_fn& idle = idle_fn());
    std::vector<std::string> call_tokens(
        const std::string& line, double timeout_s = -1.0, const idle_fn& idle = idle_fn());
    double call_double(const std::string& line, double timeout_s = -1.0);

private:
    std::string _read_line(const std::string& cmd, double timeout_s, const idle_fn& idle);
    //! UHD_RFSOC_CTRL_TRACE=1: every request timed (incl. the wait for the
    //! connection's mutex), a log line for each one slower than 5 ms with the
    //! calling thread's name, and per command the count, total and maximum at
    //! destruction -- what the application blocks on in the daemon (a USRP
    //! answers the same calls from registers in microseconds)
    bool _trace = false;
    struct cmd_stat
    {
        uint64_t n = 0;
        double total_ms = 0, max_ms = 0;
    };
    std::map<std::string, cmd_stat> _tstats;
    std::mutex _tmutex;
    std::mutex _mutex;
    int _fd = -1;
    std::string _rx;
    double _timeout;
    bool _broken = false;
};

// ---- network helpers ------------------------------------------------------
//! Protocol §2 discovery. Broadcast on all IPv4 interfaces, or unicast to
//! hint["addr"]. Waits at most timeout_s.
uhd::device_addrs_t discover(const uhd::device_addr_t& hint, double timeout_s);

struct local_iface
{
    std::string name, ip, mac;
};
//! The local interface/IP the kernel would use to reach dest_ip.
local_iface iface_for_route(const std::string& dest_ip);
//! The interface that owns local IPv4 address ip (MAC via SIOCGIFHWADDR).
local_iface iface_for_ip(const std::string& ip);
//! Resolve a host name / dotted quad to a dotted quad (IPv4 only).
std::string resolve_ipv4(const std::string& host);

namespace dpdk {
class port; // rfsoc_dpdk.hpp: the DPDK data plane
}
class worker_pool; // rfsoc_pool.hpp

//! slots per second of fn(), which converts `slots` of them, in this thread
double measure_rate(double slots, const std::function<void()>& fn);

// ---- state shared by device and streamers ---------------------------------
//! Streamers keep a shared_ptr to this, so they stay valid even if the user
//! drops the device before the streamer.
struct dev_state
{
    ctrl_client::sptr ctrl;
    uhd::device_addr_t args; // merged device args
    std::string data_ip;     // FPGA data IP (discovery data_ip=)
    std::string data_mac;    // FPGA data MAC (info data_mac=, may be empty)
    //! the DPDK port that carries every sample packet (opened at make())
    std::shared_ptr<dpdk::port> dpdk;
    //! worker threads for recv()/send() conversion (device arg rx_workers;
    //! null = everything in the application thread)
    std::shared_ptr<worker_pool> pool;
    //! send()'s own pool (tx_workers=, tx_worker_cpus=): a busy pool runs a
    //! second caller inline, so RX and TX at once need one each
    std::shared_ptr<worker_pool> tx_pool;
    worker_pool* txp() const
    {
        return tx_pool ? tx_pool.get() : pool.get();
    }
    //! a recv()/send() call with at least this many wire slots of work is
    //! split across the pool (device arg par_min_slots)
    size_t par_min_slots = 16384;
    //! rx_workers=auto: each streamer sets how many workers of its pool take
    //! part, from its rate and the speed of its own kernel on this CPU
    bool auto_workers      = false;
    double worker_headroom = 2.0; // worker_headroom=
    void size_pool(worker_pool& p, const char* dir, double slots_per_s, double kernel_slots_per_s);
    std::string serial;
    //! ticks per second of the LOADED build (Protocol §4/§8: info tick_rate=,
    //! also the 2nd token of the set_channels / set_rx_rate replies); a rate
    //! change within one N can change it
    std::atomic<double> tick_rate{0.0};
    //! Protocol §9: N, the channels interleaved in the ONE stream per
    //! direction (slot i of a packet = channel i % N, sample i / N). One tick
    //! is one slot time for N > 1; num_rx == num_tx == nchan.
    size_t nchan  = 1;
    size_t num_rx = 1, num_tx = 1;
    size_t default_spp = kDefaultSpp; // info spp=: slots of sc16 (8192-byte payload)
    size_t mtu = 9000;
    //! Protocol §9: slots per fabric beat of the loaded build (info
    //! beat_slots=; a daemon without the key: max(4, N)); a timed start
    //! begins on the beat containing the requested tick
    std::atomic<size_t> beat_slots_info{0};
    //! §11: the loaded build has the TX beamformer (info bf=1)
    std::atomic<bool> bf{false};
    //! §11: the loaded build has the RX beamformer (info rbf=1; a daemon or
    //! bitstream from before it: no key / rbf=0)
    std::atomic<bool> rbf{false};
    //! the stream format declared with set_rx_rate (§3 otw=): device arg
    //! otw=, then the format of the latest streamer; empty = say nothing
    void set_cur_otw(const std::string& f);
    std::string cur_otw();
    //! Protocol §10: OTW formats the daemon offers for the loaded build per
    //! direction (info rx_otw_formats= / tx_otw_formats=, else otw_formats=);
    //! a daemon without the keys offers only sc16
    std::vector<std::string> otw_offered(bool rx);
    //! take tick_rate, beat_slots, spp, mtu, the converter rates, the otw
    //! lists, bf and rbf from `info`
    void apply_info(const uhd::device_addr_t& info);
    //! re-read `info` (after the daemon reloaded the FPGA)
    void refresh_info();
    std::vector<std::unique_ptr<std::atomic<double>>> rx_rate, tx_rate;
    //! Protocol §8: a rate change retunes the loaded template (~1-1.5 s) or
    //! reloads the FPGA (tens of seconds)
    double rate_timeout = 120.0;
    //! Incremented whenever a rate change retuned or reloaded the FPGA. Either
    //! stopped all streaming and gave the TX path a new consumed-word baseline,
    //! so streamers compare this with the value they set up under.
    std::atomic<uint64_t> fpga_generation{0};

    //! set_rx_rate/set_tx_rate (the same operation: RX and TX share one
    //! converter factor), then re-read both directions into the caches.
    double set_rate(bool rx, size_t ch, double rate);
    //! re-read the (common) RX and TX rate into every channel's cache
    void refresh_rates();
    //! Protocol §3: the tuning range, 0 .. the converters' analog bandwidth
    //! (the same for every channel); set_rate() re-reads it after a reload.
    std::atomic<double> rx_freq_start{0.0}, rx_freq_stop{0.0};
    std::atomic<double> tx_freq_start{0.0}, tx_freq_stop{0.0};
    void refresh_freq_ranges();
    //! Protocol §3: fs of the loaded build's converters (info adc_rate= /
    //! dac_rate=; 0 = unknown), whose first Nyquist zone is 0 .. fs/2. A
    //! rate change can load a build of another fs (§8a): apply_info() takes it.
    std::atomic<double> adc_rate{0.0}, dac_rate{0.0};
    //! Nyquist zone (1..) of carrier `hz` on the RX or TX converters; 1 while
    //! fs is unknown
    int nyquist_zone(bool rx, double hz) const;

    double get_rx_rate(size_t ch) const
    {
        return rx_rate.at(ch)->load();
    }
    double get_tx_rate(size_t ch) const
    {
        return tx_rate.at(ch)->load();
    }
    //! ticks per (per-channel) sample at the current rate: tick_rate / rate
    //! (= N: one tick per slot on every build, Protocol §4/§9)
    uint64_t ticks_per_sample(double rate) const;
    //! ticks per wire slot: ticks_per_sample / N (1 for every N > 1 build)
    uint64_t ticks_per_slot(double rate) const
    {
        const uint64_t t = ticks_per_sample(rate) / nchan;
        return t ? t : 1;
    }
    //! slots per fabric beat (§9): info beat_slots=, else max(4, N) (the
    //! builds from before the key)
    size_t beat_slots() const
    {
        const size_t b = beat_slots_info.load();
        return b ? b : (nchan > kBeatSamps ? nchan : kBeatSamps);
    }

    //! host-side data-plane endpoint: resolved once, shared by rx and tx
    local_iface host_data_iface();

private:
    std::mutex _info_mutex; // the otw lists and cur_otw
    std::vector<std::string> _otw_rx{"sc16"}, _otw_tx{"sc16"};
    std::string _cur_otw;
    std::mutex _iface_mutex;
    bool _iface_valid = false;
    local_iface _iface;
};

} // namespace rfsoc
