# `bw*` sandboxed CLI wrappers

The `bw*` wrappers in `bin/` run AI CLI tools inside a [bubblewrap][bwrap]
(`bwrap`) sandbox to enforce NSLS-II sandboxing policy: managed config,
masked privileged binaries, ephemeral auth on shared accounts, and
filesystem isolation from the rest of the host. See the NSLS-II
coding-agents documentation for the policy these wrappers implement.

All six wrappers use the shared library `lib/bwrap_sandbox_lib.sh`
for sandbox construction (`bwopenchamber` through `bwopencode2`, which it
sources). Each wrapper's `--help` is the authoritative
option list; the tables below summarise the common surface.

[bwrap]: https://github.com/containers/bubblewrap

## Requirements

- `bash` >= 4.x (the wrappers use `[[ ]]` and arrays)
- `bubblewrap` (`bwrap`) >= 0.4.0
  - binary masking is verified on RHEL 8.10 (`bubblewrap-0.4.0-3.el8_10`) and EL9 (0.6.3)
- For the private network namespace, one of: `pasta` (package `passt`,
  RHEL 9 and later), or
  `slirp4netns` >= 0.4.0 with libslirp >= 4.3.0 (package `slirp4netns`,
  RHEL 8 AppStream) and `python3` (or RHEL 8's
  `/usr/libexec/platform-python`); plus `/dev/net/tun` and unprivileged user
  namespaces on the host. Without them the wrappers stop (exit status 3)
  unless run with `--share-net` (see [Network](#network)). `ss` (iproute) is
  used to find busy ports for `--publish`.
- For the [network log](#network-log): `systemd-cat` (systemd) with a running
  journal, or `logger` (util-linux) with `/dev/log`. Without either the
  wrappers warn and run without the log. Python 3.6+ (standard library) to
  condense it and to name destinations (DNS relay).

## Managed system paths

When present, the wrappers expose administrator-managed paths as optional,
read-only mounts. They do not expose the rest of the corresponding `/etc`
configuration directories.

- OpenCode: `/etc/opencode/skills` and `/etc/opencode/AGENTS.md`
- OpenCode 2 (`bwopencode2`): `/etc/opencode/skills`, `/etc/opencode/agents`,
  `/etc/opencode/commands`, `/etc/opencode/plugins`, and
  `/etc/opencode/AGENTS.md`
- Codex: `/etc/codex/skills`
- Claude: `/etc/claude-code/.claude/skills` and
  `/etc/claude-code/managed-settings.json`
- Copilot: the shared skills tree `/nsls2/agents/skills`, at the same path
  inside the sandbox

## Shared agent skills

Shared agent skills are a deployment-managed skill collection published to
`/nsls2/agents/skills`. The deployment links the system skill directories above
to it. When those links are present, `bwopencode`, `bwopencode2`, `bwcodex`,
and `bwclaude` resolve them and mount the shared tree read-only at the same
paths inside their sandboxes. `bwcopilot` has no system skill directory, so it
mounts `/nsls2/agents/skills` read-only at that path; list it in Copilot's
`skillDirectories` setting. `/nsls2/agents` itself is not mounted, so a skill
refers to files beside it with relative paths such as `../_site/nsls2.md`.

Contribute or update skills through the deployment's documented contribution
workflow; do not edit its deployed checkout or managed aliases directly.

## Authoring directories

Each wrapper mounts, read-write, the directories where its tool reads
user-authored markdown definitions, so skills, agents, commands and prompts
can be created and edited from inside the sandbox and persist on the host.
The primary directories are created on the host when missing (not under
`--dry-run`); the additional locations are mounted only when they already
exist.

| Wrapper | Primary (always created) | Additional (if present) |
| --- | --- | --- |
| `bwopencode` | `~/.config/opencode/{skills,agents,commands}` | `~/.claude/{skills,agents,commands}`, `~/.agents/{skills,agents}` |
| `bwopencode2` | `~/.config/opencode2/opencode/{skills,agents,commands}` | `~/.claude/{skills,agents,commands}`, `~/.agents/{skills,agents}` |
| `bwclaude` | `~/.claude/{skills,agents,commands}` (under `$CLAUDE_CONFIG_DIR` when that is set) | |
| `bwcopilot` | `~/.copilot/{skills,agents}` | `~/.agents/skills` |
| `bwcodex` | `~/.codex/{skills,prompts}` | `~/.agents/skills` |

A common setup keeps skills in a separate repository and symlinks each one in
(for example `~/.agents/skills/some-skill -> ~/src/.../skills/some-skill`).
Each such symlink's resolved target is mounted read-write too, so the skill
works in the sandbox and editing it edits its source repository; the rest of
that repository is not exposed. A symlink that resolves into a blocked
location (such as `~/.ssh`), or to a directory that contains one, is skipped
with a warning, as is an authoring directory that does.

If the authoring directory itself is a symlink (for example
`~/.config/opencode/skills -> ~/dotfiles/skills`), its resolved target is
mounted at the usual path, but symlinks inside it are not followed this way;
each entry is mounted individually instead. Existing entries work, but a new
top-level entry created in the sandbox is discarded on exit.

## Common options

Every `bw*` wrapper accepts these options:

| Option | Effect |
| --- | --- |
| `--help`, `-h` | Show wrapper help, then the underlying tool's help when the tool is installed |
| `--dry-run` | Print the command (the network backend, the descriptor relay and `bwrap`) without executing it |
| `--exec CMD [ARGS...]` | Run `CMD` inside the sandbox instead of the tool. `CMD` is split on whitespace; following arguments are passed unchanged, e.g. `--exec bash -c 'env \| sort'` |
| `--init-auth` | Persist auth credentials to the host (first-time setup; not available in `bwopencode2`) |
| `--new-session` | Force `bwrap --new-session` (stricter isolation; breaks SIGWINCH) |
| `--ro-path PATH` | Read-only mount an existing path; its canonical target is mounted at the same canonical destination. Use only narrow paths. |
| `--rw-path PATH` | Read-write mount an existing path; its canonical target is mounted at the same canonical destination. Use only narrow paths. |
| `--n2c-token NAME` | Mount the N2C access token `NAME` read-only so skills in the sandbox can call NSLS-II APIs. May be repeated; `--n2c-token all` mounts every token present. Off by default. See [N2C access tokens](#n2c-access-tokens) |
| `--github-tokens` | Forward every `GH_TOKEN_*` environment variable into the sandbox so the agent can authenticate `gh`. Off by default. In `--dry-run` mode, token values are printed as `REDACTED`. Use per-command token selection inside the sandbox: `GH_TOKEN="$GH_TOKEN_NSLS2" gh pr list -R NSLS2/repo` |
| `--no-sandbox-context` | Do not generate the [sandbox context file](#sandbox-context) that tells the agent what is mounted |
| `--publish PORT[:SANDBOXPORT]` | Make a server in the sandbox reachable on the host at a per-user, per-session loopback address. May be repeated. See [Network](#network) |
| `--publish-addr ADDR` | Use `ADDR` (in `127.0.0.0/8`) for `--publish` instead of the derived address, for example `127.0.0.1` for OAuth redirects |
| `--host-port PORT[:SANDBOXPORT]` | Make the host's `127.0.0.1:PORT` reachable in the sandbox at `127.0.0.1:SANDBOXPORT`, which it then takes. May be repeated (pasta only) |
| `--share-net` | Share the host network instead of a private namespace (the behaviour before private namespaces); not with the forwarding options |
| `--net-backend pasta\|slirp4netns` | Use only this backend for the private namespace (normally pasta, else slirp4netns) |

`--ro-path` and `--rw-path` may be nested: a path nested under another
overrides it, so `--rw-path DIR --ro-path DIR/sub` mounts `DIR` read-write but
keeps `DIR/sub` read-only (the reverse, a read-only tree with one writable
subdirectory, works too). A path given as both `--ro-path` and `--rw-path` is
rejected. The masks on privileged binaries are the very last step, applied after all
other mounts and the environment setup, so a path that covers their directory
(for example `--ro-path /usr`) does not undo them.

Tool-specific options are listed in each wrapper's section below.

## N2C access tokens

`n2c-token` (installed by the NSLS2/ansible `base` role) signs a user in to the
NSLS2 N2C Entra app on the host and keeps a short-lived access token per
NSLS-II API in `/run/user/<uid>/nsls2/creds/<name>/token`, for example
`observability`, `docs` and `epics`. Skills read those files.

- **Nothing is mounted by default.** `--n2c-token NAME` mounts
  `creds/NAME/token` read-only at the same path; repeat it for several tokens.
  `--n2c-token all` mounts every token in the directory that you can enter.
  `all` together with names means all.
- **Only token files are mounted**, one file each. `n2c-token` rewrites a token
  in place, so a mounted file sees every refresh while the timer runs.
- **The refresh token is never mounted.** The MSAL cache (`cache.json`) lives
  in `/run/user/<uid>/nsls2/n2c` and is on the blocked list, so `--ro-path` and
  `--rw-path` refuse it and refuse a directory that contains it. The creds
  directory itself is allowed.
- **Automatic mounts cannot expose it either.** Directories the launcher mounts
  whole (the npm, pixi and prek caches, ccache, the tool data and cache directories)
  are only checked for being blocked themselves. So, after all mounts are built,
  the launch stops with an error if any bind mount's source (as written or with
  symlinks resolved) is, contains or lies inside the N2C session directory, for
  example with `N2C_STATE_DIR` set inside `~/.npm`, or `~/.npm` being a symlink to
  a directory that holds it. The default
  location, under `/run/user/<uid>`, is never inside such a directory.
- **The tokens are checked like an ssh private key** (see
  [Checks](#checks-on-the-credentials) below): a directory or token that
  someone else could read or replace stops the launch.
- **A missing token only warns**; run `n2c-token login` on the host. An empty
  token is mounted, with a warning: it is filled in place, so a mounted file
  shows the token as soon as it is written and every refresh after that,
  while the `n2c-token` timer runs (`n2c-token install` on the host).
- **Locations.** `N2SN_CREDS_DIR` and `N2C_STATE_DIR` override the two
  directories, as they do for `n2c-token`.
- **The sandbox is told where the tokens are.** The sandbox environment is
  scrubbed, so when at least one token is mounted the launcher sets
  `N2SN_CREDS_DIR` inside the sandbox to the credentials directory, even when
  the host uses a non-default location. Nothing is set when no token is mounted.

Example: `bwopencode2 --n2c-token observability --n2c-token epics`.

### Checks on the credentials

The launcher refuses to mount tokens that someone else could read or replace,
the way `ssh` refuses a private key that others can read. Each of these stops
the launch with an error:

- `N2SN_CREDS_DIR` is an absolute path with no symlink, `.`, `..` or doubled
  `/` in it, so use the real path (`/run/...`, not `/var/run/...`): a symlink
  could be changed between the check and the mount.
- Every directory above it, up to `/`, is owned by you or by root and is not
  writable by its group or others. Otherwise someone could rename a parent and
  put their own tree, with a token you did not check, in its place. A
  directory such as `/tmp`, which others can write to, is refused.
- The creds directory is **owned by you or by root**. Each token directory and
  each token has **the same owner**, so a tree is yours throughout (n2c-token)
  or root's throughout (a service account's tokens).
- The creds directory, each token directory and each token are **not writable
  by their group** and have **no permission at all for others** (mode `0750`,
  `0700`, `0640`, `0600` or `0440` pass; `0755`, `0775` or `0644` do not).
  Group read, and group enter for a directory, are allowed.
- The directories are real directories, you can enter a token directory and
  read its token, and a token is a regular file, not a symlink.

`--n2c-token all` skips token directories you cannot enter.

### Service accounts

A service account has no `n2c-token` session. A root service on the host (for
example a timer that gets app-only tokens with a certificate) keeps the same
`creds/NAME/token` files up to date, and the account only reads them. Nothing
extra is needed: the creds directory is owned by root, and the launcher uses
the same checks.

```bash
N2SN_CREDS_DIR=/run/nsls2/agent/creds bwopencode2 --n2c-token all
```

The warnings then say the tokens are kept by a root service instead of "Run:
n2c-token login". A service that keeps tokens this way should create the
creds directory and each token directory as `root:GROUP` with mode `0750`, and
each token as `root:GROUP` with mode `0440`, where `GROUP` is the group of the
account that runs the sandbox, and rewrite a token in place (the same file)
rather than replace it, because the sandbox mounts the file itself.

#### The AI gateway token

A service account that sends its requests to the AIFAPIM gateway through an
agents product needs a second credential next to its subscription key
(`AIFAPIM_API_KEY`, sent as `x-api-key`): an Entra ID token, sent as
`Authorization: Bearer`. The root service keeps that token in the same layout,
as the token named `aifapim`, so it is mounted like any other:

```bash
export N2SN_CREDS_DIR=/run/nsls2/agent/creds
export AIFAPIM_HOST=aifapim.nsls2.bnl.gov  # gitleaks:allow (a public host name)
export AIFAPIM_TOKEN_FILE=/run/nsls2/agent/creds/aifapim/token
bwopencode2 --n2c-token aifapim --n2c-token observability
```

`bwopencode2` passes `AIFAPIM_TOKEN_FILE` into the sandbox, which is a path and
not the token. The `aifapim-entra` OpenCode 2 plugin (NSLS2/n2snskills,
`plugins/`) reads the file on every request, because the token changes every 15
minutes, and does nothing unless both `AIFAPIM_HOST` and `AIFAPIM_TOKEN_FILE`
are set. `bwopencode` does not forward the variable: OpenCode 1 does not load
the plugin.

## Sandbox context

An agent that does not know it runs in a sandbox guesses: it takes a read-only
bind mount of a resolved symlink for a hard link, or expects `~/.ssh` to exist.
Every launcher therefore writes a short markdown description of the session
and makes the tool load it.

- **Built from the real mounts.** `build_sandbox_context` walks the final
  `bwrap` arguments, so the text always matches the session, including
  `--ro-path` / `--rw-path` mounts and a working directory outside `$HOME`.
- **Mounted at `~/.sandbox/AGENTS.md`**, read-only, with `--ro-bind-data` on a
  file descriptor (see [Descriptor relay](#descriptor-relay)). Nothing is
  written to the host, and no user file is
  overwritten. `BWRAP_SANDBOX` (launcher name) and `BWRAP_SANDBOX_CONTEXT`
  (the path) are set in the sandbox for scripts and skills.
- **Contents** (about 50 lines): `$HOME` is a tmpfs; same-inode files are bind
  mounts, not hard links, and are edited at their source; the working directory
  (its access taken from the effective mounts) and whether it is a git root; a
  Network section (private namespace, DNS, the published ports with their host
  URLs and the "bind `0.0.0.0`" rule, the host services and the sandbox ports
  they take); a
  table of every mount under `$HOME` marked `rw` / `ro` / `copy` (a writable
  copy of a host file, lost at exit) / `tmpfs`; the system mounts collapsed
  into one line each, with writable exceptions such as `--rw-path /usr/local`
  (and read-only exceptions below them) listed on their own, and `/tmp`
  described from its effective mount (`--rw-path /tmp` makes it the host's); what is not mounted (credential and rc files are named
  only when no mount exposes them); the disabled binaries; the *names* of
  passed-in variables (never values); and tool-specific notes (`bwopencode2`:
  use `--standalone`, plans in `~/.opencode/plan` are lost). A mount hidden by
  a later mount over its parent (for example `--ro-path` on the working
  directory) is left out. Control characters, `|` and backticks in paths are
  shown as `?`.
- **Snapshot.** The file is written at launch; the mounts of a running sandbox
  cannot change, so it stays correct for the whole session.

How each tool loads the file, always in addition to the user's own instruction
files:

| Launcher | Mechanism | If the user already sets the same thing |
| --- | --- | --- |
| `bwopencode`, `bwopencode2` | `OPENCODE_CONFIG_CONTENT='{"instructions":["<file>"]}'`; the list is added to the user's `instructions` (tested with 1.19.4 and 2.1.4, including a project `opencode.json`). A host value of this variable is dropped, as before. | Not applicable: lists are combined |
| `bwclaude` | `--append-system-prompt-file <file>`; adds to the default system prompt and leaves `CLAUDE.md` alone | A user `--append-system-prompt[-file]` wins; warning, file only mounted |
| `bwcodex` | `-c developer_instructions=<text>`; a separate message that leaves `AGENTS.md` alone | `developer_instructions` in any form (also a quoted, dotted or profile key, or an inline table) in the system, user or any project `config.toml` from the repository root down, or anywhere in the arguments, wins; warning, file only mounted |
| `bwcopilot` | `COPILOT_CUSTOM_INSTRUCTIONS_DIRS=~/.sandbox`; Copilot reads that directory's `AGENTS.md` in addition to its usual files | A host value is not forwarded (it never was), so nothing is replaced |

`--exec` mounts the file and sets the two variables but adds no loader, since
the command is not the agent.

`--dry-run` prints the generated file after the command, with the other
generated files (`/etc/resolv.conf`, `/etc/hosts`).
`--no-sandbox-context` removes the file, the variables and the loader.

To check by hand, ask the agent a question only the file can answer ("is a
read-only file under `$HOME` with the same inode as a dotfiles file a hard
link?"), or for Copilot run `bwcopilot instruction list`.

## Network

Every sandbox runs in its own network namespace, provided by the first usable
backend:

1. [pasta](https://passt.top) (package `passt`, RHEL 9 and later, Fedora);
2. else [slirp4netns](https://github.com/rootless-containers/slirp4netns)
   (package `slirp4netns`, RHEL 8 AppStream);
3. else the launch **stops** (exit status 3), naming what is missing for each
   backend, unless `--share-net` is given.

So sandboxes are isolated by default, with one explicit escape hatch.

- **Outbound connections work** (model gateway, package installs, docs). Egress
  is not filtered.
- **The host's loopback is unreachable.** Services bound to `127.0.0.1` on the
  host (OpenCode's own server, language servers, CUPS, local databases, Tiled
  or queueserver dev instances, other users' sessions) cannot be reached from
  the sandbox, and `ss -ltn` inside shows only the sandbox's own sockets.
  `127.0.0.1` inside is the sandbox's private loopback.
- **Nothing the agent listens on is reachable from the host**, unless
  published (below).
- **Not hidden:** host services bound to a non-loopback address (sshd on
  `0.0.0.0:22`, the Tailscale address) stay reachable, as from any other
  machine.
- **`--share-net`** shares the host network instead: the behaviour before
  private namespaces, for workflows that need the host's loopback services or
  ports, or hosts where neither backend works. The host's `/etc/resolv.conf`
  and `/etc/hosts` are mounted, host loopback services are reachable, sandbox
  listeners are visible on the host, and the
  [sandbox context file](#sandbox-context) says so. It cannot be combined with
  the forwarding options or `--net-backend` (exit status 1). Prefer
  `--host-port` / `--publish` for single ports.
- **`--net-backend pasta|slirp4netns`** uses only that backend (no
  fallthrough), for testing the slirp4netns path on a host with pasta, or for
  diagnosis.

`BWRAP_NET_BACKEND` in the sandbox is `pasta`, `slirp4netns` or `none`
(`--share-net`).

| | pasta | slirp4netns | `--share-net` |
| --- | --- | --- | --- |
| Address in the sandbox | the host's | `192.168.254.100` (IPv4 only) | the host's |
| Outbound traffic leaves from | the host's address | the host's address | the host |
| DNS | `169.254.1.1`, forwarded to the host's resolver | `192.168.254.3`, forwarded to the host's resolver | the host's `resolv.conf` |
| `--publish`, `--publish-addr` | yes | yes (at most 64 ports) | no |
| `--host-port` | yes | no: the launch stops (exit 3) rather than drop it | no |
| Speed | close to native | slower (user-mode TCP/IP); fine for API calls | native |

With `--host-port`, a host without a working pasta stops even if slirp4netns
would work.

DNS: the host's resolver is usually on loopback (`127.0.0.53`), so the sandbox
gets a generated `/etc/resolv.conf` naming the backend's DNS address, which the
backend forwards to the first nameserver in the host's `/etc/resolv.conf`
(port 53 only), so split DNS (VPN, tailnet) keeps working. Only IPv4
nameservers are supported; the wrapper warns when the host has none. The host's
search domains are not passed on, so use fully qualified names. `/etc/hosts` is
the host's file.

### Opening ports

Both directions are off by default, opt-in per port and per launch, and
limited to loopback on both ends. Ports are `1024-65535`; a `LOW-HIGH` range
is accepted, and a mapped range must have the same length.

| Option | Direction | Host side | Sandbox side |
| --- | --- | --- | --- |
| `--publish PORT[:SANDBOXPORT]` | sandbox server → host | `127.H1.H2.S:PORT` (or `--publish-addr`) | the server on `SANDBOXPORT` (default `PORT`), which must listen on `0.0.0.0` |
| `--host-port PORT[:SANDBOXPORT]` | host service → sandbox | `127.0.0.1:PORT` | `127.0.0.1:SANDBOXPORT` (default `PORT`), held by pasta; pasta only |

Forwards are printed to stderr at launch, so they stay in the scrollback above
the TUI, and listed in the [sandbox context file](#sandbox-context). Inside the
sandbox `BWRAP_NET_PUBLISH`, `BWRAP_NET_PUBLISH_ADDR` and
`BWRAP_NET_HOST_PORTS` hold the same information.

```text
bwopencode2: network: private namespace (pasta); publish address 127.65.81.1
bwopencode2: publish    http://127.65.81.1:8000/  ->  sandbox :8000  (bind 0.0.0.0 inside)
bwopencode2: host-port  host 127.0.0.1:5432  ->  sandbox 127.0.0.1:5432  (host service sees a loopback client)
```

**`--publish`.** The host address is `127.H1.H2.S`: `H1.H2` comes from a hash
of your uid (`H1` is 1-254, so `127.0.0.1`, `127.0.0.53` and `127.0.1.1` are
never used), and `S` is the lowest session index (1-254) whose address has
none of the requested ports in use. Two users publishing port 8000 get
different addresses, a second sandbox of the same user gets the next index,
and your own dev server on `127.0.0.1:8000` does not collide. The address is
printed as a URL; there is no host name for it. Every `127/8` address is a
secure context in browsers. The host port is bound for the whole session,
whether or not a server runs. The server inside must bind `0.0.0.0` (or the
interface address): both backends deliver forwarded connections to the namespace's
interface, not its loopback; the context file tells the agent so. A port that
something on the host already holds on every address (`0.0.0.0:PORT`) is
refused at launch.

The backend binds the address only after the launcher has started it, so the
choice is made under a lock (`flock` on `claims.lock` in the
[runtime directory](#runtime-directory)), and each launch leaves a claim
(`claims/ADDR.PID`: launcher pid and its start time, host ports, launcher,
directory). Sandboxes of one user started at the same moment therefore get
different addresses. A claim whose process is gone (checked with the start
time, so a reused pid does not count) is removed by the next launch. A program
outside the launchers can still take a port first; pasta and slirp4netns then
fail to bind it and the launch stops.

**`--publish-addr ADDR`** replaces the derived address with `ADDR` (in
`127.0.0.0/8`). Use `127.0.0.1` for OAuth flows whose registered redirect URI
names it (some agent logins and MCP servers open a browser on the host that
calls back into the sandbox). The launch then fails if a requested port is
already in use or claimed by another of your sandboxes on `ADDR`.

**`--host-port`** makes one host loopback service visible in the sandbox at
`127.0.0.1:SANDBOXPORT` (and `localhost`), as pasta's `-T` does: pasta listens
on the sandbox's loopback and connects to the host's `127.0.0.1:PORT`. pasta
takes no other listening address for `-T`, so there is no separate name for
the host. That sandbox port is then taken: the agent cannot run its own server
on it, and a `--publish` to the same sandbox port is refused. To keep `PORT`
free in the sandbox (to run its own Postgres on 5432 next to the host's),
map it elsewhere: `--host-port 5432:15432`. The host side is always
`127.0.0.1`. Nothing checks that the host port is open or who owns it.
**The host service sees a loopback client and may trust it** (no password for
local connections, admin APIs): only forward services you would let the agent
use. These host ports are refused outright: `631` (CUPS), `2375`-`2376`
(Docker), `6000`-`6063` (X11), `41112` (Tailscale local API) and `49374`
(OpenCode 2 service, which runs tools outside any sandbox); the list is
`_NET_HOST_PORT_DENY` in the library.

**Not access control.** Any local user can connect to any `127/8` address, so
another user can reach your published ports; the per-user addresses prevent
accidental collisions, not access. Restricting that by uid would need
root-managed `nftables` rules.

To list the sandbox publications on a host:
`ss -ltn 'src 127.0.0.0/8' | grep -v ' 127\.0\.'`.

### Network log

Every launch records its network session in the host's system log, and with
pasta every connection as well. It is **always on**: there is no option to turn
it off. The records are written outside the sandbox, which can neither read nor
change them, and they are the data needed for a later egress allowlist.

| Record | Content |
| --- | --- |
| start | `event=start session=ID launcher=... user=NAME uid=... pid=... backend=... flows=logged\|unavailable pasta=VERSION publish=ADDR:PORTS host_ports=... dir=...` |
| dns | `session=ID user=NAME dns domain=github.com type=A proto=udp rcode=NOERROR answers=140.82.112.21`, plus `cname=...` when the answer went through aliases |
| open | `session=ID user=NAME flow=7 open proto=tcp dir=out src=ADDR:PORT dst=140.82.112.21:443 domain=github.com t=21.359` |
| close | `session=ID user=NAME flow=7 close proto=tcp dir=out dst=140.82.112.21:443 domain=github.com t=33.770 secs=12.411` |
| fail | `session=ID user=NAME flow=9 fail ...`: a connection that never became active (refused, unreachable) |
| end | `event=end session=ID ...`, when the sandbox has exited |

Every line is `key=value` (logfmt), so a log store's logfmt parser can filter
on any field. Every record after the start names both the session and the
user who started it, so a line can be attributed on its own. See
[Reading the network log](#reading-the-network-log) for how to fetch the
records.

- `dir` is `out` (the sandbox to the network), `publish` (a host client to a
  `--publish` port) or `host-port` (the sandbox to a `--host-port` service).
  `via=` is the address and port on the other side when either differs (the
  sandbox port for `publish`; for `--host-port 5432:15432` the host port, since
  the address is the same). `t` is seconds since pasta started; `secs` is the
  connection's duration. Flows still open when the session ends get a close
  with `reason=session-end`.
- `flow` is pasta's flow slot, which it reuses: it identifies a connection
  only between its open and its close.
- pasta logs no byte counts.
- `domain` is the domain of the last lookup, through the DNS relay, that
  returned the destination address. It is a record, not proof: several
  domains can share one address (CDNs), and a lookup that bypasses the relay
  (a query sent to `169.254.1.1` directly, DNS over HTTPS) leaves none.

- **Tag** (`SYSLOG_IDENTIFIER`): `bwrap-net`. `journalctl -t bwrap-net` shows
  all sessions; `journalctl -t bwrap-net -g ID` one. Inside the sandbox
  `BWRAP_SESSION` is the same ID, and the context file names it.
- **Who logged it.** Every record carries `user=NAME`, the account of the
  process that ran the launcher (`id -un`, not `$USER`, which the caller can
  set to anything). Characters outside `A-Za-z0-9._@-` in it are replaced by
  `_`, so it cannot split or forge a field. The `start` record also has `uid=`,
  `launcher=` and `dir=`. The user is the one who started the sandbox: the log
  does not say which process inside it made a request. Sessions started before
  this field was added have `user=` on their `start` and `end` records only;
  for those, find the session ID from the `start` record and select the other
  records by it.
- **Tool:** `systemd-cat` when the journal's stream socket exists and accepts a
  connection, else `logger` (util-linux) on `/dev/log` (journald or rsyslog).
  Both are tried at launch without logging anything; the launcher then writes
  the start record itself. With neither, the launch warns and continues
  without the log.
- **Flows only with pasta; DNS with either.** slirp4netns has no flow log, so
  with it the records are the start, the end and the DNS relay's lookups —
  which are then the only account of what the sandbox reached for. With
  `--share-net` (recorded as `backend=none`) there is no namespace to relay
  in, so only the start and end records are written. The start record says
  which is which: `flows=logged|unavailable dns=logged|unavailable`.
- When the launcher runs on a terminal it prints the tool and the session ID.
- **How (pasta).** pasta logs flows only at debug level, and at debug level it
  never uses syslog: without `--log-file` it writes every line, timestamped,
  to its stderr. So pasta gets `--debug` (and not `--quiet`), with its stderr
  on a FIFO in the launch's [session directory](#runtime-directory), and a
  reader started by the launcher (outside the sandbox) turns the lines into
  log records:
  - **Why stderr and not `--log-file`.** pasta opens its log file read-write
    (to rotate it). On SELinux hosts (Fedora, RHEL) pasta runs in its own
    domain, `pasta_t`, which passt's policy lets only *append* to FIFOs
    labelled `user_tmp_t`; the open is denied and pasta exits before the
    sandbox starts. An inherited append-only descriptor is allowed. (A
    read-write one, or any other descriptor on the FIFO that pasta is not
    allowed, is silently replaced with `/dev/null` at the exec into
    `pasta_t`, so the launcher opens its stderr with `>>` and keeps no other
    descriptor on the FIFO across the exec.)
  - The reader (`lib/bwrap_netlog.py condense`) opens the FIFO first; the
    launcher waits for its "ready" before it opens its stderr on it, so the
    open does not block and nothing is lost. The reader ignores end-of-file
    and stops only when the launcher process, which is pasta by then, is
    gone (it is no longer the reader's parent), after draining the pipe. Then
    it writes the end record and removes the session directory.
  - With Python, if the tool dies, or stays alive but stops reading, the
    reader goes on reading and drops the lines, so pasta never blocks on it.
    Lines wait in memory, up to 8 MiB, for a writer thread (which writes what
    is waiting in one go); when that is full they are dropped (a tool that is
    only slow, behind a burst larger than that, loses lines too), and the next
    line that is queued carries a
    `condense level=warn msg=log-tool-behind dropped=N` note in front of it. At the end the end record and the queue get 5 seconds in all, and
    the tool 5 more to exit, before it is killed; if it was not reading, the
    reader says on its stderr how many records were lost. Without Python the
    bash supervisor writes synchronously, and a tool that stops reading stalls
    it.
  - pasta prints its setup first, and if it fails to start, its error. The
    descriptor relay (pasta's command) prints a marker on the FIFO and reopens
    your stderr: by path when it is a terminal or a file, else (a pipe)
    through a second FIFO that the reader copies, byte for byte and as it
    arrives (a prompt without a newline is not held back). If pasta stops before the
    marker, the reader prints pasta's lines on your terminal, prefixed
    `pasta:`, just after the launcher has exited. (With slirp4netns the same
    FIFO, marker and reader are used for the DNS relay's lines, and a failed
    start shows the identity mapper's message prefixed `slirp4netns:`.)
  - **Condensed.** pasta's debug log has about 34 lines per connection (state
    changes, timers, ACK and buffer bookkeeping) and its setup dump. The reader
    keeps one line when a connection opens and one when it closes and drops
    the rest (in a real session, 5000 lines became 280). It writes to
    `systemd-cat` / `logger` itself. pasta's version is in the start record
    (`pasta=`), from `pasta --version`.
  - Without Python a bash supervisor copies pasta's lines to the log as they
    are.
- **DNS relay (both backends).** To name destinations, `lib/bwrap_netlog.py dns`
  listens on `127.53.0.1:53` (UDP and TCP) in the sandbox's network namespace,
  forwards each lookup to the backend's DNS (`169.254.1.1`, pasta's DNS
  forward, or `192.168.254.3`, slirp4netns's built-in one; the addresses
  below are pasta's) and writes one `dns` line per lookup to the log, before
  it answers, so the name is known when the connection that follows is
  logged. With slirp4netns the relay cannot bind port 53 itself; see
  [Implementation notes: slirp4netns](#implementation-notes-slirp4netns). The condenser keeps a map from the answers'
  addresses to domains. The sandbox's `/etc/resolv.conf` lists the relay first
  and `169.254.1.1` second, so lookups go on working, at once, if the relay is
  down (its port is then closed); pasta's own leg of a relayed lookup (UDP to
  `169.254.1.1:53`) is not logged as a connection.
  - The relay limits itself to 16 workers and 32 queued requests. On overload,
    a UDP query gets a logged `SERVFAIL` (allowing the client's next resolver
    to answer); a new TCP connection is closed. Each TCP query uses its own
    upstream connection, even if the client keeps its connection open.
  - The descriptor relay starts it before bwrap, as root of pasta's user
    namespace, which may bind port 53 there; it then drops every capability.
    It runs outside bwrap: the agent cannot see it (separate process
    namespace), and cannot take its port (it has no capabilities).
  - The descriptor relay waits until it listens (it says so on a pipe) before
    starting bwrap, at most 0.25 s, so the first lookups are logged too. In
    practice that is a Python start, some tens of milliseconds.
  - It exits when bwrap does.
- Both need Python 3.6 or later, standard library only (RHEL 8's
  `/usr/libexec/platform-python`, else `python3`). Without it pasta's lines go
  to the log unfiltered, and DNS goes straight to `169.254.1.1`.

### Reading the network log

**Wire format.** Each record is one syslog line (RFC 5424: priority `<14>`,
timestamp, host, tag `bwrap-net`, the writer's pid) followed by the logfmt
fields, for example:

```text
<14>1 2026-01-01T12:00:00+00:00 HOST bwrap-net 1234 - - session=0123456789ab user=alice dns domain=github.com type=A proto=udp rcode=NOERROR answers=140.82.112.21
<14>1 2026-01-01T12:00:05+00:00 HOST bwrap-net 1234 - - session=0123456789ab user=alice flow=7 open proto=tcp dir=out src=10.0.0.5:44464 dst=140.82.112.21:443 domain=github.com t=21.359
```

The records are written on the host the launcher runs on, so the first place to
read them is that host's journal. If you forward syslog to a central log store,
the records are there too, with the tag and the sending host as the fields your
pipeline keeps from the syslog header. Which names it gives them depends on the
pipeline (the journal's `SYSLOG_IDENTIFIER` is not always kept as a label), so
check the names in your store before writing a selector. The message is the
whole line above.

**On the host (journal).**

```bash
journalctl -t bwrap-net --since '-12h'              # every session on this host
journalctl -t bwrap-net -g 'session=ID'             # one session
journalctl -t bwrap-net -g 'user=NAME '             # everything one user's sandboxes did
journalctl -t bwrap-net -g 'event=start.*user=NAME' # a user's sessions
journalctl -t bwrap-net -g ' dns domain='           # DNS lookups only
```

Inside a sandbox, `BWRAP_SESSION` is the session ID (the context file names it
too).

**Everything one user's agents looked up.** Select the user's `dns` records,
for example `journalctl -t bwrap-net -g 'user=NAME dns domain='`, and count by
`domain`. The `start` records (`-g 'event=start.*user=NAME'`) give the session
IDs, and also the launcher, directory and backend, which say whether flows and
DNS were logged. For sessions from before `user=` was on every record, find the
session IDs first, then select by them (`-g 'session=(ID1|ID2) dns domain='`).

A and AAAA lookups are separate records (`type=`), so count by `domain` and
`type` to tell them apart, or divide by about two for the number of names
looked up.

**What is and is not in the log.**

- Sessions with `dns=unavailable` (`--share-net`, `backend=none`) have a start
  and an end record only.
- Sessions with `flows=unavailable` (slirp4netns) have DNS records but no
  `open`/`close` records. For those, DNS is the only account of what was
  reached.
- `domain` on a flow is the last relayed lookup that returned that address, so
  treat it as a record, not proof (see above).
- A session that is still running has no `end` record yet.

### Implementation notes: pasta

- pasta runs outside bwrap, as you, and starts the sandbox. Default pasta
  behaviour is overridden where it would re-expose the host's loopback:
  `--no-map-gw` (the gateway address would otherwise map to the host's
  loopback) and `-T none` / `-U none` (`auto` would forward every port bound
  on the host's loopback into the namespace). `-t none` / `-u none` keep
  inbound ports closed unless `--publish` is given.
- pasta maps you to uid 0 in its user namespace, so bwrap runs the agent in a
  nested user namespace as your real uid and gid (`--unshare-user --uid
  --gid`); file ownership looks as before and the agent has no capabilities.
- **Not tested: pasta with bwrap 0.4.0.** pasta maps you to uid 0 alone
  (its source writes `0 <uid> 1`), and bwrap 0.4.0 run with `--unshare-user
  --uid <your uid>` in such a namespace stopped with `unable to drop root uid:
  Invalid argument` on RHEL 8.10 (see
  [Implementation notes: slirp4netns](#implementation-notes-slirp4netns)).
  Whether pasta with bwrap 0.4.0 hits the same error has not been tried: the
  RHEL 8 hosts tested have bwrap 0.4.0 and no pasta. The launcher does not
  check for it.
- pasta renames the host to `pasta-<name>`; bwrap's `--unshare-uts
  --hostname` restores the real name.
- `--no-pidns` is passed when the installed pasta supports it (2026-09 and
  later); older pasta adds a PID namespace, inside which bwrap nests its own.
- `ping` may not work (ICMP depends on the host's `ping_group_range`).
- Nested namespaces in the sandbox (rootless podman) still do not work.

### Implementation notes: slirp4netns

slirp4netns cannot start the sandbox; it attaches to an existing network
namespace. The launch has two steps, and the launcher still `exec`s in the
foreground, so the terminal, job control, the exit status and
`--die-with-parent` behave as before:

```text
launcher ─┬─ helper (background): waits for the namespace, starts slirp4netns,
          │    adds the --publish forwards, then releases the sandbox
          └─ exec env -i ... python -I -c <_NET_NS_IDENTITY> [--dns ...] --
               bash <descriptor relay> -- bwrap --unshare-user --uid --gid
               --info-fd --block-fd --sync-fd ... -- <tool>
```

- **The tool does not start before the network is ready**: bwrap waits on
  `--block-fd` until the helper writes to it.
- **The launcher, not bwrap's `--unshare-net`, creates the namespaces.**
  Because bwrap mounts `/dev`, it nests the sandbox in a second user namespace
  inside the one that owns the network namespace. slirp4netns joins the user
  namespace of the process it is given, so it would have no rights over the
  network. Unsharing in the launcher leaves its own process holding a single
  user namespace that owns the network namespace, and slirp4netns attaches to
  it.
- **The ids are mapped to themselves, not to root.** The launcher unshares and
  writes the maps itself, in about fifteen lines of Python
  (`_NET_NS_IDENTITY`), instead of calling `unshare --user --map-root-user
  --net`. With that root map, bwrap 0.4.0 (RHEL 8.10) run with `--uid <your
  uid>` stopped with `unable to drop root uid: Invalid argument`: its
  `drop_privs()` calls `setuid(<your uid>)` when `geteuid() == 0`, and your
  uid is not mapped there (`EINVAL`). With your uid mapped to itself, bwrap
  starts and the agent runs as your uid. slirp4netns joins the namespace and
  configures `tap0` in it.

  Writing a single-line map of your own id needs no helper (no
  `newuidmap`, no `/etc/subuid`). The `unshare` on these hosts documents
  `--map-root-user` and no option that maps your own uid (its man page), so
  the launcher writes the map itself.
- Python (`python3`, or RHEL 8's `/usr/libexec/platform-python`) is therefore
  required for this backend, not only for `--publish`. Standard library only,
  3.6 or later.
- slirp4netns options: `--disable-host-loopback` (otherwise the gateway
  address `192.168.254.2` reaches the host's `127.0.0.1` on every port),
  `--cidr=192.168.254.0/24` (slirp's default, `10.0.2.0/24`, lies inside
  BNL's 10/8), the built-in DNS at `.3` (forwards port 53 only, with libslirp
  4.3.0 and later, which the launcher checks), `--mtu=65520`, and
  `--enable-seccomp` when `/etc/resolv.conf` resolves inside `/etc` or
  `/run`.
- **DNS lookups are logged**, and with no flow log they are the only account
  of what the sandbox reached for. The relay runs inside the network
  namespace and forwards to the backend's own DNS, so it is not pasta-only,
  but here it cannot bind port 53 for itself: under this map, after the
  mapper's exec and the descriptor relay's, it holds no capabilities (seen:
  `CapEff` 0, the bind refused). The mapper, which still has them after the
  unshare, brings loopback up (a new namespace starts with `lo` down) and
  binds the relay's UDP and TCP sockets before its exec, and leaves them on
  descriptors 88 and 89 for `DnsRelay.adopt`.
- **`--enable-sandbox` is not passed.** After joining the launcher's
  namespace, slirp4netns does `setegid(0)` (`main.c`); with no uid 0 mapped
  the launch stopped with `setegid(0)` / `parent failed`. Without privilege
  a process may write a single line to `uid_map`, mapping its own uid
  (`user_namespaces(7)`), so this namespace maps your uid and not uid 0.
  slirp4netns describes `--enable-sandbox` as "create a new mount namespace
  (and drop all caps except CAP_NET_BIND_SERVICE if running as the root)".
  `--enable-seccomp` is a separate option (slirp4netns applies the two
  independently) and is still passed; launches with it work under this map.
- slirp4netns runs in its own session (Ctrl-C does not reach it) with a
  scrubbed environment (no API keys). It exits when bwrap does: its
  `--exit-fd` is the other end of bwrap's `--sync-fd`.
- `--publish` uses slirp4netns's API socket (`add_hostfwd`, one request per
  port). The socket is in the launch's session directory (see
  [Runtime directory](#runtime-directory)), removed once the forwards are
  added, so nothing else can add forwards later.
- **On a setup failure** (slirp4netns does not start, a port cannot be
  published) the helper prints the reason and slirp4netns's last messages,
  kills the still-waiting sandbox (its pid comes from bwrap's `--info-fd`), so
  the tool never runs, and then bwrap. The exit status is then 137, not 3.
  The helper signals a process only after checking that it is the launcher
  (the helper's own parent) or a child of the launcher. If the launcher is
  already gone (the unshare or the descriptor relay failed and printed why),
  the helper notices within a poll interval, signals nothing, and exits.

### Runtime directory

The launcher keeps its network files (the slirp4netns pipes and API socket,
and the claims and logs described elsewhere in this section) in a directory of
its own, outside every sandbox:

- `$XDG_RUNTIME_DIR/bwrap-net`, else `/tmp/bwrap-net-<uid>`, mode 0700. A
  candidate is used only if its parent cannot be changed by other users (owned
  by you or root, and not writable by group or others, or sticky like `/tmp`)
  and it is then a real directory of yours with mode 0700; otherwise the next
  one is tried, and with none the launch stops (exit status 3). `TMPDIR` is
  never used: in a directory other users can write, they could swap the
  directory during the launch.
- Each launch works in its own `session.XXXXXXXX` subdirectory (`mktemp -d`), so
  several sandboxes of one user never share files there, and removes it when
  it no longer needs it.
- Both candidates are blocked paths: no sandbox can mount them, or a directory
  that contains them, as its working directory or with `--ro-path` /
  `--rw-path`. One sandbox therefore cannot reach the files of another, such as
  the slirp4netns API socket during its setup.

### Descriptor relay

bwrap reads some files from descriptors: `--file` for writable copies of
credentials and config (`bwclaude`, `bwcopilot`, `bwcodex`), `--ro-bind-data`
for generated files (the context file, `/etc/resolv.conf`, `/etc/hosts`).
pasta closes every inherited descriptor above 2, so the launcher does not open
them itself. It reserves their numbers; a short fixed bash script (the relay,
`_BWRAP_FD_RELAY_SHIM`) runs as the command of pasta or of the unshare step, opens each descriptor at its
number, from the host file or from generated text carried in an environment
variable that it then unsets, and execs bwrap. Nothing is staged on the host.

## Account check

Every `bw*` launcher runs `/opt/nsls2/libexec/agent-account-check` first
(before parsing any option, including `--help` and `--dry-run`) when that
script is installed (it is deployed by ansible). The script refuses root and
members of the shared/service-account group with a boxed message on stderr and
a non-zero exit status; the launcher exits with that status. The path is fixed
and cannot be overridden from the environment. When the script is not
installed nothing happens (the ACLs on the agent installs still apply).

## Agent binary resolution

After the account check every launcher resolves its agent command with the
shared `bwrap_resolve_tool` library function and distinguishes three failures
(each exits 1):

- **Restricted.** The command on `PATH` is a symlink whose target directory
  exists but cannot be entered by you (for example the ansible ACL that denies
  shared/service accounts access to the agent package directory). The launcher
  prints the same box as the ansible account check, without the two
  documentation links and with an extra line naming the tool
  (`'<tool>' is not available to this account.`). The box code in
  `lib/bwrap_sandbox_lib.sh` mirrors
  `roles/base/templates/agent-account-check.sh.j2` in NSLS2/ansible; the two
  must be kept in step.
- **Installed incorrectly.** The command is a dangling symlink, or a file that
  is not executable:
  `Error: '<tool>' is installed incorrectly (<path> points to a missing file or
  is not executable). Ask your system administrator.`
- **Not installed.** `Error: '<tool>' not found in PATH.` (plus an install
  hint for `bwcopilot` and `bwopencode2`).

Entries listed in `N2SNSCRIPTS_TOOL_EXCLUDE_PATH` are ignored in all three
cases.

## The launcher's own environment is trusted

The launchers run on the host with the environment of the shell that starts
them, and they cannot protect themselves from it. A dynamic loader variable
(`LD_PRELOAD`, `LD_LIBRARY_PATH`) or a shell start-up variable (`BASH_ENV`,
`ENV`) takes effect in the launcher's own `bash` before its first line runs, as
it does for your shell and every command you type. So do not point any of them
into a directory the sandbox can write to (`~/Projects`, `~/.pixi`, `~/.npm`, a
project environment): a file placed there would run on the host. What the
launchers start themselves is kept apart: the sandbox and its network helper
start under `env -i`, the `--serve-open` helper and browser with a minimal
environment, and `bwopenchamber`'s Node version probe in a sandbox of its own
with an empty environment and only the system and Node directories. Re-running the launcher under `env -i` would
not help, as it needs variables from your shell (`DISPLAY`, the `BWOPENCODE2_*`
options, `GH_TOKEN_*`).

## Credentials and secrets handling

- **Only four files of the XDG git directory are mounted.** From the host
  `${XDG_CONFIG_HOME}/git` directory (default `~/.config/git`) the wrappers
  mount `allowed_signers`, `config`, `ignore` and `attributes`, each read-only
  and only if present. The directory itself is never bound: nothing else in it
  is mounted, including `credentials` (the default file of git's `store`
  credential helper, holding plaintext passwords or tokens), and files created
  on the host later never appear in the sandbox. A listed file (or the whole
  directory) that resolves into a blocked location is skipped with a warning
  (`Warning: <path> resolves into a blocked location (<resolved>); not
  mounted.`) rather than aborting; a dangling symlink is skipped silently.
  `~/.ssh` is never mounted by any path. `$HOME` itself is a tmpfs, so
  `~/.git-credentials` is never visible. A credential helper that stores
  secrets elsewhere (for example `credential.helper = store --file=PATH`, or a
  path pulled in through a git `include`) is not covered; keep such files out
  of mounted locations. Signing commits inside the sandbox is not possible
  (`ssh-add` and `ssh-keygen` are masked and no agent socket is passed in).
  `allowed_signers` is mounted read-only, but `git` verifies SSH signatures
  with `ssh-keygen`, which is masked as well, so verify signatures on the host.
- **Default git credential stores are blocked paths.** `~/.git-credentials`
  and `$XDG_CONFIG_HOME/git/credentials` (the plaintext files of git's `store`
  credential helper) are on the blocked list, so a working directory or git
  root that contains one that exists (for example launching from
  `~/.config/git`), `--ro-path`, `--rw-path` and an `[include]` pointing at
  either are refused.
- **Blocked paths are matched at their symlink targets too.** Every entry of
  the blocked list is checked both as written and at its resolved target, so
  with `~/.config/git -> ~/dotfiles/git` the file `~/dotfiles/git/credentials`
  is blocked, and a symlinked `~/.git-credentials`, `~/.ssh` or `~/.config` is
  blocked at its target. This applies to `--ro-path`, `--rw-path`, git includes
  and the directory checks alike.
- **Paths are resolved before the blocked-path check.** Config entries and
  config directories (`~/.config/opencode*`), git include files, and the XDG
  `git`, `pixi/config.toml` and `ccache` locations are canonicalized with
  `realpath` (`readlink -f`) before the blocked-path check, so a symlinked
  parent directory (for example `~/.config/opencode2 -> ~/.aws`) cannot hide a
  blocked target; such a setup is refused with an error. A git include reached
  through a symlinked directory is mounted at both its real path and the path
  git opens. `..` in an include path is not collapsed lexically, because the
  kernel applies it to a symlink's target. Directories the path walks through
  before a `..` (for example `~/dotfiles` in `~/dotfiles/../x.conf`) are created
  in the sandbox. Symlinked directories under `$HOME` before a `..` (including
  a symlinked `~/.config/git`, whose four files are then mounted at the real
  target) are recreated in the sandbox as symlinks to their real target, so
  `..` resolves as on the host; a symlink whose target is in a blocked location
  is never recreated. If a needed symlink cannot be recreated (outside `$HOME`
  and not in a mounted tree, or dangling or blocked), the include is mounted at
  its real path only, with a warning. A host symlink at a path the launcher
  pre-creates in the sandbox home (`~/.config`, `~/.local`, `~/.local/share`,
  `~/.cache`, `~/bin`), or at any path already created or populated by an
  earlier mount, is not recreated either (bwrap cannot create a symlink where a
  directory exists): the sandbox sees a plain directory there and a warning is
  printed. Git then resolves `..` through it lexically; when every unrecreated
  symlink of an include is of this kind, the include is additionally mounted at
  its lexically collapsed path (for example `~/.config/shared` for
  `~/.config/git/../shared`), unless that path is already in use (never over
  `~/.gitconfig` or an XDG git file). Symlinks outside `$HOME` (for example
  under `/etc`, where only selected entries are bound) are not recreated: the
  four XDG git files are then mounted at the host path of the symlinked
  directory. A symlink that is itself the root of a directory mount (for
  example `~/bin -> ~/dotfiles/bin`, bound as a plain directory at `~/bin`) is
  not recreated either: the sandbox has a plain directory there, a warning is
  printed and the lexical fallback above applies. A symlink strictly inside a
  mounted tree (for example inside the working directory) keeps its host form
  and needs nothing.
- **Git includes are followed recursively.** `[include]` / `[includeIf]`
  `path =` entries of `~/.gitconfig` and `${XDG_CONFIG_HOME}/git/config` are
  followed through nested includes to a depth of 10 (git's own limit), each
  file is read once (include loops terminate), and an included file that
  resolves into a blocked location is neither read nor mounted (the launcher
  refuses it). Distinct include paths as written each get their own traversal
  directories (`~/first/../common.conf` and `~/second/../common.conf` both
  work), even when they name the same file; identical mounts are emitted once.
- **A directory that contains a blocked location is refused.** The working
  directory (the git root when inside a repository), `--ro-path` and
  `--rw-path` are checked on their canonical path: besides `$HOME`, its
  ancestors and anything inside a blocked tree, a directory that contains a
  blocked location that exists is refused with `Error: <context> '<dir>'
  contains the blocked path '<path>'. Refusing to mount.` (for example running
  from `~/.config` when `~/.config/gh` exists, or from a git root above
  `~/.ssh`); blocked locations that do not exist are ignored. `bwopencode2`
  also refuses a directory that equals or contains `~/.config/opencode2/opencode`
  (for example `~/.config/opencode2`), because `service.json` there is
  deliberately never mounted and a whole-directory bind would expose it.
- **Known limitations of the git include handling.** `includeIf` conditions
  are not evaluated, so every candidate include is mounted; includes configured
  only through the environment or `git -c include.path=...` are not seen; include
  chains deeper than 10 are ignored; unusual symlink layouts (for example a
  symlink at a directory-bind root or under a path the launcher pre-creates)
  fall back to a warning and a lexical mount, and git may still not find the
  file. Include values are decoded the way git does (double quotes, the
  escapes `\n \t \b \" \\`, trailing `#` or `;` comments, any case of
  `path`); a value that git itself would reject is skipped, and so is one that
  ends in a backslash (git's line continuation is not supported). Includes are tracked per path as opened, so two symlinks to one config
  are both followed. In short: an unusual include or symlink layout can lose git
  settings inside the sandbox. That does not expose credentials, so it is
  treated as a limitation of the sandbox, not a bug, and the include handling is
  not being extended further.
- **Forwarded variables stay off the command line.** Values passed through
  from the host (API keys, `GH_TOKEN_*`, ...) are given to `bwrap` in its
  environment via `env -i`, not as `--setenv` arguments, so they do not
  appear in `ps` output for the running sandbox (`/proc/<pid>/environ` is
  readable only by you). They are visible on `env`'s own command line only
  for the instant before it starts `bwrap`.
- **`--dry-run` redacts secrets.** Every printed variable (on the `env -i`
  line or as `--setenv NAME VALUE`) whose `NAME` contains (case-insensitive)
  `KEY`, `TOKEN`, `PASSWORD`, `SECRET`, or `CREDENTIAL` is printed with the
  value `REDACTED`. Only the printed text is redacted; the real launch passes
  the real values.

## Vendor traffic

The agents are meant to reach the AI gateway for models. Each tool also calls its
own vendor on its own: model catalogues, update checks, telemetry, feature flags,
plugin marketplaces. The launchers turn every such call off that has a switch, no
matter how harmless it looks. What is essential stays: the gateway, NSLS-II
services, source and package hosts (GitHub, npm, PyPI, conda) and documentation.
Codex keeps its login and API keys, because the lab provides Codex keys outside
the gateway. `bwcopilot` is not covered (GitHub is an enterprise vendor).

Each launcher sets the switches in the settings layer that ranks above the
user's and the repository's own settings, after the host variables, so a host or
project value cannot turn them back on:

| Launcher | Where | Switches |
| --- | --- | --- |
| `bwopencode2`, `bwopenchamber` | environment | `OPENCODE_DISABLE_MODELS_FETCH=1` (the model catalogue from `models.opencode.ai`, fetched at start and every 5 minutes; the built-in catalogue is used instead), `OPENCODE_DISABLE_AUTOUPDATE=1` (OpenCode 2 ignores the managed `"autoupdate": false`), `OPENCODE_DISABLE_FREE_MODELS=1` |
| `bwopencode` | environment | `OPENCODE_DISABLE_MODELS_FETCH=1` (hourly in OpenCode 1), `OPENCODE_DISABLE_AUTOUPDATE=1`; host switches that turn on web search through Exa or Parallel (including `OPENCODE_EXPERIMENTAL`) and `OPENCODE_ALWAYS_NOTIFY_UPDATE` are dropped |
| all OpenCode launchers | `OPENCODE_CONFIG_CONTENT` (always set, also with `--exec`) | `"disabled_providers": ["opencode"]` (the hosted provider at `opencode.ai/inference/...`), `"share": "disabled"`, `"autoupdate": false` |
| `bwopenchamber` | environment | `OPENCHAMBER_UPDATE_API_URL=http://127.0.0.1:9/` (the update check goes to the discard port of the sandbox's own loopback), besides enterprise mode and `OPENCHAMBER_PUSH_RELAY_DISABLED=true` |
| `bwclaude` | the same variables in the sandbox environment, and a managed settings file deployed by ansible (`/etc/claude-code/bwclaude/managed-settings.json`, compliance role) that the launcher mounts read-only at `/etc/claude-code/managed-settings.d/50-bwclaude.json`; a small managed settings file the launcher writes itself, mounted read-only at `/etc/claude-code/managed-settings.d/40-bwclaude-launcher.json`, with only `skipWebFetchPreflight` and `disablePluginDirectory`, so the two calls that have no variable are off even before ansible deploys its file (until then a `settings.json` can still override the variables) | `env`: `CLAUDE_CODE_USE_FOUNDRY=1`, `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, `DISABLE_TELEMETRY=1`, `DISABLE_ERROR_REPORTING=1`, `CLAUDE_CODE_DISABLE_FEATURE_FLAGS=1`, `DISABLE_UPDATES=1`, `DISABLE_FEEDBACK_COMMAND=1`, `CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY=1`, `CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL=1`, `CLAUDE_CODE_MODEL_CATALOG=0`, `ENABLE_CLAUDEAI_MCP_SERVERS=false`, `CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL=1`, `CLAUDE_CODE_DISABLE_ARTIFACT=1`, `DISABLE_LOGIN_COMMAND=1`, and `0` for every other provider switch (`CLAUDE_CODE_USE_{BEDROCK,VERTEX,GATEWAY,MANTLE,ANTHROPIC_AWS,ANTHROPIC_GOOGLE_CLOUD}`), `CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST` and `CLAUDE_CODE_ENABLE_TELEMETRY`, so a user or project `settings.json` cannot select another provider (the managed file repeats them in its `env`, which does outrank a `settings.json`); `CLAUDE_CODE_ENABLE_TELEMETRY` is the exception: a third managed file the launcher writes, `60-bwclaude-telemetry.json`, sorts after the ansible one and sets it to `1` when the host's `OTEL_*` settings turn [telemetry](#claude-code-telemetry) on and `0` otherwise; settings in the managed file: `skipWebFetchPreflight` (the WebFetch domain check, which sends each host name to `api.anthropic.com`), `disablePluginDirectory`, `disableClaudeAiConnectors`, `enableArtifact: false`, `disableRemoteControl`, `feedbackSurveyRate: 0` |
| `bwclaude` | host variables replaced or dropped | the host value of every variable above is replaced by the forced one (including the provider switches, `CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST` and `CLAUDE_CODE_ENABLE_TELEMETRY`); `CLAUDE_CODE_MANAGED_SETTINGS_PATH` is dropped |
| `bwcodex` | `-c` overrides before the user's arguments (not for `--exec`) | `analytics.enabled=false` and `otel.metrics_exporter="none"` (metrics to `ab.chatgpt.com`, analytics events to `chatgpt.com`; the [telemetry](#codex-telemetry) options come after them and set every `[otel]` exporter, to the host's `OTEL_*` endpoint or to `none`), `feedback.enabled=false`, `check_for_update_on_startup=false`, `features.daemon_auto_start=false` (the background server would not get the overrides; Codex runs its server in-process instead), `features.plugins=false`, `features.remote_plugin=false`, `features.apps=false`; host `CODEX_APP_SERVER_DISABLE_MANAGED_CONFIG` is dropped |

Why these layers: a variable alone is not enough for Claude Code, because the
`env` block of a user's `~/.claude/settings.json` overrides inherited variables
(an empty `CLAUDE_CODE_USE_FOUNDRY` would fall back to Anthropic's own API and
turn its telemetry back on); managed settings rank above it. For Codex, `-c`
ranks above the user's `config.toml`, profiles and a project's
`.codex/config.toml`, and `analytics.enabled` cannot be pinned in
`requirements.toml`. `OPENCODE_CONFIG_CONTENT` is the last config layer OpenCode 2
applies.

What the user loses: in-app updates and update notices (the installs are
managed), model lists newer than the installed release, OpenCode's hosted and
free models, OpenChamber's update prompt, Claude Code's `/login`, plugin
marketplace auto-install and directory, `/feedback`, the PR status badge and
`/release-notes`, and Codex plugins, apps and connectors (they can be turned
back on if requested). Explicit `-c` arguments a user gives `bwcodex` come after
the launcher's and still win. OpenCode 1's language server downloads (from
GitHub) are left on.

What is not stopped here, because the tool has no switch: OpenChamber's fallback
update check to the npm registry and the release notes it then fetches, and its
`models.dev` lookups; Codex's announcement fetch from `raw.githubusercontent.com`;
OpenCode's tree-sitter grammar downloads. A process the agent starts itself can
also change these variables. Refusing vendor host names in the DNS relay is the
next step.

Checked against OpenCode 1.19.6 and 2.4.1, OpenChamber 2.8.0, Claude Code
2.1.330 and Codex 0.171.0, by reading the installed binaries and Codex's source.
**Tests:** `tests/test-vendor-traffic.sh` (through `--dry-run`, with
`tests/bw-launcher-harness`) for `bwopencode`, `bwopencode2`, `bwclaude` and
`bwcodex`; `tests/test-bwopenchamber.sh` for `bwopenchamber`.
On a host, confirm with the network log ([Reading the network log](#reading-the-network-log)):
after a session of more than 15 minutes, no `models.opencode.ai`, `opencode.ai`,
`api.openchamber.dev`, `api.anthropic.com`, `downloads.claude.ai` or
`ab.chatgpt.com` lookups from the matching launcher.

## `bwopencode`

Launches [opencode](https://opencode.ai) inside a bubblewrap sandbox.

```text
bwopencode [bwopencode-options] [opencode arguments...]
```

Persists database, logs, plans, snapshots, storage, tool-output, and
project-dotfiles to the host data dir; `auth.json` is persisted only if
it already exists on the host (use `--init-auth` once to create it for
personal accounts).

Requires at least a minimal OpenCode config: `/etc/opencode/opencode.json` or
`opencode.jsonc` (deployed by ansible on managed hosts), or an `opencode.json`,
`opencode.jsonc` or `config.json` in `~/.config/opencode`. Either is enough.
If none exists the wrapper exits with status 2 before touching anything on the
host (`--dry-run` and `--exec` included; `--help` is unaffected). Only the
presence of a readable file is checked, not its content.

### `OPENCODE_*` environment allowlist

Only an allowlist of harmless `OPENCODE_*` behaviour toggles (46 names) is
forwarded from the host environment into the sandbox. **Behaviour change:**
any other host `OPENCODE_*` variable is now dropped (previously all were
passed). Sensitive or location-changing variables are deliberately excluded:
`OPENCODE_SERVER_PASSWORD` / `OPENCODE_SERVER_USERNAME` (an agent holding the
password and a route to an unsandboxed opencode server could drive it; the
private network namespace normally gives no such route), `OPENCODE_API_KEY`, `OPENCODE_CONSOLE_TOKEN`,
`OPENCODE_CONFIG*` / `OPENCODE_TUI_CONFIG` / `OPENCODE_PERMISSION` (inject
config or permissions and bypass the managed config), `OPENCODE_AUTH_CONTENT`,
`OPENCODE_DB` / `OPENCODE_*_DB`, `OPENCODE_MODELS_URL` / `OPENCODE_MODELS_PATH`,
and path or URL overrides.

Forwarded: `OPENCODE_DISABLE_{AUTOCOMPACT,CLAUDE_CODE,
CLAUDE_CODE_PROMPT,CLAUDE_CODE_SKILLS,DEFAULT_PLUGINS,EMBEDDED_WEB_UI,
EXTERNAL_SKILLS,FFF,LSP_DOWNLOAD,MOUSE,PROJECT_CONFIG,PRUNE,
TERMINAL_TITLE}`, `OPENCODE_ENABLE_{EXPERIMENTAL_MODELS,QUESTION_TOOL}`, the
`OPENCODE_EXPERIMENTAL_*` feature flags listed in the `_OPENCODE_ENV_ALLOWLIST`
array in `bin/bwopencode` (including `OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX`),
`OPENCODE_FAST_BOOT`, `OPENCODE_LOG_LEVEL`, `OPENCODE_PRINT_LOGS`,
`OPENCODE_PURE`, and `OPENCODE_SHOW_TTFD`. Not forwarded because of the
vendor-traffic policy ([Vendor traffic](#vendor-traffic)): the switches the
launcher forces (`OPENCODE_DISABLE_AUTOUPDATE`, `OPENCODE_DISABLE_MODELS_FETCH`),
web search through a third party (`OPENCODE_ENABLE_EXA`,
`OPENCODE_EXPERIMENTAL_EXA`, `OPENCODE_ENABLE_PARALLEL`,
`OPENCODE_EXPERIMENTAL_PARALLEL`, and `OPENCODE_EXPERIMENTAL`, which also turns
Exa on) and `OPENCODE_ALWAYS_NOTIFY_UPDATE`.
`OPENCODE_DISABLE_PROJECT_CONFIG` only disables a repository's own
`opencode.json` (stricter; it cannot override `/etc/opencode`).
`OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX` is a numeric output limit; because
its name contains `TOKEN`, `--dry-run` prints its value as `REDACTED` (the
real value is passed). `AIFAPIM_HOST` and `AIFAPIM_API_KEY` are forwarded as
before. With `--dry-run`, the **names** (never values) of dropped `OPENCODE_*`
variables are printed to stderr. To permit another variable, add it to
`_OPENCODE_ENV_ALLOWLIST` in `bin/bwopencode`.

### OpenCode telemetry

`bwopencode` and `bwopencode2` send OpenCode's OpenTelemetry logs and traces
wherever the launcher's environment says, with the same switch as
[`bwcodex`](#codex-telemetry): on when `OTEL_EXPORTER_OTLP_ENDPOINT` is set and
`OTEL_SDK_DISABLED` is not `true`, and off otherwise. The code is shared
(`resolve_opencode_otel` and `build_opencode_otel_env` in the library).

```sh
OTEL_EXPORTER_OTLP_ENDPOINT=https://otel.example.org:4318 bwopencode2
```

OpenCode's exporter is much simpler than Codex's or Claude Code's. Checked in
the OpenCode 1.19.6 source, the OpenCode 2.4.1 source, and OpenCode 2.3.2
against a local listener (2026-11-24), it:

- reads only `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_HEADERS` and
  `OTEL_RESOURCE_ATTRIBUTES`; there is no config option and no enable flag;
- sends logs to `<endpoint>/v1/logs` and traces to `<endpoint>/v1/traces`,
  over OTLP/HTTP with JSON bodies (no protobuf, no gRPC);
- sends no metrics;
- sets `service.name=opencode`, `service.version`, `deployment.environment.name`
  (the release channel), `opencode.client`, and `opencode.run` and
  `service.instance.id`, both a per-process run id, after the attributes from
  `OTEL_RESOURCE_ATTRIBUTES`; and drops every custom attribute when one entry
  of that variable cannot be parsed.

So the launcher passes the endpoint in only when the host's settings mean
exactly what OpenCode will do, and otherwise keeps telemetry off with a
warning:

| Host variable | What the launcher does |
| --- | --- |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Passed in without a trailing `/` (OpenCode appends `/v1/<signal>` as it is). Not an `http(s)://` URL: a warning, telemetry off |
| `OTEL_EXPORTER_OTLP_{LOGS,TRACES}_ENDPOINT` | Alone: a warning, telemetry off (OpenCode does not read them). With the general endpoint: accepted when equal to `<endpoint>/v1/logs` or `/v1/traces`, else a warning, telemetry off |
| `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT` | Ignored (no metrics) |
| `OTEL_EXPORTER_OTLP[_{LOGS,TRACES}]_PROTOCOL` | `http/protobuf` (the default) and `http/json` are accepted: an OTLP/HTTP receiver takes JSON on the same port. `grpc` or anything else: a warning, telemetry off |
| `OTEL_{LOGS,TRACES}_EXPORTER` | Both without `otlp` (`none`, `console`): telemetry off. Only one: a warning, telemetry off (OpenCode cannot export one without the other) |
| `OTEL_SDK_DISABLED=true` | Telemetry off |
| `OTEL_RESOURCE_ATTRIBUTES` | Kept, with the session's tags added after it, when OpenCode can parse it (`KEY=VALUE` entries, `%XX` escapes only). Otherwise a warning, and only the session's tags are passed |
| Timeout, temporality, compression | As for `bwcodex` (OpenCode ignores them; a command run in the sandbox may use them) |
| Headers, client key and certificate, CA certificate | As for `bwcodex`: not passed in, with a warning |

With telemetry on, the sandbox gets `OTEL_EXPORTER_OTLP_ENDPOINT`, the
session tags (`bwrap.launcher=bwopencode` or `bwopencode2`), and one line in
the sandbox context. The environment is set for `--exec` too, and with
`bwopencode2 --serve`.

- **No port is forwarded**, as for `bwcodex`: a collector on the host's
  loopback needs `--host-port PORT`, and the launcher warns once per port.
- **The session tag is `bwrap.session`.** OpenCode replaces the launcher's
  `service.instance.id` with its own run id (one per process: in
  `bwopencode2` the TUI and its `--standalone` server each have one), so
  join with the network log on `bwrap.session`.
- **What leaves OpenCode.** The logs are OpenCode's own log lines (what it
  writes to its log file), at its log level. In OpenCode 2 the first one,
  `cli starting`, holds the command line, so a prompt given to
  `opencode2 run` is in it. The traces carry span names, model and provider,
  token counts and cost (`gen_ai.*`, `opencode.usage.cost_usd`); the source
  attaches no prompt or response text to them (a live trace is still to be
  captured). OpenCode has no switches to redact or add content.
- **OpenCode 1: `experimental.openTelemetry`.** This config option adds the AI
  SDK's spans for every model call, which hold the full prompts, responses and
  tool definitions (the AI SDK records them unless told not to, and OpenCode
  does not tell it). The launcher never sets it, and warns when the managed
  config, the user config or an `opencode.json(c)` between the working
  directory and the repository root does (the persistent `.opencode/` is not
  checked). OpenCode 2 ignores the option.
- **Commands OpenCode runs** may inherit `OTEL_*`, so an instrumented program
  run by the agent may export to the same collector.

`tests/test-bwopencode-otel.sh` checks both launchers through `--dry-run`.

## `bwopencode2`

Launches [OpenCode 2](https://opencode.ai) (`opencode2`, npm `@opencode/cli`)
inside a bubblewrap sandbox. It is a separate wrapper from `bwopencode`
because OpenCode 2 uses different directories on the host and has a background
service that must not be reachable from the sandbox.

```text
bwopencode2 [bwopencode2-options] [opencode2 arguments...]
```

Requires the `opencode2` command on `PATH`, which the ansible base role
installs.

Requires at least a minimal OpenCode config, as `bwopencode` does: the
system-wide `/etc/opencode/opencode.json{,c}` (shared with `bwopencode`), or an
`opencode.json`, `opencode.jsonc` or `config.json` in
`~/.config/opencode2/opencode`. If neither exists the wrapper exits with
status 2. The OpenCode 1 config in `~/.config/opencode` is not used.

Accepts the common options above except `--init-auth`. Of the host's
environment it forwards `AIFAPIM_HOST`, `AIFAPIM_API_KEY` and
`AIFAPIM_TOKEN_FILE` (see "The AI gateway token" above), and only the
`OPENCODE_*` variables on the allowlist below. Telemetry follows the same rules
as `bwopencode` (see [OpenCode telemetry](#opencode-telemetry)).

### Host directories and sandbox locations

On the host OpenCode 2 follows the ansible-installed `opencode2` wrapper's
convention of separate `opencode2` directories. Inside the sandbox everything is
mounted at the **standard** locations (the same ones `bwopencode` uses, under
`$XDG_CONFIG_HOME` and so on), so the wrapper sets no `XDG_*` variable and git,
pixi and ccache find their config where the shared library mounts it.

For the same reason the sandbox does not run the ansible
`/usr/local/bin/opencode2` wrapper: it exports
`XDG_*_HOME=~/.{config,local/share,local/state,cache}/opencode2`, which would
point OpenCode 2 at empty directories inside the sandbox (no config, plugins or
database) and pass those variables on to every tool it runs. `bwopencode2` runs
the binary the wrapper runs,
`/opt/nsls2/opencode2/node_modules/@opencode/cli/bin/opencode.exe`, directly
and adds `--standalone` itself (see below). If that binary is missing it falls
back to `opencode2` from `PATH`. `--exec` runs its command unchanged, so use the
binary path there too, not `opencode2`.

| Host | Sandbox | Mount |
| --- | --- | --- |
| `~/.config/opencode2/opencode` | `~/.config/opencode` | read-only, symlinks resolved |
| `~/.local/share/opencode2/opencode` | `~/.local/share/opencode` | read-write, the whole directory persists |
| `~/.cache/opencode2/opencode` | `~/.cache/opencode` | read-write (provider npm packages install here) |
| (none) | `~/.local/state/opencode` | not persisted (ephemeral), except the next row |
| `~/.local/state/opencode2/opencode/latest/tui` | `~/.local/state/opencode/latest/tui` | read-write (TUI plugin storage: dismissed onboarding boxes, tab layout) |
| `<repo>/.opencode` | `<repo>/.opencode` | persistent copy under the host data dir `project-dotfiles/<hash>`, so repository content cannot inject config or plugins |
| `/etc/opencode/opencode.json{,c}`, `skills`, `agents`, `commands`, `plugins` | same | read-only, when present |

The whole data directory is bound because the OpenCode 2 layout (database with
`-shm`/`-wal`, `log`, `repos`, `shell`, ...) is not documented. Credentials are
stored in the `credential` table of its database, so `opencode2 auth login`
persists across sessions without anything like `--init-auth` (OpenCode 2's
legacy `auth.json` is only an import source). State is not persisted, except
the TUI plugin storage directory (`latest/tui`), so a dismissed "Getting
started" box and the tab layout survive restarts. Locks and background-service
files stay ephemeral (avoids lock clashes on NFS homes and sharing service
files with a host `opencode2`), so the last-used model and prompt history are
not remembered between sessions.

### Config and authoring directories

A system-wide `/etc/opencode` config is mounted when present, and the user
config in `~/.config/opencode2/opencode` is layered on it, so personal tuning
still works on managed hosts. The `skills`, `agents` and `commands` read-write
authoring directories (see above) live under the host config directory and are
mounted under `~/.config/opencode`; because the host and sandbox paths differ, a
relative symlink inside them cannot resolve and is skipped with a warning
(absolute symlinks work).

### Isolation from OpenCode 1

OpenCode 2 migrates the OpenCode 1 session database one way and cannot load
OpenCode 1 plugins, so on the host it uses its own `opencode2` config, data and
cache directories, and the OpenCode 1 ones are never mounted, even when an
`opencode2` directory does not exist yet (data and cache are created on first
run).

### Database guard

The OpenCode 2 database (`opencode.db` in the data directory) is on NFS and is
always opened in WAL mode, which SQLite does not support from more than one
host. Before the sandbox starts, `bwopencode2` calls `oc2db_guard`
(`lib/opencode2-db-lock.sh`):

- it refuses to start while another host, or another OpenCode 2 build on this
  host, is using the same data directory, or after the last daily check found
  damage;
- it holds a shared lock for the life of the sandbox, so sessions on this host
  and version can run together. The lock is a file descriptor, and a lock lasts
  only while some process holds it open. With `--share-net` the final `exec`
  passes the descriptor on to `bwrap`. With a private network that `exec` goes
  into pasta, which closes every descriptor above 2 (with slirp4netns the
  descriptor can survive the `exec`, but the descriptor relay may reopen its
  number for a data file), so the launcher registers the lock with
  `net_hold_fd` and `_net_hold_start` starts a small background holder that
  keeps its own copy open until the launcher process (pasta, after the `exec`)
  has gone (see "Where the lock lives with a private network" below). The
  holder runs on the host, ignores the signals meant for the session and closes
  every other descriptor it inherited. It runs no external
  command: it waits with the shell's own `read -t` on a private FIFO and reads
  its parent pid straight from `/proc`, so it depends on neither `PATH` (which
  the sandbox may be able to write to), nor `LD_PRELOAD`, nor a fork that can
  fail while the sandbox uses up the process limit, nor a log tool working. (If
  the FIFO cannot be made it waits with `/usr/bin/sleep`.) The helpers started
  before it, the network log's reader or supervisor and the slirp4netns helper,
  close their copies of the lock first, so the holder keeps it alone. It holds
  the lock next to OpenCode, not inside it. If someone kills the holder the lock
  is released while OpenCode runs, and the holder watches the launcher, not the
  sandbox: if the launcher is killed first, the lock goes within about a
  second, while `bwrap --die-with-parent` ends the sandbox only as its own
  parent chain unwinds. Passing the lock down the descriptor relay instead, so
  that `bwrap` and OpenCode hold it themselves, is the stronger design and is
  not done yet. To see the holder during a session, run `fuser` on the lock
  files in `~/.local/share/opencode2/opencode-db-guard/locks/`. The descriptor is
  numbered 200 or higher on purpose: the launcher hands the sandbox its files and
  data on descriptors 10 and up, and the relay opens those over whatever is
  there. With the lock on bash's own choice (10 or 11) it was closed, and so
  released, whenever the launcher passed two or more data descriptors, as
  `bwopenchamber` does (found in review of NSLS2/n2snscripts#43);
- it starts a daily background backup (`opencode2-db backup --if-due`) and keeps
  the newest 3 compressed copies.

`OPENCODE2_DB_GUARD=off bwopencode2 ...` skips the checks once; `--exec`,
`--dry-run`, `--help` and `--version` never run them. The lock, backup and flag
files are in `~/.local/share/opencode2/opencode-db-guard`, which is not mounted
in the sandbox. The rules, the recovery steps (`opencode2-db restore` and
`rebuild`) and the limits are in [opencode2-db.md](opencode2-db.md).

#### Where the lock lives with a private network

The text above describes `--share-net`, where the launcher `exec`s into `bwrap`
and the descriptor goes with it. With a private network the launcher `exec`s into
pasta instead, and pasta closes every descriptor above 2 that it inherits (see
"File descriptor relay"), so neither pasta, `bwrap` nor OpenCode holds the lock.

It used to be held only by accident. Checked on a real launch (`fuser` on the
lock file while a `bwopencode2` session ran on pasta): the only holders were the
network log's helper processes, a forked copy of the launcher shell and its
`bwrap_netlog.py condense` child, which received the descriptor because they were
started before the `exec`. With no log tool (neither `systemd-cat` nor `logger`),
or with the helper stopped, nothing held the lock, and a second host or OpenCode
build could have passed the guard while the session ran.

That is fixed for both launchers: `bwopencode2` and `bwopenchamber` register the
guard's descriptor with `net_hold_fd` (the holder and `bwopencode2`'s
registration are in NSLS2/n2snscripts#37, `bwopenchamber`'s is in #43), and
`_net_hold_start` starts a background holder before the `exec` that keeps the
lock until the launcher process has gone, whether or not anything is logged. See
"Database guard" above for what the holder does, and for its limits: it holds the
lock next to OpenCode, not inside it. During a session, `fuser` on the lock file
should list the holder.

### What is kept out of the sandbox

- **`service.json`**: OpenCode 2 keeps background-service settings (including
  values set with `service set env KEY VALUE`, and the port) in
  `~/.config/opencode2/opencode/service.json` (other release channels may use
  `service-<hash>.json`). Files matching `service*.json` are not mounted; the
  rest of the config directory is.
- **`OPENCODE_*` environment variables**: only this allowlist is passed
  through; every other `OPENCODE_*` variable is dropped:
  `OPENCODE_DISABLE_FILEWATCHER`, `OPENCODE_FILEWATCHER_DISABLE`,
  `OPENCODE_DISABLE_CLAUDE_CODE`, `OPENCODE_DISABLE_CLAUDE_CODE_SKILLS`,
  `OPENCODE_DISABLE_FFF`, `OPENCODE_DISABLE_PROJECT_CONFIG`,
  `OPENCODE_LOG_LEVEL`, `OPENCODE_PRINT_LOGS`. The vendor-traffic switches are
  forced instead ([Vendor traffic](#vendor-traffic)). The
  variables that matter most are the server passwords (`OPENCODE_PASSWORD`,
  `OPENCODE_SERVER_PASSWORD`): an agent holding one, with a route to an
  unsandboxed server on port 49374, could run tools outside the sandbox. The
  private network namespace normally gives no such route, and `--host-port`
  refuses 49374. Others dropped include `OPENCODE_SSH_ASKPASS_*`,
  `OPENCODE_EDITOR_SSE_PORT`, `OPENCODE_PTY_HANDOFF`, `OPENCODE_DB`,
  `OPENCODE_TEST_HOME`, `OPENCODE_CONFIG*`, `OPENCODE_MODELS_PATH`/`_URL`, and
  `OPENCODE_API_KEY`. With `--dry-run`, the names (never the values) of the
  dropped host variables are printed to stderr.

### `--standalone` is enforced

By default OpenCode 2 connects to a shared background service (fixed port
49374) that survives the CLI and runs tools **outside** any sandbox. A CLI
started normally would hand tool execution to that unsandboxed server. The
sandbox's private network namespace already keeps the host's loopback, and so
the service, out of reach; as a second line of defence `bwopencode2`:

- adds `--standalone` (a private in-process server inside the sandbox) when
  `opencode2` is started with no subcommand or a directory argument, or with
  `run`, `mini`, `models`, or `stats`;
- refuses (exit status 1) `--server`, `--standalone=...`, `--no-standalone`,
  and the `service`, `serve`, `api`, `pair`, and `reload` subcommands (to run
  a server, use [`--serve`](#--serve-the-web-ui-from-a-browser), which runs it
  inside the sandbox);
- passes the other subcommands (`auth`, `debug`, `mcp`, `plugin`, `session`,
  `upgrade`, `uninstall`, `acp`) through unchanged, since they do not accept
  `--standalone`.

The argument scan takes the first non-option argument as the subcommand; only
`--session`/`-s`, `--prompt`, `--log-level`, and `--completions` are known to
take a value, and nothing after `--` is inspected. `--exec` bypasses the scan
by design: it runs an arbitrary command, whose arguments are not `opencode2`'s,
so `bwopencode2 --exec 'opencode2 --server ...'` is not stopped (the host
server password is no longer in the sandbox environment, see above). The config directory is
read-only, so commands that write global config (for example `plugin add`)
fail; edit config on the host.

### `--serve`: the web UI from a browser

`bwopencode2 --serve` is the one supported way to run `serve`. It runs
`opencode2 serve` **inside** the sandbox, so tools stay sandboxed (the refusal
above is about servers that run outside it), and the OpenCode web UI is then
reachable from a browser.

```text
bwopencode2 --serve [--serve-port N]
bwopencode2 --serve-open [--serve-port N]
bwopencode2 --serve-ssh-config
```

Two ways to reach it, both signed in with a one-time link and no password to
type:

- **From your own machine, over ssh** (the usual case). When the server is up
  the launcher prints one block with the `ssh -L` command (and the `ssh
  <host>-oc` alias), the sign-in link for `http://127.0.0.1:PORT`, and the same
  link as a `google-chrome --app=...` command, which opens the UI as an app
  window without tabs or an address bar. A link works once and expires after 5
  minutes, and setting up a tunnel can take longer than that, so **press Enter
  in the server's terminal for a new link** (the block is printed again).
- **On the same host** (a desktop or remote desktop session), start with
  `--serve-open` instead of `--serve`: the same server, and the browser opens
  by itself, already signed in.
  See [`--serve-open`](#--serve-open-a-browser-on-the-same-host).

- **One server per invocation.** Each `--serve` is its own sandbox with its own
  server; stop it with Ctrl-C in its terminal.
- **Published like `--publish`.** The server's port is added to
  [`--publish`](#opening-ports), so it is reachable on
  the host only at your first publish address `127.H1.H2.1:PORT` (the
  launcher prints it), **always**: the session's publish address is fixed to
  `.1` and never moves to another index, so the `--serve-ssh-config` alias
  always reaches it. If one of the session's ports is taken there (another
  of your `--publish` ports), the launch stops and says so instead.
  `--publish-addr` is refused with `--serve`. Inside the private network
  namespace the server listens on `0.0.0.0`, because forwarded connections
  arrive at the namespace's interface; nothing else reaches it. With
  `--share-net` the server listens on `127.H1.H2.1` itself. Reach it from
  another machine through an ssh tunnel. Works with both network backends.
- **Free port from a fixed range**, `24700-24709` by default (ten sessions at
  once). The range sits below the kernel's ephemeral range (32768-60999 on
  Linux), so no outgoing connection takes a server port, and clear of 49374
  (the shared OpenCode service). `BWOPENCODE2_SERVE_PORTS=LO-HI` changes it
  (at most 100 ports, 1024-65535, never including 49374; a warning is printed
  if it overlaps the ephemeral range). `--serve-port N` asks for one port in
  the range and fails if it is taken, so a saved tunnel always matches.
- **The ssh tunnel.** At start the launcher prints
  `ssh -L P:127.H1.H2.1:P <host>` with the host from `hostname -f`; then open
  `http://127.0.0.1:P/` on the machine with the browser. For all ports at
  once, `bwopencode2 --serve-ssh-config` (run on the host, as the user who runs
  the sessions: the address depends on the uid) prints a block for
  `~/.ssh/config` on the machine with the browser (alias `<host>-oc`, one
  `LocalForward` per port of the range to `127.H1.H2.1`,
  `ExitOnForwardFailure no` so a busy local port does not stop the others).
  The port is chosen free on `127.H1.H2.1`, and not claimed there by another
  of your sandboxes. Keep the same port number
  at both ends: the browser cookie is named by it (see below). Add `User` and
  `ProxyJump` to the alias as needed. Each user has their own address, so
  sessions of different users on one host no longer compete for
  `127.0.0.1:24700-24709`.
- **Signing in.** The web UI opens on a "Connect to a server" page that asks
  for a pairing link and offers **Use password**. Do not run `opencode pair`
  (the wrapper refuses it, and outside the sandbox it points at the shared
  service). Instead the sandbox runs a small wrapper, not `opencode2 serve`
  directly: it starts the server, waits until it answers, asks it for a
  one-time pairing code and prints one block: the `ssh -L` command and the
  alias, the link through the tunnel
  (`http://127.0.0.1:<port>/auth/connect/<code>`), the same as a
  `google-chrome --app=...` command, the link for this host
  (`http://127.H1.H2.1:<port>/...`) and the password. Open a link to be signed
  in, with the 30-day cookie, without typing the password. A link works once
  and expires after 5 minutes. **Enter** in the terminal asks the server for a
  new code and prints the block again; it is only read when the wrapper has a
  terminal, and at end of input the wrapper stops reading and keeps waiting
  for the server. If the server gives no link, the block shows the plain page
  and the password and you click **Use password**. The password reaches `curl`
  on its standard input (`-K -`), never on a command line, because a process in
  the sandbox is visible to `ps` on the host (a backslash or double quote in a
  fixed password is escaped for curl's config file). The wrapper stays in the
  foreground and stops the server on Ctrl-C or when the sandbox ends.
- **Password.** The server needs one (Basic auth, user `opencode`). The launcher uses a **random password for each
  session** and prints it with the sign-in block. To use a fixed one, export
  `BWOPENCODE2_SERVE_PASSWORD` (at least 12 characters, no control characters
  such as a newline or a tab, for example from `load-env`); the launcher prints nothing about it. Either way it reaches the
  server only as `OPENCODE_PASSWORD` in the sandbox environment (the host's
  own `OPENCODE_PASSWORD` is still dropped) and is never written to a file.
  Trade-off: a sandboxed agent can read its own environment, so it can read its
  password. With a random password that only reaches its own session. With a
  fixed one it reaches every session that shares it, and any sandboxed agent on
  the host could drive them all. Prefer the random default.
- **Port claims.** A file `~/.local/state/bwopencode2/serve/<port>.session` (host
  side, not mounted in the sandbox; the port, launcher pid and its process
  start time, host, directory and start date, no secret) stops two launchers
  picking the same port; the port must also be free on the address checked
  (`127.H1.H2.1`, or `--publish-addr`), and the address is claimed as for any
  `--publish`. Launches that start at the same moment are serialised with an
  `flock` on `~/.local/state/bwopencode2/serve/claims.lock`, held while stale
  claims are removed and a port is chosen and released before the sandbox starts
  (without `flock` a warning says two simultaneous launches may pick the same
  port).
  A claim
  whose process is gone is stale and is removed on the next `--serve`. The
  launcher ends in `exec`, so it cannot retry or clean up afterwards; the
  remaining race is another program taking the port in the moment before the
  server binds it, and then the server fails to start with an error: run it
  again.
- **Limits.** `--serve` and `--serve-open` take no opencode2 arguments and cannot be combined with
  `--exec`; `serve`, `--server`, `pair` and the other refused arguments stay
  refused. `--dry-run` shows the command (password redacted) and claims
  nothing, and opens no browser.
- **Cookie.** The server names its login cookie `opencode_session_<port>` from
  the port in the address the browser used (checked with 2.2.6 using curl), so
  sessions on different ports do not log each other out. The cookie holds an
  expiry (30 days) and a hash made with the server password: with a fixed
  password a cookie is accepted by any session that shares it, with a random
  one it stops working when the session ends.

#### `--serve-open`: a browser on the same host

For a session on a workstation or a remote desktop, where the browser runs on
the host that runs the server:

```text
bwopencode2 --serve-open [--serve-port N]
```

- **Its own option, not an add-on.** `--serve-open` is `--serve` plus the
  browser, so it needs no `--serve` next to it (`--serve --serve-open` means
  the same). `--serve` alone never opens anything.
- **Only when asked.** Without `--serve-open` nothing is ever opened, also
  with a display available (an `ssh -X` session has one, and Chrome should not
  start over X forwarding by surprise).
- **Started on the host, outside the sandbox.** The sandbox cannot start a
  browser and does not try. Before the launcher replaces itself with the
  sandbox it starts a small helper in the background (the launcher's pid does
  not change at `exec`, so the helper can tell when the launcher has gone). The
  helper waits up to about a minute for the server to answer on
  `127.H1.H2.1:<port>`, asks it for **a one-time pairing code of its own**
  and starts the browser detached (`setsid`, output discarded), so ending the
  server does not close the window. The password reaches `curl` on its standard
  input. It opens nothing when the launcher has exited. Because it runs on the
  host while the sandbox runs, it looks its own tools up (`curl`, `sleep`,
  `setsid`, `grep`, `basename`) in `/usr/bin:/bin` only, not in the `PATH` it
  inherited: that can include a directory the sandbox can write to (an activated
  project environment, for one), and a tool replaced there would run outside the
  sandbox. The browser is the program chosen before the sandbox started, by its
  full path (see "Which browser"), and the helper's tools and the browser run
  with a minimal environment, `PATH` included (see "A minimal environment"): a
  browser start-up script that needs other directories on `PATH` has to add them
  itself.
- **What the terminal shows.** Nothing of the ssh block: `--serve-open` is for
  the host you are on. The launcher prints one line before the sandbox starts,
  then either

  ```text
  bwopencode2: OpenCode web UI on 127.52.255.1:24700, opened in google-chrome.
  ```

  or, if no browser opened, a link to open by hand and the password:

  ```text
  bwopencode2: could not open a browser (no web browser found: ...).
    Open this on this machine:  http://127.52.255.1:24700/auth/connect/<code>
    (works once, expires in 5 minutes; press Enter for a new link)
    If the link fails, click "Use password": <password>
  ```

  The helper decides after starting the browser: one that exits with an error
  within 8 seconds (a browser that cannot start)
  counts as not opened, and one still running, or that exited 0 (Chrome handing
  the link to a window that is already open), counts as opened. A browser that
  fails later is not noticed. The fallback link is a **new** code, because a
  failed attempt may already have used the first. The same fallback is printed
  by the helper when the server never answered, and by the sandbox's wrapper
  when no browser could be chosen (no desktop session, none installed; the line
  says why). Enter prints a new link in the same short form. The password is printed only in the
  fallback (random password; with `BWOPENCODE2_SERVE_PASSWORD` the line names the
  variable), never when the browser opened. `--serve` prints the full block
  described above, unchanged.
- **Which browser.** The first of `google-chrome`, `google-chrome-stable`,
  `chromium`, `chromium-browser` found, started as `BROWSER
  --app=LINK` (an app window); else `firefox LINK`. No other browser is ever
  started, and neither is the desktop's default browser: `xdg-open` runs
  whatever `~/.config/mimeapps.list` and a `.desktop` file name, which the
  launcher cannot check (a handler you registered could point into a directory
  the sandbox can write to). You cannot name another browser either: a path
  given by the caller would have to be checked up to the root of the file
  system. Without one of the five, the link is printed to open by hand.
- **Where the browser may come from.** The browser starts on the host, outside
  the sandbox, so it is **never looked up on `PATH`**: that can include a
  directory the sandbox can write to (an activated project environment,
  `~/.pixi`), and a `chromium` planted there would run outside the sandbox.
  The names above are looked up in `/usr/bin`,
  `/usr/local/bin` and `/snap/bin`, in that order. A program is used only if
  it is owned by root and not writable by group or others, and so are the file
  it resolves to through symlinks (`/usr/bin/google-chrome` goes through
  `/etc/alternatives` to `/opt/google/chrome/google-chrome`) and the directories
  that hold the symlink and its target. One that fails is skipped, as if it were
  not installed. There is no option to switch the check off: a browser that
  cannot pass it (one in your home directory, or installed by a tool as your
  user) is not used, and the link is printed to open by hand.
- **A minimal environment.** The helper's tools and the browser run with
  `PATH=/usr/bin:/bin` and only `HOME`, `USER`, `LOGNAME`, `LANG`, `LANGUAGE`,
  `LC_*`, `DISPLAY`, `WAYLAND_DISPLAY`, `XAUTHORITY`, `XDG_RUNTIME_DIR`,
  `XDG_SESSION_TYPE`, `XDG_CURRENT_DESKTOP`, `DESKTOP_SESSION` and
  `DBUS_SESSION_BUS_ADDRESS`, whatever the launcher's environment holds. Your
  shell can point `LD_PRELOAD`, `LD_LIBRARY_PATH` (an activated project
  environment sets it), `BASH_ENV`, `ENV` (read by a shell script such as
  Chrome's start-up script), `BROWSER` or `XDG_DATA_DIRS`
  into a directory the sandbox can write to, and a file there would run outside
  the sandbox. A browser that needs another variable does not get it: the
  window may open without your theme or proxy settings.
- **Holds none of the launcher's descriptors.** The launcher has the database
  session lock (see Database guard) and the sandbox's own descriptors open when
  the helper starts. A browser that inherited them would keep the lock for as
  long as its window stays open, and the next `bwopencode2` on the same data
  directory would be refused. The helper closes every descriptor above 2 before
  it starts the browser (found in Copilot's review of PR #43, reproduced: the
  browser held descriptor 200, the lock, until its window closed; the test
  fails without the fix). Bash keeps descriptor 255, its handle on the script
  file, to itself; it holds no lock.
- **No desktop session.** If neither `DISPLAY` nor `WAYLAND_DISPLAY` is set, or
  no browser is found, the launch continues and the launcher says that nothing
  will be opened and why; the ssh instructions then apply.
- **The link is on the browser's command line.** Another user of the host can
  read it with `ps` for the moment the browser starts. It works once and
  expires after 5 minutes, but a local user who gets there first would hold a
  signed-in session for 30 days (the published address already accepts
  connections from every local user, and the password is the only thing that
  stops them). Do not use `--serve-open` on a host where other people log in.
- **Only a browser signs in.** The server answers `GET /auth/connect/<code>`
  with `302` to `/` and the login cookie only when the request asks for HTML
  (`Accept: text/html`, which every browser sends). Any other client (`curl`,
  the GNOME text editor through gvfs) gets `200` with a JSON token, no cookie,
  and the code is used up. Checked with OpenCode 2.2.7: `Accept: text/html`
  alone gives `302` and the cookie (`Sec-Fetch-*` headers alone do not), and
  a second use of the same code gives `401`.
- **Cookie.** The cookie goes into the browser's normal profile, named by the
  port as above. Opening `http://127.H1.H2.1:<port>/` again later stays signed
  in for as long as the session lives.

Checked against OpenCode 2.2.6 with curl and an isolated data directory: the
server answers 401 without the password and 200 with it, serves the web UI page
without a password, and `POST /api/pair` with the password gives a one-time link
that sets the cookie. The pairing wrapper was run in a sandbox against a
throwaway server (isolated data directories): it printed a link that signed in
with `Set-Cookie: opencode_session_<port>` and worked only once, the password
appeared in no process command line that was sampled, and TERM stopped the
server. The web UI's "Use password" page was seen in a screenshot. Not checked,
because it needs a browser or the real launcher: signing in with the link in a
browser, entering the password, a Ctrl-C from the terminal, and two sessions
open in one browser. Whether the agent can read `OPENCODE_PASSWORD` in tool
output (`printenv`) is also unchecked.

The sign-in block, Enter for a new link and `--serve-open` were tested without a
real OpenCode or browser: `tests/test_serve_signin.py` runs the wrapper against
a fake server (the right password reaches it through curl, including a quote and
a backslash; a new code on Enter through a pseudo-terminal; no spinning at end
of input; a failed pairing) and the host helper against a stub browser (the
`--app=` link, the plain link, the login page when no link came, a launcher
that has gone, a helper that survives the launcher's `exec`, nothing on
`--dry-run`); `tests/test-bwopencode2-serve.sh` makes 57 checks through
`--dry-run` (arguments, browser choice, no display). Not checked, because it
needs a real launch and a browser: that Chrome opens an app window signed in,
Enter at a terminal inside `bwrap --new-session`, and the helper's output on a
terminal. A real launch on a workstation with no browser, with a stand-in
browser script, showed the helper starting it once the server answered, with
the link of its own; that the link redirects to `/` with the cookie was
checked with `curl` against a throwaway server (see "Only a browser signs in").

## `bwopenchamber`

Launches [OpenChamber](https://openchamber.dev) (npm `@openchamber/web`), a web
UI for OpenCode, inside a bubblewrap sandbox. OpenChamber is a Node.js server
that starts its own `opencode serve` and adds a browser terminal, git and
worktree handling, scheduled tasks and session goals on top of it.

```text
bwopenchamber [bwopenchamber-options]
bwopenchamber --ssh-config
```

**Everything runs in the one sandbox.** The OpenChamber server, its OpenCode,
the browser terminal's shells, git, worktree commands, project start commands,
scheduled tasks and every tool call the agent makes are processes of this
sandbox. Only the browser is outside, on another machine, reached through an
ssh tunnel. This is deliberate: OpenChamber is not only a screen. An
OpenChamber that runs outside a sandbox in front of a sandboxed OpenCode
(`OPENCODE_HOST`, or a Windows or desktop install) would run the terminal, git
and worktree commands unsandboxed, and gives the agent tools that call back into
it. Do not connect one to `bwopencode2 --serve`.

It is a launcher of its own, not a mode of `bwopencode2`: it sources
`bin/bwopencode2` for the OpenCode 2 mounts, environment, [database
guard](#database-guard) and the [`--serve`](#--serve-the-web-ui-from-a-browser)
port pool, so a fix made there applies here. Moving that shared code into the
library is a follow-up.

### What it needs

- **Node.js 24.14 or newer** (OpenChamber's own requirement). The launcher looks
  for one in this order: `BWOPENCHAMBER_NODE`, if set (only that one, and an error
  if it is too old); the `node` on `PATH`, if it is new enough; the newest
  versioned binary (`node-24`, `nodejs24`) in `/usr/bin` and `/usr/local/bin` that
  is new enough. That finds the RHEL 10 `nodejs24` package, which installs
  `node-24` next to the default `node` (22). On RHEL 8 and 9 the base role enables
  the `nodejs:24` module, which puts a new enough `node` on `PATH`. When none
  qualifies, the error lists what it found with versions and says what to do. To
  use a Node from elsewhere, for example pixi, set `BWOPENCHAMBER_NODE` to its
  path: `BWOPENCHAMBER_NODE=$(pixi exec -s nodejs=24 -- sh -c 'command -v node')`.
  To read a candidate's version the launcher runs `node --version`, but never on
  the host: the `node` on `PATH` can be in a directory the sandbox can write to
  (`~/.pixi/bin`), so the probe runs in a sandbox of its own with no network, an
  empty environment and, read-only, only the system directories (`/usr`, `/bin`,
  `/sbin`, `/lib`, `/lib64`, `/etc`), the candidate's own directory (and that of
  the file it resolves to) and its environment's `lib` directory. It cannot see
  the home directory, `/run` or `/tmp`, so none of your credentials, tokens or
  Unix sockets (the D-Bus session bus, an ssh or gpg agent). A replaced `node`
  can only print a version there; the one chosen then runs in the real sandbox.
  A `node` directly in your home directory is not probed, and neither does a
  `pixi global` trampoline in `~/.pixi/bin` work (it starts a `node` the probe
  cannot see): name the real one with `BWOPENCHAMBER_NODE`, for example
  `~/.pixi/envs/nodejs/bin/node`.
- **OpenChamber** in `/opt/nsls2/openchamber` (`node_modules/@openchamber/web`),
  mounted read-only. `BWOPENCHAMBER_DIR` names another install. The ansible base
  role does not install it yet.
- **OpenCode 2** in `/opt/nsls2/opencode2` and an OpenCode config, as for
  `bwopencode2`.
- A private network backend (`pasta` or `slirp4netns`), or `--share-net`: see
  [Network](#network).

### Reaching it

- **Port and address.** The port comes from the same pool as `bwopencode2
  --serve` (24700-24709, `BWOPENCODE2_SERVE_PORTS=LO-HI`), claimed in the same
  state directory, so a port is never given to both and **one ssh_config block
  covers both**: `bwopenchamber --ssh-config` prints the same block as
  `bwopencode2 --serve-ssh-config`. `--port N` asks for one port. It is published
  like `--publish`, always on your first publish address `127.H1.H2.1`, and the
  launcher prints the `ssh -L` command and the URL.
- **Private network.** The server listens on `0.0.0.0` inside the sandbox's
  private network, where only the published port reaches it. **The published
  address is not access control**: any local user can connect to any `127/8`
  address (see [Opening ports](#opening-ports)), so another user of the host can
  reach this port, and the UI password is what keeps them out. OpenCode's own
  port (a random one on `127.0.0.1` inside the sandbox) is not published and the
  host cannot connect to it (checked). With `--share-net` the server binds your
  publish address on the host network instead, and OpenCode's port is then on the
  host's loopback too, behind its own random password; use it only where neither
  backend works.
- **Password.** Random for each session, printed once; `BWOPENCODE2_SERVE_PASSWORD`
  (12 characters or more, no control characters) sets a fixed one for every
  session that uses it. It
  reaches the server as `OPENCHAMBER_UI_PASSWORD` in the sandbox environment,
  never on a command line.
- **Sign-in key.** The browser sign-in cookies are signed with a key that is
  random for each session (`OPENCODE_JWT_SECRET`), so a sign-in ends with the
  session that issued it. Without it OpenChamber 2.7.0 writes a key to
  `jwt-secret` in its data directory and reuses it: a browser that signed in once
  stayed signed in across restarts and after the password changed (12 hours, or 7
  days on a trusted device), and the agent could read the file. Checked: with a
  new key a cookie is refused after a restart (401), signing in again works, and
  no `jwt-secret` file is written. Reload the page after a restart and it asks
  for the password. The key is still in the environment of the agent's shell
  (checked: `printenv | grep -c OPENCODE_JWT_SECRET` prints 1), so an agent can
  still sign a cookie for the current session; the change limits that to the
  session instead of leaving a reusable key on disk (see the known limit below).
- **Preview.** A dev server started by the agent is not reachable from your
  browser by itself. Publish its port with `--publish PORT` (also on your
  `127.H1.H2.1`) and add a forward for it.
- **No arguments.** The server is always `serve --foreground`, on the published
  address. `--host`, `--lan`, `tunnel`, `startup`, `connect-url` and every other
  OpenChamber argument are refused. `--exec CMD` runs `CMD` in the same sandbox
  (a shell for diagnostics) without a server, password or port.

### Policy: what is turned off

- **The policy is a read-only file the launcher generates**, mounted from a
  descriptor at `/etc/openchamber/policy.json` inside the sandbox (the host's
  file is not visible there and plays no part). It sets enterprise mode (no
  tunnels (Cloudflare, ngrok, Tailscale), no public relay, no classification
  service (Jev), no adding model providers in the app, no outside integrations
  catalogue, no extensions that send data off the machine, generic
  push-notification titles), `allowNetworkAccess: true` (the server listens on the
  private network's interface; enterprise mode refuses that by default), the
  installed OpenCode 2 as `opencodeBinary`, and hides the four built-in
  third-party skills catalogues. It holds no secret. `OPENCHAMBER_ENTERPRISE_MODE=1`
  and `OPENCHAMBER_PUSH_RELAY_DISABLED=true` are also set, so that if the file were
  missing the server would fail closed (enterprise mode refuses a network address
  without `allowNetworkAccess`) and not run unpinned.
- **Vendor traffic.** The update check is pointed at an address that does not
  answer (`OPENCHAMBER_UPDATE_API_URL`), and the OpenCode switches of
  `bwopencode2` apply to OpenChamber's `opencode serve`. See
  [Vendor traffic](#vendor-traffic) for what OpenChamber still fetches.
- **Why a file and not environment variables.** Without a policy file, a saved
  `opencodeBinary` in OpenChamber's `settings.json` overrides `OPENCODE_BINARY`.
  That file is in the persistent data directory, which the agent can write, so the
  agent could name another executable and OpenChamber would start it as
  "OpenCode" with OpenChamber's environment, bypassing the pin and the database
  guard's identity check. Only a policy file outranks the saved setting. Copilot
  review found this; checked with 2.7.0: with the environment alone a fake
  OpenCode named in `settings.json` ran, and with the read-only policy file
  OpenChamber started the installed OpenCode and the fake never ran. The first
  version of this launcher passed the pin as `OPENCODE_BINARY` only and said it was
  pinned; that was wrong.
- **The host's own policy** (`/etc/openchamber/policy.json` deployed by ansible)
  governs an OpenChamber run outside `bwopenchamber`; the launcher's file takes its
  place inside the sandbox.
- **Host variables.** The launcher never passes `OPENCODE_HOST`, `OPENCODE_PORT`,
  `OPENCODE_SKIP_START`, a server password or any other host `OPENCODE_*` or
  `OPENCHAMBER_*` variable: the sandbox environment starts clean, and
  `AIFAPIM_*`, the allowlisted `OPENCODE_*` switches and, with
  `--github-tokens`, the `GH_TOKEN_*` variables are added as for `bwopencode2`.
- **Which model providers may be used** is decided by OpenCode, not
  OpenChamber (the managed `/etc/opencode` config is mounted as for
  `bwopencode2`).

### Telemetry

OpenChamber (2.8.0 source) has no OpenTelemetry and no analytics of its own;
its "telemetry" panel only shows token counts and speed in the UI. What exports
is the OpenCode 2 server it starts: `bwopenchamber` treats
`OTEL_EXPORTER_OTLP_ENDPOINT` exactly as `bwopencode2` does (see
[OpenCode telemetry](#opencode-telemetry): logs and traces over OTLP/HTTP, no
metrics, a warning and no telemetry for settings OpenCode cannot follow, the
session tags, `--host-port` for a collector on the host's loopback). OpenChamber
starts that server with its own environment, so the endpoint reaches it, and
sets `OPENCODE_CLIENT=openchamber`, so the records carry
`opencode.client=openchamber`. This was read in the source, not yet seen on a
live session. The Node server itself sends nothing, and the policy above does not
change.

### Data and mounts

- Everything `bwopencode2` mounts (config read-only, OpenCode data and cache,
  authoring directories, git, pixi, npm, N2C tokens with `--n2c-token`), plus the
  OpenChamber install read-only and OpenChamber's own data directory.
- **OpenChamber's data** (settings, projects, chats, worktrees, logs) is
  `~/.local/share/bwopenchamber` on the host, mounted at
  `~/.local/share/openchamber` in the sandbox: apart from any OpenChamber run
  outside a sandbox, which is never mounted. It is bound whole and read-write,
  so if it is a symlink the launcher resolves it and refuses a target that
  contains a blocked path (for example a directory holding `~/.config/gh`), and
  mounts the resolved path (found in Copilot's review of PR #43; the same check
  as for the install directory).
- **`run/` is an empty tmpfs.** OpenChamber writes its pid file and an instance
  file there, and the instance file contains the UI password in plain text (checked
  with 2.7.0), so it must not reach the persistent directory.
- **No sign-in key is kept.** `jwt-secret` is not written (see Sign-in key). A
  file left by an earlier run stays in the data directory but is not used.
- **Projects.** Only the directory you start in (its git root) is mounted
  read-write, so a project that OpenChamber opens elsewhere needs `--rw-path`.
  Starting in a parent directory that is not itself a git repository, such as
  `~/Projects`, gives it all the repositories below.
- **Do not sign in to GitHub or add SSH keys in OpenChamber.** Whatever it
  stores is readable by the agent, and it can merge pull requests and push.
  Use `--github-tokens` for read-only access. The agent is told this in the
  sandbox context.

### Connecting from another machine

Forward the port (`ssh -L`, or the alias from `--ssh-config`) and open
`http://127.0.0.1:PORT/` in a browser or the installed PWA; sign in with the
password. Keep the same port number at both ends, since the login cookie is
named by it.

### Known limit: the agent can read its own controls

OpenChamber puts its credentials into the environment of the OpenCode it starts,
and so of the agent's shell and the browser terminal (its own code records them
in `OPENCHAMBER_INJECTED_ENV`). Checked with 2.7.0: an agent session's shell has
`OPENCHAMBER_UI_PASSWORD`, `OPENCODE_SERVER_PASSWORD`, `OPENCODE_PASSWORD` and
`OPENCODE_JWT_SECRET` set. With them the agent can sign in to OpenChamber (or
sign a cookie itself), or call its own OpenCode server's API, and so change
settings, start sessions or scheduled tasks and answer its own permission
prompts. Nothing leaves the sandbox: everything it could drive runs
inside it, and the sandbox boundary is what was checked below.

- **The launcher cannot remove them.** OpenChamber writes them into its own
  environment. Hiding them from the agent's shell only would not help either: a
  process of the same user in the sandbox can read the server's environment from
  `/proc/<pid>/environ` (checked in a `bwopencode2` sandbox).
- **The agent is told in the sandbox context** not to read, print or use them.
  That is an instruction, not a control.
- **`bwopencode2 --serve` has the same property** with `OPENCODE_PASSWORD`, which
  its section lists as unchecked.
- Where the agent's permission rules ask before risky actions, the agent holding
  these credentials can answer its own prompts through the API, so those prompts
  are not a barrier against a misbehaving agent here.

### What was checked

**A real launch on a workstation** (`bwopenchamber --port 24700`, pasta, OpenCode
2.2.7, OpenChamber 2.7.0):

- The host has one new listener, `127.52.255.1:24700`, and nothing on 3000 or on
  OpenCode's port. Without a password the API gives 401, the same port on
  `127.0.0.1` is refused, and OpenCode's own port is refused from the host.
- A browser signed in through an `ssh -L` tunnel, and an agent session worked
  through the model gateway.
- OpenChamber's browser terminal runs inside the sandbox: `BWRAP_SANDBOX` is
  `bwopenchamber`, `~/.ssh` does not exist, `ssh` is masked and
  `BWRAP_NET_BACKEND` is `pasta`.
- After Ctrl-C the OpenCode that OpenChamber started is gone.
- The database guard refused to start next to an older OpenCode build, as
  designed.

**In a private network namespace without the launcher**, OpenChamber 2.7.0 with
the launcher's environment: the server answers on `0.0.0.0`, 401 and 200 as
above, the managed OpenCode receives `OPENCODE_CONFIG_CONTENT` (the sandbox
context), `run/` holds the UI password in plain text, and the sign-in key behaves
as described under Reaching it. With a `settings.json` naming a fake OpenCode,
the environment alone let the fake run; with a read-only policy file at
`/etc/openchamber/policy.json` pinning the installed OpenCode the fake never ran,
and the server still listened on `0.0.0.0` using `allowNetworkAccess` from the
file.

**Tests:** `tests/test-bwopenchamber.sh` (104 checks through `--dry-run`: argument
refusals, the environment and mounts built, the generated policy file, hostile
host variables dropped, password and sign-in key handling, Node and install
checks, and that a port held by another session does not change the result: the
harness stubs the port probe, which Copilot found made the tests depend on running
sessions).

**Not checked:** git and worktrees from OpenChamber, whether the host listener
belongs to pasta or to the network log's Python helper (`ss` names
`platform-python`), and the shared-library move that is left for after #37.

To repeat the host checks (do not capture the banner, it prints the password):

```text
bwopenchamber --port 24700          # in a project directory
ss -ltnp                            # on the host: only 127.H1.H2.1:24700
curl -s -o /dev/null -w '%{http_code}\n' http://127.H1.H2.1:24700/auth/session   # 401
# in the browser through the tunnel: sign in, open the terminal and run
#   echo $BWRAP_SANDBOX; ls ~/.ssh; ssh -V     # bwopenchamber; fails; fails
# Ctrl-C, then: pgrep -af 'opencode.exe serve'  # none of this session's
```

## `bwclaude`

Launches the [Claude CLI](https://docs.claude.com/en/docs/claude-code/overview) inside a bubblewrap sandbox.

```text
bwclaude [bwclaude-options] [claude arguments...]
```

Routes through the NSLS-II Hermes (AIFAPIM) gateway in Azure AI Foundry
mode. The wrapper forces `CLAUDE_CODE_USE_FOUNDRY=1` and plumbs:

- **`ANTHROPIC_FOUNDRY_BASE_URL`** — if not set, constructed as
  `https://${AIFAPIM_HOST}/anthropic`; override by exporting
  `ANTHROPIC_FOUNDRY_BASE_URL` on the host. If neither
  `ANTHROPIC_FOUNDRY_BASE_URL` nor `AIFAPIM_HOST` is set, the wrapper
  refuses to start with a clear error message.
- **`ANTHROPIC_FOUNDRY_API_KEY`** — taken from the host's
  `ANTHROPIC_FOUNDRY_API_KEY` if set, otherwise from `AIFAPIM_API_KEY`
  (the existing NSLS-II convention). If neither is set, the wrapper
  refuses to start with a clear error message rather than letting Claude
  Code fall back to the Azure SDK credential chain.

The legacy `ANTHROPIC_API_KEY` / `ANTHROPIC_BASE_URL` env vars are *not*
honored in foundry mode and the wrapper no longer sets them.

Claude Code's own calls to Anthropic are turned off with a generated managed
settings file; `/login` is disabled with them. See [Vendor traffic](#vendor-traffic).

Additional options:

| Option | Effect |
| --- | --- |
| `--debug` | Enable verbose debug logging: sets `ANTHROPIC_LOG=debug`, `NODE_DEBUG=http,https,tls`, and passes `--debug --verbose` to `claude` |

The Claude home is `~/.claude`, or `$CLAUDE_CONFIG_DIR` when that is set on the
host (it is then also set inside the sandbox, pointing at the same directory).
`bwclaude` persists `logs`, `projects`, `todos`, `statsig`, `file-history`,
`plans` (plan-mode plan files) and `sessions` there, plus `history.jsonl` and
the state file (`~/.claude.json`, or `$CLAUDE_CONFIG_DIR/.claude.json`), which
is shared with unsandboxed `claude`. Other new files under the Claude home are
discarded on exit. The state file is not only UI state: it also holds the OAuth
session (if any), per-project trust decisions and personal MCP server
definitions, so a sandboxed session can change what unsandboxed `claude` trusts
or starts. This is a known gap.

`settings.json` can define hooks, `apiKeyHelper` and `env` that run outside
the sandbox the next time `claude` is used on the host, so by default the
sandbox only gets a throwaway copy of it. `--init-auth` bind-mounts it
read-write (creating it if needed) along with the credentials.

On shared accounts, auth is ephemeral. On a personal machine, run
`bwclaude --init-auth` once to persist credentials.

### Claude Code telemetry

`bwclaude` sends Claude Code's OpenTelemetry logs (events), metrics and traces
wherever the launcher's environment says, with the same rules as
[`bwcodex`](#codex-telemetry): on when `OTEL_EXPORTER_OTLP_ENDPOINT` (or a
per-signal `OTEL_EXPORTER_OTLP_{LOGS,TRACES,METRICS}_ENDPOINT`) is set and
`OTEL_SDK_DISABLED` is not `true`, and off otherwise. A host
`CLAUDE_CODE_ENABLE_TELEMETRY=0` turns it off too.

```sh
OTEL_EXPORTER_OTLP_ENDPOINT=https://otel.example.org:4318 bwclaude
```

Claude Code reads the standard variables itself, so the launcher passes them
in rather than translating them:

| Host variable | What the launcher does |
| --- | --- |
| `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_<SIGNAL>_ENDPOINT` | Passed in as they are (Claude Code appends `/v1/<signal>` to the general one). A value that is not an `http(s)://` URL: a warning, and the signals using it are switched off (their `OTEL_<SIGNAL>_EXPORTER` is set to `none`, so a host exporter setting cannot re-enable them) |
| `OTEL_EXPORTER_OTLP[_<SIGNAL>]_PROTOCOL` | Passed in; the general one defaults to `http/protobuf`. Anything but `grpc`, `http/protobuf` or `http/json`: a warning, and that signal is switched off (`OTEL_<SIGNAL>_EXPORTER=none`) |
| `OTEL_<SIGNAL>_EXPORTER` | Passed in; `otlp` when unset for a signal with an endpoint. A list without `otlp` (`none`, `console`) leaves that signal to Claude Code |
| `OTEL_SDK_DISABLED=true`, `CLAUDE_CODE_ENABLE_TELEMETRY=0` | Telemetry off |
| `OTEL_RESOURCE_ATTRIBUTES`, timeout, temporality, compression | As for `bwcodex` |
| `OTEL_METRIC_EXPORT_INTERVAL`, `OTEL_LOGS_EXPORT_INTERVAL`, `OTEL_TRACES_EXPORT_INTERVAL` | Passed through |
| `OTEL_LOG_USER_PROMPTS`, `OTEL_LOG_ASSISTANT_RESPONSES`, `OTEL_LOG_TOOL_DETAILS`, `OTEL_LOG_TOOL_CONTENT` | Passed through. Unset, Claude Code redacts prompts, responses, tool arguments and tool output |
| `OTEL_METRICS_INCLUDE_*`, `OTEL_RESOURCE_INCLUDE_HOST` | Passed through |
| `OTEL_LOG_RAW_API_BODIES` | **Not** passed in: it exports the whole conversation, and its `file:` form writes outside the sandbox's persistent mounts |
| Headers, client key and certificate, CA certificate | As for `bwcodex`: not passed in, with a warning |

With telemetry on, the sandbox also gets `CLAUDE_CODE_ENABLE_TELEMETRY=1`,
`CLAUDE_CODE_ENHANCED_TELEMETRY_BETA=1` when traces are exported (Claude Code's
tracing is a beta; the launcher's own `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS=1`
does not gate it — traces reach the collector with both set, observed
2026-11-24), the session tags (`bwrap.launcher=bwclaude`), and one line
in the sandbox context. The environment is set for `--exec` too; no `claude`
options are added.

- **No port is forwarded**, as for `bwcodex`: a collector on the host's
  loopback needs `--host-port PORT`, and the launcher warns once per port.
- **What leaves Claude Code.** In Foundry mode its own metrics, error reports
  and `/feedback` uploads to Anthropic are already off, so there is nothing to
  turn off. Without the `OTEL_LOG_*` switches the events carry token counts,
  costs, durations, tool names and decisions, not content.
- **The on/off switch is managed.** `CLAUDE_CODE_ENABLE_TELEMETRY` is also
  set, `1` or `0` with the decision above, in a managed settings file the
  launcher writes for each launch and mounts read-only at
  `/etc/claude-code/managed-settings.d/60-bwclaude-telemetry.json`. Drop-ins
  are merged in name order, `env` key by key, so it decides the switch over
  the ansible file (`50-bwclaude.json`, whose `env` repeats the vendor-off
  `CLAUDE_CODE_ENABLE_TELEMETRY=0`) and over every `settings.json`: no
  settings file can turn telemetry on without the host's `OTEL_*` settings,
  or off with them. With `0`, Claude Code also drops a developer-set
  `BETA_TRACING_ENDPOINT`.
- **`settings.json` can still redirect.** An `env` block in
  `managed-settings.json`, the ansible file, the user's `settings.json` or
  `settings.local.json` that sets `OTEL_*` overrides the endpoints and
  exporters the launcher sets; the launcher names the keys it finds there in a
  warning. A project's `.claude/settings.json` cannot turn export on or choose
  where it goes (Claude Code ignores the exporter variables there), only switch
  a signal off with `OTEL_<SIGNAL>_EXPORTER=none`.
- **Metrics are cumulative** by default (Claude Code's own default is delta,
  which Prometheus refuses), and metrics are sent every 60 s unless
  `OTEL_METRIC_EXPORT_INTERVAL` says otherwise, so a very short session may
  send none.
- **Subprocesses.** Claude Code does not pass `OTEL_*` to the commands it runs.

`tests/test-bwclaude.sh` checks the launcher's side through `--dry-run`.

## `bwcopilot`

Launches the [GitHub Copilot CLI](https://docs.github.com/en/copilot/github-copilot-in-the-cli/about-github-copilot-in-the-cli)
inside a bubblewrap sandbox.

```text
bwcopilot [bwcopilot-options] [copilot arguments...]
```

On shared accounts, auth tokens are ephemeral. On a personal machine,
run `bwcopilot --init-auth` once to persist tokens.

### Shared skills

When configured by the wrapper, `bwcopilot` automatically exposes the
deployment-managed shared-skill directory read-only. Configure Copilot CLI's
documented `skillDirectories` in `$COPILOT_HOME/settings.json` (default:
`~/.copilot/settings.json`) to name that same directory.

When `$COPILOT_HOME/settings.json` exists as a regular file, `bwcopilot`
automatically mounts it read-only. This also supports a valid symlink: the
wrapper resolves its source and mounts that source at the logical
`$COPILOT_HOME/settings.json` destination. Dangling symlinks and directories
are skipped.

The read-only mount prevents Copilot's `/settings` slash command from
persisting changes in the sandbox. Edit settings on the host between sessions.

## `bwcodex`

Launches the [OpenAI Codex CLI](https://github.com/openai/codex) inside
a bubblewrap sandbox.

```text
bwcodex [bwcodex-options] [codex arguments...]
```

Two approved auth paths (configured in `~/.codex/config.toml`):

- **Hermes (AIFAPIM) routing** — provider block points at
  `https://${AIFAPIM_HOST}/openai/v1` with `x-api-key` header; the
  wrapper plumbs `AIFAPIM_HOST` and `AIFAPIM_API_KEY` through.
- **BNL ITD ChatGPT subscription** — `codex login` OAuth flow persists
  tokens to `~/.codex/auth.json`. Run once with `--init-auth` to make
  that file persist across sandbox invocations.

Codex's own calls to OpenAI that are not login or the model are turned off with
`-c` overrides, including the automatic start of the background server (daemon);
see [Vendor traffic](#vendor-traffic).

The wrapper keeps `~/.codex/packages` in its ephemeral Codex home. When the
daemon starts (only if a user turns `features.daemon_auto_start` back on), Codex copies its package from the system CLI, which the wrapper
mounts read-only with its metadata and resources. An ephemeral
`app-server-daemon/settings.json` disables automatic daemon package updates.
The package copy is discarded when the sandbox exits.

Additional options:

| Option | Effect |
| --- | --- |
| `--debug` | Enable verbose Codex logging (sets `RUST_LOG=debug`) |
| `--persist-config` | Bind-mount `~/.codex/config.toml` read-write into the sandbox so changes (e.g. project-trust grants) persist across sessions. Without this flag, `config.toml` is copied read-write into the sandbox's tmpfs for the session and the copy is discarded on exit. Concurrent `--persist-config` sessions may race on writes |

Note: Codex CLI also enforces its own inner Landlock-based sandbox for
agent tool calls. The outer `bwrap` here is complementary — it scopes
the entire Codex process tree, not just agent-issued commands.

### Codex telemetry

`bwcodex` sends Codex's OpenTelemetry logs, traces and metrics wherever the
launcher's environment says, using the standard OpenTelemetry variables. There
is no option: telemetry is on when `OTEL_EXPORTER_OTLP_ENDPOINT` (or a
per-signal `OTEL_EXPORTER_OTLP_{LOGS,TRACES,METRICS}_ENDPOINT`) is set and
`OTEL_SDK_DISABLED` is not `true`, and off otherwise. On a managed host the
variables would come from the login environment; for a one-off session:

```sh
OTEL_EXPORTER_OTLP_ENDPOINT=https://otel.example.org:4318 bwcodex
```

Codex does not read these variables for its exporters (it takes them from its
`[otel]` configuration), so the launcher translates them:

| Host variable | What the launcher does |
| --- | --- |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Base URL for every signal: `/v1/logs`, `/v1/traces` or `/v1/metrics` is appended (not with `grpc`, where it is used as it is) |
| `OTEL_EXPORTER_OTLP_<SIGNAL>_ENDPOINT` | That signal's URL, used as it is; wins over the base URL |
| `OTEL_EXPORTER_OTLP[_<SIGNAL>]_PROTOCOL` | `http/protobuf` (default) or `http/json` become `otlp-http` with `protocol="binary"` or `"json"`; `grpc` becomes `otlp-grpc`. Anything else: a warning, and that signal is not exported |
| `OTEL_<SIGNAL>_EXPORTER` | Any list without `otlp` (`none`, `console`) turns that signal off (`otel.<key>="none"`) |
| `OTEL_SDK_DISABLED=true` | Telemetry off: all three exporters `none`, whatever `config.toml` says |
| `OTEL_RESOURCE_ATTRIBUTES` | Kept, with the session's tags added after it |
| `OTEL_EXPORTER_OTLP_TIMEOUT`, `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE` | Kept; when unset, `5000` (ms) and `cumulative` |
| `OTEL_EXPORTER_OTLP_<SIGNAL>_TIMEOUT`, `OTEL_EXPORTER_OTLP[_METRICS]_COMPRESSION` | Passed through |
| `OTEL_EXPORTER_OTLP[_<SIGNAL>]_HEADERS`, `…_CLIENT_KEY`, `…_CLIENT_CERTIFICATE` | **Not** passed into the sandbox (a warning says so): credentials stay outside |
| `OTEL_EXPORTER_OTLP[_<SIGNAL>]_CERTIFICATE` | Not supported (a warning): the exporters trust the system CA store |

With telemetry on:

| Part | What the launcher adds |
| --- | --- |
| Codex options | `-c analytics.enabled=false`, `-c otel.log_sse_deltas=false`, and for each signal with an endpoint `-c otel.exporter=…` (logs), `otel.trace_exporter=…` or `otel.metrics_exporter=…`, for example `{otlp-http={endpoint="https://otel.example.org:4318/v1/logs",protocol="binary"}}`. A signal without an endpoint, switched off (`OTEL_<SIGNAL>_EXPORTER` without `otlp`) or refused with a warning gets `none`, and with telemetry off all three are `none`, so an exporter in `config.toml` never runs; these options come after the vendor overrides, so an explicit metrics exporter wins. Not added to a `--exec` command |
| Environment | `OTEL_RESOURCE_ATTRIBUTES` (the host's, then `service.instance.id` and `bwrap.session`, both `BWRAP_SESSION`, `bwrap.launcher=bwcodex`, `user.name`), the timeout and temporality above. Also for `--exec` |
| Sandbox context | One line telling the agent where its telemetry goes |

- **No port is forwarded.** The endpoint is reached like any other network
  service. A collector on the host's own loopback needs `--host-port PORT`;
  the launcher warns when the endpoint is on loopback and no `--host-port`
  covers its port (not with `--share-net`).
- **What leaves Codex.** The explicit metrics exporter replaces Codex's
  built-in one to `ab.chatgpt.com`, and `analytics.enabled=false` stops the
  analytics events to OpenAI (and the built-in metrics even when no metrics
  endpoint is set). The `[otel]` logs carry more than either:
  `codex.tool_result` holds the full tool arguments (shell commands, patches)
  and an output preview, and with ChatGPT login every event holds the user's
  e-mail. The collector keeps whatever arrives; nothing is redacted on the way.
- **Streaming fragments are left out.** `otel.log_sse_deltas=false` drops the
  `codex.sse_event` records for `*.delta` events (in a first trial, 434 of
  591 log records). Errors, completion events (with token counts) and metrics
  are still sent.
- **Credentials.** A collector that needs a header or a client certificate is
  not supported from inside the sandbox: those values would be readable by
  the agent. Put authentication in a collector the sandbox reaches without
  credentials (a per-host agent), not in the tool.
- **Managed settings win.** An `[otel]` table in `/etc/codex/requirements.toml`
  overrides the `-c` options; the environment is set either way.
- **Joining with the network log.** `bwrap.session` equals `BWRAP_SESSION`,
  so a session's Codex events and its `bwrap-net` records can be matched.
- **Metrics are cumulative** by default because Prometheus refuses delta
  metrics. Each Codex process has its own `service.instance.id`, so concurrent
  sessions do not overwrite each other's counters.
- **A collector that is down** costs at most the export timeout per batch;
  Codex does not wait for it to come back.
- **Proxies.** If `HTTP_PROXY` is passed through, `NO_PROXY` must cover the
  collector, or the exports go to the proxy.

`tests/test-bwcodex.sh` checks the launcher's side through `--dry-run`.

## `lib/bwrap_sandbox_lib.sh`

Shared sandbox-building primitives sourced by all `bw*` wrappers. Not
intended to be executed directly. The library header documents the
public function surface (sandbox construction, dynamic mount discovery,
binary masking, environment scrubbing, `build_sandbox_context` with its
`SANDBOX_CONTEXT_*` variables (see [Sandbox context](#sandbox-context)), and
the network functions `detect_net_capabilities`, `net_add_publish`,
`net_add_host_port`, `net_set_publish_addr`, `net_set_share`, `net_set_backend`,
`net_print_help` and `build_net_isolation` (see [Network](#network)).
