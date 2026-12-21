#!/usr/bin/env python3
"""core_sweep.py -- how few CPUs carry a full-duplex stream without loss.

Counts underflows from the FPGA's events (benchmark_rate stops counting at the
first burst ACK, which every restart after an underflow produces) and leaves
out, but prints, losses in the first second (cold start, AGENTS.md here) and
in the last 16 RX packets (the stop of the stream).


Runs UHD's benchmark_rate (every error threshold 0) with the module's I/O modes
and worker counts on CPU layouts made from this host's topology, and prints per
layout: CPUs its busy threads were given, CPU time they used, and the losses.

  sudo benchmark/core_sweep.py --addr <board-ip> [--only D,B] [--runs 3] [--dur 10]
       [--channels 2 --rate 1250e6 --cpu sc16 --otw sc16] [--module build/libuhd_rfsoc.so]
  benchmark/core_sweep.py --list            # the layouts for this host, nothing is run
  ... --extra 'name;app cpus;device args'   # one more layout (repeatable)

--module is bind-mounted over the installed module inside a private mount
namespace, so the installed file is not touched. During the sweep the CPU
governor is `performance` and other tasks are kept off the layout's cores
(isolate_cpus.sh); both are put back at the end. Needs a board nobody uses.
"""
import argparse, glob, json, os, re, signal, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALLED = [f for d in ("/usr/lib/*", "/usr/lib", "/usr/local/lib", "/usr/local/lib/*")
             for f in glob.glob(d + "/uhd/modules/libuhd_rfsoc.so")]
BENCH = next((f for d in ("/usr/libexec", "/usr/local/libexec", "/usr/lib", "/usr/local/lib")
              for f in glob.glob(d + "/uhd/examples/benchmark_rate")), "benchmark_rate")


def parse_list(s):
    out = []
    for p in s.strip().split(","):
        a, _, b = p.partition("-")
        out += range(int(a), int(b or a) + 1)
    return out


def cores():
    """physical cores as lists of CPUs, in CPU order"""
    seen, out = set(), []
    for c in parse_list(open("/sys/devices/system/cpu/online").read()):
        if c not in seen:
            g = sorted(parse_list(open(f"/sys/devices/system/cpu/cpu{c}/topology/thread_siblings_list").read()))
            seen.update(g)
            out.append(g)
    return out


def fast_first(C):
    """(fast, efficient) cores by cpu_capacity, as the module sorts them
    (dpdk::default_layout); without capacities every core is fast"""
    def cap(g):
        try:
            return int(open(f"/sys/devices/system/cpu/cpu{g[0]}/cpu_capacity").read())
        except OSError:
            return 0
    top = max(map(cap, C))
    fast = [g for g in C if cap(g) * 10 >= top * 9]
    return fast, [g for g in C if g not in fast]


def layouts(C, E=()):
    """name -> (app CPUs, device args) on the fast cores C and the efficient
    cores E. a(k) / b(k): first / last thread of fast core k; core 0 is left to
    the system and the idle EAL main lcore."""
    a, b = (lambda k: C[k][0]), (lambda k: C[k][-1])
    # both directions stay within L3 (host/AGENTS.md "Full-rate duplex")
    small = "tx_max_pkts=256,tx_host_queue_us=0,num_recv_frames=1024"
    base = f"dpdk_main_core={a(0)},{small}"
    L = {"base-default": ("", "")}

    def w(rx, tx):
        if not rx and not tx:
            return "rx_workers=0"
        return (f"rx_workers={len(rx)},worker_cpus={':'.join(map(str, rx))},"
                f"tx_workers={len(tx)},tx_worker_cpus={':'.join(map(str, tx))}")
    inl = f"io_mode=inline,{base}"
    smt = len(C[0]) > 1
    if smt and len(C) >= 6:
        L["base-duplex"] = (f"{a(0)},{a(1)},{b(0)},{b(1)}",
            f"{w([a(2), a(3)], [a(4), a(5), b(5)])},"
            f"dpdk_rx_cores={b(2)},dpdk_tx_core={b(4)},dpdk_rxd=128,nports=4,{small}")
    elif not smt and len(C) >= 9: # the same threads, a core each
        L["base-duplex"] = (f"{a(0)},{a(1)}",
            f"{w([a(4), a(5)], [a(6), a(7), a(8)])},"
            f"dpdk_rx_cores={a(2)},dpdk_tx_core={a(3)},dpdk_rxd=128,nports=4,{small}")
    if smt:
        L["D-1core"] = (f"{a(1)},{b(1)}", f"{inl},{w([], [])}")
        L["D-2core-w"] = (f"{a(1)},{a(2)}", f"{inl},{w([b(1)], [b(2)])}")
    L["D-2core"]   = (f"{a(1)},{a(2)}", f"{inl},{w([], [])}")
    L["D-4core-w"] = (f"{a(1)},{a(2)}", f"{inl},{w([a(3)], [a(4)])}")
    if len(E) >= 4:
        e = lambda k: E[k][0]
        L["D-4core-we"] = (f"{a(1)},{a(2)}", f"{inl},{w([e(0)], [e(1)])}") # efficient workers
        L["D-eff"]      = (f"{e(0)},{e(1)}", f"{inl},{w([e(2)], [e(3)])}") # nothing on a fast core
    if len(C) >= 6:
        sp = f"dpdk_rx_cores={a(1)},dpdk_tx_core={b(1) if smt else a(0)},{small}"
        sp += f",dpdk_main_core={a(0) if smt else a(2)}"
        L["B-auto"] = (f"{a(2)},{a(3)}", f"{sp},rx_workers=auto,worker_cpus={a(4)}:{a(5)},nports=4,dpdk_rxd=128")
        sh = f"io_mode=shared,dpdk_rx_cores={a(1)},{base},nports=4,dpdk_rxd=128"
        L["A-3core"]   = (f"{a(2)},{a(3)}", f"{sh},{w([], [])}")
        L["A-5core-w"] = (f"{a(2)},{a(3)}", f"{sh},{w([a(4)], [a(5)])}")
    L["C-D-2core"] = (L["D-2core"][0], L["D-2core"][1] + ",io_nap_us=20,worker_spin_us=20,tx_spin_us=0")
    return L


def used_cpus(app, args):
    d = dict(x.split("=", 1) for x in args.split(",") if "=" in x)
    s = set(parse_list(app)) if app else set()
    ls = lambda k: [int(x) for x in d.get(k, "").split(":") if x]
    if d.get("io_mode") != "inline":
        s.update(ls("dpdk_rx_cores"))
        if d.get("io_mode") != "shared":
            s.update(ls("dpdk_tx_core"))
    if d.get("rx_workers") != "0":
        s.update(ls("worker_cpus") + ls("tx_worker_cpus"))
    return s


def threads(pid):
    out = {}
    for t in glob.glob(f"/proc/{pid}/task/*"):
        try:
            f = open(t + "/stat").read()
        except OSError:
            continue
        name = f[f.index("(") + 1:f.rindex(")")]
        v = f[f.rindex(")") + 2:].split()
        out[t.rsplit("/", 1)[1]] = (name, int(v[11]) + int(v[12]), int(v[36]))
    return out


def busy_ticks():
    """per CPU: ticks not idle"""
    out = {}
    for l in open("/proc/stat"):
        m = re.match(r"cpu(\d+) (.*)", l)
        if m:
            v = list(map(int, m[2].split()))
            out[int(m[1])] = sum(v[:8]) - v[3] - v[4]
    return out


def run(name, app, args, o, k):
    a = f"type=rfsoc,addr={o.addr},channels={o.channels}" + (f",otw={o.otw}" if o.otw != "sc16" else "")
    if app:
        a += ",app_cpus=" + app.replace(",", ":")
    if args:
        a += "," + args
    if o.dev_args:
        a += "," + o.dev_args
    ch = ",".join(map(str, range(o.channels)))
    cmd = [BENCH, "--args", a, "--duration", str(o.dur)]
    for d in o.dirs.split(","):
        cmd += [f"--{d}_rate", str(o.rate), f"--{d}_channels", ch, f"--{d}_cpu", o.cpu, f"--{d}_otw", o.otw]
    for t in ("overrun", "underrun", "drop", "seq"):
        cmd += [f"--{t}-threshold", "0"]
    env = dict(os.environ, UHD_RFSOC_RX_STATS="1", UHD_RFSOC_TX_STATS="1")
    if o.module and not INSTALLED:
        env["UHD_MODULE_PATH"] = o.module
    elif o.module:
        sh = 'mount --bind "$0" "$1" && shift && exec "$@"'
        cmd = ["unshare", "-m", "--propagation", "private", "sh", "-c", sh, o.module, INSTALLED[0]] + cmd
    log = f"{o.out}/{name}_{k}.log"
    with open(log, "w") as f:
        f.write(" ".join(cmd) + "\n")
        f.flush()
        p = subprocess.Popen(cmd, stdout=f, stderr=subprocess.STDOUT, env=env)
        # CPU time over the middle of the stream
        t_end, s0 = time.time() + max(150, o.dur + 90), None
        while p.poll() is None and time.time() < t_end:
            time.sleep(0.25)
            if s0 is None:
                # benchmark_rate names its stream threads when it starts them
                if any(t[0].startswith("bmark_") for t in threads(p.pid).values()):
                    time.sleep(2)
                    s0, t0, b0 = threads(p.pid), time.time(), busy_ticks()
                    time.sleep(max(1.0, o.dur - 4))
                    s1, t1, b1 = threads(p.pid), time.time(), busy_ticks()
        if p.poll() is None:
            p.kill()
        rc = p.wait()
    txt = open(log).read()
    num = lambda s: int((re.search(re.escape(s) + r"\s+(\d+)", txt) or [0, -1])[1])
    r = dict(name=name, run=k, rc=rc, rx=num("Num received samples:"), drop=num("Num dropped samples:"),
             ovr=num("Num overruns detected:"), tx=num("Num transmitted samples:"), seq=num("Num sequence errors (Rx):"),
             undr=num("Num underruns detected:"), late=num("Num late commands:"), tmo=num("Num timeouts (Rx):"))
    # the FPGA's own count: benchmark_rate stops counting at the first burst ACK,
    # which every restart after an underflow produces
    ev = re.search(r"events from the FPGA: (\d+) underflow, (\d+) late", txt)
    r["fpga_undr"], r["fpga_late"] = (int(ev[1]), int(ev[2])) if ev else (-1, -1)
    nom = o.rate * o.channels * o.dur
    r["rx_pct"], r["tx_pct"] = 100 * r["rx"] / nom, 100 * r["tx"] / nom
    if s0:
        hz = os.sysconf("SC_CLK_TCK") * (t1 - t0)
        r["threads"] = sorted(([s1[t][0], s1[t][2], round(100 * (s1[t][1] - s0[t][1]) / hz)] for t in s1 if t in s0),
                              key=lambda x: -x[2])
        r["threads"] = [t for t in r["threads"] if t[2] >= 1]
        r["cpu"] = sum(t[2] for t in r["threads"]) / 100
        # what the rest of the machine used meanwhile, in CPUs
        r["other"] = round(sum(b1[c] - b0[c] for c in b1) / hz - r["cpu"], 2)
    need = [x for x in ("rx", "tx") if x in o.dirs.split(",")]
    # cold start: losses in the first second do not count (AGENTS.md here); a
    # module that does not report them apart has every loss counted
    tc = re.search(r"losses in the first second: (\d+)", txt)
    rg = re.search(r"gaps in the samples: (\d+) in the first second, (\d+) later, (\d+) in the last", txt)
    r["tx_cold"], r["rx_cold"] = int(tc[1]) if tc else 0, int(rg[1]) if rg else 0
    r["tx_late"] = r["fpga_undr"] + r["fpga_late"] - r["tx_cold"]
    r["rx_late"] = int(rg[2]) if rg else max(r["ovr"], int(r["drop"] > 0))
    # the stop: benchmark_rate stops the stream while it receives, and a packet
    # just before the last one may be missing then, in every io_mode
    r["rx_stop"] = int(rg[3]) if rg else 0
    done = "Benchmark complete" in txt and all(r[x + "_pct"] > 99 for x in need)
    r["clean"] = done and not any(r[x + "_late"] for x in need)
    return r


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--addr")
    p.add_argument("--only", default="", help="comma list: layouts whose name starts with one of these")
    p.add_argument("--runs", type=int, default=3)
    p.add_argument("--dur", type=int, default=10)
    p.add_argument("--channels", type=int, default=2)
    p.add_argument("--rate", type=float, default=1250e6)
    p.add_argument("--cpu", default="sc16")
    p.add_argument("--otw", default="sc16")
    p.add_argument("--dirs", default="rx,tx")
    p.add_argument("--module", default=os.path.join(HERE, "../build/libuhd_rfsoc.so"))
    p.add_argument("--extra", action="append", default=[])
    p.add_argument("--dev-args", default="", help="device args of every run (dpdk_port=, host_data_mac= ...)")
    p.add_argument("--add-args", default="", help="device args appended to every layout but base-default")
    p.add_argument("--out", default="/tmp/uhd_rfsoc_core_sweep")
    p.add_argument("--as-is", action="store_true", help="leave the governor and the other tasks alone")
    p.add_argument("--list", action="store_true")
    o = p.parse_args()
    C = cores()
    L = layouts(*fast_first(C))
    if o.only:
        L = {k: v for k, v in L.items() if any(k.startswith(x) for x in o.only.split(","))}
    if o.only == "none":
        L = {}
    for e in o.extra:
        n, app, args = e.split(";")
        L[n] = (app, args)
    if o.add_args:
        L = {k: (v[0], v[1] + "," + o.add_args if v[1] else v[1]) for k, v in L.items()}
    core_of = {c: i for i, g in enumerate(C) for c in g}
    if o.list:
        for n, (app, args) in L.items():
            u = used_cpus(app, args)
            print(f"{n:14s} {len(u):2d} CPUs on {len({core_of[c] for c in u})} cores  app={app or '-'}  {args}")
        return 0
    if os.geteuid() or not o.addr or not (INSTALLED or o.module):
        sys.exit("needs root, --addr and a module")
    o.module = os.path.realpath(o.module) if o.module else ""
    os.makedirs(o.out, exist_ok=True)
    gov = {g: open(g).read() for g in glob.glob("/sys/devices/system/cpu/cpu*/cpufreq/scaling_governor")}
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    iso = os.path.join(HERE, "../tools/isolate_cpus.sh")
    bad = 0
    try:
        for g in gov if not o.as_is else ():
            open(g, "w").write("performance")
        for n, (app, args) in L.items():
            u = used_cpus(app, args)
            allc = {c for g in C for c in g}
            hk = {c for c in allc if core_of[c] not in {core_of[x] for x in u}} or (allc - u)
            if u and not o.as_is:
                subprocess.run([iso, "apply", ",".join(map(str, sorted(hk)))], stdout=subprocess.DEVNULL)
                os.sched_setaffinity(0, hk)
            rs = []
            for k in range(1, o.runs + 1):
                # the module reads a narrowed affinity as the user's choice
                if not u and not o.as_is:
                    subprocess.run([iso, "restore"], stdout=subprocess.DEVNULL)
                    os.sched_setaffinity(0, allc)
                r = run(n, app, args, o, k)
                r["cpus"], r["cores"] = len(u), len({core_of[c] for c in u})
                rs.append(r)
                open(o.out + "/results.jsonl", "a").write(json.dumps(r) + "\n")
                print(f"{n:14s} {r['cpus']:2d} CPUs/{r['cores']} cores run {k}: {'CLEAN' if r['clean'] else 'LOSS '} "
                      f"rx {r['rx_pct']:.2f}% drop {r['drop']} O {r['ovr']} | tx {r['tx_pct']:.2f}% U {r['fpga_undr']} "
                      f"L {r['fpga_late']} | cold rx {r['rx_cold']} tx {r['tx_cold']} stop {r['rx_stop']} | CPU {r.get('cpu', 0):.2f} other {r.get('other', 0):.2f}  {r.get('threads')}", flush=True)
            bad += sum(not r["clean"] for r in rs)
    finally:
        if not o.as_is:
            subprocess.run([iso, "restore"], stdout=subprocess.DEVNULL)
        for g, v in gov.items():
            open(g, "w").write(v)
    return min(bad, 100)


if __name__ == "__main__":
    sys.exit(main())
