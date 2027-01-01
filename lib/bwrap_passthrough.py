#!/usr/bin/env python3
"""Token passthrough for the bw* sandbox launchers (see docs/bw-wrappers.md, "N2C token passthrough").

Standard library only; runs on Python 3.6 (RHEL 8 platform-python) and later.

    bwrap_passthrough.py serve --socket PATH --parent PID --skills DIR --table FILE --creds DIR
        --names NAME[,NAME...] [--allow-dir DIR]... [--session ID] [--uv PATH] [--python VERSION]
        [--cache-dir DIR] [--ready-fd N]
        The helper. The launcher starts it OUTSIDE the sandbox, one per session. It listens on a unix
        socket that the sandbox gets, and runs a skill script on request in a small sandbox of its own
        that holds the one token its skill is listed for. The agent's sandbox never has the token.

    bwrap_passthrough.py call SCRIPT [ARGS...]      run SKILL/PATH through the helper (for tests)
    bwrap_passthrough.py tokens                     what the helper holds (no token values)

The client commands find the socket in $N2SN_PASSTHROUGH.

Protocol: one JSON line in, one JSON line out, then the connection closes.

    {"op": "run", "script": "loki-logs/scripts/loki.py", "args": ["labels"], "cwd": "/abs/dir"}
      -> {"ok": true, "exit": 0, "stdout": "...", "stderr": "..."}     (or {"ok": false, "error": "..."})
    {"op": "tokens"}
      -> {"ok": true, "tokens": {"NAME": {"present": true, "mtime": N, "claims": {...}, "runs": N, ...}}}

What it will and will not run:

- Only a script under --skills (the deployed copy, which the agent cannot write) whose skill is a key of
  the table (skill -> token names; "skill/relative/path" keys are more specific). Anything else is refused.
- Only with a working directory under an --allow-dir: the directories the launcher gave the agent read-write.
- The script sandbox has read-only system directories, the skills, the table's tokens for that skill
  (mounted read-only), the --allow-dir directories, a private uv cache and the host's network. It has no
  HOME, no other token and no n2c session. Its environment is rebuilt from a short list, and uv is told to
  read no configuration, so a file in the working directory cannot change what runs.
- A token is read for a run only if its name is in --names and its file is a regular file, not a symlink.

`tokens` returns, for each token: whether it is there, when the file changed, the claims an Entra access
token carries (aud, scp, roles, upn, exp, iat) and how many scripts ran with it and how many failed.
It never returns a token.
"""

import argparse
import base64
import json
import logging
import logging.handlers
import os
import re
import shutil
import signal
import socket
import socketserver
import stat
import struct
import subprocess
import sys
import threading
import time

NAME_RE = re.compile(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?$")
PART_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
MAX_REQUEST = 1 << 20
MAX_ARG = 64 << 10
MAX_OUTPUT = 16 << 20
MAX_TOKEN_BYTES = 16 << 10
MAX_EPOCH = 4102444800  # year 2100: a planted claim cannot break date formatting
RUN_TIMEOUT = 600
MAX_RUNS = 8
DEFAULT_PYTHON = "3.12"
TAG = "bwrap-passthrough"
# The files of /etc a script needs to resolve names and check certificates.
ETC_FILES = (
    "resolv.conf",
    "hosts",
    "nsswitch.conf",
    "passwd",
    "group",
    "ld.so.cache",
    "ld.so.conf",
    "ld.so.conf.d",
    "localtime",
    "ssl",
    "pki",
    "crypto-policies",
    "alternatives",
)
# Only these come from the helper's own environment into the script sandbox.
KEEP_ENV = ("LANG", "LC_ALL", "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy")
SANDBOX_NAME = (
    "bwrap-passthrough"  # BWRAP_SANDBOX in the script sandbox: the skills' library then reads the mounted token
)


class Refused(Exception):
    """A request that is not allowed. The message is safe to show the agent (it holds no secret)."""


def clean(text, limit=120):
    flat = re.sub(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]", " ", str(text)).strip()
    return flat if len(flat) <= limit else flat[: limit - 1] + "\u2026"


def within(path, root):
    return path == root or path.startswith(root.rstrip("/") + "/")


class Config(object):
    def __init__(self, args):
        self.socket = args.socket
        self.parent = args.parent
        self.session = args.session
        self.skills = os.path.realpath(args.skills)
        self.creds = os.path.realpath(args.creds)
        self.names = set(n for n in args.names.split(",") if n)
        self.allow = [os.path.realpath(d) for d in args.allow_dir]
        self.uv = args.uv or shutil.which("uv") or ""
        self.python = args.python
        self.cache = args.cache_dir
        with open(args.table) as handle:
            table = json.load(handle)
        self.table = dict((k, [str(n) for n in v]) for k, v in table["skills"].items())
        for names in self.table.values():
            for name in names:
                if not NAME_RE.match(name):
                    raise SystemExit("bwrap_passthrough: bad token name in the table: %s" % name)
        self.stats = {}
        self.lock = threading.Lock()
        self.slots = threading.BoundedSemaphore(MAX_RUNS)

    def token_names(self):
        """The token names the helper may hand to a script: in --names, and in the table."""
        return set(n for names in self.table.values() for n in names) & self.names

    def token_file(self, name):
        path = os.path.join(self.creds, name, "token")
        try:
            st = os.lstat(path)
        except OSError:
            return None
        if not stat.S_ISREG(st.st_mode):
            return None
        return path


def read_small(path):
    """(text, mtime) of a token file, or None. No symlink, no FIFO, no more than MAX_TOKEN_BYTES."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_TOKEN_BYTES:
            return None
        return os.read(fd, MAX_TOKEN_BYTES).decode("utf-8", "replace"), st.st_mtime
    finally:
        os.close(fd)


def claims_of(text):
    """The few claims of an Entra access token that say what it is for, or None (an opaque token)."""
    parts = text.strip().split(".")
    if len(parts) != 3 or not parts[1]:
        return None
    try:
        raw = base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4))
        data = json.loads(raw.decode("utf-8"))
    except ValueError:
        return None
    if not isinstance(data, dict):
        return None
    out = {}
    if isinstance(data.get("aud"), str):
        out["aud"] = clean(data["aud"])
    if isinstance(data.get("scp"), str):
        out["scp"] = [clean(s, 64) for s in data["scp"].split()[:64]]
    if isinstance(data.get("roles"), list):
        out["roles"] = [clean(r, 64) for r in data["roles"][:64] if isinstance(r, str)]
    for key in ("upn", "preferred_username"):
        if isinstance(data.get(key), str):
            out["upn"] = clean(data[key])
            break
    for key in ("exp", "iat"):
        value = data.get(key)
        if isinstance(value, (int, float)) and not isinstance(value, bool) and 0 < value < MAX_EPOCH:
            out[key] = value
    return out


def describe_tokens(cfg):
    result = {}
    for name in sorted(cfg.token_names()):
        entry = {"present": False, "skills": sorted(k for k, v in cfg.table.items() if name in v)}
        path = cfg.token_file(name)
        got = read_small(path) if path else None
        if got:
            text, mtime = got
            entry.update(present=bool(text.strip()), mtime=mtime)
            claims = claims_of(text)
            if claims is not None:
                entry["claims"] = claims
        with cfg.lock:
            stats = cfg.stats.get(name, {})
            entry.update(runs=stats.get("runs", 0), failures=stats.get("failures", 0))
            if "last_failure" in stats:
                entry["last_failure"] = stats["last_failure"]
        result[name] = entry
    return {"ok": True, "tokens": result}


def resolve_script(cfg, rel):
    """(skill, real path, token names) for SKILL/PATH, or Refused."""
    if not isinstance(rel, str):
        raise Refused("script must be a string")
    parts = rel.split("/")
    if len(parts) < 2 or not all(PART_RE.match(p) for p in parts):
        raise Refused("script must be SKILL/PATH with plain names")
    skill = parts[0]
    if skill not in cfg.table:
        raise Refused("skill '%s' does not run through the passthrough" % skill)
    path = os.path.realpath(os.path.join(cfg.skills, *parts))
    if not within(path, os.path.join(cfg.skills, skill)) or not os.path.isfile(path):
        raise Refused("no such script in skill '%s'" % skill)
    names = cfg.table.get(rel, cfg.table[skill])
    return skill, path, [n for n in names if n in cfg.token_names()]


def resolve_cwd(cfg, cwd):
    if not isinstance(cwd, str) or not cwd.startswith("/") or "\0" in cwd:
        raise Refused("cwd must be an absolute path")
    real = os.path.realpath(cwd)
    if not os.path.isdir(real) or not any(within(real, root) for root in cfg.allow):
        raise Refused("cwd is not inside a directory this session may write")
    return real


def resolve_args(args):
    if not isinstance(args, list) or not all(isinstance(a, str) and "\0" not in a and len(a) <= MAX_ARG for a in args):
        raise Refused("args must be a list of strings")
    if sum(len(a) for a in args) > 8 * MAX_ARG:
        raise Refused("args are too long")
    return args


def sandbox_argv(cfg, script, tokens, cwd, environ):
    """The bwrap command for one run, and the environment it is started with."""
    argv = [
        "bwrap",
        "--die-with-parent",
        "--new-session",
        "--unshare-pid",
        "--unshare-ipc",
        "--unshare-uts",
        "--ro-bind",
        "/usr",
        "/usr",
    ]
    for link, target in (("/bin", "usr/bin"), ("/sbin", "usr/sbin"), ("/lib", "usr/lib"), ("/lib64", "usr/lib64")):
        if os.path.islink(link):
            argv += ["--symlink", target, link]
        elif os.path.isdir(link):
            argv += ["--ro-bind", link, link]
    argv += ["--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp"]
    for name in ETC_FILES:
        argv += ["--ro-bind-try", "/etc/" + name, "/etc/" + name]
    argv += ["--ro-bind", cfg.skills, cfg.skills]
    uv = os.path.realpath(cfg.uv)
    if not within(uv, "/usr"):
        argv += ["--ro-bind", uv, uv]
    argv += ["--bind", cfg.cache, cfg.cache]
    for root in cfg.allow:
        argv += ["--bind", root, root]
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": "/tmp",
        "UV_CACHE_DIR": os.path.join(cfg.cache, "uv"),
        "UV_PYTHON_INSTALL_DIR": os.path.join(cfg.cache, "python"),
        "BWRAP_SANDBOX": SANDBOX_NAME,
    }
    env.update((k, environ[k]) for k in KEEP_ENV if k in environ)
    if tokens:
        env["N2SN_CREDS_DIR"] = cfg.creds
        for name in tokens:
            path = cfg.token_file(name)
            if path:
                argv += ["--ro-bind", path, path]
    argv += ["--chdir", cwd, "--clearenv"]
    for key, value in sorted(env.items()):
        argv += ["--setenv", key, value]
    argv += [
        "--",
        uv,
        "run",
        "--quiet",
        "--no-config",
        "--no-project",
        "--python",
        cfg.python,
        "--script",
        script,
    ]
    return argv


def run_script(cfg, request, environ):
    skill, script, tokens = resolve_script(cfg, request.get("script"))
    cwd = resolve_cwd(cfg, request.get("cwd"))
    args = resolve_args(request.get("args", []))
    if not cfg.uv:
        raise Refused("uv is not installed on the host")
    argv = sandbox_argv(cfg, script, tokens, cwd, environ) + args
    started = time.time()
    if not cfg.slots.acquire(False):
        raise Refused("too many scripts are running; try again")
    try:
        proc = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
            env={"PATH": environ.get("PATH", "/usr/bin:/bin")},
        )
        try:
            out, err = proc.communicate(timeout=RUN_TIMEOUT)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            out, err = proc.communicate()
            err += b"\nbwrap_passthrough: killed after %d seconds\n" % RUN_TIMEOUT
            proc.returncode = 124
    finally:
        cfg.slots.release()
    code = proc.returncode
    with cfg.lock:
        for name in tokens:
            stats = cfg.stats.setdefault(name, {"runs": 0, "failures": 0})
            stats["runs"] += 1
            if code:
                stats["failures"] += 1
                stats["last_failure"] = {"script": request["script"], "exit": code, "t": int(started)}
    log(
        cfg,
        "run script=%s exit=%s secs=%.1f cwd=%s tokens=%s args=%s"
        % (request["script"], code, time.time() - started, cwd, ",".join(tokens) or "-", clean(" ".join(args), 200)),
    )
    return {
        "ok": True,
        "exit": code,
        "stdout": out[:MAX_OUTPUT].decode("utf-8", "replace"),
        "stderr": err[:MAX_OUTPUT].decode("utf-8", "replace"),
    }


_logger = logging.getLogger(TAG)


def log(cfg, text):
    _logger.info("session=%s %s", cfg.session or "-", text)


def setup_log():
    logging.raiseExceptions = False  # a log line that cannot be sent must not stop a run
    _logger.setLevel(logging.INFO)
    try:
        handler = logging.handlers.SysLogHandler(address="/dev/log")
        handler.setFormatter(logging.Formatter(TAG + ": %(message)s"))
        _logger.addHandler(handler)
    except OSError:
        _logger.addHandler(logging.NullHandler())


def handle_request(cfg, request, environ=None):
    environ = os.environ if environ is None else environ
    try:
        if not isinstance(request, dict):
            raise Refused("the request must be a JSON object")
        if request.get("op") == "tokens":
            return describe_tokens(cfg)
        if request.get("op") == "run":
            return run_script(cfg, request, environ)
        raise Refused("unknown op")
    except Refused as err:
        log(cfg, "refused %s" % clean(err, 200))
        return {"ok": False, "error": str(err)}


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        cfg = self.server.cfg
        creds = self.request.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
        if struct.unpack("3i", creds)[1] != os.getuid():
            return
        line = self.rfile.readline(MAX_REQUEST + 1)
        try:
            if len(line) > MAX_REQUEST:
                raise ValueError("request too long")
            request = json.loads(line.decode("utf-8"))
        except ValueError:
            reply = {"ok": False, "error": "the request is not one line of JSON"}
        else:
            reply = handle_request(cfg, request)
        self.wfile.write((json.dumps(reply) + "\n").encode("utf-8"))


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

    def __init__(self, cfg):
        self.cfg = cfg
        old = os.umask(0o177)
        try:
            socketserver.UnixStreamServer.__init__(self, cfg.socket, Handler)
        finally:
            os.umask(old)


def watch_parent(pid, server):
    while True:
        time.sleep(1)
        try:
            os.kill(pid, 0)
        except OSError:
            server.shutdown()
            return


def serve(args):
    for path in (args.skills, args.creds):
        if not os.path.isdir(path):
            raise SystemExit("bwrap_passthrough: %s is not a directory" % path)
    os.makedirs(args.cache_dir, mode=0o700, exist_ok=True)
    cfg = Config(args)
    setup_log()
    server = Server(cfg)
    signal.signal(signal.SIGTERM, lambda *_: threading.Thread(target=server.shutdown).start())
    threading.Thread(target=watch_parent, args=(cfg.parent, server), daemon=True).start()
    log(cfg, "start skills=%s tokens=%s" % (cfg.skills, ",".join(sorted(cfg.token_names())) or "-"))
    if args.ready_fd is not None:
        os.write(args.ready_fd, b"ready\n")
        os.close(args.ready_fd)
    try:
        server.serve_forever()
    finally:
        log(cfg, "end")
        server.server_close()
        shutil.rmtree(os.path.dirname(cfg.socket), ignore_errors=True)
    return 0


def ask(request):
    path = os.environ.get("N2SN_PASSTHROUGH", "")
    if not path:
        raise SystemExit("bwrap_passthrough: N2SN_PASSTHROUGH is not set: start the sandbox with --n2c-passthrough")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.connect(path)
        conn.sendall((json.dumps(request) + "\n").encode("utf-8"))
        data = b""
        while True:
            chunk = conn.recv(1 << 16)
            if not chunk:
                break
            data += chunk
    return json.loads(data.decode("utf-8"))


def call(args):
    reply = ask({"op": "run", "script": args.script, "args": args.args, "cwd": os.getcwd()})
    if not reply.get("ok"):
        sys.stderr.write("bwrap_passthrough: %s\n" % reply.get("error"))
        return 2
    sys.stdout.write(reply["stdout"])
    sys.stderr.write(reply["stderr"])
    return reply["exit"]


def tokens(_args):
    print(json.dumps(ask({"op": "tokens"}), indent=2))
    return 0


def parser():
    top = argparse.ArgumentParser(prog="bwrap_passthrough.py", description=__doc__.split("\n\n")[0])
    commands = top.add_subparsers(dest="command")
    one = commands.add_parser("serve")
    one.add_argument("--socket", required=True)
    one.add_argument("--parent", type=int, required=True)
    one.add_argument("--skills", required=True)
    one.add_argument("--table", required=True)
    one.add_argument("--creds", required=True)
    one.add_argument("--names", required=True)
    one.add_argument("--allow-dir", action="append", default=[])
    one.add_argument("--session", default="")
    one.add_argument("--uv", default="")
    one.add_argument("--python", default=DEFAULT_PYTHON)
    one.add_argument("--cache-dir", required=True)
    one.add_argument("--ready-fd", type=int)
    one.set_defaults(func=serve)
    two = commands.add_parser("call")
    two.add_argument("script")
    two.add_argument("args", nargs=argparse.REMAINDER)
    two.set_defaults(func=call)
    commands.add_parser("tokens").set_defaults(func=tokens)
    return top


def main(argv=None):
    args = parser().parse_args(argv)
    if not args.command:
        parser().print_usage(sys.stderr)
        return 2
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
