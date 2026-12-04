# host/tools — what a user runs

The tools for day-to-day use. Tests of the whole system on the board are in
`../benchmark/`.

## The wrapper

`uhd-rfsoc <app> [args]` runs a UHD application with the module:

- as root (`sudo -E`);
- with the installed module loaded (`UHD_RFSOC_MODULE=<file>` for a build
  tree instead);
- with UHD example names such as `benchmark_rate` looked up in
  `/usr/libexec/uhd/examples`.

`cmake --install` puts a copy on `/usr/local/bin`. The one here works from
the source tree, with the module in `../build/`.

## Checks that need no board

| tool | what |
|---|---|
| `check_pattern_file.py <capture...>` | bit-exact check of an `rx_samples_to_file` capture (or a TX dump) against the FPGA's test pattern, in any wire format (`--otw`) and channel set (`--chans`, `--interleaved`) |
| `rfsoc_kernel_check` (built) | the SIMD conversion kernels against the scalar ones, bit for bit. Exit status = mismatches. The printed digest must be the same on x86 and aarch64 |
| `rfsoc_kernel_bench` (built) | what the per-sample work costs on this CPU: SIMD, scalar, UHD's own converter, and the worker pool (pin the pool with `--pool-cpus`) |
| `rfsoc_ttl_check` (built) | no board: the TTL status packet parser and loss accounting (`lib/rfsoc_ttl.hpp`) against the packet the FPGA simulation produced (`tb_ttl.sv`'s `ttl_status.hex`) and altered copies; the status queue (`lib/rfsoc_status.hpp`): the dispatch and a stock (pre-TTL) TX streamer's rule given the packet, the TTL ring's overflow, one `host_ns` stamp per poll, events before the subscribe not counted lost, the daemon's `info` of TTL revisions 0/1/2, the input pin roles (`ttl_pins`: PMOD0 on a TTL image, PMOD1 on older ones) and the timed-output API (`ttl::out`: command builders, event lists, the `get_ttl_out` / queue replies), and the handover stress (a status thread and 300 TX streamers opened and closed while TTL and FC packets flow, a TX streamer before the thread's first round, a port reconfiguration, two TX streamers, the device closed with one open: never two pollers, nothing lost or seen twice, credit in every session). Exit status = failures |
| `ttl_out_check.py --selftest` / `ttl_loop_check.py --selftest` | the two timed-TTL-output tools below against an in-process daemon (the daemon's `ControlCore` and TCP server on its tests' register model of the outputs) and a fake device with known answers (jumper map, latency C, glitch filter, host round trip), both with the daemon's 20 ns rule live (the tools take its floor from `get_ttl_out min_pin_ticks` and never go below it) and the pin rule (`ttl_pin_safety.py`), each with negative cases (pins driven from outside, Ctrl-C while a pin is driven, a periodic signal on an input); also run by `rfsoc/server/tests/test_ttl_out.py` |
| `rfsoc_dram_bench` (built, x86 only) | whether this host's memory system can carry a configuration at all, before a board is involved. Pin every thread (see its header) |

## With a board

| tool | what |
|---|---|
| `rfsoc_bf.py --args ... [--rx] --angle\|--weights ... --enable` | steer the TX or RX beamformer and read it back (`--check`). `--rx --capture N` checks the RX beam bit for bit on real ADC data (needs `w[0] = 0`) |
| `uhd_smoke.py --args ...,pattern=1` | a Python `MultiUSRP` smoke test: receive, a timed capture and `send_waveform`, all bit-exact against the pattern |
| `ttl_check.py --addr ... [--inputs auto\|MASK] [--active-secs S] [--stream rx,tx] [--storm] [--retune R] [--pins-quiet 0xff] [--drift S] [--wakeup N] [--all] [--json F] [--raw-dump DIR]` | the TTL event inputs. First (reported) every input's both edges enabled for `--active-secs` (1 s; 3 s with `--inputs auto`, the default) and ONE line: "active inputs: PMOD0_0 (120 edges, 40/s), ..." or "none" -- the wired input pins, named by the daemon's `ttl_pins` (PMOD0 on an image with timed TTL outputs, PMOD1 on earlier unpublished ones and daemons without the key). Then, with the FPGA's test generator (auto: on every input that did not toggle -- all eight PMOD0 inputs when none did; `--inputs MASK`: those): exact event spacing, counters against the events, arrival jitter (no stream); the same during an RX stream and during a TX stream of zeros, each after an events-off control run of the stream (either run unclean fails the check, and the line says which: only with events = TTL disturbs the stream, the events-off run = the stream itself fails); an overflow on purpose with the loss accounting closed exactly; a retune and back (one generation per base, two holds with the daemon's release check `ok`, the blind intervals from `hold_log`, absolute times monotonic from `time_bases`; a rate change the daemon served by a reload is reported as such and fails the check (the hold was not exercised); `--all` retunes to a rate from `get_ttl retune_rates`, none: NOT RUN on the final line); a generation missing from `time_bases` after 3 re-reads is reported as unresolvable; real pins quiet (judged) or watched (`--pins`, reported); host-vs-board clock drift and the blocking-read wake-up (reported). No control call while a stream runs; events stored raw and parsed after the stream. Any exception in a check is that check's FAIL line; `--json` is written all the same. After every check the evidence chain (FPGA `ttl_pkts` -> NIC status queue -> poller -> ring -> consumer -> tracker), judged: the first link that loses packets is named; a changed `get_ttl epoch` across a check (the player's CMAC side was reset: its counters restarted at 0) is said, and the FPGA count is then a lower bound (replaces tcpdump, which cannot see the DPDK queues). `--raw-dump DIR`: per check, the raw event strings and the daemon's `time_bases` / `hold_log` / `fpga_status` / `stats` before and after, and the module's raw packet dump (`UHD_RFSOC_TTL_DUMP=DIR/ttl_dump.bin`) decoded per check (packets, sequence gaps, rejected) and counted in the chain |
| `ttl_out_check.py --addr ... status\|enable M\|set M V\|at T M V\|pulse T M W\|check [--hold S] [--json F]` | the timed TTL outputs (ZCU216: output j = PMOD1_j) through the daemon's control port, no UHD. `status` needs no claim; `at` / `pulse` take T in ticks or `+secs` from now. The daemon's safe state (flushed, levels 0, OE 0) follows the claim's end unless it runs with `--keep-ttl-out`: `--hold S` keeps the claim S seconds. Every command follows the pin rule (`ttl_pin_safety.py`): OE 0, each pin read back with OE 0 for 3 s (an undriven ZCU216 PMOD1 pin reads steady high; low or changing: driven from outside, reported, never enabled), a level before its OE, one pin at a time, OE 0 on every exit (Ctrl-C, SIGTERM). `check` (judged, nothing wired): each safe pin driven alone with 1 and 0 read back from its pad, then with OE 0 the levels, a batch at now + 50 ms executed on time with LAST and the levels after it, the narrowest pulse the daemon takes (`min_pin_ticks`, beat-rounded) executed and one a tick narrower refused, a late event dropped / applied (applied: in EXECUTED and LATE, `late_applied` +1, PUSHED = EXECUTED + `late_dropped` + FLUSHED + QUEUED), a flush, an out-of-order batch refused whole, the safe state after the claim -- `TTL_OUT_CHECK PASS/FAIL`. An image without outputs: its reason, exit 2 |
| `ttl_loop_check.py --addr ... [--pulses 100] [--max-width-beats 8] [--d-us adaptive\|20,50,...] [--d-max-us 200000] [--reps 20] [--json F]` | PMOD1 outputs jumpered to PMOD0 inputs (any pairs), under the pin rule (`ttl_pin_safety.py`: only pins read steady high with OE 0 for 3 s are driven, one at a time, OE 0 on exit): the map (each output pulsed alone, 3 pulses; an input is its jumper only when exactly its 6 edges follow the toggles within 50 us and it was quiet while every output was idle -- an input driven from outside -- an external TTL source -- is reported, never mapped: the same rule for every input), C = input stamp - scheduled T over `--pulses` pulses (mean, min, max, spread; minus `latency_ticks`) judged on every pulse seen and none late, the narrowest pulse width that survives, swept from the daemon's floor (`min_pin_ticks`) up (reported), and the host's reaction time: an input edge read, its output answered at edge + D, D adaptive (doubling from 20 us until never late, up to `--d-max-us`, then bisected to 10 %) or the `--d-us` ladder: the smallest D never late (drop mode, the LATE counter) with the event-to-host delay (reported) |
| `uhd_semantics.py --args ...,pattern=1` | USRP behaviour through the Python API: late commands, `num_more` chains, command order, tuning, antennas, sensors, timed commands and more |

Run them through the wrapper, from `host/`:

```sh
uhd-rfsoc python3 tools/uhd_smoke.py --args type=rfsoc,addr=<board-ip>,pattern=1
```

### TTL wiring test (ZCU216)

One input wire and one output wire: a TTL source on any PMOD0 signal pin
(input i = PMOD0_i), and one jumper from a PMOD1 signal pin (output j =
PMOD1_j) to another PMOD0 pin. 3.3 V logic on the PMOD headers, never 5 V,
and a ground wire to a PMOD ground pin with every signal. From the top of
the checkout:

```sh
python3 host/tools/ttl_out_check.py --addr <board-ip> check     # the outputs; nothing wired needed
sudo -E uhd-rfsoc /usr/bin/python3 host/tools/ttl_check.py --addr <board-ip> --inputs auto
sudo -E uhd-rfsoc /usr/bin/python3 host/tools/ttl_loop_check.py --addr <board-ip>
```

`ttl_check.py --inputs auto` names the wired inputs and checks the event
path with the FPGA's test generator. `ttl_loop_check.py` finds the jumper,
then measures the output-to-input delay and the narrowest pulse that
survives. No tool enables a PMOD1 pin that something else drives (a pin
that does not read steady high with its output off).

## For full-rate runs

`isolate_cpus.sh apply <housekeeping CPUs> | restore | status` moves every
other task, kernel workqueue and movable interrupt to the given CPUs. The
change lasts until `restore` or a reboot.
