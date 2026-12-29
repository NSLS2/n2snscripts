#!/usr/bin/env bash
# Tests for bla tiled-login, tiled-status and tiled-logout, and for the line a
# normal start prints about who is signed in to Tiled: the exact sudo command
# lines, what is refused, and that nothing is created in the caller's home.
#
# Runs bin/bla with a fake sudo, id and setfacl first on PATH, and sources it
# for say_tiled_state, so it needs no agent account, no sudo rule and no minter.
# Needs bash 4 or newer; the two tiled-login checks that need a terminal are
# skipped without python3.
# Run on any host:  tests/test-bla-tiled.sh

set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/bla-tiled-test.XXXXXX")"
trap 'rm -rf "${T}"' EXIT

# shellcheck source=../bin/bla
source "${ROOT}/bin/bla"
# bla turns these on for itself; a failing check must not end the tests.
set +o errexit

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
is() { [[ "$1" == "$2" ]]; }

# ── fixtures ────────────────────────────────────────────────────────────

BLA="${ROOT}/bin/bla"
readonly MINT=/usr/local/sbin/n2c-agent-mint
mkdir -p "${T}/bin" "${T}/home"

# sudo: records its arguments, one call per line. "sudo -n -l ..." (the rule
# check) exits FAKE_SUDO_LIST_RC; any other call prints FAKE_SUDO_OUT and a
# line on stderr, and exits FAKE_SUDO_RC.
cat > "${T}/bin/sudo" << 'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_SUDO_LOG}"
if [ "${2:-}" = -l ]; then
    exit "${FAKE_SUDO_LIST_RC:-0}"
fi
[ -z "${FAKE_SUDO_OUT:-}" ] || printf '%s\n' "${FAKE_SUDO_OUT}"
echo 'fake sudo: a message on stderr' >&2
exit "${FAKE_SUDO_RC:-0}"
EOF
# id -un answers FAKE_USER; anything else is the real id.
cat > "${T}/bin/id" << EOF
#!/bin/sh
[ "\${1:-}" = -un ] && { echo "\${FAKE_USER}"; exit 0; }
exec $(command -v id) "\$@"
EOF
printf '#!/bin/sh\nexit 0\n' > "${T}/bin/setfacl"
chmod +x "${T}/bin/sudo" "${T}/bin/id" "${T}/bin/setfacl"

export PATH="${T}/bin:${PATH}" HOME="${T}/home"
export FAKE_SUDO_LOG="${T}/sudo.log" FAKE_USER=xf12id
export FAKE_SUDO_LIST_RC=0 FAKE_SUDO_RC=0 FAKE_SUDO_OUT=""

# run ARGS...: bla with no terminal; sets OUT (stdout and stderr), RC and LOG.
run() {
    : > "${FAKE_SUDO_LOG}"
    OUT="$("${BLA}" "$@" 2>&1 < /dev/null)"
    RC=$?
    LOG="$(< "${FAKE_SUDO_LOG}")"
}
# run_tty ARGS...: the same with a terminal on stdin, stdout and stderr.
run_tty() {
    : > "${FAKE_SUDO_LOG}"
    OUT="$(python3 -c '
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], sys.argv[1:])
out = b""
while True:
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    out += data
sys.stdout.buffer.write(out)
status = os.waitpid(pid, 0)[1]
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status))
' "${BLA}" "$@" < /dev/null 2> /dev/null)"
    RC=$?
    LOG="$(< "${FAKE_SUDO_LOG}")"
}
rc_is() { [[ "${RC}" -eq "$1" ]]; }
no_sudo() { [[ -z "${LOG}" ]]; }

# ── the commands ────────────────────────────────────────────────────────

for action in status logout; do
    run "tiled-${action}"
    check "tiled-${action} checks the rule, then runs exactly the allowed command" \
        is "${LOG}" "-n -l ${MINT} obo tiled ${action}"$'\n'"-n ${MINT} obo tiled ${action}"
    check "tiled-${action} succeeds" rc_is 0
done

FAKE_SUDO_OUT='Tiled: signed in as jdoe@bnl.gov, 7 h 42 min left (until 17:30)' run tiled-status
check 'tiled-status shows what the minter prints' contains "${OUT}" 'signed in as jdoe@bnl.gov'
FAKE_SUDO_RC=3 run tiled-status
check "tiled-status exits with the minter's status" rc_is 3

FAKE_SUDO_LIST_RC=1 run tiled-status
check 'without the sudo rule tiled-status says it is not set up' \
    contains "${OUT}" 'Tiled sign-in is not set up for xf12id on this host'
check 'without the sudo rule the minter is not run' is "${LOG}" "-n -l ${MINT} obo tiled status"
check 'without the sudo rule tiled-status fails' rc_is 1

# ── what is refused ─────────────────────────────────────────────────────

for extra in opencode2 --gui -g --continue -c --verbose tiled-logout; do
    run tiled-status "${extra}"
    check "tiled-status ${extra} is refused" contains "${OUT}" 'takes no other arguments or options'
    check "tiled-status ${extra} runs no sudo" no_sudo
done
run --gui tiled-login
check 'an option before tiled-login is refused' contains "${OUT}" 'takes no other arguments or options'
check 'an option before tiled-login runs no sudo' no_sudo

for action in login status logout; do
    FAKE_USER=root run "tiled-${action}"
    check "tiled-${action} is refused for root" contains "${OUT}" 'refusing to run for root'
    check "tiled-${action} for root runs no sudo" no_sudo
    FAKE_USER=xfagent run "tiled-${action}"
    check "tiled-${action} is refused as the agent account" contains "${OUT}" 'not as xfagent'
    check "tiled-${action} as the agent account runs no sudo" no_sudo
done

run tiled-login
check 'tiled-login without a terminal is refused' contains "${OUT}" 'must be run in a terminal'
check 'tiled-login without a terminal runs no sudo' no_sudo
check 'tiled-login without a terminal fails' rc_is 1

if command -v python3 > /dev/null 2>&1; then
    run_tty tiled-login
    check 'tiled-login in a terminal checks the rule, then runs exactly the allowed command' \
        is "${LOG}" "-n -l ${MINT} obo tiled login"$'\n'"-n ${MINT} obo tiled login"
    check 'tiled-login says to sign in on a phone' contains "${OUT}" 'sign in on your phone'
    FAKE_SUDO_LIST_RC=1 run_tty tiled-login
    check 'without the sudo rule tiled-login says it is not set up' \
        contains "${OUT}" 'Tiled sign-in is not set up for xf12id on this host'
else
    printf 'skip  tiled-login in a terminal: no python3\n'
fi

check 'the usage names the three commands' \
    contains "$("${BLA}" --help)" 'tiled-login | tiled-status | tiled-logout'
check 'nothing was created in the home' test -z "$(ls -A "${T}/home")"

# ── the line at the start ───────────────────────────────────────────────

# say: say_tiled_state with the fake sudo; sets OUT (stderr), STDOUT and LOG.
# PROGRAM_NAME is this script's name here, because bla was sourced.
say() {
    : > "${FAKE_SUDO_LOG}"
    STDOUT="$(say_tiled_state 2> "${T}/say.err")"
    RC=$?
    OUT="$(< "${T}/say.err")"
    LOG="$(< "${FAKE_SUDO_LOG}")"
}
nothing_said() { [[ -z "${OUT}" && -z "${STDOUT}" ]]; }

FAKE_SUDO_OUT='Tiled: signed in as jdoe@bnl.gov, 7 h 42 min left (until 17:30)' say
check 'a sign-in is announced, with the program name' \
    is "${OUT}" "${PROGRAM_NAME}: Tiled: signed in as jdoe@bnl.gov, 7 h 42 min left (until 17:30)"
check 'the status is asked for with exactly the allowed command' is "${LOG}" "-n ${MINT} obo tiled status"
check 'the line goes to stderr only' test -z "${STDOUT}"

FAKE_SUDO_RC=3 FAKE_SUDO_OUT='Tiled: nobody is signed in' say
check 'with nobody signed in the hint names tiled-login' \
    contains "${OUT}" "'${PROGRAM_NAME} tiled-login' lets the agent read Tiled as you"
check 'the hint is one line' is "$(wc -l <<< "${OUT}" | tr -d ' ')" 1

for rc in 1 2 4 127; do
    FAKE_SUDO_RC="${rc}" FAKE_SUDO_OUT='something on stdout' say
    check "exit ${rc} says nothing" nothing_said
    check "exit ${rc} is not a failure" rc_is 0
done

# A whole start as the caller, up to the sudo that becomes the agent account.
: > "${FAKE_SUDO_LOG}"
for rc in 0 3 1; do
    FAKE_SUDO_RC="${rc}" FAKE_SUDO_OUT='Tiled: signed in as jdoe@bnl.gov' run
    check "a start goes on to the agent when the status exits ${rc}" \
        is "${LOG}" "-n ${MINT} obo tiled status"$'\n'"-u xfagent ${BLA} opencode2"
done
FAKE_SUDO_OUT='Tiled: signed in as jdoe@bnl.gov' run
check 'a start says who is signed in' contains "${OUT}" 'bla: Tiled: signed in as jdoe@bnl.gov'
FAKE_USER=xfagent SUDO_USER='' run
check 'the agent account does not ask for the status' no_sudo

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
