#!/usr/bin/env python3
"""Local scoped DNS blocker and policy daemon. No third-party dependencies."""
import argparse
import datetime as dt
import json
import os
import re
import socket
import stat
import struct
import subprocess
import tempfile
import threading
import time
from pathlib import Path

BASE = Path("/Library/Application Support/SFW Mode")
RESOLVERS = Path("/etc/resolver")
MARKER = "# Managed by SFW Mode v1\n"
PORT = 15353
MAX_CONFIG = 65536
MAX_DOMAINS = 200
DOMAIN = re.compile(r"(?=.{1,253}\Z)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?\Z")
CLOCK = re.compile(r"(?:[01][0-9]|2[0-3]):[0-5][0-9]\Z")
MAC = re.compile(r"(?:[0-9a-f]{1,2}:){5}[0-9a-f]{1,2}\Z")

def parse_config(raw):
    cfg = json.loads(raw)
    if not isinstance(cfg, dict):
        raise ValueError("Invalid configuration")
    mode = cfg.get("mode")
    if mode not in ("auto", "always", "off"):
        raise ValueError("Invalid mode")
    days = cfg.get("days")
    if not isinstance(days, list) or any(type(d) is not int or not 1 <= d <= 7 for d in days):
        raise ValueError("Invalid weekdays")
    for key in ("start", "end"):
        if not isinstance(cfg.get(key), str) or not CLOCK.fullmatch(cfg[key]):
            raise ValueError("Times must use HH:mm")
    if type(cfg.get("schedule_enabled")) is not bool:
        raise ValueError("Invalid schedule setting")
    if cfg["schedule_enabled"] and cfg["start"] == cfg["end"]:
        raise ValueError("Start and end must differ")
    networks = cfg.get("networks")
    if not isinstance(networks, list) or len(networks) > 30 or any(
        not isinstance(n, str) or not re.fullmatch(r"[0-9.]{7,15}\|(?:[0-9a-f]{2}:){5}[0-9a-f]{2}", n)
        for n in networks
    ):
        raise ValueError("Invalid network fingerprints")
    return cfg

def parse_domains(raw):
    """Parse domains.txt: one domain per line, '#' starts a comment.

    Invalid lines are skipped and reported rather than rejecting the file, so one typo
    in a hand-edited list does not stop the other domains from being blocked.
    Returns (sorted domains, errors).
    """
    clean, invalid, errors = set(), [], []
    for number, line in enumerate(raw.decode("utf-8").splitlines(), 1):
        domain = line.split("#", 1)[0].strip().lower().removeprefix("*.").rstrip(".")
        if not domain:
            continue
        if not DOMAIN.fullmatch(domain) or domain.endswith((".local", ".localhost")):
            invalid.append(str(number))
        elif len(clean) < MAX_DOMAINS or domain in clean:
            clean.add(domain)
        else:
            errors = [f"domains.txt: more than {MAX_DOMAINS} domains; ignoring the rest"]
    if invalid:
        errors.insert(0, "domains.txt: ignored invalid line(s) " + ", ".join(invalid[:5]) +
                      (", …" if len(invalid) > 5 else ""))
    return sorted(clean), errors

def schedule_active(cfg, now):
    if not cfg["schedule_enabled"]:
        return False
    t = now.strftime("%H:%M")
    today = now.isoweekday()
    previous = (today - 2) % 7 + 1
    start, end = cfg["start"], cfg["end"]
    if start < end:
        return today in cfg["days"] and start <= t < end
    return (today in cfg["days"] and t >= start) or (previous in cfg["days"] and t < end)

def desired(cfg, now, network):
    if cfg["mode"] == "off":
        return set(), "Paused"
    if cfg["mode"] == "always":
        return set(cfg["domains"]), "Always block"
    reasons = []
    if schedule_active(cfg, now):
        reasons.append("Schedule")
    if network and network in cfg["networks"]:
        reasons.append("Network")
    return (set(cfg["domains"]) if reasons else set()), " + ".join(reasons) or "Outside policy"

def command(*args):
    return subprocess.run(args, capture_output=True, text=True, timeout=2, check=False).stdout

def network_fingerprint():
    # IPv4 default gateway plus cached MAC; no active network probes.
    try:
        route = command("/sbin/route", "-n", "get", "default")
        match = re.search(r"^\s*gateway:\s*([0-9.]+)\s*$", route, re.M)
        iface = re.search(r"^\s*interface:\s*(\S+)\s*$", route, re.M)
        if not match or not iface or not re.fullmatch(r"en[0-9]+", iface[1]):
            return None
        gateway = match[1]
        arp = command("/usr/sbin/arp", "-n", gateway)
        m = re.search(r"\bat\s+([0-9a-f:]+)\s+on\s+" + re.escape(iface[1]) + r"\b", arp, re.I)
        if m and MAC.fullmatch(m[1].lower()):
            return gateway + "|" + ":".join(part.zfill(2) for part in m[1].lower().split(":"))
    except (OSError, subprocess.SubprocessError):
        pass
    return None

def read_owned(path, uid):
    # Never follow a user-controlled symlink or read a device/FIFO as root.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        st = os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid or st.st_size > MAX_CONFIG:
            raise ValueError("Invalid configuration file")
        raw = f.read(MAX_CONFIG + 1)
        if len(raw) > MAX_CONFIG:
            raise ValueError("Configuration too large")
        return raw

def read_config(path, uid):
    return parse_config(read_owned(path, uid))

def response(packet):
    """Return an NXDOMAIN response for a single ordinary DNS question."""
    if len(packet) < 17:
        return None
    tx, flags, qd, _, _, _ = struct.unpack("!6H", packet[:12])
    if flags & 0xF800 or qd != 1:
        return None
    pos = 12
    while pos < len(packet):
        length = packet[pos]
        pos += 1
        if length == 0:
            break
        if length > 63 or pos + length > len(packet) or pos + length > 267:
            return None
        pos += length
    else:
        return None
    if pos + 4 > len(packet):
        return None
    return struct.pack("!6H", tx, 0x8083 | (flags & 0x0100), 1, 0, 0, 0) + packet[12:pos+4]

TCP_DEADLINE = 2.0
TCP_CLIENTS = 16

def recv_exact(conn, count, deadline=None):
    """Read exactly count bytes; with a monotonic deadline, the whole read is bounded, not each recv."""
    data = bytearray()
    while len(data) < count:
        if deadline is not None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None
            conn.settimeout(remaining)
        part = conn.recv(count - len(data))
        if not part:
            return None
        data += part
    return bytes(data)

class DNS:
    def __init__(self, port):
        self.udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.slots = threading.BoundedSemaphore(TCP_CLIENTS)
        self.threads = []
        try:
            self.udp.bind(("127.0.0.1", port))
            self.tcp.bind(("127.0.0.1", port))
            self.tcp.listen(16)
        except Exception:
            self.udp.close()
            self.tcp.close()
            raise
    def start(self):
        self.threads = [threading.Thread(target=self.udp_loop, daemon=True),
                        threading.Thread(target=self.tcp_loop, daemon=True)]
        for thread in self.threads:
            thread.start()
    def alive(self):
        return bool(self.threads) and all(t.is_alive() for t in self.threads)
    def udp_loop(self):
        while True:
            try:
                data, addr = self.udp.recvfrom(65535)
                reply = response(data)
                if reply:
                    self.udp.sendto(reply, addr)
            except OSError:
                time.sleep(0.05)  # e.g. ENOBUFS; keep serving instead of letting the thread die
    def tcp_loop(self):
        while True:
            try:
                conn, _ = self.tcp.accept()
            except OSError:
                time.sleep(0.05)  # e.g. EMFILE or ECONNABORTED
                continue
            # A slow client holds only its own slot; when all slots are taken, drop the newcomer.
            if not self.slots.acquire(blocking=False):
                conn.close()
                continue
            try:
                threading.Thread(target=self.tcp_client, args=(conn,), daemon=True).start()
            except RuntimeError:
                self.slots.release()
                conn.close()
    def tcp_client(self, conn):
        try:
            with conn:
                deadline = time.monotonic() + TCP_DEADLINE
                prefix = recv_exact(conn, 2, deadline)
                if prefix:
                    data = recv_exact(conn, struct.unpack("!H", prefix)[0], deadline)
                    reply = response(data) if data else None
                    if reply:
                        conn.settimeout(max(deadline - time.monotonic(), 0.01))
                        conn.sendall(struct.pack("!H", len(reply)) + reply)
        except OSError:
            pass
        finally:
            self.slots.release()

def resolver_content(domain):
    return MARKER + f"domain {domain}\nnameserver 127.0.0.1\nport {PORT}\ntimeout 1\n"

def owned(path):
    try:
        st = path.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > 1024:
            return False
        return path.read_text() == resolver_content(path.name)
    except (OSError, UnicodeError):
        return False

def ensure_resolver_dir(directory):
    directory.mkdir(mode=0o755, exist_ok=True)
    st = directory.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o022:
        raise RuntimeError("Resolver directory not secure")

def managed(directory):
    if not directory.exists():
        return set()
    ensure_resolver_dir(directory)
    return {p.name for p in directory.iterdir() if DOMAIN.fullmatch(p.name) and owned(p)}

def apply_domains(wanted, directory=RESOLVERS):
    if not wanted and not directory.exists():
        return set(), [], False
    ensure_resolver_dir(directory)
    before = managed(directory)
    errors = []
    for domain in sorted(before - wanted):
        try:
            (directory / domain).unlink()
        except OSError:
            errors.append("Could not remove " + domain)
    for domain in sorted(wanted - before):
        path = directory / domain
        try:
            # O_EXCL preserves all pre-existing resolver configurations.
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
            with os.fdopen(fd, "w") as f:
                f.write(resolver_content(domain))
        except FileExistsError:
            errors.append("Resolver already exists: " + domain)
        except OSError:
            errors.append("Could not create resolver: " + domain)
    after = managed(directory)
    return after, errors, before != after

def flush():
    for args in (("/usr/bin/dscacheutil", "-flushcache"), ("/usr/bin/killall", "-HUP", "mDNSResponder")):
        try:
            command(*args)
        except (OSError, subprocess.SubprocessError):
            pass

class Flusher:
    """Flush after a resolver change and once more on the next cycle.

    configd loads /etc/resolver changes asynchronously; a query that lands between the
    first flush and that reload can re-cache the unblocked answer (or the NXDOMAIN).
    """
    def __init__(self, flusher=flush):
        self.flusher = flusher
        self.pending = False
    def __call__(self, changed):
        if changed or self.pending:
            self.flusher()
        self.pending = changed

def cleanup(directory=RESOLVERS, flusher=flush):
    """Remove all SFW Mode resolver files; return a list of errors instead of raising."""
    try:
        _, errors, changed = apply_domains(set(), directory)
    except (OSError, RuntimeError) as e:
        return [f"Cannot clean resolver directory: {e}"]
    if changed:
        flusher()
    return errors

def write_status(base, uid, data):
    fd, name = tempfile.mkstemp(prefix=".status-", dir=base)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f)
            f.flush()
            os.fchmod(f.fileno(), 0o400)
            os.fchown(f.fileno(), uid, -1)
        os.replace(name, base / "status.json")
    finally:
        if os.path.exists(name):
            os.unlink(name)

def load_policy(path, uid, previous):
    """Return (policy, error). Any failure keeps the previous policy, including the
    RecursionError that deeply nested JSON raises on older Pythons."""
    try:
        return read_config(path, uid), None
    except Exception:
        if previous:
            return previous, "Cannot read policy; retaining last valid policy"
        return None, "Cannot read policy; keeping current resolvers"

def load_domains(path, uid, previous):
    """Return (domains, errors). An unreadable or missing file keeps the previous list,
    so an editor's non-atomic save cannot briefly unblock everything; with no previous
    list (first boot) it returns None, which keeps the installed resolvers."""
    try:
        return parse_domains(read_owned(path, uid))
    except Exception:
        return previous, ["Cannot read domains.txt; " + (
            "retaining last valid list" if previous is not None else "keeping current resolvers")]

def evaluate(cfg, net, now, directory=RESOLVERS):
    """Apply the policy to the resolver directory; return (active, reason, errors, changed)."""
    reason = "Policy unavailable"
    try:
        # Without any valid policy (first boot), keep the installed state.
        wanted, reason = desired(cfg, now, net) if cfg else (managed(directory), reason)
        active, errors, changed = apply_domains(wanted, directory)
    except (OSError, RuntimeError):
        active, errors, changed = set(), ["Cannot update resolver directory"], False
    if cfg and cfg["mode"] == "auto" and cfg["networks"] and net is None:
        errors.append("Network fingerprint unavailable" +
                      ("; schedule still applies" if cfg["schedule_enabled"] else ""))
    return active, reason, errors, changed

def run(uid):
    dns = DNS(PORT)
    dns.start()
    cfg = domains = None
    after_change = Flusher()
    while True:
        if not dns.alive():
            os._exit(1)  # launchd (KeepAlive) restarts the daemon with fresh sockets
        try:
            cfg, error = load_policy(BASE / "config" / "policy.json", uid, cfg)
            domains, domain_errors = load_domains(BASE / "config" / "domains.txt", uid, domains)
            policy = dict(cfg, domains=domains) if cfg and domains is not None else None
            net = network_fingerprint()
            active, reason, errors, changed = evaluate(policy, net, dt.datetime.now())
            after_change(changed)
            write_status(BASE, uid, {"updated": time.time(), "active": sorted(active),
                                    "configured": None if domains is None else len(domains),
                                    "reason": reason, "network": net,
                                    "errors": ([error] if error else []) + domain_errors + errors})
        except Exception:
            # Never let one failed cycle (e.g. a full disk) stop enforcement. The UI
            # reports the resulting stale status.json as a warning.
            pass
        time.sleep(3)

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--uid", type=int)
    parser.add_argument("--cleanup", action="store_true")
    args = parser.parse_args()
    if os.geteuid() != 0:
        parser.error("Run the installed daemon as root")
    if args.cleanup:
        errors = cleanup()
        if errors:
            raise SystemExit("; ".join(errors))
    elif args.uid and args.uid > 0:
        run(args.uid)
    else:
        parser.error("A non-root user ID is required")
