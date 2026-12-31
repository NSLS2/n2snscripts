#!/usr/bin/env bash
# Tests for bwopencode2 --serve and --serve-open (argument handling, what is
# printed, the browser choice), through --dry-run.  The sign-in block printed
# inside the sandbox and the host-side helper are tested in
# tests/test_serve_signin.py.
#
# Needs bash and bwrap.  Uses a temporary HOME and a stub OpenCode 2 binary.
# --share-net keeps it independent of pasta and slirp4netns.
# Run on any host:  tests/test-bwopencode2-serve.sh

# shellcheck disable=SC2016  # patterns are single quoted on purpose
set -uo pipefail
umask 022 # --opencode2-dir refuses group-writable fixtures

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
HARNESS="${ROOT}/tests/bwopencode2-harness"
T="$(mktemp -d "${TMPDIR:-/tmp}/bwopencode2-serve-test.XXXXXX")"
trap 'rm -rf "${T}"' EXIT

PASS=0
FAIL=0
check() { # check DESCRIPTION CONDITION-COMMAND...
    local _desc="$1"
    shift
    if "$@"; then
        PASS=$((PASS + 1))
        printf 'ok    %s\n' "${_desc}"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL  %s\n' "${_desc}"
    fi
}
contains() { grep -qF -- "$2" <<< "$1"; }
lacks() { ! grep -qF -- "$2" <<< "$1"; }
rc_is() { [[ "${RC}" -eq "$1" ]]; }

# ── fixtures ────────────────────────────────────────────────────────────

mkdir -p "${T}/home/.config/opencode2/opencode" "${T}/work" "${T}/oc2" "${T}/bin"
echo '{}' > "${T}/home/.config/opencode2/opencode/opencode.json"
printf '#!/bin/sh\necho "opencode v2.2.7"\n' > "${T}/oc2/opencode.exe"
chmod +x "${T}/oc2/opencode.exe"
# Browsers: stubs that record that they ran (a dry run must never run one).
# They are owned by the test user, so the harness accepts that user and this
# directory in place of root and the system directories (see the end of the
# file for the tests of the real rule).  Modes are set, not left to the umask.
chmod 755 "${T}/bin"
for _b in google-chrome chromium xdg-open firefox; do
    printf '#!/bin/sh\ntouch "%s/ran-%s"\n' "${T}" "${_b}" > "${T}/bin/${_b}"
    chmod 755 "${T}/bin/${_b}"
done

# run [VAR=VALUE ...] -- ARGS...: dry-run the launcher; sets OUT, ERR, RC.  A
# desktop session is assumed (DISPLAY) unless the caller sets DISPLAY= ; the
# harness looks for browsers only in the stub directory, as the test user, so
# a browser the host has does not matter (a caller can override these).
run() {
    local -a _env=()
    while [[ $# -gt 0 && "$1" != -- ]]; do
        _env+=("$1")
        shift
    done
    shift
    # The package cache has its own tests (test-pkg-cache.sh); none keeps these dry runs
    # independent of the host's /var/tmp, which a launch checks even in a dry run.
    OUT="$(cd "${T}/work" && env -u OPENCODE_PASSWORD -u OPENCODE_SERVER_PASSWORD \
        -u BWOPENCODE2_SERVE_PASSWORD -u BWOPENCODE2_SERVE_PORTS \
        -u OPENCODE2_DB_GUARD -u N2SN_ROUTER_URL -u DISPLAY -u WAYLAND_DISPLAY \
        -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_CACHE_HOME \
        HOME="${T}/home" PATH="${T}/bin:${PATH}" DISPLAY=:0 \
        BW_PKG_CACHE_DIR=none \
        HARNESS_SERVE_OPEN_DIRS="${T}/bin" HARNESS_SERVE_OPEN_UID="$(id -u)" \
        HARNESS_OC2_BIN="${T}/oc2/opencode.exe" ${_env[@]+"${_env[@]}"} \
        "${HARNESS}" --dry-run --share-net "$@" 2> "${T}/err")"
    RC=$?
    ERR="$(cat "${T}/err")"
}

# ── --serve without --serve-open ─────────────────────────────────────────

run -- --serve
check 'a plain --serve succeeds' rc_is 0
check '... says it is starting and where' contains "${ERR}" 'starting the sandboxed OpenCode 2 web UI on 127.'
check '... says the sign-in details follow once the server is up' contains "${ERR}" 'printed once the server is up'
check '... does not mention --serve-open' lacks "${ERR}" '--serve-open'
check 'the sandbox command is the wrapper, given the ssh host and alias' contains "${OUT}" 'bwopencode2-serve '
check '... and a random password is announced to it as such' contains "${OUT}" '-oc random'
check 'the password is passed to the server (hidden)' contains "${OUT}" "OPENCODE_PASSWORD='REDACTED'"
check 'no browser ran' [ ! -e "${T}/ran-google-chrome" ]

check '--serve runs the wrapper in full mode' contains "${OUT}" 'random full'
run -- --serve-open
check '--serve-open with a browser runs the wrapper quietly (the host helper reports)' contains "${OUT}" 'random quiet'
run DISPLAY= -- --serve-open
check '--serve-open with no browser runs the wrapper in local mode' contains "${OUT}" 'random local'
check '... and gives it the reason' contains "${OUT}" 'neither\ DISPLAY\ nor\ WAYLAND_DISPLAY\ is\ set'

run BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-123 -- --serve
check 'a fixed password is announced to the wrapper as fixed' contains "${OUT}" '-oc fixed'
check '... and never printed' lacks "${OUT}${ERR}" 'a-fixed-password-123'
run BWOPENCODE2_SERVE_PASSWORD='a-fixed-"quoted\\"-password' -- --serve
check 'a fixed password with a quote and a backslash is accepted' rc_is 0
run "BWOPENCODE2_SERVE_PASSWORD=a-fixed-password
extra-line = 1" -- --serve
check 'a fixed password with a newline is refused' rc_is 1
check '... saying why' contains "${ERR}" 'must not contain control characters'
check '... and never printed' lacks "${ERR}" 'extra-line'
run "BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-$(printf '\t')tab" -- --serve
check 'a fixed password with a tab is refused too' rc_is 1

# ── --serve-open: arguments ──────────────────────────────────────────────

run -- --serve-open
check '--serve-open works by itself, without --serve' rc_is 0
check '... starts the same server as --serve' contains "${ERR}" 'starting the sandboxed OpenCode 2 web UI on 127.'
check '... and opens the browser' contains "${ERR}" "${T}/bin/google-chrome --app=http://127."
check '... with the same sandbox command as --serve' contains "${OUT}" 'bwopencode2-serve '
check '... and a random password announced to it' contains "${OUT}" '-oc random'
run -- --serve --serve-open
check '--serve --serve-open together mean the same' contains "${ERR}" "${T}/bin/google-chrome --app=http://127."
run -- --serve
check '--serve by itself opens nothing' lacks "${ERR}" '--serve-open'
check '... and starts no browser' [ ! -e "${T}/ran-google-chrome" ]
run -- --serve-open --exec true
check '--serve-open with --exec is refused (as --serve is)' rc_is 1
check '... and says why' contains "${ERR}" '--serve and --serve-open cannot be combined with --exec'
run -- --serve-open --serve-ssh-config
check '--serve-ssh-config still just prints the block' rc_is 0
run -- --serve-open extra-argument
check '--serve-open takes no opencode2 arguments' rc_is 1
run -- --serve-open --publish-addr 127.9.9.9
check '--serve-open cannot be combined with --publish-addr' rc_is 1

# ── --serve-open: the browser ────────────────────────────────────────────

run -- --serve --serve-open
check '--serve-open succeeds on a dry run' rc_is 0
check 'a Chromium-based browser is preferred and gets --app' contains "${ERR}" "${T}/bin/google-chrome --app=http://127."
check '... with a one-time link of its own' contains "${ERR}" '/auth/connect/CODE'
check '... started on this host once the server is up' contains "${ERR}" 'will be started on this host once the server is up'
check 'a dry run starts no browser' [ ! -e "${T}/ran-google-chrome" ]

run DISPLAY= -- --serve --serve-open
check 'no desktop session: still a normal launch' rc_is 0
check '... says nothing will be opened and why' contains "${ERR}" 'nothing will be opened (neither DISPLAY nor WAYLAND_DISPLAY is set'
check '... and says the link to open by hand is printed' contains "${ERR}" 'link to open by hand'
check '... and names no browser' lacks "${ERR}" '--app='

run DISPLAY= WAYLAND_DISPLAY=wayland-0 -- --serve --serve-open
check 'WAYLAND_DISPLAY alone counts as a desktop session' contains "${ERR}" 'will be started on this host'

# ── --serve-headless: the server for another program ────────────────────

run -- --serve-headless --serve-port 24703
check '--serve-headless without a password is refused' rc_is 1
check '... and says why' contains "${ERR}" 'needs the password in BWOPENCODE2_SERVE_PASSWORD'

run BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-123 BWOPENCODE2_SERVE_PORTS=24703-24703 -- --serve-headless --serve-port 24703
check 'a headless launch with a fixed password and a pinned port succeeds' rc_is 0
check '... says it is starting, headless, and where' contains "${ERR}" 'web UI on 127.'
check '... and that it is for another program' contains "${ERR}" 'headless, for another program'
# The fixture directory name contains "bwopencode2-serve-test", so the
# wrapper's argument is matched with the space that follows it in the
# %q-quoted command line.
check '... the sandbox command is the server itself, not the wrapper' lacks "${OUT}" 'bwopencode2-serve '
check '... which serves on the publish address' contains "${OUT}" 'serve --hostname 127.'
check '... on the pinned port' contains "${OUT}" '--port 24703'
check '... the password reaches the server (hidden)' contains "${OUT}" "OPENCODE_PASSWORD='REDACTED'"
check '... and is never printed' lacks "${OUT}${ERR}" 'a-fixed-password-123'
check '... no sign-in details are promised' lacks "${ERR}" 'once the server is up'
check '... the data directory is the web one' contains "${OUT}" '/.local/share/opencode2/opencode-web '
check '... and not the terminal one' lacks "${OUT}" "/.local/share/opencode2/opencode ${T}"
check 'no browser ran' [ ! -e "${T}/ran-google-chrome" ]

run BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-123 -- --serve-headless
check '--serve-headless without --serve-port takes the first free port' rc_is 0
check '... from the default range' contains "${OUT}" '--port 2470'

run BWOPENCODE2_SERVE_PASSWORD=short -- --serve-headless
check 'a short password is refused for --serve-headless too' rc_is 1
check '... before any port is claimed (no session files)' bash -c '! compgen -G "$1/home/.local/state/bwopencode2/serve/*.session" > /dev/null' _ "${T}"

run BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-123 -- --serve-headless extra-arg
check '--serve-headless takes no opencode2 arguments' rc_is 1

# The plain modes still launch: the context note is built for both.
run -- --serve
check 'a plain --serve still succeeds next to --serve-headless' rc_is 0
check '... and runs the wrapper' contains "${OUT}" 'random full'

mkdir -p "${T}/home/.local/share/opencode2/opencode"
ln -s opencode "${T}/home/.local/share/opencode2/opencode-web"
run BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-123 -- --serve-headless
check 'opencode-web as a symlink to the terminal directory is refused' rc_is 1
check '... and says why' contains "${ERR}" 'is the same directory as'
rm "${T}/home/.local/share/opencode2/opencode-web"

run BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-123 -- --serve-headless --serve-open
check '--serve-headless with --serve-open is refused' rc_is 1
check '... and says why' contains "${ERR}" 'cannot be combined with --serve-open'

run BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-123 -- --serve-headless --exec bash
check '--serve-headless with --exec is refused (as --serve is)' rc_is 1

# ── --serve-open: no browser installed (a workstation without one) ──────

# HARNESS_SERVE_OPEN_CANDIDATES= : none of the usual browsers is installed.  The
# stub xdg-open is in the browser directory, as the real one is on a GNOME host:
# it is not used, the desktop's default browser is never started.
run HARNESS_SERVE_OPEN_CANDIDATES= -- --serve --serve-open
check 'no browser installed: still a normal launch' rc_is 0
check '... nothing will be opened, and why' contains "${ERR}" 'nothing will be opened (no web browser found'
check '... xdg-open is not used' lacks "${ERR}" "${T}/bin/xdg-open"
check '... and no browser ran' [ ! -e "${T}/ran-xdg-open" ]

run HARNESS_SERVE_OPEN_CANDIDATES=firefox -- --serve --serve-open
check 'firefox is used when it is installed' contains "${ERR}" "${T}/bin/firefox http://127."
check '... without --app' lacks "${ERR}" '--app='

run HARNESS_SERVE_OPEN_CANDIDATES="chromium firefox" -- --serve --serve-open
check 'a Chromium-based browser is tried before firefox' contains "${ERR}" "${T}/bin/chromium --app=http://127."

# ── --serve-open: the browser is never taken from where the sandbox can write ──

# These runs use the harness's directory and user (as above) unless they say
# otherwise.  A planted browser is a stub that records that it ran: a dry run
# never runs one, so what matters is which path the launcher would start.
mkdir -p "${T}/evil" "${T}/sys"
chmod 755 "${T}/evil" "${T}/sys"
printf '#!/bin/sh\ntouch "%s/ran-evil"\n' "${T}" > "${T}/evil/google-chrome"
chmod 755 "${T}/evil/google-chrome"

# 1. PATH is not searched: an evil browser first on PATH, outside the directories.
run PATH="${T}/evil:${T}/bin:${PATH}" -- --serve --serve-open
check 'a browser first on PATH, outside the system directories, is not used' lacks "${ERR}" "${T}/evil"
check '... the one in the system directory is' contains "${ERR}" "${T}/bin/google-chrome --app=http://127."

# 2. Only a browser on PATH and nowhere else: nothing is opened.
run HARNESS_SERVE_OPEN_DIRS="${T}/sys" -- --serve --serve-open
check 'a browser that is only on PATH is not found' rc_is 0
check '... nothing will be opened, and why' contains "${ERR}" 'nothing will be opened (no web browser found'
check '... the directories searched are named' contains "${ERR}" "${T}/sys"

# 3. There is no way to name a browser: a variable left over from an earlier
# version, or one an attacker set, changes nothing.
for _v in "${T}/evil/google-chrome" firefox ../evil/google-chrome; do
    run BWOPENCODE2_SERVE_BROWSER="${_v}" -- --serve-open
    check "a leftover BWOPENCODE2_SERVE_BROWSER is ignored (${_v##*/})" lacks "${ERR}" "${T}/evil"
    check '... the usual browser is started' contains "${ERR}" "${T}/bin/google-chrome --app=http://127."
done

# 4. The file and its directories must not be writable by group or others.
chmod 775 "${T}/bin/google-chrome"
run -- --serve-open
check 'a group-writable browser is skipped' lacks "${ERR}" "${T}/bin/google-chrome"
check '... the next one is used' contains "${ERR}" "${T}/bin/chromium --app=http://127."
chmod 755 "${T}/bin/google-chrome"
chmod 777 "${T}/bin/chromium"
run HARNESS_SERVE_OPEN_CANDIDATES=chromium -- --serve-open
check 'a world-writable browser is not used' contains "${ERR}" 'nothing will be opened (no web browser found'
chmod 755 "${T}/bin/chromium"
chmod 775 "${T}/bin"
run -- --serve-open
check 'a browser in a group-writable directory is not used' lacks "${ERR}" "${T}/bin/google-chrome"
chmod 755 "${T}/bin"

# 5. A symlink is judged by its target: a root-owned name does not help a
# target that someone else can change, and a symlink to a good target works.
mkdir -p "${T}/real"
chmod 755 "${T}/real"
cp "${T}/bin/firefox" "${T}/real/firefox"
chmod 755 "${T}/real/firefox"
ln -sf "${T}/real/firefox" "${T}/bin/linked-firefox"
run HARNESS_SERVE_OPEN_CANDIDATES=linked-firefox -- --serve-open
check 'a symlink to a trusted file is accepted' contains "${ERR}" "${T}/bin/linked-firefox http://127."
chmod 777 "${T}/real/firefox"
run HARNESS_SERVE_OPEN_CANDIDATES=linked-firefox -- --serve-open
check 'a symlink to a writable file is not' contains "${ERR}" 'nothing will be opened (no web browser found'
chmod 755 "${T}/real/firefox"
chmod 777 "${T}/real"
run HARNESS_SERVE_OPEN_CANDIDATES=linked-firefox -- --serve-open
check 'a symlink to a file in a writable directory is not' contains "${ERR}" 'nothing will be opened (no web browser found'
chmod 755 "${T}/real"
rm -f "${T}/bin/linked-firefox"

# 7. The real rule.  The first two keep the stub directory (the test user's
# stubs are not owned by root, so they are refused) so the host's own browsers
# do not change the result.
run HARNESS_SERVE_OPEN_UID=0 -- --serve-open
check 'files not owned by root are refused under the real rule' contains "${ERR}" 'nothing will be opened (no web browser found'
# With the real directories and owner (the host's own browsers count, so this runs
# only where one is installed): a root-owned one in a system directory is started.
_have=0
for _b in google-chrome google-chrome-stable chromium chromium-browser firefox; do
    for _d in /usr/bin /usr/local/bin /snap/bin; do
        [[ -x "${_d}/${_b}" ]] || continue
        _t="$(readlink -f "${_d}/${_b}")"
        [[ "$(stat -c %u "${_t}")" == 0 ]] && _have=1
    done
done
if [[ "${_have}" -eq 1 ]]; then
    run HARNESS_SERVE_OPEN_DIRS= HARNESS_SERVE_OPEN_UID= -- --serve-open
    check 'with the real directories and owner, a system browser is found' \
        grep -qE '(/usr/bin|/usr/local/bin|/snap/bin)/[a-z-]+ (--app=)?http://127\.' <<< "${ERR}"
fi

# ── --instructions: more instructions for OpenCode ──────────────────────

# Modes are set, not left to the umask: a group-writable file is refused.
echo '# Assistant' > "${T}/assistant.md" && chmod 644 "${T}/assistant.md"
config_content() { grep -o 'OPENCODE_CONFIG_CONTENT=[^ ]*' <<< "${OUT}"; }
run BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-123 -- --serve-headless --instructions "${T}/assistant.md"
check '--instructions is accepted with --serve-headless' rc_is 0
check '... the file is mounted read-only at its own path' contains "${OUT}" "--ro-bind ${T}/assistant.md ${T}/assistant.md"
check '... and OpenCode loads it after the sandbox file' contains "$(config_content)" "AGENTS.md\\\"\\,\\\"${T}/assistant.md\\\""
run -- --no-sandbox-context --instructions "${T}/assistant.md"
check 'without the sandbox file, OpenCode loads the instructions file alone' contains "$(config_content)" "\\[\\\"${T}/assistant.md\\\"\\]"
echo '# More' > "${T}/more.md" && chmod 644 "${T}/more.md"
run -- --no-sandbox-context --instructions "${T}/assistant.md" --instructions "${T}/more.md"
check '--instructions may be repeated, each file loaded in order' contains "$(config_content)" "\\[\\\"${T}/assistant.md\\\"\\,\\\"${T}/more.md\\\"\\]"
ln -sf "${T}/more.md" "${T}/more-link.md"
run -- --no-sandbox-context --instructions "${T}/more.md" --instructions "${T}/more-link.md" --instructions "${T}/more.md"
check 'a file given twice (also through a symlink) is loaded once' contains "$(config_content)" "\\[\\\"${T}/more.md\\\"\\]"
cp "${T}/more.md" "${T}/group-writable.md" && chmod 664 "${T}/group-writable.md"
run -- --instructions "${T}/group-writable.md"
check '--instructions with a file writable by its group is refused' rc_is 1
check '... saying why' contains "${ERR}" 'must be owned by root and not writable by group or others'
run HARNESS_SERVE_OPEN_UID=0 -- --instructions "${T}/more.md"
check '--instructions with a file not owned by root is refused' rc_is 1
check '... saying why' contains "${ERR}" 'must be owned by root'
cp "${T}/more.md" "${T}/unreadable.md" && chmod 000 "${T}/unreadable.md"
run -- --instructions "${T}/unreadable.md"
check '--instructions with a file you cannot read is refused' rc_is 1
check '... saying why' contains "${ERR}" 'is not a regular file you can read'
run -- --instructions "${T}/work"
check '--instructions with a directory is refused' rc_is 1
check '... saying why' contains "${ERR}" 'is not a regular file you can read'
run -- --instructions "${T}/missing.md"
check '--instructions with a file that does not exist is refused' rc_is 1
check '... and says which' contains "${ERR}" "${T}/missing.md"
mkdir -p "${T}/home/.ssh" && echo x > "${T}/home/.ssh/config"
run -- --instructions "${T}/home/.ssh/config"
check '--instructions follows the --ro-path rules (a blocked path is refused)' rc_is 1
check '... saying why' contains "${ERR}" 'inside the blocked path'
run BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-123 -- --serve-headless
check 'without --instructions only the sandbox file is loaded' contains "$(config_content)" 'AGENTS.md\"\]'

# ── --opencode2-dir: another OpenCode 2 build ───────────────────────────

VROOT="${T}/versions"
BIN_REL=node_modules/@opencode/cli/bin/opencode.exe
make_build() { # make_build DIR: a stub install, modes set and not left to umask
    mkdir -p "$1/${BIN_REL%/*}"
    printf '#!/bin/sh\necho "opencode v2.3.0"\n' > "$1/${BIN_REL}"
    chmod 755 "$1" "$1/${BIN_REL}"
}
make_build "${VROOT}/2.3.0"
make_build "${VROOT}/deep/2.3.0"
make_build "${T}/outside"
chmod 755 "${VROOT}"
ln -s "${T}/outside" "${VROOT}/escape"
V="${VROOT}/2.3.0"
run_v() { run HARNESS_OC2_VERSIONS_ROOT="${VROOT}" "$@"; }

run_v -- --opencode2-dir "${V}"
check '--opencode2-dir is accepted' rc_is 0
check '... and runs the binary of that build' contains "${OUT}" "${V}/${BIN_REL}"
check '... with the directory mounted read-only' contains "${OUT}" "--ro-bind ${V} ${V}"
run_v BWOPENCODE2_SERVE_PASSWORD=a-fixed-password-123 -- --serve-headless --instructions "${T}/more.md" --opencode2-dir "${V}"
check '--opencode2-dir works with --serve-headless and --instructions' rc_is 0
check '... running that build' contains "${OUT}" "${V}/${BIN_REL}"
run_v --
check 'without --opencode2-dir the default binary runs' contains "${OUT}" "${T}/oc2/opencode.exe"
check '... and no other build is mounted' lacks "${OUT}" "${VROOT}"

refused() { # refused DESCRIPTION MESSAGE [VAR=VALUE ...] -- ARGS...
    local _desc="$1" _msg="$2"
    shift 2
    run_v "$@"
    check "--opencode2-dir ${_desc} is refused" rc_is 1
    check '... saying why' contains "${ERR}" "${_msg}"
}
refused 'with --exec' 'cannot be combined with --exec' -- --opencode2-dir "${V}" --exec true
refused 'outside the root' 'not a directory directly under' -- --opencode2-dir "${T}/outside"
refused 'two levels down' 'not a directory directly under' -- --opencode2-dir "${VROOT}/deep/2.3.0"
refused 'as a link leading outside' 'not a directory directly under' -- --opencode2-dir "${VROOT}/escape"
refused 'not owned by root' 'must be owned by root' HARNESS_SERVE_OPEN_UID=0 -- --opencode2-dir "${V}"
for _p in "${V}" "${VROOT}" "${V}/${BIN_REL%/*}" "${V}/node_modules" "${V}/${BIN_REL}"; do
    for _mode in g+w o+w; do
        chmod "${_mode}" "${_p}"
        refused "with ${_p#"${T}/"} ${_mode}" 'must be owned by root' -- --opencode2-dir "${V}"
        chmod go-w "${_p}"
    done
done
mkdir -m 755 "${VROOT}/empty"
refused 'without a binary' 'has no executable' -- --opencode2-dir "${VROOT}/empty"
make_build "${VROOT}/linked"
ln -sf "${T}/outside/${BIN_REL}" "${VROOT}/linked/${BIN_REL}"
refused 'with a binary linked from outside' 'has no executable' -- --opencode2-dir "${VROOT}/linked"
refused 'without an argument' 'requires a directory argument' -- --opencode2-dir
refused 'with an empty argument' 'requires a directory argument' -- --opencode2-dir ''

# ── nothing else changed ─────────────────────────────────────────────────

run -- --serve --serve-port 24705
check '--serve-port still works' contains "${ERR}" ':24705 (this host only)'
run -- --serve-open --serve-port 24705
check '--serve-port works with --serve-open by itself' contains "${ERR}" ':24705 (this host only)'
run -- --serve-port 24705
check '--serve-port without --serve or --serve-open is refused' rc_is 1
check '... and says why' contains "${ERR}" '--serve-port needs --serve or --serve-open'

run N2SN_ROUTER_URL=https://assistant.example.org -- --serve
check 'N2SN_ROUTER_URL is passed into the sandbox' contains "${OUT}" 'N2SN_ROUTER_URL=https://assistant.example.org'
run -- --serve
check '... and nothing is set when it is not' lacks "${OUT}" 'N2SN_ROUTER_URL'

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
