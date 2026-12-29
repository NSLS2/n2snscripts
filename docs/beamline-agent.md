# beamline-agent

Starts a beamline coding agent as the agent service account, so beamline staff
do not run the `bw*` wrappers as that account themselves. The command is `bla`:

```bash
bla                # opencode2: the web UI on a local X display, else the terminal
bla opencode2      # the same
bla --continue     # open the last conversation in the terminal (-c)
bla --gui          # opencode2 as a web UI in a Chrome app window (-g)
bla --tui          # opencode2 in the terminal, even on a local X display (-t)
bla --stop         # stop the web UI
bla tiled-login    # let the agent read Tiled as you, for at most 8 hours
```

Staff run it as themselves; it re-runs itself through `sudo` as the agent
account.

beamline-agent, not the caller, decides what the agent can reach. The only
agent is `opencode2`, and the options are `-c` or `--continue`, `-g` or `--gui`, `-t` or `--tui` and `--stop`. They are not passed through:
`bla` recognises exactly those words and gives the agent its own fixed
arguments, so a caller cannot widen the sandbox with `--exec`, `--rw-path`,
`--ro-path` or `--n2c-token`. The `sudo` rule names the command with no
arguments, which allows any, so the options need no change to it.
`tiled-login`, `tiled-status` and `tiled-logout` start no agent; see
[Reading Tiled as a person](#reading-tiled-as-a-person).

## Agents

`bla` runs `opencode2` only, in `bwopencode2`. It accepts the name, so `bla
opencode2` works, and stops with an error for any other agent (`claude`,
`opencode`).

The wrapper is run by absolute path, from the directory this script is in.
`sudo` replaces `PATH` with its `secure_path`, which holds neither
`/opt/nsls2/scripts/bin` nor `/usr/local/bin`, and the `profile.d` snippet that
adds them is only read by a login shell.

## What the launcher sets

- **The AI gateway.** `AIFAPIM_HOST`, from `/etc/nsls2/agent/aifapim/host`
  (`aigw.nsls2.bnl.gov` when the file is missing), and `AIFAPIM_TOKEN_FILE`,
  the path of the `aifapim` token below. The gateway needs that Entra token
  and no key. The `aifapim-entra` plugin reads the file on every request, so
  a token minted during a session is picked up. There is no subscription key
  on the host.
- **The NSLS-II API tokens.** `N2SN_CREDS_DIR=/run/nsls2/agent/creds` and
  `--n2c-token all`, so the wrapper mounts every token the root minter keeps,
  read-only, one file each. `all` rather than a list of names because the
  minter decides which tokens the account gets; the launcher does not need
  changing when that set does.
- **The GitHub push token.** One of those tokens,
  `/run/nsls2/agent/creds/github-push/token`: a GitHub App installation token
  for this beamline's profile collection repository only, with `contents:
  write`, valid for an hour and renewed every 15 minutes. The launcher says at
  startup whether it is there and fresh. Without it the agent still edits and
  commits, and a person pushes.
- **The working directory.** `~<calling user>/agent`, created on first use
  along with the ACLs that share it: traverse-only for the agent account on
  the home, read-write on the agent directory, with default entries for both
  accounts so each can read what the other writes. This runs as the caller,
  who owns their home, so it needs no root and no prior ansible run.
- **The profile collection.** `~<caller>/.ipython/profile_collection`, resolved
  first because on some hosts it is a symlink to shared storage and the
  sandbox mounts the target. The agent does not change it there. It clones
  the repository over HTTPS into the agent directory, commits in the clone
  and pushes to `main`; the caller then runs `git pull --ff-only` in the live
  profile collection, and the change is live when IPython next loads the
  profile. The launcher prints that command at startup. The workflow itself
  is the `profile-collection-change` skill in NSLS2/n2snskills.

  A clone and not a worktree, because the agent account often cannot write
  the live repository. At SMI it is on NFSv4 owned by the operator account
  and the beamline staff group, the agent account is in no group, and POSIX
  ACLs cannot be set there, so `git worktree add` fails while a clone works.
  The mount follows what the account can do: read-write where it can write
  the directory (local storage, where the ACLs below apply), read-only where
  it cannot.

  On a filesystem that takes POSIX ACLs the launcher still applies the same
  ACLs as on the agent directory. Not fatal if the filesystem refuses them.

  A caller cannot aim that symlink at another beamline: the launcher resolves
  it as them and refuses a target they cannot write. That catches a mistake
  rather than a determined caller, who owns the link and can repoint it after
  the check; scoping the agent account per beamline is what would make it
  pointless. The push token is for this host's beamline repository whatever
  the link points at.
- **A git config.** The launcher writes a `.gitconfig` in `$HOME`, which is
  the one file of `$HOME` that git reads and the wrappers mount (read-only).
  It holds:

  - `safe.directory` for the agent directory and the profile collection. git
    refuses every command in a repository someone else owns, so without it
    the agent cannot even run `git status`.
  - A commit identity, `xfagent (bla for <caller>) <xfagent@<host>>`, so a
    pushed commit can be traced to the person who started the session.
    Pushes show on GitHub as the `nsls2-profile-push` app.
  - A credential helper for `https://github.com` only. It reads the push
    token file each time git asks and answers with the user name
    `x-access-token`. The file path is in the config, never the token, so a
    token renewed during a session is picked up, and with no token git fails
    rather than asks. It is inline in the config because a helper script in
    `$HOME` would not be in the sandbox. There is still no SSH and no `gh`
    login.
  - `bla.caller`, `bla.agentDir` and `bla.profileCollection`: whose session
    this is, the agent directory and the mounted profile collection. `$HOME`
    in the sandbox is the session directory, so `~/agent` is not the agent
    directory there; the agent reads these with `git config --get`.

  The agent uses the push token without reading it: git calls the helper
  and sends the token to GitHub inside its own process, and a clone or a push
  prints nothing of it, so it does not enter the model's context. The model
  could still read the file, as it can the other tokens, because git runs as
  the same account. That is why the token is good for at most an hour and for
  one repository; it is renewed while the session runs.
- **`HOME`.** One directory per caller, kept between runs, so the agent's
  conversation database (`opencode.db`, under `$HOME/.local/share/opencode2`)
  is there next time. It was a new `mktemp -d` directory on every run, so each
  run started with no history and left a database behind that nothing read:
  users who closed the agent by accident lost their context.

  It is `<agent account home>/bla/<caller>/home` when the account has a home
  that is a writable directory on local disk (`/home/xfagent`, mode `0700`),
  which survives a reboot. SQLite's WAL mode is unsafe on a network file
  system (see [opencode2-db.md](opencode2-db.md)), so the home is
  used only on a file system known to be local (`xfs`, `ext4`, `ext3`, `ext2`,
  `btrfs`), and not on NFS or any other file system, or one `findmnt` cannot
  name. When there is no usable home the directory is
  `/run/nsls2/agent/home/<caller>/home` instead, on the tmpfs next to the
  tokens, and history lasts until the next reboot; the launcher says so when
  it falls back for that reason. The `n2c_agent` role makes
  the tmpfs directory; the account home is the account's ordinary home, which
  this script does not create.

  The wrappers create their authoring directories
  (`~/.config/opencode/{skills,agents,commands}`) there on the host before
  bind-mounting them into the sandbox, so it has to exist and be writable. It
  cannot be the caller's agent directory: a wrapper refuses to run where the
  working directory is `$HOME` or above it, because that would mount the whole
  home tree.

  The caller is the account that ran `bla`, not the person: usually the
  beamline's operator account (`xf12id`, `xf08id`). Everyone who logs in as it
  shares one history, across beamtimes, as they already share its agent
  directory and profile collection. Nothing is deleted: the history is kept
  until the host's disk is cleaned or, on the `/run` fallback, until reboot.
  A caller who runs `bla` from their own login has a history of their own.
  Each workstation has its own history, because `/home/xfagent` is local.

  Two terminals of one caller share the database, which OpenCode 2 allows on
  one host through the guard in [opencode2-db.md](opencode2-db.md): it
  refuses a second session while another OpenCode 2 build is running, so a
  `bla` started after an upgrade waits until the old session has been
  closed. Two sessions started at the same moment in a home that has no
  database yet can still collide when it is created (`CREATE TABLE` error);
  start the second one after the first has opened. The `.gitconfig` and
  `.npmrc` that every start rewrites are moved into place whole, so a running
  session never reads a half-written file. The guard also keeps its
  daily backups, three compressed copies, in the same home.

  `bla --continue` opens the agent's last conversation, which the agent
  chooses, in the agent directory `bla` always starts it in. Without it the
  agent starts a new one, and earlier ones are chosen inside the agent. With no earlier conversation OpenCode 2.4.4
  shows a short "Expected a string starting with "ses"" message and then
  starts a new one, so it is safe to use every time.
- **`XDG_CACHE_HOME`.** `/run/nsls2/agent/home/<caller>/cache`, shared across
  that caller's sessions, so the ~11 MB the agent downloads on a cold start is
  not fetched again each time. It holds nothing personal, unlike the session
  database. `npm` reads `~/.npm` rather than this, and `npm_config_cache` does
  not survive the sandbox's fixed variable list, so the launcher writes an
  `.npmrc` in `$HOME` pointing at the same place.
- **`PATH`.** `sudo` replaces it with its `secure_path`, which does not hold
  `/usr/local/bin`, where the agents are installed, so the wrappers would not
  find them.

The tokens and the gateway host come from the `n2c_agent` role in NSLS2/ansible.

## Web UI

`bla --gui` (or `-g`) runs `opencode2` as the OpenCode web UI and opens it in
a Chrome app window on the caller's desktop. For workstations only, where the
caller has an X display and `/usr/bin/google-chrome` is installed (RHEL 8 and
9).

**It is the default** when `DISPLAY` is a display of the workstation itself (it
starts with `:`, as on the console, VNC or NX), so a plain `bla` opens the
window there. `bla --tui` (or `-t`) runs the terminal agent instead. A display
forwarded over `ssh -X` (`localhost:10.0`) does not count: a plain `bla` starts
the terminal agent, and `bla --gui` still opens the window. `bla --continue`
also starts the terminal agent, with a note saying why, because the web UI lists
earlier conversations itself. `--gui` with `--tui` or with `--continue` is
refused. Only the caller's side decides: the agent side is told which one to
start, whatever `DISPLAY` `sudo` keeps.

The browser has to run as the caller, who owns the X display, while the agent
stays the agent account, which cannot reach it. Opening the display to the
agent account (`xhost`) would hand its processes, for every caller on the
host, the screen and the keyboard of the operator's session, so it is not
done. The agent therefore serves the web UI and the caller's side connects:

1. As the caller, `bla` makes a random password, starts a background helper
   and runs the agent side through `sudo`, with the password on stdin (`sudo`
   drops the environment, and a command line is visible to other users).
2. As the agent account, `bla` reads the password and starts
   `bwopencode2 --serve-headless --serve-port 24709` with it. That is the
   same sandbox, mounts and tokens as the terminal agent. See
   [bw-wrappers.md](bw-wrappers.md), `--serve-headless`.
3. The helper asks the server for a one-time sign-in link once a second, for
   up to a minute, then starts
   `/usr/bin/google-chrome --app=http://127.H1.H2.1:24709/auth/connect/CODE`
   detached. The password reaches `curl` on stdin.

The terminal stays attached to the server: it shows its output, and Ctrl-C
stops it. Closing the window does not; run `bla --gui` again for a new one
after stopping the server.

`bla --stop` stops it from another terminal. It runs as the agent account
through the same `sudo` rule. Each web UI session writes its pid and start time
in `gui.pid` in its caller's directory under `/run/nsls2/agent/home/`, so
nothing is added in ansible. The pid is `bla`'s own: `sudo` makes it the leader
of the session's process group (bwrap, the launcher's helpers and the server's
sandbox), and it stays the same through every `exec`. `--stop` sends INT, as
Ctrl-C does, then TERM, to that group, and reports success only when the
leader is gone and the port is free. It signals only a group led by the
recorded pid, and ignores a file whose pid has been reused (the start time no
longer matches). It never signals whatever holds the port: on RHEL 8 that is
`slirp4netns`, which sits outside the session's group and is not the session.
It is logged to syslog next to the start line:
`bla: agent stop: user=<caller> host=<host> pid=<pid> started_by=<user>`.
Anyone who may run `bla` may stop the server, as anyone may start one.

`--stop` works for a web UI started from a terminal, which is how `bla` is
started today. RHEL 8's `sudo` (1.9.5) always makes the command the leader of its
own process group. RHEL 9's (1.9.17) does so only when there is a controlling
terminal, so a web UI started without one (`su -c`, and probably a desktop
launcher or `nohup`) is refused with "pid N does not lead its process group; not
signalling it", and the next `bla` still reports a web UI running. That one has
to be ended by its own process, as root or the agent account (`kill` the pid in
the message). It is refused, not guessed at, so that `--stop` never signals
processes that are not the session's. The network helper that holds the port
(`slirp4netns` on RHEL 8, `pasta` on RHEL 9) exits when the session does on
both.

- **One port.** `24709`, on the agent account's own publish address
  `127.H1.H2.1`, which is a function of its uid (the same arithmetic as
  `net_publish_prefix` in `lib/bwrap_sandbox_lib.sh`; `tests/test-bla-gui.sh`
  checks that they agree). While one runs, a second `bla` that would start the
  web UI (the default included) stops, closes its browser helper and says so:

  ```text
  bla: the web UI is already running on this workstation (pid 41233, started by xf08id at Tue Dec 29 09:14:02 2026).
      Use 'bla --tui' for a terminal session, or 'bla --stop' to stop it.
  ```

  The name is the caller whose `gui.pid` it is. When a program that is not a
  `bla` session holds the port (or a session started by an older `bla`, which
  wrote no `gui.pid`), the message says so and `--stop` leaves it alone. The
  refusal exits 75.
  Terminal sessions are not affected.
- **A Chrome profile of its own,** `~/.config/bla/chrome` of the caller, so it
  never attaches to a Chrome the operator has open or shares its cookies.
- **Separate history.** The web UI has its own database,
  `~/.local/share/opencode2/opencode-web` in the session home, apart from the
  terminal's. `--gui` cannot be combined with `--continue`: the web UI lists
  earlier conversations itself. Sign-ins saved with `/connect` are separate
  too.
- **It needs `DISPLAY`.** `--gui` stops with a message when it is not set; the default needs a local one.
- **The password is in the sandbox's environment** (as `OPENCODE_PASSWORD`,
  see `--serve-headless`), so the agent can read it, and so can anyone who
  can read the agent's `/proc` entry. It is new for every session, and the
  server answers on the loopback address only. Any local user can connect to
  that address and needs the password.
- **A local user can take the port first.** Any user can listen on
  `127.H1.H2.1:24709` before the agent does. The agent's server then cannot
  start and `bla` stops with "port 24709 is in use", but the helper, which
  only knows the password it made, would present it to whatever answers. That
  program could keep the password and show a page of its own. On a workstation
  that more than one person uses, treat a window that opens alongside that
  message as a sign of this.
- **The link is on Chrome's command line** for a moment, readable with `ps`.
  It works once and expires after 5 minutes.

## Reading Tiled as a person

The agent account has no access to a beamline's data in Tiled. A person can
lend it their own read access for a while:

```bash
bla tiled-login    # sign in with your own BNL account
bla tiled-status   # who is signed in, and how long is left
bla tiled-logout   # end the sign-in now
```

`bla tiled-login` shows a sign-in page address, a QR code and a code in the
terminal, and waits until you have signed in. After that the agent reads Tiled
as you. It is read-only: the agent cannot write or delete anything in Tiled
with it.

- **Sign in on your phone.** Scan the QR code and sign in there. Do not sign
  in in a browser on the workstation: it is shared, and your Microsoft session
  would stay in the shared browser profile for the next person. If you have to
  use the workstation, use a private window and close it when you are done.
- **The sign-in is for the whole host,** not for one terminal or one account.
  Everyone who starts `bla` on that host while it lasts uses the read access
  of the person who signed in. `bla tiled-status` shows whose it is, and so
  does a line that every `bla` start prints.
- **It lasts at most 8 hours.** After that the agent can no longer read Tiled
  until someone signs in again. `bla tiled-logout` ends it sooner; use it when
  you leave the beamline.
- **One person at a time.** A new `bla tiled-login` replaces the sign-in of
  the person before.

At startup `bla` prints one of these, or nothing on a host where this is not
set up:

```text
bla: Tiled: signed in as jdoe@bnl.gov, 7 h 42 min left (until 17:30)
bla: nobody is signed in to Tiled; 'bla tiled-login' lets the agent read Tiled as you
```

How it works. The three commands run as the caller, never as the agent
account, and create nothing in the caller's home. Each one runs the root token
minter through `sudo -n`:

```text
/usr/local/sbin/n2c-agent-mint obo tiled login|status|logout
```

The minter does the sign-in, keeps the session and its deadline, and writes
the token the agent reads, `/run/nsls2/agent/creds/tiled/token`, which
`--n2c-token all` already mounts. The `sudo` rule (`sudo` role in NSLS2/ansible) allows
the accounts that may run `bla` exactly those three command lines, without a
password. `bla` first asks `sudo -n -l` whether the command is allowed, which
runs nothing. If it is not, `bla` says that Tiled sign-in is not set up for
that account on this host. Otherwise the messages and the exit status are the
minter's: `tiled-status` exits 0 when someone is signed in and 3 when nobody
is.

`bla` refuses these commands for root and for the agent account, so an agent
cannot start a sign-in, and the agent account has no `sudo` rule for the
minter. They take no other argument or option. `tiled-login` needs a
terminal.

## Terminal

The `bwopencode*` wrappers keep the TUI's terminal capability queries off the
workstation's screen, which would otherwise show them as a line of boxed `ESC`
glyphs and text such as `?1016$p` before the TUI starts (RHEL 8 terminals). See
"Terminal capability queries" in [bw-wrappers.md](bw-wrappers.md). `bla` needs
nothing of its own: it starts the wrapper with no arguments, or only
`--continue`.

## Audit

Before anything starts:

```text
bla: agent start: user=<caller> host=<host> agent=<name> dir=<dir>
```

to syslog at `auth.notice`, so an action is traceable to a person even though
the agent runs as a shared account. `--gui` adds `ui=web` after `dir`. If the
log line cannot be written the run stops: no log line, no agent.

`SUDO_USER` names the caller, so the launcher refuses to run without it, and
refuses when the caller is root.

## Account check

`/opt/nsls2/libexec/agent-account-check` (ansible `base` role) runs first, as
it does in the `bw*` wrappers, so a refused account never reaches the audit
line. When the script is not installed this is a no-op.
