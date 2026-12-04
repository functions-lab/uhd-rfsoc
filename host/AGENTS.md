# AGENTS.md — host (the PC side)

Read `../AGENTS.md` first (repository rules and the Protocol, the contract
this module implements). `README.md` is the user's guide: setup, build, run.
This file is the reference for contributors: rules, the data plane, every
device argument, how UHD calls map to the Protocol, tests and limitations.

## Rules for this directory
- Builds against UHD 4.6 only (the submodule `uhd` pins the source,
  `CMakeLists.txt` refuses another version) and needs DPDK, on x86_64 or
  aarch64.
- DPDK is the only sample transport; every application that opens the
  device runs as root (`sudo`, or `tools/uhd-rfsoc`).
- The module derives its CPU layout from the topology (`dpdk::default_layout`
  in `lib/rfsoc_dpdk.cpp`). Never hard-code CPU numbers, interface names or
  addresses for one machine; a measured fact names the CPU class it holds for.
- The SIMD kernels and the scalar loops must give the same bits: after a
  change to `lib/rfsoc_kernels.*` run `build/rfsoc_kernel_check` (exit
  status 0), on x86 and aarch64 when possible (the output digests must match).
- A change to the wire or control behaviour is a change to the Protocol
  section of `../AGENTS.md`: update it together with `../rfsoc/server`.
- `benchmark/` holds the board tests (`oracle.sh` decides whether a change
  works); `tools/` holds what users run. No results or logs in the repository.

## Map

| where | what |
|---|---|
| `CMakeLists.txt` | the MODULE library (needs pkg-config `libdpdk`), the no-board tools, `cmake --install` into UHD's module directory plus the wrapper |
| `lib/` | the module (`lib/README.md`: per-file map and how a stream flows) |
| `tools/` | wrapper, no-board checks, Python helpers (`tools/README.md`) |
| `setup_cx5.sh`, `setup_dpdk.sh` | one-time host setup; their headers say why each setting |
| `benchmark/` | board tests (`benchmark/README.md`, `benchmark/AGENTS.md`) |
| `gnuradio/` | flowgraphs (`gnuradio/README.md`) |

## Build pitfalls

**A stray UHD in /usr/local breaks the module silently.** `UHDConfig.cmake`
searches `/usr/local` and pkg-config first, and GCC searches
`/usr/local/include` before `/usr/include` even with `-I/usr/include`. A
module linked against a source-built libuhd (4.7, say) pulls a second libuhd
into a 4.6 process, registers itself in the wrong library, and `type=rfsoc`
is never found. `CMakeLists.txt` therefore pins the library to
`${UHD_ROOT}/lib/<multiarch>` (default `UHD_ROOT=/usr`), puts the headers
behind a private include shim, and fails if what it found is not 4.6.
`ldd build/libuhd_rfsoc.so | grep uhd` must show `libuhd.so.4.6.0`.

**Module path.** UHD `dlopen()`s every file under `<libdir>/uhd/modules` and
every entry of `UHD_MODULE_PATH` (colon-separated, files or directories,
searched recursively). Point `UHD_MODULE_PATH` at a **file**, never at the
build directory (UHD would try to dlopen every CMake file in it), and never
at a second copy while the module is installed: two copies in one process
register `type=rfsoc` twice. An uninstalled build:
`UHD_RFSOC_MODULE=$PWD/build/libuhd_rfsoc.so uhd-rfsoc ...` with nothing
installed.

**CI** (`../.github/workflows/ci.yml`) builds on x86_64 and aarch64, loads
the module with ctypes, runs `uhd_find_devices` with it, runs
`rfsoc_kernel_check`, compiles the Python and shell sources and every
flowgraph. Keep those steps passing locally before a push.

## Running and CPU placement

Any stock UHD application, as root (DPDK needs CAP_NET_ADMIN, CAP_NET_RAW,
CAP_IPC_LOCK and hugepages; the module checks at `make()`).
`uhd_find_devices` needs no root: discovery and control use kernel sockets,
and `find()` does not open the data plane.

**CPU placement.** At `make()` the module pins the thread that opened the
device -- and so every thread it starts afterwards (GNU Radio's block
threads, an application's RX/TX threads) -- to the CPUs that no DPDK lcore
and no conversion worker uses, nor their hyperthread siblings: an
application thread that shares a CPU with a polling lcore starves it. An
affinity already narrower than the online CPUs (`taskset`) is kept; device
arg `app_cpus=<list>` sets it, `app_cpus=all` leaves it alone. Threads the
application started before `make()` keep their affinity. The layout itself:
[Core layout](#core-layout).

`tools/uhd-rfsoc <app> [args]` runs an application with `sudo -E`,
`UHD_MODULE_PATH` = the installed module (or `$UHD_RFSOC_MODULE`) and bare UHD
example names resolved in `/usr/libexec/uhd/examples`; the board tests use
it. When the lcores or workers are moved with device args, its
`UHD_RFSOC_APP_CPUS` / `UHD_RFSOC_LCORE_CPUS` / `UHD_RFSOC_WORKER_CPUS` /
`UHD_RFSOC_RX_WORKERS` tell it where, and it pins the application to what they
leave free (with the module's default layout it pins nothing: the module
does).

`channels=N` (device arg) picks the bitstream; within one N the rate is a
`set_rx_rate` / `set_tx_rate`, served from the installed builds' rates
(Protocol §8; the host side: [Rate](#how-uhd-calls-map-to-the-protocol)).

## Data plane (DPDK)

* **Bifurcated, isolated mlx5.** The port is put in `rte_flow` isolated mode
  before it is configured, so DPDK sees only what its flow rules match:
  IPv4/UDP to `<host ip>:recv_port+k` goes to RX queue k (k < nports), and UDP
  to the status port (`async_port`, default `recv_port+16`, Protocol §7: TX
  status and TTL status packets) to one more queue, queue `nports` (the
  *status queue*, 4096 descriptors, exactly one poller at a time: the TX
  lcore, or on a TTL build the device's status thread). ARP,
  ICMP and everything else stay with the kernel netdev, so the ARP probe and the
  neighbour table work as on a plain NIC. A non-isolated DPDK app (plain
  `dpdk-testpmd`) on the same port would steal *all* traffic from the kernel,
  ARP included, until it exits.
* **RX.** One polling lcore per queue (or several queues per lcore when nports
  exceeds the cores) runs `rte_eth_rx_burst`, checks Eth/IPv4/UDP (our IP, the
  queue's port, no fragments), and hands the packet to that queue's SPSC ring
  (zero-copy by default: the ring slot points into the mbuf; `rx_zero_copy=0`
  copies the payload). `recv()` then *plans* (TSF merge, reorder, gap detection `O`,
  trimming -- all in one place, the application thread) the packet stretches
  that cover the request, and *converts* them: one fused kernel per stretch
  de-interleaves the requested channels and converts the format straight into
  the application's buffers ([Conversion](#conversion-kernels-and-worker-pool)).
  A call worth at least `par_min_slots` wire slots is cut into disjoint output
  ranges that the worker pool and the application thread convert in parallel.
  Ring slots stay owned by `recv()` (a private read cursor runs ahead of the
  published one) until their stretch is converted; planning converts what it
  has whenever the next packet has not arrived, so conversion overlaps the
  wait. When a ring is full the lcore stops polling that queue, so a slow
  application loses packets in the NIC (counted as `imissed`, reported as
  `O`). `num_recv_frames` (default 4096 per port: ~13 ms of a 1ch 1250 MS/s
  sc16 stream over the default 2 ports) is that ring. After an overflow the
  lcores discard until every ring has drained to `rx_overflow_resume` of its
  capacity (1/16: ~2 MB), so `recv()` resumes on buffers still in L3 instead of
  ~16 MB behind on cold ones.
* **TX.** The TX streamer builds each VRT packet directly in an mbuf: the
  header while planning the batch, the payload (interleave + conversion, one
  fused kernel, on the pool when the batch is worth `par_min_slots`) just
  before the batch of up to 32 goes out. `send()` prepends Ethernet/IPv4
  (checksum)/UDP headers (source port: an ephemeral port reserved by a bound
  kernel socket) and hands the batch through an SPSC ring to the TX lcore,
  which calls `rte_eth_tx_burst`.
* **TX status / credit (Protocol §7) through DPDK.** The TX lcore also polls
  the status queue between bursts. For every status packet it extends the
  FPGA's 32-bit consumed-word count (baseline from `stream_setup_tx`, wrap
  handled, stale reports ignored) into the atomic counter the sender reads,
  sets the burst-ACK flag and pushes events (`U`, `S`, `L`, ACK) into a
  lock-free ring for `recv_async_msg()` -- no kernel socket, no interrupt, no
  thread wake-up between the NIC and the credit. `send()` waits for credit by
  spinning on that counter (`pause` for `tx_spin_us`, then `sched_yield` up to
  `tx_yield_us`, then 20 us naps for long waits such as a timed start far
  ahead); during a wait longer than 200 us it also hands the worker pool a
  no-op every 100 us (`tx_keep_warm`), so the workers are still spinning when
  the credit returns. (Through a kernel socket and an async thread the
  status delivery gaps reached a large fraction of what the FPGA buffer
  covers, and full-rate TX underflowed.) The TX lcore never sleeps while
  packets or status flow; after 50 ms of neither it naps 20 us per round.
* **TX credit gate (host queue).** The TX lcore releases packets to the NIC
  only while the FPGA has room for them (in-flight words <= `tx_buf_words`,
  in-flight packets <= `tx_max_pkts`, counted from the consumed count it
  extends itself) and holds the rest in order in a FIFO; `send()` may queue
  up to `tx_host_queue_us` beyond the FPGA's credit. So an application that
  runs ahead (a 5G stack sending each slot a few ms early from an in-order
  worker chain) is not held in `send()` while the FPGA is full, which held
  its RX too. The `DPDK TX closed` line reports the gate's holds.
* **Lifecycle.** The EAL is initialised once per process, at the first device
  `make()` (`rte_eal_init` cannot run twice). The port is configured
  (isolated, `nports` RX queues) and started in `make()` too, with no flow
  rules yet, so nothing reaches it: starting takes 0.1 s to seconds, which
  must not eat into the lead time of a timed command scheduled after
  `set_time_now()` (tx_timed_samples). `make()` then waits up to 3 s for the
  port's link (warning if it stays down): frames sent before it is up are
  lost. A streamer adds its flows and launches its lcores; the port is
  stopped (flows removed, queues idle) when the device is destroyed, and a
  later open in the same process (e.g. a second `MultiUSRP`) restarts it. A
  stream arg `nports` above the device arg restarts the port once. At process
  exit the port is closed and `rte_eal_cleanup()` runs, unless a streamer was
  never destroyed. lcores sleep 20 us after ~1-2 ms of empty polls, so an idle
  streamer does not burn cores.
* **EAL arguments.** Default: `-a <dpdk_port> --file-prefix uhd_rfsoc --in-memory
  --no-telemetry -l <main>,<rx cores>,<tx core> --main-lcore <main>`.
  `--in-memory` leaves no files in `/dev/hugepages` and needs no shared config,
  so it does not collide with another DPDK process. `dpdk_eal=` or the
  environment variable `UHD_RFSOC_DPDK_EAL` replace everything but `-l`, which is
  appended unless given.
* **Errors are raised at `make()`:** not root, no free hugepages, EAL failure,
  port not found or busy (with a hint about another DPDK application on the
  port), bad core lists, a loopback data IP. Flow rule failures are raised
  when the streamer is created.
* **fork().** The EAL loads every PMD in its plugin directory, and
  `librte_net_mlx4`'s constructor calls `ibv_fork_init()` unconditionally. That
  turns on rdma-core's fork protection: every buffer rdma-core or the mlx5 PMD
  registers is then `madvise(MADV_DONTFORK)`ed page by page, including ordinary
  malloc heap pages that also hold application data. A child created with
  `fork()` lacks those pages and segfaults on its first touch before `exec()`.
  Stock `rx_samples_to_file` shows it as **"Error: stod"**: its disk pre-test
  forks `dd` through boost::process, the child dies of SIGSEGV, `dd` prints
  nothing, and `std::stod("")` throws. Recent kernels copy DMA-pinned pages
  at fork (rdma-core reports `IBV_FORK_UNNEEDED`), so the protection buys
  nothing there: before `rte_eal_init` the module calls
  `ibv_dofork_range(p, 0)`, which makes the later `ibv_fork_init()` a no-op
  (rdma-core's "too late" rule). The process then has no `VM_DONTCOPY`
  regions and `rx_samples_to_file` completes. On a kernel without
  copy-on-fork the protection is left on and a warning says so.

### Core layout

Default, from the CPU topology (`dpdk::default_layout`; physical cores C0,
C1, ... = hyperthread sibling groups, ordered by their lowest CPU): C0 = the
EAL main lcore and the application (the main lcore IS the application
thread, idle as an lcore after `rte_eal_init`), C1 = the RX lcore (its first
thread) and the TX lcore + status queue (its sibling; C2 without SMT), one
conversion worker on every other core. Example, a 6-core / 12-thread x86
host where CPU c and c+6 are siblings: app 0,6, RX lcore 1, TX lcore 7,
workers 2,3,4,5. At 100GbE rates `recv()`/`send()` are bound by the workers'
memory traffic (one DIMM channel: ~22-27 GB/s in all), so the workers get
every core but the first two (on that host 4 workers instead of 3 gained
~1 GB/s of sc12 RX). On heterogeneous (big.LITTLE) CPUs the cores are
ordered by `/sys/devices/system/cpu/cpu*/cpu_capacity`, fast ones first (CPU
order kept within a class): the application, the lcores and the workers get
fast cores only (within 90 % of the highest capacity; the application one
more when C0 has no SMT sibling), and the little cores stay with the system.
Change with `dpdk_rx_cores=`, `dpdk_tx_core=`, `dpdk_main_core=`,
`rx_workers=`, `worker_cpus=` (and the wrapper's `UHD_RFSOC_*` variables).

Two memory-locality settings belong to the layout: the mbuf pools are LIFO
(`dpdk_*_pool_ops=stack`) and the RX descriptor rings are short (`dpdk_rxd`),
so a buffer is reused while it is still in L3 -- see both device args.

### Full-rate operation

* **sc8 at the top rates** (the 4 / 8 / 16-channel templates at 1250 / 625 /
  312.5 MS/s: 5.0 GS/s each way, `otw=sc8`): use cpu sc8 (sc16 on the host
  doubles the memory traffic) and the duplex layout below.
* **Where a 6-core host stops** (6 cores / 12 threads, one DIMM channel,
  the duplex layout below; strict 20 s runs of `benchmark/bench_strict.sh`,
  both boards, every fs). One direction at a time is clean at every top
  rate, apart from 16-channel sc12 RX at 96 Gb/s (85.7 % of the samples).
  Full duplex reaches the host's limit at about 80 Gb/s each way, sc8 and
  sc12 before sc16. Clean runs at 77-80 Gb/s each way: sc16 47 / 54,
  1-channel fc32 18 / 18, 2-channel fc32 3 / 12, sc8 14 / 33, sc12 13 / 33;
  sc12 at 92-96 Gb/s (8 and 16 channels) 0 / 18. One or two rate steps down
  (51-64 Gb/s) every case ran clean except 2-channel fc32 at 500 MS/s
  (4 / 6) and the RFSoC 4x2's 1ch 2500 MS/s sc12 (2 / 3). In every run that
  lost data `recv()` was converting 65-92 % of the time and waited for data
  at most 2.5 % (clean runs can wait as little, so the wait share does not
  predict a failure): the RX path had no headroom. sc8 and sc12 carry more
  samples per byte, so at the same Gb/s the host de-interleaves (and
  unpacks) more of them. In this layout the RX workers share physical cores
  with the DPDK RX lcore and the TX workers with the TX lcore; a host with
  enough physical cores that they do not share should go further. RX ring
  2048 / 4096 frames, deep C-states off and `tx_warmup=0` were tried at
  96 Gb/s without making it clean. Such losses are host-side: the module's
  "DPDK RX closed" line counts them as overflow discards (packets the NIC
  delivered, dropped once the rings were full), and the FPGA streamer's
  overflow count stays 0.
* **Python at line rate** (UHD's benchmark_rate.py, 1ch at full rate,
  duplex): keep spb_pkts at 32 and give the RX ring more than the ~30 ms
  that `get_tx_stream()` holds the GIL while the example's RX thread already
  streams (`num_recv_frames=32768`): then RX loses nothing. TX still sees an
  occasional underrun (about one per few seconds): the Python TX thread now
  and then pauses longer than the ~0.9 ms the 4 MiB FPGA buffer holds at
  4.8 GB/s. The C++ examples at the same rate and layout are clean.
* **CPU isolation**: `sudo tools/isolate_cpus.sh apply <housekeeping CPUs>`
  (runtime only; `restore` undoes it) moves every other task, the unbound
  kernel workers and the movable IRQs to the CPUs the layout leaves free.
  Without it background daemons, the desktop, kworkers and periodic jobs
  (fstrim) run on the module's CPUs thousands of times per run and preempt
  each DPDK lcore tens of times; a preemption the buffers do not cover loses
  data in both directions at once.
* **Full-rate duplex** (RX and TX at once near the link rate). The
  one-direction defaults overload the cores; split them and shrink every
  in-flight footprint so both directions stay in L3. The CPU numbers below
  are for a 6-core / 12-thread host with one DIMM channel, CPU c and c+6
  siblings -- adapt them to yours:
  `UHD_RFSOC_APP_CPUS=0,1,6,7` (the app's RX and TX threads get two cores) and
  `rx_workers=2,worker_cpus=2:3,tx_workers=3,tx_worker_cpus=4:5:11,`
  `dpdk_rx_cores=8,dpdk_tx_core=10,dpdk_rxd=128,tx_max_pkts=256,`
  `num_recv_frames=1024` (a 1024-packet RX ring keeps even a stalled backlog
  near L3; at 4096 a stall left RX behind on cold buffers), housekeeping CPU
  9. With the default dpdk_rxd (512/queue) or both pools on the same 4 cores
  RX falls to about half the rate. Use it with `isolate_cpus.sh apply 9` and
  governor `performance`; it is what `benchmark/oracle.sh` runs (its
  `LAYOUT` / `APP_CPUS` / `HK_CPUS` defaults). Keep the PC otherwise idle for
  the cases near the link rate: the FPGA's 4 MiB TX buffer covers 0.35 ms of
  host stall at 97 % of the link.

## Device arguments

| arg | default | meaning |
|---|---|---|
| `type` | | `rfsoc` (any board this module serves). The names from before the rename still work: `zcu216` (any board) and `rfsoc4x2` (RFSoC 4x2 boards only); a device is reported with the type it was asked for. With any other `type` the module returns nothing without touching the network. |
| `addr` | broadcast | board management IP (control). Without it, discovery broadcasts on every IPv4 interface for 150 ms (`find_timeout=`) and each board answers with the address it was reached on. If UDP discovery is filtered, `type=rfsoc,addr=` falls back to `info` over TCP. |
| `serial`, `name`, `product` | | filter discovery results (`product=zcu216` or `rfsoc4x2`: the board kind) |
| `channels` | 1 | the build to use: N = 1, 2, 4, 8 or 16 channels in one stream (Protocol §9). Sent as `set_channels N` right after `claim`; the daemon loads that N's default build -- the fastest whose sc16 stream fits the link: 1250 MS/s at 1-2 channels, 625 / 312.5 / 156.25 MS/s at 4 / 8 / 16 -- if another is loaded (seconds, `rate_timeout`). A daemon that answers `ERR unknown command` is a 1-channel daemon: the module warns and uses N = 1. |
| `otw` | | the OTW format the application will stream in (§10), declared with every `set_rx_rate`/`set_tx_rate` (`otw=`, §3) so the daemon picks -- or refuses before reloading -- the build for it, and the default of a stream whose `otw_format` is empty. A rate is served by the highest build at or below it that carries the declared format. Needed for the sc8-only top rates: `channels=4,otw=sc8` and 1250 MS/s gives 1250 MS/s (sc8 only); without `otw=sc8` the same request gets 625 MS/s, the fastest sc16 rate. Once a streamer exists, its format is declared instead. |
| `ctrl_port`, `disc_port` | 49710, 49700 | |
| `ctrl_timeout` | 10 | seconds to wait for a control reply |
| `rate_timeout` | 120 | seconds to wait for a reply that may reload the FPGA |
| `data_ip` | from `info` | override the FPGA data IP (the board's `uhd_rfsoc.conf` sets the real one; no built-in default: a daemon reporting none is an error) |
| `host_data_ip` | auto | local IP for the data plane. Default: the source address the kernel routes to `data_ip` (UDP `connect()` + `getsockname()`); pass it when the module logs another interface. |
| `host_data_mac` | auto | default: `SIOCGIFHWADDR` of the interface that owns `host_data_ip` |
| `recv_port` | 49810 | RX UDP port base: ports `recv_port + k`, k < nports (one stream for all channels) |
| `nports` | 2 | RX UDP ports = DPDK RX queues (<= 16), round-robin from the FPGA; queue k is polled by RX lcore k mod (number of RX cores). 2 carried 96 Gb/s on one RX lcore (8-channel sc12 RX, one direction, with the full-rate layout). |
| `spp` | `info spp` (2048) | **slots** per RX packet (= samples at N = 1), multiple of 16 and N, limited by `mtu` |
| `spb_pkts` | auto | packets per application buffer: `get_max_num_samps()` = spb_pkts x spp / N (RX and TX), 1..64. `auto`: about 250 us of samples at the stream's rate, 1..32 packets (32 from ~262 MS/s of 1ch sc16 up, 7 at 61.44 MS/s, 15 at 122.88 MS/s). A fixed 32 was 1.07 ms at 61.44 MS/s: a split-8 gNB reads RX in blocks of `get_max_num_samps()` and runs TX at most 1 ms ahead of the last RX block, so it underflowed ~68 times/s. At N = 1 a packet is 1.6 us at 1.25 GS/s: the Python bindings make ~50k calls/s, so benchmark_rate.py received 7.7 % at 1 packet per call, 28 % at 4, ~100 % at 32. UHD's rx_samples_to_udp sends each such buffer as one datagram: give it `spb_pkts=` so spb_pkts x spp / N x 8 bytes (fc32) stays under 65507 (3 at N = 1, 7 at N = 2, 15 at N = 4). At N > 1 one packet holds only spp / N samples per channel, so UHD apps that size their buffers by `get_max_num_samps()` would otherwise call `recv()`/`send()` for every fraction of a microsecond |
| `pps_emulation` | 1 | there is no PPS input (sensor `pps_present` = false). 1: `set_time_next_pps(t)` makes the device time read t at its next whole second (a timed `set_time`, Protocol §3c) and returns at once, `get_time_last_pps()` is the last whole second, and time source `external` is accepted as the emulated PPS (it stays `internal`). 0: those calls throw `no PPS input` |
| `ttl_status_nap_us` | 50 | the status thread's nap between polls of the status queue after `ttl_status_spin_us` without a packet (TTL builds; the latency of `host_ns` and of an event while no TX streamer runs: below) |
| `ttl_status_spin_us` | 1000 | ... how long it polls without a nap after a packet (events at >= 1 kHz keep it polling: a whole core; 0 = nap after every empty poll) |
| `num_recv_frames` | 4096 | packet slots per RX ring (one ring per port, 8.3 KB each) between the lcores and `recv()` |
| `rx_zero_copy` | 1 | RX ring slots point into the lcores' mbufs (the port's pool gets `num_recv_frames` more mbufs per queue); 0 = the lcore copies each payload into the ring |
| `rx_overflow_hyst` | 1 | after an overflow, discard until the rings drain to `rx_overflow_resume`; 0 = no discard phase |
| `rx_overflow_resume` | 0.0625 | after an overflow the lcores discard until every RX ring holds at most this fraction of `num_recv_frames` (256 of 4096, ~2 MB): recv() then resumes on buffers still in L3 |
| `reorder_ms` | 2 | nports>1: how long to wait for a missing TSF before declaring a gap |
| `pattern` | 0 | `1` = ask the FPGA for the section-5 test pattern instead of ADC samples |
| `tx_spp` | 2048 | slots per TX packet (multiple of 16 and N, <= 2048) |
| `tx_port` | 49900 | FPGA TX port |
| `async_port` | `recv_port+16` | the status port (§7): steered into the DPDK status queue, read by the TX lcore (and on a TTL build by the status thread). A device arg on a TTL build: the TTL status packets use it, from `make()` on, and a TX stream with another `async_port=` (stream arg) is refused while TTL is subscribed -- one async destination per device |
| `tx_spin_us`, `tx_yield_us` | 20, 2000 | credit wait in `send()`: spin (`pause`) this long, then `sched_yield` until `tx_yield_us`, then 20 us naps |
| `tx_max_pkts` | 2040 | TX packets allowed in flight (FPGA packet slots, §6) |
| `tx_host_queue_us` | 20000 | host queue beyond the FPGA's credit: `send()` may queue this much play-out (at most 2048 packets) more than the FPGA buffer holds; the TX lcore's credit gate releases it as the FPGA frees room ([Data plane](#data-plane-dpdk)), so an application that runs ahead is not held in `send()` while the FPGA is full. 0 = `send()` waits for FPGA credit itself |
| `tx_realign` | 1 | USRP semantics for timed bursts: a timed start the FPGA can no longer meet (within `tx_realign_margin_us` of the FPGA time, estimated from the last status packet) drops its samples that are already late and starts at the first one that is not -- a USRP drops a late burst, the FPGA would play it late, i.e. at the wrong time; after an FPGA underflow or late event inside a timed burst, the burst is closed and restarted on its own time grid (the next sample at its intended time). Counted in the `TX realign:` line at streamer destruction. 0 = play late samples late |
| `tx_realign_margin_us` | 300 | how far ahead of the estimated FPGA time a (re)started timed burst must begin |
| `tx_prefill` | auto | packets the TX lcore holds before releasing an untimed burst back to back (an untimed burst plays from its first packet, so this is its starting lead). `auto`: `tx_prefill_lead_us` of play-out at the current rate and wire format, at least 32, at most 3/4 of the FPGA credit, 256 and `tx_max_pkts` - 1. A number fixes it, 0 turns it off. A fixed 32 is only 27 us of 1ch fc32 at full rate: every such run underflowed once, right after them |
| `tx_prefill_lead_us` | 200 | play-out the auto prefill aims for |
| `tx_prefill_us` | 1000 | the hold is released after this long even if not full (counted as "released by timeout" in the DPDK TX close line) |
| `tx_warmup_rounds` | 4 | at stream creation, run the packing path this many times over scratch buffers (worker pool, kernels, assembly buffers at full size). 0 = off |
| `tx_keep_warm` | 1 | while send() waits more than 200 us for credit (the FPGA full ahead of a timed start), hand the pool a no-op every 100 us so its workers stay in their spin window; measured: the first packing after a ~250 ms wait took 4 ms and underflowed at 4 channels near the link rate. 0 = off |
| `tx_warmup` | 512 | zero-filled packets the TX lcore sends to UDP port 9 of the FPGA (which drops them) when the streamer is created, to warm the DPDK TX path; 0 = off |
| `tx_ignore_credit` | 0 | 1 = TX flow control off (measurement only: overruns the FPGA buffer) |
| `tx_drain_timeout` | 2.0 | on streamer destruction, wait this long for queued TX to play out |
| `tx_arp_prime` | 1 | before the first TX burst, send one byte to UDP port 9 of the FPGA so the kernel learns its MAC ([FPGA MAC](#tx-protocol-6-7)) |
| `data_mac` | learned | FPGA data MAC for DPDK TX (default: kernel neighbour table after the ARP probe, else `info data_mac=`; neither -> error) |
| `dpdk_port` | PCI of the data interface | EAL device of the 100G port (sysfs of the interface that routes to the FPGA; error if it has none), or a vdev name such as `net_tap0` |
| `dpdk_eal` | see [Data plane](#data-plane-dpdk) | EAL arguments, space-separated. UHD args cannot hold `,` or `=`: write `;` and `~` (or set `UHD_RFSOC_DPDK_EAL` in the environment, verbatim). Only the first open in a process initialises the EAL. |
| `dpdk_rx_cores` | first thread of C1 | CPUs of the RX lcores (`2-5` or `2:3:4:5`; not `,`) |
| `dpdk_tx_core` | second thread of C1 | CPU of the TX lcore |
| `dpdk_main_core` | first thread of C0 | EAL main lcore (the application thread's affinity is restored after `rte_eal_init`) |
| `dpdk_rxd`, `dpdk_txd` | RX: 1024 / RX queues (512 at nports=2), TX: 4096 | NIC descriptors per RX queue / of the TX queue. RX is kept short on purpose: the buffers the NIC fills must still be in L3 when it refills them (with the LIFO RX pool), or recv() reads them from DRAM and their dead dirty lines are written back -- 16ch sc16 RX at 12 GB/s passes strict with 2 x 512 and 2 x 256, falls to ~67 % with 2 x 1024 on a 15 MB L3. |
| `dpdk_tx_pool_ops`, `dpdk_rx_pool_ops` | `stack`, `stack` | DPDK mempool drivers of the TX / RX mbuf pools. TX `stack` (LIFO) reuses the most recently freed mbuf, still in L3: `send()` allocates from a non-lcore thread, so a ring hands it the coldest of ~12k mbufs and every packet write first reads its lines from DRAM -- on one DIMM channel sc16 TX at 12 GB/s went 54 % -> 100 %. RX `stack` with the short RX rings (`dpdk_rxd`) rewrites a just-consumed buffer while it is in L3 (either change alone leaves 16ch sc16 RX at ~65 %; together: strict PASS at 12 GB/s). `ring` = DPDK's default. |
| `rx_workers` | one per core from C2 on (fast cores only on big.LITTLE; 4 if lcores are given) | conversion worker threads for `recv()` and `send()` (one pool per device; 0 = everything in the application thread) |
| `worker_cpus` | first thread of C2, C3, ... | CPUs the workers are pinned to (`8-11`, `8:9:10:11`); with explicit lcores: the last `rx_workers` online CPUs that are neither lcores nor `dpdk_main_core` |
| `tx_workers`, `tx_worker_cpus` | as `rx_workers` / `worker_cpus` | send()'s own worker pool. `worker_pool::run()` executes a second concurrent caller inline, so simultaneous RX and TX need one pool each; split the cores for full-rate duplex. |
| `worker_spin_us` | 200 | a worker busy-waits this long after its last task before it sleeps (futex) |
| `par_min_slots` | 16384 | a `recv()` batch / `send()` batch worth at least this many wire slots (all channels) is split across the pool; below that the application thread converts alone (the dispatch costs ~0.1-0.2 us hot, a few us from sleep) |
| `app_cpus` | free cores | CPUs for the application thread that opens the device and the threads it starts afterwards. Default: the CPUs no DPDK lcore and no worker uses, nor their hyperthread siblings (fast cores only on big.LITTLE); an affinity already narrower than the online CPUs (taskset) is kept; `all` = leave it alone ([CPU placement](#running-and-cpu-placement)) |

`spp`, `nports`, `recv_port`, `pattern`, `reorder_ms`, `tx_spp` also work as
stream args (`stream_args.args`). The kernel-socket args of earlier versions
(`use_dpdk`, `recv_buff_size`, `send_buff_size`) are ignored with a warning.
`spp` / `tx_spp` count slots of the stream's OTW format; their defaults are an
8192-byte payload (sc16 2048, sc8 4096, sc12 2688, fc32 1024 slots).

Environment variables:

| variable | effect |
|---|---|
| `UHD_RFSOC_TX_STATS=1` | at TX streamer destruction, print where `send()`'s time went (packing, credit wait), the gaps between status packets as the TX lcore saw them, the FPGA's event totals, the lead of every timed burst start (start TSF minus the FPGA time when it was sent: a histogram), and the last 12 of the most recent 256 underflow/late/sequence events, each with the slow episodes of the sending thread in the 5 ms before it and, for a timed burst, how far into the burst the event was against how much of it the host had sent (less = the application fell behind). Also the RX streamer's call statistics below |
| `UHD_RFSOC_RX_STATS=1` | at RX streamer destruction, print the gaps between the application's `recv()` calls (it did not read) and the long calls: the largest few with their time, and counts above 10 / 50 / 100 ms |
| `UHD_RFSOC_CTRL_TRACE=1` | time every control request (including the wait for the connection's mutex), log each one slower than 5 ms with the calling thread's name, and print per command the count, total and maximum at device destruction: what the application blocks on in the daemon |
| `UHD_RFSOC_RX_TRACE=<n>` | log the first n packets the RX merge takes (port, TSF, nsamps, SOB/EOB, the expected TSF, what each port has queued) |
| `UHD_RFSOC_NO_SIMD=1` | scalar kernels instead of the SIMD ones (AVX-512 / NEON); the output is the same |
| `UHD_RFSOC_DPDK_EAL` | EAL arguments, verbatim (as `dpdk_eal=`) |
| `UHD_RFSOC_APP_CPUS`, `UHD_RFSOC_LCORE_CPUS`, `UHD_RFSOC_WORKER_CPUS`, `UHD_RFSOC_RX_WORKERS`, `UHD_RFSOC_MODULE` | the wrapper (`tools/uhd-rfsoc`): app CPUs, where moved lcores / workers are, the module file |

## OTW formats (Protocol §10)

`stream_args.otw_format` (`--wirefmt` in rx_samples_to_file /
tx_samples_from_file, `--rx_otw`/`--tx_otw` in benchmark_rate, `--otw` in
tx_waveforms) picks what crosses the 100G link; the FPGA converts to and from
the converters' int16, so a narrower format carries a higher aggregate rate.
The module sends `otw=<fmt>` with `stream_setup` / `stream_setup_tx` (not for
sc16, so an older daemon keeps working) and refuses a format the daemon does
not list in `info otw_formats=`.

| cpu \ otw | sc16 | sc8 | sc12 | fc32 |
|---|---|---|---|---|
| **fc32** RX | UHD `sc16_chdr`, 1/32767 | UHD `sc8_item32_be`, 1/128 | UHD `sc12_item32_le`, 1/2048 | copy |
| **fc32** TX | UHD, ×32767 | UHD `sc8_item32_be`, ×128 | UHD → sc16 (×32767), then rhu(x/16) sat, packed | copy |
| **fc64** RX | UHD, 1/32767 | UHD `sc8_item32_be`, 1/128 | UHD sc12 → sc16 → fc64, 1/32768 | UHD `fc32_item32_le` |
| **fc64** TX | UHD, ×32767 | UHD, ×128 | UHD → sc16, then packed | UHD `fc32_item32_le` |
| **sc16** RX | copy | v × 256 | UHD (v × 16) | round(f × 32768), sat |
| **sc16** TX | copy | rhu(x/256), sat | rhu(x/16), sat, packed | x / 32768 |
| **sc8** | refused | copy | refused | refused |

rhu = round half up, the FPGA's own RX rule (`../rfsoc/server/vrt.py` `quantize`), so a
host quantisation and an FPGA one agree bit for bit. Full scale: fc32/fc64
±1.0 in every format (sc8 -128..127 → -1.0..0.992, sc12 -2048..2047 →
-1.0..0.9995, fc32 exactly int16/32768); sc16 keeps the converters' int16
scale in every format. UHD 4.6's own fc32 → sc12 packer truncates and wraps
at +1.0 (2048 → -2048, measured), so TX sc12 goes through sc16 and the module
packs (`rfsoc_kernels.cpp pack_sc12`, the same words as UHD's for in-range
values).

### Conversion kernels and worker pool

The "UHD ..." entries above are not UHD converter calls but the module's own
kernels (`lib/rfsoc_kernels.*`), which produce exactly UHD 4.6's bits (each
was checked against `uhd::convert` when it was written: every format pair,
N = 1, 2, 4, 8, 16, channel subsets, calls starting/ending on any sample,
random data with -32768, rounding ties, NaN, inf). Each kernel fuses the
channel (de-)interleave with the conversion and works per slot (sc12
included), so a call can start and end anywhere.

* **SIMD.** Two implementations of one algorithm: AVX-512 (F + BW) on x86,
  picked at run time (`__builtin_cpu_supports`; a CPU without it runs the
  scalar loops), and NEON on aarch64 (always present). A register holds kL
  consecutive 32-bit slots (kL = 16 with AVX-512, 4 with NEON). RX loads kL
  samples of all N channels into N registers and de-interleaves them in log2 N
  unzip stages (the even slots of the stream are the even channels,
  interleaved N/2 ways; recurse), then stores the requested channels; TX
  runs the inverse zip stages. sc8 is widened to int16 on load (narrowed with
  saturation on store); sc12 is unpacked to int16 slots (RX) or packed from
  sc16 (TX) with SIMD steps around the sc16 kernel. Covered: RX wire sc16 /
  sc8 / sc12 -> cpu sc16 / fc32 and sc8 -> sc8; TX cpu sc16 / fc32 -> wire
  sc16 / sc8 / sc12 and sc8 -> sc8; N = 1, 2, 4, 8, 16. fc64 and the fc32 wire
  format run the scalar loops.
* **Same bits everywhere.** SIMD and scalar give identical output on both
  architectures (`UHD_RFSOC_NO_SIMD=1` forces the scalar loops). The conversions
  follow the x86 rules exactly -- `cvtps2dq` round to even, NaN or out of
  range -> INT32_MIN, saturating narrowing -- and NEON, whose own conversion
  saturates, gets the integer-indefinite fix-up; the scalar loops write the
  same rules out instead of using an intrinsic. `build/rfsoc_kernel_check`
  compares SIMD with scalar bit for bit (every RX and TX format pair, N = 1-16,
  channel subsets, unaligned starts and lengths, -32768, rounding ties, NaN,
  +-inf, +-huge) and prints a digest of all outputs: the same digest on x86 and
  aarch64 means the same bits. Exit status = mismatching cases.
* **UHD's rounding.** TX float rounding is UHD's SSE2 bulk rule everywhere
  (`cvtps2dq`: round to even, saturated; NaN/huge -> -32768; fc64 truncates
  like UHD's `cvttpd`): UHD itself runs a scalar loop on the unaligned head
  and the `n % 4` tail of every call that *truncates*, so its output for a
  non-integer sample depends on its position in the call; the kernels do not.
* **Cost.** `build/rfsoc_kernel_bench [--cpu C] [--pool-cpus ...]` measures
  the kernels and the pool on this CPU (GS/s of wire slots, against UHD's own
  converter). What the builds need: up to 1.25 GS/s at N = 1, 2.5 GS/s of
  sc16 at N = 2-16, 4.0 GS/s of sc12 and 5.0 GS/s of sc8 on the 4-16 channel
  templates. Beyond about two threads the conversion is cache / memory
  bandwidth bound. `benchmark_rate` asks for one packet per
  `recv()`/`send()` (its buffer is `get_max_num_samps()`), so it runs the
  kernels inline in its thread; an application with larger buffers (GNU
  Radio, `rx_samples_to_file --spb`, `recv_num_samps`) gets the pool too.

The worker pool (`lib/rfsoc_pool.*`, `rx_workers` threads pinned to
`worker_cpus`) is shared by RX and TX unless `tx_workers` gives TX its own. A
call hands out disjoint output ranges through one 64-bit atomic (generation |
task count | next task) to the workers and the calling thread and returns
when all are done; workers spin `worker_spin_us` after their last task, then
sleep on a futex. If RX and TX want one pool at the same time, the second
caller converts alone instead of waiting.

## How UHD calls map to the protocol

* **Tree.** This is the legacy (non-RFNoC) layout that `multi_usrp_impl` and
  `uhd_usrp_probe` walk. Motherboard `/mboards/0`, one daughterboard `A`,
  frontends `A:0 .. A:N-1` (frontend c = converter channel c), one DSP per
  multi_usrp channel, and the subdev spec (identity `A:0 A:1 ...` by default).
* **Subdev spec.** Any order and subset of distinct frontends, e.g. `A:1 A:0`
  or `A:3`: multi_usrp channel i (its frontend calls, its DSP, and stream
  channel i of every streamer made afterwards) is converter channel spec[i].
  `get_rx_num_channels()` = the spec's length (N by default).
* **Channels (Protocol §9).** `channels=N` picks the build (`set_channels N`
  before `info` is read). Per-channel settings are per converter:
  `set_rx_freq(f, c)` -> `set_rx_freq c f`, likewise gains and antennas. The rate,
  the tick rate and the stream are shared: `set_rx_rate` on any channel sets all
  of them (one query refreshes every channel's cache). The master clock rate is
  one tick per slot (TICK_STEP 1 on every build), N x the per-channel rate --
  1.25 GHz for 1ch at 1250 MS/s, 5.0 GHz for the 4-16 channel templates at
  their top rate, 2.5 GHz at their fastest sc16 rate -- and a per-channel
  sample advances N ticks.
* **Frequency (Protocol §3b).** UHD's tune helper splits a request into an RF
  part (frontend `freq/value`) and a DSP part (`dsps/<i>/freq/value`, range
  ±rate/2). Both go to the daemon's `set_*_freq <ch> <rf> dsp=<dsp>`, which
  programs the one RFDC NCO to rf - dsp (RX) / rf + dsp (TX), clamped to
  the frequency range, and replies with the two parts in effect. So `tune_request_t(f,
  lo_off)` reports `actual_rf_freq` = f + lo_off, `actual_dsp_freq` = lo_off (RX)
  or -lo_off (TX), and `get_rx_freq()` = f, the frequency the converter mixes
  to; `dsp_freq_policy` MANUAL / AUTO / NONE behave as on a USRP. A plain tune
  has DSP part 0 (one NCO write; the DSP node skips an unchanged value).
* **Frequency range.** The frontend's `freq/range` and `los/NCO/freq/range`
  are the daemon's `get_*_freq_range` (0..6 GHz, the converters' analog
  bandwidth, whatever the build; Protocol §3e), cached in `dev_state` and
  re-read by `set_rate()` after every rate change.
  `multi_usrp::get_*_freq_range()` is UHD's overall range, the frontend's
  widened by the DSP part (±rate/2); the NCO centre still stops at the
  frontend's.
* **Nyquist zones (Protocol §3e).** A carrier beyond the first zone
  (0..fs/2; fs from `info adc_rate=` / `dac_rate=`, kept in `dev_state` and
  re-read after a rate change) is tuned like any other, spectrum upright.
  The converter cannot tell the zones apart, so the module logs a warning
  (`rfsoc_device::_note_zone`) that names the zone and asks for a bandpass
  filter on the RF port: when a tune puts a channel's NCO centre into a zone
  beyond the first, at `make()` for a carrier the daemon kept, and after a
  rate change that loaded a build of another fs (e.g. 1240 MHz is zone 1 at
  fs 2500 and zone 2 at fs 2457.6). Once per channel and zone.
* **LOs.** Each frontend has `los/all` and `los/NCO` (`source` `internal` only,
  `export` false): `get_rx_lo_names()` = `all, NCO`, `get_rx_lo_freq("NCO")` =
  the RF part, `set_rx_lo_freq("NCO", f)` tunes it. The frontend also has the
  node `freq/value` that UHD 4.6's `get_*_lo_freq()` reads on devices without
  LOs.
* **Bandwidth.** The sample rate (fs / the decimation or interpolation
  factor in force; the RFDC filters' -3 dB width is 0.96 x it,
  `benchmark/rate_bandwidth.py` measures it), range = that value; it follows the
  rate, setting it only reads it back.
* **Rate.** `set_rx_rate` goes to the daemon's `set_rx_rate <ch> <hz> [otw=<fmt>]`
  (the declared format: device arg `otw=` or the latest streamer's) and is
  served by the highest of this N's builds (`get_rx_rates`) at or below it
  that carries the declared format (below every build: the lowest). The
  reply's second token is the new build's tick rate, which differs between
  rates of one N (4ch 625 MS/s ticks at 2.5 GHz, 4ch 1250 MS/s at 5.0 GHz):
  the module takes it as the master clock rate and, after a reload, re-reads
  `info` (`beat_slots`, formats, beamformers) and the frequency ranges. A
  refusal (`... needs otw=sc8`) reaches the application as the exception of
  `set_rx_rate`. Bandwidth follows the rate and is read-only.
* **Gain.** RX gain element `DSA`, TX gain element `VOP`, forwarded to
  `set_*_gain`. Antennas: one port each, `RX` (forwarded) and `TX`; the usual
  USRP names (`RX2`, `TX/RX`, `RX1`, `TX1`, ...) select it and the real name is
  reported.
* **Clock and time source.** Forwarded to `set/get_*_source`, with the options from
  `get_*_sources`.
* **Master clock rate.** `info tick_rate` (and the `set_channels` / `set_rx_rate`
  replies), fixed by the loaded bitstream. Setting another value logs a warning
  and keeps the bitstream value.
* **Time.** `time/now` is `get_time`/`set_time` in ticks.
  - There is **no PPS** (mboard sensor `pps_present` = false). With
    `pps_emulation=1` (default) the PPS edges are the whole seconds of device
    time: `get_time_last_pps()` returns the last one, and `set_time_next_pps(t)`
    sends `set_time t at=<next whole second>` and returns at once; the daemon
    sets the time AT that edge (to within the AXI write). So
    `set_time_unknown_pps(0)` behaves as on a USRP: it returns after its own
    waits (<= 1 s for an edge, then 1 s) with the time just past 0. Not a
    multi-board sync. `pps_emulation=0` makes these calls throw.
  - `set_command_time(t)`: tune and gain requests carry `at=<t in ticks>`; the
    daemon applies them when its timekeeper reaches t, ~1 ms accurate, and every
    request with the same t in ONE batch (all NCOs, then one phase reset /
    update event per tile, Protocol §3c/§3d) -- a multi-channel retune with a
    common command time is applied together. The tree returns the commanded
    value at once. `clear_command_time()` returns to immediate requests. Timed
    **stream** commands carry their own time (§4a).
* **Sensors.** Motherboard sensors come from `list_sensors`/`get_sensor`
  (`bool`/`real`/`int`/`string`); one the daemon cannot read is the string
  `n/a`, never an exception (so `usrp_list_sensors` lists them all). Frontend
  `lo_locked` is the daemon's `get_*_lo_locked <ch>`: the converter tile clock
  of that channel (the NCO runs on it), PLL locked or, PLL bypassed, the tile's
  clock detected. An older daemon: the mboard `adc/dac_pll_locked`.
* **GPIO.** None. multi_usrp lists banks `RXA`/`TXA` for every dboard; using
  them throws `NotImplementedError: rfsoc: no GPIO` (the `gpio` example fails
  with that message).
* **EEPROM.** The mboard EEPROM holds `name`, `serial` and `product` from
  discovery. Writes are ignored.
* **Ownership.** `claim` is sent at `make()` and held for the device's lifetime.
  A second process gets `the board is in use by another UHD session`. The
  destructor stops streams, drains TX and sends `unclaim`. Inside one process,
  UHD's device cache returns the same device for the same args.

### RX (Protocol §4, §5)

* **stream_setup.** Sent when the streamer is created, not in
  `issue_stream_cmd()`, because `get_max_num_samps()` must already return the
  `spp` the daemon accepted.
* **Stream commands (Protocol §4a).** Queued by the daemon and run in order,
  like a USRP: timed `num_done`s back to back, `num_more` chains (contiguous
  samples, exact counts, `ERROR_CODE_BROKEN_CHAIN` when a chain is not
  continued in time), `ERROR_CODE_LATE_COMMAND` (no samples) for a timed
  command whose time has passed. Every accepted command is a pending burst on
  the host; continuations the daemon joined to a chain continue the current
  one. Timed commands meant back to back need a few ms between them (the
  daemon issues each when the streamer is idle).
* **Fragments.** A `recv()` that ends inside a packet sets `more_fragments`;
  the next call's `fragment_offset` = the samples of that packet already
  returned.
* **Receive path.** Each DPDK RX lcore hands the packets of its queue(s) to a
  lock-free SPSC ring per queue ([Data plane](#data-plane-dpdk)).
  `recv()` merges the rings by TSF, validates
  the SID and length (whole slots of the OTW format), converts to the CPU
  format with the fused kernels ([Conversion](#conversion-kernels-and-worker-pool);
  sc16 -> fc32: scale 1/32767, UHD's `sc16_chdr` result), keeps leftovers across
  calls, and honours `one_packet`, SOB/EOB, `time_spec` and timeouts.
* **Loss.** A TSF different from `prev TSF + prev nsamps × ticks_per_sample`
  without SOB returns `ERROR_CODE_OVERFLOW` once, prints `O` and sets `time_spec`
  to the first missing sample, so `benchmark_rate` counts dropped samples
  exactly. A late packet from another queue (TSF below the expected value) is
  dropped and counted.
* **Trimming (§4 granularity).** For a timed start, the host drops the leading
  `requested_time − TSF` samples and reports `time_spec` = the requested time.
  For `num_done`, it delivers exactly `num_samps`, puts EOB on the last one and
  discards the FPGA's round-up. Because the FPGA starts at the beat *containing*
  the time, the host asks for `num_samps + lead` samples (lead ≤ 3). Whichever
  way the FPGA counts, the requested window is then fully covered.
* **Multi-channel (§9).** The wire always carries all N channels, slot `i` =
  channel `i % N`, sample `i / N`, SID `0x5A160000`. The streamer de-interleaves
  the channels in `stream_args.channels` (any subset, any order) into their
  buffers and drops the rest, in the same kernel pass as the conversion. All
  channels of a sample share its time, so they are aligned by construction; no
  timed command is needed. Gaps are counted in slots, `time_spec` advances N
  ticks per sample, and a `num_done` of n samples per channel asks the FPGA
  for `(n + lead) x N` slots and is trimmed to exactly n. Stream commands go
  out once with `<ch>` = 0; multi_usrp's `issue_stream_cmd(ALL_CHANS)` visits
  every channel, and only the streamer's first channel forwards it.
* **One RX streamer at a time.** There is one stream, and each packet goes to
  one streamer's rings (zero-copy). A new RX streamer that shares a channel
  with the existing one replaces it (logged: an application re-creating its
  streamer); one for a disjoint channel set while the first still exists is
  refused with `... still exists; a second RX streamer ... cannot run beside
  it` -- request all channels in one streamer, or destroy the first. A new TX
  streamer replaces the old one. `benchmark_rate --multi_streamer` is
  therefore not supported.

### TX (Protocol §6, §7)

* **Header.** Packed by hand: always 4 words, TSF words included even when
  untimed (`[21:20]=0`, TSF 0). `vrt::if_hdr_pack_le` would drop the TSF words,
  and the FPGA would count the packet as malformed.
* **Packetising.** `send()` converts to the OTW format (sc16: scale 32767) and
  cuts packets of up to `tx_spp` slots, in whole 64-byte words of the format
  (16 sc16, 32 sc8, 64 sc12, 8 fc32 slots, and a multiple of N). A tail
  shorter than that is carried, unconverted, into the next `send()`. The last
  packet of a burst is zero-padded to the granule, and a zero-length EOB
  becomes one granule of zero slots.
* **Multi-channel (§9).** Packets carry whole samples of all N channels,
  interleaved slot by slot; a channel not in `stream_args.channels` is sent as
  zeros. One kernel pass converts and interleaves the channels straight into
  the mbuf. One packet of `n` samples per channel is `n x N / 16` credit
  words, so the flow control is unchanged. Packets are built straight into
  DPDK mbufs and handed to the TX lcore 32 at a time
  ([Data plane](#data-plane-dpdk)).
* **Bursts.** SOB is set on the first packet of a burst, or implicitly when
  `send()` is called outside a burst: `benchmark_rate` and `tx_timed_samples` never
  set `start_of_burst`. `has_time_spec` is honoured only there (TSF flag `[21:20]=1`),
  and EOB comes from `end_of_burst`.
* **Timed start.** The FPGA starts a timed burst on the fabric beat containing
  its TSF (`info beat_slots=`: 4 slots at N = 1, 8 on the 256-bit builds, 16 on
  the 512-bit ones; `max(4, N)` for a daemon without the key). The host
  therefore sends TSF = the beat and prepends the lead as zero samples, so the
  first user sample plays exactly at `t` (at N = 1: TSF = floor4(t), `t mod 4`
  zeros). This mirrors the RX lead-in trim, which uses the same beat.
* **Credit.** `stream_setup_tx` replies `tx_buf_words fc_interval
  consumed_baseline`; a 2-token reply means baseline 0. The FPGA's consumed count
  is monotonic and never resets. The host keeps the last raw value (starting at
  the baseline) and adds 32-bit wraparound deltas, so in-flight = sent −
  (consumed − baseline). Two limits hold together: in-flight words ≤
  `tx_buf_words` (32752 64-byte words, 2 MiB, on every v49 build: the part of
  the FPGA's ~4 MiB TX buffer the host counts; udp_player's play-out chain
  holds the rest), and in-flight packets ≤ `tx_max_pkts` (2040). A packet
  counts as in flight until its last word is retired, which matters for
  packets below about 144 samples. Status packets come from `<fpga>:49801` to
  the status queue ([Data plane](#data-plane-dpdk)); the source port is not
  checked. `send()` spins for credit -- the FPGA's plus the host queue
  (`tx_host_queue_us`), which the TX lcore's gate releases as the FPGA frees
  room -- and returns what it accepted when its timeout expires, like UHD.
  The TX lcore extends the 32-bit consumed count and queues events for
  `tx_streamer::recv_async_msg()` and `device::recv_async_msg()`; it prints
  `U` (underflow), `S` (sequence) or `L` (late).
* **Warm-up.** At streamer creation the packing path runs `tx_warmup_rounds`
  times over scratch buffers (worker pool, kernels, the per-slot assembly
  buffers reserved at full size) and the TX lcore sends `tx_warmup` packets to
  the FPGA's discard port; untimed bursts start with a prefill
  (`tx_prefill`). Measured: without the warm-up, the first packing after a
  ~250 ms wait for a timed start could take 4 ms, longer than the FPGA buffer
  lasts near the link rate.
* **Destruction.** Queued samples may play out: the destructor waits up to
  `tx_drain_timeout` for the burst ACK, or for consumed == sent, before sending
  `stream_stop_tx`. `send_waveform()` drops its streamer right after EOB. If the
  destructor ran inside an unfinished burst, `stream_stop_tx` is sent immediately.
* **FPGA MAC.** DPDK frames need the FPGA's MAC. Before the first burst the
  streamer sends one byte through the kernel to UDP port 9 of the FPGA data IP
  (the FPGA ignores UDP to other ports, §6) and waits 20 ms; the kernel's ARP
  reply lands in the neighbour table, which the module reads
  (`/proc/net/arp`). Fallback: the daemon's `info data_mac=`; with neither
  the streamer refuses (no built-in MAC). `data_mac=` overrides both, and
  `tx_arp_prime=0` skips the probe.

### TTL event inputs

On a build with TTL inputs (`info ttl=N` and `ttl_carrier=status`, TTL
revision 2; the ZCU216's 8 PMOD0 pins on an image with timed TTL outputs -- eight TTL inputs,
all alike -- or 8 PMOD1 pins on an older one: `info ttl_pins=pmod0|pmod1`, a
daemon without the key and a ZCU216 with inputs: pmod1,
`ttl::input_pins()`) the module, at `make()`, first starts
its status service, then sends `ttl_subscribe status <ip> <mac> <async_port>`
(the host data endpoint and `async_port`): from then on the FPGA sends every
TTL event in a TTL status packet (udp_player's ttl_status_tx.v; parsed by lib/rfsoc_ttl.hpp) to the status port, whatever the
streams do. A daemon of an older TTL revision (`info ttl=N` without
`ttl_carrier=`) is used without TTL (a warning: the nodes are not created).

The status service (`lib/rfsoc_dpdk.cpp` `start_status`, the poll logic in
`lib/rfsoc_status.hpp`): one rte_flow rule steering UDP to `<host data
ip>:<async_port>` into the status queue, installed before the subscribe and
kept until the device closes, and one thread (`rfsoc_status`, an EAL-
registered thread placed like the application's) that

* polls the status queue while no TX streamer runs (after a packet without
  a nap for `ttl_status_spin_us`, then naps `ttl_status_nap_us` between
  polls); a TX streamer's lcore takes the queue over when it starts (the
  thread parks first: `queue_owner`, exactly one poller at any time; a
  handover not done within 1 s is an error and the streamer is not started,
  `handover_failures`) and hands it back when it closes, with nothing
  drained (TTL packets in the queue stay for the thread; FC updates for a
  closed streamer are counted `status_no_tx`). A port reconfiguration (an
  RX streamer needing more queues) parks it too and moves the rule to the
  new status queue; a restart that fails starts the previous configuration
  again, which resumes the queue, and the error says so; if that fails
  too, the error (and an ERROR log line) says that no status packets are
  received until a later stream start brings the port up
  (`status::restart_parked`);
* sorts every packet by its §7 words 0, 1 and 4 (`classify`): a TTL status
  packet goes into a ring (4096 packets, one memcpy, no lock or system call
  on the TX lcore; a full ring drops the packet and counts it and its
  events: `ring_overflow_pkts` / `_events`), any other §7 packet to the TX
  streamer;
* consumes the ring: keeps only packets from the FPGA data IP, port 49801,
  that parse as TTL status packets of this build's N (`lib/rfsoc_ttl.hpp`;
  others are counted as `foreign`), updates the loss accounting (a
  duplicated packet is dropped there) and queues the events (at most 2^20;
  beyond, the oldest go and `queue_overflow` counts them).

`host_ns` is a SOFTWARE stamp: CLOCK_REALTIME (vDSO, no system call) read
once when a poll of the status queue returned packets, shared by every
packet of that poll -- not when the NIC received it. Its lag behind the
NIC's DMA depends on who polls:

| state | poller | `host_ns` after the packet landed |
|---|---|---|
| TX streamer running | its TX lcore (busy polling) | ~1-5 us (the lcore's loop) |
| no TX streamer, a packet within the last `ttl_status_spin_us` | the status thread, polling without a nap | ~1-10 us (+ scheduling: the thread is not isolated) |
| no TX streamer, idle before the packet | the status thread, napping | up to `ttl_status_nap_us` + the timer's slack (~50-110 us at the default) |

(estimates from the loop structure, to be measured on a board with
`ttl_check.py`'s `gen` spacing jitter and `wakeup`.) A burst of packets
shares one stamp; for the edge's own time use the event ticks, not
`host_ns`. A read of `events` takes at most 65536 events out under the
queue's lock and formats them after it, so the status thread is never held
off. The destructor sends `ttl_subscribe off`, then stops the service; the
daemon also turns TTL_SEND off and disables every input when the claim
ends. Events before the subscribe are discarded by the FPGA and counted
there (`fpga_status` `discarded`, and `stats`
`fpga_discarded_at_subscribe`): they are not lost in transit, and the
accounting starts at the first event received.

**Evidence chain** (no tcpdump: the port's queues are DPDK's): every count
from the FPGA to the application, all in the tree --
`fpga_status` (the daemon's `get_ttl`): `ttl_pkts` (TTL status packets the
player sent), `discarded`, `events`, `drops`, `status_pkts` (TX status;
cleared at every TX stream setup, never differenced across one); `stats`:
`nic_q_ipackets` / `nic_q_errors` (the status queue's NIC counters),
`nic_imissed` / `nic_rx_nombuf` (the port's, since `make()`), `poll_pkts`,
`ttl_pkts` (into the ring), `ring_overflow_pkts`, `ttl_consumed`, `tx_status`,
`status_no_tx`, `status_bad`, `handovers`, `handover_failures`, `owner`
(`thread` / `tx` / `port` / `none`), `queue`, `async_port`, then the
tracker's `frames`, `duplicates`, `foreign`, `frames_lost`, `events`,
`missed`. Across a quiet interval: FPGA `ttl_pkts` = poller `ttl_pkts` +
`ring_overflow_pkts` = `ttl_consumed` = `frames` + `duplicates` + `foreign`;
the first link that differs says where packets went (`tools/ttl_check.py`
judges it after every check). `UHD_RFSOC_TTL_DUMP=<file>` (environment, read
at `make()`): every TTL status packet the status thread takes from the ring
is appended to `<file>`, as received: per packet a 24-byte header (u32
`0x31445454`, u32 flags: bit 0 = rejected as foreign, i64 `host_ns`, u32
IPv4 source in network order, u16 UDP source port, u16 payload bytes) and
the UDP payload; `stats` `dumped` counts them (`ttl_check.py --raw-dump`
decodes it).

Why the property tree: UHD has no API for timestamped trigger inputs, and
this module already puts its non-USRP features there (the beamformers):
nodes reach both C++ and the Python bindings (bool / int / double / string),
need no header from this module, and a read can block. The GPIO API is
pin-level only (no timestamps, no event queue) and stays unimplemented.

| node under `/mboards/0/ttl/` | type | meaning |
|---|---|---|
| `num_inputs` | int (RO) | N |
| `pins` | string (RO) | the inputs' connector, input i = `<pins>_i`: `pmod0` (ZCU216) or `pmod1` (older images) |
| `rise`, `fall` | int | edge selection masks, bit i = input i (both = both edges; 0 = off: the reset state) -> `set_ttl` |
| `test_mask`, `test_half_beats` | int | the FPGA's test square wave on those inputs, toggling every half beats -> `set_ttl_test` |
| `gap` | int | the TTL status packets' rate limit (CMAC cycles per packet credit, 640..65535) -> `set_ttl_gap` |
| `levels` | int (RO) | current input levels (FPGA, after the synchroniser) |
| `counts` | string (RO) | "c0,c1,..": the FPGA's per-input edge counters (selected edges, dropped ones included) |
| `active` | int (RO) | the active inputs (bit i = input i, `pins`): those whose count the daemon saw move within the last 2 s (any `get_ttl` read compares with the one before) -- with their edges enabled (`rise` / `fall`; 255 = every input); -1: a daemon without it. `lib/rfsoc_ttl.hpp` `active_inputs_line(active, n, edge_age_ms, pins)` makes the one-line "active inputs: PMOD0_0, ..." (pins default pmod1) |
| `edge_age_ms` | string (RO) | per input, ms since the daemon last saw its count move (`-`: never) |
| `fpga_status` | string (RO) | the daemon's `get_ttl` reply |
| `wait_timeout` | double | seconds a read of `events` waits for the first event when none is queued (0: no wait) |
| `events` | string (RO) | the queued events (at most 65536 per read), oldest first, removed from the queue: `ticks,index,edges,levels,host_ns,session,gen,holds` records separated by `;` ("" if none). ticks = device time of the edge's beat in the time base of (session, gen) -- seconds = ticks / that base's tick rate (`time_bases`; the master clock rate only while no rate change happened since); host_ns = the host's poll time (CLOCK_REALTIME when the poll of the status queue that got the event's packet returned: a software stamp, not the NIC's; its lag per state is in the table above -- ~1-5 us with a TX streamer, up to ~50-110 us from idle); session = the FPGA load; gen = the time base generation; holds = the TTL holds begun (a change between two events: the inputs were not watched for part of the interval) |
| `time_bases` | string (RO) | the daemon's time base table (`get_ttl time_bases`): `session:gen:tick_rate:cause:ticks,...` (ticks `-` = none loaded); a generation an event carries that is not listed yet: read it again, at most `time_base_table::kMaxRereads` (3) times -- then it is unresolvable (the table keeps a session's last 64 generations): report its events as such, never guess a rate (`lib/rfsoc_ttl.hpp` `time_base_table`: `merge`, `miss`, `unresolvable`) |
| `hold_log` | string (RO) | the daemon's TTL holds (around each converter-clock change): `session:holds:gen:ticks:gen:ticks:check,...` = an outer bracket: the hold began after the first (time, generation) and ended before the second (each within ~1 ms); check = the daemon's release check, `ok` or `bad/<what changed>` (the held state changed during the clock change: stamps and counts across it cannot be trusted) |
| `stats` | string (RO) | exact for the events up to the last one received: `frames` (TTL status packets), `events` received; `missed` (index gaps) = `fpga_drops` (the FPGA's event FIFO was full: the events' drops fields) + `lost_at_reset` (gaps across an epoch change: a CMAC link reset or a PL reset emptied the FIFO; a retune does not, the daemon holds the inputs instead) + `lost_in_transit` (the rest: UDP); `frames_lost` (sequence gaps), `duplicates` (ignored), `link_resets` (the frame sequence started over), `restarts` (a new session: the FPGA was loaded again; counts start over, nothing is a loss), `time_base_changes` (a different generation between two received events: a time load), `holds` (hold count changes between two received events: intervals with the inputs not watched, whose edges no count includes), `queue_overflow`, `queued`, `edges_missed=c0,..` (per input, from the count bytes), `foreign`, `fpga_discarded_at_subscribe` / `fpga_ttl_pkts_at_subscribe` / `fpga_ttl_epoch_at_subscribe` (the FPGA's counters when the subscribe was answered, and their epoch: get_ttl `epoch`, the player's CMAC-side resets -- the counters restart at 0 when it moves; 0 = an image without the epoch counter), `dumped`, `dst`, then the poller, ring, handover and NIC counters of the evidence chain (above) |

```python
tree = usrp.get_tree()
T = "/mboards/0/ttl/"
tree.access_int(T + "rise").set(0x03)                         # rising edges on inputs 0, 1
tree.access_double(T + "wait_timeout").set(0.5)               # block up to 0.5 s
bases = {}
for rec in filter(None, tree.access_str(T + "events").get().split(";")):
    ticks, idx, edges, levels, host_ns, session, gen, holds = map(int, rec.split(","))
    if (session, gen) not in bases:                           # a new time base: ask the daemon
        for e in tree.access_str(T + "time_bases").get().split(","):
            s_, g_, rate, cause, loaded = e.split(":")
            bases[(int(s_), int(g_))] = float(rate)
    seconds = ticks / bases[(session, gen)]                   # device time, across rate changes
```

Across a rate change the event ticks jump (the tick rate changes and the
daemon loads the same instant in the new rate), so `ticks / master clock
rate` is wrong for events of an earlier generation; ticks / the rate of the
event's own (session, gen) is right, to the ~1 ms the daemon's carry-over
gets. Hardware test C6 (1250 -> 625 -> 1250 MS/s, 1 kHz):
without the generation the ticks jumped back by 504,223,614,548; with it,
`tools/rfsoc_ttl_check` rebuilds that run's timeline monotonic, 1 ms apart
within each base, the two holds as the gaps.

Latency: the FPGA sends a lone event within ~0.1-0.2 us of the edge (idle
link) and at most one sample frame later while RX streams;
the host side is the status queue's poller (above), the status thread, then
the reader blocked in `events`. `tools/ttl_check.py` measures the spacing and
the arrival jitter on a board.

Measured on a board run of TTL revision 1 (ZCU216, the host a DGX
Spark with its bifurcated mlx5 100G port; the events then came as event
frames through the kernel's UDP path, which revision 2 no longer uses --
history, not this path's numbers):

* At 100 kHz the events reached the application in batches of ~64: the
  NIC's interrupt moderation (`ethtool -c`: rx-usecs 8, adaptive) delivers
  several frames per interrupt, so the kernel stamps come in clumps.
* A blocking read of `events` returned a lone event p50 0.34 ms and p99
  0.82 ms after its kernel receive stamp (the `rfsoc_ttl` thread's wake-up,
  then the reader's).
* Kernel-stamp spread at 1 kHz: idle p99 ~0.5 ms; while RX streamed p50
  ~20 us, p99 ~0.2 ms.

### Timed TTL outputs

On a build with outputs (`info ttl_out=N`; ZCU216: output j =
PMOD1_j) the module creates `/mboards/0/ttl_out/` at `make()` -- with or
without the TTL inputs' status service (the outputs need none). Every node
is one daemon command (`lib/rfsoc_ttl.hpp` `ttl::out`: the command
builders and reply parsers, checked by `tools/rfsoc_ttl_check`); a daemon
ERR is a `uhd::runtime_error`. Times are device ticks (`get_time_now()`'s,
the TTL input stamps'): an event executes in the beat containing T, the
pin changes `latency_ticks` (d_out_beats x beat) later; one queue of 512
for all outputs, T non-decreasing and below 2^63; a batch is queued whole
or not at all (on a failure the daemon flushes the queue and says so). One
beat holds one event: changes for the same instant (two outputs switched
together) go in ONE `at` value -- the daemon merges them into one event,
both take effect; written as two `at` sets, the second is refused (ERR:
the first is already queued). Two changes of ONE output must be at least
`min_pin_ticks` apart (`status`; 20 ns, provisional until measured: the
pads and the level shifter do not pass narrower pulses); tools read it and
never go below it. At the claim's end the daemon flushes, drives 0 and
releases the pins (high-Z), unless it runs with `--keep-ttl-out`.

Before driving a pin (the pin rule, `host/tools/ttl_pin_safety.py`): OE 0, the pin read back
(`pins_read`) with OE 0 for at least 3 s -- an undriven ZCU216 PMOD1 pin
reads steady high; one low or changing is driven from outside and is never
enabled -- its level set before its OE, one pin at a time, and OE 0 on
exit (a `finally`, Ctrl-C and SIGTERM included). `tools/ttl_pin_safety.py`
does it for the tools. The daemon refuses `enable` for a newly driven pin
that reads low or changes within its own 50 ms check (`ttl_out_enable
<mask> force` on the control port overrides it; the tree node never
forces).

| node under `/mboards/0/ttl_out/` | type | meaning |
|---|---|---|
| `num_outputs`, `pins` | int, string (RO) | N; `pmod1` |
| `enable` | int | output enable, bit j = PMOD1_j driven (0: high-Z) -> `ttl_out_enable` (refused for a pin driven from outside: above) |
| `levels`, `pins_read` | int (RO) | the levels driven; the pads read back |
| `set` | string (WO) | "mask value": now, untimed -> `set_ttl_out`; reads back the levels |
| `at` | string (WO) | "ticks,mask,value ticks,mask,value ..." (one event: `ttl_out_at`, more: one atomic `ttl_out_seq`); reads back the reply "[n=k ]queued=q free=f" |
| `pulse` | string (WO) | "ticks mask width" -> `ttl_out_pulse` |
| `flush` | int (WO) | any value: discard every queued event -> `ttl_out_flush` |
| `mode` | string | `drop` (a late event is counted, not executed) or `apply_late` -> `set_ttl_out_mode` |
| `queued`, `free`, `latency_ticks` | int (RO) | from `get_ttl_out` |
| `status` | string (RO) | the daemon's `get_ttl_out` reply |

```python
O = "/mboards/0/ttl_out/"
# PMOD1_0 read back high with OE 0 for 3 s first (pins_read bit 0): nothing else drives it
tree.access_str(O + "set").set("1 0")                         # its level before its OE
tree.access_int(O + "enable").set(0x01)                       # drive PMOD1_0
t = usrp.get_time_now().to_ticks(usrp.get_master_clock_rate()) + 1_000_000
tree.access_str(O + "at").set(f"{t},1,1 {t + 400},1,0")       # a pulse, one atomic batch
```

`tools/ttl_out_check.py` exercises the commands through the control port
(nothing wired), `tools/ttl_loop_check.py` loops PMOD1 into PMOD0 with
jumpers (the map: an input's edges must follow the output's toggles; the
latency C, the narrowest pulse from the daemon's floor up, the host's
reaction time by an adaptive ladder); both follow the pin rule above.

### TX and RX beamformers (Protocol §11)

On an N >= 2 build the module adds, for each beamformer the loaded build has
(checked at `make()`: `info bf=1` / `rbf=1`), these tree nodes under
`/mboards/0/tx_beamformer` (TX; also under its alias `/mboards/0/beamformer`,
the name from before the RX beamformer) and `/mboards/0/rx_beamformer` (RX):

| node | type | daemon command (TX / RX) |
|---|---|---|
| `enable` | bool | `set_bf_enable` / `set_rbf_enable` |
| `angle_deg` | double (NaN = raw weights, no angle) | `set_bf_angle` / `set_rbf_angle` (computes and loads the weights) |
| `carrier_freq`, `element_spacing` | double (Hz, m) | `set_bf_params` / `set_rbf_params` (re-steers if an angle is in effect) |
| `weights` | `std::vector<std::complex<double>>`, Q1.15 / 32767 | `set_bf_weights` / `set_rbf_weights` (quantised `round(x * 32767)`, saturated); length must be N |
| `weights_q15` | `std::vector<int>` re0, im0, ... (read-only) | `get_bf` / `get_rbf` |
| `weights_str` | `std::string` "re0,im0,re1,..." (read-only; for Python, whose tree bindings have no vector access) | `get_bf` / `get_rbf` |
| `shift` (RX only) | int 0..15, reset log2(N) | `set_rbf_shift` |

Every read goes to the daemon, so the tree shows what the FPGA holds.
`multi_usrp::set_user_register(addr, value)` (the legacy path:
`/mboards/0/user/regs`, `std::pair<uint8_t, uint32_t>`, also in Python) uses
the §11 map, TX at 0 and RX at 64:

| TX | RX | meaning |
|---|---|---|
| 0 | 64 | enable (0/1) |
| 1 | 65 | steering angle in millidegrees (int32): computes and loads the weights |
| 2 | 66 | carrier frequency in kHz |
| 3 | 67 | element spacing in nm |
| -- | 68 | RX SHIFT 0..15 |
| 15 | 79 | LOAD the staged raw weights (peek32 reads N) |
| 16 + c | 80 + c | raw weight c (int16 re \| int16 im << 16), staged until LOAD |

UHD 4.6's multi_usrp has **no `get_user_register`**; the read-back is
`get_user_settings_iface(chan)->peek32(addr)` (C++; the node
`<rx frontend>/user_settings/iface`, same map) or, from Python, the tree:
`usrp.get_tree().access_double('/mboards/0/rx_beamformer/angle_deg').get()`,
`access_int('/mboards/0/rx_beamformer/shift')`, `access_str('.../weights_str')`
(the Python tree has bool/int/double/string accessors only, so the complex
weights are C++-only). On a build without a beamformer its nodes are absent
(test `tree.exists('/mboards/0/rx_beamformer/enable')`) and its user
registers raise `uhd::not_implemented_error` naming it ("this 4-channel build
has no RX beamformer ... info rbf=0"; on N = 1 "... has no TX beamformer").
An address outside 0..31 and 64..95 raises `uhd::value_error`. The nodes
reflect the build loaded at `make()`; the registers follow `info` after a
rate change.

With the TX beamformer enabled, TX channel 0 is fanned out to all N DACs (DAC
c gets ch0 x w[c]); the other channels of the TX stream are ignored. With the
RX beamformer enabled, **RX channel 0 of the stream is the beam**
`sat16((sum_c x_c w[c] + 2^(14+shift)) >> (15+shift))` and channels 1..N-1
the raw elements 1..N-1. The same angle gives the same weights in both
directions (no conjugate). The daemon resets both to bypass when the claim is
released (device destruction). `tools/rfsoc_bf.py` is the complete Python
example (`tools/README.md`).

## Tests

### Without a board

```sh
build/rfsoc_kernel_check                               # SIMD vs scalar, bit for bit; exit status = mismatches
build/rfsoc_kernel_bench --cpu 1 --pool-cpus 2,3,4,5   # the kernels: SIMD / scalar / UHD, the pool, GS/s
build/rfsoc_dram_bench --dir duplex --n 16 --otw sc16 --cpu sc16 ...   # x86 only; see its header
make -C ../fpga/ip/src/uhd_ip sim-streamer sim-player sim-fmt   # the IP simulations
```

`rfsoc_kernel_check` is the correctness test of `lib/rfsoc_kernels.*`; run
it on every architecture you build for and compare the digests.
`rfsoc_kernel_bench` is what the per-sample work costs on this CPU; pin its
pool workers (`--pool-cpus`, CPUs no other load uses) or the pool rows are not
meaningful. `rfsoc_dram_bench` runs the module's kernels and worker pool
against a packet ring much larger than L3 while a "NIC" thread streams the
DMA traffic at a set rate: whether this host's memory system can carry a
configuration at all, before the board is involved. Everything else is
measured on the board (`benchmark/`).

### Real link: `benchmark/dpdk_rx_test.sh`

On the host PC, with the board daemon running and the 100G link aligned,
from `host/`: `benchmark/dpdk_rx_test.sh` (the installed `uhd-rfsoc`, or
`UHD_RFSOC_MODULE=$PWD/build/libuhd_rfsoc.so` for a build tree). It checks:

1. `uhd_usrp_probe` over DPDK and sensor `cmac_aligned` = true;
2. `benchmark_rate` RX sc16, nports=4: 0 dropped, 0 overruns (fc32 is
   reported, not judged);
3. `rx_samples_to_file` with the test pattern, 100 M samples into `/dev/shm`
   (`num_recv_frames=32768`, ring for the file writer): "Done!" and
   `check_pattern_file.py` BIT-EXACT;
4. `tx_timed_samples` burst ACK (plus a TX `benchmark_rate`, reported);
5. the kernel still resolves the FPGA by ARP on the same port.

NIC counters (`rx_out_of_buffer` = a DPDK queue was full) are printed before
and after. The same steps by hand, for a first bring-up:

```sh
uhd_find_devices --args type=rfsoc                      # broadcast, no root needed: addr=, data_ip=
A=type=rfsoc,addr=<board-ip>
uhd-rfsoc uhd_usrp_probe --args $A --sensor /mboards/0/sensors/cmac_aligned    # must be true
uhd-rfsoc uhd_usrp_probe --args $A --sensor /mboards/0/sensors/adc_pll_locked
uhd-rfsoc rx_samples_to_file --args $A,nports=4,pattern=1,num_recv_frames=32768 \
    --rate 1.25e9 --freq 1e9 --nsamps 100000000 --file /dev/shm/x.dat
tools/check_pattern_file.py /dev/shm/x.dat --nsamps 100000000          # -> BIT-EXACT
uhd-rfsoc rx_timed_samples --args $A,pattern=1 --rate 1.25e9 --nsamps 10001 --secs 1.5
uhd-rfsoc benchmark_rate --args $A,nports=4 --rx_rate 1.25e9 --duration 10 --rx_cpu sc16
uhd-rfsoc tx_waveforms --args $A --rate 1.25e9 --freq 1e9 --wave-type SINE --wave-freq 10e6 --ampl 0.3
uhd-rfsoc tx_timed_samples --args $A --rate 1.25e9 --nsamps 100000 --secs 1.5   # "ACK... success"
```

A rate not in the builds' list is served by the highest build at or below
it, and UHD prints the coerced rate: use that value for
`check_pattern_file.py --tps` when it differs from the tick rate. The checks
use `pattern=1` (Protocol §5): the FPGA's timestamp-keyed test pattern
verifies every byte independent of the ADC input and its clock.

## Known limitations

* Every process that opens the device needs root (DPDK); one process at a time
  can own the 100G port's DPDK queues, and the device is claimed per session anyway.
* No PPS: emulated (see Time above); no multi-board sync.
* TTL: no gated counter, no start-on-trigger; one-beat resolution; one async destination per device
  (`async_port` is the device's, a TX stream cannot pick another while TTL is
  subscribed); `host_ns` is a poll stamp, not a NIC timestamp; the status
  thread naps when idle (~1-3 % of a core, an estimate), but after every
  packet it polls without a nap for `ttl_status_spin_us` (1 ms): with events
  at 1 kHz or more it never naps and takes a whole core. Lower
  `ttl_status_spin_us` (or 0) if that core is needed; `host_ns` then lags
  by up to a nap (table above).
* Timed tuning and gain are software-timed in the daemon (~1 ms), not
  sample-synchronous. After a tune the NCO phases restart together per tile
  (Protocol §3d); across tiles (N = 8, 16) the phase offset is not
  deterministic.
* Timed stream commands closer than a few ms apart: the later one may be late
  (the FPGA holds one command; the daemon queues).
* One RX streamer at a time (see RX); a new TX streamer replaces the old one.
* The top rates that only sc8 (or sc12) fit need the device arg `otw=sc8`
  (`sc12`) before `set_rx_rate` (an application's `set_rx_rate` comes before
  its streamer, so the module cannot know the format otherwise); without it
  the request is served at the fastest sc16 rate.
* RX fc32 is refused on the 512-bit-beat builds (every 4, 8 and 16-channel
  build: udp_streamer would need two FIFO words per clock); TX fc32 works.
* UHD 4.6 has no `multi_usrp::get_user_register`: read the §11 registers back
  with `get_user_settings_iface(chan)->peek32()` (C++) or through the tree.
* On a net_tap vdev `nports` <= 3 (a DPDK 23.11 net_tap bug).
* `sc8` CPU format: only with otw `sc8` (a copy); with any other OTW format it
  is refused with a clear error (UHD 4.6 has no sc16 → sc8 converter).
* OTW sc8/sc12 lose the low bits by design (§10); `check_pattern_file.py
  --otw` can pin a quantised capture's start tick (and the channel offsets)
  only to within one quantisation step's worth of samples.
* TX gain is named `VOP` in dB as reported by the daemon.
