import datetime as dt
import importlib.util
import json
import os
import socket
import struct
import tempfile
import threading
import time
import unittest
from unittest import mock
from pathlib import Path

spec = importlib.util.spec_from_file_location("daemon", Path(__file__).parents[1] / "Sources/daemon.py")
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)

def config(domains=("example.com",), **changes):
    """A parsed policy merged with a domain list, as the daemon's run loop builds it."""
    value = dict(mode="auto", days=[1, 2, 3, 4, 5], start="08:00", end="17:30",
                 schedule_enabled=True, networks=["192.168.1.1|aa:bb:cc:dd:ee:ff"])
    value.update(changes)
    return dict(d.parse_config(json.dumps(value)), domains=list(domains))

class Domains(unittest.TestCase):
    def test_normalize_comments_and_blank_lines(self):
        raw = b"# blocked\n\nexample.com\n*.example.com  # same suffix\n  PRIVATE.EXAMPLE.\n"
        self.assertEqual(d.parse_domains(raw), (["example.com", "private.example"], []))
    def test_invalid_lines_are_skipped_and_reported(self):
        bad = ["../../etc/passwd", "https://example.com", "com", "foo.local", "a.example port 53", "x.*.com"]
        domains, errors = d.parse_domains("\n".join(["good.example"] + bad).encode())
        self.assertEqual(domains, ["good.example"])
        self.assertEqual(errors, ["domains.txt: ignored invalid line(s) 2, 3, 4, 5, 6, …"])
    def test_limit(self):
        raw = "\n".join(f"d{i}.example" for i in range(d.MAX_DOMAINS + 1)).encode()
        domains, errors = d.parse_domains(raw + b"\nd0.example")
        self.assertEqual(len(domains), d.MAX_DOMAINS)
        self.assertEqual(errors, [f"domains.txt: more than {d.MAX_DOMAINS} domains; ignoring the rest"])
    def test_unreadable_or_missing_file_keeps_previous(self):
        with tempfile.TemporaryDirectory() as f:
            path = Path(f)/"domains.txt"
            self.assertEqual(d.load_domains(path, os.getuid(), ["a.example"]),
                             (["a.example"], ["Cannot read domains.txt; retaining last valid list"]))
            self.assertEqual(d.load_domains(path, os.getuid(), None)[0], None)
            path.symlink_to("/etc/hosts")
            self.assertEqual(d.load_domains(path, os.getuid(), ["a.example"])[0], ["a.example"])
            path.unlink()
            path.write_bytes(b"\xff\xfe")
            self.assertEqual(d.load_domains(path, os.getuid(), [])[0], [])
            path.write_text("b.example\n")
            self.assertEqual(d.load_domains(path, os.getuid(), ["a.example"]), (["b.example"], []))

class Policies(unittest.TestCase):
    def test_legacy_domains_key_is_ignored(self):
        legacy = json.dumps(dict(mode="auto", domains=["not a domain"], days=[1], start="08:00",
                                 end="17:30", schedule_enabled=True, networks=[]))
        self.assertEqual(d.parse_config(legacy)["mode"], "auto")
    def test_schedule_boundaries(self):
        for hour, minute, expected in [(7, 59, False), (8, 0, True), (17, 29, True), (17, 30, False)]:
            self.assertEqual(d.schedule_active(config(), dt.datetime(2026, 12, 7, hour, minute)), expected)
    def test_overnight(self):
        c = config(days=[5], start="22:00", end="06:00")
        self.assertTrue(d.schedule_active(c, dt.datetime(2026, 12, 12, 1, 0)))
        self.assertFalse(d.schedule_active(c, dt.datetime(2026, 12, 12, 22, 0)))
        self.assertFalse(d.schedule_active(c, dt.datetime(2026, 12, 12, 6, 0)))
    def test_network_names_do_not_affect_matching(self):
        # The panel stores display names beside the fingerprints; the daemon must accept and ignore them.
        c = config(network_names={"192.168.1.1|aa:bb:cc:dd:ee:ff": "Office"})
        self.assertTrue(d.desired(c, dt.datetime(2026, 12, 12), "192.168.1.1|aa:bb:cc:dd:ee:ff")[0])
    def test_network_or_schedule(self):
        c = config()
        self.assertTrue(d.desired(c, dt.datetime(2026, 12, 12), c["networks"][0])[0])
        self.assertFalse(d.desired(c, dt.datetime(2026, 12, 12), None)[0])
        self.assertTrue(d.desired(c, dt.datetime(2026, 12, 7, 12), None)[0])
    def test_modes(self):
        now = dt.datetime(2026, 12, 7, 12)
        self.assertFalse(d.desired(config(mode="off"), now, None)[0])
        self.assertTrue(d.desired(config(mode="always"), dt.datetime(2026, 12, 12), None)[0])
    def test_invalid(self):
        with self.assertRaises(ValueError):
            config(start="25:00")
        with self.assertRaises(ValueError):
            config(end="08:00")
    def test_config_symlink(self):
        with tempfile.TemporaryDirectory() as f:
            link = Path(f)/"policy.json"
            link.symlink_to("/etc/passwd")
            with self.assertRaises(OSError):
                d.read_config(link, os.getuid())
    def test_unreadable_policy_keeps_previous(self):
        previous = config()
        with tempfile.TemporaryDirectory() as f:
            path = Path(f)/"policy.json"
            # Deeply nested JSON raises RecursionError (a RuntimeError) on Python 3.9.
            path.write_text("[" * 32000 + "]" * 32000)
            self.assertEqual(d.load_policy(path, os.getuid(), previous), (previous, "Cannot read policy; retaining last valid policy"))
            self.assertEqual(d.load_policy(path, os.getuid(), None)[0], None)
            with mock.patch.object(d, "read_config", side_effect=RecursionError):
                self.assertIs(d.load_policy(path, os.getuid(), previous)[0], previous)
    def test_network_warning_mentions_schedule_only_when_enabled(self):
        now = dt.datetime(2026, 12, 12)
        with tempfile.TemporaryDirectory() as folder:
            errors = d.evaluate(config(), None, now, Path(folder))[2]
            self.assertEqual(errors, ["Network fingerprint unavailable; schedule still applies"])
            errors = d.evaluate(config(schedule_enabled=False), None, now, Path(folder))[2]
            self.assertEqual(errors, ["Network fingerprint unavailable"])

class ResolverTests(unittest.TestCase):
    def test_create_remove_and_conflict(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)
            (p/"existing.example").write_text("nameserver 8.8.8.8\n")
            active, errors, changed = d.apply_domains({"example.com", "existing.example"}, p)
            self.assertEqual(active, {"example.com"})
            self.assertTrue(changed)
            self.assertEqual(len(errors), 1)
            self.assertEqual((p/"example.com").read_text(), d.resolver_content("example.com"))
            self.assertEqual((p/"existing.example").read_text(), "nameserver 8.8.8.8\n")
            self.assertFalse(d.apply_domains({"example.com"}, p)[2])
            self.assertTrue(d.apply_domains(set(), p)[2])
            self.assertFalse((p/"example.com").exists())
            self.assertTrue((p/"existing.example").exists())
    def test_resolver_symlink(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)
            target = p/"target"
            target.write_text("do not change")
            (p/"example.com").symlink_to(target)
            active, errors, _ = d.apply_domains({"example.com"}, p)
            self.assertFalse(active)
            self.assertTrue(errors)
            self.assertEqual(target.read_text(), "do not change")
    def test_first_boot_without_policy_keeps_installed_resolvers(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)
            d.apply_domains({"example.com"}, p)
            active, reason, _, changed = d.evaluate(None, None, dt.datetime(2026, 12, 7, 12), p)
            self.assertEqual((active, reason, changed), ({"example.com"}, "Policy unavailable", False))
    def test_cleanup(self):
        flushes = []
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder)
            d.apply_domains({"example.com"}, p)
            self.assertEqual(d.cleanup(p, lambda: flushes.append(1)), [])
            self.assertFalse((p/"example.com").exists())
            self.assertEqual(flushes, [1])
    def test_cleanup_insecure_directory_reports_instead_of_raising(self):
        with tempfile.TemporaryDirectory() as folder:
            os.chmod(folder, 0o777)
            errors = d.cleanup(Path(folder), lambda: None)
            self.assertEqual(len(errors), 1)
            self.assertIn("Cannot clean resolver directory", errors[0])

class FlushTests(unittest.TestCase):
    def test_flushes_on_change_and_once_more_next_cycle(self):
        calls = []
        after_change = d.Flusher(lambda: calls.append(1))
        for changed, expected in [(False, 0), (True, 1), (False, 2), (False, 2), (True, 3), (True, 4), (False, 5), (False, 5)]:
            after_change(changed)
            self.assertEqual(len(calls), expected)

class DNS(unittest.TestCase):
    query = struct.pack("!6H", 0x1245, 0x0100, 1, 0, 0, 0) + b"\x07example\x03com\x00\x00\x1c\x00\x01"
    def test_packet(self):
        reply = d.response(self.query)
        self.assertEqual(struct.unpack("!6H", reply[:12]), (0x1245, 0x8183, 1, 0, 0, 0))
        self.assertEqual(reply[12:], self.query[12:])
        self.assertIsNone(d.response(self.query[:15]))
        self.assertIsNone(d.response(b"invalid"))
    def test_loopback(self):
        with socket.socket() as temp:
            temp.bind(("127.0.0.1", 0))
            port = temp.getsockname()[1]
        srv = d.DNS(port)
        srv.start()
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
            udp.settimeout(2)
            udp.sendto(self.query, ("127.0.0.1", port))
            self.assertEqual(udp.recv(1024), d.response(self.query))
        with socket.create_connection(("127.0.0.1", port), timeout=2) as tcp:
            tcp.sendall(struct.pack("!H", len(self.query)) + self.query)
            length = struct.unpack("!H", d.recv_exact(tcp, 2))[0]
            self.assertEqual(d.recv_exact(tcp, length), d.response(self.query))
        self.assertTrue(srv.alive())
    def test_slow_tcp_client_does_not_block_others(self):
        with socket.socket() as temp:
            temp.bind(("127.0.0.1", 0))
            port = temp.getsockname()[1]
        srv = d.DNS(port)
        srv.start()
        # Announce a 65535-byte message, then drip one byte per 0.3s: every single recv
        # succeeds within a per-recv timeout, so only a per-connection deadline stops it.
        slow = socket.create_connection(("127.0.0.1", port), timeout=2)
        slow.sendall(b"\xff\xff")
        def drip():
            for _ in range(20):
                time.sleep(0.3)
                try:
                    slow.sendall(b"x")
                except OSError:
                    return
        threading.Thread(target=drip, daemon=True).start()
        try:
            time.sleep(0.1)
            start = time.monotonic()
            with socket.create_connection(("127.0.0.1", port), timeout=1) as tcp:
                tcp.sendall(struct.pack("!H", len(self.query)) + self.query)
                length = struct.unpack("!H", d.recv_exact(tcp, 2))[0]
                self.assertEqual(d.recv_exact(tcp, length), d.response(self.query))
            self.assertLess(time.monotonic() - start, 1)
            # The server drops the slow connection once the per-connection deadline passes.
            slow.settimeout(d.TCP_DEADLINE + 2)
            try:
                self.assertEqual(slow.recv(1), b"")
            except ConnectionResetError:
                pass
        finally:
            slow.close()
    def test_recv_exact_deadline_bounds_whole_read(self):
        a, b = socket.socketpair()
        def drip():  # one byte per 0.1s: each recv succeeds, the whole read never finishes in time
            for _ in range(15):
                time.sleep(0.1)
                try:
                    b.sendall(b"x")
                except OSError:
                    return
        sender = threading.Thread(target=drip, daemon=True)
        with a, b:
            sender.start()
            start = time.monotonic()
            try:
                self.assertIsNone(d.recv_exact(a, 20, time.monotonic() + 0.35))
            except socket.timeout:
                pass
            self.assertLess(time.monotonic() - start, 0.6)

if __name__ == "__main__":
    unittest.main()
