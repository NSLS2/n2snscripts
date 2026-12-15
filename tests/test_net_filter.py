"""Tests for the outbound filter in lib/bwrap_sandbox_lib.sh ("Outbound filter").

    python3 -m unittest discover -s tests -p 'test_*.py'

The ruleset is loaded by the descriptor relay (pasta, which maps uid 0) or by
the identity mapper (slirp4netns, which maps the real uid and so needs an
ambient capability for its nft child).  These tests run both loaders for real
in a new user and network namespace, with the library's own ruleset, and
check what gets out.  They need nft and unprivileged user namespaces, and skip
without them.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
LIB = os.path.join(HERE, "..", "lib", "bwrap_sandbox_lib.sh")
NFT = shutil.which("nft", path="/usr/sbin:/sbin:" + os.environ.get("PATH", ""))
IP = shutil.which("ip", path="/usr/sbin:/sbin:" + os.environ.get("PATH", ""))
DNS = "169.254.1.1"


def shell(expr):
    out = subprocess.run(
        ["bash", "-c", 'source "$1" 2>/dev/null; ' + expr, "_", LIB],
        stdout=subprocess.PIPE,
        check=True,
    )
    return out.stdout.decode()


RULES = shell('_net_filter_rules "%s"' % DNS)
SHIM = shell('printf "%s" "${_BWRAP_FD_RELAY_SHIM}"')
IDENTITY = shell('printf "%s" "${_NET_NS_IDENTITY}"')

# Stands in for pasta: a user namespace that maps uid 0 and a network
# namespace with an interface (d0) and a route to the backend's DNS address,
# then execs its arguments, as pasta execs the relay.
AS_PASTA = r"""
import ctypes, os, subprocess, sys
libc = ctypes.CDLL(None, use_errno=True)
uid, gid = os.getuid(), os.getgid()
if libc.unshare(0x10000000 | 0x40000000) != 0:
    sys.exit(97)
open("/proc/self/setgroups", "w").write("deny")
open("/proc/self/uid_map", "w").write("0 %d 1" % uid)
open("/proc/self/gid_map", "w").write("0 %d 1" % gid)
ip = sys.argv[1]
for c in ("link set lo up", "link add d0 type dummy", "link set d0 up",
          "addr add 10.99.0.1/24 dev d0", "route add 169.254.1.1/32 dev d0"):
    if subprocess.run([ip] + c.split()).returncode != 0:
        sys.exit(98)
os.execvp(sys.argv[2], sys.argv[2:])
"""

# What the sandbox would see: one line per attempt, "NAME=result".
PROBE = r"""
import errno, os, socket
def tcp(addr, port):
    s = socket.socket()
    s.settimeout(1)
    try:
        s.connect((addr, port))
        return "open"
    except socket.timeout:
        return "timeout"
    except OSError as e:
        return errno.errorcode[e.errno]
def udp(addr, port):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.sendto(b"x", (addr, port))
        return "sent"
    except OSError as e:
        return errno.errorcode[e.errno]
print("tcp22=" + tcp("10.99.0.2", 22))
print("tcp443=" + tcp("10.99.0.2", 443))
print("tcp636=" + tcp("10.99.0.2", 636))
print("tcplo=" + tcp("127.0.0.1", 22))
print("udp443=" + udp("10.99.0.2", 443))
print("udp53=" + udp("10.99.0.2", 53))
print("dns=" + udp("169.254.1.1", 53))
print("env=" + str("_BWRAP_NET_FILTER" in os.environ))
"""


def run_pasta_path(nft):
    env = dict(os.environ, _BWRAP_NET_FILTER=RULES)
    return subprocess.run(
        [
            sys.executable,
            "-I",
            "-c",
            AS_PASTA,
            IP,
            "bash",
            "-c",
            SHIM,
            "bwrap-fd-relay",
            "2",
            "nft",
            nft,
            "--",
            sys.executable,
            "-I",
            "-c",
            PROBE,
        ],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=60,
    )


def results(got):
    return dict(ln.split("=", 1) for ln in got.stdout.decode().splitlines() if "=" in ln)


def usable():
    if not NFT or not IP:
        return False
    got = subprocess.run(
        [sys.executable, "-I", "-c", AS_PASTA, IP, NFT, "list", "ruleset"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=30,
    )
    return got.returncode == 0


class RulesTests(unittest.TestCase):
    def test_dns_only_to_the_backend(self):
        self.assertIn("ip daddr %s meta l4proto { tcp, udp } th dport 53 accept" % DNS, RULES)

    def test_default_drop(self):
        self.assertIn("policy drop;", RULES)

    def test_shim_unsets_the_ruleset(self):
        self.assertIn("unset _v SHLVL _BWRAP_NET_FILTER", SHIM)

    def setup(self, backend, allow_all):
        return shell(
            "DRY_RUN=1; _NET_BACKEND=%s; _BWRAP_FD_RELAY=(10 data); %s"
            '_net_filter_setup 1.2.3.4; echo "${_BWRAP_FD_RELAY[*]}"; echo "rules=${#_NET_FILTER_RULES}"'
            % (backend, "net_set_allow_all; " if allow_all else "")
        ).splitlines()

    def test_pasta_relay_loads_first(self):
        relay, rules = self.setup("pasta", False)
        self.assertRegex(relay, r"^2 nft \S*nft 10 data$")
        self.assertNotEqual(rules, "rules=0")

    def test_slirp4netns_has_no_relay_entry(self):
        relay, rules = self.setup("slirp4netns", False)
        self.assertEqual(relay, "10 data")
        self.assertNotEqual(rules, "rules=0")

    def resolve(self, candidates, path):
        """Run _net_filter_setup outside --dry-run; return (exit code, output)."""
        got = subprocess.run(
            [
                "bash",
                "-c",
                'source "$1" 2>/dev/null; DRY_RUN=0; _NET_BACKEND=slirp4netns; '
                '_NFT_CANDIDATES=(%s); PATH="$2:$PATH"; _net_filter_setup 1.2.3.4; echo "nft=${_NFT_BIN}"' % candidates,
                "_",
                LIB,
                path,
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        return got.returncode, got.stdout.decode()

    def test_nft_on_path_is_never_used(self):
        with tempfile.TemporaryDirectory() as d:
            fake = os.path.join(d, "nft")
            with open(fake, "w") as f:
                f.write("#!/bin/sh\nexit 0\n")
            os.chmod(fake, 0o755)
            rc, out = self.resolve(os.path.join(d, "missing"), d)
        self.assertEqual(rc, 3, out)
        self.assertNotIn("nft=" + fake, out)
        self.assertIn("--net-allow-all", out)

    @unittest.skipIf(os.getuid() == 0, "root owns every file it makes")
    def test_nft_not_owned_by_root_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            own = os.path.join(d, "nft")
            with open(own, "w") as f:
                f.write("#!/bin/sh\nexit 0\n")
            os.chmod(own, 0o755)
            rc, out = self.resolve(own, d)
        self.assertEqual(rc, 3, out)
        self.assertIn("owned by root", out)

    def test_root_owned_nft_is_used(self):
        # /bin/true stands in: owned by root, not writable by others.
        st = os.stat(os.path.realpath("/bin/true"))
        if st.st_uid != 0 or st.st_mode & 0o022:
            self.skipTest("/bin/true is not owned by root here")
        rc, out = self.resolve("/bin/true", "")
        self.assertEqual(rc, 0, out)
        self.assertIn("nft=" + os.path.realpath("/bin/true"), out)

    def test_allow_all_turns_it_off(self):
        relay, rules = self.setup("pasta", True)
        self.assertEqual(relay, "10 data")
        self.assertEqual(rules, "rules=0")


@unittest.skipUnless(usable(), "needs nft, ip and unprivileged user namespaces")
class PastaPathTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        got = run_pasta_path(NFT)
        if got.returncode != 0:
            raise AssertionError(got.stderr.decode())
        cls.r = results(got)

    def test_other_tcp_ports_fail_at_once(self):
        self.assertEqual(self.r["tcp22"], "EHOSTUNREACH")

    def test_allowed_tcp_ports_get_out(self):
        # Nothing answers on d0, so an allowed connection times out.
        self.assertEqual(self.r["tcp443"], "timeout")
        self.assertEqual(self.r["tcp636"], "timeout")

    def test_loopback_is_open(self):
        self.assertEqual(self.r["tcplo"], "ECONNREFUSED")

    def test_udp_443_gets_out(self):
        self.assertEqual(self.r["udp443"], "sent")

    def test_dns_elsewhere_is_dropped(self):
        self.assertEqual(self.r["udp53"], "EPERM")

    def test_dns_to_the_backend_gets_out(self):
        self.assertEqual(self.r["dns"], "sent")

    def test_ruleset_is_not_passed_on(self):
        self.assertEqual(self.r["env"], "False")

    def test_a_failed_load_stops_the_launch(self):
        got = run_pasta_path("/bin/false")
        self.assertEqual(got.returncode, 126)
        self.assertNotIn("tcp22=", got.stdout.decode())


@unittest.skipUnless(usable(), "needs nft, ip and unprivileged user namespaces")
class Ipv6NextHopTests(unittest.TestCase):
    """Neighbour discovery must get out, or an IPv6 next hop is never resolved."""

    # A veth (a dummy has NOARP and sends no neighbour discovery); its packet
    # counter shows whether the solicitations for fd99::2 left.
    SCRIPT = r"""
set -e
ip link add v0 type veth peer name v1
ip link set v0 up
ip link set v1 up
ip -6 addr add fd99::1/64 dev v0 nodad
nft -f - <<< "$R"
tx() { ip -s -j link show v0 | "$PY" -c 'import json, sys; print(json.load(sys.stdin)[0]["stats64"]["tx"]["packets"])'; }
before=$(tx)
"$PY" -c '
import socket
s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
s.sendto(b"x", ("fd99::2", 443))
p = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
try:
    p.sendto(b"\x80\x00\x00\x00\x00\x01\x00\x01", ("fd99::2", 0))
    print("ping=sent")
except PermissionError:
    print("ping=EPERM")
'
sleep 1.5
echo "solicited=$(( $(tx) > before ))"
"""

    @classmethod
    def setUpClass(cls):
        env = dict(os.environ, R=RULES, PY=sys.executable)
        env["PATH"] = os.path.dirname(IP) + ":" + env.get("PATH", "")
        got = subprocess.run(
            [sys.executable, "-I", "-c", AS_PASTA, IP, "bash", "-c", cls.SCRIPT],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=60,
        )
        if got.returncode != 0:
            raise unittest.SkipTest("no veth here: " + got.stderr.decode().strip())
        cls.r = results(got)

    def test_neighbour_solicitations_get_out(self):
        self.assertEqual(self.r["solicited"], "1")

    def test_ping_is_dropped(self):
        self.assertEqual(self.r["ping"], "EPERM")


@unittest.skipUnless(usable(), "needs nft, ip and unprivileged user namespaces")
class IdentityPathTests(unittest.TestCase):
    """slirp4netns: the identity mapper loads the rules through an nft child."""

    def run_identity(self, nft, *cmd):
        env = dict(os.environ, _BWRAP_NET_FILTER=RULES)
        return subprocess.run(
            [sys.executable, "-I", "-c", IDENTITY, "--nft", nft, "--", *cmd],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=30,
        )

    @unittest.skipIf(os.getuid() == 0, "as root the identity map keeps the command's capabilities")
    def test_rules_load_and_the_command_has_no_capabilities(self):
        with tempfile.TemporaryDirectory() as d:
            # A wrapper that records the capabilities nft runs with.
            wrapper = os.path.join(d, "nft")
            with open(wrapper, "w") as f:
                f.write('#!/bin/sh\ngrep CapEff /proc/self/status > "%s/caps"\nexec %s "$@"\n' % (d, NFT))
            os.chmod(wrapper, 0o755)
            got = self.run_identity(
                wrapper,
                "/bin/sh",
                "-c",
                'grep CapEff /proc/self/status; echo "env=${_BWRAP_NET_FILTER+set}"; %s flush ruleset' % NFT,
            )
            with open(os.path.join(d, "caps")) as f:
                nft_caps = int(f.read().split()[1], 16)
        out = got.stdout.decode()
        self.assertTrue(nft_caps & (1 << 12), "nft had no CAP_NET_ADMIN")
        self.assertIn("CapEff:\t0000000000000000", out)
        self.assertIn("env=\n", out)
        # The flush fails: the command cannot change the rules.
        self.assertNotEqual(got.returncode, 0)

    def test_a_failed_load_stops_the_launch(self):
        got = self.run_identity("/bin/false", "/bin/echo", "started")
        self.assertNotEqual(got.returncode, 0)
        self.assertNotIn(b"started", got.stdout)
        self.assertIn(b"outbound filter", got.stderr)


if __name__ == "__main__":
    unittest.main()
