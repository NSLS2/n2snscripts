"""Tests for lib/bwrap_passthrough.py (the token passthrough helper).

    python3 -m unittest discover -s tests -p 'test_*.py'

No network and no real token: made-up tokens, a fake `uv` and fake skills. The runs that need bubblewrap are
skipped where it cannot start a sandbox (inside another sandbox the host's resolv.conf, hosts and ld.so.cache
cannot be bound again, so those runs drop them).
"""

import base64
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "lib"))
import bwrap_passthrough as bp  # noqa: E402

HELPER = os.path.join(HERE, "..", "lib", "bwrap_passthrough.py")
BWRAP = shutil.which("bwrap") or "/usr/bin/bwrap"
GH = "ghu_made_up_github_token_0001"


def jwt(**claims):
    body = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    return "eyJhbGciOiJub25lIn0.%s.c2ln" % body


def bwrap_works():
    if not shutil.which("bwrap"):
        return False
    probe = ["bwrap", "--ro-bind", "/usr", "/usr", "--symlink", "usr/bin", "/bin"]
    probe += ["--symlink", "usr/lib64", "/lib64", "--symlink", "usr/lib", "/lib", "--proc", "/proc", "/usr/bin/true"]
    return subprocess.call(probe, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0


# A fake uv: `uv run [options] --script SCRIPT ARGS...` runs the script with the system Python.
# The interpreter must be under /usr (the only place of the host that the script's sandbox mounts): RHEL 8 has
# /usr/libexec/platform-python and may have no /usr/bin/python3.
PYTHON = sys.executable if sys.executable.startswith("/usr/") else "/usr/bin/python3"
FAKE_UV = (
    """#!/bin/sh
while [ "$1" != "--script" ]; do shift; done
shift
exec %s "$@"
"""
    % PYTHON
)

# One script for every case: it prints what the sandbox looks like from inside.
PROBE = """
import json, os, sys
creds = os.environ.get("N2SN_CREDS_DIR", "")
out = {
    "args": sys.argv[1:],
    "cwd": os.getcwd(),
    "env": sorted(os.environ),
    "proxy": os.environ.get("HTTPS_PROXY"),
    "tokens": {},
    "creds_listing": sorted(os.listdir(creds)) if creds and os.path.isdir(creds) else None,
}
for name in ("observability", "github"):
    try:
        with open(os.path.join(creds, name, "token")) as handle:
            out["tokens"][name] = handle.read()
    except OSError:
        pass
print(json.dumps(out))
sys.stderr.write("to stderr\\n")
sys.exit(int(os.environ.get("EXIT", "0")) or (3 if "fail" in sys.argv else 0))
"""


class Env(unittest.TestCase):
    """A fake skills directory, credentials, a table and a Config, in a temporary directory."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.d = os.path.realpath(tmp.name)
        self.skills = os.path.join(self.d, "skills")
        self.work = os.path.join(self.d, "work")
        self.creds = os.path.join(self.d, "creds")
        for path in (self.work, os.path.join(self.skills, "demo", "scripts"), os.path.join(self.skills, "other")):
            os.makedirs(path)
        self.script = os.path.join(self.skills, "demo", "scripts", "probe.py")
        with open(self.script, "w") as handle:
            handle.write(PROBE)
        with open(os.path.join(self.skills, "other", "x.py"), "w") as handle:
            handle.write("print('x')\n")
        self.uv = os.path.join(self.d, "uv")
        with open(self.uv, "w") as handle:
            handle.write(FAKE_UV)
        os.chmod(self.uv, 0o755)
        self.obs = jwt(aud="api://x", roles=["Logs.Read"], exp=4e9)
        for name, text in (("observability", self.obs), ("github", GH)):
            os.makedirs(os.path.join(self.creds, name))
            with open(os.path.join(self.creds, name, "token"), "w") as handle:
                handle.write(text)
        self.table = os.path.join(self.d, "table.json")
        self.write_table({"demo": ["observability"], "demo/scripts/other.py": ["github"]})

    def write_table(self, skills):
        with open(self.table, "w") as handle:
            json.dump({"version": 1, "skills": skills}, handle)

    def config(self, **over):
        args = bp.parser().parse_args(
            [
                "serve",
                "--socket",
                os.path.join(self.d, "run", "sock"),
                "--parent",
                str(os.getpid()),
                "--skills",
                self.skills,
                "--table",
                self.table,
                "--creds",
                self.creds,
                "--names",
                over.pop("names", "observability,github"),
                "--allow-dir",
                self.work,
                "--cache-dir",
                os.path.join(self.d, "cache"),
                "--bwrap",
                BWRAP,
                "--uv",
                self.uv,
            ]
        )
        os.makedirs(args.cache_dir, exist_ok=True)
        return bp.Config(args)


class Claims(unittest.TestCase):
    def test_an_entra_token_gives_its_few_claims_and_nothing_else(self):
        token = jwt(
            aud="api://x",
            scp="openid User.Read",
            roles=["Logs.Read", 5],
            upn="u@example.com",
            exp=4e9,
            iat=3.9e9,
            tid="t",
            oid="o",
        )
        claims = bp.claims_of(token)
        self.assertEqual(
            claims,
            {
                "aud": "api://x",
                "scp": ["openid", "User.Read"],
                "roles": ["Logs.Read"],
                "upn": "u@example.com",
                "exp": 4e9,
                "iat": 3.9e9,
            },
        )

    def test_an_opaque_token_has_no_claims(self):
        for text in (GH, "a.b", "a..c", "a.!!!.c", "xoxe.xoxp-1-abc"):
            self.assertIsNone(bp.claims_of(text), text)

    def test_planted_values_are_cleaned_or_dropped(self):
        claims = bp.claims_of(jwt(upn="a\x1b[31mb", exp=1e30, iat=True, aud="x" * 500))
        self.assertNotIn("\x1b", claims["upn"])
        self.assertNotIn("exp", claims)
        self.assertNotIn("iat", claims)
        self.assertLessEqual(len(claims["aud"]), 120)


class Tokens(Env):
    def test_only_tokens_named_in_the_table_and_the_names_are_described(self):
        cfg = self.config(names="observability")
        self.assertEqual(set(bp.describe_tokens(cfg)["tokens"]), {"observability"})

    def test_a_token_is_described_without_its_value(self):
        reply = bp.describe_tokens(self.config())
        self.assertTrue(reply["tokens"]["observability"]["present"])
        self.assertEqual(reply["tokens"]["observability"]["claims"]["roles"], ["Logs.Read"])
        self.assertEqual(reply["tokens"]["observability"]["skills"], ["demo"])
        self.assertNotIn("claims", reply["tokens"]["github"])
        text = json.dumps(reply)
        self.assertNotIn(GH, text)
        self.assertNotIn(self.obs, text)

    def test_a_token_directory_that_is_a_symlink_to_another_token_is_not_used(self):
        os.rename(os.path.join(self.creds, "observability"), os.path.join(self.creds, "real-obs"))
        os.symlink(os.path.join(self.creds, "github"), os.path.join(self.creds, "observability"))
        cfg = self.config()
        self.assertIsNone(cfg.token_file("observability"))
        self.assertFalse(bp.describe_tokens(cfg)["tokens"]["observability"]["present"])
        argv = bp.sandbox_argv(cfg, self.script, ["observability"], self.work, {})
        self.assertNotIn(os.path.join(self.creds, "github", "token"), argv)

    def test_a_symlinked_or_missing_token_file_is_not_present(self):
        path = os.path.join(self.creds, "github", "token")
        os.remove(path)
        self.assertFalse(bp.describe_tokens(self.config())["tokens"]["github"]["present"])
        os.symlink(os.path.join(self.creds, "observability", "token"), path)
        self.assertFalse(bp.describe_tokens(self.config())["tokens"]["github"]["present"])


class Requests(Env):
    def test_a_skill_outside_the_table_is_refused(self):
        with self.assertRaises(bp.Refused):
            bp.resolve_script(self.config(), "other/x.py")

    def test_bad_script_names_are_refused(self):
        cfg = self.config()
        for rel in (
            "demo",
            "../etc/passwd",
            "demo/../other/x.py",
            "demo//x",
            "/etc/passwd",
            "demo/.hidden/../x",
            "",
            5,
            "demo/a b",
        ):
            with self.subTest(rel=rel), self.assertRaises(bp.Refused):
                bp.resolve_script(cfg, rel)

    def test_a_symlink_out_of_the_skill_is_refused(self):
        os.symlink(
            os.path.join(self.skills, "other", "x.py"), os.path.join(self.skills, "demo", "scripts", "escape.py")
        )
        with self.assertRaises(bp.Refused):
            bp.resolve_script(self.config(), "demo/scripts/escape.py")

    def test_a_missing_script_is_refused(self):
        with self.assertRaises(bp.Refused):
            bp.resolve_script(self.config(), "demo/scripts/none.py")

    def test_a_more_specific_table_entry_wins(self):
        cfg = self.config()
        self.assertEqual(bp.resolve_script(cfg, "demo/scripts/probe.py")[2], ["observability"])
        with open(os.path.join(self.skills, "demo", "scripts", "other.py"), "w") as handle:
            handle.write("")
        self.assertEqual(bp.resolve_script(cfg, "demo/scripts/other.py")[2], ["github"])

    def test_the_working_directory_must_be_inside_an_allowed_directory(self):
        cfg = self.config()
        sub = os.path.join(self.work, "sub")
        os.makedirs(sub)
        self.assertEqual(bp.resolve_cwd(cfg, sub), sub)
        for cwd in (self.d, "/", "relative", os.path.join(self.work, "missing"), None):
            with self.subTest(cwd=cwd), self.assertRaises(bp.Refused):
                bp.resolve_cwd(cfg, cwd)

    def test_a_symlink_out_of_the_allowed_directory_is_refused(self):
        os.symlink(self.d, os.path.join(self.work, "up"))
        with self.assertRaises(bp.Refused):
            bp.resolve_cwd(self.config(), os.path.join(self.work, "up"))

    def test_arguments_are_counted_in_bytes_not_characters(self):
        with self.assertRaises(bp.Refused):
            bp.resolve_args(["\u20ac" * 65536])
        with self.assertRaises(bp.Refused):
            bp.resolve_args(["x" * 1000] * 400)
        with self.assertRaises(bp.Refused):
            bp.resolve_args(["a"] * (bp.MAX_ARG_COUNT + 1))
        with self.assertRaises(bp.Refused):
            bp.resolve_args(["\ud800"])
        self.assertEqual(bp.resolve_args(["\u20ac" * 1000]), ["\u20ac" * 1000])

    def test_arguments_must_be_strings(self):
        for args in ("labels", [1], ["a\0b"], ["x" * (bp.MAX_ARG + 1)], None):
            with self.subTest(args=args), self.assertRaises(bp.Refused):
                bp.resolve_args(args)
        self.assertEqual(bp.resolve_args(["a", "--b"]), ["a", "--b"])

    def test_unknown_ops_and_non_objects_are_refused_with_a_reason(self):
        cfg = self.config()
        for request in ({"op": "nope"}, [], "x", {"op": "run"}):
            reply = bp.handle_request(cfg, request)
            self.assertFalse(reply["ok"])
            self.assertTrue(reply["error"])


class Argv(Env):
    def argv(self, tokens, environ=None):
        cfg = self.config()
        return bp.sandbox_argv(cfg, self.script, tokens, self.work, environ or {}), cfg

    def pairs(self, argv, flag):
        return [tuple(argv[i + 1 : i + 3]) for i, a in enumerate(argv) if a == flag]

    def test_the_programs_are_the_ones_the_launcher_gave_not_a_path_lookup(self):
        argv, cfg = self.argv(["observability"])
        self.assertEqual(argv[0], BWRAP)
        self.assertTrue(os.path.isabs(argv[0]))
        tail = argv[argv.index("--") + 1 :]
        self.assertEqual(tail[0], os.path.realpath(self.uv))
        self.assertEqual(argv.count(cfg.bwrap), 1)

    def test_only_the_named_tokens_are_mounted_read_only(self):
        argv, _ = self.argv(["observability"])
        binds = self.pairs(argv, "--ro-bind")
        self.assertIn(
            (os.path.join(self.creds, "observability", "token"),) * 2,
            binds,
        )
        self.assertNotIn(os.path.join(self.creds, "github", "token"), [b[0] for b in binds])
        self.assertNotIn(self.creds, [b[0] for b in binds])

    def test_no_token_means_no_credentials_directory(self):
        argv, _ = self.argv([])
        self.assertNotIn("N2SN_CREDS_DIR", argv)
        self.assertNotIn(self.creds, argv)

    def test_the_environment_is_rebuilt_from_a_short_list(self):
        argv, cfg = self.argv(
            ["observability"],
            {
                "GH_TOKEN": "x",
                "GITHUB_TOKEN": "x",
                "AIFAPIM_TOKEN_FILE": "x",
                "PYTHONPATH": "/evil",
                "UV_INDEX_URL": "http://evil",
                "LANG": "C.UTF-8",
                "HTTPS_PROXY": "http://proxy:3128",
            },
        )
        self.assertNotIn("--clearenv", argv)  # bubblewrap 0.4.0 (RHEL 8) does not know it
        env = dict(self.pairs(argv, "--setenv"))
        self.assertEqual(env["LANG"], "C.UTF-8")
        self.assertEqual(env["HTTPS_PROXY"], "http://proxy:3128")
        self.assertEqual(env["N2SN_CREDS_DIR"], self.creds)
        self.assertEqual(env["BWRAP_SANDBOX"], bp.SANDBOX_NAME)
        self.assertEqual(env["HOME"], "/tmp")
        for name in ("GH_TOKEN", "GITHUB_TOKEN", "AIFAPIM_TOKEN_FILE", "PYTHONPATH", "UV_INDEX_URL"):
            self.assertNotIn(name, env)

    def test_the_network_is_the_hosts_and_the_process_is_isolated(self):
        argv, _ = self.argv([])
        for flag in ("--unshare-pid", "--unshare-ipc", "--unshare-uts", "--die-with-parent", "--new-session"):
            self.assertIn(flag, argv)
        self.assertNotIn("--unshare-net", argv)
        self.assertNotIn("--unshare-all", argv)

    def test_uv_reads_no_configuration_and_no_project(self):
        argv, cfg = self.argv([])
        tail = argv[argv.index("--") + 1 :]
        self.assertEqual(tail[:2], [os.path.realpath(self.uv), "run"])
        for flag in ("--no-config", "--no-project", "--script"):
            self.assertIn(flag, tail)
        self.assertEqual(tail[tail.index("--python") + 1], bp.DEFAULT_PYTHON)
        self.assertEqual(tail[-1], self.script)

    def test_the_skills_are_read_only_and_the_allowed_directory_is_writable(self):
        argv, cfg = self.argv([])
        self.assertIn((self.skills, self.skills), self.pairs(argv, "--ro-bind"))
        if cfg.bind_fd:
            self.assertIn((str(cfg.pins[self.work]), self.work), self.pairs(argv, "--bind-fd"))
        else:
            self.assertIn(("/proc/self/fd/%d" % cfg.pins[self.work], self.work), self.pairs(argv, "--bind"))
        self.assertNotIn((self.work, self.work), self.pairs(argv, "--bind"))
        self.assertNotIn((self.skills, self.skills), self.pairs(argv, "--bind"))

    def test_an_allowed_directory_stays_the_one_that_was_opened_when_its_path_is_replaced(self):
        cfg = self.config()
        with open(os.path.join(self.work, "mine.txt"), "w") as handle:
            handle.write("original")
        other = os.path.join(self.d, "other")
        os.makedirs(other)
        with open(os.path.join(other, "secret.txt"), "w") as handle:
            handle.write("host secret")
        os.rename(self.work, os.path.join(self.d, "work-moved"))
        os.symlink(other, self.work)
        self.assertEqual(os.listdir("/proc/self/fd/%d" % cfg.pins[self.work]), ["mine.txt"])

    def test_proxy_settings_go_to_bwrap_on_a_descriptor_not_on_the_command_line(self):
        environ = {"HTTPS_PROXY": "http://user:hunter2@proxy.example:3128", "LANG": "C.UTF-8", "NO_PROXY": "example"}
        argv, cfg = self.argv([], environ)
        self.assertIn("hunter2", " ".join(argv))  # without a descriptor they are arguments, as in the tests above
        cfg = self.config()
        argv = bp.sandbox_argv(cfg, self.script, [], self.work, environ, args_fd=7)
        self.assertNotIn("hunter2", " ".join(argv))
        self.assertNotIn("proxy.example", " ".join(argv))
        self.assertEqual(argv[argv.index("--args") + 1], "7")
        self.assertEqual(dict(self.pairs(argv, "--setenv"))["LANG"], "C.UTF-8")
        self.assertEqual(
            bp.secret_args(environ, 7),
            b"--setenv\0HTTPS_PROXY\0http://user:hunter2@proxy.example:3128\0--setenv\0NO_PROXY\0example\0",
        )
        self.assertEqual(bp.secret_args(environ, None), b"")

    def test_the_environment_descriptor_gives_only_the_names_scripts_may_have(self):
        read, write = os.pipe()
        os.write(write, b"HTTPS_PROXY=http://p:3128\0LD_PRELOAD=/evil.so\0LANG=C\0junk\0PYTHONPATH=/x\0")
        os.close(write)
        self.assertEqual(bp.read_env(read), {"HTTPS_PROXY": "http://p:3128", "LANG": "C"})

    def test_home_and_the_n2c_state_are_not_mounted(self):
        argv, _ = self.argv(["observability"])
        mounted = [b[0] for flag in ("--bind", "--ro-bind") for b in self.pairs(argv, flag)]
        self.assertNotIn(os.path.expanduser("~"), mounted)
        self.assertFalse([m for m in mounted if "/n2c" in m])


@unittest.skipUnless(bwrap_works(), "bubblewrap cannot start a sandbox here")
class Runs(Env):
    """Real sandboxes, with a fake uv."""

    def setUp(self):
        super().setUp()
        # Inside another sandbox these three are bind mounts of deleted files and cannot be bound again.
        patch = mock.patch.object(
            bp, "ETC_FILES", tuple(f for f in bp.ETC_FILES if f not in ("resolv.conf", "hosts", "ld.so.cache"))
        )
        patch.start()
        self.addCleanup(patch.stop)
        self.cfg = self.config()

    def run_probe(self, *args, cwd=None, environ=None, script="demo/scripts/probe.py"):
        request = {"op": "run", "script": script, "args": list(args), "cwd": cwd or self.work}
        return bp.handle_request(self.cfg, request, environ or {"PATH": "/usr/bin:/bin"})

    def test_the_script_sees_its_own_token_and_nothing_else(self):
        reply = self.run_probe("a", "--b")
        self.assertTrue(reply["ok"], reply)
        self.assertEqual(reply["exit"], 0)
        seen = json.loads(reply["stdout"])
        self.assertEqual(seen["args"], ["a", "--b"])
        self.assertEqual(seen["cwd"], self.work)
        self.assertEqual(list(seen["tokens"]), ["observability"])
        self.assertEqual(seen["creds_listing"], ["observability"])
        self.assertEqual(reply["stderr"], "to stderr\n")

    def test_another_script_of_the_skill_can_have_another_token(self):
        with open(os.path.join(self.skills, "demo", "scripts", "other.py"), "w") as handle:
            handle.write(PROBE)
        seen = json.loads(self.run_probe(script="demo/scripts/other.py")["stdout"])
        self.assertEqual(list(seen["tokens"]), ["github"])

    def test_the_helpers_environment_does_not_reach_the_script(self):
        reply = self.run_probe(
            environ={"PATH": "/usr/bin:/bin", "GH_TOKEN": "leak", "PYTHONPATH": "/evil", "LANG": "C.UTF-8"}
        )
        env = json.loads(reply["stdout"])["env"]
        for name in ("GH_TOKEN", "PYTHONPATH"):
            self.assertNotIn(name, env)
        self.assertIn("LANG", env)
        self.assertIn("BWRAP_SANDBOX", env)

    def test_the_exit_code_and_stderr_come_back(self):
        reply = self.run_probe("fail")
        self.assertEqual(reply["exit"], 3)

    def test_failures_are_counted_per_token(self):
        self.run_probe("fail")
        self.run_probe()
        entry = bp.describe_tokens(self.cfg)["tokens"]["observability"]
        self.assertEqual((entry["runs"], entry["failures"]), (2, 1))
        self.assertEqual(entry["last_failure"]["exit"], 3)
        self.assertEqual(entry["last_failure"]["script"], "demo/scripts/probe.py")

    def test_a_file_written_in_the_working_directory_is_there_afterwards(self):
        with open(os.path.join(self.skills, "demo", "scripts", "write.py"), "w") as handle:
            handle.write("open('out.txt', 'w').write('hello')\n")
        self.assertEqual(self.run_probe(script="demo/scripts/write.py")["exit"], 0)
        with open(os.path.join(self.work, "out.txt")) as handle:
            self.assertEqual(handle.read(), "hello")

    def test_the_script_cannot_write_its_skill_or_see_the_host_home(self):
        with open(os.path.join(self.skills, "demo", "scripts", "poke.py"), "w") as handle:
            handle.write(
                "import os, sys\n"
                "try:\n    open(os.path.join(%r, 'demo', 'planted'), 'w')\n    print('wrote')\nexcept OSError:\n    print('read-only')\n"
                "print(os.path.exists(%r))\n" % (self.skills, os.path.expanduser("~/.ssh"))
            )
        out = self.run_probe(script="demo/scripts/poke.py")["stdout"].split()
        self.assertEqual(out, ["read-only", "False"])

    def test_a_slow_script_is_killed(self):
        with open(os.path.join(self.skills, "demo", "scripts", "slow.py"), "w") as handle:
            handle.write("import time\ntime.sleep(30)\n")
        with mock.patch.object(bp, "RUN_TIMEOUT", 1):
            started = time.time()
            reply = self.run_probe(script="demo/scripts/slow.py")
        self.assertLess(time.time() - started, 10)
        self.assertEqual(reply["exit"], 124)
        self.assertIn("killed", reply["stderr"])

    def test_a_script_that_writes_too_much_is_killed_and_the_output_is_cut(self):
        with open(os.path.join(self.skills, "demo", "scripts", "flood.py"), "w") as handle:
            handle.write("import sys\nwhile True:\n    sys.stdout.write('x' * 100000)\n    sys.stdout.flush()\n")
        with mock.patch.object(bp, "MAX_OUTPUT", 50000):
            started = time.time()
            reply = self.run_probe(script="demo/scripts/flood.py")
        self.assertLess(time.time() - started, 15)
        self.assertEqual(reply["exit"], bp.EXIT_TOO_MUCH_OUTPUT)
        self.assertLessEqual(len(reply["stdout"]), 50000)
        self.assertIn("more than 50000 bytes", reply["stderr"])

    def test_a_script_that_cannot_be_started_gets_an_answer_not_a_closed_connection(self):
        error = OSError(7, "Argument list too long")
        with mock.patch.object(bp.subprocess, "Popen", side_effect=error):
            reply = self.run_probe()
        self.assertFalse(reply["ok"])
        self.assertIn("could not be started", reply["error"])
        self.assertTrue(self.cfg.slots.acquire(False), "the slot must be free again")
        self.cfg.slots.release()

    def test_bwrap_is_started_with_nothing_but_path_so_no_clearenv_is_needed(self):
        real = subprocess.Popen
        seen = []

        def spy(argv, **kw):
            seen.append(kw["env"])
            return real(argv, **kw)

        hostile = {
            "PATH": "/usr/bin:/bin",
            "GH_TOKEN": "leak",
            "LD_PRELOAD": "/evil.so",
            "PYTHONPATH": "/evil",
            "LANG": "C",
        }
        with mock.patch.object(bp.subprocess, "Popen", spy):
            self.run_probe(environ=hostile)
        self.assertEqual(seen, [{"PATH": "/usr/bin:/bin"}])

    def test_a_proxy_password_reaches_the_script_but_not_a_command_line(self):
        real = subprocess.Popen
        seen = []

        def spy(argv, **kw):
            seen.append(list(argv))
            return real(argv, **kw)

        proxy = "http://user:hunter2@proxy.example:3128"
        with mock.patch.object(bp.subprocess, "Popen", spy):
            reply = self.run_probe(environ={"PATH": "/usr/bin:/bin", "HTTPS_PROXY": proxy})
        self.assertEqual(json.loads(reply["stdout"])["proxy"], proxy)
        self.assertFalse([a for argv in seen for a in argv if "hunter2" in a])

    def test_settings_are_not_written_to_a_pipe_nobody_reads_yet(self):
        used = []
        real = bp.tempfile.TemporaryFile
        with mock.patch.object(bp.tempfile, "TemporaryFile", lambda: used.append(1) or real()):
            proxy = "http://user:hunter2@proxy.example:3128/" + "x" * 8000
            reply = self.run_probe(environ={"PATH": "/usr/bin:/bin", "HTTPS_PROXY": proxy})
        self.assertEqual(json.loads(reply["stdout"])["proxy"], proxy)
        self.assertTrue(used)

    def test_the_mount_follows_the_directory_that_was_opened_even_if_its_path_is_replaced(self):
        with open(os.path.join(self.skills, "demo", "scripts", "ls.py"), "w") as handle:
            handle.write("import os\nprint(sorted(os.listdir('.')))\n")
        with open(os.path.join(self.work, "mine.txt"), "w") as handle:
            handle.write("original")
        other = os.path.join(self.d, "other")
        os.makedirs(other)
        with open(os.path.join(other, "secret.txt"), "w") as handle:
            handle.write("host secret")
        cfg = self.cfg
        os.rename(self.work, os.path.join(self.d, "work-moved"))
        os.symlink(other, self.work)
        script = os.path.join(self.skills, "demo", "scripts", "ls.py")
        argv = bp.sandbox_argv(cfg, script, [], self.work, {})
        out = subprocess.run(
            argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, pass_fds=tuple(cfg.pins.values()), check=False
        )
        self.assertEqual(out.stdout.decode().strip(), "['mine.txt']", out.stderr.decode())

    def test_too_many_runs_at_once_are_refused(self):
        held = [self.cfg.slots.acquire() for _ in range(bp.MAX_RUNS)]
        self.assertTrue(all(held))
        reply = self.run_probe()
        self.assertFalse(reply["ok"])
        self.assertIn("too many", reply["error"])


class Socket(Env):
    """The helper process itself, over its socket."""

    def start(self):
        os.makedirs(os.path.join(self.d, "run"))
        self.holder = subprocess.Popen(["sleep", "60"])
        self.addCleanup(self.holder.wait)  # cleanups run last in, first out: kill, then wait
        self.addCleanup(self.holder.kill)
        sock = os.path.join(self.d, "run", "sock")
        ready_r, ready_w = os.pipe()
        self.addCleanup(os.close, ready_r)
        self.helper = subprocess.Popen(
            [
                sys.executable,
                HELPER,
                "serve",
                "--socket",
                sock,
                "--parent",
                str(self.holder.pid),
                "--skills",
                self.skills,
                "--table",
                self.table,
                "--creds",
                self.creds,
                "--names",
                "observability,github",
                "--allow-dir",
                self.work,
                "--cache-dir",
                os.path.join(self.d, "cache"),
                "--bwrap",
                BWRAP,
                "--uv",
                self.uv,
                "--ready-fd",
                str(ready_w),
            ],
            pass_fds=(ready_w,),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        os.close(ready_w)
        self.addCleanup(self.helper.wait)
        self.addCleanup(self.helper.kill)
        self.assertEqual(os.read(ready_r, 16), b"ready\n")
        self.sock = sock

    def talk(self, raw):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(20)
            conn.connect(self.sock)
            conn.sendall(raw)
            data = b""
            while True:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
        return json.loads(data.decode())

    def test_the_socket_is_private_and_answers_tokens(self):
        self.start()
        self.assertEqual(os.stat(self.sock).st_mode & 0o777, 0o600)
        reply = self.talk(b'{"op": "tokens"}\n')
        self.assertTrue(reply["ok"])
        self.assertEqual(sorted(reply["tokens"]), ["github", "observability"])

    def test_a_request_that_is_not_json_gets_an_error_not_a_crash(self):
        self.start()
        self.assertFalse(self.talk(b"not json\n")["ok"])
        self.assertFalse(self.talk(b"[1]\n")["ok"])
        self.assertTrue(self.talk(b'{"op": "tokens"}\n')["ok"])

    def test_a_request_that_is_too_long_is_refused(self):
        self.start()
        line = b'{"op": "run", "args": ["' + b"x" * (bp.MAX_REQUEST + 10) + b'"]}\n'
        self.assertFalse(self.talk(line)["ok"])

    def test_the_client_finds_the_socket_in_the_environment(self):
        self.start()
        with mock.patch.dict(os.environ, {"N2SN_PASSTHROUGH": self.sock}):
            self.assertTrue(bp.ask({"op": "tokens"})["ok"])
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("N2SN_PASSTHROUGH", None)
            with self.assertRaises(SystemExit):
                bp.ask({"op": "tokens"})

    def test_the_helper_and_its_directory_go_when_the_launcher_does(self):
        self.start()
        self.holder.send_signal(signal.SIGKILL)
        self.holder.wait()
        self.helper.wait(timeout=15)
        self.assertFalse(os.path.exists(os.path.join(self.d, "run")))


class Deadlines(Env):
    """The helper's server in this process, with short limits."""

    def start(self, connections=32, request_timeout=1, reply_timeout=1):
        os.makedirs(os.path.join(self.d, "run"))
        cfg = self.config()
        for name, value in (
            ("MAX_CONNECTIONS", connections),
            ("REQUEST_TIMEOUT", request_timeout),
            ("REPLY_TIMEOUT", reply_timeout),
        ):
            patch = mock.patch.object(bp, name, value)
            patch.start()
            self.addCleanup(patch.stop)
        self.server = bp.Server(cfg)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.sock = cfg.socket

    def connect(self):
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(conn.close)
        conn.settimeout(10)
        conn.connect(self.sock)
        return conn

    def test_a_client_that_sends_nothing_is_closed_after_the_deadline(self):
        self.start(request_timeout=1)
        conn = self.connect()
        started = time.time()
        self.assertEqual(conn.recv(100), b"")
        self.assertLess(time.time() - started, 5)

    def test_a_client_that_sends_a_byte_at_a_time_is_cut_off_by_the_whole_request_deadline(self):
        self.start(request_timeout=1)
        conn = self.connect()
        started = time.time()
        closed = False
        for byte in b'{"op": "tokens"' + b" " * 40:
            try:
                conn.sendall(bytes([byte]))
            except OSError:
                closed = True
                break
            time.sleep(0.3)
            conn.settimeout(0.01)
            try:
                if conn.recv(10) == b"":
                    closed = True
                    break
            except socket.timeout:
                pass
            except OSError:
                closed = True
                break
        self.assertTrue(closed)
        self.assertLess(time.time() - started, 5)

    def test_a_client_that_sends_half_a_line_is_closed_too(self):
        self.start(request_timeout=1)
        conn = self.connect()
        conn.sendall(b'{"op": "tok')
        self.assertEqual(conn.recv(100), b"")

    def test_the_helper_still_answers_after_a_silent_client(self):
        self.start(request_timeout=1)
        silent = self.connect()
        time.sleep(1.5)
        conn = self.connect()
        conn.sendall(b'{"op": "tokens"}\n')
        self.assertTrue(json.loads(conn.recv(65536).decode())["ok"])
        self.assertEqual(silent.recv(100), b"")

    def test_a_connection_over_the_cap_is_told_so_at_once(self):
        self.start(connections=2, request_timeout=5)
        held = [self.connect(), self.connect()]
        time.sleep(0.3)
        started = time.time()
        extra = self.connect()
        reply = json.loads(extra.recv(1000).decode())
        self.assertFalse(reply["ok"])
        self.assertIn("busy", reply["error"])
        self.assertLess(time.time() - started, 2)
        self.assertEqual(len(held), 2)

    def test_a_slot_is_free_again_when_a_connection_ends(self):
        self.start(connections=1, request_timeout=1)
        first = self.connect()
        self.assertEqual(first.recv(100), b"")
        time.sleep(0.3)
        conn = self.connect()
        conn.sendall(b'{"op": "tokens"}\n')
        self.assertTrue(json.loads(conn.recv(65536).decode())["ok"])

    def test_a_client_that_does_not_take_its_reply_does_not_keep_its_slot(self):
        self.start(connections=1, reply_timeout=1)
        big = {"ok": True, "pad": "x" * (16 << 20)}
        with mock.patch.object(bp, "handle_request", lambda cfg, request: big):
            slow = self.connect()
            slow.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            slow.sendall(b'{"op": "tokens"}\n')
            time.sleep(3)
        conn = self.connect()
        conn.sendall(b'{"op": "tokens"}\n')
        self.assertTrue(json.loads(conn.recv(65536).decode())["ok"])


class Table(Env):
    def test_a_bad_token_name_in_the_table_stops_the_helper(self):
        self.write_table({"demo": ["../github"]})
        with self.assertRaises(SystemExit):
            self.config()


if __name__ == "__main__":
    unittest.main()
