"""Board-local configuration of the uhd-rfsoc daemon (Protocol §1).

No IP address is written into the code. What the daemon needs to know:

* the board's management address (control, discovery): NOT configured. Every
  reply carries the address the request arrived on (discovery: IP_PKTINFO of
  the datagram, else the route back to the asker; control: the TCP socket's
  local address), so a DHCP change of the LAN address needs nothing.
  `--mgmt-ip` overrides it (e.g. behind NAT).
* the FPGA's 100G data IP and MAC: the FPGA has no DHCP, and the PC's 100G
  port (host/setup_cx5.sh <iface> <addr/prefix>) must sit on the same subnet,
  so these are configuration, read from a small file on the board:

      data_ip  = <fpga data ip>     required in hardware mode
      data_mac = <fpga data mac>    optional: derived from the board's eth0 MAC
      name     = <device name>      optional: discovery name (default: the board,
                                    e.g. zcu216 or rfsoc4x2)
      keep_ttl_out = 0 | 1          optional (ZCU216 TTL builds): 1 = the timed TTL outputs keep
                                    their levels and OE at claim end and exit
                                    (default 0: levels 0, OE 0, every pin high-Z)

  `key = value` lines, `#` comments. Searched in this order:
  $UHD_RFSOC_CONF, <this directory>/uhd_rfsoc.conf, /etc/uhd_rfsoc.conf.
  uhd_rfsoc.conf is git-ignored; uhd_rfsoc.conf.example documents it.
  Command-line `--data-ip` / `--data-mac` / `--name` override the file.

The host learns all of it from discovery / `info` (data_ip=, data_mac=).
"""
from __future__ import annotations

import ipaddress
import os
import re
from typing import Dict, List, Optional, Tuple

HERE = os.path.dirname(os.path.abspath(__file__))
CONF_NAME = "uhd_rfsoc.conf"
KEYS = ("data_ip", "data_mac", "name", "clock_source", "keep_ttl_out")
CLOCK_SOURCES = ("internal", "external")
_MAC_RE = re.compile(r"^[0-9a-f]{2}(:[0-9a-f]{2}){5}$")


class ConfigError(ValueError):
    pass


def config_paths() -> List[str]:
    out = []
    if os.environ.get("UHD_RFSOC_CONF"):
        out.append(os.environ["UHD_RFSOC_CONF"])
    out += [os.path.join(HERE, CONF_NAME), os.path.join("/etc", CONF_NAME)]
    return out


def parse(text: str, where: str = "<config>") -> Dict[str, str]:
    cfg: Dict[str, str] = {}
    for n, raw in enumerate(text.splitlines(), 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        if "=" not in line:
            raise ConfigError(f"{where}:{n}: expected 'key = value', got {raw.strip()!r}")
        k, v = (x.strip() for x in line.split("=", 1))
        if k not in KEYS:
            raise ConfigError(f"{where}:{n}: unknown key {k!r} (known: {', '.join(KEYS)})")
        cfg[k] = v
    if "data_ip" in cfg:
        cfg["data_ip"] = check_ip(cfg["data_ip"], f"{where}: data_ip")
    if "data_mac" in cfg:
        cfg["data_mac"] = check_mac(cfg["data_mac"], f"{where}: data_mac")
    if "clock_source" in cfg:
        cfg["clock_source"] = check_clock_source(cfg["clock_source"], f"{where}: clock_source")
    if "keep_ttl_out" in cfg:
        cfg["keep_ttl_out"] = "1" if check_bool(cfg["keep_ttl_out"], f"{where}: keep_ttl_out") else "0"
    return cfg


def check_bool(s: str, what: str) -> bool:
    v = str(s).strip().lower()
    if v in ("1", "yes", "true", "on"):
        return True
    if v in ("0", "no", "false", "off"):
        return False
    raise ConfigError(f"{what}: {s!r} is not 0|1 (yes|no, true|false, on|off)")


def keep_ttl_out(arg: bool = False, config: Optional[str] = None) -> Tuple[bool, str]:
    """Whether the timed TTL outputs (ttl_out.py) keep their levels and OE at claim
    end and daemon exit (else: flush, levels 0, OE 0 -- every pin high-Z).
    --keep-ttl-out over the config key keep_ttl_out, default no."""
    if arg:
        return True, "--keep-ttl-out"
    cfg, where = load(config)
    if cfg.get("keep_ttl_out"):
        return cfg["keep_ttl_out"] == "1", str(where)
    return False, "default"


def load(path: Optional[str] = None) -> Tuple[Dict[str, str], Optional[str]]:
    """-> (settings, the file they came from or None). An explicit `path`
    must exist; the search list may come up empty."""
    paths = [path] if path else config_paths()
    for p in paths:
        if os.path.isfile(p):
            with open(p) as f:
                return parse(f.read(), p), p
        if path:
            raise ConfigError(f"{p}: no such file")
    return {}, None


def check_clock_source(s: str, what: str = "clock source") -> str:
    s = s.strip().lower()
    if s not in CLOCK_SOURCES:
        raise ConfigError(f"{what}: {s!r} is not one of {', '.join(CLOCK_SOURCES)}")
    return s


def clock_source(arg: Optional[str] = None, config: Optional[str] = None) -> Tuple[str, str]:
    """The LMK04828's reference: command line over config file, default
    "external" (the reference input, e.g. a GPSDO's 10 MHz; the LMK04828
    falls back to the board's own oscillator by itself when there is none);
    "internal" = the oscillator only. -> (source, where it came from)."""
    if arg:
        return check_clock_source(arg, "--clock-source"), "--clock-source"
    cfg, where = load(config)
    if cfg.get("clock_source"):
        return cfg["clock_source"], str(where)
    return "external", "default"


def check_ip(s: str, what: str = "IP") -> str:
    try:
        return str(ipaddress.IPv4Address(s.strip()))
    except (ipaddress.AddressValueError, ValueError):
        raise ConfigError(f"{what}: bad IPv4 address {s!r}")


def check_mac(s: str, what: str = "MAC") -> str:
    m = s.strip().lower().replace("-", ":")
    if not _MAC_RE.match(m):
        raise ConfigError(f"{what}: bad MAC {s!r}")
    return m


def derived_mac(ifaces=("eth0", "end0", "enp0s0")) -> Optional[str]:
    """A locally administered unicast MAC made from the board's own LAN MAC
    (first octet: bit 1 set, bit 0 clear): unique per board, stable, and
    never equal to the LAN MAC itself, which is universally administered."""
    for iface in ifaces:
        try:
            with open(f"/sys/class/net/{iface}/address") as f:
                b = bytes.fromhex(f.read().strip().replace(":", ""))
        except (OSError, ValueError):
            continue
        if len(b) != 6 or not any(b):
            continue
        b = bytes([(b[0] | 0x02) & 0xFE]) + b[1:]
        return ":".join("%02x" % x for x in b)
    return None


def resolve(data_ip: Optional[str], data_mac: Optional[str], name: Optional[str],
            config: Optional[str] = None
            ) -> Tuple[str, str, Optional[str], str]:
    """Command line over config file over derivation.
    -> (data_ip, data_mac, name, how: a one-line description for the log);
    name is None when neither gives one (the daemon then names the device
    after the board).
    ConfigError when no data IP is configured, or no data MAC can be derived."""
    cfg, where = load(config)
    src = []
    ip = data_ip or cfg.get("data_ip")
    if data_ip:
        ip = check_ip(data_ip, "--data-ip")
        src.append("data_ip from --data-ip")
    elif ip:
        src.append(f"data_ip from {where}")
    else:
        raise ConfigError(
            "no FPGA data IP configured: put 'data_ip = <fpga data ip>' (an "
            "address on the subnet of the PC's 100G port) into "
            f"{' or '.join(config_paths()[-2:])} (see {CONF_NAME}.example; "
            "rfsoc/setup_board.sh creates it), or pass --data-ip")
    if data_mac:
        mac = check_mac(data_mac, "--data-mac")
        src.append("data_mac from --data-mac")
    elif cfg.get("data_mac"):
        mac = cfg["data_mac"]
        src.append(f"data_mac from {where}")
    else:
        mac = derived_mac()
        if not mac:
            raise ConfigError("no FPGA data MAC: set 'data_mac' in the config file or "
                              "pass --data-mac (no eth0 MAC to derive one from)")
        src.append("data_mac derived from the eth0 MAC")
    nm = name or cfg.get("name") or None
    return ip, mac, nm, "; ".join(src)
